import AppKit
import Combine
import CryptoKit
import OSLog
@preconcurrency import EventKit

#if HANNUN_TESTING
@MainActor protocol NativeSyntheticCalendarPersistence: AnyObject {
    var nextFailure: AppFailure? { get set }
    func save(records: [EventRecord], removing: Bool) throws
}
#endif

struct EventRecord: Equatable, Sendable {
    var item: CalendarItem
    var occurrenceDate: Date?
    var lastModified: Date?
    var detached = false
    var fixtureID: String?
    var fixturePinKey: String?
    var id: String { fixtureID ?? item.id }
    var pinKey: String { fixturePinKey ?? item.pinKey }
    var serial = 0 // Fake adapter revisions; never substitutes for real EventKit preflight.
    var version: String {
        let e = item
        let parts = [e.id, e.eventIdentifier, e.title, String(e.start.timeIntervalSinceReferenceDate),
                     String(e.end.timeIntervalSinceReferenceDate), String(e.allDay), e.location, e.notes,
                     String(e.recurring), String(e.writable), String(detached),
                     occurrenceDate.map { String($0.timeIntervalSinceReferenceDate) } ?? "",
                     lastModified.map { String($0.timeIntervalSinceReferenceDate) } ?? "", String(serial)]
        let data = try! JSONEncoder().encode(parts)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    var draft: EventDraft {
        EventDraft(title: item.title, start: item.start, end: item.end, allDay: item.allDay,
                   calendarID: item.calendarID, location: item.location, notes: item.notes)
    }

    func matchesRetainedOccurrence(_ source: RetainedEventSource) -> Bool {
        item.itemIdentifier == source.itemID && occurrenceDate.map(Instant.init(date:)) == source.occurrence
    }
}
enum EventRecurrenceFrequency: String, Sendable { case daily, weekly, monthly, yearly }
enum EventRecurrenceEnd: Equatable, Sendable { case never, onDate(DateOnly) }
struct EventRecurrenceDraft: Equatable, Sendable {
    var frequency: EventRecurrenceFrequency
    var interval: Int = 1
    var end: EventRecurrenceEnd = .never
    var timeZoneIdentifier: String

