import AppKit

/// A stable owner for each active editing session. Keep this object while parking a panel.
/// Incoming snapshots never assign string/selection into an already attached same-key editor.
@MainActor final class BoardEditorHost: NSObject, NSTextViewDelegate {
    let textView = NSTextView(frame: .zero)
    var onDraft: (@MainActor (DraftKey, TextDraft) -> Void)?
    /// Consume only native Tab/Backtab focus commands; return false to retain AppKit behavior.
    /// Install after attachment. Parking/disposal or a different editing key clears this callback.
    var onCommand: (@MainActor (DraftKey, Selector) -> Bool)?
    private(set) var key: DraftKey?
    private final class Attachment {
        weak var view: NSView?
        let rect: CGRect
        let key: DraftKey
        let text: String
        init(view: NSView, rect: CGRect, key: DraftKey, text: String) { self.view = view; self.rect = rect; self.key = key; self.text = text }
    }
    private var deferred: Attachment?
    private var detachPending = false
    private var disposed = false
    override init() {
        super.init()
        textView.delegate = self; textView.isRichText = false; textView.importsGraphics = false
        textView.allowsUndo = true; textView.isAutomaticQuoteSubstitutionEnabled = false; textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = NativeFont.body; textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: NativeSpace.xxs, height: NativeSpace.xxs)
        let paragraph = NSMutableParagraphStyle(); paragraph.minimumLineHeight = NativeSize.notesLineHeight; paragraph.maximumLineHeight = NativeSize.notesLineHeight
        textView.defaultParagraphStyle = paragraph; textView.setAccessibilityIdentifier("board-editor")
    }
    func attach(to view: NSView, rect: CGRect, key: DraftKey, text: String) {
        guard !disposed else { return }
        if textView.hasMarkedText() {
            deferred = Attachment(view: view, rect: rect, key: key, text: text); return
        }
        let sameKey = self.key == key
        self.key = key
        if !sameKey {
            onCommand = nil
            textView.string = text; textView.undoManager?.removeAllActions()
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }
        if textView.superview !== view {
            let selection = textView.selectedRanges
            let responder = textView.window?.firstResponder === textView
            textView.removeFromSuperview(); view.addSubview(textView); textView.selectedRanges = selection
            if responder { view.window?.makeFirstResponder(textView) }
        }
        textView.frame = rect; textView.autoresizingMask = [.width, .height]
        textView.setAccessibilityIdentifier(key == .notes ? "notes-input" : "board-editor")
    }
    func setTextIfIdle(_ text: String) {
        guard !textView.hasMarkedText(), textView.window?.firstResponder !== textView else { return }
        guard textView.string != text else { return }
        textView.string = text
    }
    func replaceRetainedNotes(_ text: String) {
        guard key == .notes, !textView.hasMarkedText(), textView.string != text else { return }
        let publish = onDraft
        onDraft = nil
        textView.string = text
        textView.undoManager?.removeAllActions()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        onDraft = publish
    }
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard textView === self.textView, !disposed, !detachPending, textView.superview != nil,
              !textView.hasMarkedText(), let key,
              commandSelector == #selector(NSResponder.insertTab(_:)) || commandSelector == #selector(NSResponder.insertBacktab(_:))
        else { return false }
        return onCommand?(key, commandSelector) ?? false
    }
    func textDidChange(_ notification: Notification) {
        guard let key else { return }
        onDraft?(key, currentDraft)
        if !textView.hasMarkedText() { compositionDidEnd() }
    }
    func textViewDidChangeSelection(_ notification: Notification) {
        guard let key else { return }; onDraft?(key, currentDraft)
    }
    var currentDraft: TextDraft {
        TextDraft(text: textView.string, selection: textView.selectedRange(), markedRange: textView.hasMarkedText() ? textView.markedRange() : nil,
                  scrollOrigin: textView.enclosingScrollView?.contentView.bounds.origin ?? .zero)
    }
    func compositionDidEnd() {
        guard !textView.hasMarkedText() else { return }
        if let next = deferred, let view = next.view {
            deferred = nil; attach(to: view, rect: next.rect, key: next.key, text: next.text)
        }
        if detachPending { detachPending = false; textView.removeFromSuperview() }
    }
    /// Parking detaches only after composition. It keeps draft, native Undo, selection and scroll state.
    func detach() {
        onCommand = nil
        if textView.hasMarkedText() { detachPending = true; return }
        textView.removeFromSuperview()
    }
    func dispose() {
        guard !disposed else { return }; disposed = true
        onDraft = nil; onCommand = nil; deferred = nil; textView.delegate = nil; textView.removeFromSuperview(); textView.undoManager?.removeAllActions(); key = nil
    }
}
@MainActor final class NativeTextField: NSTextField {
    private var committedDraftText: String?
    var retainedText: String {
        if (currentEditor() as? NSTextView)?.hasMarkedText() == true { return committedDraftText ?? "" }
        let value = stringValue
        committedDraftText = value
        return value
    }
    init(label: String, identifier: String) {
        super.init(frame: .zero); font = NativeFont.body; isEditable = true; isSelectable = true; setAccessibilityRole(.textField); setAccessibilityLabel(label); setAccessibilityIdentifier(identifier)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    /// Preserve the shared AppKit field editor and its marked text/Undo during refreshes.
    func updateFromBase(_ value: String) {
        guard currentEditor() == nil, stringValue != value else { return }; stringValue = value
    }
}

@MainActor protocol RetainedDraftPanel: AnyObject {
    func restoreRetainedDraft(_ entry: RetainedDraftEntry, from anchor: NSView) -> Bool
    func refreshRetainedDraftCapture()
    func setRetainedTemporaryClose(_ close: (@MainActor () -> Void)?)
    func showRetainedIssue(_ entry: RetainedDraftEntry, issue: RetainedDraftIssue) -> Bool
}
extension RetainedDraftPanel {
    func refreshRetainedDraftCapture() {}
    func setRetainedTemporaryClose(_ close: (@MainActor () -> Void)?) {}
    func showRetainedIssue(_ entry: RetainedDraftEntry, issue: RetainedDraftIssue) -> Bool { false }
}

@MainActor protocol RetainedDraftOverlay: AnyObject {
    func restoreRetainedDraft(_ entry: RetainedDraftEntry, original: EventRecord?)
    func refreshRetainedDraftCapture()
    func showRetainedIssue(_ entry: RetainedDraftEntry, issue: RetainedDraftIssue) -> Bool
}

extension BoardPresentation {
    var retainedDraftModel: BoardViewModel? { self as? BoardViewModel }
}
@MainActor final class NativeDatePicker: NSDatePicker {
    init(label: String, identifier: String, timeZone: TimeZone) {
        super.init(frame: .zero); datePickerStyle = .textFieldAndStepper
        datePickerElements = [.yearMonthDay]; self.timeZone = timeZone
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone; self.calendar = calendar
        font = NativeFont.body; setAccessibilityLabel(label); setAccessibilityIdentifier(identifier)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    var day: DateOnly? {
        get { DateOnly(date: dateValue, timeZone: timeZone ?? .current) }
        set { if let newValue { dateValue = newValue.date(in: timeZone ?? .current) } }
    }
}

/// In-board recovery actions reuse the native canvas's keyboard, AX and press handling.
@MainActor final class RetainedDraftStatusView: NativeCanvasView, NSTextViewDelegate {
    private let context: BoardScreenContext
    private let readScroll = NSScrollView()
    private let readText = NSTextView(frame: .zero)
    private var drafts: [RetainedDraftEntry] = []
    private var diagnostics: Set<RetainedDraftDiagnostic> = []
    private var protection = false
    private var noticeDismissed = false
    private var expanded = false
    private var reading: (RetainedDraftEntry, RetainedDraftIssue)?
    private var confirming: RetainedDraftReference?
    private var copied = false
    private var rowActions: [String: RetainedDraftReference] = [:]
    var onResume: (@MainActor (RetainedDraftReference) -> Void)?
    var onDiscard: (@MainActor (RetainedDraftReference) -> Void)?
    var onChooseDestination: (@MainActor (RetainedDraftEntry) -> Void)?
    var onContentChange: (@MainActor () -> Void)?
    var onFallbackFocus: (@MainActor () -> Void)?
    var onClose: (@MainActor () -> Void)?
    var writeClipboard: @MainActor (String) -> Bool = RetainedDraftStatusView.writePlainText
    static func writePlainText(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
    private(set) var contentHeight: CGFloat = 0
    var hasNotice: Bool { !noticeDismissed && (!diagnostics.isEmpty || protection) }
    var noticeRect: CGRect? { items.first { $0.id == "retained.notice" }?.rect }
    var hasContent: Bool { !drafts.isEmpty || hasNotice }
    private var callSite: String { reading.map { rowID($0.0.reference) } ?? Self.resumeID }
    private static let resumeID = "action.resumeEditing"

    init(context: BoardScreenContext) {
        self.context = context
        super.init(focus: context.focus)
        setAccessibilityIdentifier("board.retainedDrafts")
        readText.isEditable = false; readText.isSelectable = true; readText.isRichText = false
        readText.delegate = self
        readText.font = NativeFont.body; readText.drawsBackground = false
        readText.isVerticallyResizable = true
        readText.autoresizingMask = [.width]
        readText.setAccessibilityIdentifier("retained.read.value")
        readScroll.documentView = readText; readScroll.hasVerticalScroller = true
        readScroll.drawsBackground = false; readScroll.autohidesScrollers = true; readScroll.isHidden = true
        addSubview(readScroll)
        onAction = { [weak self] id in self?.act(id) }
        onShortcut = { [weak self] event in
            guard let self else { return false }
            if event.keyCode == 53, self.expanded || self.reading != nil || self.confirming != nil {
                self.closeCurrent(); return true
            }
            if event.keyCode == 48, !event.modifierFlags.contains(.shift),
               self.focus.focusedID == self.items.last(where: \.isInteractive)?.focusID {
                self.onFallbackFocus?(); return true
            }
            return false
        }
        wantsLayer = true
        layer?.cornerRadius = NativeRadius.popover
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func show(entries: [RetainedDraftEntry], diagnostics: Set<RetainedDraftDiagnostic>, protected: Bool) {
        if self.diagnostics != diagnostics || protection != protected { noticeDismissed = false }
        let oldReference = confirming ?? reading?.0.reference
        let oldIndex = oldReference.flatMap { reference in drafts.firstIndex { $0.reference == reference } }
        drafts = entries; self.diagnostics = diagnostics; protection = protected
        if let oldReference, !drafts.contains(where: { $0.reference == oldReference }) {
            confirming = nil; reading = nil; copied = false
            let neighbor = oldIndex.flatMap { drafts.isEmpty ? nil : drafts[min($0, drafts.count - 1)] }
            render(); restoreFocus(neighbor.map { rowID($0.reference) } ?? Self.resumeID)
        } else { render() }
    }
    func read(_ draft: RetainedDraftEntry, issue: RetainedDraftIssue) {
        reading = (draft, issue); confirming = nil; copied = false
        if drafts.count > 1 { expanded = true }
        render()
        scrollToVisible(readScroll.frame)
        readText.window?.makeFirstResponder(readText)
    }
    func confirmDiscard(_ reference: RetainedDraftReference) {
        guard drafts.contains(where: { $0.reference == reference }) else { return }
        confirming = reference; render(); restoreFocus("retained.close")
    }
    func closeReading() {
        reading = nil; confirming = nil; copied = false; render()
    }
    func anchor(for reference: RetainedDraftReference) -> (CGRect, FocusID) {
        let id = rowID(reference)
        let found = items.first { $0.id == id } ?? items.first { $0.id == Self.resumeID }
        return (found?.rect ?? bounds, FocusID(found?.id ?? Self.resumeID))
    }
    override func layout() { super.layout(); render() }

    func focusEntry() -> Bool {
        guard let first = items.first(where: \.isInteractive), !isHiddenOrHasHiddenAncestor else { return false }
        restoreFocus(first.id)
        return true
    }
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { closeCurrent(); return true }
        if selector == #selector(NSResponder.insertTab(_:)) { restoreFocus("retained.copy"); return true }
        if selector == #selector(NSResponder.insertBacktab(_:)) { restoreFocus(callSite); return true }
        return false
    }

    private func rowID(_ reference: RetainedDraftReference) -> String { "retained.resume." + reference.id.uuidString.lowercased() }
    private func render() {
        let width = bounds.width
        guard width > 0 else { return }
        let state = context.presentation.state.snapshot
        theme = NativeTheme(appearance: state.environment.resolvedAppearance)
        reduceMotion = state.environment.reduceMotion
        layer?.backgroundColor = theme.color(.raised).cgColor
        let inset = NativeSpace.sm, rowHeight = NativeSize.compactTarget
        let usable = max(1, width - inset * 2)
        var y = inset
        var rows: [NativeRenderItem] = []
        rowActions = [:]
        func append(_ id: String, _ label: String, kind: NativeRenderItem.Kind = .text, value: String? = nil) {
            let height: CGFloat
            if kind == .text {
                height = max(rowHeight, ceil((label as NSString).boundingRect(
                    with: CGSize(width: max(1, usable - inset * 2), height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: NativeFont.body]).height) + inset)
            } else { height = rowHeight }
            rows.append(NativeRenderItem(id: id, rect: CGRect(x: inset, y: y, width: usable, height: height),
                                         label: label, kind: kind, value: value, color: kind == .button ? .accentBlue : .textPrimary))
            y += height
        }
        if let first = drafts.first {
            let contextLabel = drafts.count == 1 ? summary(for: first) : context.text("retained.count", values: ["0": String(drafts.count)])
            func appendDraftAction(summary: String, action: String) {
                let label = context.text("retained.resume")
                let width = ceil((label as NSString).size(withAttributes: [.font: NativeFont.primary]).width) + inset * 3
                if usable < width * 2 {
                    append(action + ".summary", summary)
                    append(action, label, kind: .button, value: summary)
                    return
                }
                let summaryWidth = usable - width
                let measured = (summary as NSString).boundingRect(with: CGSize(width: summaryWidth - inset * 2, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NativeFont.body]).height
                let height = max(rowHeight, ceil(measured) + inset)
                rows.append(NativeRenderItem(id: action + ".summary", rect: CGRect(x: inset, y: y, width: summaryWidth, height: height),
                    label: summary, kind: .text))
                rows.append(NativeRenderItem(id: action, rect: CGRect(x: inset + summaryWidth, y: y, width: width, height: rowHeight),
                    label: label, kind: .button, value: summary, color: .accentBlue))
                y += height
            }
            appendDraftAction(summary: contextLabel, action: Self.resumeID)
            if drafts.count > 1 && expanded {
                for draft in drafts {
                    let id = rowID(draft.reference)
                    rowActions[id] = draft.reference
                    appendDraftAction(summary: summary(for: draft), action: id)
                    if reading?.0.reference == draft.reference { appendReading(&y, in: usable, rows: &rows) }
                }
                if reading == nil && confirming == nil { append("retained.closeList", context.text("retained.close"), kind: .button) }
            } else if reading != nil { appendReading(&y, in: usable, rows: &rows) }
        }
        readScroll.isHidden = reading == nil
        if confirming != nil {
            append("retained.confirmation", context.text("retained.confirm"))
            append("retained.close", context.text("retained.close"), kind: .button)
            append("retained.confirmDiscard", context.text("retained.discard"), kind: .button)
        }
        if hasNotice {
            let ordered: [RetainedDraftDiagnostic] = [.retentionFailed, .flushFailed, .flushUnknown]
            var messages = ordered.filter { diagnostics.contains($0) }.map { context.text("retained.diagnostic." + $0.rawValue) }
            if protection { messages.append(context.text("retained.diagnostic.protected")) }
            append("retained.notice", messages.joined(separator: "\n"))
            append("retained.dismissNotice", context.text("retained.dismissNotice"), kind: .button)
        }
        let nextHeight = rows.isEmpty ? 0 : y + inset
        let changedHeight = nextHeight != contentHeight
        contentHeight = nextHeight
        update(items: rows, announceLayout: false)
        if drafts.count > 1, let toggle = virtualElements.first(where: { $0.modelID == Self.resumeID }) {
            toggle.setAccessibilityExpanded(expanded)
        }
        if changedHeight { onContentChange?() }
    }
    private func appendReading(_ y: inout CGFloat, in width: CGFloat, rows: inout [NativeRenderItem]) {
        guard let (entry, issue) = reading else { return }
        let inset = NativeSpace.sm, height = NativeSize.compactTarget
        func row(_ id: String, _ label: String, kind: NativeRenderItem.Kind = .text) {
            let measured = (label as NSString).boundingRect(
                with: CGSize(width: max(1, width - inset * 2), height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NativeFont.body]).height
            let line = kind == .text ? max(height, ceil(measured) + inset) : height
            rows.append(NativeRenderItem(id: id, rect: CGRect(x: inset, y: y, width: width, height: line), label: label, kind: kind,
                                         color: kind == .button ? .accentBlue : .textPrimary))
            y += line
        }
        row("retained.read.title", context.text("retained.unsaved"))
        row("retained.read.reason", context.text("retained.issue." + issue.rawValue))
        let text = Self.plainText(entry, context: context)
        if readText.string != text { readText.string = text }
        readText.textColor = theme.color(.textPrimary)
        readText.setAccessibilityLabel(context.text("retained.unsaved"))
        readText.setAccessibilityHelp(context.text("retained.issue." + issue.rawValue))
        readScroll.frame = CGRect(x: inset, y: y, width: width, height: height * 3)
        readText.frame.size.width = readScroll.contentSize.width
        y += height * 3
        row("retained.copy", context.text("retained.copy"), kind: .button)
        if copied { row("retained.copied", context.text("retained.copied")) }
        if issue == .destination && entry.mode == .new {
            switch entry.kind {
            case .event: row("retained.chooseDestination", context.text("event.calendar"), kind: .button)
            case .todo: row("retained.chooseDestination", context.text("todo.field_project"), kind: .button)
            default: break
            }
        }
        if confirming == nil {
            row("retained.discard", context.text("retained.discard"), kind: .button)
            row("retained.close", context.text("retained.close"), kind: .button)
        }
    }
    private func summary(for entry: RetainedDraftEntry) -> String {
        let key = "retained.kind." + entry.kind.rawValue
        guard entry.kind != .notes else { return context.text(key) }
        let title = entry.fields.title ?? ""
        let kind = entry.mode == .new ? context.text(key + ".new") : context.text(key)
        let date: String? = switch entry.fields {
        case .event(let form): DateOnly(date: form.start.date, timeZone: TimeZone(identifier: form.timeZone) ?? .current)?.description
        case .todo(let form) where form.hasDueDate: DateOnly(form.dueText)?.description
        case .subscription(let form): form.nextDate.description
        case .project(let form) where form.targetEnabled: form.targetDay?.description
        case .deadline(let form): form.day.description
        default: nil
        }
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [context.text(key + (entry.mode == .new ? ".new" : ".untitled")), date].compactMap { $0 }.joined(separator: " · ")
        }
        return [kind, title, date].compactMap { $0 }.joined(separator: " · ")
    }
    static func plainText(_ entry: RetainedDraftEntry, context: BoardScreenContext) -> String {
        func line(_ key: String, _ value: String?) -> String { context.text(key) + ": " + (value ?? "") }
        let snapshot = context.presentation.state.snapshot
        func project(_ id: UUID?) -> String? {
            guard let id else { return context.text("event.project_none") }
            return snapshot.board.projects.first { $0.id == id }?.title ?? id.uuidString
        }
        func toggle(_ value: Bool) -> String { context.text(value ? "retained.yes" : "retained.no") }
        switch entry.fields {
        case .notes(let value): return value.text
        case .habit(let value): return line("habits.field_name", value.title)
        case .todo(let value):
            return [line("todo.add_placeholder", value.title), line("todo.date_enabled", toggle(value.hasDueDate)),
                    line("todo.field_due", value.dueText), line("todo.field_project", project(value.projectID)),
                    line("todo.repeat", context.text("event.repeat_" + (value.frequency?.rawValue ?? "none"))),
                    line("todo.interval", value.intervalText)].joined(separator: "\n")
        case .subscription(let value):
            return [line("sub.field_name", value.name), line("sub.field_next_date", value.nextDate.description),
                    line("sub.field_cycle", context.text("sub.cycle_" + value.cycle.rawValue)),
                    line("sub.field_amount_only", value.amount), line("sub.field_currency", value.currency),
                    line("sub.field_memo", value.paymentMemo)].joined(separator: "\n")
        case .project(let value):
            let status: String = switch value.status {
            case .active: "projects.status_in_progress"
            case .waiting: "projects.status_on_hold"
            case .done: "projects.status_done"
            }
            return [line("projects.field_name", value.title), line("projects.target_date_optional", toggle(value.targetEnabled)),
                    line("projects.field_target", value.targetDay?.description), context.text(status),
                    line("projects.field_color", value.colorHex)].joined(separator: "\n")
        case .deadline(let value):
            return [line("deadlines.field_title", value.title), line("deadlines.field_date", value.day.description)].joined(separator: "\n")
        case .event(let value):
            let calendar = snapshot.calendar.calendars.first { $0.id == value.calendarID }
            let date = DateFormatter()
            date.locale = Locale(identifier: snapshot.environment.localeIdentifier)
            date.timeZone = TimeZone(identifier: value.timeZone)
            date.dateStyle = .medium; date.timeStyle = value.allDay ? .none : .short
            return [line("event.field_title", value.title), line("event.calendar", calendar?.title ?? value.calendarID),
                    line("event.field_start", date.string(from: value.start.date)), line("event.field_end", date.string(from: value.end.date)),
                    line("event.all_day", toggle(value.allDay)),
                    line("event.repeat", context.text("event.repeat_" + (value.recurrenceFrequency?.rawValue ?? "none"))),
                    line("event.repeat_interval", value.recurrenceIntervalText),
                    line("event.repeat_end_date", value.recurrenceEnd?.description),
                    line("event.project", project(value.projectID)), line("event.pin", toggle(value.pinned)),
                    line("event.location", value.location), line("event.notes", value.notes)].joined(separator: "\n")
        }
    }
    private func act(_ id: String) {
        if let reference = rowActions[id] { onResume?(reference); return }
        switch id {
        case Self.resumeID:
            if drafts.count == 1, let draft = drafts.first { onResume?(draft.reference) }
            else {
                expanded.toggle(); reading = nil; confirming = nil; copied = false; render()
                restoreFocus(expanded && drafts.first != nil ? rowID(drafts[0].reference) : Self.resumeID)
            }
        case "retained.close", "retained.closeList": closeCurrent()
        case "retained.discard": if let reference = reading?.0.reference { confirmDiscard(reference) }
        case "retained.confirmDiscard": if let confirming { onDiscard?(confirming) }
        case "retained.chooseDestination":
            if let entry = reading?.0 { onChooseDestination?(entry) }
        case "retained.dismissNotice":
            noticeDismissed = true; render(); restoreFocus(Self.resumeID)
        case "retained.copy":
            guard let entry = reading?.0 else { return }
            if writeClipboard(Self.plainText(entry, context: context)), !copied {
                copied = true; render()
                NSAccessibility.post(element: self, notification: .valueChanged)
            }
        default: break
        }
    }
    private func closeCurrent() {
        onClose?()
        let returnID: String
        if confirming != nil { confirming = nil; returnID = reading == nil ? Self.resumeID : "retained.discard" }
        else if reading != nil { returnID = callSite; reading = nil; copied = false }
        else { expanded = false; returnID = Self.resumeID }
        render(); restoreFocus(returnID)
    }
    private func restoreFocus(_ id: String) {
        if let item = items.first(where: { $0.id == id }) ?? items.first(where: { $0.id == Self.resumeID }) {
            window?.makeFirstResponder(self); focus.focus(item.focusID)
        } else { onFallbackFocus?() }
    }
    override func paint(_ item: NativeRenderItem) {
        guard item.kind == .text else { super.paint(item); return }
        (item.label as NSString).draw(with: item.rect.insetBy(dx: NativeSpace.sm, dy: NativeSpace.xxs),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: NativeFont.attributes(font: NativeFont.body, color: theme.color(item.color), truncation: .byWordWrapping))
    }
}
