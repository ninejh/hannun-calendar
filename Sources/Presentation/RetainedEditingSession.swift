import Foundation

/// The opening values stay fixed while a form is parked or edited. The submitted
/// generation stays distinct from any later keystrokes.
@MainActor final class RetainedEditingSession {
    let id: UUID
    private(set) var target: RetainedDraftTarget
    private(set) var baseline: RetainedDraftBaseline
    let restored: RetainedDraftReference?
    private let opening: RetainedDraftFields
    var fields: RetainedDraftFields {
        didSet {
            if fields != oldValue, generation < Int.max { generation += 1 }
        }
    }
    private(set) var generation: Int
    private var submission: RetainedDraftSubmission = .unsubmitted
    private var submitted: (id: UUID, generation: Int)?
    private var confirmed: Int?
    private(set) var drainHandle: (handle: OperationHandle, reference: RetainedDraftReference)?
    var isCurrentGenerationSaved: Bool { confirmed == generation }
    var needsCreateMark: Bool {
        guard restored != nil, case .new = target else { return false }
        return true
    }

    init(id: UUID = UUID(), target: RetainedDraftTarget, baseline: RetainedDraftBaseline? = nil, fields: RetainedDraftFields) {
        self.id = id; self.target = target; self.baseline = baseline ?? .fields(fields)
        opening = fields; self.fields = fields; generation = 0; restored = nil
    }

    init(restoring entry: RetainedDraftEntry) {
        id = entry.id; target = entry.target; baseline = entry.baseline; restored = entry.reference
        opening = entry.fields; fields = entry.fields; generation = entry.generation; submission = entry.submission
    }

    func begin(_ operation: OperationHandle) {
        submitted = (operation.id, generation)
        drainHandle = (operation, .init(id: id, generation: generation))
        submission = .unknown(operationID: operation.id)
    }

    func markCreate(_ operation: UUID) { submission = .unknown(operationID: operation) }
    func clearCreateMark() { submission = .notCommitted }

    @discardableResult func finish(_ operation: UUID, receipt: CommandReceipt, eventProvider: RetainedEventProvider? = nil,
                                   createdLocalBaseline: RetainedDraftFields? = nil) -> Bool {
        guard let submitted, submitted.id == operation else { return false }
        switch receipt {
        case .success(.eventSaved(let result), _) where result.metadataStatus == .failed:
            let source = result.savedEvent.retainedSource(provider: eventProvider)
            target = .event(source)
            let previous: RetainedEventBaseline? = if case .event(let value) = baseline { value } else { nil }
            baseline = .event(.init(version: result.savedEvent.version, projectID: previous?.projectID, pinned: previous?.pinned ?? false))
            if generation < Int.max { generation += 1 }
            submission = .metadataFailed(operationID: operation, eventSource: source)
        case .success:
            confirmed = submitted.generation
            submission = .unsubmitted
        case .failure(let failure, _) where failure.committed == .yes:
            confirmed = submitted.generation
            submission = .unsubmitted
        case .failure(let failure, _) where failure.committed == .unknown:
            return false
        case .failure:
            submission = .notCommitted
        }
        if confirmed == submitted.generation, !isCurrentGenerationSaved, let createdLocalBaseline {
            target = .local(id: id)
            baseline = .fields(createdLocalBaseline)
        }
        self.submitted = nil
        return isCurrentGenerationSaved
    }

    func replaceBaseline(_ fields: RetainedDraftFields) { baseline = .fields(fields) }

    var restoredEntry: RetainedDraftEntry? {
        guard let restored, let captured else { return nil }
        return RetainedDraftEntry(id: restored.id, generation: restored.generation, mode: captured.mode,
                                  target: captured.target, baseline: baseline, fields: fields, submission: submission)
    }

    var captured: RetainedDraftEntry? {
        guard !isCurrentGenerationSaved else { return nil }
        let unresolved: Bool = switch submission { case .unknown, .metadataFailed: true; default: false }
        guard restored != nil || fields != opening || unresolved || confirmed != nil else { return nil }
        let mode: RetainedDraftMode = if case .new = target { .new } else { .edit }
        return RetainedDraftEntry(id: id, generation: generation, mode: mode,
                                  target: target, baseline: baseline, fields: fields, submission: submission)
    }
}

