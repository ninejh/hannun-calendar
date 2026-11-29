import Foundation

/// Stable stored colors, chosen only when a new project is submitted.
enum ProjectPalette {
    static let colors = ["0F734C", "6F42C1", "8E5900", "BE2B3A", "A64918", "126A9F", "A4376C", "1C5ED2"]
    static func next(among projects: [Project]) -> String {
        let counts = projects.reduce(into: [String: Int]()) { result, project in
            result[project.colorHex.trimmingCharacters(in: CharacterSet(charactersIn: "#")).uppercased(), default: 0] += 1
        }
        return colors.min { counts[$0, default: 0] < counts[$1, default: 0] } ?? colors[0]
    }
}

@MainActor final class BoardViewModel: BoardPresentation {
    private struct Entry {
        var id: UUID
        var command: BoardCommand?
        var affected: [AffectedID]
        var phase: PendingPhase = .running
        var undoSource: UUID? = nil
        var inverse: PreviewInverse? = nil
        var eventInverse: EventPreviewInverse? = nil
        var failure: AppFailure? = nil
        var notesGeneration: Int? = nil
        var fallbackAgenda: AgendaFallback? = nil
        var feedback: PresentationFeedback? = nil
        var previousPreference: Bool? = nil
        var focusAdmittedAt: Instant? = nil
        var calendarReadOrder: Int? = nil
        // Only native-generated scheduling nonces touched by this projection; never a board cache.
        var projectionSchedules: [UUID: UUID] = [:]
    }
    private struct AgendaFallback {
        let day: DateOnly
        let anchor: PresentationAnchor?
        let request: UUID
    }
    private struct UndoPreview {
        var source: UUID
        // Undo outlives the source pending entry after ACK; keep its original targets here.
        var affected: [AffectedID]
        var inverse: PreviewInverse?
        var eventInverse: EventPreviewInverse? = nil
        var deadline: Int64
        var requested = false
    }
    static let pendingLimit = 128
    static let recoveryLimit = 32
    private let application: any BoardApplication
    private let scheduler: any PresentationScheduler
    private var stepCandidates: [LayoutStepCandidate] = []
    private var stepCandidateBase: BoardLayout?
    private var base: BoardSnapshot
    private var lastPublishedEnvironment: EnvironmentSnapshot
    private(set) var state: PresentationState
    private var entries: [Entry] = []
    private var recovery: [Entry] = []
    private var handles: [UUID: OperationHandle] = [:]
    private var observers: [(UUID, @MainActor (PresentationChange) -> Void)] = []
    private var reconciling: Set<UUID> = []
    private var observation: ObservationToken?
    private var notesTimer: ObservationToken?
    private var toastTimer: ObservationToken?
    private var undoPreview: UndoPreview?
    private var notesGeneration = 0
    private var retainedNotes: RetainedEditingSession?
    private(set) var restoredNotes: RetainedDraftEntry?
    private var retainedForms: [DraftKey: RetainedEditingSession] = [:]
    private var displacedRetainedForms: [UUID: RetainedEditingSession] = [:]
    private var latestRetainedNotesHandle: (handle: OperationHandle, reference: RetainedDraftReference)?
    private(set) var keptDrafts: [RetainedDraftEntry] = []
    private var settlingKeptDrafts: Set<RetainedDraftReference> = []
    private var retainedCreateOperations: [RetainedDraftReference: UUID] = [:]
    private var retainedCreateAdmissionOpen = true
    var onReviewRetainedDraft: (@MainActor (RetainedDraftEntry, RetainedDraftIssue?) -> Void)?
    var onRequestDiscardRetainedDraft: (@MainActor (RetainedDraftReference) -> Void)?
    var onKeptDraftsChanged: (@MainActor () -> Void)?
    var onSettleRetainedDraft: (@MainActor (RetainedDraftReference, RetainedDraftResolution) async -> RetainedDraftWriteResult)?
    var lookupRetainedEventSource: (@MainActor (RetainedEventSource, RetainedEventBaseline) async -> Result<EventRecord, AppFailure>)?
    var markRetainedCreateSubmitted: (@MainActor (RetainedDraftReference, UUID) async -> RetainedDraftWriteResult)?
    var recordRetainedCreateOutcome: (@MainActor (RetainedDraftReference, UUID, RetainedDraftSubmission) async -> RetainedDraftWriteResult)?
    private var disposed = false
    private var seenActions: [UUID] = []
    private var agendaRequest: UUID?
    private struct CalendarReadError {
        var order: Int
        var canRetire: Bool
        var previousError: AppFailure?
    }
    private var calendarReadOrder = 0
    private var successfulCalendarReadOrder = 0
    private var calendarReadError: CalendarReadError?
    /// Diagnostic count has no payload exposure; recovery/unknown are deliberately included.
    var retainedIntentCount: Int { entries.count + recovery.count }

