import Foundation

enum RetainedDraftKind: String, Codable, Sendable {
    case event, habit, todo, subscription, project, deadline, notes
}

enum RetainedDraftMode: String, Codable, Sendable { case new, edit }
enum RetainedDraftFlushOutcome: String, Codable, Sendable { case settled, failed, unknown }
enum RetainedDraftResolution: Sendable { case saved, discarded }

struct RetainedDraftReference: Sendable, Hashable {
    let id: UUID
    let generation: Int
}

enum RetainedEventProvider: String, Codable, Sendable { case eventKit, synthetic }

struct RetainedEventSource: Codable, Sendable, Hashable {
    let provider: RetainedEventProvider
    let calendarID: String
    let itemID: String
    let recordID: String
    let occurrence: Instant?

    fileprivate func validate() throws {
        guard !calendarID.isEmpty, !itemID.isEmpty, !recordID.isEmpty else { throw RetainedDraftFailure.invalidInput }
    }
}

enum RetainedDraftIdentity: Sendable, Hashable {
    case new(UUID)
    case local(RetainedDraftKind, UUID)
    case event(RetainedEventSource)
    case notes
}

struct RetainedDraftContext: Codable, Sendable, Equatable {
    var day: DateOnly? = nil
    var timeZone: String? = nil
    var calendarID: String? = nil
    var projectID: UUID? = nil
}

enum RetainedDraftTarget: Sendable, Equatable {
    case new(RetainedDraftContext)
    case local(id: UUID)
    case event(RetainedEventSource)
    case notes

    fileprivate init(kind: RetainedDraftKind, mode: RetainedDraftMode, from decoder: Decoder) throws {
        if mode == .new {
            self = .new(try draftObject(RetainedDraftContext.self, keys: ["day", "timeZone", "calendarID", "projectID"], from: decoder))
            return
        }
        switch kind {
        case .event:
            self = .event(try draftObject(RetainedEventSource.self, keys: eventSourceKeys, from: decoder))
        case .notes:
            try requireKnownFields(decoder, [])
            self = .notes
        default:
            self = .local(id: try draftObject(LocalTarget.self, keys: ["id"], from: decoder).id)
        }
    }

    fileprivate func encode(to encoder: Encoder) throws {
        switch self {
        case .new(let context): try context.encode(to: encoder)
        case .local(let id): try LocalTarget(id: id).encode(to: encoder)
        case .event(let source): try source.encode(to: encoder)
        case .notes: try [String: String]().encode(to: encoder)
        }
    }

    private struct LocalTarget: Codable { let id: UUID }
}

struct RetainedEventBaseline: Codable, Sendable, Equatable {
    let version: String
    var projectID: UUID? = nil
    var pinned: Bool = false
}

enum RetainedDraftBaseline: Sendable, Equatable {
    case fields(RetainedDraftFields)
    case event(RetainedEventBaseline)
}

enum RetainedDraftSubmission: Sendable, Equatable {
    case unsubmitted, notCommitted
    case unknown(operationID: UUID? = nil, eventSource: RetainedEventSource? = nil)
    case metadataFailed(operationID: UUID? = nil, eventSource: RetainedEventSource? = nil)

    private enum State: String, Codable { case unsubmitted, notCommitted, unknown, metadataFailed }
    private enum CodingKeys: String, CodingKey, CaseIterable { case state, operationID, eventSource }

    fileprivate init(from decoder: Decoder) throws {
        try requireKnownFields(decoder, CodingKeys.allCases.map(\.rawValue))
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let state = try container.decode(State.self, forKey: .state)
        let operationID = try container.decodeIfPresent(UUID.self, forKey: .operationID)
        let source = try container.decodeIfPresent(RetainedEventSource.self, forKey: .eventSource)
        if source != nil {
            try requireKnownFields(container.superDecoder(forKey: .eventSource), eventSourceKeys)
        }
        switch state {
        case .unsubmitted, .notCommitted:
            guard operationID == nil, source == nil else { throw RetainedDraftFailure.invalidInput }
            self = state == .unsubmitted ? .unsubmitted : .notCommitted
        case .unknown: self = .unknown(operationID: operationID, eventSource: source)
        case .metadataFailed: self = .metadataFailed(operationID: operationID, eventSource: source)
        }
    }

