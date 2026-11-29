import Foundation
import CryptoKit

@main
@MainActor
enum CoreTests {
    static var assertions = 0

    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) {
        assertions += 1
        do { guard try condition() else { fatalError("실패: \(message)") } }
        catch { fatalError("실패: \(message) (unexpected error: \(error))") }
    }

    static func freeGridTests() throws {
        let profile1280 = try GridGeometryProfile(viewport: .init(width: 1280, height: 800))
        let profile1440 = try GridGeometryProfile(viewport: .init(width: 1440, height: 900))
        let narrow = try GridGeometryProfile(viewport: .init(width: 480, height: 360))
        expect(abs(profile1280.pitchX - 52.583333333333336) < 1e-9 && profile1440.pitchX == 59.25 && narrow.pitchX == 52, "grid pitch uses actual viewport and minimum")
        let frame = profile1280.frame(for: .init(column: 2, row: 3, width: 6, height: 4))
        expect(abs(frame.origin.x - 121.16666666666667) < 1e-9 && frame.origin.y == 124 && abs(frame.size.width - 301.5) < 1e-9 && frame.size.height == 130, "frame includes grid padding and gap")
        expect(try profile1280.legacyQuantize(0.5) == 0 && profile1280.legacyQuantize(-0.5) == -1 && profile1280.legacyQuantize(1.5) == 1 && profile1280.legacyQuantize(-1.5) == -2, "legacy exact halves round toward smaller integer on both sides")
        let positive = try profile1280.snapDelta(x: profile1280.pitchX * 0.5, y: 18)
        let negative = try profile1280.snapDelta(x: -profile1280.pitchX * 0.5, y: -18)
        let negativeFar = try profile1280.snapDelta(x: -profile1280.pitchX * 1.5, y: -54)
        expect(positive.column == 1 && positive.row == 1 && negative.column == 0 && negative.row == 0 && negativeFar.column == -1 && negativeFar.row == -1, "pointer halves snap right and down on both sides")
        do { _ = try profile1280.snapDelta(x: .infinity, y: 0); fatalError("nonfinite pointer must fail") } catch is BoardStorageError { }
        for viewport in [LayoutViewport(width: .nan, height: 800), .init(width: .infinity, height: 800),
                         .init(width: 0, height: 800), .init(width: -1, height: 800), .init(width: 1280, height: 0),
                         .init(width: 1280, height: .infinity)] {
            do { _ = try GridGeometryProfile(viewport: viewport); fatalError("invalid viewport must fail") } catch is BoardStorageError { }
        }
        for bad in [Double.infinity, Double.nan, Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude] {
            do { _ = try profile1280.legacyQuantize(bad); fatalError("invalid legacy value must fail") } catch is BoardStorageError { }
            do { _ = try profile1280.snapDelta(x: bad, y: 0); fatalError("invalid pointer x must fail") } catch is BoardStorageError { }
            do { _ = try profile1280.snapDelta(x: 0, y: bad); fatalError("invalid pointer y must fail") } catch is BoardStorageError { }
        }
        for (value, expected) in [(0.5 - 1e-8, 0), (0.5 + 1e-8, 1), (-0.5 - 1e-8, -1), (-0.5 + 1e-8, 0)] {
            let snapped = try profile1280.snapDelta(x: value * profile1280.pitchX, y: value * profile1280.pitchY)
            expect(try profile1280.legacyQuantize(value) == expected && snapped.column == expected && snapped.row == expected, "rounding on either side of a midpoint")
        }
        for width in [1e100, Double.greatestFiniteMagnitude] {
            do {
                let extreme = try GridGeometryProfile(viewport: .init(width: width, height: 800))
                let rect = extreme.frame(for: .init(column: 0, row: 0, width: 24, height: 4))
                expect(rect.origin.x.isFinite && rect.size.width.isFinite, "extreme finite viewport never yields an infinite valid frame")
            } catch is BoardStorageError { expect(true, "overflowing viewport is safely rejected") }
        }
        let large = try GridGeometryProfile(viewport: .init(width: 2560, height: 1440))
        expect(abs(large.pitchX - 105.91666666666667) < 1e-9, "large viewport pitch remains elastic")
        let frame1440 = profile1440.frame(for: .init(column: 0, row: 0, width: 18, height: 14))
        expect(frame1440.origin.x == 16 && frame1440.origin.y == 16 && frame1440.size.width == 1052.5 && frame1440.size.height == 490, "1440 viewport frame uses independent values")
        let narrowFrame = narrow.frame(for: .init(column: 2, row: 3, width: 6, height: 4))
        expect(narrowFrame.origin.x == 120 && narrowFrame.origin.y == 124 && narrowFrame.size.width == 298 && narrowFrame.size.height == 130, "narrow viewport keeps minimum pitch and frame")
        let largeFrame = large.frame(for: .init(column: 0, row: 0, width: 18, height: 14))
        expect(abs(largeFrame.size.width - 1892.5) < 1e-9 && largeFrame.size.height == 490, "large viewport frame uses elastic pitch")
        let layout = BoardLayout()
        expect(layout.version == 4, "new boards use layout 4")
        expect(layout.placements[.calendar] == GridRect(column: 0, row: 0, width: 18, height: 14), "calendar default")
        let moved = try GridResolver.place(.calendar, rect: GridRect(column: 0, row: 21, width: 18, height: 14), in: layout)
        expect(moved.placements[.calendar]?.row == 21, "calendar can move without moving slots")
        expect(moved.placements[.wide] == layout.placements[.wide], "other placements survive")
        do {
            _ = try GridResolver.place(.calendar, rect: GridRect(column: 0, row: 14, width: 18, height: 14), in: layout)
            fatalError("overlap must be rejected")
        } catch is GridValidationError { }
        do {
            _ = try GridResolver.place(.calendar, rect: GridRect(column: 0, row: 0, width: 11, height: 14), in: layout)
            fatalError("calendar minimum must be enforced")
        } catch is GridValidationError { }
        var hidden = layout; hidden.hiddenSlots.insert("wide")
        hidden = try GridResolver.place(.calendar, rect: .init(column: 0, row: 14, width: 18, height: 14), in: hidden)
        let restored = try GridResolver.restore(.wide, in: hidden)
        expect(restored.placements[.wide] == GridRect(column: 0, row: 7, width: 18, height: 7), "restoration uses nearest free anchor and deterministic tie")
        expect(restored.placements[.calendar] == hidden.placements[.calendar], "restore leaves visible calendar unchanged")
        var full = layout; full.hiddenSlots = Set(SlotID.allCases.map(\.rawValue))
        full.placements[.calendar] = .init(column: 0, row: 0, width: 24, height: 128)
        try full.validate()
        do { _ = try GridResolver.restore(.wide, in: full); fatalError("full board must reject restore") } catch GridValidationError.collision { }
        expect(full.hiddenSlots.contains("wide"), "failed restore keeps hidden target")
        for item in GridItemID.allCases {
            var isolated = layout
            isolated.hiddenSlots = Set(SlotID.allCases.map(\.rawValue))
            if item != .calendar { isolated.hiddenSlots.remove(item.rawValue) }
            let minimum = item == .calendar ? GridRect(column: 0, row: 0, width: 12, height: 13) : GridRect(column: 18, row: 124, width: 6, height: 4)
            _ = try GridResolver.place(item, rect: minimum, in: isolated)
            let tooSmall = GridRect(column: minimum.column, row: minimum.row, width: minimum.width - 1, height: minimum.height)
            do { _ = try GridResolver.place(item, rect: tooSmall, in: isolated); fatalError("minimum must be enforced") } catch GridValidationError.minimum { }
            let outOfBounds = GridRect(column: minimum.column, row: 125, width: minimum.width, height: minimum.height)
            do { _ = try GridResolver.place(item, rect: outOfBounds, in: isolated); fatalError("boundary must be enforced") } catch GridValidationError.bounds { }
            expect(true, "each grid target enforces minimum and boundary")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/tests/grid-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("board.json")
        var legacy = BoardState(); legacy.layout.version = 3; legacy.boardRevision = 7; legacy.notes = "원문\n🗓️"; legacy.layout.hiddenSlots = ["wide"]
        legacy.projects = [Project(title: "합성 프로젝트", focus: "preserve", nextStep: "next", status: .waiting, progress: 42)]
        legacy.todos = [Todo(id: UUID(), title: "합성 할 일", createdAt: try Instant("2026-10-25T00:00:00.000Z"))]
        legacy.pinnedEventKeys = ["synthetic-pin"]; legacy.hiddenCalendarIDs = ["synthetic-calendar"]; legacy.settings.fontScale = 1.2
        legacy.layout.slots["wide"] = .today; legacy.layout.slots["railTop"] = .projects
        legacy.layout.columnStep = 4; legacy.layout.railBottomStep = 2
        let original = try JSONEncoder().encode(legacy); try original.write(to: url)
        let writerURL = root.appendingPathComponent("writer.json")
        let writer = LocalStateFile(url: writerURL, layoutViewport: .init(width: 1280, height: 800))
        try writer.save(BoardState()); let writerBefore = try Data(contentsOf: writerURL)
        do { try writer.save(legacy); fatalError("legacy layout write must be rejected") } catch is BoardStorageError { }
        expect(try Data(contentsOf: writerURL) == writerBefore, "legacy write cannot replace a layout4 board")
        let memoryStore = BoardStore()
        do { _ = try memoryStore.commit(legacy); fatalError("legacy memory commit must be rejected") } catch is BoardStorageError { }
        expect(memoryStore.state.layout.version == 4, "legacy commit cannot change current state")
        do { _ = try LocalStateFile(url: url).load(); fatalError("legacy without viewport must be protected") } catch is BoardStorageError { }
        expect(try Data(contentsOf: url) == original, "missing viewport preserves source")
        let file = LocalStateFile(url: url, layoutViewport: .init(width: 1280, height: 800))
        let failing = LocalStateFile(url: url, layoutViewport: .init(width: 1280, height: 800), fault: { phase in
            if phase == .beforeReplace { throw BoardStorageError(.writeFailed) }
        })
        do { _ = try failing.load(); fatalError("pre-replace fault must fail") } catch is BoardStorageError { }
        expect(try Data(contentsOf: url) == original, "pre-replace fault preserves source bytes")
        let migrated = try file.load()
        expect(migrated.boardRevision == 8 && migrated.layout.version == 4, "migration has one revision")
        expect(migrated.notes == legacy.notes && migrated.layout.hiddenSlots == legacy.layout.hiddenSlots, "migration preserves content and hidden slots")
        var expected = legacy; expected.boardRevision = 8; expected.layout = migrated.layout
        expect(migrated == expected && migrated.layout.slots == legacy.layout.slots, "migration preserves all non-layout content and swapped assignments")
        expect(try Data(contentsOf: root.appendingPathComponent("board.v4.layout3.backup.json")) == original, "migration backup is exact")
        let backupAttributes = try fm.attributesOfItem(atPath: root.appendingPathComponent("board.v4.layout3.backup.json").path)
        expect((backupAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "backup is private")
        for phase in LocalStateFile.Phase.allCases {
            let directory = root.appendingPathComponent(phase.rawValue); try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let testURL = directory.appendingPathComponent("board.json"); try original.write(to: testURL)
            try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: testURL.path)
            let injected = LocalStateFile(url: testURL, layoutViewport: .init(width: 1280, height: 800), fault: { at in
                if at == phase { throw BoardStorageError(.writeFailed) }
            })
            do { _ = try injected.load(); fatalError("fault \(phase) must be surfaced") }
            catch let error as BoardStorageError {
                let committed = phase == .replaced || phase == .verified
                expect(error.committed == committed, "phase commitment is accurate")
                if !committed {
                    expect(try Data(contentsOf: testURL) == original, "pre-replace fault keeps original")
                    expect((try fm.attributesOfItem(atPath: testURL.path)[.posixPermissions] as? NSNumber)?.intValue == 0o640, "pre-replace fault keeps source mode")
                }
            }
            let retry = try LocalStateFile(url: testURL, layoutViewport: .init(width: 1280, height: 800)).load()
            expect(retry.boardRevision == 8 && retry.notes == legacy.notes, "retry after fault has one revision and preserved data")
        }
        let collisionDir = root.appendingPathComponent("backup-collision"); try fm.createDirectory(at: collisionDir, withIntermediateDirectories: true)
        let collisionURL = collisionDir.appendingPathComponent("board.json"); try original.write(to: collisionURL)
        let existingBackup = collisionDir.appendingPathComponent("board.v4.layout3.backup.json")
        let prior = Data("unrelated backup".utf8); try prior.write(to: existingBackup)
        _ = try LocalStateFile(url: collisionURL, layoutViewport: .init(width: 1280, height: 800)).load()
        let backups = try fm.contentsOfDirectory(at: collisionDir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("board.v4.layout3.backup-") }
        expect(try Data(contentsOf: existingBackup) == prior && backups.count == 1 && Data(contentsOf: backups[0]) == original, "backup collision keeps prior bytes and stores source separately")
        let raceDir = root.appendingPathComponent("race"); try fm.createDirectory(at: raceDir, withIntermediateDirectories: true)
        let raceURL = raceDir.appendingPathComponent("board.json"); try original.write(to: raceURL)
        var other = legacy; other.notes = "external edit"
        let external = try JSONEncoder().encode(other)
        let racing = LocalStateFile(url: raceURL, layoutViewport: .init(width: 1280, height: 800), fault: { phase in
            if phase == .candidateValidated { try external.write(to: raceURL) }
        })
        do { _ = try racing.load(); fatalError("external edit must conflict") } catch let error as BoardStorageError { expect(error.code == .conflict, "external edit produces conflict") }
        expect(try Data(contentsOf: raceURL) == external, "external edit is never overwritten")
        let saved = try Data(contentsOf: url)
        expect(try file.load() == migrated && Data(contentsOf: url) == saved, "restart performs no migration write")
        for viewport in [LayoutViewport(width: 1280, height: 800), LayoutViewport(width: 1440, height: 900)] {
            let layout2: [String: Any] = ["version": 2, "slots": legacy.layout.slots.mapValues(\.rawValue), "hiddenSlots": ["wide"],
                "columnSplit": 0.7, "mainSplit": 0.7, "railSplit": 0.5, "railBottomSplit": 0.75]
            var root3 = try JSONSerialization.jsonObject(with: original) as! [String: Any]; root3["layout"] = layout2
            let data2 = try JSONSerialization.data(withJSONObject: root3)
            let decoded2 = try BoardDecodeResult.decode(data2, viewport: viewport)
            expect(decoded2.state.layout.version == 4 && decoded2.state.boardRevision == 8 && decoded2.state.notes == legacy.notes, "layout2 migrates with one revision and content")
            try decoded2.state.validate()
            let root1: [String: Any] = ["version": 1, "notes": "legacy", "layout": ["version": 1, "hiddenPanels": ["notes"], "columnSplit": 0.7]]
            let decoded1 = try BoardDecodeResult.decode(JSONSerialization.data(withJSONObject: root1), viewport: viewport)
            expect(decoded1.state.layout.version == 4 && decoded1.state.boardRevision == 1 && decoded1.state.notes == "legacy" && decoded1.state.layout.hiddenSlots.contains("railBottom"), "schema1 and layout1 migrate once preserving hidden and content")
            try decoded1.state.validate()
        }
        expect(migrated.layout.migrationNoticePending, "quantized migration retains notice")
        let viewportFixture: [(LayoutViewport, [GridItemID: GridRect])] = [
            (.init(width: 1280, height: 800), [.calendar: .init(column: 0, row: 0, width: 18, height: 17), .wide: .init(column: 0, row: 17, width: 18, height: 5), .railTop: .init(column: 18, row: 0, width: 6, height: 8), .railMiddle: .init(column: 18, row: 0, width: 6, height: 7), .railBottom: .init(column: 18, row: 15, width: 6, height: 7)]),
            (.init(width: 1440, height: 900), [.calendar: .init(column: 0, row: 0, width: 18, height: 17), .wide: .init(column: 0, row: 17, width: 18, height: 7), .railTop: .init(column: 18, row: 0, width: 6, height: 9), .railMiddle: .init(column: 18, row: 0, width: 6, height: 8), .railBottom: .init(column: 18, row: 17, width: 6, height: 7)])]
        var viewportSeed = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        viewportSeed["layout"] = ["version": 2, "columnSplit": 0.75, "mainSplit": 0.75, "railSplit": NSNull(), "railBottomSplit": NSNull(), "slots": legacy.layout.slots.mapValues(\.rawValue), "hiddenSlots": ["railTop"]] as [String: Any]
        let viewportBytes = try JSONSerialization.data(withJSONObject: viewportSeed)
        for (viewport, expected) in viewportFixture {
            expect(try BoardDecodeResult.decode(viewportBytes, viewport: viewport).state.layout.placements == expected,
                   "legacy migration uses independently calculated viewport-specific frames")
        }
        var visibleLegacy = BoardState(); visibleLegacy.layout.version = 3
        let visibleBytes = try JSONEncoder().encode(visibleLegacy)
        let converted = try BoardDecodeResult.decode(visibleBytes, viewport: .init(width: 1280, height: 800)).state.layout
        expect(converted.placements[.calendar] == .init(column: 0, row: 0, width: 18, height: 15), "migration quantizes calendar frame")
        expect(converted.placements[.wide] == .init(column: 0, row: 15, width: 18, height: 7), "migration quantizes wide frame")
        expect(converted.placements[.railTop] == .init(column: 18, row: 0, width: 6, height: 8), "migration quantizes rail top frame")
        expect(converted.placements[.railMiddle] == .init(column: 18, row: 8, width: 6, height: 7), "migration quantizes rail middle frame")
        expect(converted.placements[.railBottom] == .init(column: 18, row: 15, width: 6, height: 7), "migration quantizes rail bottom frame")
        var json = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
        var grid = json["layout"] as! [String: Any]
        var placements = grid["placements"] as! [String: Any]
        var calendar = placements["calendar"] as! [String: Any]
        calendar["width"] = true; placements["calendar"] = calendar; grid["placements"] = placements; json["layout"] = grid
        let bad = try JSONSerialization.data(withJSONObject: json); try bad.write(to: url)
        do { _ = try file.load(); fatalError("boolean geometry must be protected") } catch is BoardStorageError { }
        expect(try Data(contentsOf: url) == bad, "invalid layout is never overwritten")
        for damaged in ["missing", "overlap", "future", "unknown"] {
            var document = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
            var layoutJSON = document["layout"] as! [String: Any]
            var rects = layoutJSON["placements"] as! [String: Any]
            switch damaged {
            case "missing": rects.removeValue(forKey: "wide")
            case "overlap": rects["railTop"] = rects["calendar"]
            case "future": layoutJSON["version"] = 5
            default: layoutJSON["unexpected"] = true
            }
            layoutJSON["placements"] = rects; document["layout"] = layoutJSON
            let invalid = try JSONSerialization.data(withJSONObject: document); try invalid.write(to: url)
            do { _ = try file.load(); fatalError("invalid \(damaged) must be protected") } catch is BoardStorageError { }
            expect(try Data(contentsOf: url) == invalid, "invalid \(damaged) preserves bytes")
        }
        calendar["width"] = 18; calendar["column"] = Int.max
        placements["calendar"] = calendar; grid["placements"] = placements; json["layout"] = grid
        let oversized = try JSONSerialization.data(withJSONObject: json); try oversized.write(to: url)
        do { _ = try file.load(); fatalError("overflowing geometry must be protected") } catch is BoardStorageError { }
        expect(try Data(contentsOf: url) == oversized, "overflowing geometry preserves bytes without crash")
        var damagedLayout = layout
        damagedLayout.placements[.wide] = .init(column: Int.max, row: 0, width: 18, height: 14)
        do { try damagedLayout.validate(); fatalError("overflowing visible geometry must be rejected") } catch is BoardStorageError { }
        do { _ = try GridResolver.place(.calendar, rect: .init(column: 0, row: 0, width: 18, height: 14), in: damagedLayout); fatalError("invalid occupied rect must be rejected") } catch is GridValidationError { }
        damagedLayout.hiddenSlots.insert("wide")
        do { _ = try GridResolver.restore(.wide, in: damagedLayout); fatalError("invalid hidden rect must be rejected") } catch is GridValidationError { }
    }

    static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    static func schemaFourTodoMigration() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/tests/schema4-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true); defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("board.json")
        let now = try Instant("2024-02-29T12:00:00.000Z")
        var board = BoardState(); board.notes = "원본 🗓️"; board.boardRevision = 7
        board.todos = [Todo(id: UUID(), title: "first", createdAt: now), Todo(id: UUID(), title: "completed", completed: true, createdAt: now, completedAt: now)]
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(board)) as! [String: Any]
        object["version"] = 3
        var todos = object["todos"] as! [[String: Any]]
        for index in todos.indices { for key in ["dueDate", "projectID", "recurrence", "completionHistory"] { todos[index].removeValue(forKey: key) } }
        object["todos"] = todos
        let original = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        for phase in LocalStateFile.Phase.allCases {
            let directory = root.appendingPathComponent(phase.rawValue)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let faultURL = directory.appendingPathComponent("board.json"); try original.write(to: faultURL)
            let injected = LocalStateFile(url: faultURL, fault: { if $0 == phase { throw BoardStorageError(.writeFailed) } })
            let store = BoardStore(persistence: injected)
            let committed = phase == .replaced || phase == .verified
            expect(!store.canSave && store.lastError?.committed == committed, "schema3 fault commitment is accurate")
            if !committed { expect(try Data(contentsOf: faultURL) == original, "schema3 failure preserves original bytes") }
            let retry = try LocalStateFile(url: faultURL).load()
            expect(retry.version == 4 && retry.boardRevision == 8 && retry.todos == board.todos, "schema3 interrupted migration retries once without data loss")
            expect(try Data(contentsOf: directory.appendingPathComponent("board.v3.backup.json")) == original, "schema3 interrupted migration retains exact backup")
        }
        try original.write(to: url)
        let file = LocalStateFile(url: url)
        let migrated = try file.load()
        expect(migrated.version == 4 && migrated.boardRevision == 8 && migrated.todos == board.todos && migrated.notes == board.notes, "schema3 migrates once without inferring dates or projects")
        expect(try Data(contentsOf: root.appendingPathComponent("board.v3.backup.json")) == original, "schema3 backup is byte exact")
        let saved = try Data(contentsOf: url)
        expect(try file.load() == migrated && Data(contentsOf: url) == saved, "schema4 restart never repeats migration")
        var malformed = object; var bad = todos; bad[0]["dueDate"] = "2024-02-29"; malformed["todos"] = bad
        let invalid = try JSONSerialization.data(withJSONObject: malformed); try invalid.write(to: url)
        do { _ = try file.load(); fatalError("schema3 extended data must be protected") } catch is BoardStorageError { }
        expect(try Data(contentsOf: url) == invalid, "schema3 unknown todo fields are never silently discarded")
        let future = Data("{\"version\":5}".utf8); try future.write(to: url)
        do { _ = try file.load(); fatalError("future schema must be protected") } catch is BoardStorageError { }
        expect(try Data(contentsOf: url) == future, "future schema remains untouched")
        let anchor = DateOnly("2026-10-01")!, schedule = UUID()
        var large = BoardState()
        large.todos = [Todo(id: UUID(), title: "bounded", createdAt: now, dueDate: anchor,
                            recurrence: TodoRecurrence(scheduleID: schedule, frequency: .daily, interval: 1, anchor: anchor))]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let remaining = 8 * 1_048_576 - (try encoder.encode(large)).count - 32
        large.notes = String(repeating: "x", count: remaining)
        try fm.removeItem(at: url)
        try file.save(large)
        let prior = try Data(contentsOf: url), store = BoardStore(persistence: file)
        var oversized = store.state
        oversized.todos[0].completionHistory.append(TodoCompletion(dueDate: anchor, completedAt: now, scheduleID: schedule))
        oversized.todos[0].dueDate = DateOnly("2026-10-02")!
        do { _ = try store.commit(oversized); fatalError("oversized history must be rejected") } catch is BoardStorageError { }
        let afterOversize = try Data(contentsOf: url)
        expect(store.state == large && afterOversize == prior, "size limit preserves due, history and original bytes atomically")
    }

    static func main() throws {
        try schemaFourTodoMigration()
        expect(BoardState().version == 4, "new boards use schema 4")
        try freeGridTests()
        try stepStorageTests()
        var seoul = Calendar(identifier: .gregorian)
        seoul.timeZone = TimeZone(identifier: "Asia/Seoul")!
        seoul.firstWeekday = 1
        let leap = DayMath.gridDays(for: date("2024-02-15T00:00:00Z"), calendar: seoul)
        expect(leap.count == 35, "윤년 2월은 5줄에 표시")
        expect(seoul.component(.day, from: leap.first!) == 28, "일요일 시작: 1월 28일")
        expect(leap.filter { seoul.component(.month, from: $0) == 2 }.count == 29, "2월 29일 누락 없음")
        let sixRows = DayMath.gridDays(for: date("2026-08-15T00:00:00Z"), calendar: seoul)
        expect(sixRows.count == 42, "6줄이 필요한 8월 31일 표시")
        expect(sixRows.contains { seoul.component(.month, from: $0) == 8 && seoul.component(.day, from: $0) == 31 }, "말일 누락 없음")

        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        expect(DayMath.daysUntil(date("2026-03-09T04:30:00Z"), from: date("2026-03-08T05:30:00Z"), calendar: newYork) == 1,
               "서머타임 23시간 하루도 D-1")
        expect(DayMath.daysUntil(date("2026-11-02T05:30:00Z"), from: date("2026-11-01T04:30:00Z"), calendar: newYork) == 1,
               "서머타임 종료 25시간 하루도 D-1")
        expect(DayMath.countdown(date("2026-10-24T00:10:00+09:00"), from: date("2026-10-23T23:50:00+09:00"), calendar: seoul) == "D-1",
               "20분 후라도 다음 날짜이면 D-1")
        expect(DayMath.countdown(date("2026-10-23T01:00:00+09:00"), from: date("2026-10-23T22:00:00+09:00"), calendar: seoul) == "D-Day", "같은 날짜 D-Day")
        expect(DayMath.countdown(date("2026-10-20T00:00:00+09:00"), from: date("2026-10-23T00:00:00+09:00"), calendar: seoul) == "D+3", "지난 기념일 D+3")

        let day = date("2026-10-23T00:00:00+09:00")
        expect(DayMath.intersects(start: day, end: date("2026-10-24T00:00:00+09:00"), day: day, calendar: seoul), "종일 일정 시작 날짜에 표시")
        expect(!DayMath.intersects(start: day, end: date("2026-10-24T00:00:00+09:00"), day: date("2026-10-24T10:00:00+09:00"), calendar: seoul), "종일 종료 날짜를 중복 표시하지 않음")
        expect(DayMath.intersects(start: date("2026-10-22T23:30:00+09:00"), end: date("2026-10-23T00:30:00+09:00"), day: day, calendar: seoul), "자정을 넘긴 일정 표시")
        expect(!DayMath.intersects(start: date("2026-10-22T23:30:00+09:00"), end: day, day: day, calendar: seoul), "자정에 끝난 일정 다음 날 제외")
        expect(DayMath.intersects(start: day, end: day, day: day, calendar: seoul), "소요시간 0분 일정도 표시")
        expect(DayMath.inclusiveEndDay(start: day, end: date("2026-10-23T23:59:59+09:00"), calendar: seoul) == day,
               "당일 늦게 끝나는 가져온 종일 일정을 전날로 옮기지 않음")
        expect(DayMath.inclusiveEndDay(start: day, end: date("2026-10-24T00:00:00+09:00"), calendar: seoul) == day,
               "다음 날 자정에 끝나는 종일 일정은 시작일 하루")
        expect(DayMath.inclusiveEndDay(start: day, end: date("2026-10-25T23:59:59+09:00"), calendar: seoul) == date("2026-10-25T00:00:00+09:00"),
               "여러 날 일정의 마지막 날 늦은 종료도 마지막 날 포함")
        expect(DayMath.inclusiveEndDay(start: day, end: date("2026-10-26T00:00:00+09:00"), calendar: seoul) == date("2026-10-25T00:00:00+09:00"),
               "여러 날 일정의 배타적 자정 종료")
        expect(DayMath.inclusiveEndDay(start: day, end: day, calendar: seoul) == day, "길이 0인 종일 일정도 시작일 보존")
        expect(DayMath.inclusiveEndDay(start: day, end: day.addingTimeInterval(0.0001), calendar: seoul) == day, "매우 짧은 일정도 종료일이 시작일보다 앞서지 않음")
        expect(DayMath.inclusiveEndDay(start: date("2026-03-07T00:00:00-05:00"), end: date("2026-03-09T00:00:00-04:00"), calendar: newYork) == date("2026-03-08T00:00:00-05:00"),
               "서머타임 시작일에도 마지막 날짜 보존")
        expect(DayMath.inclusiveEndDay(start: date("2026-10-31T00:00:00-04:00"), end: date("2026-11-02T00:00:00-05:00"), calendar: newYork) == date("2026-11-01T00:00:00-04:00"),
               "서머타임 종료일에도 마지막 날짜 보존")

        let legacySettings = Data("{\"desktopMode\":false,\"fontScale\":1.2,\"opacity\":0.9,\"importantOnly\":true,\"showCompletedProjects\":true}".utf8)
        let migrated = try JSONDecoder().decode(BoardSettings.self, from: legacySettings)
        expect(migrated.appearance == .dark, "기존 저장 파일에도 다크 모드 기본 적용")
        expect(!migrated.desktopMode && migrated.fontScale == 1.2 && migrated.importantOnly, "테마 추가 시 기존 화면 설정 보존")
        for appearance in AppAppearance.allCases {
            var settings = BoardSettings()
            settings.appearance = appearance
            let restored = try JSONDecoder().decode(BoardSettings.self, from: JSONEncoder().encode(settings))
            expect(restored.appearance == appearance, "화면 모드 저장·복원: \(appearance.rawValue)")
        }
        let bounded = try JSONDecoder().decode(BoardSettings.self, from: Data("{\"fontScale\":9,\"opacity\":0}".utf8))
        expect(bounded.fontScale == 1.5 && bounded.opacity == 0.75, "편집된 저장 파일의 배율·불투명도 범위 보호")
        for (legacy, expected) in [("진행 중", ProjectStatus.active), ("잠시 대기", .waiting), ("완료", .done)] {
            let migrated = try JSONDecoder().decode(ProjectStatus.self, from: Data("\"\(legacy)\"".utf8))
            expect(migrated == expected, "한국어로 저장된 프로젝트 상태 보존: \(legacy)")
        }
        for (legacy, expected) in [("시스템", AppAppearance.system), ("라이트", .light), ("다크", .dark)] {
            let migrated = try JSONDecoder().decode(AppAppearance.self, from: Data("\"\(legacy)\"".utf8))
            expect(migrated == expected, "한국어로 저장된 화면 설정 보존: \(legacy)")
        }

        let directory = URL(fileURLWithPath: #filePath).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/tests/core-tests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = localFile(url: directory.appendingPathComponent("board.json"))
        expect(tryLoad(storage) == BoardState(), "첫 실행은 예시 없는 빈 상태")
        var state = BoardState()
        state.notes = "한글 메모\n둘째 줄 · 🔖\n" + String(repeating: "긴 메모 ", count: 2000)
        state.projects = [Project(title: "논문", focus: "실험 중", nextStep: "결과 분석", status: .waiting, targetDate: day)]
        state.milestones = [Milestone(title: "제출", date: day)]
        state.hiddenCalendarIDs = ["personal", "company"]
        state.pinnedEventKeys = ["calendar|event|1234"]
        state.projects[0].progress = 65
        state.eventProjectLinks = ["calendar|event": state.projects[0].id.uuidString.lowercased()]
        state.settings.fontScale = 1.5
        try storage.save(state)
        expect(tryLoad(storage) == state, "메모·프로젝트·D-Day·캘린더 필터를 손실 없이 재시작 복원")
        var legacyObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as! [String: Any]
        var legacyProjects = legacyObject["projects"] as! [[String: Any]]
        legacyProjects[0]["status"] = "잠시 대기"
        legacyObject["projects"] = legacyProjects
        var legacyAppearance = legacyObject["settings"] as! [String: Any]
        legacyAppearance["appearance"] = "다크"
        legacyObject["settings"] = legacyAppearance
        let migratedState = try boardDecoder().decode(BoardState.self, from: JSONSerialization.data(withJSONObject: legacyObject))
        expect(migratedState == state, "영어 UI로 바꿔도 기존 한글 메모·프로젝트 데이터와 설정 보존")
        legacyProjects[0].removeValue(forKey: "progress")
        legacyObject["projects"] = legacyProjects
        legacyObject.removeValue(forKey: "eventProjectLinks")
        let upgraded = try boardDecoder().decode(BoardState.self, from: JSONSerialization.data(withJSONObject: legacyObject))
        expect(upgraded.projects[0].progress == 0 && upgraded.projects[0].focus == state.projects[0].focus, "진행률이 없던 기존 프로젝트 텍스트 보존")
        expect(upgraded.eventProjectLinks.isEmpty && upgraded.settings.compact, "기존 파일의 연결 정보·Compact 기본값 이행")
        legacyProjects[0]["progress"] = 180
        legacyObject["projects"] = legacyProjects
        let boundedProgress = try boardDecoder().decode(BoardState.self, from: JSONSerialization.data(withJSONObject: legacyObject))
        expect(boundedProgress.projects[0].progress == 100, "저장 파일의 진행률 범위 보호")
        let attributes = try FileManager.default.attributesOfItem(atPath: storage.url.path)
        expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "로컬 저장 파일은 현재 사용자만 읽기·쓰기")
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        expect((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700, "기존 저장 폴더도 현재 사용자 전용으로 보호")
        let corrupt = Data("{손상된 파일".utf8)
        try corrupt.write(to: storage.url)
        do { _ = try storage.load(); fatalError("손상된 파일을 정상으로 처리함") } catch { assertions += 1 }
        let preserved = try Data(contentsOf: storage.url)
        expect(preserved == corrupt, "읽기 오류가 원본을 덮어쓰지 않음")
        state.version = 99
        try JSONEncoder().encode(state).write(to: storage.url)
        do { _ = try storage.load(); fatalError("미지원 버전을 정상으로 처리함") } catch { assertions += 1 }
        try schemaTwoTests(root: directory.appendingPathComponent("schema2"))
        try schemaThreeTests(root: directory.appendingPathComponent("schema3"))
        print("통과: \(assertions)개 검증 (날짜·서머타임·종일 일정·저장 복원·파일 보호·schema1/2/3→4)")
    }

    static func tryLoad(_ storage: LocalStateFile) -> BoardState? { try? storage.load() }
    static func boardDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[.layoutViewport] = LayoutViewport(width: 1280, height: 800)
        return decoder
    }
    static func localFile(url: URL, defaultWeatherCityID: String? = nil, fault: ((LocalStateFile.Phase) throws -> Void)? = nil) -> LocalStateFile {
        LocalStateFile(url: url, defaultWeatherCityID: defaultWeatherCityID, layoutViewport: LayoutViewport(width: 1280, height: 800), fault: fault)
    }

    static func stepStorageTests() throws {
        // A fresh board writes layout4 only; legacy fixtures below remain migration inputs.
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(BoardState())) as! [String: Any]
        let layout = object["layout"] as! [String: Any]
        expect(layout["version"] as? Int == 4, "new boards persist layout4")
        for key in ["columnStep", "mainStep", "railTopStep", "railMiddleStep", "railBottomStep"] {
            expect(layout[key] == nil, "layout4 excludes legacy step: \(key)")
        }
        expect((layout["placements"] as? [String: Any])?.count == 5, "layout4 persists all five placements")
        expect(["columnSplit", "mainSplit", "railSplit", "railBottomSplit"].allSatisfy { layout[$0] == nil },
               "D86 writes contain no legacy ratios")
        let fm = FileManager.default
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/tests/d86-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        var rich = BoardState()
        rich.boardRevision = 12; rich.notes = "\r\n원문 e\u{301} 👩🏽‍💻\n"
        rich.projects = [Project(title: "keep", focus: "private", nextStep: "next", status: .waiting, progress: 37)]
        rich.todos = [Todo(id: UUID(), title: "todo", createdAt: try Instant("2026-10-25T00:00:00.000Z"))]
        rich.layout.hiddenSlots = ["wide", "railTop"]
        rich.layout.version = 3; rich.layout.columnStep = 4; rich.layout.railBottomStep = 2
        let base = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rich)) as! [String: Any]
        let viewport = LayoutViewport(width: 1280, height: 800)
        func bytes(_ layout: [String: Any], rootVersion: Int = 3) throws -> Data {
            var object = base; object["layout"] = layout; object["version"] = rootVersion
            if rootVersion == 3, var todos = object["todos"] as? [[String: Any]] {
                for index in todos.indices { for key in ["dueDate", "projectID", "recurrence", "completionHistory"] { todos[index].removeValue(forKey: key) } }
                object["todos"] = todos
            }
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        let validLayout = base["layout"] as! [String: Any]
        let ratios: [String: Any] = ["version": 2, "columnSplit": 0.75, "mainSplit": 0.75,
            "railSplit": 294.0/561, "railBottomSplit": 575.0/754,
            "slots": rich.layout.slots.mapValues(\.rawValue), "hiddenSlots": ["wide", "railTop"]]
        let legacy = try bytes(ratios)
        let metadata = try BoardDecodeResult.decode(legacy, viewport: viewport)
        expect(metadata.migrationKind == .schema(3) && !metadata.repairNeeded && metadata.requiresWrite, "layout migration survives root3 decode as nonpersistent metadata")
        let file = LocalStateFile(url: root.appendingPathComponent("board.json"), layoutViewport: viewport)
        try legacy.write(to: file.url)
        let pending = BoardStore(persistence: LocalStateFile(url: file.url))
        expect(!pending.canSave && pending.lastError?.committed == false, "legacy load without viewport defers migration and autosave")
        expect(try Data(contentsOf: file.url) == legacy, "missing viewport preserves original bytes")
        let migrated = try file.load()
        expect(migrated.boardRevision == 13 && migrated.layout.version == 4, "root3 layout2 migration is one revision")
        expect(try { try migrated.layout.validate(); return true }(), "ratio migration yields valid non-overlapping grid")
        expect(migrated.layout.migrationNoticePending, "ratio migration records layout adjustment")
        var expected = rich; expected.boardRevision = 13; expected.layout = migrated.layout
        expect(migrated == expected && migrated.notes.utf8.elementsEqual(rich.notes.utf8), "migration preserves all hidden fields and original Unicode")
        let backup = root.appendingPathComponent("board.v3.backup.json")
        expect(try Data(contentsOf: backup) == legacy, "layout2 backup is byte exact")
        let stable = try Data(contentsOf: file.url)
        let currentMetadata = try BoardDecodeResult.decode(stable)
        expect(currentMetadata.migrationKind == .none && !currentMetadata.repairNeeded && !currentMetadata.requiresWrite,
               "healthy layout3 needs no viewport or migration write")
        expect(!(String(data: stable, encoding: .utf8)!.contains("repairNeeded")) && !(String(data: stable, encoding: .utf8)!.contains("migrationKind")),
               "decode metadata never persists in board JSON")
        let stableTime = try fm.attributesOfItem(atPath: file.url.path)[.modificationDate] as! Date
        expect(try file.load() == migrated && Data(contentsOf: file.url) == stable, "healthy layout3 restart is byte stable")
        expect(try fm.attributesOfItem(atPath: file.url.path)[.modificationDate] as? Date == stableTime, "healthy restart performs no replacement")
        for value in [NSNull(), 0, 5, 2.5, "2", true] as [Any] {
            var damaged = validLayout; damaged["mainStep"] = value
            let original = try bytes(damaged); try original.write(to: file.url)
            let repaired = try file.load()
            expect(repaired.boardRevision == 13 && repaired.layout.version == 4 && repaired.layout.migrationNoticePending,
                   "layout3 repairs damaged scalar and migrates with one revision")
            expect(repaired.notes.utf8.elementsEqual(rich.notes.utf8) && repaired.projects == rich.projects && repaired.todos == rich.todos,
                   "scalar repair preserves hidden entity fields")
            expect(try file.load() == repaired, "repaired restart never increments again")
        }
        var missing = validLayout; missing.removeValue(forKey: "railTopStep")
        let repairMetadata = try BoardDecodeResult.decode(bytes(missing), viewport: viewport)
        expect(repairMetadata.migrationKind == .schema(3) && repairMetadata.repairNeeded && repairMetadata.state.boardRevision == 13,
               "scalar repair and migration use one revision with a real viewport")
        try bytes(missing).write(to: file.url)
        expect(try file.load().boardRevision == 13, "missing step is a recorded repair")
        for sourceVersion in [2,3] {
            var mixed = sourceVersion == 2 ? ratios : validLayout
            mixed[sourceVersion == 2 ? "columnStep" : "columnSplit"] = NSNull()
            let original = try bytes(mixed); try original.write(to: file.url)
            let protected = BoardStore(persistence: file)
            expect(try !protected.canSave && Data(contentsOf: file.url) == original, "version-specific mixed keys protected even when null")
        }
        for version in [0, 4, 77] {
            var future = validLayout; future["version"] = version
            let original = try bytes(future); try original.write(to: file.url)
            let protected = BoardStore(persistence: file)
            expect(try !protected.canSave && Data(contentsOf: file.url) == original, "unrecognized layout version preserves source without fallback")
        }
        for key in ["columnSplit", "mainSplit", "railSplit", "railBottomSplit"] {
            for value in [0, 1, -0.2, 1.2, "0.5", true] as [Any] {
                var damaged = ratios; damaged[key] = value
                try bytes(damaged).write(to: file.url)
                let result = try file.load()
                var repairedReference = ratios; repairedReference[key] = NSNull()
                if key == "railSplit" || key == "railBottomSplit" { repairedReference["railSplit"] = NSNull(); repairedReference["railBottomSplit"] = NSNull() }
                let reference = try BoardDecodeResult.decode(bytes(repairedReference), viewport: viewport).state
                expect(result.layout.placements == reference.layout.placements && result.notes == rich.notes, "damaged ratio uses appropriate automatic fallback and preserves content")
            }
        }
        var automatic = ratios
        for key in ["columnSplit", "mainSplit", "railSplit", "railBottomSplit"] { automatic[key] = NSNull() }
        try bytes(automatic).write(to: file.url)
        let automaticLayout = try file.load().layout
        expect(automaticLayout.version == 4 && automaticLayout.placements.count == 5, "legacy automatic layout migrates to complete grid")
        automatic["columnSplit"] = (1234.0 - 310) / 1234
        try bytes(automatic).write(to: file.url)
        let tied = try file.load().layout.placements
        automatic["columnSplit"] = (1234.0 - 300) / 1234
        let lowerStep = try BoardDecodeResult.decode(bytes(automatic), viewport: viewport).state.layout.placements
        expect(tied == lowerStep, "legacy quantization tie selects smaller step before grid conversion")
        for source in [legacy, try bytes(missing)] {
            for phase in LocalStateFile.Phase.allCases {
                let directory = root.appendingPathComponent(UUID().uuidString)
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent("board.json")
                try source.write(to: url); try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
                let mtime = try fm.attributesOfItem(atPath: url.path)[.modificationDate] as! Date
                let fault = LocalStateFile(url: url, layoutViewport: viewport, fault: { if $0 == phase { throw BoardStorageError(.writeFailed) } })
                let store = BoardStore(persistence: fault)
                let committed = phase == .replaced || phase == .verified
                expect(!store.canSave && store.lastError?.committed == committed, "migration/repair fault has accurate commitment at \(phase)")
                if committed { expect(store.state.boardRevision == 13 && store.state.notes.utf8.elementsEqual(rich.notes.utf8), "postreplace exposes actual committed revision") }
                else {
                    expect(try Data(contentsOf: url) == source, "precommit failure preserves original bytes")
                    expect((try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o640, "precommit failure preserves mode")
                    expect(try fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == mtime, "precommit failure preserves mtime")
                }
                let healthy = LocalStateFile(url: url, layoutViewport: viewport)
                expect(try healthy.load().boardRevision == 13, "fault retry commits exactly once")
                let copies = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains("backup") }
                expect(try copies.count == 1 && Data(contentsOf: copies[0]) == source, "fault retry reuses exact backup")
                expect((try fm.attributesOfItem(atPath: copies[0].path)[.posixPermissions] as? NSNumber)?.intValue == 0o600, "backup is private0600")
            }
        }
    }

    static func schemaThreeTests(root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let notes = "\r\n원문 e\u{301} 👩🏽‍💻\n" + String(repeating: "large\n", count: 220_000)
        let base: [String: Any] = ["version":2, "boardRevision":41, "notes":notes,
            "projects":[["id":"a90a7b2b-eaa9-4c5a-a6ab-818e03c4ad5a", "title":"first", "focus":"focus", "nextStep":"next", "status":"waiting", "progress":37, "colorHex":"557C68", "targetDate":"2024-02-29"],
                        ["id":"0717e3c6-d2e3-4478-af80-633980bc43ae", "title":"second"]],
            "milestones":[["id":"0717e3c6-d2e3-4478-af80-633980bc43ae", "title":"leap", "date":"2024-02-29"]],
            "pinnedEventKeys":["pin"], "hiddenCalendarIDs":["hidden"], "eventProjectLinks":["pin":"a90a7b2b-eaa9-4c5a-a6ab-818e03c4ad5a"],
            "settings":["language":"ko", "opacity":0.8, "fontScale":1.2, "appearance":42, "weekStart":[]],
            "layout":["version":1, "columnSplit":0.61, "mainSplit":0.65, "railSplit":0.33, "railBottomSplit":0.47,
                      "hiddenPanels":["projects","notes","today","deadlines"]]]
        for panels in [["notes", "future-panel"], ["notes", "notes", "future-panel", "projects"]] {
            var tolerant = base
            var layout = base["layout"] as! [String: Any]; layout["hiddenPanels"] = panels
            tolerant["layout"] = layout
            let migrated = try boardDecoder().decode(BoardState.self, from: JSONSerialization.data(withJSONObject: tolerant))
            var knownOnly = tolerant
            var knownLayout = layout; knownLayout["hiddenPanels"] = panels.filter { ["projects", "today", "deadlines", "notes"].contains($0) }
            knownOnly["layout"] = knownLayout
            let known = try boardDecoder().decode(BoardState.self, from: JSONSerialization.data(withJSONObject: knownOnly))
            expect(migrated.layout.placements == known.layout.placements && migrated.layout.version == 4,
                   "A-7 legacy unknown panels do not affect migrated geometry")
            expect(migrated.layout.hiddenSlots.contains("railBottom") && !migrated.layout.hiddenSlots.contains("railTop"),
                   "A-7 legacy filtering preserves known hidden slots only")
        }
        let bytes = try JSONSerialization.data(withJSONObject: base, options: [.sortedKeys])
        let hash = SHA256.hash(data: bytes)
        for version in [1,2] {
            var object = base; object["version"] = version
            if version == 1 { object["projects"] = []; object["milestones"] = [] }
            let original = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            for phase in LocalStateFile.Phase.allCases {
                let folder = root.appendingPathComponent("v\(version)-\(phase.rawValue)")
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let board = folder.appendingPathComponent("board.json")
                try original.write(to: board)
                try fm.setAttributes([.posixPermissions:0o640], ofItemAtPath:board.path)
                let mtime = try fm.attributesOfItem(atPath: board.path)[.modificationDate] as! Date
                let fault = localFile(url: board, fault: { step in if step == phase { throw BoardStorageError(.writeFailed) } })
                let store = BoardStore(persistence:fault)
                expect(!store.canSave, "migration failure pauses writes at \(phase)")
                let committed = phase == .replaced || phase == .verified
                expect(store.lastError?.committed == committed, "committed boundary at \(phase)")
                let after = try Data(contentsOf:board)
                if committed {
                    expect(store.state.version == 4 && store.state.notes.utf8.elementsEqual(notes.utf8), "postreplace error exposes committed candidate")
                    expect(try boardDecoder().decode(BoardState.self, from:after).version == 4, "replacement is valid schema4")
                    expect((try fm.attributesOfItem(atPath:board.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600, "replaced file private")
                } else {
                    expect(SHA256.hash(data:after) == SHA256.hash(data:original), "fault preserves original hash")
                    expect((try fm.attributesOfItem(atPath:board.path)[.posixPermissions] as? NSNumber)?.intValue == 0o640, "fault preserves original mode")
                    expect(try fm.attributesOfItem(atPath:board.path)[.modificationDate] as? Date == mtime, "fault preserves original mtime")
                }
                let healthy = localFile(url:board)
                let loaded = try healthy.load()
                expect(loaded.notes.utf8.elementsEqual(notes.utf8) && loaded.version == 4, "restart retries migration without truncation")
                let stable = try Data(contentsOf:board)
                expect(try healthy.load() == loaded && Data(contentsOf:board) == stable, "repeat load is byte stable")
                let backups = try fm.contentsOfDirectory(at:folder, includingPropertiesForKeys:nil).filter { $0.lastPathComponent.hasPrefix("board.v\(version).backup") }
                expect(backups.count == 1, "retry reuses verified backup")
                expect(try Data(contentsOf:backups[0]) == original, "backup byte exact after failure")
                expect((try fm.attributesOfItem(atPath:backups[0].path)[.posixPermissions] as? NSNumber)?.intValue == 0o600, "backup private")
            }
        }
        let file = localFile(url:root.appendingPathComponent("board.json"))
        try bytes.write(to:file.url)
        let loaded = try file.load()
        expect(loaded.boardRevision == 42 && loaded.layout.version == 4, "v2 migration increments revision once")
        expect(loaded.layout.hiddenSlots == Set(SlotID.allCases.map(\.rawValue)), "all hidden panels map to physical slots")
        expect(loaded.layout.slots["railBottom"] == .subscriptions && loaded.notes.utf8.elementsEqual(notes.utf8), "hidden notes remains hidden subscriptions with original notes")
        expect(try { try loaded.layout.validate(); return loaded.layout.placements.count == 5 }(), "all legacy ratios converted to valid placements using explicit viewport")
        expect(loaded.projects.map(\.title) == ["first","second"] && loaded.projects[0].focus == "focus" && loaded.projects[0].progress == 37 && loaded.projects[0].status == .waiting, "IDs, order, hidden fields preserved")
        expect(loaded.projects[0].targetDay == DateOnly("2024-02-29") && loaded.milestones[0].day == DateOnly("2024-02-29"), "schema2 civil dates unchanged")
        expect(!loaded.networkBudgetInitialized && loaded.subscriptions.isEmpty && loaded.focusTimer.status == .idle && !loaded.settings.focus.notifyOnFinish, "schema3 defaults have no side effects")
        expect(loaded.settings.language == .ko && loaded.settings.appearance == .dark && loaded.settings.weekStart == .system && loaded.settings.opacity == 0.8, "damaged settings repair independently")
        let backup = root.appendingPathComponent("board.v2.backup.json")
        expect(try SHA256.hash(data:Data(contentsOf:backup)) == hash, "v2 backup hash")
        let backupMtime = try fm.attributesOfItem(atPath:backup.path)[.modificationDate] as! Date
        try bytes.write(to:file.url)
        _ = try file.load()
        expect(try fm.attributesOfItem(atPath:backup.path)[.modificationDate] as? Date == backupMtime, "identical backup reused without mutation")
        // A truncated previous attempt is retained; a new exclusive backup is selected.
        try Data("partial".utf8).write(to:backup)
        try bytes.write(to:file.url)
        _ = try file.load()
        expect(try Data(contentsOf:backup) == Data("partial".utf8), "partial backup never overwritten")
        for raw in ["{\"version\":3}", "{\"version\":3,\"layout\":{\"version\":1}}", "{\"version\":3,\"futureField\":1}", "{\"version\":4}", "{\"version\":3,\"layout\":{\"version\":2,\"slots\":{}}}", "{\"version\":2,\"layout\":{\"version\":1,\"futureField\":1}}", "{\"version\":2,\"boardRevision\":9223372036854775807}"] {
            let original = Data(raw.utf8); try original.write(to:file.url)
            let protected = BoardStore(persistence:file)
            expect(try !protected.canSave && Data(contentsOf:file.url) == original, "unknown/future/invalid remains protected")
        }
        let cityRoot = root.appendingPathComponent("city-default")
        try fm.createDirectory(at:cityRoot,withIntermediateDirectories:true)
        let cityURL = cityRoot.appendingPathComponent("board.json")
        let cityFile = localFile(url:cityURL,defaultWeatherCityID:"seoul")
        expect(try cityFile.load().settings.weather.cityID == "seoul", "new board uses injected safe local city")
        try Data("{\"version\":2,\"notes\":\"city seed\"}".utf8).write(to:cityURL)
        expect(try cityFile.load().settings.weather.cityID == "seoul", "migration captures safe local city once")
        expect(try localFile(url:cityURL,defaultWeatherCityID:"tokyo").load().settings.weather.cityID == "seoul", "later OS zone mapping cannot replace persisted weather city")
        let racingRoot = root.appendingPathComponent("concurrent")
        try fm.createDirectory(at:racingRoot,withIntermediateDirectories:true)
        let racingURL = racingRoot.appendingPathComponent("board.json")
        let newer = Data("{\"version\":2,\"notes\":\"newer write\"}".utf8)
        try bytes.write(to:racingURL)
        let racingFile = localFile(url:racingURL,fault:{ phase in
            if phase == .beforeReplace { try newer.write(to:racingURL) }
        })
        let racingStore = BoardStore(persistence:racingFile)
        expect(!racingStore.canSave && racingStore.lastError?.committed == false, "source race before replace pauses migration")
        expect(try Data(contentsOf:racingURL) == newer, "staging cannot overwrite a newer source")
        let retryFile = localFile(url:root.appendingPathComponent("retry.json"))
        try Data("{bad".utf8).write(to:retryFile.url)
        let retryStore = BoardStore(persistence:retryFile)
        expect(!retryStore.canSave, "failed load pauses autosave")
        try bytes.write(to:retryFile.url)
        expect(try retryStore.retryLoad().notes.utf8.elementsEqual(notes.utf8) && retryStore.canSave, "explicit retry reloads source before enabling writes")
    }

    static func schemaTwoTests(root: URL) throws {
        // A whole-board decode must survive a damaged settings scalar.
        let fallback = try? boardDecoder().decode(BoardState.self, from: Data("""
        {"version":2,"notes":"한글\n메모 🗓️","settings":{"appearance":42,"weekStart":[],"compact":"wrong","fontScale":{},"language":null}}
        """.replacingOccurrences(of: "한글\n메모", with: "한글\\n메모").utf8))
        expect(fallback?.notes == "한글\n메모 🗓️", "bad setting scalars must retain Unicode notes")
        expect(fallback?.settings.appearance == .dark && fallback?.settings.weekStart == .system,
               "bad appearance/weekStart fall back independently")

        for text in ["2026-02-31", "1900-02-29", "0000-01-01", "10000-01-01", "2026-1-01", "２０２６-01-01"] {
            expect(DateOnly(text) == nil, "strict civil date rejects \(text)")
        }
        let boundaries = ["0001-01-01", "0099-12-31", "1582-10-10", "2000-02-29", "2026-12-25", "9999-12-31"]
        for text in boundaries {
            let value = DateOnly(text)!
            expect(try JSONDecoder().decode(DateOnly.self, from: JSONEncoder().encode(value)) == value,
                   "DateOnly encode/decode round trip \(text)")
        }
        expect(DateOnly("2026-03-09")!.ordinal - DateOnly("2026-03-08")!.ordinal == 1, "civil spring DST day")
        expect(DateOnly("2026-11-02")!.ordinal - DateOnly("2026-11-01")!.ordinal == 1, "civil fall DST day")
        expect(DateOnly("2000-03-01")!.ordinal - DateOnly("2000-02-28")!.ordinal == 2, "century leap day")
        // Generated values use Foundation as an independent modern-date oracle.
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let epoch = date("2000-01-01T12:00:00Z")
        for offset in stride(from: 0, through: 146097, by: 137) {
            let instant = utc.date(byAdding: .day, value: offset, to: epoch)!
            let civil = DateOnly(date: instant, timeZone: utc.timeZone)!
            expect(civil.ordinal - DateOnly("2000-01-01")!.ordinal == offset, "civil ordinal agrees with independent 400-year oracle")
            expect(DateOnly(civil.description) == civil, "generated civil date parse round trip")
        }
        let original = date("2026-12-24T15:00:00Z")
        let seoul = TimeZone(identifier: "Asia/Seoul")!
        expect(DateOnly(date: original, timeZone: seoul)?.description == "2026-12-25", "legacy Date converts in migration zone")
        expect(DayMath.text(original, format:"yyyy-MM-dd", timeZone:seoul) == "2026-12-25", "cached formatting uses Seoul")
        expect(DayMath.text(original, format:"yyyy-MM-dd", timeZone:TimeZone(identifier:"America/New_York")!) == "2026-12-24", "formatting cache updates for zone changes")
        expect(DayMath.text(original, format:"yyyy-MM-dd", timeZone:seoul) == "2026-12-25", "formatting cache switches back without stale dates")
        let civil = DateOnly("2026-12-25")!
        for zone in ["Asia/Seoul", "Europe/London", "America/New_York"] {
            expect(DateOnly(date: civil.date(in: TimeZone(identifier: zone)!), timeZone: TimeZone(identifier: zone)!) == civil,
                   "compatibility date retains the civil date in \(zone)")
        }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = localFile(url: root.appendingPathComponent("board.json"))
        let legacy = Data("""
        {"version":1,"notes":"legacy\\n🔖","projects":[{"id":"A90A7B2B-EAA9-4C5A-A6AB-818E03C4AD5A","title":"Sample","focus":"keep focus","nextStep":"keep next","status":"진행 중","targetDate":0,"colorHex":"bad","progress":140}],"milestones":[{"id":"0717e3c6-d2e3-4478-af80-633980bc43ae","title":"Sample launch","date":0}],"eventProjectLinks":{"orphan":"legacy-missing-id","linked":"A90A7B2B-EAA9-4C5A-A6AB-818E03C4AD5A"},"settings":{"desktopMode":false,"fontScale":1.2,"opacity":0.8}}
        """.utf8)
        try legacy.write(to: file.url)
        try FileManager.default.setAttributes([.posixPermissions:0o640], ofItemAtPath:file.url.path)
        let otherBackup = root.appendingPathComponent("board.v1.backup.json")
        let otherBytes = Data("older backup — retain".utf8)
        try otherBytes.write(to: otherBackup)
        let loaded = try file.load()
        expect(loaded.version == 4 && loaded.boardRevision == 1, "v1 migrates once to schema4/layout4 revision one")
        expect(loaded.projects[0].targetDay! >= DateOnly("2000-12-31")! && loaded.projects[0].targetDay! <= DateOnly("2001-01-02")!,
               "legacy zero uses Apple's 2001 reference epoch, in any migration time zone")
        expect(loaded.projects[0].focus == "keep focus" && loaded.projects[0].nextStep == "keep next", "migration retains hidden project fields")
        expect(loaded.projects[0].progress == 100 && loaded.projects[0].colorHex == "98C8B2", "load normalizes legacy progress/color")
        expect(!loaded.settings.desktopMode && loaded.settings.fontScale == 1.2 && loaded.settings.opacity == 0.8, "legacy settings survive")
        expect(loaded.eventProjectLinks["orphan"] == "legacy-missing-id", "loaded dangling links survive")
        expect(loaded.eventProjectLinks["linked"] == "a90a7b2b-eaa9-4c5a-a6ab-818e03c4ad5a", "legacy project UUID casing keeps links connected")
        expect(try Data(contentsOf: otherBackup) == otherBytes, "a different pre-existing backup is never overwritten")
        let backups = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("board.v1.backup") && $0 != otherBackup }
        expect(backups.count == 1, "migration creates an exclusive suffixed backup")
        expect(try Data(contentsOf: backups[0]) == legacy, "v1 backup is byte exact")
        for url in [file.url, backups[0]] {
            expect((try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600,
                   "new board and backup are private")
        }
        let migratedBytes = try Data(contentsOf: file.url)
        expect(try file.load() == loaded && Data(contentsOf: file.url) == migratedBytes, "v2 load does not migrate/rewrite again")
        let object = try JSONSerialization.jsonObject(with:migratedBytes) as! [String:Any]
        let projectJSON = (object["projects"] as! [[String:Any]])[0]
        expect(projectJSON["targetDate"] is String, "persistent target is date-only, not a numeric instant")
        expect(projectJSON["id"] as? String == "a90a7b2b-eaa9-4c5a-a6ab-818e03c4ad5a", "wire UUID output is canonical lowercase")
        expect(loaded.layout.columnSplit == nil && loaded.layout.hiddenPanels.isEmpty, "missing layout preserves automatic UI baseline")
        let layoutJSON = object["layout"] as! [String:Any]
        expect(layoutJSON["version"] as? Int == 4 && (layoutJSON["placements"] as? [String: Any])?.count == 5 &&
               ["columnStep","mainStep","railTopStep","railMiddleStep","railBottomStep"].allSatisfy { layoutJSON[$0] == nil },
               "automatic legacy preferences persist as layout4 placements")

        let persistence = FaultingPersistence(file: file)
        let store = BoardStore(persistence: persistence)
        var candidate = store.state; candidate.notes = "committed Unicode\n✅"
        let committed = try store.commit(candidate, baseRevision: 1)
        expect(try committed.boardRevision == 2 && file.load().notes == candidate.notes, "ACK is a durable commit")
        persistence.failureAfterWrite = false
        candidate.notes = "must not publish"
        do { _ = try store.commit(candidate); expect(false,"write fault must fail") }
        catch let error as BoardStorageError { expect(!error.committed, "pre-write error reports committed=false") }
        expect(try store.state == committed && file.load() == committed, "failed candidate never replaces durable base")
        persistence.failureAfterWrite = true
        candidate.notes = "already committed"
        do { _ = try store.commit(candidate); expect(false,"post-write verification fault must be surfaced") }
        catch let error as BoardStorageError { expect(error.committed, "post-replace error reports committed=true") }
        expect(try store.state.notes == candidate.notes && file.load().notes == candidate.notes, "post-replace failure retains actual committed state")
        persistence.failureAfterWrite = nil
        let stable = store.state
        do { _ = try store.commit(stable, baseRevision:0); expect(false,"stale revision must fail") }
        catch let error as BoardStorageError { expect(error.code == .conflict, "stale revision is a board conflict") }
        expect(store.lastError?.code == .conflict, "flush retains the latest conflict outcome")
        expect(try store.commit(stable).boardRevision == stable.boardRevision, "unchanged flush does not increment revision")
        let committedLoad = BoardStore(persistence: CommittedLoadFailure(state: stable))
        expect(committedLoad.state == stable && !committedLoad.canSave,
               "a committed migration failure retains committed state while pausing autosave")
        var invalid = stable
        invalid.projects[0].colorHex = ""
        do { _ = try store.commit(invalid); expect(false,"empty color must be rejected on write") }
        catch let error as BoardStorageError { expect(error.code == .invalidData && !error.committed,"invalid new color reports validation failure") }
        expect(store.lastError?.code == .invalidData, "flush retains a validation failure instead of reporting a successful no-op")
        expect(store.state == stable, "invalid candidate leaves durable base unchanged")
        var maximum = BoardState(); maximum.boardRevision = Int.max
        let maximumStore = BoardStore(initialState: maximum)
        expect(try maximumStore.commit(maximum).boardRevision == Int.max, "an unchanged flush never needs a new revision")
        maximum.notes = "cannot overflow"
        do { _ = try maximumStore.commit(maximum); expect(false,"revision exhaustion must not overflow") }
        catch let error as BoardStorageError { expect(error.code == .protectedData && !error.committed,"revision exhaustion preserves the old base") }

        let directRoot = root.appendingPathComponent("direct")
        try FileManager.default.createDirectory(at:directRoot, withIntermediateDirectories:true)
        let direct = localFile(url:directRoot.appendingPathComponent("board.json"))
        try legacy.write(to:direct.url)
        try direct.save(loaded)
        expect(try Data(contentsOf:directRoot.appendingPathComponent("board.v1.backup.json")) == legacy,
               "even a direct save preserves existing v1 bytes before replacement")
        try legacy.write(to: direct.url)
        _ = try direct.load()
        let reused = try FileManager.default.contentsOfDirectory(at:directRoot, includingPropertiesForKeys:nil)
            .filter { $0.lastPathComponent.hasPrefix("board.v1.backup") }
        expect(reused.count == 1, "a retry reuses an identical private backup without overwriting it")

        let noVersionRoot = root.appendingPathComponent("no-version")
        try FileManager.default.createDirectory(at:noVersionRoot, withIntermediateDirectories:true)
        let noVersion = localFile(url:noVersionRoot.appendingPathComponent("board.json"))
        let unversioned = Data("{\"notes\":\"old sample\"}".utf8)
        try unversioned.write(to:noVersion.url)
        expect(try noVersion.load().version == 4, "missing version means schema1 and migrates to schema4")
        expect(try Data(contentsOf:noVersionRoot.appendingPathComponent("board.v1.backup.json")) == unversioned,
               "unversioned migration also preserves exact original bytes")

        let blockedRoot = root.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at:blockedRoot, withIntermediateDirectories:true)
        let blocked = localFile(url:blockedRoot.appendingPathComponent("board.json"))
        try legacy.write(to:blocked.url)
        try FileManager.default.createSymbolicLink(at:blockedRoot.appendingPathComponent("board.v1.backup.json"), withDestinationURL:direct.url)
        do { _ = try blocked.load(); expect(false,"unsafe backup prevents migration") } catch {}
        expect(try Data(contentsOf:blocked.url) == legacy, "backup failure leaves the migration source untouched")

        let badColor = Data("{\"version\":1,\"milestones\":[{\"id\":\"0717e3c6-d2e3-4478-af80-633980bc43ae\",\"title\":\"keep\",\"date\":0,\"colorHex\":42}]}".utf8)
        expect((try? boardDecoder().decode(BoardState.self,from:badColor))?.milestones.first?.colorHex == "D46E48",
               "a damaged legacy color scalar falls back without losing its countdown")

        for raw in ["{\"version\":1,\"columnSplit\":4}", "{\"version\":1,\"hiddenPanels\":[\"calendar\"]}"] {
            let state = try boardDecoder().decode(BoardState.self, from:Data(("{\"version\":2,\"notes\":\"retain\",\"layout\":" + raw + "}").utf8))
            let baseline = try boardDecoder().decode(BoardState.self, from: Data("{\"version\":2,\"layout\":{\"version\":1}}".utf8))
            expect(state.layout.placements == baseline.layout.placements && state.notes == "retain", "damaged layout falls back without losing board content")
        }

        for raw in ["{bad", "{\"version\":99,\"notes\":\"keep\"}", "{\"version\":2,\"notes\":\"keep\",\"futureField\":1}",
                    "{\"version\":2,\"layout\":{\"version\":77}}", "{\"version\":2,\"boardRevision\":-1}", "{\"version\":null}", "{\"version\":2,\"projects\":null}",
                    "{\"version\":2,\"milestones\":[{\"id\":\"0717e3c6-d2e3-4478-af80-633980bc43ae\",\"title\":\"keep\",\"date\":0}]}",
                    "{\"version\":2,\"projects\":[{\"id\":\"bad\",\"title\":\"keep\"}]}"] {
            let bytes = Data(raw.utf8); try bytes.write(to:file.url)
            let protected = BoardStore(persistence:file)
            expect(!protected.canSave, "damaged/future/unknown data enters protected mode")
            var defaults = protected.state; defaults.notes = "do not overwrite"
            do { _ = try protected.commit(defaults); expect(false,"protected store must not save defaults") } catch {}
            expect(try Data(contentsOf:file.url) == bytes, "protected original bytes are unchanged")
        }
        let symlink = root.appendingPathComponent("linked.json")
        try FileManager.default.createSymbolicLink(at:symlink, withDestinationURL:file.url)
        do { _ = try localFile(url:symlink).load(); expect(false,"symlink must be rejected") } catch {}
    }
}

// Faults occur at the persistence boundary; successful writes still use the real filesystem.
final class FaultingPersistence: BoardPersistence {
    let file: LocalStateFile
    var failureAfterWrite: Bool?
    init(file: LocalStateFile) { self.file = file }
    func load() throws -> BoardState { try file.load() }
    func save(_ state: BoardState) throws {
        if failureAfterWrite == false { throw BoardStorageError(.writeFailed, committed:false) }
        try file.save(state)
        if failureAfterWrite == true { throw BoardStorageError(.writeFailed, committed:true) }
    }
}

struct CommittedLoadFailure: BoardPersistence {
    let state: BoardState
    func load() throws -> BoardState { throw BoardStorageError(.writeFailed, committed:true, committedState:state) }
    func save(_ value: BoardState) throws { throw BoardStorageError(.protectedData) }
}