    init(application: any BoardApplication, scheduler: any PresentationScheduler = RunLoopPresentationScheduler()) {
        self.application = application; self.scheduler = scheduler; base = application.current
        lastPublishedEnvironment = base.environment
        let today = base.clock.today
        state = PresentationState(snapshot: base, view: PresentationViewState(month: DateOnly(String(format: "%04d-%02d-01", today.year, today.month))!, selectedDay: today))
        observation = application.observe { [weak self] update in self?.receive(update) }
    }
    /// Initial read has no mutation handle; the composition root can await this before UI ready.
    @discardableResult func load(_ range: DisplayRange?) async -> CommandReceipt {
        guard !disposed else { return .failure(AppFailure(code: .staleSession), snapshot: nil) }
        state.activity.loading = true; setError(nil); publish([.activity, .error])
        let receipt = await application.load(range)
        if let snapshot = receipt.snapshot { accept(snapshot) } else { accept(application.current) }
        if case .failure(let failure, _) = receipt { setError(failure) }
        state.activity.loading = false; rebuild(); publish([.activity, .board, .calendar, .error])
        return receipt.compact
    }
    func subscribe(_ receive: @escaping @MainActor (PresentationChange) -> Void) -> ObservationToken {
        let id = UUID(); observers.append((id, receive))
        receive(PresentationChange(domains: [.board, .calendar, .clock, .environment, .external, .view, .drafts, .pending, .activity, .toast, .error]))
        return ObservationToken { [weak self] in self?.observers.removeAll { $0.0 == id } }
    }
    func setDraft(_ key: DraftKey, value: DraftValue) {
        guard !disposed else { return }
        state.drafts[key] = value
        if key == .notes {
            if let draft = value.textValue, !draft.isComposing {
                let fields = RetainedDraftFields.notes(.init(text: draft.text))
                if retainedNotes == nil {
                    retainedNotes = RetainedEditingSession(target: .notes, fields: .notes(.init(text: base.board.notes)))
                }
                retainedNotes?.fields = fields
            }
            notesGeneration += 1
            scheduleNotes()
        }
        publish([.drafts], affected: key == .notes ? [.notes] : [])
    }
    func clearDraft(_ key: DraftKey) {
        state.drafts.removeValue(forKey: key)
        retainedForms.removeValue(forKey: key)
        if key == .notes { retainedNotes = nil; restoredNotes = nil }
        publish([.drafts])
    }
    func retainedForm(_ key: DraftKey) -> RetainedEditingSession? { retainedForms[key] }
    func keepRetainedForm(_ form: RetainedEditingSession, for key: DraftKey) {
        if let previous = retainedForms[key], previous.id != form.id, previous.captured != nil {
            displacedRetainedForms[previous.id] = previous
        }
        displacedRetainedForms.removeValue(forKey: form.id)
        retainedForms[key] = form
    }
    func restoreRetainedForm(_ entry: RetainedDraftEntry, for key: DraftKey) {
        let existing = (Array(retainedForms.values) + Array(displacedRetainedForms.values)).first { $0.restored == entry.reference }
        keepRetainedForm(existing ?? RetainedEditingSession(restoring: entry), for: key)
    }
    func latestKeptDraft(_ stored: RetainedDraftEntry) -> RetainedDraftEntry {
        (Array(retainedForms.values) + Array(displacedRetainedForms.values)).first { $0.restored == stored.reference }?.restoredEntry ?? stored
    }
    func captureRetainedForms() -> [RetainedDraftEntry] {
        var drafts = displacedRetainedForms
        for form in retainedForms.values { drafts[form.id] = form }
        return drafts.values.compactMap(\.captured).sorted { $0.id.uuidString < $1.id.uuidString } + [captureRetainedNotes()].compactMap { $0 }
    }
    func retainedDraftDrainHandles() -> [(handle: OperationHandle, reference: RetainedDraftReference)] {
        retainedForms.values.compactMap(\.drainHandle) + displacedRetainedForms.values.compactMap(\.drainHandle) + [latestRetainedNotesHandle].compactMap { $0 }
    }
    func installKeptDrafts(_ entries: [RetainedDraftEntry]) {
        keptDrafts = entries
        onKeptDraftsChanged?()
    }
    @discardableResult func reviewKeptDraft(_ identity: RetainedDraftIdentity) -> Bool {
        guard let entry = keptDrafts.first(where: { $0.identity == identity }), let onReviewRetainedDraft else { return false }
        onReviewRetainedDraft(entry, nil)
        return true
    }
    func retainedDraftIssue(_ draft: RetainedDraftEntry) -> RetainedDraftIssue? { draft.localIssue(in: application.current) }
    func checkRetainedEvent(_ entry: RetainedDraftEntry) async -> Result<EventRecord, AppFailure> {
        guard case .event(let source) = entry.target, case .event(let baseline) = entry.baseline,
              let lookupRetainedEventSource else { return .failure(AppFailure(code: .calendarUnavailable)) }
        return await lookupRetainedEventSource(source, baseline)
    }
    var retainedOriginalSnapshot: BoardSnapshot { application.current }
    var retainedEventProvider: RetainedEventProvider {
        ((application as? NativeBoardApplication).map { $0.configuration.adapterMode == .fake } ?? true) ? .synthetic : .eventKit
    }
    func canSaveRetained(_ form: RetainedEditingSession?) -> Bool {
        guard let entry = form?.restoredEntry else { return true }
        guard let issue = retainedDraftIssue(entry) else { return true }
        onReviewRetainedDraft?(entry, issue)
        return false
    }
    func closeRetainedCreateAdmission() { retainedCreateAdmissionOpen = false }
    func admitRetainedCreate(_ form: RetainedEditingSession, command: BoardCommand, feedback: PresentationFeedback? = nil,
                             isCurrent: @MainActor () -> Bool) async -> Result<OperationHandle, AppFailure> {
        let failure = AppFailure(code: .storageWriteFailed, messageKey: "error.storage_write_failed", retryable: true)
        guard !disposed, retainedCreateAdmissionOpen, form.needsCreateMark,
              let reference = form.restored, let entry = form.restoredEntry,
              retainedDraftIssue(entry) == nil, !settlingKeptDrafts.contains(reference),
              retainedCreateOperations[reference] == nil,
              let markRetainedCreateSubmitted, let recordRetainedCreateOutcome else { return .failure(failure) }
        let id = UUID(), generation = form.generation
        retainedCreateOperations[reference] = id
        form.markCreate(id)
        let mark = await markRetainedCreateSubmitted(reference, id)
        guard mark == .done else {
            if case .failed = mark { form.clearCreateMark() }
            retainedCreateOperations.removeValue(forKey: reference)
            return .failure(failure)
        }
        if !disposed, retainedCreateAdmissionOpen, isCurrent(), generation == form.generation,
           retainedDraftIssue(entry) == nil, let handle = submit(command, feedback: feedback, operationID: id) {
            form.begin(handle)
            return .success(handle)
        }
        if await recordRetainedCreateOutcome(reference, id, .notCommitted) == .done { form.clearCreateMark() }
        retainedCreateOperations.removeValue(forKey: reference)
        return .failure(failure)
    }
    func finishRetainedSave(_ form: RetainedEditingSession?, operation: UUID, receipt: CommandReceipt) {
        guard let form else { return }
        let reference = form.restored
        let marked = reference.flatMap { retainedCreateOperations[$0] } == operation
        if marked, let reference {
            retainedCreateOperations.removeValue(forKey: reference)
            if case .failure(let failure, _) = receipt, failure.committed == .no {
                let record = recordRetainedCreateOutcome
                Task { [weak self] in
                    guard let self else { return }
                    self.retainedCreateOperations[reference] = operation
                    let outcome = await record?(reference, operation, .notCommitted)
                    self.retainedCreateOperations.removeValue(forKey: reference)
                    if outcome == .done { form.finish(operation, receipt: receipt) }
                }
                return
            }
        }
        let board = application.current.board
        let createdLocalBaseline: RetainedDraftFields? = switch (form.target, form.fields) {
        case (.new, .subscription): board.subscriptions.first { $0.id == form.id }?.retainedFields
        case (.new, .todo): board.todos.first { $0.id == form.id }?.retainedFields
        case (.new, .habit): board.habits.first { $0.id == form.id }.map { .habit(.init(title: $0.title)) }
        default: nil
        }
        let confirmed = form.finish(operation, receipt: receipt, eventProvider: retainedEventProvider,
                                    createdLocalBaseline: createdLocalBaseline)
        guard let reference else { return }
        if marked, case .success(.eventSaved(let saved), _) = receipt, saved.metadataStatus == .failed,
           let recordRetainedCreateOutcome {
            let source = saved.savedEvent.retainedSource(provider: retainedEventProvider)
            Task { _ = await recordRetainedCreateOutcome(reference, operation, .metadataFailed(operationID: operation, eventSource: source)) }
        }
        if confirmed { settleKeptDraft(reference, resolution: .saved) }
    }
    func settleKeptDraft(_ reference: RetainedDraftReference, resolution: RetainedDraftResolution) {
        guard retainedCreateOperations[reference] == nil, keptDrafts.contains(where: { $0.reference == reference }),
              settlingKeptDrafts.insert(reference).inserted else { return }
        let write = onSettleRetainedDraft
        let store = (application as? NativeBoardApplication)?.retainedDrafts
        Task { [weak self] in
            let result: RetainedDraftWriteResult
            if let write { result = await write(reference, resolution) }
            else if let store { result = await store.settle(reference, resolution: resolution) }
            else { result = .done }
            guard let self, !self.disposed else { return }
            self.settlingKeptDrafts.remove(reference)
            if result == .done || resolution == .saved {
                self.keptDrafts.removeAll { $0.reference == reference }
                if resolution == .discarded {
                    let keys = self.retainedForms.filter { $0.value.restored == reference }.map(\.key)
                    for key in keys { self.clearDraft(key) }
                    self.displacedRetainedForms = self.displacedRetainedForms.filter { $0.value.restored != reference }
                    if self.restoredNotes?.reference == reference { self.clearDraft(.notes) }
                }
            }
            self.onKeptDraftsChanged?()
        }
    }
    func captureRetainedNotes() -> RetainedDraftEntry? { retainedNotes?.captured }
    @discardableResult func restoreRetainedNotes(_ entry: RetainedDraftEntry) -> Bool {
        guard case .notes(let fields) = entry.fields, state.drafts[.notes] == nil,
              case .fields(.notes(let baseline)) = entry.baseline, base.board.notes == baseline.text,
              entry.submission == .unsubmitted || entry.submission == .notCommitted else { return false }
        notesTimer?.cancel(); notesTimer = nil
        restoredNotes = entry; retainedNotes = RetainedEditingSession(restoring: entry)
        notesGeneration += 1
        state.drafts[.notes] = .text(TextDraft(text: fields.text))
        publish([.drafts], affected: [.notes])
        return true
    }
    func saveRetainedNotes() -> OperationHandle? {
        guard restoredNotes != nil, canSaveRetained(retainedNotes) else { return nil }
        return startNotes(explicit: true)
    }
    @discardableResult func send(_ intent: UserIntent) -> OperationHandle? {
        guard !disposed else { return nil }
        switch intent {
        case .beginStepPreview(let split, let viewport): beginStepPreview(split, viewport: viewport); return nil
        case .previewStep(let step): previewStep(step); return nil
        case .commitStepPreview: return commitStepPreview()
        case .cancelStepPreview: cancelStepPreview(); return nil
        case .edit(let edit, let undoable, let feedback): return submit(.edit(edit, undoable: undoable), feedback: feedback)
        case .command(let command, let feedback): return submit(command, feedback: feedback)
        case .undo: return requestUndo()
        case .retry(let id):
            guard !entries.contains(where: { $0.id == id }), let i = recovery.firstIndex(where: { $0.id == id }),
                  recovery[i].failure?.committed == .no, (recovery[i].failure?.retryable == true || recovery[i].failure?.code == .boardConflict),
                  let command = recovery[i].command else { return nil }
            if case .edit(.layout(.place(let item, let rect)), _) = command {
                do { try GridResolver.validate(item, rect: rect, in: state.snapshot.board.layout) }
                catch let error as GridValidationError {
                    let reason: String = switch error { case .hidden: "hidden"; case .bounds: "bounds"; case .minimum: "minimum"; case .collision: "collision"; case .missing: "missing" }
                    setError(AppFailure(code: .validationFailed, field: .gridLayout(item), messageKey: "error.grid." + reason))
                    publish([.error]); return nil
                } catch { setError(AppFailure(code: .validationFailed)); publish([.error]); return nil }
                if state.snapshot.board.layout.placements[item] == rect { return nil }
            }
            let feedback = recovery[i].feedback
            recovery.remove(at: i)
            if case .edit(.notes, _) = command { return startNotes() }
            return submit(command, feedback: feedback)
        case .reconcile(let id): reconcile(id); return nil
        case .selectDay(let day): agendaRequest = nil; state.view.selectedDay = day; state.view.followingToday = false
        case .followToday: agendaRequest = nil; state.view.selectedDay = base.clock.today; state.view.followingToday = true; state.view.month = month(of: base.clock.today)
        case .movePeriod(let delta):
            agendaRequest = nil
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            if state.view.mode == .week {
                let offset = delta.multipliedReportingOverflow(by: 7)
                if !offset.overflow, let day = state.view.selectedDay.addingDays(offset.partialValue) {
                    state.view.selectedDay = day; state.view.month = month(of: day)
                }
            } else {
                let value = state.view.month.date(in: calendar.timeZone)
                if let date = calendar.date(byAdding: .month, value: delta, to: value), let day = DateOnly(date: date, timeZone: calendar.timeZone) { state.view.month = month(of: day) }
            }
            state.view.followingToday = false
        case .setMode(let mode): agendaRequest = nil; state.view.mode = mode
        case .searchQuery(let query): state.view.query = query
        case .overlayOpen(let route): agendaRequest = nil; state.view.overlay = route
        case .revealAgenda(let day, let anchor, let presentsFallback):
            let request = UUID()
            agendaRequest = request
            state.view.selectedDay = day; state.view.followingToday = false; publish([.view])
            let fallback = presentsFallback ? AgendaFallback(day: day, anchor: anchor, request: request) : nil
            return submit(.edit(.panel(.revealAgenda), undoable: true), fallbackAgenda: fallback)
        }
        publish([.view]); return nil
    }
    private func clearStepPreview() {
        state.view.stepPreview = nil; stepCandidates = []; stepCandidateBase = nil
    }
    private func beginStepPreview(_ split: LayoutSplit, viewport: LayoutViewport) {
        let previous = state.snapshot.board.layout
        clearStepPreview(); rebuild()
        let layout = state.snapshot.board.layout
        guard let candidates = try? LayoutStepResolver.candidates(layout: layout, split: split, viewport: viewport) else {
            setError(AppFailure(code: .validationFailed)); publish([.board, .view, .error]); return
        }
        stepCandidates = candidates; stepCandidateBase = layout
        state.view.stepPreview = LayoutStepPreview(split: split, viewport: viewport, startingLayout: layout, step: layout.steps[split], layout: layout)
        publish(previous == layout ? [.view] : [.board, .view])
    }
    private func previewStep(_ step: PanelSizeStep) {
        guard var preview = state.view.stepPreview, preview.step != step,
              let candidate = stepCandidates.first(where: { $0.step == step }) else { return }
        preview.step = step; preview.layout = candidate.layout
        state.view.stepPreview = preview; state.snapshot.board.layout = candidate.layout
        publish([.board, .view], affected: Set(SlotID.allCases.map { .slot($0) }))
    }
    private func commitStepPreview() -> OperationHandle? {
        guard let preview = state.view.stepPreview else { return nil }
        clearStepPreview(); rebuild()
        return submit(.edit(.layout(.setStep(preview.split, preview.step, viewport: preview.viewport)), undoable: false), didEndStepPreview: true)
    }
    private func cancelStepPreview() {
        guard state.view.stepPreview != nil else { return }
        let previous = state.snapshot.board.layout
        clearStepPreview(); rebuild()
        publish(previous == state.snapshot.board.layout ? [.view] : [.board, .view])
    }
    private func rebaseStepPreview() {
        guard var preview = state.view.stepPreview else { return }
        let current = state.snapshot.board.layout
        guard current.slots == preview.startingLayout.slots, current.hiddenSlots == preview.startingLayout.hiddenSlots else {
            clearStepPreview(); return
        }
        if stepCandidateBase != current {
            guard let candidates = try? LayoutStepResolver.candidates(layout: current, split: preview.split, viewport: preview.viewport) else {
                clearStepPreview(); return
            }
            stepCandidates = candidates; stepCandidateBase = current
        }
        guard let candidate = stepCandidates.first(where: { $0.step == preview.step }) else { clearStepPreview(); return }
        preview.layout = candidate.layout; state.view.stepPreview = preview; state.snapshot.board.layout = candidate.layout
    }
    private func month(of day: DateOnly) -> DateOnly { DateOnly(String(format: "%04d-%02d-01", day.year, day.month))! }
    private func submit(_ originalCommand: BoardCommand, feedback explicitFeedback: PresentationFeedback? = nil, fallbackAgenda: AgendaFallback? = nil, notesGeneration: Int? = nil, didEndStepPreview: Bool = false, operationID: UUID? = nil) -> OperationHandle? {
        // Calendar and accounts share the same permission request, even in one turn.
        if case .connect = originalCommand, let active = entries.first(where: { if case .connect = $0.command { true } else { false } }) {
            return handles[active.id]
        }
        var endedStepPreview = didEndStepPreview
        var command = originalCommand
        if case .edit(let edit, _) = command, BoardPreview.resizesLayout(edit) {
            if state.view.stepPreview != nil { clearStepPreview(); rebuild(); endedStepPreview = true }
            let unchanged: Bool
            switch edit {
            case .layout(.setStep(let split, let step, let viewport)):
                unchanged = (try? LayoutStepResolver.resolve(layout: state.snapshot.board.layout, split: split, step: step, viewport: viewport)) == state.snapshot.board.layout
            case .layout(.reset):
                var restored = state.snapshot.board.layout; restored.resetSizes(); unchanged = restored == state.snapshot.board.layout
            default: unchanged = false
            }
            if unchanged { if endedStepPreview { publish([.board, .view]) }; return nil }
            command = .edit(edit, undoable: false)
        }
        guard entries.count < Self.pendingLimit else {
            setError(AppFailure(code: .busyRetry, messageKey: "error.busy_retry", retryable: true))
            publish(endedStepPreview ? [.board, .view, .error] : [.error]); return nil
        }
        let id = operationID ?? UUID(), context = OperationContext(id: id, sessionID: base.sessionID, baseRevision: base.boardRevision)
        let edit: BoardEdit?; let undoable: Bool
        if case .edit(let value, let undo) = command { edit = value; undoable = undo }
        else {
            edit = nil
            switch command {
            case .saveEvent(.metadataOnly): undoable = false
            case .saveEvent(.calendarCreate(let draft, _)): undoable = draft.recurrence == nil
            case .saveEvent, .notification: undoable = true
            default: undoable = false
            }
        }
        let affected: [AffectedID]
        if let edit { affected = BoardPreview.affected(edit) }
        else {
            switch command {
            case .saveEvent(.calendarEdit(let identity, _, _, _)), .saveEvent(.metadataOnly(let identity, _)): affected = [.event(identity.id)]
            case .deleteEvent(let identity, _): affected = [.event(identity.id)]
            case .saveEvent(.calendarCreate): affected = [.event("pending:" + id.uuidString.lowercased())]
            case .notification(.subscription(let id), _): affected = [.subscription(id)]
            case .notification(.focus, _), .setLogin, .focus: affected = [.settings]
            default: affected = []
            }
        }
        let defaults = defaultFeedback(command)
        let feedback = explicitFeedback ?? defaults
        var previousPreference: Bool?
        if case .notification(let target, _) = command {
            switch target { case .focus: previousPreference = state.snapshot.board.settings.focus.notifyOnFinish
            case .subscription(let id): previousPreference = state.snapshot.board.subscriptions.first { $0.id == id }?.notify }
        }
        var projected = state.snapshot
        apply(command, operationID: id, to: &projected)
        let projectionSchedules = Dictionary(uniqueKeysWithValues: projected.board.subscriptions.compactMap { value -> (UUID, UUID)? in
            state.snapshot.board.subscriptions.first(where: { $0.id == value.id })?.scheduleID == value.scheduleID ? nil : (value.id, value.scheduleID)
        })
        if undoable {
            let deadline = base.clock.continuousMilliseconds.addingReportingOverflow(8000)
            var eventInverse: EventPreviewInverse?
            if case .saveEvent(let input) = command { eventInverse = EventPreviewInverse(input: input, operationID: id, before: state.snapshot.calendar, after: projected.calendar) }
            undoPreview = UndoPreview(source: id, affected: affected, inverse: PreviewInverse(before: state.snapshot.board, after: projected.board), eventInverse: eventInverse, deadline: deadline.overflow ? Int64.max : deadline.partialValue)
            state.toast = PresentationToast(source: id, messageKey: feedback.messageKey, values: feedback.values, continuousDeadlineMilliseconds: undoPreview!.deadline, undoable: true, showsUndoAction: defaults.showsUndoAction || feedback.showsUndoAction)
            toastTimer?.cancel(); toastTimer = scheduler.schedule(after: 8) { [weak self] in self?.expireToast(hideFeedback: true) }
        } else if case .saveEvent(.calendarCreate(let draft, _)) = command, draft.recurrence != nil {
            undoPreview = nil
            let deadline = base.clock.continuousMilliseconds.addingReportingOverflow(8000)
            state.toast = PresentationToast(source: id, messageKey: feedback.messageKey, values: feedback.values, continuousDeadlineMilliseconds: deadline.overflow ? Int64.max : deadline.partialValue, undoable: false)
            toastTimer?.cancel(); toastTimer = scheduler.schedule(after: 8) { [weak self] in self?.expireToast(hideFeedback: true) }
        }
        let focusAdmittedAt: Instant?
        if case .focus = command { focusAdmittedAt = base.clock.now } else { focusAdmittedAt = nil }
        let readOrder: Int?
        switch command {
        case .connect, .refresh: calendarReadOrder += 1; readOrder = calendarReadOrder
        default: readOrder = nil
        }
        entries.append(Entry(id: id, command: command, affected: affected, notesGeneration: notesGeneration, fallbackAgenda: fallbackAgenda, feedback: feedback, previousPreference: previousPreference, focusAdmittedAt: focusAdmittedAt, calendarReadOrder: readOrder, projectionSchedules: projectionSchedules))
        setError(nil); rebuild()
        // Application ledger admission occurs in this same turn, before any await.
        let handle = application.submit(command, context: context); handles[id] = handle
        watch(handle)
        var domains: Set<PresentationDomain> = [.board, .pending, .activity, .toast, .error]
        if endedStepPreview { domains.insert(.view) }
        publish(domains, affected: Set(affected)); return handle
    }
    private func watch(_ handle: OperationHandle) {
        Task { @MainActor [weak self] in
            let receipt = await handle.settled.value
            self?.settle(handle.id, receipt: receipt)
        }
    }
    private func requestUndo() -> OperationHandle? {
        expireToast()
        guard var undo = undoPreview, !undo.requested, undo.deadline > base.clock.continuousMilliseconds else { return nil }
        undo.requested = true; undoPreview = undo; state.toast?.undoable = false
        let context = OperationContext(id: UUID(), sessionID: base.sessionID, baseRevision: base.boardRevision)
        entries.append(Entry(id: context.id, command: nil, affected: undo.affected, undoSource: undo.source, inverse: undo.inverse, eventInverse: undo.eventInverse))
        let handle = application.requestUndo(source: undo.source, context: context); handles[handle.id] = handle
        rebuild(); watch(handle); publish([.board, .pending, .toast]); return handle
    }
    @discardableResult func reconcile(_ id: UUID) -> Result<OperationStatus, AppFailure>? {
        // Publishing an error synchronously can notify a subscriber that is already
        // reconciling this operation. The nested lookup has no safe new result.
        guard reconciling.insert(id).inserted else { return nil }
        defer { reconciling.remove(id) }
        let result = application.result(of: id, sessionID: base.sessionID)
        if entries.contains(where: { entry in
            guard entry.id == id, entry.phase == .unknown, let command = entry.command else { return false }
            if case .deleteEvent = command { return true }; return false
        }) { return result }
        switch result {
        case .success(.completed(let receipt)): settle(id, receipt: receipt)
        case .success(.notFound):
            // Only proven non-admission is safe to offer as a new explicit retry.
            settle(id, receipt: .failure(AppFailure(code: .busyRetry, retryable: true), snapshot: nil))
        case .success(.retired):
            setError(AppFailure(code: .requestRetired, committed: .unknown))
            publish([.error]) // Re-read can update base but cannot prove an EventKit create did not happen.
        case .failure(let error): setError(error); publish([.error])
        case .success(.pending): break
        }
        return result
    }
    private func setError(_ error: AppFailure?) {
        state.lastError = error; calendarReadError = nil
    }
    private func receiveFailure(_ error: AppFailure, from entry: Entry) {
        guard let order = entry.calendarReadOrder, error.committed == .no,
              error.code == .calendarUnavailable || error.code == .calendarPermission else {
            setError(error); return
        }
        // Keep the latest read failure even when an older operation settles last.
        if let current = calendarReadError, current.order > order { return }
        // Only the reproduced retryable read/connect failure is eligible. Writes,
        // warnings, unknown outcomes and explicit unrelated message keys never are.
        let canRetire = error.code == .calendarUnavailable && error.retryable &&
            (error.messageKey == "error.generic" || error.messageKey == "error.calendar_unavailable")
        if canRetire, order < successfulCalendarReadOrder { return }
        let previousError: AppFailure?
        if let current = calendarReadError { previousError = current.previousError }
        else { previousError = state.lastError }
        setError(error)
        calendarReadError = CalendarReadError(order: order, canRetire: canRetire, previousError: previousError)
    }
    private func receiveCalendarSuccess(_ result: CommandResult, from entry: Entry) {
        guard let order = entry.calendarReadOrder, base.calendarAuthorization == .authorized,
              base.calendarRefreshedAt != nil else { return }
        switch result { case .connected, .refreshed: break; default: return }
        successfulCalendarReadOrder = max(successfulCalendarReadOrder, order)
        if let error = calendarReadError, error.canRetire, error.order < successfulCalendarReadOrder {
            // Restore an independent failure that the superseded read temporarily
            // covered, including an event-write or partial-success warning.
            setError(error.previousError)
        }
    }
    private func settle(_ id: UUID, receipt: CommandReceipt) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        if let snapshot = receipt.snapshot { accept(snapshot) }
        else { accept(application.current) }
        var entry = entries[i]
        if case .edit(.notes(let text), _) = entry.command {
            let confirmed = retainedNotes?.finish(id, receipt: receipt) == true
            if confirmed, let reference = restoredNotes?.reference { settleKeptDraft(reference, resolution: .saved) }
            if case .success = receipt { retainedNotes?.replaceBaseline(.notes(.init(text: text))) }
        }
        switch receipt {
        case .failure(let error, _):
            receiveFailure(error, from: entry); entry.failure = error
            if state.toast?.source == id, state.toast?.undoable == false { state.toast = nil; toastTimer?.cancel(); toastTimer = nil }
            if error.committed == .unknown {
                entries[i].phase = .unknown; entries[i].failure = error
                rebuild(); publish([.pending, .error], affected: Set(entry.affected)); return
            }
            if error.committed == .yes, case .edit(let edit, _) = entry.command { BoardPreview.apply(edit, to: &base.board, clock: base.clock, calendar: base.calendar, projectionSchedules: entry.projectionSchedules) }
            if error.committed == .no {
                if undoPreview?.source == id { undoPreview = nil; state.toast = nil }
                if error.retryable || error.code == .boardConflict { recovery.append(entry); if recovery.count > Self.recoveryLimit { recovery.removeFirst() } }
            }
            if let fallback = entry.fallbackAgenda, agendaRequest == fallback.request {
                agendaRequest = nil
                state.view.overlay = .agenda(fallback.day, fallback.anchor)
            }
        case .success(let result, _):
            receiveCalendarSuccess(result, from: entry)
            if case .edit(.notes(let saved), _) = entry.command,
               entry.notesGeneration == notesGeneration, state.drafts[.notes]?.textValue?.text == saved {
                state.drafts.removeValue(forKey: .notes); retainedNotes = nil; restoredNotes = nil
            }
            if state.toast?.source == id {
                if case .eventSaved(let saved) = result {
                    let movingEvent = entry.feedback?.messageKey == "toast.event_moved"
                    state.toast?.messageKey = saved.warning == nil ? (movingEvent ? "toast.event_moved" : "toast.event_saved") : "error.partial_eventkit"
                    state.toast?.values["calendar"] = saved.savedEvent.item.calendarTitle
                    undoPreview?.eventInverse?.after = saved.savedEvent
                } else {
                    state.toast?.messageKey = entry.feedback?.messageKey == "toast.event_saving" ? "success.label" : entry.feedback?.messageKey ?? "success.label"
                }
            }
            if case .eventSaved(let saved) = result {
                setError(saved.warning)
                for i in entries.indices where entries[i].undoSource == id { entries[i].eventInverse?.after = saved.savedEvent }
            }
            if case .eventDeleted(let deleted) = result, deleted.metadataStatus == .failed {
                setError(AppFailure(code: .storageWriteFailed, messageKey: "event.delete_partial", committed: .yes))
            }
            if case .notification(let result) = result, entry.previousPreference == result.enabled, state.toast?.source == id { state.toast = nil; undoPreview = nil }
            if case .undone(let result) = result { setError(result.warning) }
        }
        entries.removeAll { $0.id == id }; handles.removeValue(forKey: id)
        if let source = entry.undoSource, undoPreview?.source == source {
            undoPreview = nil
            if state.toast?.source == source { state.toast = nil }
        }
        rebuild(); publish([.board, .calendar, .pending, .activity, .drafts, .toast, .error, .view], affected: Set(entry.affected))
        if entry.affected.contains(.notes), entry.failure == nil, state.drafts[.notes] != nil { scheduleNotes() }
    }
    private func receive(_ update: BoardUpdate) {
        guard !disposed else { return }
        switch update {
        case .snapshot(let snapshot):
            guard accept(snapshot) else { return }; rebuild(); publish([.board, .calendar, .environment, .external])
        case .clock(let clock):
            base.clock = clock; state.snapshot.clock = clock
            if state.view.followingToday, state.view.selectedDay != clock.today { state.view.selectedDay = clock.today; state.view.month = month(of: clock.today); publish([.view]) }
            expireToast(); publish([.clock])
        case .environment(let environment): base.environment = environment; rebuild(); publish([.environment])
        case .external(let external):
            base.external = external
            if let summary = try? PanelMath.reduceSubscriptions(base.board.subscriptions, rates: external.rates.panelRates, metadata: base.panelMetadata, now: base.clock.now) { base.subscriptionSummary = summary }
            rebuild(); publish([.external])
        case .action(.openSettings(let id)):
            guard !seenActions.contains(id) else { return }; seenActions.append(id); if seenActions.count > 32 { seenActions.removeFirst() }
            agendaRequest = nil
            state.view.overlay = .settings; publish([.view])
        }
    }
    @discardableResult private func accept(_ snapshot: BoardSnapshot) -> Bool {
        guard snapshot.sessionID == base.sessionID, snapshot.sequence >= base.sequence, snapshot.boardRevision >= base.boardRevision else { return false }
        base = snapshot; return true
    }
    private func rebuild() {
        state.snapshot = base
        for entry in entries {
            if entry.undoSource != nil {
                entry.inverse?.apply(to: &state.snapshot.board)
                entry.eventInverse?.apply(to: &state.snapshot.calendar)
                continue
            }
            guard let command = entry.command else { continue }
            if case .focus = command {
                // A delayed handle must not replay a completed transition over a newer native state.
                switch application.result(of: entry.id, sessionID: base.sessionID) {
                case .success(.completed(.failure(let failure, _))) where failure.committed == .unknown: break
                case .success(.completed), .success(.retired): continue
                default: break
                }
            }
            apply(command, operationID: entry.id, focusAdmittedAt: entry.focusAdmittedAt, projectionSchedules: entry.projectionSchedules, to: &state.snapshot)
        }
        rebaseStepPreview()
        // Native resolved values are authoritative. Override only fields changed by pending writes/Undo.
        if state.snapshot.board.settings.appearance != base.board.settings.appearance {
            switch state.snapshot.board.settings.appearance {
            case .light: state.snapshot.environment.resolvedAppearance = .light
            case .dark: state.snapshot.environment.resolvedAppearance = .dark
            case .system: break
            }
        }
        if state.snapshot.board.settings.weekStart != base.board.settings.weekStart {
            switch state.snapshot.board.settings.weekStart {
            case .sunday: state.snapshot.environment.resolvedWeekStart = 1
            case .monday: state.snapshot.environment.resolvedWeekStart = 2
            case .system: break
            }
        }
        if state.snapshot.board.subscriptions != base.board.subscriptions,
           let summary = try? PanelMath.reduceSubscriptions(state.snapshot.board.subscriptions, rates: base.external.rates.panelRates, metadata: base.panelMetadata, now: base.clock.now) {
            state.snapshot.subscriptionSummary = summary
        }
        // Unsaved notes remain a draft and the projection, including during IME composition.
        if let notes = state.drafts[.notes]?.textValue { state.snapshot.board.notes = notes.text }
        state.pending = entries.map { entry in
            let kind: String
            if case .deleteEvent = entry.command { kind = "deleteEvent" }
            else if case .edit(.panel(.completeTodoOccurrence), _) = entry.command { kind = "todoCompletion" }
            else if case .edit(.panel(.updateTodo(_, let patch)), _) = entry.command, patch.completed != nil { kind = "todoCompletion" }
            else { kind = entry.undoSource == nil ? "command" : "undo" }
            return PendingOperation(id: entry.id, kind: kind, phase: entry.phase, affected: entry.affected)
        }
        state.activity.saving = entries.contains { !$0.affected.isEmpty }
        state.activity.refreshing = entries.contains { switch $0.command { case .refresh, .connect: true; default: false } }
    }
    private func scheduleNotes() {
        notesTimer?.cancel()
        guard restoredNotes == nil, state.drafts[.notes]?.textValue?.isComposing == false else { return }
        notesTimer = scheduler.schedule(after: 0.15) { [weak self] in _ = self?.startNotes() }
    }
    private func startNotes(explicit: Bool = false) -> OperationHandle? {
        notesTimer?.cancel(); notesTimer = nil
        guard restoredNotes == nil || explicit else { return nil }
        guard let draft = state.drafts[.notes]?.textValue, !draft.isComposing,
              !entries.contains(where: { $0.affected.contains(.notes) }) else { return nil }
        if draft.text == base.board.notes, !explicit {
            state.drafts.removeValue(forKey: .notes); retainedNotes = nil
            publish([.drafts], affected: [.notes]); return nil
        }
        recovery.removeAll { $0.affected.contains(.notes) }
        let handle = submit(.edit(.notes(draft.text), undoable: false), notesGeneration: notesGeneration)
        if let handle {
            retainedNotes?.begin(handle)
            latestRetainedNotesHandle = retainedNotes?.drainHandle
        }
        return handle
    }
    func flushNotes() async -> CommandReceipt {
        notesTimer?.cancel(); notesTimer = nil
        if state.drafts[.notes]?.textValue?.isComposing == true { return .failure(AppFailure(code: .busyRetry, field: .notes, messageKey: "notes.saving", retryable: true), snapshot: nil) }
        while let pending = entries.first(where: { $0.affected.contains(.notes) }) {
            guard pending.phase != .unknown, let handle = handles[pending.id] else { return .failure(AppFailure(code: .commitOutcomeUnknown, committed: .unknown), snapshot: nil) }
            let receipt = await handle.settled.value; settle(handle.id, receipt: receipt)
            if case .failure = receipt { return receipt.compact }
        }
        if restoredNotes != nil { return await application.flush() }
        if let handle = startNotes() {
            let receipt = await handle.settled.value; settle(handle.id, receipt: receipt)
            if case .failure = receipt { return receipt.compact }
            if state.drafts[.notes] != nil { return await flushNotes() }
        }
        // A refused admission is not a durable save, even if the native store itself flushes.
        if state.drafts[.notes] != nil {
            let failure = AppFailure(code: .busyRetry, field: .notes, messageKey: "notes.saving", retryable: true)
            setError(failure); publish([.error], affected: [.notes])
            return .failure(failure, snapshot: nil)
        }
        return await application.flush()
    }
    private func expireToast(hideFeedback: Bool = false) {
        guard let deadline = undoPreview?.deadline ?? state.toast?.continuousDeadlineMilliseconds else { return }
        let deadlineReached = base.clock.continuousMilliseconds >= deadline
        guard hideFeedback || deadlineReached else { return }
        state.toast = nil
        // The feedback timer can fire before the application publishes its continuous clock.
        if deadlineReached, undoPreview?.requested == false { undoPreview = nil }
        toastTimer?.cancel(); toastTimer = nil; publish([.toast])
    }
    private func apply(_ command: BoardCommand, operationID: UUID, focusAdmittedAt: Instant? = nil, projectionSchedules: [UUID: UUID] = [:], to snapshot: inout BoardSnapshot) {
        switch command {
        case .edit(let edit, _): BoardPreview.apply(edit, to: &snapshot.board, clock: snapshot.clock, calendar: snapshot.calendar, projectionSchedules: projectionSchedules)
        case .saveEvent(let input): EventPreview.apply(input, operationID: operationID, to: &snapshot)
        case .focus(let command): FocusPreview.apply(command, operationID: operationID, admittedAt: focusAdmittedAt ?? snapshot.clock.now, to: &snapshot)
        case .notification(let target, let enabled):
            switch target {
            case .focus: snapshot.board.settings.focus.notifyOnFinish = enabled; snapshot.notification.focusDesired = enabled
            case .subscription(let id):
                if let i = snapshot.board.subscriptions.firstIndex(where: { $0.id == id }) { snapshot.board.subscriptions[i].notify = enabled }
                if let i = snapshot.notification.subscriptions.firstIndex(where: { $0.id == id }) { snapshot.notification.subscriptions[i].desired = enabled }
            }
        default: break
        }
    }
    private func defaultFeedback(_ command: BoardCommand) -> PresentationFeedback {
        let key: String
        switch command {
        case .edit(.project(.delete), _): return PresentationFeedback(messageKey: "toast.project_deleted", showsUndoAction: true)
        case .edit(.countdown(.delete), _): return PresentationFeedback(messageKey: "toast.dday_deleted", showsUndoAction: true)
        case .edit(.project(.create), _): key = "toast.project_added"
        case .edit(.countdown(.create), _): key = "toast.countdown_added"
        case .edit(.panel(.deleteSubscription), _): return PresentationFeedback(messageKey: "toast.sub_deleted", showsUndoAction: true)
        case .edit(.panel(.deleteTodo), _): return PresentationFeedback(messageKey: "toast.todo_deleted", showsUndoAction: true)
        case .edit(.panel(.updateSubscription), _): return PresentationFeedback(messageKey: "toast.event_saving", showsUndoAction: true)
        case .edit(.panel(.deleteHabit), _): key = "toast.habit_deleted"
        case .edit(.eventProject, _): key = "toast.project_linked"
        case .edit(.pin(_, let pinned), _): key = pinned ? "toast.pinned" : "toast.unpinned"
        default: key = "toast.event_saving"
        }
        return PresentationFeedback(messageKey: key)
    }
    private func publish(_ domains: Set<PresentationDomain>, affected: Set<AffectedID> = []) {
        var domains = domains
        if state.snapshot.environment != lastPublishedEnvironment {
            domains.insert(.environment); lastPublishedEnvironment = state.snapshot.environment
        }
        let change = PresentationChange(domains: domains, affected: affected)
        for (_, observer) in observers { observer(change) }
    }
    /// Hide/parking must call flushNotes instead. This ends subscriptions without cancelling accepted writes.
    func dispose() {
        guard !disposed else { return }
        if state.view.stepPreview != nil { clearStepPreview(); rebuild() }
        disposed = true
        observation?.cancel(); observation = nil; notesTimer?.cancel(); notesTimer = nil; toastTimer?.cancel(); toastTimer = nil
        observers = []; handles = [:]; entries = []; recovery = []; undoPreview = nil; state.drafts = [:]; state.pending = []
        retainedNotes = nil; restoredNotes = nil; retainedForms = [:]; displacedRetainedForms = [:]; latestRetainedNotesHandle = nil
        onReviewRetainedDraft = nil; onRequestDiscardRetainedDraft = nil
        onKeptDraftsChanged = nil; onSettleRetainedDraft = nil; lookupRetainedEventSource = nil
        markRetainedCreateSubmitted = nil; recordRetainedCreateOutcome = nil
    }
}