    fileprivate func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unsubmitted: try container.encode(State.unsubmitted, forKey: .state)
        case .notCommitted: try container.encode(State.notCommitted, forKey: .state)
        case .unknown(let id, let source), .metadataFailed(let id, let source):
            if case .unknown = self { try container.encode(State.unknown, forKey: .state) }
            else { try container.encode(State.metadataFailed, forKey: .state) }
            try container.encodeIfPresent(id, forKey: .operationID)
            try container.encodeIfPresent(source, forKey: .eventSource)
        }
    }

    fileprivate func validate(kind: RetainedDraftKind) throws {
        switch self {
        case .unsubmitted, .notCommitted: break
        case .unknown(_, let source):
            guard source == nil || kind == .event else { throw RetainedDraftFailure.invalidInput }
            try source?.validate()
        case .metadataFailed(_, let source):
            guard kind == .event else { throw RetainedDraftFailure.invalidInput }
            try source?.validate()
        }
    }
}

/// These are the editor's values. Text fields retain the input before form validation.
enum RetainedDraftFields: Sendable, Equatable {
    enum EventFrequency: String, Codable, Sendable { case daily, weekly, monthly, yearly }

    struct Event: Codable, Sendable, Equatable {
        var title: String
        var start: Instant
        var end: Instant
        var allDay: Bool
        var calendarID: String
        var timeZone: String
        var location = ""
        var notes = ""
        var projectID: UUID? = nil
        var pinned = false
        var recurrenceFrequency: EventFrequency? = nil
        var recurrenceIntervalText: String? = nil
        var recurrenceEnd: DateOnly? = nil
    }

    struct Habit: Codable, Sendable, Equatable { var title: String }

    struct Todo: Codable, Sendable, Equatable {
        var title: String
        var hasDueDate: Bool
        var dueText: String
        var projectID: UUID? = nil
        var frequency: TodoFrequency? = nil
        var intervalText: String
        var newScheduleID: UUID? = nil
        var originalScheduleID: UUID? = nil
        var originalScheduleAnchor: DateOnly? = nil
        var originalCompleted: Bool? = nil
    }

    struct Subscription: Codable, Sendable, Equatable {
        var name: String
        var nextDate: DateOnly
        var cycle: SubscriptionCycle
        var amount: String
        var currency: String
        var paymentMemo: String
    }

    struct Project: Codable, Sendable, Equatable {
        var title: String
        var targetDay: DateOnly?
        var targetEnabled: Bool
        var status: ProjectStatus
        var colorHex: String
        var focus: String? = nil
        var nextStep: String? = nil
        var progress: Int? = nil
    }

    struct Deadline: Codable, Sendable, Equatable {
        var title: String
        var day: DateOnly
        var colorHex: String? = nil
    }

    struct Notes: Codable, Sendable, Equatable { var text: String }

    case event(Event), habit(Habit), todo(Todo), subscription(Subscription)
    case project(Project), deadline(Deadline), notes(Notes)

    var kind: RetainedDraftKind {
        switch self {
        case .event: .event
        case .habit: .habit
        case .todo: .todo
        case .subscription: .subscription
        case .project: .project
        case .deadline: .deadline
        case .notes: .notes
        }
    }