    /// The last instant on the selected civil day, in the captured zone.
    func resolved(start: Date) throws -> (TimeZone, EKRecurrenceRule) {
        guard (1...999).contains(interval), let zone = TimeZone(identifier: timeZoneIdentifier),
              let startDay = DateOnly(date: start, timeZone: zone) else {
            throw AppFailure(code: .validationFailed, field: .event(.recurrence))
        }
        let recurrenceEnd: EKRecurrenceEnd?
        switch end {
        case .never: recurrenceEnd = nil
        case .onDate(let day):
            guard day >= startDay else { throw AppFailure(code: .invalidDate, field: .event(.recurrenceEnd)) }
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
            guard let noon = calendar.date(from: DateComponents(era: 1, year: day.year, month: day.month, day: day.day, hour: 12)),
                  DateOnly(date: noon, timeZone: zone) == day,
                  let interval = calendar.dateInterval(of: .day, for: noon) else {
                throw AppFailure(code: .invalidDate, field: .event(.recurrenceEnd))
            }
            let last = Date(timeIntervalSinceReferenceDate: interval.end.timeIntervalSinceReferenceDate.nextDown)
            recurrenceEnd = EKRecurrenceEnd(end: last)
        }
        let kind: EKRecurrenceFrequency
        switch frequency { case .daily: kind = .daily; case .weekly: kind = .weekly; case .monthly: kind = .monthly; case .yearly: kind = .yearly }
        return (zone, EKRecurrenceRule(recurrenceWith: kind, interval: interval, end: recurrenceEnd))
    }
}
struct EventDraft: Sendable {
    var title = ""
    var start = Date()
    var end = Date().addingTimeInterval(3600)
    var allDay = false
    var calendarID = ""
    var location = ""
    var notes = ""
    var recurrence: EventRecurrenceDraft? = nil
}
struct QueryRange: Sendable, Equatable {
    var start: Date
    var end: Date
}
struct CalendarSnapshot: Sendable {
    var calendars: [CalendarInfo]
    var records: [EventRecord]
    var defaultCalendarID: String?
}

enum CalendarAccessState: Sendable {
    case notDetermined, denied, restricted, writeOnly, fullAccess, unavailable
    var authorized: Bool { self == .fullAccess }
    var denied: Bool { self == .denied || self == .restricted || self == .writeOnly }
}

protocol CalendarWorkerProtocol: Sendable {
    var accountAccessCount: Int { get async }
    func authorization() async -> CalendarAccessState
    func requestAccess() async throws -> Bool
    func snapshot(ranges: [QueryRange], refreshSources: Bool) async throws -> CalendarSnapshot
    func current(_ original: EventRecord, checkVersion: Bool) async throws -> EventRecord
    func retainedSource(_ source: RetainedEventSource) async throws -> EventRecord
    func save(_ draft: EventDraft, original: EventRecord?) async throws -> EventRecord
    func removeCreated(_ original: EventRecord) async throws
    func deleteEvent(_ original: EventRecord) async throws
}

// Existing adapters without deletion support fail closed; deletion is never an undo alias.
extension CalendarWorkerProtocol {
    func deleteEvent(_ original: EventRecord) async throws { throw NativeFailure(code: "CALENDAR_UNAVAILABLE") }
    func retainedSource(_ source: RetainedEventSource) async throws -> EventRecord {
        throw AppFailure(code: .calendarUnavailable)
    }
}

/// EKEvent, EKCalendar and the store never leave this actor.
actor CalendarWorker: CalendarWorkerProtocol {
    private let store = EKEventStore()
    private var lastSourceRefresh = Date.distantPast
    private(set) var accountAccessCount = 0
    func authorization() -> CalendarAccessState {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        case .writeOnly: return .writeOnly
        case .fullAccess: return .fullAccess
        @unknown default: return .unavailable
        }
    }
    func requestAccess() async throws -> Bool {
        let logger = Logger(subsystem: "io.github.ninejh.hannuncalendar", category: "calendar-access")
        let entryState = String(describing: authorization())
        logger.info("Calendar access request started: state=\(entryState, privacy: .public)")
        do {
            let granted = try await store.requestFullAccessToEvents()
            let resultState = String(describing: authorization())
            logger.info("Calendar access request completed: granted=\(granted, privacy: .public) state=\(resultState, privacy: .public)")
            return granted
        } catch {
            let nsError = error as NSError
            let allowedDomains = ["EKErrorDomain", NSCocoaErrorDomain, NSOSStatusErrorDomain]
            let domain = allowedDomains.contains(nsError.domain) ? nsError.domain : "other"
            logger.error("Calendar access request failed: domain=\(domain, privacy: .public) code=\(nsError.code, privacy: .public)")
            throw NativeFailure(code: "CALENDAR_UNAVAILABLE", retryable: true)
        }
    }
    func snapshot(ranges: [QueryRange], refreshSources: Bool) throws -> CalendarSnapshot {
        guard authorization().authorized else { throw NativeFailure(code: "CALENDAR_PERMISSION") }
        accountAccessCount += 1
        if refreshSources && Date().timeIntervalSince(lastSourceRefresh) >= 30 {
            lastSourceRefresh = Date(); store.refreshSourcesIfNecessary()
        }
        let sources = store.calendars(for: .event)
        let infos = sources.map {
            CalendarInfo(id: $0.calendarIdentifier, title: $0.title, account: $0.source.title,
                         colorHex: Self.hex($0.cgColor), writable: $0.allowsContentModifications)
        }.sorted { ($0.account, $0.title) < ($1.account, $1.title) }
        var unique: [String: EventRecord] = [:]
        for range in ranges {
            for event in store.events(matching: store.predicateForEvents(withStart: range.start, end: range.end, calendars: sources)) where event.status != .canceled {
                let record = Self.record(event); unique[record.id] = record
            }
        }
        return CalendarSnapshot(calendars: infos, records: unique.values.sorted { $0.item.start < $1.item.start }, defaultCalendarID: store.defaultCalendarForNewEvents?.calendarIdentifier)
    }
    private func occurrence(_ original: EventRecord, requireStart: Bool = true) -> EKEvent? {
        let start = original.item.start
        let query = store.predicateForEvents(withStart: start.addingTimeInterval(-86400), end: start.addingTimeInterval(86400), calendars: nil)
        // Never use event(withIdentifier:), which can return a series master.
        return store.events(matching: query).first {
            $0.calendar.calendarIdentifier == original.item.calendarID &&
            $0.calendarItemIdentifier == original.item.itemIdentifier &&
            (requireStart ? abs($0.startDate.timeIntervalSince(start)) < 0.001 : $0.occurrenceDate == original.occurrenceDate) && $0.status != .canceled
        }
    }
    func current(_ original: EventRecord, checkVersion: Bool) throws -> EventRecord {
        guard authorization().authorized else { throw NativeFailure(code: "CALENDAR_PERMISSION") }
        store.refreshSourcesIfNecessary()
        guard let event = occurrence(original, requireStart: checkVersion) else { throw NativeFailure(code: "EVENT_NOT_FOUND") }
        let current = Self.record(event)
        if checkVersion && current.version != original.version { throw NativeFailure(code: "EVENT_CONFLICT") }
        return current
    }

