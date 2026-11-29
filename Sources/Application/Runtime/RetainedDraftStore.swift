import Foundation

/// All sidecar I/O is serialized here, independently of the board write lane and MainActor.
actor RetainedDraftStore {
    private let lock: BoardDestinationLock?
    private let snapshotFault: RetainedDraftFiles.Fault?
    private let statusFault: RetainedDraftFiles.Fault?
    private var memorySnapshot: RetainedDraftSnapshot?
    private var memoryStatus: RetainedDraftStatus?
    private var activeAttempt: (id: UUID, deadline: ContinuousClock.Instant?)?

    init() {
        lock = nil
        snapshotFault = nil
        statusFault = nil
    }

    init(lock: BoardDestinationLock, snapshotFault: RetainedDraftFiles.Fault? = nil,
         statusFault: RetainedDraftFiles.Fault? = nil) {
        self.lock = lock
        self.snapshotFault = snapshotFault
        self.statusFault = statusFault
    }

    func read() -> RetainedDraftRead {
        do {
            return try withFiles { files in
                let snapshot = loadSnapshot(files, backup: true), marker = loadStatus(files, backup: true)
                let diagnostics = marker.value.map { Self.diagnostics($0, snapshot: snapshot.value) } ?? []
                var protection = Set<RetainedDraftProtection>()
                if let issue = snapshot.issue { protection.insert(.snapshot(issue)) }
                if let issue = marker.issue { protection.insert(.status(issue)) }
                let acknowledgment = diagnostics.isEmpty ? nil : marker.value.map {
                    RetainedDraftAcknowledgment(marker: $0, diagnostics: diagnostics)
                }
                return RetainedDraftRead(snapshot: snapshot.value, diagnostics: diagnostics,
                                         protection: protection, acknowledgment: acknowledgment)
            }
        } catch {
            return RetainedDraftRead(snapshot: nil, diagnostics: [],
                protection: [.snapshot(.unreadable), .status(.unreadable)], acknowledgment: nil)
        }
    }

    /// Call only for a quit with draft candidates or unsettled writes.
    func begin(attemptID: UUID, hadDraftCandidates: Bool,
               deadline: ContinuousClock.Instant? = nil) -> RetainedDraftWriteResult {
        run { files in
            try RetainedDraftFiles.check(deadline)
            let previous = loadStatus(files)
            guard previous.issue == nil else { throw RetainedDraftFailure.protectedStatus }
            guard previous.value?.attemptID != attemptID else { throw RetainedDraftFailure.staleAttempt }
            let diagnostics = previous.value.map { Self.diagnostics($0, snapshot: loadSnapshot(files).value) } ?? []
            let marker = RetainedDraftStatus(attemptID: attemptID, hadDraftCandidates: hadDraftCandidates,
                                             phase: .started, priorDiagnostics: diagnostics)
            activeAttempt = nil
            try saveStatus(marker, in: files, expected: previous.stamp, deadline: deadline)
            activeAttempt = (attemptID, deadline)
        }
    }

    /// Pass only definite saved generations in confirmedSaved. Outcome-unknown submissions stay in entries.
    func retain(attemptID: UUID, capturedAt: Instant, flushOutcome: RetainedDraftFlushOutcome,
                entries: [RetainedDraftEntry], confirmedSaved: Set<RetainedDraftReference> = []) -> RetainedDraftWriteResult {
        run { files in
            guard let active = activeAttempt, active.id == attemptID else { throw RetainedDraftFailure.staleAttempt }
            activeAttempt = nil
            let markerFile = loadStatus(files)
            guard var marker = markerFile.value, marker.attemptID == attemptID, marker.phase == .started else {
                throw markerFile.issue == nil ? RetainedDraftFailure.staleAttempt : RetainedDraftFailure.protectedStatus
            }
            let deadline = active.deadline
            let previous = loadSnapshot(files)
            marker.flushOutcome = flushOutcome
            do {
                try RetainedDraftFiles.check(deadline)
                guard marker.hadDraftCandidates || entries.isEmpty else { throw RetainedDraftFailure.invalidInput }
                if previous.issue != nil && (marker.hadDraftCandidates || !confirmedSaved.isEmpty) {
                    throw RetainedDraftFailure.protectedSnapshot
                }
                try RetainedDraftSnapshot.validateEntries(entries)
                let oldEntries = previous.value?.entries ?? []
                let merged = Self.merge(oldEntries, with: entries).filter { !confirmedSaved.contains($0.reference) }
                if !merged.isEmpty, marker.hadDraftCandidates || !confirmedSaved.isEmpty {
                    let next = RetainedDraftSnapshot(attemptID: attemptID, capturedAt: capturedAt,
                                                     flushOutcome: flushOutcome, entries: merged)
                    try saveSnapshot(next, in: files, expected: previous.stamp, deadline: deadline)
                    // The matching durable snapshot can resolve this marker even if finalizing it fails.
                    marker.phase = .settled
                    try? saveStatus(marker, in: files, expected: markerFile.stamp, deadline: deadline)
                    return
                }
                marker.phase = .settled
                try saveStatus(marker, in: files, expected: markerFile.stamp, deadline: deadline)
                if merged.isEmpty, previous.value != nil {
                    try removeSnapshot(in: files, expected: previous.stamp, deadline: deadline)
                }
                if merged.isEmpty, Self.diagnostics(marker, snapshot: nil).isEmpty {
                    let finalized = loadStatus(files)
                    if finalized.value == marker {
                        try removeStatus(in: files, expected: finalized.stamp, deadline: deadline)
                    }
                }
            } catch RetainedDraftFiles.Failure.afterChange {
                // A rename or unlink has crossed its atomic boundary. The next read resolves what survived.
                throw RetainedDraftFiles.Failure.afterChange
            } catch {
                if marker.phase == .started {
                    marker.phase = .retentionFailed
                    try? saveStatus(marker, in: files, expected: markerFile.stamp, deadline: deadline)
                }
                throw error
            }
        }
    }

    func settle(_ reference: RetainedDraftReference, resolution: RetainedDraftResolution) -> RetainedDraftWriteResult {
        removeEntries { $0.reference == reference }
    }

    func reconcileSavedTodoCreates(_ todos: [Todo]) {
        let savedByID = Dictionary(uniqueKeysWithValues: todos.map { ($0.id, $0) })
        guard !savedByID.isEmpty else { return }
        _ = removeEntries { entry in
            guard entry.mode == .new, case .unknown(_?, nil) = entry.submission,
                  case .todo(let fields) = entry.fields, let saved = savedByID[entry.id] else { return false }
            return Self.matchesSavedTodo(fields, saved)
        }
    }

    // Compare the persisted inputs after the create path's normalization. A matching ID
    // alone cannot settle a marker carried forward with newer, unsaved inputs.
    private static func matchesSavedTodo(_ fields: RetainedDraftFields.Todo, _ saved: Todo) -> Bool {
        guard fields.originalCompleted == nil, fields.originalScheduleID == nil, fields.originalScheduleAnchor == nil,
              saved.title == fields.title.trimmingCharacters(in: .whitespacesAndNewlines),
              saved.projectID == fields.projectID else { return false }
        let due = fields.hasDueDate ? DateOnly(fields.dueText.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        guard (!fields.hasDueDate || due != nil), saved.dueDate == due else { return false }
        guard let frequency = fields.frequency else { return saved.recurrence == nil }
        guard let due, let schedule = fields.newScheduleID,
              fields.intervalText.allSatisfy(\.isNumber), let interval = Int(fields.intervalText),
              (1...999).contains(interval) else { return false }
        return saved.recurrence == TodoRecurrence(scheduleID: schedule, frequency: frequency, interval: interval, anchor: due)
    }

    private func removeEntries(where matches: (RetainedDraftEntry) -> Bool) -> RetainedDraftWriteResult {
        run { files in
            let previous = loadSnapshot(files)
            guard previous.issue == nil else { throw RetainedDraftFailure.protectedSnapshot }
            guard let snapshot = previous.value else { return }
            let remaining = snapshot.entries.filter { !matches($0) }
            guard remaining.count != snapshot.entries.count else { return }
            if !remaining.isEmpty {
                let next = RetainedDraftSnapshot(attemptID: snapshot.attemptID, capturedAt: snapshot.capturedAt,
                                                 flushOutcome: snapshot.flushOutcome, entries: remaining)
                try saveSnapshot(next, in: files, expected: previous.stamp)
                return
            }
            let markerFile = loadStatus(files)
            if var marker = markerFile.value, marker.attemptID == snapshot.attemptID,
               marker.phase != .settled || marker.flushOutcome != snapshot.flushOutcome {
                // Once the snapshot is gone, the marker must still resolve to the same diagnostics.
                marker.phase = .settled
                marker.flushOutcome = snapshot.flushOutcome
                try saveStatus(marker, in: files, expected: markerFile.stamp)
            }
            try removeSnapshot(in: files, expected: previous.stamp)
        }
    }

    func markCreateSubmitted(_ reference: RetainedDraftReference, operationID: UUID) -> RetainedDraftWriteResult {
        updateCreate(reference) { current in
            guard current == .unsubmitted || current == .notCommitted else { throw RetainedDraftFailure.staleAttempt }
            return .unknown(operationID: operationID)
        }
    }

    func recordCreateOutcome(_ reference: RetainedDraftReference, operationID: UUID,
                             submission: RetainedDraftSubmission) -> RetainedDraftWriteResult {
        updateCreate(reference) { current in
            guard let marked = Self.unresolved(current), marked.operation == operationID else {
                throw RetainedDraftFailure.staleAttempt
            }
            if submission == .notCommitted {
                guard !marked.partial, marked.source == nil else { throw RetainedDraftFailure.invalidInput }
                return .notCommitted
            }
            guard let outcome = Self.unresolved(submission), outcome.operation == operationID,
                  marked.source == nil || outcome.source == nil || marked.source == outcome.source else {
                throw RetainedDraftFailure.invalidInput
            }
            return Self.carrySubmission(current, into: submission)
        }
    }

    private func updateCreate(_ reference: RetainedDraftReference,
                              transition: (RetainedDraftSubmission) throws -> RetainedDraftSubmission) -> RetainedDraftWriteResult {
        run { files in
            let previous = loadSnapshot(files)
            guard previous.issue == nil else { throw RetainedDraftFailure.protectedSnapshot }
            guard let snapshot = previous.value,
                  let index = snapshot.entries.firstIndex(where: { $0.reference == reference && $0.mode == .new }) else {
                throw RetainedDraftFailure.staleAttempt
            }
            var entries = snapshot.entries
            let entry = entries[index]
            entries[index] = entry.withSubmission(try transition(entry.submission))
            try RetainedDraftSnapshot.validateEntries(entries)
            let next = RetainedDraftSnapshot(attemptID: snapshot.attemptID, capturedAt: snapshot.capturedAt,
                                             flushOutcome: snapshot.flushOutcome, entries: entries)
            try saveSnapshot(next, in: files, expected: previous.stamp)
        }
    }

    func acknowledge(_ acknowledgment: RetainedDraftAcknowledgment) -> RetainedDraftWriteResult {
        run { files in
            let current = loadStatus(files)
            guard current.issue == nil else { throw RetainedDraftFailure.protectedStatus }
            guard let marker = current.value, marker == acknowledgment.marker,
                  marker.attemptID != activeAttempt?.id,
                  Self.diagnostics(marker, snapshot: loadSnapshot(files).value) == acknowledgment.diagnostics else {
                throw RetainedDraftFailure.staleAttempt
            }
            try removeStatus(in: files, expected: current.stamp)
        }
    }

    private static func diagnostics(_ marker: RetainedDraftStatus, snapshot: RetainedDraftSnapshot?) -> Set<RetainedDraftDiagnostic> {
        var result = marker.priorDiagnostics
        let matching = snapshot.flatMap { $0.attemptID == marker.attemptID ? $0 : nil }
        if matching == nil, marker.hadDraftCandidates, marker.phase != .settled { result.insert(.retentionFailed) }
        switch matching?.flushOutcome ?? marker.flushOutcome {
        case .failed: result.insert(.flushFailed)
        case .unknown: result.insert(.flushUnknown)
        case nil where marker.phase == .started && !marker.hadDraftCandidates: result.insert(.flushUnknown)
        default: break
        }
        return result
    }

    private static func merge(_ earlier: [RetainedDraftEntry], with candidates: [RetainedDraftEntry]) -> [RetainedDraftEntry] {
        var result = earlier
        let positions = Dictionary(uniqueKeysWithValues: earlier.enumerated().map { ($0.element.id, $0.offset) })
        for entry in candidates {
            if let position = positions[entry.id] {
                let previous = result[position]
                guard entry.generation > previous.generation else { continue }
                if previous.mode == .new, unresolved(previous.submission) != nil {
                    let submission = carrySubmission(previous.submission, into: entry.submission)
                    result[position] = RetainedDraftEntry(id: entry.id, generation: entry.generation,
                        mode: .new, target: previous.target, baseline: entry.mode == .new ? entry.baseline : previous.baseline,
                        fields: entry.fields, submission: submission)
                } else {
                    result[position] = entry
                }
            } else {
                result.append(entry)
            }
        }
        return result
    }

    private static func unresolved(_ submission: RetainedDraftSubmission)
        -> (operation: UUID?, source: RetainedEventSource?, partial: Bool)? {
        switch submission {
        case .unknown(let operation, let source): (operation, source, false)
        case .metadataFailed(let operation, let source): (operation, source, true)
        case .unsubmitted, .notCommitted: nil
        }
    }

    private static func carrySubmission(_ previous: RetainedDraftSubmission,
                                        into candidate: RetainedDraftSubmission) -> RetainedDraftSubmission {
        guard let prior = unresolved(previous), let next = unresolved(candidate),
              let operation = prior.operation, operation == next.operation else { return previous }
        let source = prior.source ?? next.source
        return prior.partial || next.partial ? .metadataFailed(operationID: operation, eventSource: source)
            : .unknown(operationID: operation, eventSource: source)
    }

    private func withFiles<T>(_ operation: (RetainedDraftFiles?) throws -> T) throws -> T {
        if let lock {
            return try lock.withLockedBoardDirectory { try operation(RetainedDraftFiles(directory: $0)) }
        }
        return try operation(nil)
    }

    private func run(_ operation: (RetainedDraftFiles?) throws -> Void) -> RetainedDraftWriteResult {
        do {
            try withFiles(operation)
            return .done
        } catch RetainedDraftFiles.Failure.afterChange {
            return .unknown
        } catch let failure as RetainedDraftFailure {
            return .failed(failure)
        } catch {
            return .failed(.writeFailed)
        }
    }

    private func loadSnapshot(_ files: RetainedDraftFiles?, backup: Bool = false) -> RetainedDraftFile<RetainedDraftSnapshot> {
        if let files { return files.load(.snapshot, backup: backup) }
        return memorySnapshot.map { .valid($0, nil) } ?? .missing
    }

    private func loadStatus(_ files: RetainedDraftFiles?, backup: Bool = false) -> RetainedDraftFile<RetainedDraftStatus> {
        if let files { return files.load(.status, backup: backup) }
        return memoryStatus.map { .valid($0, nil) } ?? .missing
    }

    private func saveSnapshot(_ snapshot: RetainedDraftSnapshot, in files: RetainedDraftFiles?,
                              expected: RetainedDraftFiles.Stamp?, deadline: ContinuousClock.Instant? = nil) throws {
        try write(snapshot, in: files, sidecar: .snapshot, expected: expected, deadline: deadline, fault: snapshotFault)
        if files == nil { memorySnapshot = snapshot }
    }

    private func saveStatus(_ marker: RetainedDraftStatus, in files: RetainedDraftFiles?,
                            expected: RetainedDraftFiles.Stamp?, deadline: ContinuousClock.Instant? = nil) throws {
        try write(marker, in: files, sidecar: .status, expected: expected, deadline: deadline, fault: statusFault)
        if files == nil { memoryStatus = marker }
    }

    private func write<Value: Encodable>(_ value: Value, in files: RetainedDraftFiles?, sidecar: RetainedDraftSidecar,
                                         expected: RetainedDraftFiles.Stamp?, deadline: ContinuousClock.Instant?,
                                         fault: RetainedDraftFiles.Fault?) throws {
        try RetainedDraftFiles.check(deadline)
        let data = try JSONEncoder().encode(value)
        guard data.count <= sidecar.maximumBytes else { throw RetainedDraftFailure.sizeLimit }
        try RetainedDraftFiles.check(deadline)
        try files?.replace(data, sidecar: sidecar, expected: expected, deadline: deadline, fault: fault)
    }

    private func removeSnapshot(in files: RetainedDraftFiles?, expected: RetainedDraftFiles.Stamp?,
                                deadline: ContinuousClock.Instant? = nil) throws {
        try RetainedDraftFiles.check(deadline)
        try files?.remove(.snapshot, expected: expected, deadline: deadline)
        if files == nil { memorySnapshot = nil }
    }

    private func removeStatus(in files: RetainedDraftFiles?, expected: RetainedDraftFiles.Stamp?,
                              deadline: ContinuousClock.Instant? = nil) throws {
        try RetainedDraftFiles.check(deadline)
        try files?.remove(.status, expected: expected, deadline: deadline)
        if files == nil { memoryStatus = nil }
    }
}

extension RetainedDraftEntry {
    func withSubmission(_ submission: RetainedDraftSubmission) -> Self {
        Self(id: id, generation: generation, mode: mode, target: target, baseline: baseline, fields: fields,
             submission: submission)
    }
}
