import AppKit

/// Shared native text sessions for the Todos and Habits inline lists.
@MainActor class TextListPanelView: EditingPanelView, NSTextFieldDelegate, RetainedDraftPanel {
    let isHabit: Bool
    let input: NativeTextField
    private var inputID = UUID()
    private(set) var editor: PanelEditingForm?
    private var editingID: UUID?
    private var formPending: UUID?
    private var retainedEditors: [UUID: PanelEditingForm] = [:]
    private var editingNew = false
    private var inlineInputExpanded = false
    var titleKey: String { isHabit ? "habits.title" : "todo.title" }
    var placeholderKey: String { isHabit ? "habits.add_inline_placeholder" : "todo.add_placeholder" }
    override var panelPrefix: String { isHabit ? "habits" : "todos" }
    override var panelID: PanelID { isHabit ? .habits : .todos }
    private var inputFocusID: FocusID { FocusID(panelPrefix + ".add.input") }
    var tinyRail: Bool { stepMetrics.step == .tiny && stepMetrics.shape == .rail }
    private var inputHeight: CGFloat {
        isCompactStep ? (NativePanelStepMetrics(panel: .todos, shape: stepMetrics.shape, step: stepMetrics.step).listRow?.height ?? NativeSize.compactTarget) : NativeSize.compactTarget
    }
    private var inputEditOffset: CGFloat {
        guard isCompactStep, variant != .wide, (placement?.editLeading ?? 0) > 0 else { return 0 }
        return max(0, 32 - headerRowHeight - NativeSpace.xxs)
    }
    override var headerHeight: CGFloat {
        if isCompactStep && variant == .wide { return super.headerHeight }
        if tinyRail && !inlineInputExpanded { return super.headerHeight }
        return super.headerHeight + (isCompactStep ? inputHeight : NativeSize.toolbarHeight) + NativeSpace.xs + inputEditOffset
    }
    // Keep the Add row's margins available for layout drags.
    override var menuHeaderHeight: CGFloat { headerRowHeight }
    override var headerExcludedRects: [CGRect] { input.isHidden ? [] : [input.frame] }
    var titleRect: CGRect {
        let width = isCompactStep && variant == .wide ? max(0, input.frame.minX - horizontalPadding) : max(0, bounds.width - horizontalPadding * 2 - (tinyRail ? NativeSize.compactTarget : 0))
        return CGRect(x: horizontalPadding, y: headerItemY, width: width, height: headerItemHeight)
    }
    func addItems() -> [NativeRenderItem] {
        guard tinyRail else { return [] }
        return [NativeRenderItem(id: panelPrefix + ".add", rect: CGRect(x: bounds.width - horizontalPadding - NativeSize.compactTarget, y: headerItemY, width: NativeSize.compactTarget, height: headerItemHeight), label: context.text(placeholderKey), kind: .button)]
    }
    init(context: BoardScreenContext, isHabit: Bool) {
        self.isHabit = isHabit
        input = NativeTextField(label: context.text(isHabit ? "habits.add_inline_placeholder" : "todo.add_placeholder"), identifier: isHabit ? "habits.add.input" : "todos.add.input")
        super.init(context: context)
        input.delegate = self; input.placeholderString = context.text(placeholderKey); addSubview(input)
        setAccessibilityIdentifier(panelPrefix); setAccessibilityLabel(context.text(titleKey))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    func draftKey(_ id: UUID) -> DraftKey { isHabit ? .habit(id) : .todo(id) }
    override func layout() {
        if tinyRail && (!input.stringValue.isEmpty || input.currentEditor() != nil) { inlineInputExpanded = true }
        input.isHidden = tinyRail && !inlineInputExpanded
        if isCompactStep {
            let width = variant == .wide ? max(0, bounds.width / 2 - horizontalPadding) : max(0, bounds.width - horizontalPadding * 2)
            input.frame = CGRect(x: variant == .wide ? bounds.width / 2 : horizontalPadding,
                y: variant == .wide ? max(0, (headerRowHeight - inputHeight) / 2) : headerRowHeight + NativeSpace.xxs + inputEditOffset,
                width: width, height: inputHeight)
        } else {
            input.frame = CGRect(x: NativeSpace.md, y: NativeSize.toolbarHeight + NativeSpace.md, width: max(0, bounds.width - NativeSpace.xxl), height: NativeSize.compactTarget)
        }
        super.layout()
    }
    override func updateHeader(_ items: [NativeRenderItem]) {
        super.updateHeader(items)
        registerInputFocus()
    }
    private func registerInputFocus() {
        guard !isHiddenOrHasHiddenAncestor, !input.isHidden, input.isEnabled, input.window != nil, !lifetime.isDisposed else {
            context.focus.unregister(owner: input); return
        }
        let id = inputFocusID
        var target = FocusCoordinator.Target(id: id, rect: input.frame, activate: { [weak input] in input?.window?.makeFirstResponder(input) })
        target.reveal = { [weak input] in if let input { input.scrollToVisible(input.bounds) } }
        target.focusChanged = { [weak self] in
            guard let self, self.context.focus.focusedID == id, self.input.currentEditor() == nil else { return }
            self.input.window?.makeFirstResponder(self.input)
        }
        // This view already owns the painted header scope. The native control needs its own owner.
        context.focus.register(owner: input, targets: [target])
    }
    override func viewDidHide() { context.focus.unregister(owner: input); super.viewDidHide() }
    override func viewDidUnhide() { super.viewDidUnhide(); registerInputFocus() }
    override func commonAction(_ id: String) -> Bool {
        if id == panelPrefix + ".add" {
            inlineInputExpanded = true; needsLayout = true; layoutSubtreeIfNeeded()
            window?.makeFirstResponder(input); return true
        }
        return super.commonAction(id)
    }
    override func render() {
        super.render()
        input.placeholderString = context.text(placeholderKey); input.setAccessibilityLabel(context.text(placeholderKey))
        editor?.refresh()
    }
    func controlTextDidChange(_ notification: Notification) {
        let text = input.currentEditor() as? NSTextView
        keepTitle(input.retainedText, id: inputID, creating: true)
        context.presentation.setDraft(draftKey(inputID), value: .text(TextDraft(text: input.stringValue, selection: text?.selectedRange() ?? NSRange(location: 0, length: 0), markedRange: text?.hasMarkedText() == true ? text?.markedRange() : nil)))
    }
    func controlTextDidBeginEditing(_ notification: Notification) {
        if notification.object as? NativeTextField === input { _ = input.retainedText; context.focus.focus(inputFocusID) }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        if selector == #selector(NSResponder.insertTab(_:)) || selector == #selector(NSResponder.insertBacktab(_:)) {
            context.focus.focus(inputFocusID)
            context.focus.move(forward: selector == #selector(NSResponder.insertTab(_:)))
            return true
        }
        if selector == #selector(NSResponder.insertNewline(_:)) { addInput(); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { context.presentation.clearDraft(draftKey(inputID)); input.stringValue = ""; return true }
        return false
    }
    func addInput() {
        guard (input.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        let text = input.stringValue
        let id = inputID
        let intent: PanelIntent = isHabit ? .createHabit(id, text) : .createTodo(id, text)
        do { _ = try PanelDomain.apply(intent, to: snapshot.board, now: snapshot.clock.now, today: snapshot.clock.today) }
        catch { showStatus("error.validation"); return }
        statusKey = nil
        let retained = keepTitle(text, id: id, creating: true)
        context.presentation.setDraft(draftKey(id), value: .text(TextDraft(text: text)))
        guard let handle = edit(intent) else { return }
        retained?.begin(handle)
        input.stringValue = ""; inputID = UUID()
        Task { @MainActor [weak self] in
            let result = await handle.settled.value
            retained?.finish(handle.id, receipt: result)
            guard let self else { return }
            if case .success = result { self.context.presentation.clearDraft(self.draftKey(id)) }
            else if case .failure(let failure, _) = result, failure.committed == .no, self.input.stringValue.isEmpty,
                    (self.input.currentEditor() as? NSTextView)?.hasMarkedText() != true {
                self.inputID = id; self.input.stringValue = text
            }
            self.render()
        }
    }
    private func titleFields(_ title: String, id: UUID) -> RetainedDraftFields {
        if isHabit { return .habit(.init(title: title)) }
        if let current = snapshot.board.todos.first(where: { $0.id == id }),
           case .todo(var fields) = current.retainedFields {
            fields.title = title
            return .todo(fields)
        }
        return .todo(.init(title: title, hasDueDate: false, dueText: "", intervalText: "1"))
    }
    @discardableResult private func keepTitle(_ text: String, id: UUID, creating: Bool, original: String = "") -> RetainedEditingSession? {
        guard let model = context.presentation.retainedDraftModel else { return nil }
        let key = draftKey(id)
        let target: RetainedDraftTarget = creating ? .new(.init()) : .local(id: id)
        let session = model.retainedForm(key) ?? RetainedEditingSession(id: id, target: target, fields: titleFields(original, id: id))
        if case .todo(var fields) = session.fields {
            fields.title = text
            session.fields = .todo(fields)
        } else {
            session.fields = .habit(.init(title: text))
        }
        model.keepRetainedForm(session, for: key)
        return session
    }
    func restoreRetainedDraft(_ entry: RetainedDraftEntry, from anchor: NSView) -> Bool {
        guard entry.kind == (isHabit ? .habit : .todo), let title = entry.fields.title, editor == nil else { return false }
        let id: UUID = if case .local(let id) = entry.target { id } else { entry.id }
        openTextEditor(id: id, title: title, retained: entry, anchor: anchor)
        return editor != nil
    }
    func showRetainedIssue(_ entry: RetainedDraftEntry, issue: RetainedDraftIssue) -> Bool {
        guard let editor, let id = editingID,
              context.presentation.retainedDraftModel?.retainedForm(draftKey(id))?.restored == entry.reference else { return false }
        editor.showRetainedIssue(entry, issue: issue)
        return true
    }
    func openTextEditor(id: UUID, title: String, retained entry: RetainedDraftEntry? = nil, anchor: NSView? = nil) {
        guard editor == nil else { return }
        let model = context.presentation.retainedDraftModel
        if entry == nil, model?.reviewKeptDraft(.local(isHabit ? .habit : .todo, id)) == true { return }
        let key = draftKey(id)
        if let entry { model?.restoreRetainedForm(entry, for: key) }
        let retainedSession = model?.retainedForm(key)
        editingID = id
        switch retainedSession?.target {
        case .new?: editingNew = true
        case .some: editingNew = false
        case nil: editingNew = entry?.mode == .new
        }
        if entry == nil, let retained = retainedEditors.removeValue(forKey: id) {
            editor = retained; retained.present(from: anchor ?? self); return
        }
        if !isHabit {
            for retained in retainedEditors.values { retained.dispose() }
            retainedEditors.removeAll()
        }
        let text = retainedSession?.captured?.fields.title ?? entry?.fields.title ?? context.presentation.state.drafts[key]?.textValue?.text ?? title
        let form = PanelEditingForm(context: context, id: panelPrefix + ".form", titleKey: titleKey, fields: [("title", isHabit ? "habits.field_name" : "todo.add_placeholder", text)])
        editor = form
        if retainedSession == nil && entry == nil { keepTitle(text, id: id, creating: false, original: title) }
        if let entry {
            form.onDiscardKept = { [weak self, weak model] in
                guard let self, self.formPending == nil else { return }
                self.closeTextEditor()
                if self.editor == nil { model?.onRequestDiscardRetainedDraft?(entry.reference) }
            }
        }
        form.onChange = { [weak self, weak form] in
            guard let self, let field = form?.fields["title"] else { return }
            let editor = field.currentEditor() as? NSTextView
            self.keepTitle(field.retainedText, id: id, creating: self.editingNew, original: title)
            self.context.presentation.setDraft(self.draftKey(id), value: .text(TextDraft(text: field.stringValue, selection: editor?.selectedRange() ?? NSRange(location: 0, length: 0), markedRange: editor?.hasMarkedText() == true ? editor?.markedRange() : nil)))
        }
        form.onSave = { [weak self] in self?.saveTextEditor() }
        form.onClose = { [weak self] in self?.closeTextEditor() }
        form.present(from: anchor ?? self)
    }
    private func saveTextEditor() {
        guard formPending == nil, let id = editingID, let text = editor?.fields["title"]?.stringValue else { return }
        let model = context.presentation.retainedDraftModel
        let retained = keepTitle(text, id: id, creating: editingNew)
        guard model?.canSaveRetained(retained) != false else { return }
        let intent: PanelIntent
        if editingNew { intent = isHabit ? .createHabit(id, text) : .createTodo(id, text) }
        else { intent = isHabit ? .updateHabit(id, text) : .updateTodo(id, TodoPatch(title: text)) }
        do { _ = try PanelDomain.apply(intent, to: snapshot.board, now: snapshot.clock.now, today: snapshot.clock.today) }
        catch { editor?.errorKey = "error.validation"; editor?.refresh(); return }
        formPending = UUID()
        submitEditor(intent, retained: retained, isCurrent: { [weak self] in self?.editingID == id }) { [weak self] result in
            guard let self else { return }
            guard case .success(let handle) = result else {
                self.formPending = nil
                if case .failure(let failure) = result, self.editingID == id {
                    self.editor?.errorKey = failure.messageKey; self.editor?.refresh()
                }
                return
            }
            self.formPending = handle.id
            Task { @MainActor [weak self] in
                let receipt = await handle.settled.value
                if self?.editingID == id { self?.refreshRetainedDraftCapture() }
                model?.finishRetainedSave(retained, operation: handle.id, receipt: receipt)
                guard let self else { return }
                let active = self.editingID == id
                let savedForm = active ? self.editor : self.retainedEditors[id]
                if case .success = receipt {
                    self.formPending = nil
                    if active { self.editingNew = false }
                    let key = self.draftKey(id)
                    let currentText = savedForm?.fields["title"]?.stringValue ?? self.context.presentation.state.drafts[key]?.textValue?.text
                    if retained?.isCurrentGenerationSaved != false, currentText == text {
                        if active {
                            self.closeTextEditor()
                            guard self.editingID != id else { return }
                        }
                        self.retainedEditors.removeValue(forKey: id)?.dispose()
                        self.context.presentation.clearDraft(key)
                    }
                } else if case .failure(let failure, _) = receipt {
                    if failure.committed != .unknown { self.formPending = nil }
                    savedForm?.errorKey = failure.messageKey; savedForm?.refresh()
                }
            }
        }
    }
    func refreshRetainedDraftCapture() {
        if let id = editingID, let title = editor?.fields["title"]?.retainedText {
            keepTitle(title, id: id, creating: editingNew)
        }
    }
    func closeTextEditor() {
        guard let editor, let id = editingID else { return }
        refreshRetainedDraftCapture()
        editor.dismiss(); guard editor.superview == nil else { return }
        if !isHabit || context.presentation.state.drafts[draftKey(id)] != nil {
            retainedEditors[id] = editor
        } else { editor.dispose() }
        self.editor = nil; editingID = nil; editingNew = false
    }
    override func editorVisibilityChanged(isHidden: Bool) {
        editor?.isHidden = isHidden
        if isHidden { context.focus.unregister(owner: input) }
    }
    override func dispose() {
        refreshRetainedDraftCapture()
        context.focus.unregister(owner: input)
        editor?.dispose(); editor = nil
        for retained in retainedEditors.values { retained.dispose() }
        retainedEditors.removeAll(); input.delegate = nil; super.dispose()
    }
}

@MainActor final class TodosPanelView: TextListPanelView {
    init(context: BoardScreenContext) {
        super.init(context: context, isHabit: false)
        onAction = { [weak self] id in
            if self?.commonAction(id) == true { return }
            guard let self, id == "todos.collapse" else { return }
            self.send(.edit(.settings(SettingsPatch(todosCompletedCollapsed: .set(!self.snapshot.board.settings.todosCompletedCollapsed))), undoable: false))
        }
        contentCanvas.onAction = { [weak self] key in
            if self?.commonAction(key) == true { return }
            guard let self, let id = Self.id(key), let value = self.snapshot.board.todos.first(where: { $0.id == id }) else { return }
            if key.hasSuffix(".check") {
                guard let intent = TodoActions.completion(value) else { self.showStatus("todo.invalid_date"); return }
                self.edit(intent)
                self.layoutSubtreeIfNeeded()
                if value.completed { self.contentCanvas.stopFeedback() }
                else { self.contentCanvas.checkFeedback(id: key, reduceMotion: self.snapshot.environment.reduceMotion) }
            }
            else if key.hasSuffix(".delete") { self.edit(.deleteTodo(id)) }
            else { self.openTodoEditor(value, sourceID: key) }
        }
        contentCanvas.contextMenu = { [weak self] key in
            guard let self, let id = Self.id(key), let value = self.snapshot.board.todos.first(where: { $0.id == id }) else { return nil }
            return self.menu(entries: [
                NativeMenuEntry(id: "edit", title: self.context.text("item.edit_label", values: ["0": value.title])),
                NativeMenuEntry(id: "delete", title: self.context.text("item.delete_label", values: ["0": value.title]))
            ]) { [weak self] action in
                if action == "delete" { self?.edit(.deleteTodo(id)) } else { self?.openTodoEditor(value, sourceID: key) }
            }
        }
        start()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override func commonAction(_ id: String) -> Bool {
        if id == "todos.collapse" {
            send(.edit(.settings(SettingsPatch(todosCompletedCollapsed: .set(!snapshot.board.settings.todosCompletedCollapsed))), undoable: false))
            return true
        }
        return super.commonAction(id)
    }
    private func openTodoEditor(_ todo: Todo, sourceID: String) {
        let anchor = StableAnchor(target: .control(sourceID), boardRect: .zero, returnFocusID: FocusID(sourceID))
        context.routing.route(.openAdd(AddRequest(kind: .todo, todoID: todo.id, anchor: anchor)))
    }
    private static func id(_ key: String) -> UUID? { key.split(separator: ".").dropFirst().first.flatMap { UUID(uuidString: String($0)) } }
    override func layoutContent() {
        let count = snapshot.board.todos.filter(\.completed).count
        let collapsed = snapshot.board.settings.todosCompletedCollapsed
        let collapse = context.text(collapsed ? "todo.expand_done" : "todo.collapse_done", values: ["0": String(count)])
        let buttonWidth = count == 0 ? 0 : min(bounds.width * 0.67, (collapse as NSString).size(withAttributes: [.font: NativeFont.primary]).width + NativeSpace.lg)
        let collapseItem = NativeRenderItem(id: "todos.collapse", rect: CGRect(x: bounds.width - NativeSpace.md - buttonWidth, y: NativeSpace.sm, width: buttonWidth, height: NativeSize.toolbarHeight), label: collapse, kind: .button)
        let title = NativeRenderItem(id: "todos.title", rect: isCompactStep ? titleRect : CGRect(x: NativeSpace.md, y: NativeSpace.sm, width: max(0, bounds.width - buttonWidth - NativeSpace.xxl), height: NativeSize.toolbarHeight), label: context.text(titleKey), kind: .text)
        updateHeader([title] + (isCompactStep ? addItems() : count == 0 ? [] : [collapseItem]) + statusItems())
        let values = snapshot.board.todos.filter { !$0.completed } + (collapsed ? [] : snapshot.board.todos.filter(\.completed))
        let columns = variant == .wide ? 2 : 1
        let width = scroll.contentSize.width / CGFloat(columns)
        let rowHeight = isCompactStep ? (stepMetrics.listRow?.height ?? NativeSize.compactTarget) : NativeSize.toolbarHeight
        let gap = isCompactStep ? (stepMetrics.listRow?.gap ?? 0) : 0
        var items: [NativeRenderItem] = []
        let compactToggleHeight: CGFloat = isCompactStep && count > 0 ? NativeSize.compactTarget + stepMetrics.itemGap : 0
        if compactToggleHeight > 0 {
            var item = collapseItem; item.rect = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: NativeSize.compactTarget)
            items.append(item)
        }
        contentCanvas.fonts = [:]; contentCanvas.struck = []; contentCanvas.displayText = [:]; contentCanvas.wrappedText = [:]
        for (index, value) in values.enumerated() {
            let key = "todo.\(value.id)"
            let x = CGFloat(index % columns) * width, y = compactToggleHeight + NativeSpace.xs + CGFloat(index / columns) * (rowHeight + gap)
            let pending = context.presentation.state.pending.contains { $0.affected.contains(.todo(value.id)) }
            items.append(NativeRenderItem(id: key + ".check", rect: CGRect(x: x, y: y, width: NativeSize.compactTarget, height: rowHeight), label: value.title, kind: .checkBox, enabled: !pending, checked: value.completed))
            contentCanvas.displayText[key + ".check"] = ""
            var detail: [String] = []
            if let due = value.dueDate {
                let dateKey = due < snapshot.clock.today && !value.completed ? "todo.due_overdue" : due == snapshot.clock.today ? "todo.due_today" : "todo.due_on"
                detail.append(context.text(dateKey, values: ["0": due.description]))
            }
            if let rule = value.recurrence { detail.append(context.text("todo.every_" + rule.frequency.rawValue, values: ["0": String(rule.interval)])) }
            let title = ([value.title] + detail).joined(separator: " · ")
            items.append(NativeRenderItem(id: key + ".title", rect: CGRect(x: x + NativeSize.compactTarget, y: y, width: max(0, width - NativeSize.compactTarget * 2), height: rowHeight), label: title, kind: .row, color: value.completed ? .textQuiet : .textPrimary))
            contentCanvas.fonts[key + ".title"] = isCompactStep ? stepMetrics.bodyFont : NativeFont.primary
            if value.completed { contentCanvas.struck.insert(key + ".title") }
            items.append(NativeRenderItem(id: key + ".delete", rect: CGRect(x: x + width - NativeSize.compactTarget, y: y, width: NativeSize.compactTarget, height: rowHeight), label: context.text("item.delete_label", values: ["0": value.title]), kind: .button, color: .textQuiet))
            contentCanvas.displayText[key + ".delete"] = "×"
        }
        if values.isEmpty { items.append(NativeRenderItem(id: "todos.empty", rect: CGRect(x: 0, y: compactToggleHeight + NativeSpace.sm, width: scroll.contentSize.width, height: NativeSize.toolbarHeight), label: context.text(snapshot.board.todos.isEmpty ? "todo.empty_new" : "todo.empty"), kind: .text, color: .textQuiet)) }
        var height = compactToggleHeight + CGFloat((values.count + columns - 1) / columns) * (rowHeight + gap) + NativeSpace.sm
        if values.isEmpty { height += NativeSize.toolbarHeight }
        let status = contentStatusItems(at: height); items += status
        height = max(height, status.map(\.rect.maxY).max() ?? height)
        contentCanvas.frame.size = CGSize(width: scroll.contentSize.width, height: max(scroll.contentSize.height, height))
        contentCanvas.update(items: items)
    }
}
