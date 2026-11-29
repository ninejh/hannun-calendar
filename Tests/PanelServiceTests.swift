import Foundation

@MainActor
final class ManualPanelClock: PanelClock {
    var snapshot: PanelClockSnapshot
    init(_ now: String, zone: String = "UTC") throws {
        snapshot = PanelClockSnapshot(now: try Instant(now), timeZone: TimeZone(identifier: zone)!, monotonicMilliseconds: 0)
    }
    func advance(_ milliseconds: Int) {
        snapshot.now = Instant(date: snapshot.now.date.addingTimeInterval(Double(milliseconds) / 1000))
        snapshot.monotonicMilliseconds += Int64(milliseconds)
    }
    func jump(_ now: String, zone: String? = nil) throws {
        snapshot.now = try Instant(now)
        if let zone { snapshot.timeZone = TimeZone(identifier: zone)! }
    }
}

final class ServiceMemoryPersistence: BoardPersistence {
    var saved: BoardState
    var failNext = false
    var failAfterNextCommit = false
    var writes = 0
    init(_ state: BoardState) { saved = state }
    func load() throws -> BoardState { saved }
    func save(_ state: BoardState) throws {
        if failNext { failNext = false; throw BoardStorageError(.writeFailed) }
        try state.validate(); saved = state; writes += 1
        if failAfterNextCommit { failAfterNextCommit = false; throw BoardStorageError(.writeFailed, committed: true) }
    }
}

@MainActor
final class RecordingNotifications: NotificationAdapter {
    var current = NotificationPermission(authorization: .authorized, alertsEnabled: true)
    var permissionResult = true
    var permissionRequests = 0
    var settingsReads = 0
    var failSubmit = false
    var holdPermission = false
    var holdSettings = false
    var settingsWaiter: CheckedContinuation<NotificationPermission, any Error>?
    var permissionWaiter: CheckedContinuation<Bool, any Error>?
    var submitted: [LocalPanelNotification] = []
    var onSubmit: ((LocalPanelNotification) -> Void)?
    func settings() async throws -> NotificationPermission {
        settingsReads += 1
        if holdSettings { return try await withCheckedThrowingContinuation { settingsWaiter = $0 } }
        return current
    }
    func requestAlertAuthorization() async throws -> Bool {
        permissionRequests += 1
        let granted: Bool
        if holdPermission { granted = try await withCheckedThrowingContinuation { permissionWaiter = $0 } }
        else { granted = permissionResult }
        current = NotificationPermission(authorization: granted ? .authorized : .denied, alertsEnabled: granted)
        return granted
    }
    func submit(_ notification: LocalPanelNotification) async throws {
        onSubmit?(notification)
        if failSubmit { throw NotificationServiceError(code: .submissionFailed) }
        submitted.append(notification)
    }
}