    fileprivate init(kind: RetainedDraftKind, from decoder: Decoder) throws {
        switch kind {
        case .event:
            self = .event(try draftObject(Event.self, keys: [
                "title", "start", "end", "allDay", "calendarID", "timeZone", "location", "notes",
                "projectID", "pinned", "recurrenceFrequency", "recurrenceIntervalText", "recurrenceEnd"
            ], from: decoder))
        case .habit:
            self = .habit(try draftObject(Habit.self, keys: ["title"], from: decoder))
        case .todo:
            self = .todo(try draftObject(Todo.self, keys: [
                "title", "hasDueDate", "dueText", "projectID", "frequency", "intervalText", "newScheduleID",
                "originalScheduleID", "originalScheduleAnchor", "originalCompleted"
            ], from: decoder))
        case .subscription:
            self = .subscription(try draftObject(Subscription.self, keys: [
                "name", "nextDate", "cycle", "amount", "currency", "paymentMemo"
            ], from: decoder))
        case .project:
            self = .project(try draftObject(Project.self, keys: [
                "title", "targetDay", "targetEnabled", "status", "colorHex", "focus", "nextStep", "progress"
            ], from: decoder))
        case .deadline:
            self = .deadline(try draftObject(Deadline.self, keys: ["title", "day", "colorHex"], from: decoder))
        case .notes:
            self = .notes(try draftObject(Notes.self, keys: ["text"], from: decoder))
        }
    }

    fileprivate func encode(to encoder: Encoder) throws {
        switch self {
        case .event(let fields): try fields.encode(to: encoder)
        case .habit(let fields): try fields.encode(to: encoder)
        case .todo(let fields): try fields.encode(to: encoder)
        case .subscription(let fields): try fields.encode(to: encoder)
        case .project(let fields): try fields.encode(to: encoder)
        case .deadline(let fields): try fields.encode(to: encoder)
        case .notes(let fields): try fields.encode(to: encoder)
        }
    }

    fileprivate func validate() throws {
        if case .event(let fields) = self, TimeZone(identifier: fields.timeZone) == nil {
            throw RetainedDraftFailure.invalidInput
        }
    }
}

struct RetainedDraftEntry: Codable, Sendable, Equatable {
    let id: UUID
    let generation: Int
    let mode: RetainedDraftMode
    let target: RetainedDraftTarget
    let baseline: RetainedDraftBaseline
    let fields: RetainedDraftFields
    let submission: RetainedDraftSubmission

    var kind: RetainedDraftKind { fields.kind }
    var reference: RetainedDraftReference { .init(id: id, generation: generation) }
    var identity: RetainedDraftIdentity {
        switch target {
        case .new: .new(id)
        case .local(let localID): .local(kind, localID)
        case .event(let source): .event(source)
        case .notes: .notes
        }
    }

    init(id: UUID, generation: Int, mode: RetainedDraftMode, target: RetainedDraftTarget,
         baseline: RetainedDraftBaseline, fields: RetainedDraftFields, submission: RetainedDraftSubmission = .unsubmitted) {
        self.id = id; self.generation = generation; self.mode = mode; self.target = target
        self.baseline = baseline; self.fields = fields; self.submission = submission
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case id, generation, kind, mode, target, baseline, fields, submission
    }

    init(from decoder: Decoder) throws {
        try requireKnownFields(decoder, CodingKeys.allCases.map(\.rawValue))
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(RetainedDraftKind.self, forKey: .kind)
        id = try c.decode(UUID.self, forKey: .id)
        generation = try c.decode(Int.self, forKey: .generation)
        mode = try c.decode(RetainedDraftMode.self, forKey: .mode)
        target = try RetainedDraftTarget(kind: kind, mode: mode, from: c.superDecoder(forKey: .target))
        let baselineDecoder = try c.superDecoder(forKey: .baseline)
        if kind == .event, mode == .edit {
            baseline = .event(try draftObject(RetainedEventBaseline.self, keys: ["version", "projectID", "pinned"], from: baselineDecoder))
        } else {
            baseline = .fields(try RetainedDraftFields(kind: kind, from: baselineDecoder))
        }
        fields = try RetainedDraftFields(kind: kind, from: c.superDecoder(forKey: .fields))
        submission = try RetainedDraftSubmission(from: c.superDecoder(forKey: .submission))
        try validate()
    }