extension EventRecord {
    func retainedSource(provider: RetainedEventProvider? = nil) -> RetainedEventSource {
        RetainedEventSource(provider: provider ?? (fixtureID == nil ? .eventKit : .synthetic),
                            calendarID: item.calendarID, itemID: item.itemIdentifier,
                            recordID: id, occurrence: occurrenceDate.map(Instant.init(date:)))
    }
}

enum RetainedDraftIssue: String, Sendable {
    case changed, moved, missing, unavailable, destination, unknown

    init(eventFailure: AppFailure) {
        switch eventFailure.code {
        case .eventConflict: self = eventFailure.messageKey == "retained.issue.moved" ? .moved : .changed
        case .eventNotFound: self = .missing
        default: self = .unavailable
        }
    }
}

extension Todo {
    var retainedFields: RetainedDraftFields {
        .todo(.init(title: title, hasDueDate: dueDate != nil, dueText: dueDate?.description ?? "",
                    projectID: projectID, frequency: recurrence?.frequency,
                    intervalText: String(recurrence?.interval ?? 1), originalScheduleID: recurrence?.scheduleID,
                    originalScheduleAnchor: recurrence?.anchor, originalCompleted: completed))
    }
}

extension Subscription {
    var retainedFields: RetainedDraftFields {
        .subscription(.init(name: name, nextDate: nextDate, cycle: cycle, amount: amount, currency: currency, paymentMemo: paymentMemo))
    }
}

extension RetainedDraftFields {
    var title: String? {
        switch self {
        case .event(let form): form.title
        case .habit(let form): form.title
        case .todo(let form): form.title
        case .subscription(let form): form.name
        case .project(let form): form.title
        case .deadline(let form): form.title
        case .notes: nil
        }
    }
}

extension RetainedDraftEntry {
    /// Compare only the fields captured at the start of editing. The caller uses
    /// the authoritative snapshot, not an optimistic projection.
    func localIssue(in snapshot: BoardSnapshot) -> RetainedDraftIssue? {
        switch submission {
        case .unknown: return .unknown
        case .metadataFailed:
            guard case .event = target else { return .unknown }
        case .unsubmitted, .notCommitted: break
        }
        let board = snapshot.board
        if kind != .event, snapshot.storage == .protected || snapshot.storage == .unavailable { return .unavailable }
        switch fields {
        case .todo(let value): if let id = value.projectID, !board.projects.contains(where: { $0.id == id }) { return .destination }
        case .event(let value):
            if let id = value.projectID, !board.projects.contains(where: { $0.id == id }) { return .destination }
            if mode == .new, !snapshot.calendar.calendars.contains(where: { $0.id == value.calendarID && $0.writable }) {
                return .destination
            }
        default: break
        }
        guard case .fields(let baseline) = baseline else { return nil }
        let latest: RetainedDraftFields?
        switch (target, baseline) {
        case (.new, _):
            let alreadyExists: Bool = switch kind {
            case .habit: board.habits.contains { $0.id == id }
            case .todo: board.todos.contains { $0.id == id }
            case .subscription: board.subscriptions.contains { $0.id == id }
            case .project: board.projects.contains { $0.id == id }
            case .deadline: board.milestones.contains { $0.id == id }
            case .event, .notes: false
            }
            return alreadyExists ? .unknown : nil
        case (.notes, .notes): latest = .notes(.init(text: board.notes))
        case (.local(let id), .habit):
            latest = board.habits.first { $0.id == id }.map { .habit(.init(title: $0.title)) }
        case (.local(let id), .todo):
            latest = board.todos.first { $0.id == id }?.retainedFields
        case (.local(let id), .subscription):
            latest = board.subscriptions.first { $0.id == id }?.retainedFields
        case (.local(let id), .project(let opening)):
            latest = board.projects.first { $0.id == id }.map { project in
                .project(.init(title: project.title, targetDay: project.targetDay, targetEnabled: project.targetDay != nil,
                               status: project.status, colorHex: project.colorHex,
                               focus: opening.focus.map { _ in project.focus }, nextStep: opening.nextStep.map { _ in project.nextStep },
                               progress: opening.progress.map { _ in project.progress }))
            }
        case (.local(let id), .deadline(let opening)):
            latest = board.milestones.first { $0.id == id }.map { deadline in
                .deadline(.init(title: deadline.title, day: deadline.day, colorHex: opening.colorHex.map { _ in deadline.colorHex }))
            }
        default: return .unavailable
        }
        guard let latest else { return .missing }
        return latest == baseline ? nil : .changed
    }
}