@main
@MainActor
struct PanelServiceTests {
    static var assertions = 0
    static func expect(_ condition: Bool, _ message: String) {
        assertions += 1
        if !condition { print("FAIL: \(message)"); exit(1) }
    }
    static func conflict(_ action: () throws -> Void, _ message: String) {
        do { try action(); expect(false, message) }
        catch let error as FocusServiceError { expect(error.code == .stateConflict, message) }
        catch { expect(false, "\(message): \(error)") }
    }
    static func board() -> BoardState {
        var state = BoardState(); state.settings.focus.focusSeconds = 60; state.settings.focus.breakSeconds = 60
        return state
    }
    static func subscription(_ date: String = "2026-10-26") -> Subscription {
        let day = DateOnly(date)!
        return Subscription(id: UUID(), name: "Synthetic plan", nextDate: day, cycle: .monthly,
                            amount: "10", currency: "KRW", notify: true, anchorDate: day, scheduleID: UUID())
    }
    static func credit(_ state: BoardState) -> Int {
        state.focusSessions.filter { $0.mode == .focus }.flatMap(\.intervals).reduce(0) { $0 + $1.durationMilliseconds }
    }
    static func main() async throws {
        try await reviewRetention()
        try await reviewNotificationCopy()
        try historyCapacity()
        try await reviewPermissionAndRetention()
        try focusControls()
        try focusRecovery()
        try focusCalendar()
        try focusWire()
        try generatedFocus()
        try await preferences()
        try await subscriptionBoundaries()
        try await submissionFailures()
        try await focusNotifications()
        try await lateEnables()
        try await persistenceWindows()
        try await pendingPreferences()
        try await pendingDisable()
        try await wakeDuringSubmission()
        try await uncertainEnable()
        print("PanelServiceTests: \(assertions) assertions passed (fake notification adapter; real banners NOT RUN)")
    }
    static func reviewRetention() async throws {
        let clock = try ManualPanelClock("2026-11-02T08:00:00.000Z", zone: "America/New_York")
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = clock.snapshot.timeZone
        let current = subscription()
        func attempt(age: Int, state: NotificationAttemptState = .submitted, liveSchedule: Bool = false) -> NotificationAttempt {
            let day = DateOnly(date: calendar.date(byAdding: .day, value: -age, to: clock.snapshot.now.date)!, timeZone: clock.snapshot.timeZone)!
            let id = liveSchedule ? current.id : UUID(), schedule = liveSchedule ? current.scheduleID : UUID()
            return NotificationAttempt(key: "\(id.uuidString.lowercased())/\(schedule.uuidString.lowercased())/\(day)", kind: .subscription,
                                       subscriptionID: id, scheduleID: schedule, dueDate: day, attemptedAt: clock.snapshot.now, state: state)
        }
        var seed = board(); seed.subscriptions = [current]
        let expired = attempt(age: 401), boundary = attempt(age: 400), recent = attempt(age: 399)
        let unsettled = attempt(age: 500, state: .attempted), live = attempt(age: 500, liveSchedule: true), focusID = UUID()
        let focusAttempt = NotificationAttempt(key: focusID.uuidString.lowercased() + "/finished", kind: .focus, sessionID: focusID, attemptedAt: clock.snapshot.now, state: .submitted)
        seed.notificationAttempts = [expired, boundary, recent, unsettled, live, focusAttempt]
        let disk = ServiceMemoryPersistence(seed), store = BoardStore(persistence: disk)
        let service = NotificationService(store: store, clock: clock, adapter: RecordingNotifications())
        _ = try await service.reconcile(.tick)
        expect(store.state.notificationAttempts == seed.notificationAttempts, "A-10 ordinary ticks never prune during an active Undo window")
        _ = try await service.reconcile(.launch)
        expect(store.state.notificationAttempts == [boundary, recent, unsettled, live, focusAttempt], "A-10 startup removes only settled retired billing keys older than 400 civil days")
        let revision = store.state.boardRevision
        _ = try await service.reconcile(.launch)
        expect(store.state.boardRevision == revision, "A-10 repeated startup cleanup is idempotent")
        let failingDisk = ServiceMemoryPersistence(seed), failedStore = BoardStore(persistence: failingDisk)
        failingDisk.failNext = true
        let failedService = NotificationService(store: failedStore, clock: clock, adapter: RecordingNotifications())
        do { _ = try await failedService.reconcile(.launch); expect(false, "A-10 cleanup storage failure must be visible") }
        catch { expect(failedStore.state.notificationAttempts == seed.notificationAttempts, "A-10 failed cleanup preserves all durable dedup records") }
    }
    static func reviewNotificationCopy() async throws {
        let dictionaryURL = URL(fileURLWithPath: #filePath).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Strings.json")
        let dictionaries = try JSONDecoder().decode([String: [String: String]].self, from: Data(contentsOf: dictionaryURL))
        for language in [BoardLanguage.en, .ko] {
            for omitKorean in [false, true] {
                var maps = dictionaries
                if omitKorean { maps["ko"] = [:] }
                let strings = NativeStrings(dictionaries: maps)
                let expected = omitKorean ? "en" : language.rawValue
                let clock = try ManualPanelClock("2026-10-25T08:59:30.000Z"), adapter = RecordingNotifications()
                var seed = board(); seed.settings.language = language; seed.subscriptions = [subscription()]
                let store = BoardStore(initialState: seed)
                let notifications = NotificationService(store: store, clock: clock, adapter: adapter, strings: strings)
                _ = try await notifications.reconcile(.launch); clock.advance(30000)
                _ = try await notifications.reconcile(.tick)
                expect(adapter.submitted.first?.title == dictionaries[expected]?["notification.subscription_title"], "A-9 billing banner uses current language and shared English fallback")
                expect(adapter.submitted.first?.body == seed.subscriptions[0].name, "A-9 subscription name stays literal body text")
                for mode in [FocusMode.focus, .break] {
                    let focusClock = try ManualPanelClock("2026-10-25T08:00:00.000Z"), focusAdapter = RecordingNotifications()
                    var focusSeed = board(); focusSeed.settings.language = language; focusSeed.settings.focus.notifyOnFinish = true; focusSeed.focusTimer.mode = mode
                    let focusStore = BoardStore(initialState: focusSeed), focus = FocusService(store: focusStore, clock: focusClock)
                    let service = NotificationService(store: focusStore, clock: focusClock, adapter: focusAdapter, strings: strings)
                    try focus.command(.start); focusClock.advance(60000)
                    let completion = try focus.reconcile(.tick)
                    if let id = completion.finishedSessionID { await service.submitFocusCompletion(id) }
                    let key = mode == .focus ? "notification.focus_title" : "notification.break_title"
                    expect(focusAdapter.submitted.first?.title == dictionaries[expected]?[key], "A-9 focus/break title uses shared dictionary fallback")
                }
            }
        }
    }
    /// Measure the actual schema3 pretty-printed representation, including a maximum-size memo.
    /// This is a capacity calculation, not permission to discard any focus record.
    static func historyCapacity() throws {
        let now = try Instant("2026-10-25T08:00:00.000Z"), project = UUID()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var rows: [[String: Any]] = []
        for segments in [1, 6] {
            func sample() -> FocusSession {
                let intervals = (0..<segments).map { index in
                    let start = Instant(date: now.date.addingTimeInterval(Double(index * 1500 / segments)))
                    let end = Instant(date: now.date.addingTimeInterval(Double((index + 1) * 1500 / segments)))
                    return FocusInterval(id: UUID(), from: start, to: end, day: DateOnly("2026-10-25")!, timeZone: "UTC", projectID: project, durationMilliseconds: 1500000 / segments)
                }
                return FocusSession(id: UUID(), mode: .focus, projectIDAtStart: project, currentProjectID: project, plannedSeconds: 1500, startedAt: now, intervals: intervals,
                                    completedAt: Instant(date: now.date.addingTimeInterval(1500)), completionKind: .finished)
            }
            var seed = board(); seed.notes = String(repeating: "x", count: 1048576)
            seed.focusSessions = [sample()]
            let one = try encoder.encode(seed).count
            seed.focusSessions.append(sample())
            let perSession = try encoder.encode(seed).count - one
            let overhead = one - perSession
            let count = (8388608 - overhead) / perSession
            seed.focusSessions = (0..<count).map { _ in sample() }
            try seed.validate()
            let atLimit = try encoder.encode(seed).count
            expect(atLimit <= 8388608, "A-10 calculated history fits the board byte limit")
            seed.focusSessions.append(sample())
            expect(try encoder.encode(seed).count > 8388608, "A-10 one extra preserved session reaches the actual encoding limit")
            let days = Double(count) / 20
            rows.append(["intervalsPerSession": segments, "bytesPerSession": perSession, "sessionsBeforeLimit": count,
                         "daysAt20SessionsPerDay": days, "yearsAt20SessionsPerDay": days / 365, "notesBytes": 1048576, "boardBytesAtLimit": atLimit])
            print("A-10 capacity: \(segments) intervals/session, \(perSession) bytes/session, \(count) sessions, \(days) days at 20/day with 1MiB memo")
        }
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: "build/tests/w4-r6-capacity.json"))
    }
    static func reviewPermissionAndRetention() async throws {
        let clock = try ManualPanelClock("2026-10-25T08:00:00.000Z")
        let store = BoardStore(initialState: board()), adapter = RecordingNotifications()
        let service = NotificationService(store: store, clock: clock, adapter: adapter)
        _ = try await service.refreshPermission()
        _ = try await service.reconcile(.launch)
        adapter.current = NotificationPermission(authorization: .denied, alertsEnabled: false)
        clock.advance(60000)
        await service.observePermission(.tick)
        expect(!service.permission.effective && adapter.permissionRequests == 0, "A-15 minute observation notices OS revocation without prompting")
        let reads = adapter.settingsReads
        clock.advance(1000)
        await service.observePermission(.tick)
        expect(adapter.settingsReads == reads, "A-15 running focus does not read OS settings every second")
        adapter.current = NotificationPermission(authorization: .authorized, alertsEnabled: true)
        await service.observePermission(.wake)
        expect(service.permission.effective, "A-15 wake refreshes effective permission")
    }
    static func focusControls() throws {
        let clock = try ManualPanelClock("2026-10-25T08:00:00.000Z")
        var seed = board(); let project = Project(title: "Synthetic project"); seed.projects = [project]
        let store = BoardStore(initialState: seed), service = FocusService(store: store, clock: clock)
        try service.command(.selectProject(project.id))
        try service.command(.start)
        let original = store.state.focusTimer.session!
        expect(original.plannedSeconds == 60 && original.endAt?.value == "2026-10-25T08:01:00.000Z", "start captures UTC deadline")
        let startRevision = store.state.boardRevision
        clock.advance(1_000); _ = try service.reconcile(.tick)
        expect(store.state.boardRevision == startRevision, "ordinary clock tick never writes a counter")
        conflict({ try service.command(.start) }, "single active session")
        conflict({ try service.command(.setMode(.break)) }, "running mode locked")
        conflict({ try service.command(.selectProject(nil)) }, "running project locked")
        clock.advance(19_250)
        try service.command(.pause)
        expect(store.state.focusTimer.session?.remainingSeconds == 40, "pause rounds remaining up")
        expect(store.state.focusTimer.session?.intervals.first?.durationMilliseconds == 20_250, "pause persists exact milliseconds")
        let paused = store.state.focusTimer
        var settings = store.state; settings.settings.focus.focusSeconds = 120; settings.settings.focus.breakSeconds = 180
        try store.commit(settings)
        expect(store.state.focusTimer == paused, "time edits leave active capture unchanged")
        conflict({ try service.command(.setMode(.break)) }, "paused mode locked")
        clock.advance(600_000)
        _ = try service.reconcile(.tick)
        expect(service.projection().remainingSeconds == 40, "paused time never accrues")
        try service.command(.resume)
        expect(store.state.focusTimer.session?.endAt?.value == "2026-10-25T08:11:00.250Z", "resume creates deadline from remaining")
        clock.advance(10_000)
        try service.command(.stop)
        expect(store.state.focusTimer.status == .idle && service.projection().remainingSeconds == 120, "stop resets to next-session settings")
        expect(credit(store.state) == 30_250 && store.state.focusSessions[0].completionKind == .stopped, "stop credits only elapsed focus")
        expect(store.state.focusSessions[0].projectIDAtStart == project.id, "session retains original project")
        let revision = store.state.boardRevision
        try service.command(.stop)
        expect(store.state.boardRevision == revision, "idle stop does not write")
        try service.command(.setMode(.break)); try service.command(.start)
        clock.advance(180_000); _ = try service.reconcile(.tick)
        expect(credit(store.state) == 30_250 && store.state.focusSessions.count == 2, "break excludes focus credit and never starts another session")
        expect(service.projection().todayByProject.first?.seconds == 30, "projection aggregates exact intervals once")
    }
    static func focusRecovery() throws {
        let clock = try ManualPanelClock("2026-10-25T08:00:00.000Z")
        let disk = ServiceMemoryPersistence(board()), store = BoardStore(persistence: disk)
        let service = FocusService(store: store, clock: clock)
        try service.command(.start); clock.advance(10_000)
        disk.failNext = true
        do { try service.command(.pause); expect(false, "pause write must fail") }
        catch let error as BoardStorageError { expect(!error.committed && store.state.focusTimer.status == .running, "failed transition keeps native state") }
        clock.advance(50_000); disk.failNext = true
        do { _ = try service.reconcile(.tick); expect(false, "completion write must fail") }
        catch { expect(credit(store.state) == 0 && service.projection().remainingSeconds == 0, "completion failure shows zero without credit") }
        let completion = try service.reconcile(.tick)
        expect(completion.finishedSessionID != nil && credit(store.state) == 60_000, "same session completion retry commits once")
        let revision = store.state.boardRevision
        _ = try service.reconcile(.tick)
        let restart = FocusService(store: BoardStore(persistence: disk), clock: clock)
        let recovered = try restart.reconcile(.launch)
        expect(recovered.finishedSessionID == nil && disk.saved.boardRevision == revision, "restart never duplicates completed credit/banner")
        try service.command(.stop); try service.command(.start)
        clock.advance(90_000)
        let wake = try FocusService(store: store, clock: clock).reconcile(.wake)
        expect(wake.finishedSessionID == nil && credit(store.state) == 120_000, "sleep/restart includes time to endAt and suppresses past banner")
        try service.command(.stop); try service.command(.start)
        clock.advance(20_000); _ = try service.reconcile(.tick)
        try clock.jump("2026-10-25T08:01:40.000Z")
        _ = try service.reconcile(.clockChanged)
        expect(service.projection().remainingSeconds <= 40, "clock rewind cannot extend remaining")
        clock.advance(40_000); _ = try service.reconcile(.tick)
        expect(credit(store.state) <= 180_000, "rewind never overcredits planned duration")
        try service.command(.stop); try service.command(.start); clock.advance(61_000)
        do { try service.command(.pause); expect(false, "elapsed pause conflicts") }
        catch let error as FocusServiceError {
            expect(error.code == .stateConflict && error.committed && store.state.focusTimer.status == .completed, "elapsed command first commits authoritative completion")
        }
    }
    static func focusCalendar() throws {
        let clock = try ManualPanelClock("2026-10-25T23:59:30.000Z")
        let store = BoardStore(initialState: board()), service = FocusService(store: store, clock: clock)
        try service.command(.start); clock.advance(60_000); _ = try service.reconcile(.tick)
        let intervals = store.state.focusSessions[0].intervals
        expect(intervals.map(\.day.description) == ["2026-10-25", "2026-10-26"] && intervals.map(\.durationMilliseconds) == [30_000,30_000], "midnight splits without changing total")
        expect(service.projection().unassignedTodaySeconds == 30, "today excludes yesterday interval")
        try service.command(.stop); try service.command(.start); clock.advance(20_000)
        clock.snapshot.timeZone = TimeZone(identifier: "Asia/Seoul")!
        _ = try service.reconcile(.timeZoneChanged)
        clock.advance(40_000); _ = try service.reconcile(.tick)
        expect(store.state.focusSessions[1].intervals.map(\.timeZone) == ["GMT", "Asia/Seoul"], "timezone change closes old zone and fixes historical days")
        var seed = board(); let project = Project(title: "Temporary"); seed.projects = [project]
        let deletingStore = BoardStore(initialState: seed), deleting = FocusService(store: deletingStore, clock: clock)
        try deleting.command(.selectProject(project.id)); try deleting.command(.start)
        clock.advance(20_000)
        var removed = deletingStore.state; removed.projects = []; try deletingStore.commit(removed)
        _ = try deleting.reconcile(.tick); clock.advance(40_000); _ = try deleting.reconcile(.tick)
        let session = deletingStore.state.focusSessions[0]
        expect(session.projectIDAtStart == project.id && session.currentProjectID == nil, "project deletion preserves origin and clears future association")
        expect(session.intervals.map(\.projectID) == [project.id,nil], "past credit retained; future credit unassigned")
        expect(deleting.projection().todayByProject.isEmpty && deleting.projection().unassignedTodaySeconds == 40, "deleted project omitted from projection")
    }
    static func generatedFocus() throws {
        // Bounded generated traces: conservation, unique IDs and idempotent settlement.
        // Calendar boundary fixtures include the DST gap, fold and a 30-minute DST shift.
        for (instant, zone) in [("2026-03-08T06:59:30.000Z","America/New_York"),
                                ("2026-11-01T05:59:30.000Z","America/New_York"),
                                ("2026-10-03T15:29:30.000Z","Australia/Lord_Howe"),
                                ("2026-10-25T18:14:30.000Z","Asia/Kathmandu")] {
            for slice in [1,7,13,30,59,60] {
                let clock = try ManualPanelClock(instant, zone: zone)
                let store = BoardStore(initialState: board()), service = FocusService(store: store, clock: clock)
                try service.command(.start)
                var elapsed = 0
                while elapsed < 60 { let step = min(slice,60-elapsed); clock.advance(step*1000); elapsed += step; _ = try service.reconcile(.tick) }
                expect(credit(store.state) == 60_000, "generated duration conserved across DST and tick partition")
                let saved = store.state
                for _ in 0..<3 { _ = try service.reconcile(.tick) }
                expect(store.state == saved, "generated settlement idempotence")
                let entries = saved.focusSessions.flatMap(\.intervals)
                expect(Set(entries.map(\.id)).count == entries.count, "generated interval identity unique")
                expect(entries.allSatisfy { DateOnly(date:$0.from.date,timeZone:TimeZone(identifier:$0.timeZone)!) == $0.day }, "generated day uses recorded zone")
                try saved.validate()
            }
        }
    }
    static func focusWire() throws {
        let clock = try ManualPanelClock("2026-10-25T08:00:00.000Z")
        var seed = board()
        let project = Project(id:UUID(uuidString:"00112233-4455-6677-8899-aabbccddeeff")!,title:"Wire project")
        seed.projects = [project]
        let store = BoardStore(initialState:seed), service = FocusService(store:store,clock:clock)
        let idle = try JSONSerialization.jsonObject(with:JSONEncoder().encode(service.projection())) as! [String:Any]
        for key in ["sessionID","projectID","endAt","completionKind"] { expect(idle[key] is NSNull,"wire has explicit null for \(key)") }
        try service.command(.selectProject(project.id)); try service.command(.start)
        clock.advance(60_000); _ = try service.reconcile(.tick)
        let projection = service.projection(), data = try JSONEncoder().encode(projection)
        let wire = try JSONSerialization.jsonObject(with:data) as! [String:Any]
        expect(wire["projectID"] as? String == "00112233-4455-6677-8899-aabbccddeeff","wire project UUID matches canonical board IDs")
        let totals = wire["todayByProject"] as! [[String:Any]]
        expect(totals.first?["projectID"] as? String == "00112233-4455-6677-8899-aabbccddeeff","wire aggregate UUID joins canonical project ID")
        expect(wire["sessionID"] as? String == store.state.focusTimer.session?.id.uuidString.lowercased(),"wire session UUID canonical")
        expect(try JSONDecoder().decode(FocusProjection.self,from:data) == projection,"wire roundtrip preserves focus projection")
    }
    static func preferences() async throws {
        let clock = try ManualPanelClock("2026-10-25T08:00:00.000Z"), adapter = RecordingNotifications()
        adapter.current = NotificationPermission(authorization: .notDetermined, alertsEnabled: false)
        var seed = board(); var sub = subscription(); sub.notify = false; seed.subscriptions = [sub]
        let store = BoardStore(initialState: seed), service = NotificationService(store: store, clock: clock, adapter: adapter)
        _ = try await service.reconcile(.launch); _ = try await service.refreshPermission()
        expect(adapter.permissionRequests == 0, "launch/read never prompt")
        let reads = adapter.settingsReads
        _ = try await service.setPreference(.subscription(sub.id), enabled: false, baseRevision: store.state.boardRevision, requestID: "off")
        expect(adapter.permissionRequests == 0 && adapter.settingsReads == reads, "disable makes zero OS calls")
        let result = try await service.setPreference(.subscription(sub.id), enabled: true, baseRevision: store.state.boardRevision, requestID: "on")
        expect(result.enabled && result.effective && store.state.subscriptions[0].notify && adapter.permissionRequests == 1, "explicit enable requests alert permission once then commits")
        _ = try await service.setPreference(.subscription(sub.id), enabled: true, baseRevision: 0, requestID: "on")
        expect(adapter.permissionRequests == 1, "same request ledger returns result without another prompt")
        adapter.current = NotificationPermission(authorization: .denied, alertsEnabled: false)
        _ = try await service.refreshPermission()
        expect(store.state.subscriptions[0].notify && !service.permission.effective, "revocation preserves desired flag separately from effective")
        let denied = try await service.setPreference(.focus, enabled: true, baseRevision: store.state.boardRevision, requestID: "denied")
        expect(!denied.enabled && !store.state.settings.focus.notifyOnFinish && adapter.permissionRequests == 1, "denied enable never reprompts")
        do { _ = try await service.setPreference(.subscription(UUID()), enabled: true, baseRevision: store.state.boardRevision, requestID: "missing"); expect(false, "missing item rejected") }
        catch { expect(adapter.permissionRequests == 1, "missing item cannot prompt or resurrect") }
        adapter.current = NotificationPermission(authorization: .notDetermined, alertsEnabled: false); adapter.holdPermission = true
        let task = Task { try await service.setPreference(.focus, enabled: true, baseRevision: store.state.boardRevision, requestID: "held") }
        while adapter.permissionWaiter == nil { await Task.yield() }
        var changed = store.state; changed.notes = "Changed during permission"; try store.commit(changed)
        adapter.permissionWaiter?.resume(returning: true); adapter.permissionWaiter = nil
        do { _ = try await task.value; expect(false, "permission result revalidates revision") }
        catch { expect(!store.state.settings.focus.notifyOnFinish && store.state.notes == changed.notes, "permission race does not overwrite other commit") }
    }
    static func subscriptionBoundaries() async throws {
        for (start, zone, due) in [("2026-10-25T08:59:30.000Z","UTC","2026-10-26"),
                                   ("2026-03-08T12:59:30.000Z","America/New_York","2026-03-09"),
                                   ("2026-11-01T13:59:30.000Z","America/New_York","2026-11-02")] {
            let clock = try ManualPanelClock(start, zone: zone), adapter = RecordingNotifications()
            var seed = board(); seed.subscriptions = [subscription(due)]; seed.layout.hiddenSlots = Set(SlotID.allCases.map(\.rawValue))
            let disk = ServiceMemoryPersistence(seed), store = BoardStore(persistence: disk)
            let service = NotificationService(store: store, clock: clock, adapter: adapter)
            adapter.onSubmit = { notification in expect(disk.saved.notificationAttempts.contains { $0.key == notification.key && $0.state == .attempted }, "attempt durable before OS submit") }
            _ = try await service.reconcile(.launch); clock.advance(30_000)
            _ = try await service.reconcile(.tick); _ = try await service.reconcile(.tick)
            expect(adapter.submitted.count == 1 && store.state.notificationAttempts.first?.state == .submitted, "normal local 09:00 submits once even hidden/unassigned/frontmost-independent")
            try clock.jump(start); _ = try await service.reconcile(.clockChanged); clock.advance(30_000)
            _ = try await service.reconcile(.tick)
            expect(adapter.submitted.count == 1, "repeated billing boundary deduplicated")
        }
        for reason in [PanelClockEvent.launch,.wake,.clockChanged,.timeZoneChanged] {
            let clock = try ManualPanelClock("2026-10-25T08:59:30.000Z"), adapter = RecordingNotifications()
            var seed = board(); seed.subscriptions = [subscription()]
            let store = BoardStore(initialState: seed), service = NotificationService(store: store, clock: clock, adapter: adapter)
            _ = try await service.reconcile(.launch); try clock.jump("2026-10-25T09:00:30.000Z")
            _ = try await service.reconcile(reason); _ = try await service.reconcile(.tick)
            expect(adapter.submitted.isEmpty && store.state.notificationAttempts.isEmpty, "no missed boundary catch-up for \(reason)")
        }
        for delay in [59_000,60_000,7_200_000] {
            let clock = try ManualPanelClock("2026-10-25T08:59:59.000Z"), adapter = RecordingNotifications()
            var seed = board(); seed.subscriptions = [subscription()]
            let service = NotificationService(store:BoardStore(initialState:seed),clock:clock,adapter:adapter)
            _ = try await service.reconcile(.launch); clock.advance(1_000+delay); _ = try await service.reconcile(.tick)
            expect(adapter.submitted.count == (delay < 60_000 ? 1 : 0), "09:00 callback delay bounded to minute")
        }
        let clock = try ManualPanelClock("2026-10-25T11:00:00.000Z"), adapter = RecordingNotifications()
        var seed = board(); seed.subscriptions = [subscription()]
        let service = NotificationService(store:BoardStore(initialState:seed),clock:clock,adapter:adapter)
        _ = try await service.reconcile(.launch)
        expect(adapter.submitted.isEmpty && service.nextSubscriptionBoundary?.value == "2026-10-26T09:00:00.000Z", "11:00 launch arms future day only")
    }
    static func submissionFailures() async throws {
        for failOS in [false,true] {
            let clock = try ManualPanelClock("2026-10-25T08:59:30.000Z"), adapter = RecordingNotifications()
            var seed = board(); seed.subscriptions = [subscription()]
            let disk = ServiceMemoryPersistence(seed), store = BoardStore(persistence:disk)
            let service = NotificationService(store:store,clock:clock,adapter:adapter)
            _ = try await service.reconcile(.launch); clock.advance(30_000)
            if failOS { adapter.failSubmit = true } else { disk.failNext = true }
            _ = try await service.reconcile(.tick)
            expect(adapter.submitted.isEmpty, "failed attempt-save or OS submission sends no successful notification")
            expect(store.state.notificationAttempts.count == (failOS ? 1 : 0), "save failure never submits; OS failure keeps attempt")
            if failOS { expect(store.state.notificationAttempts[0].state == .failed, "OS failure retained as safe failure") }
            adapter.failSubmit = false; _ = try await service.reconcile(.tick)
            expect(adapter.submitted.isEmpty, "same boundary is never retried after failure")
        }
    }
    static func focusNotifications() async throws {
        let clock = try ManualPanelClock("2026-10-25T08:00:00.000Z"), adapter = RecordingNotifications()
        var seed = board(); seed.settings.focus.notifyOnFinish = true
        let store = BoardStore(initialState:seed), focus = FocusService(store:store,clock:clock)
        let notifications = NotificationService(store:store,clock:clock,adapter:adapter)
        try focus.command(.start); clock.advance(60_000)
        let completion = try focus.reconcile(.tick)
        if let id = completion.finishedSessionID { await notifications.submitFocusCompletion(id) }
        if let id = completion.finishedSessionID { await notifications.submitFocusCompletion(id) }
        expect(adapter.submitted.count == 1 && store.state.notificationAttempts.count == 1, "normal focus completion submits once after ledger commit")
        try focus.command(.stop); try focus.command(.start); clock.advance(120_000)
        let wake = try focus.reconcile(.wake)
        expect(wake.finishedSessionID == nil && adapter.submitted.count == 1, "wake/restart completion never produces notification token")
    }
    static func lateEnables() async throws {
        let clock = try ManualPanelClock("2026-10-25T08:59:30.000Z"), adapter = RecordingNotifications()
        var seed = board(); var sub = subscription(); sub.notify = false; seed.subscriptions = [sub]
        let store = BoardStore(initialState:seed), notifications = NotificationService(store:store,clock:clock,adapter:adapter)
        _ = try await notifications.reconcile(.launch)
        clock.advance(40_000)
        _ = try await notifications.setPreference(.subscription(sub.id),enabled:true,baseRevision:store.state.boardRevision,requestID:"late-on")
        _ = try await notifications.reconcile(.tick)
        expect(adapter.submitted.isEmpty, "enable after boundary never replays even a delayed normal callback")
        let focus = FocusService(store:store,clock:clock)
        try focus.command(.start); clock.advance(60_000)
        let completion = try focus.reconcile(.tick)
        _ = try await notifications.setPreference(.focus,enabled:true,baseRevision:store.state.boardRevision,requestID:"late-focus-on")
        if let id = completion.finishedSessionID { await notifications.submitFocusCompletion(id) }
        expect(adapter.submitted.isEmpty, "enable after completion never replays past focus banner")
    }
    static func persistenceWindows() async throws {
        for postReplace in [false,true] {
            let clock = try ManualPanelClock("2026-10-25T08:59:30.000Z"), adapter = RecordingNotifications()
            var seed = board(); seed.subscriptions = [subscription()]
            let disk = ServiceMemoryPersistence(seed), store = BoardStore(persistence:disk)
            let service = NotificationService(store:store,clock:clock,adapter:adapter)
            _ = try await service.reconcile(.launch); clock.advance(30_000)
            if postReplace { disk.failAfterNextCommit = true }
            else { adapter.onSubmit = { _ in disk.failNext = true } }
            _ = try await service.reconcile(.tick)
            expect(disk.saved.notificationAttempts.first?.state == .attempted, "uncertain reservation/settlement retains attempted")
            expect(adapter.submitted.count == (postReplace ? 0 : 1), "post-replace reservation failure is fail closed; settlement failure never resubmits")
            let restarted = NotificationService(store:BoardStore(persistence:disk),clock:clock,adapter:adapter)
            _ = try await restarted.reconcile(.launch)
            try clock.jump("2026-10-25T08:59:30.000Z"); _ = try await restarted.reconcile(.clockChanged)
            clock.advance(30_000); _ = try await restarted.reconcile(.tick)
            expect(adapter.submitted.count == (postReplace ? 0 : 1), "persisted attempted suppresses resubmission after restart/repeated boundary")
        }
    }
    static func pendingPreferences() async throws {
        for cancel in [false,true] {
            let clock = try ManualPanelClock("2026-10-25T08:00:00.000Z"), adapter = RecordingNotifications()
            adapter.current = NotificationPermission(authorization:.notDetermined,alertsEnabled:false)
            adapter.holdPermission = true
            var seed = board(); var sub = subscription(); sub.notify = false; seed.subscriptions = [sub]
            let store = BoardStore(initialState:seed), service = NotificationService(store:store,clock:clock,adapter:adapter)
            let revision = store.state.boardRevision
            let first = Task { try await service.setPreference(.subscription(sub.id),enabled:true,baseRevision:revision,requestID:"pending") }
            while adapter.permissionWaiter == nil { await Task.yield() }
            let duplicate = Task { try await service.setPreference(.subscription(sub.id),enabled:true,baseRevision:revision,requestID:"pending") }
            if cancel { service.cancelPendingPreference(requestID:"pending") }
            else { var deleted = store.state; deleted.subscriptions = []; try store.commit(deleted) }
            adapter.permissionWaiter?.resume(returning:true); adapter.permissionWaiter = nil
            if cancel {
                let result = try await first.value; _ = try await duplicate.value
                expect(!result.enabled && !store.state.subscriptions[0].notify && store.state.boardRevision == revision, "pending Undo suppresses write without undoing OS permission")
            } else {
                do { _ = try await first.value; expect(false,"deleted entity conflicts after permission") } catch {}
                do { _ = try await duplicate.value; expect(false,"duplicate shares conflict") } catch {}
                expect(store.state.subscriptions.isEmpty, "deleted item never resurrected by permission result")
            }
            expect(adapter.permissionRequests == 1, "concurrent same request shares one permission operation")
        }
    }
    static func pendingDisable() async throws {
        let clock = try ManualPanelClock("2026-10-25T08:00:00.000Z"), adapter = RecordingNotifications()
        adapter.current = NotificationPermission(authorization:.notDetermined,alertsEnabled:false); adapter.holdPermission = true
        let store = BoardStore(initialState:board()), service = NotificationService(store:store,clock:clock,adapter:adapter)
        let pending = Task { try await service.setPreference(.focus,enabled:true,baseRevision:0,requestID:"enable") }
        while adapter.permissionWaiter == nil { await Task.yield() }
        let reads = adapter.settingsReads
        _ = try await service.setPreference(.focus,enabled:false,baseRevision:0,requestID:"disable")
        expect(adapter.settingsReads == reads, "disable during permission wait still makes zero OS calls")
        adapter.permissionWaiter?.resume(returning:true); adapter.permissionWaiter = nil
        _ = try await pending.value
        expect(!store.state.settings.focus.notifyOnFinish, "latest disable supersedes pending enable even when disable is a no-op")
    }
    static func wakeDuringSubmission() async throws {
        let clock = try ManualPanelClock("2026-10-25T08:59:30.000Z"), adapter = RecordingNotifications()
        var seed = board(); seed.subscriptions = [subscription()]
        let store = BoardStore(initialState:seed), service = NotificationService(store:store,clock:clock,adapter:adapter)
        _ = try await service.reconcile(.launch); clock.advance(30_000); adapter.holdSettings = true
        let callback = Task { try await service.reconcile(.tick) }
        while adapter.settingsWaiter == nil { await Task.yield() }
        clock.advance(1_000); _ = try await service.reconcile(.wake)
        adapter.settingsWaiter?.resume(returning:adapter.current); adapter.settingsWaiter = nil
        _ = try await callback.value
        expect(adapter.submitted.isEmpty && store.state.notificationAttempts.isEmpty, "explicit wake invalidates a suspended boundary before reservation")
    }
    static func uncertainEnable() async throws {
        let clock = try ManualPanelClock("2026-10-25T08:59:30.000Z"), adapter = RecordingNotifications()
        var seed = board(); var sub = subscription(); sub.notify = false; seed.subscriptions = [sub]
        let disk = ServiceMemoryPersistence(seed), store = BoardStore(persistence:disk)
        let service = NotificationService(store:store,clock:clock,adapter:adapter)
        _ = try await service.reconcile(.launch); clock.advance(40_000); disk.failAfterNextCommit = true
        do { _ = try await service.setPreference(.subscription(sub.id),enabled:true,baseRevision:0,requestID:"uncertain-enable"); expect(false,"post-replace enable reports uncertainty") }
        catch let error as BoardStorageError { expect(error.committed && store.state.subscriptions[0].notify,"committed enable is authoritative despite verification failure") }
        _ = try await service.reconcile(.tick)
        expect(adapter.submitted.isEmpty, "post-replace enable also obeys future-boundary-only policy")
    }
}