    func encode(to encoder: Encoder) throws {
        try validate()
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(generation, forKey: .generation)
        try c.encode(kind, forKey: .kind)
        try c.encode(mode, forKey: .mode)
        try target.encode(to: c.superEncoder(forKey: .target))
        switch baseline {
        case .fields(let form): try form.encode(to: c.superEncoder(forKey: .baseline))
        case .event(let original): try c.encode(original, forKey: .baseline)
        }
        try fields.encode(to: c.superEncoder(forKey: .fields))
        try submission.encode(to: c.superEncoder(forKey: .submission))
    }

    func validate() throws {
        guard generation >= 0 else { throw RetainedDraftFailure.invalidInput }
        switch (mode, kind, target, baseline) {
        case (.new, let kind, .new(let context), .fields(let form)) where kind != .notes && form.kind == kind:
            if let zone = context.timeZone, TimeZone(identifier: zone) == nil { throw RetainedDraftFailure.invalidInput }
            guard context.calendarID == nil || kind == .event else { throw RetainedDraftFailure.invalidInput }
            try form.validate()
        case (.edit, .event, .event(let source), .event(let original)):
            guard !original.version.isEmpty else { throw RetainedDraftFailure.invalidInput }
            try source.validate()
        case (.edit, .notes, .notes, .fields(.notes)): break
        case (.edit, let kind, .local, .fields(let form)) where kind != .notes && kind != .event && form.kind == kind:
            try form.validate()
        default: throw RetainedDraftFailure.invalidInput
        }
        try fields.validate()
        try submission.validate(kind: kind)
    }
}

struct RetainedDraftSnapshot: Codable, Sendable, Equatable {
    static let version = 1
    static let maximumBytes = 8 * 1_048_576
    static let maximumEntries = 64

    let attemptID: UUID
    let capturedAt: Instant
    let flushOutcome: RetainedDraftFlushOutcome
    let entries: [RetainedDraftEntry]

    init(attemptID: UUID, capturedAt: Instant, flushOutcome: RetainedDraftFlushOutcome, entries: [RetainedDraftEntry]) {
        self.attemptID = attemptID; self.capturedAt = capturedAt
        self.flushOutcome = flushOutcome; self.entries = entries
    }

    private enum CodingKeys: String, CodingKey, CaseIterable { case draftVersion, attemptID, capturedAt, flushOutcome, entries }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .draftVersion) == Self.version else {
            throw RetainedSidecarIssue.unsupportedVersion
        }
        try requireKnownFields(decoder, CodingKeys.allCases.map(\.rawValue))
        attemptID = try c.decode(UUID.self, forKey: .attemptID)
        capturedAt = try c.decode(Instant.self, forKey: .capturedAt)
        flushOutcome = try c.decode(RetainedDraftFlushOutcome.self, forKey: .flushOutcome)
        var values = try c.nestedUnkeyedContainer(forKey: .entries)
        guard (values.count ?? 0) <= Self.maximumEntries else { throw RetainedSidecarIssue.sizeLimit }
        var entries: [RetainedDraftEntry] = []
        while !values.isAtEnd {
            guard entries.count < Self.maximumEntries else { throw RetainedSidecarIssue.sizeLimit }
            entries.append(try values.decode(RetainedDraftEntry.self))
        }
        try Self.validateEntries(entries)
        self.entries = entries
    }

    func encode(to encoder: Encoder) throws {
        try Self.validateEntries(entries)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.version, forKey: .draftVersion)
        try c.encode(attemptID, forKey: .attemptID)
        try c.encode(capturedAt, forKey: .capturedAt)
        try c.encode(flushOutcome, forKey: .flushOutcome)
        try c.encode(entries, forKey: .entries)
    }

    static func validateEntries(_ entries: [RetainedDraftEntry]) throws {
        guard entries.count <= maximumEntries else { throw RetainedDraftFailure.sizeLimit }
        guard Set(entries.map(\.id)).count == entries.count else { throw RetainedDraftFailure.invalidInput }
        for entry in entries { try entry.validate() }
    }
}