    func retainedSource(_ source: RetainedEventSource) throws -> EventRecord {
        guard authorization().authorized else { throw AppFailure(code: .calendarUnavailable) }
        store.refreshSourcesIfNecessary()
        var records: [EventRecord] = []
        if let occurrence = source.occurrence {
            // The record ID contains the prior effective start, which may differ for a detached occurrence.
            let prefix = "\(source.calendarID)|\(source.itemID)|"
            guard source.recordID.hasPrefix(prefix),
                  let start = TimeInterval(source.recordID.dropFirst(prefix.count)), start.isFinite,
                  abs(start) < 400_000_000_000 else { throw AppFailure(code: .calendarUnavailable) }
            let dates = [Date(timeIntervalSinceReferenceDate: start), occurrence.date].sorted()
            let ranges = if dates[1].timeIntervalSince(dates[0]) < 172800 {
                [QueryRange(start: dates[0].addingTimeInterval(-86400), end: dates[1].addingTimeInterval(86400))]
            } else {
                dates.map { QueryRange(start: $0.addingTimeInterval(-86400), end: $0.addingTimeInterval(86400)) }
            }
            for range in ranges {
                let query = store.predicateForEvents(withStart: range.start, end: range.end, calendars: nil)
                let matches = store.events(matching: query).filter { event in
                    event.calendarItemIdentifier == source.itemID && event.status != .canceled &&
                    event.occurrenceDate.map(Instant.init(date:)) == occurrence
                }.map(Self.record)
                records += matches.filter { !records.contains($0) }
            }
        } else if let event = store.calendarItem(withIdentifier: source.itemID) as? EKEvent,
                  event.status != .canceled {
            // The direct EventKit lookup can return the first occurrence of a series.
            guard !event.hasRecurrenceRules, !event.isDetached else { throw AppFailure(code: .calendarUnavailable) }
            records = [Self.record(event)]
        }
        guard authorization().authorized else { throw AppFailure(code: .calendarUnavailable) }
        return try CalendarService.matchRetainedSource(source, in: records,
            sourceAvailable: store.calendar(withIdentifier: source.calendarID) != nil)
    }
    func save(_ draft: EventDraft, original: EventRecord?) throws -> EventRecord {
        guard authorization().authorized else { throw NativeFailure(code: "CALENDAR_PERMISSION") }
        guard original == nil || draft.recurrence == nil else { throw AppFailure(code: .validationFailed, field: .event(.recurrence)) }
        let recurrence = try draft.recurrence.map { try $0.resolved(start: draft.start) }
        store.refreshSourcesIfNecessary()
        let event: EKEvent
        if let original {
            guard let fresh = occurrence(original) else { throw NativeFailure(code: "EVENT_NOT_FOUND") }
            let record = Self.record(fresh)
            guard record.version == original.version else { throw NativeFailure(code: "EVENT_CONFLICT") }
            guard fresh.calendar.allowsContentModifications else { throw NativeFailure(code: "CALENDAR_READ_ONLY") }
            guard !(record.item.recurring || record.detached) || draft.calendarID == record.item.calendarID else { throw NativeFailure(code: "RECURRING_CALENDAR_CHANGE") }
            event = fresh
        } else { event = EKEvent(eventStore: store) }
        guard let target = store.calendar(withIdentifier: draft.calendarID) else { throw NativeFailure(code: "CALENDAR_NOT_FOUND") }
        guard target.allowsContentModifications else { throw NativeFailure(code: "CALENDAR_READ_ONLY") }
        event.title = draft.title; event.startDate = draft.start; event.endDate = draft.end
        event.isAllDay = draft.allDay; event.calendar = target
        event.location = draft.location; event.notes = draft.notes
        if let recurrence { event.timeZone = recurrence.0; event.addRecurrenceRule(recurrence.1) }
        do { try store.save(event, span: .thisEvent, commit: true) }
        catch {
            // A throwing EventKit commit is not proof of rollback. Only an unchanged refetch proves no write.
            let unchanged = original.map { old in occurrence(old).map { Self.record($0).version == old.version } ?? false } ?? false
            throw NativeFailure(code: "CALENDAR_WRITE_FAILED", committed: unchanged ? .no : .unknown)
        }
        let committed = Self.record(event)
        return occurrence(committed).map(Self.record) ?? committed
    }
    func removeCreated(_ original: EventRecord) throws {
        guard authorization().authorized else { throw NativeFailure(code: "CALENDAR_PERMISSION") }
        store.refreshSourcesIfNecessary()
        guard let event = occurrence(original) else { throw NativeFailure(code: "EVENT_NOT_FOUND") }
        guard Self.record(event).version == original.version else { throw NativeFailure(code: "EVENT_CONFLICT") }
        guard event.calendar.allowsContentModifications else { throw NativeFailure(code: "CALENDAR_READ_ONLY") }
        do { try store.remove(event, span: .thisEvent, commit: true) }
        catch {
            let unchanged = occurrence(original).map { Self.record($0).version == original.version } ?? false
            throw NativeFailure(code: "CALENDAR_WRITE_FAILED", committed: unchanged ? .no : .unknown)
        }
    }
    func deleteEvent(_ original: EventRecord) throws {
        let access = authorization()
        guard access.authorized else {
            throw NativeFailure(code: access == .unavailable ? "CALENDAR_UNAVAILABLE" : "CALENDAR_PERMISSION")
        }
        store.refreshSourcesIfNecessary()
        func exact() -> [EKEvent] {
            let start = original.item.start
            let query = store.predicateForEvents(withStart: start.addingTimeInterval(-86400), end: start.addingTimeInterval(86400), calendars: nil)
            return store.events(matching: query).filter {
                $0.calendar.calendarIdentifier == original.item.calendarID &&
                $0.calendarItemIdentifier == original.item.itemIdentifier &&
                abs($0.startDate.timeIntervalSince(start)) < 0.001 &&
                $0.occurrenceDate == original.occurrenceDate && $0.status != .canceled
            }
        }
        let matches = exact()
        guard matches.count == 1, let event = matches.first else {
            throw NativeFailure(code: matches.isEmpty ? "EVENT_NOT_FOUND" : "EVENT_CONFLICT")
        }
        guard Self.record(event).version == original.version else { throw NativeFailure(code: "EVENT_CONFLICT") }
        guard event.calendar.allowsContentModifications else { throw NativeFailure(code: "CALENDAR_READ_ONLY") }
        do { try store.remove(event, span: .thisEvent, commit: true) }
        catch {
            store.refreshSourcesIfNecessary()
            let after = exact()
            let unchanged = authorization().authorized && after.count == 1 && Self.record(after[0]).version == original.version
            throw NativeFailure(code: "CALENDAR_WRITE_FAILED", committed: unchanged ? .no : .unknown)
        }
    }
    private static func record(_ event: EKEvent) -> EventRecord {
        let item = CalendarItem(itemIdentifier: event.calendarItemIdentifier, eventIdentifier: event.eventIdentifier ?? "",
            calendarID: event.calendar.calendarIdentifier, calendarTitle: event.calendar.title,
            colorHex: hex(event.calendar.cgColor), title: event.title ?? "", start: event.startDate, end: event.endDate,
            allDay: event.isAllDay, location: event.location ?? "", notes: event.notes ?? "",
            recurring: event.hasRecurrenceRules || event.isDetached, writable: event.calendar.allowsContentModifications)
        return EventRecord(item: item, occurrenceDate: event.occurrenceDate, lastModified: event.lastModifiedDate, detached: event.isDetached)
    }
    private static func hex(_ color: CGColor) -> String {
        guard let c = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return "557C68" }
        return String(format: "%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}

@MainActor
final class CalendarService: ObservableObject {
    @Published private(set) var calendars: [CalendarInfo] = []
    @Published private(set) var records: [EventRecord] = []
    var events: [CalendarItem] { records.map(\.item) }
    @Published private(set) var accessState: CalendarAccessState = .notDetermined
    @Published private(set) var authorized = false
    @Published private(set) var denied = false
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var refreshedAt: Date?
    @Published private(set) var defaultCalendarID: String?
    private var worker: (any CalendarWorkerProtocol)?
    private var generation = 0
    private var retained: [String: EventRecord] = [:]
    private(set) var accountAccessCount = 0
#if HANNUN_TESTING
    var testSaveDelay = 0
    var syntheticStore: (any NativeSyntheticCalendarPersistence)?
    private var stagedSyntheticEvents: (id: UUID, records: [EventRecord])?
#endif
    let demo: Bool
    init(demo: Bool, emptyPreview: Bool = false) {
        self.demo = demo
        // Hard fence: fake modes never even construct an EKEventStore.
#if HANNUN_TESTING
        worker = nil
#else
        worker = demo ? nil : CalendarWorker()
#endif
        if demo && !emptyPreview {
            accessState = .fullAccess; authorized = true; calendars = DemoData.calendars
            records = DemoData.events.map { EventRecord(item: $0) }
            defaultCalendarID = calendars.first?.id; refreshedAt = Date()
        }
    }
#if HANNUN_TESTING
    convenience init(testWorker: any CalendarWorkerProtocol) {
        self.init(demo: true, emptyPreview: true)
        worker = testWorker
    }
#endif
    private enum RefreshOutcome {
        case adopted, permission, failed(String), superseded
    }
    func refresh(ranges: [QueryRange], now: Date, refreshSources: Bool = false) async {
        _ = await refreshResult(ranges: ranges, now: now, refreshSources: refreshSources)
    }
    private func refreshResult(ranges: [QueryRange], now: Date, refreshSources: Bool = false) async -> RefreshOutcome {
        generation += 1; let token = generation
        loading = true
        guard let worker else { refreshedAt = now; loading = false; return .adopted }
        let access = await worker.authorization()
        guard token == generation else { return .superseded }
        accessState = access; authorized = access.authorized; denied = access.denied
        guard authorized else { records = []; retained = [:]; calendars = []; defaultCalendarID = nil; error = nil; loading = false; return .permission }
        do {
            let snapshot = try await worker.snapshot(ranges: ranges, refreshSources: refreshSources)
            guard token == generation else { return .superseded }
            calendars = snapshot.calendars; records = snapshot.records
            let loadedIDs = Set(records.map { $0.id })
            let sourceIDs = Set(calendars.map(\.id))
            retained = retained.filter { _, record in
                sourceIDs.contains(record.item.calendarID) && !ranges.contains { record.item.start < $0.end && record.item.end > $0.start }
            }
            records += retained.values.filter { !loadedIDs.contains($0.id) }
            error = nil; refreshedAt = now; defaultCalendarID = snapshot.defaultCalendarID
            let count = await worker.accountAccessCount
            guard token == generation else { return .superseded }
            accountAccessCount = count; loading = false
            return .adopted
        } catch {
            guard token == generation else { return .superseded }
            let code = (error as? NativeFailure)?.code ?? "CALENDAR_UNAVAILABLE"
            self.error = code; loading = false
            return .failed(code)
        }
    }
#if HANNUN_TESTING
    @discardableResult func stageSyntheticCalendarEvents(_ records: [EventRecord]) -> Bool {
        guard demo, syntheticStore == nil else { return false }
        stagedSyntheticEvents = (UUID(), records)
        return true
    }
    func refresh(ranges: [QueryRange], now: Date, refreshSources: Bool, explicitUserRefresh: Bool) async {
        guard explicitUserRefresh, refreshSources, demo, syntheticStore == nil, worker == nil else {
            await refresh(ranges: ranges, now: now, refreshSources: refreshSources); return
        }
        let staged = stagedSyntheticEvents
        generation += 1; let token = generation
        loading = true
        guard authorized, error == nil, !Task.isCancelled, token == generation else { loading = false; return }
        if let staged, stagedSyntheticEvents?.id == staged.id {
            retained = [:]; records = staged.records; stagedSyntheticEvents = nil
        }
        refreshedAt = now; loading = false
    }
#endif
    func connect(ranges: [QueryRange], now: Date) async throws {
        guard let worker else { return }
        let granted: Bool
        do { granted = try await worker.requestAccess() }
        catch { throw await connectionFailure(worker) }
        guard granted else { throw await connectionFailure(worker) }
        switch await refreshResult(ranges: ranges, now: now) {
        case .adopted: return
        case .permission:
            throw NativeFailure(code: accessState.denied ? "CALENDAR_PERMISSION" : "CALENDAR_UNAVAILABLE", retryable: !accessState.denied)
        case .failed(let code): throw NativeFailure(code: code, retryable: true)
        case .superseded: throw NativeFailure(code: "CALENDAR_UNAVAILABLE", retryable: true)
        }
    }
    private func connectionFailure(_ worker: any CalendarWorkerProtocol) async -> NativeFailure {
        let access = await worker.authorization()
        generation += 1; loading = false
        accessState = access; authorized = access.authorized; denied = access.denied
        if !authorized { records = []; retained = [:]; calendars = []; defaultCalendarID = nil }
        return NativeFailure(code: access.denied ? "CALENDAR_PERMISSION" : "CALENDAR_UNAVAILABLE", retryable: !access.denied)
    }
    func find(_ id: String) -> EventRecord? { records.first { $0.id == id } ?? retained[id] }
    func lookupRetainedSource(_ source: RetainedEventSource) async throws -> EventRecord {
        guard source.provider == (demo ? .synthetic : .eventKit),
              !source.calendarID.isEmpty, !source.itemID.isEmpty, !source.recordID.isEmpty else {
            throw AppFailure(code: .calendarUnavailable)
        }
        if let worker { return try await worker.retainedSource(source) }
        guard demo, authorized, error == nil else { throw AppFailure(code: .calendarUnavailable) }
        return try Self.matchRetainedSource(source, in: records,
            sourceAvailable: calendars.contains(where: { $0.id == source.calendarID }))
    }
    nonisolated static func matchRetainedSource(_ source: RetainedEventSource, in records: [EventRecord],
                                               sourceAvailable: Bool) throws -> EventRecord {
        let matching = records.filter { $0.matchesRetainedOccurrence(source) }
        let exact = matching.filter { $0.item.calendarID == source.calendarID && $0.id == source.recordID }
        if exact.count == 1, let record = exact.first { return record }
        guard matching.count <= 1 else { throw AppFailure(code: .calendarUnavailable) }
        guard let record = matching.first else {
            throw AppFailure(code: sourceAvailable ? .eventNotFound : .calendarUnavailable)
        }
        guard record.item.calendarID == source.calendarID else {
            throw AppFailure(code: .eventConflict, messageKey: "retained.issue.moved")
        }
        throw AppFailure(code: .eventConflict)
    }
    func current(_ original: EventRecord, checkVersion: Bool) async throws -> EventRecord {
        if let worker {
            let fresh = try await worker.current(original, checkVersion: checkVersion)
            records.removeAll { $0.id == original.id || $0.id == fresh.id }; records.append(fresh)
            retained.removeValue(forKey: original.id); retained[fresh.id] = fresh
            return fresh
        }
        guard authorized else { throw NativeFailure(code: "CALENDAR_PERMISSION") }
        guard let fresh = find(original.id) else { throw NativeFailure(code: "EVENT_NOT_FOUND") }
        guard !checkVersion || fresh.version == original.version else { throw NativeFailure(code: "EVENT_CONFLICT") }
        return fresh
    }
    func save(_ draft: EventDraft, original: EventRecord?) async throws -> EventRecord {
        guard original == nil || draft.recurrence == nil else { throw AppFailure(code: .validationFailed, field: .event(.recurrence)) }
        _ = try draft.recurrence.map { try $0.resolved(start: draft.start) }
        generation += 1; loading = false
#if HANNUN_TESTING
        if demo && testSaveDelay > 0 { let delay = testSaveDelay; testSaveDelay = 0; try await Task.sleep(for: .milliseconds(delay)) }
#endif
        let saved: EventRecord
        if let worker { saved = try await worker.save(draft, original: original) }
        else {
            guard authorized else { throw NativeFailure(code: "CALENDAR_PERMISSION") }
            if let original {
                _ = try await current(original, checkVersion: true)
                guard original.item.writable else { throw NativeFailure(code: "CALENDAR_READ_ONLY") }
                guard !(original.item.recurring || original.detached) || draft.calendarID == original.item.calendarID else { throw NativeFailure(code: "RECURRING_CALENDAR_CHANGE") }
            }
            guard let source = calendars.first(where: { $0.id == draft.calendarID }) else { throw NativeFailure(code: "CALENDAR_NOT_FOUND") }
            guard source.writable else { throw NativeFailure(code: "CALENDAR_READ_ONLY") }
            var item = original?.item ?? CalendarItem(itemIdentifier: UUID().uuidString, eventIdentifier: UUID().uuidString,
                calendarID: source.id, calendarTitle: source.title, colorHex: source.colorHex, title: draft.title,
                start: draft.start, end: draft.end, allDay: draft.allDay, location: draft.location, notes: draft.notes, recurring: false, writable: true)
            item.calendarID = source.id; item.calendarTitle = source.title; item.colorHex = source.colorHex
            item.title = draft.title; item.start = draft.start; item.end = draft.end; item.allDay = draft.allDay
            item.location = draft.location; item.notes = draft.notes
            if original == nil { item.recurring = draft.recurrence != nil }
            saved = EventRecord(item: item, occurrenceDate: original?.occurrenceDate, lastModified: original?.lastModified,
                                detached: original?.detached ?? false, fixtureID: original?.fixtureID,
                                fixturePinKey: original?.fixturePinKey, serial: (original?.serial ?? 0) + 1)
        }
        #if HANNUN_TESTING
        if let syntheticStore {
            var next = records
            if let original { next.removeAll { $0.id == original.id } }
            next.removeAll { $0.id == saved.id }; next.append(saved)
            try syntheticStore.save(records: next, removing: false)
        }
        #endif
        generation += 1
        if let original { records.removeAll { $0.id == original.id }; retained.removeValue(forKey: original.id) }
        records.removeAll { $0.id == saved.id }; records.append(saved); retained[saved.id] = saved
        return saved
    }
    func removeCreated(_ record: EventRecord) async throws {
        generation += 1; loading = false
        if let worker { try await worker.removeCreated(record) }
        else {
            let current = try await current(record, checkVersion: true)
            guard current.item.writable else { throw NativeFailure(code: "CALENDAR_READ_ONLY") }
        }
        #if HANNUN_TESTING
        if let syntheticStore { try syntheticStore.save(records: records.filter { $0.id != record.id }, removing: true) }
        #endif
        generation += 1; loading = false
        records.removeAll { $0.id == record.id }; retained.removeValue(forKey: record.id)
    }
    func requireDeletionAccess() async throws {
        let access = if let worker { await worker.authorization() } else { accessState }
        guard access.authorized else {
            throw NativeFailure(code: access == .unavailable ? "CALENDAR_UNAVAILABLE" : "CALENDAR_PERMISSION")
        }
    }
    func deleteEvent(_ record: EventRecord) async throws {
        guard records.filter({ $0.id == record.id }).count <= 1 else { throw NativeFailure(code: "EVENT_CONFLICT") }
        generation += 1; loading = false
        if let worker { try await worker.deleteEvent(record) }
        else {
            guard authorized else { throw NativeFailure(code: accessState == .unavailable ? "CALENDAR_UNAVAILABLE" : "CALENDAR_PERMISSION") }
            guard let fresh = find(record.id) else { throw NativeFailure(code: "EVENT_NOT_FOUND") }
            guard fresh.version == record.version else { throw NativeFailure(code: "EVENT_CONFLICT") }
            guard fresh.item.writable, calendars.first(where: { $0.id == fresh.item.calendarID })?.writable == true else {
                throw NativeFailure(code: "CALENDAR_READ_ONLY")
            }
        }
#if HANNUN_TESTING
        if let syntheticStore { try syntheticStore.save(records: records.filter { $0.id != record.id }, removing: true) }
#endif
        generation += 1; loading = false
        records.removeAll { $0.id == record.id }; retained.removeValue(forKey: record.id)
    }
    func readAudit(ranges: [QueryRange]) async throws -> [String: Any] {
        guard let worker else { return ["demo": true, "readOnly": true, "calendars": calendars.count, "loadedEvents": records.count, "freshEvents": records.count, "missingFromLoadedSnapshot": 0, "onlyInLoadedSnapshot": 0] }
        let fresh = try await worker.snapshot(ranges: ranges, refreshSources: true)
        accountAccessCount = await worker.accountAccessCount
        let left = Set(records.map { $0.id }), right = Set(fresh.records.map { $0.id })
        return ["demo": false, "readOnly": true, "calendars": fresh.calendars.count, "loadedEvents": left.count,
                "freshEvents": right.count, "missingFromLoadedSnapshot": right.subtracting(left).count, "onlyInLoadedSnapshot": left.subtracting(right).count]
    }
    func audit(ranges: [QueryRange]) async throws -> ReadAudit {
        guard authorized else { throw NativeFailure(code: "CALENDAR_PERMISSION") }
        guard let worker else {
            return ReadAudit(demo: true, calendars: calendars.count, loadedEvents: records.count, freshEvents: records.count,
                             missingFromLoadedSnapshot: 0, onlyInLoadedSnapshot: 0)
        }
        let fresh = try await worker.snapshot(ranges: ranges, refreshSources: true)
        accountAccessCount = await worker.accountAccessCount
        let loaded = Set(records.map(\.id)), latest = Set(fresh.records.map(\.id))
        return ReadAudit(demo: false, calendars: fresh.calendars.count, loadedEvents: loaded.count, freshEvents: latest.count,
                         missingFromLoadedSnapshot: latest.subtracting(loaded).count, onlyInLoadedSnapshot: loaded.subtracting(latest).count)
    }
#if HANNUN_TESTING
    func setFixture(calendars: [CalendarInfo], records: [EventRecord], authorization: String,
                    persistedDefault: String? = nil, restorePersistedDefault: Bool = false) {
        precondition(demo)
        self.calendars = authorization == "authorized" ? calendars : []
        self.records = authorization == "authorized" ? records : []; retained = [:]
        accessState = authorization == "authorized" ? .fullAccess : authorization == "denied" ? .denied : .notDetermined
        authorized = authorization == "authorized"; denied = authorization == "denied"
        defaultCalendarID = restorePersistedDefault ? persistedDefault : self.calendars.first(where: \.writable)?.id
    }
    func externalEdit(_ id: String, record: EventRecord?) {
        precondition(demo); records.removeAll { $0.id == id }; retained.removeValue(forKey: id)
        if let record { records.append(record) }
    }
#endif
}