enum RetainedDraftDiagnostic: String, Codable, Sendable, Hashable {
    case retentionFailed, flushFailed, flushUnknown
}

enum RetainedDraftStatusPhase: String, Codable, Sendable { case started, retentionFailed, settled }

struct RetainedDraftStatus: Codable, Sendable, Equatable {
    static let version = 2
    static let maximumBytes = 4_096

    let attemptID: UUID
    let hadDraftCandidates: Bool
    var phase: RetainedDraftStatusPhase
    var flushOutcome: RetainedDraftFlushOutcome?
    let priorDiagnostics: Set<RetainedDraftDiagnostic>

    init(attemptID: UUID, hadDraftCandidates: Bool, phase: RetainedDraftStatusPhase,
         flushOutcome: RetainedDraftFlushOutcome? = nil, priorDiagnostics: Set<RetainedDraftDiagnostic> = []) {
        self.attemptID = attemptID; self.hadDraftCandidates = hadDraftCandidates
        self.phase = phase; self.flushOutcome = flushOutcome; self.priorDiagnostics = priorDiagnostics
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case statusVersion, attemptID, hadDraftCandidates, phase, flushOutcome, priorDiagnostics
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .statusVersion)
        guard version == 1 || version == Self.version else { throw RetainedSidecarIssue.unsupportedVersion }
        let keys = CodingKeys.allCases.filter { version != 1 || $0 != .priorDiagnostics }
        try requireKnownFields(decoder, keys.map(\.rawValue))
        attemptID = try c.decode(UUID.self, forKey: .attemptID)
        hadDraftCandidates = try c.decode(Bool.self, forKey: .hadDraftCandidates)
        phase = try c.decode(RetainedDraftStatusPhase.self, forKey: .phase)
        flushOutcome = try c.decodeIfPresent(RetainedDraftFlushOutcome.self, forKey: .flushOutcome)
        if version == 1 {
            priorDiagnostics = []
        } else {
            let values = try c.decode([RetainedDraftDiagnostic].self, forKey: .priorDiagnostics)
            let set = Set(values)
            guard values.count == set.count else { throw RetainedDraftFailure.invalidInput }
            priorDiagnostics = set
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.version, forKey: .statusVersion)
        try c.encode(attemptID, forKey: .attemptID)
        try c.encode(hadDraftCandidates, forKey: .hadDraftCandidates)
        try c.encode(phase, forKey: .phase)
        try c.encodeIfPresent(flushOutcome, forKey: .flushOutcome)
        try c.encode(priorDiagnostics.sorted { $0.rawValue < $1.rawValue }, forKey: .priorDiagnostics)
    }
}

enum RetainedSidecarIssue: Error, Sendable, Hashable {
    case invalidData, unsupportedVersion, sizeLimit, unsafePath, unreadable
}

enum RetainedDraftProtection: Sendable, Hashable {
    case snapshot(RetainedSidecarIssue), status(RetainedSidecarIssue)
}

enum RetainedDraftFailure: Error, Sendable, Equatable {
    case invalidInput, sizeLimit, protectedSnapshot, protectedStatus, writeFailed, staleAttempt, deadlineElapsed
}

enum RetainedDraftWriteResult: Sendable, Equatable {
    case done, failed(RetainedDraftFailure), unknown
}

struct RetainedDraftAcknowledgment: Sendable, Equatable {
    let marker: RetainedDraftStatus
    let diagnostics: Set<RetainedDraftDiagnostic>
}

struct RetainedDraftRead: Sendable, Equatable {
    let snapshot: RetainedDraftSnapshot?
    let diagnostics: Set<RetainedDraftDiagnostic>
    let protection: Set<RetainedDraftProtection>
    let acknowledgment: RetainedDraftAcknowledgment?
}

private let eventSourceKeys = ["provider", "calendarID", "itemID", "recordID", "occurrence"]

private func draftObject<T: Decodable>(_ type: T.Type, keys: [String], from decoder: Decoder) throws -> T {
    try requireKnownFields(decoder, keys)
    return try T(from: decoder)
}
