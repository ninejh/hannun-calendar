import Foundation

// panel-math.json fixtureVersion=1; metadata matches API6.3. summaries contain input
// subscriptions (amount/currency/cycle), rates {state,entries}, expected summary fields.
// rollover rows use anchor/nextDate/cycle/today/expected; streak rows use marks/today/expected.
// Currency outputs are canonical decimals with exactly currencyMinorUnits fraction digits.
@main
@MainActor
enum PanelDomainTests {
    static var assertions = 0
    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) {
        assertions += 1
        do { if try !condition() { fatalError("FAIL: \(message)") } }
        catch { fatalError("FAIL: \(message): \(error)") }
    }
    static func rejects(_ body: () throws -> Void, _ message: String) {
        do { try body(); expect(false, message) } catch { expect(true, message) }
    }
    static func stepResolverTests() throws {
        let fixtures: [(Double, Double)] = [(1280,800),(1440,900),(1728,1117),(2560,1440),(1280,730),(1440,820),(1920,1080)]
        let railSlots: [SlotID] = [.railTop, .railMiddle, .railBottom]
        var count = 0
        for (width, height) in fixtures {
            let viewport = LayoutViewport(width: width, height: height)
            let profile = try PanelStepProfile(viewport: viewport)
            // Independent fit oracle: deliberately do not call production railFits/blank.
            func usedHeight(_ steps: LayoutSteps, hidden: Set<String>) -> Double {
                let visible = railSlots.filter { !hidden.contains($0.rawValue) }
                return visible.reduce(0) { $0 + profile.height($1, step: steps[$1]) } + 14 * Double(max(0, visible.count - 1))
            }
            for top in 1...4 { for middle in 1...4 { for bottom in 1...4 { for mask in 0..<8 {
                var layout = BoardLayout()
                layout.railTopStep = top; layout.railMiddleStep = middle; layout.railBottomStep = bottom
                layout.hiddenSlots = Set(railSlots.enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element.rawValue })
                let original = layout
                let effective = try LayoutStepResolver.effectiveSteps(layout: layout, profile: profile)
                expect(effective.railTop.rawValue == top && effective.railBottom.rawValue == bottom,
                       "display normalization never changes Top/Bottom")
                expect(effective.railMiddle.rawValue <= middle, "display only lowers Middle")
                expect(profile.railFits(steps: effective, hiddenSlots: layout.hiddenSlots), "all preferred combinations display without overflow")
                expect(usedHeight(effective, hidden: layout.hiddenSlots) <= height - 32 + 1e-7, "independent height sum confirms effective fit")
                if effective.railMiddle.rawValue < middle {
                    var next = effective; next.railMiddle = PanelSizeStep(rawValue: effective.railMiddle.rawValue + 1)!
                    expect(usedHeight(next, hidden: layout.hiddenSlots) > height - 32 + 1e-7, "displayed Middle is the largest that fits below preference")
                }
                if layout.hiddenSlots.contains("railMiddle") {
                    expect(effective.railMiddle.rawValue == middle, "hidden Middle preference retained")
                }
                for split in [LayoutSplit.rail, .railBottom] {
                    let visible = split == .rail ? mask & 3 == 0 : mask & 4 == 0 && mask & 3 != 3
                    if !visible {
                        rejects({ _ = try LayoutStepResolver.candidates(layout: layout, split: split, viewport: viewport) }, "invisible divider rejected")
                        continue
                    }
                    let candidates = try LayoutStepResolver.candidates(layout: layout, split: split, viewport: viewport)
                    expect(candidates.map(\.step.rawValue) == [1,2,3,4], "each visible divider exposes four primary steps")
                    expect(Set(candidates.map(\.dividerPosition)).count == 4, "four actual divider positions are distinct")
                    for candidate in candidates {
                        count += 1
                        expect(profile.railFits(steps: candidate.steps, hiddenSlots: layout.hiddenSlots), "every candidate fits")
                        expect(usedHeight(candidate.steps, hidden: layout.hiddenSlots) <= height - 32 + 1e-7, "independent candidate height sum fits actual viewport")
                        if candidate.step != effective[split], let neighbor = candidate.neighborSlot, candidate.steps[neighbor] != .large {
                            var next = candidate.steps; next[neighbor] = PanelSizeStep(rawValue: next[neighbor].rawValue + 1)!
                            expect(usedHeight(next, hidden: layout.hiddenSlots) > height - 32 + 1e-7, "candidate neighbor is the largest fitting fixed step")
                        }
                        let ack = try LayoutStepResolver.effectiveSteps(layout: candidate.layout, profile: profile)
                        expect(ack == candidate.steps, "preview equals pair-only saved ACK and restart")
                        let restarted = try JSONDecoder().decode(BoardLayout.self, from: JSONEncoder().encode(candidate.layout))
                        expect(restarted.version == 4 && restarted.placements == candidate.layout.placements && restarted.slots == candidate.layout.slots && restarted.hiddenSlots == candidate.layout.hiddenSlots, "layout4 restart preserves placements and slot state")
                        let third: SlotID? = split == .rail ? .railBottom : (mask & 2 == 0 ? .railTop : nil)
                        if let third { expect(candidate.layout.steps[third] == layout.steps[third], "third preferred step never changed") }
                        for hidden in railSlots where layout.hiddenSlots.contains(hidden.rawValue) {
                            expect(candidate.layout.steps[hidden] == layout.steps[hidden], "hidden preferred step never changed")
                        }
                        expect(candidate.layout.slots == layout.slots && candidate.layout.hiddenSlots == layout.hiddenSlots, "resize preserves assignments and visibility")
                        if candidate.step == effective[split] { expect(candidate.layout == original, "stationary candidate is a complete no-op") }
                        let resolved = try LayoutStepResolver.resolve(layout: layout, split: split, step: candidate.step, viewport: viewport)
                        expect(resolved == candidate.layout, "commit uses the same pure candidate builder")
                    }
                    for i in 0..<3 {
                        let midpoint = (candidates[i].dividerPosition + candidates[i+1].dividerPosition) / 2
                        expect(try LayoutStepResolver.nearest(candidates, pointer: midpoint + 2, grabOffset: 2).step.rawValue == i + 1,
                               "exact midpoint selects smaller primary step with grab offset")
                    }
                }
                expect(layout == original, "pure resolution never mutates input preferences")
            } } } }
        }
        expect(count == 8960, "seven viewports × all preferred/hidden combinations exercise 8960 rail candidates")
        let viewport = LayoutViewport(width: 1280, height: 800)
        var regression = BoardLayout(); regression.railTopStep = 2; regression.railMiddleStep = 4; regression.railBottomStep = 4
        let profile = try PanelStepProfile(viewport: viewport)
        let literalProfiles: [(LayoutViewport, [[Double]])] = [
            (viewport, [[280,300,320,340],[104,169,234,299],
                        [160,211.3653846153846,262.7307692307692,304.3653846153846],
                        [160,201.6346153846154,243.26923076923077,284.9038461538462],
                        [90,162,234,275.63461538461536]]),
            (LayoutViewport(width: 1440, height: 900), [[280,320,360,400],[104,176,248,320],
                        [160,233.6923076923077,307.3846153846154,369.6923076923077],
                        [160,222.30769230769232,284.61538461538464,346.92307692307696],
                        [90,169,248,310.3076923076923]])
        ]
        for (viewport, expected) in literalProfiles {
            let actual = try PanelStepProfile(viewport: viewport)
            let values = [actual.columnWidths, actual.wideHeights, actual.railTopHeights, actual.railMiddleHeights, actual.railBottomHeights]
            for (got, want) in zip(values, expected) {
                for (a, b) in zip(got, want) { expect(abs(a - b) <= 1e-7, "approved profile dimensions match independent literal fixtures") }
            }
            let expectedCalendar = viewport.width == 1280 ? (914.0, 520.0) : (1034.0, 606.0)
            expect(abs(actual.contentWidth - 14 - actual.railWidth(.regular) - expectedCalendar.0) <= 1e-7 &&
                   abs(actual.contentHeight - 14 - actual.height(.wide, step: .regular) - expectedCalendar.1) <= 1e-7,
                   "default step3 reproduces approved Calendar width/height exactly")
        }
        expect(try LayoutStepResolver.effectiveSteps(layout: regression, profile: profile).railMiddle == .regular, "2/4/4 displays 2/3/4")
        let resized = try LayoutStepResolver.resolve(layout: regression, split: .rail, step: .tiny, viewport: viewport)
        expect(resized.railTopStep == 1 && resized.railMiddleStep == 4 && resized.railBottomStep == 4, "Top1 uses blank budget and ACK stays 1/4/4")
        for split in [LayoutSplit.column, .main] {
            let candidates = try LayoutStepResolver.candidates(layout: BoardLayout(), split: split, viewport: viewport)
            expect(candidates.map(\.step.rawValue) == [1,2,3,4], "column/main expose four choices")
            for candidate in candidates {
                expect(candidate.layout.railTopStep == 3 && candidate.layout.railMiddleStep == 3 && candidate.layout.railBottomStep == 3, "column/main leave rail heights unchanged")
            }
        }
        for viewport in [LayoutViewport(width: 1, height: 1), LayoutViewport(width: .nan, height: 800), LayoutViewport(width: 1280, height: .infinity), LayoutViewport(width: 1280, height: 0)] {
            rejects({ _ = try PanelStepProfile(viewport: viewport) }, "unsupported profile rejected without merged steps")
        }
    }

    static func freeGridPanelTests() throws {
        let now = try Instant("2026-10-25T00:00:00.000Z"), today = DateOnly("2026-10-25")!
        var state = BoardState(); state.notes = "preserve"; state.layout.hiddenSlots.formUnion(["railTop", "railMiddle"])
        state.layout = try GridResolver.place(.calendar, rect: .init(column: 6, row: 0, width: 18, height: 14), in: state.layout)
        let shown = try PanelDomain.apply(.revealAgenda, to: state, now: now, today: today).state
        expect(!shown.layout.hiddenSlots.contains("railTop") && shown.layout.placements[.calendar] == state.layout.placements[.calendar], "reveal safely restores hidden Today without moving calendar")
        expect(shown.layout.placements[.railTop] != state.layout.placements[.railTop] && shown.notes == "preserve", "reveal relocates only blocked hidden slot and preserves data")
        let swapped = try PanelDomain.apply(.selectSlot(.wide, .today), to: shown, now: now, today: today).state
        expect(swapped.layout.placements == shown.layout.placements && swapped.layout.hiddenSlots == shown.layout.hiddenSlots && swapped.layout.slots["wide"] == .today, "panel swap retains slot geometry")
        let reset = try PanelDomain.apply(.resetLayout, to: swapped, now: now, today: today).state
        expect(reset.layout.placements == GridResolver.defaults && reset.layout.hiddenSlots.isEmpty && reset.layout.slots == swapped.layout.slots && reset.notes == "preserve", "reset preserves assignments and data")
        var full = state; full.layout.hiddenSlots = Set(SlotID.allCases.map(\.rawValue)); full.layout.placements[.calendar] = .init(column: 0, row: 0, width: 24, height: 128)
        do { _ = try PanelDomain.apply(.revealAgenda, to: full, now: now, today: today); fatalError("full board reveal must fail") }
        catch let error as PanelDomainError { expect(error.code == .validationFailed, "full board reports validation") }
        expect(full.layout.hiddenSlots.contains("railTop") && full.notes == "preserve", "failed reveal preserves original")
    }

    static func recurringTodoCases() throws {
        func day(_ value: String) -> DateOnly { DateOnly(value)! }
        let schedule = UUID(), anchor = day("2024-01-31")
        let monthly = TodoRecurrence(scheduleID: schedule, frequency: .monthly, interval: 1, anchor: anchor)
        expect(monthly.occurrence(1) == day("2024-02-29") && monthly.occurrence(2) == day("2024-03-31"), "monthly uses anchor day after leap February")
        let everyOther = TodoRecurrence(scheduleID: UUID(), frequency: .monthly, interval: 2, anchor: anchor)
        expect(everyOther.occurrence(1) == day("2024-03-31") && everyOther.occurrence(2) == day("2024-05-31"), "monthly interval uses anchor")
        for (frequency, interval, expected) in [(TodoFrequency.daily, 2, "2024-02-02"), (.weekly, 2, "2024-02-14")] {
            let rule = TodoRecurrence(scheduleID: UUID(), frequency: frequency, interval: interval, anchor: anchor)
            expect(rule.occurrence(1) == day(expected), "daily and weekly interval")
            expect(try rule.next(after: anchor, today: day("2024-01-01")) == day(expected), "clock rollback never rewinds due")
        }
        expect(try monthly.next(after: anchor, today: day("2024-03-01")) == day("2024-03-31"), "missed occurrences skipped without history")
        expect(try monthly.next(after: anchor, today: day("2024-02-29")) == day("2024-02-29"), "today is eligible after overdue due")
        let utcInstant = try Instant("2026-03-08T07:30:00.000Z").date
        let ny = TimeZone(identifier: "America/New_York")!, la = TimeZone(identifier: "America/Los_Angeles")!
        let nyToday = DateOnly(date: utcInstant, timeZone: ny)!, laToday = DateOnly(date: utcInstant, timeZone: la)!
        expect(nyToday == day("2026-03-08") && laToday == day("2026-03-07"), "today follows current zone through DST change")
        let dstRule = TodoRecurrence(scheduleID: UUID(), frequency: .daily, interval: 1, anchor: day("2026-03-06"))
        let nyNext = try dstRule.next(after: dstRule.anchor, today: nyToday), laNext = try dstRule.next(after: dstRule.anchor, today: laToday)
        expect(nyNext == nyToday && laNext == laToday, "civil schedule remains fixed while local today changes")
        let finalRule = TodoRecurrence(scheduleID: UUID(), frequency: .daily, interval: 1, anchor: day("9999-12-31"))
        rejects({ _ = try finalRule.next(after: finalRule.anchor, today: finalRule.anchor) }, "upper date limit rejects rather than partial completion")
        let now = try Instant("2024-02-29T12:00:00.000Z"), id = UUID()
        var state = BoardState(); let project = Project(title: "project"); state.projects = [project]
        let input = TodoInput(id: id, title: "series", dueDate: anchor, projectID: project.id, recurrence: monthly)
        let created = try PanelDomain.apply(.createTodoDetailed(input), to: state, now: now, today: anchor).state
        rejects({ _ = try PanelDomain.apply(.createTodoDetailed(input), to: created, now: now, today: anchor) }, "duplicate ID rejected")
        var missingProject = input; missingProject.projectID = UUID()
        rejects({ _ = try PanelDomain.apply(.createTodoDetailed(missingProject), to: state, now: now, today: anchor) }, "missing project rejected")
        let mutation = try PanelDomain.apply(.completeTodoOccurrence(id, scheduleID: schedule, expectedDue: anchor), to: created, now: now, today: day("2024-02-29"))
        var malformedHistory = mutation.state
        malformedHistory.todos[0].completionHistory.insert(TodoCompletion(dueDate: day("2024-03-31"), completedAt: now, scheduleID: schedule), at: 0)
        rejects({ try malformedHistory.validate() }, "history due dates for one schedule cannot go backwards")
        expect(try mutation.undo(on: mutation.state) == created, "completion undo restores original record and history")
        var changed = mutation.state; changed.todos[0].title = "later edit"
        rejects({ _ = try mutation.undo(on: changed) }, "completion undo rejects later edit")
        var clear = TodoPatch(); clear.recurrence = .set(nil); clear.projectID = .set(nil)
        let cleared = try PanelDomain.apply(.updateTodo(id, clear), to: mutation.state, now: now, today: anchor).state
        expect(cleared.todos[0].recurrence == nil && cleared.todos[0].projectID == nil && cleared.todos[0].dueDate == day("2024-02-29") && cleared.todos[0].completionHistory.count == 1, "clearing rule preserves due and history")
        var removeDate = TodoPatch(); removeDate.dueDate = .set(nil)
        rejects({ _ = try PanelDomain.apply(.updateTodo(id, removeDate), to: mutation.state, now: now, today: anchor) }, "cannot remove due while recurrence remains")
        var check = TodoPatch(); check.completed = true; check.expectedCompleted = false
        let once = try PanelDomain.apply(.updateTodo(id, check), to: cleared, now: now, today: anchor).state
        rejects({ _ = try PanelDomain.apply(.updateTodo(id, check), to: once, now: now, today: anchor) }, "stale single completion rejected")
        expect(once.todos[0].dueDate == cleared.todos[0].dueDate, "one-time completion retains due")
    }

    static func main() throws {
        try recurringTodoCases()
        let recurringID = UUID(), scheduleID = UUID()
        let anchor = DateOnly("2024-01-31")!
        let rule = TodoRecurrence(scheduleID: scheduleID, frequency: .monthly, interval: 1, anchor: anchor)
        let recurringCreated = try PanelDomain.apply(.createTodoDetailed(TodoInput(id: recurringID, title: "repeat", dueDate: anchor, recurrence: rule)), to: BoardState(), now: try Instant("2024-02-29T12:00:00.000Z"), today: DateOnly("2024-02-29")!).state
        let completed = try PanelDomain.apply(.completeTodoOccurrence(recurringID, scheduleID: scheduleID, expectedDue: anchor), to: recurringCreated, now: try Instant("2024-02-29T12:00:00.000Z"), today: DateOnly("2024-02-29")!).state
        expect(completed.todos[0].dueDate == DateOnly("2024-02-29") && completed.todos[0].completionHistory.map(\.dueDate) == [anchor], "overdue completion records original due and picks first eligible occurrence")
        rejects({ _ = try PanelDomain.apply(.completeTodoOccurrence(recurringID, scheduleID: scheduleID, expectedDue: anchor), to: completed, now: try Instant("2024-02-29T12:00:00.000Z"), today: DateOnly("2024-02-29")!) }, "stale duplicate occurrence rejected")
        try freeGridPanelTests()
        try stepResolverTests()
        let today = DateOnly("2026-10-25")!
        let now = try Instant("2026-10-25T00:00:00.000Z")
        do {
            _ = try PanelDomain.apply(.addCity(""), to: BoardState(), now: now, today: today, validCityIDs: [""])
            expect(false, "A-13 malformed board must fail")
        } catch let error as PanelDomainError {
            expect(error.code == .validationFailed && error.field == nil, "A-13 unrelated validation never blames amount")
        }
        var state = BoardState()
        state.notes = "\r\n한글 e\u{301} 👩🏽‍💻\n"
        state.layout.hiddenSlots = ["wide"]
        state.layout.placements[.railBottom] = .init(column: 18, row: 25, width: 6, height: 7)
        for slot in SlotID.allCases {
            for panel in PanelID.allCases {
                let result = try PanelDomain.apply(.selectSlot(slot, panel), to: state, now: now, today: today)
                expect(Set(result.state.layout.slots.values).count == 4, "all 36 selections preserve uniqueness")
                expect(result.state.layout.slots[slot.rawValue] == panel, "selection reaches target")
                expect(result.state.layout.hiddenSlots == state.layout.hiddenSlots && result.state.layout.placements == state.layout.placements, "physical placements retained")
                expect(try result.undo(on: result.state).notes == state.notes, "Undo preserves notes")
            }
        }
        let legacyVisibility = try PanelDomain.apply(.setPanelVisible(.today, false), to:state,now:now,today:today)
        expect(legacyVisibility.state.layout.hiddenSlots.contains("railTop"), "legacy panel visibility resolves assigned slot")
        rejects({ _ = try PanelDomain.apply(.setPanelVisible(.notes, false),to:state,now:now,today:today) }, "unassigned legacy panel rejected")
        let noop = try PanelDomain.apply(.selectSlot(.wide, .projects), to: state, now: now, today: today)
        expect(!noop.changed, "same slot choice is no-op")
        var revealed = state; revealed.layout.slots["railTop"] = .notes; revealed.layout.hiddenSlots.insert("railTop")
        let reveal = try PanelDomain.apply(.revealAgenda, to: revealed, now: now, today: today)
        expect(reveal.revealedSlotID == .railTop && reveal.state.layout.slots["railTop"] == .today && !reveal.state.layout.hiddenSlots.contains("railTop"), "agenda unassigned assigns and reveals atomically")
        expect(try reveal.undo(on: reveal.state) == revealed, "agenda Undo restores parked assignment and hidden status")
        let reset = try PanelDomain.apply(.resetLayout, to: reveal.state, now: now, today: today)
        expect(reset.state.layout.placements == GridResolver.defaults && reset.state.layout.hiddenSlots.isEmpty && reset.state.layout.slots == reveal.state.layout.slots, "reset keeps assignments and restores all five placements")
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let input = SubscriptionInput(id: id, name: " Example ", nextDate: DateOnly("2024-01-31")!, cycle: .monthly, amount: "120.0001", currency: "USD", paymentMemo: "memo")
        let created = try PanelDomain.apply(.createSubscription(input), to: state, now: now, today: today)
        let subscription = created.state.subscriptions[0]
        expect(subscription.anchorDate == input.nextDate && !subscription.notify && subscription.name == "Example", "native schedule identity and safe notification default")
        var enabled = created.state; enabled.subscriptions[0].notify = true
        let deleted = try PanelDomain.apply(.deleteSubscription(id), to: enabled, now: now, today: today)
        expect(deleted.deletedRefs.subscriptions == [id], "delete exposes references")
        expect(try deleted.undo(on: deleted.state) == enabled, "full tombstone restores notify anchor schedule memo and index")
        let edit = try PanelDomain.apply(.updateSubscription(id, SubscriptionPatch(amount: "24")), to: enabled, now: now, today: today)
        expect(edit.state.subscriptions[0].scheduleID == subscription.scheduleID, "amount edit preserves billing identity")
        let schedule = try PanelDomain.apply(.updateSubscription(id, SubscriptionPatch(nextDate: today)), to: edit.state, now: now, today: today)
        expect(schedule.state.subscriptions[0].scheduleID != subscription.scheduleID && schedule.state.subscriptions[0].anchorDate == today, "date edit resets billing identity")
        rejects({ _ = try PanelDomain.apply(.updateSubscription(id, SubscriptionPatch()), to: enabled, now: now, today: today) }, "empty changes rejected")
        var collision = deleted.state; collision.subscriptions = [subscription]
        rejects({ _ = try deleted.undo(on: collision) }, "Undo collision rejected")
        for amount in ["-1", "+1", "01", "1.", ".1", "1e3", "1,000", "1.00001", "1000000000000", "NaN"] {
            var bad = input; bad.amount = amount
            rejects({ _ = try PanelDomain.apply(.createSubscription(bad), to: state, now: now, today: today) }, "reject noncanonical/out-of-range amount \(amount)")
        }
        for (field, value) in [("currency","XXX"), ("paymentMemo",String(repeating:"x",count:4097)), ("amount","-1")] {
            var bad = input
            if field == "currency" { bad.currency = value }
            else if field == "paymentMemo" { bad.paymentMemo = value }
            else { bad.amount = value }
            do { _ = try PanelDomain.apply(.createSubscription(bad),to:state,now:now,today:today); expect(false,"invalid subscription must fail") }
            catch let error as PanelDomainError { expect(error.code == .validationFailed && error.field == field,"safe validation identifies \(field)") }
        }
        var todoState = state
        todoState = try PanelDomain.apply(.createTodo(id, "Task"), to: todoState, now: now, today: today).state
        let checked = try PanelDomain.apply(.updateTodo(id, TodoPatch(completed: true)), to: todoState, now: now, today: today)
        expect(checked.state.todos[0].completedAt == now, "todo completion timestamp captured")
        let todoDeleted = try PanelDomain.apply(.deleteTodo(id), to: checked.state, now: now, today: today)
        expect(try todoDeleted.undo(on: todoDeleted.state).todos == checked.state.todos, "todo tombstone restores timestamps")
        var habitState = try PanelDomain.apply(.createHabit(id, "Walk"), to: state, now: now, today: today).state
        habitState.habits[0].marks = [DateOnly("2020-01-01")!, DateOnly("2026-10-24")!]
        let marked = try PanelDomain.apply(.setHabitToday(id, true, today), to: habitState, now: now, today: today)
        expect(marked.state.habits[0].marks.count == 3 && PanelDomain.streak(marked.state.habits[0].marks, today: today) == 2, "today mark retains old history")
        expect(try !PanelDomain.apply(.setHabitToday(id, true, today), to: marked.state, now: now, today: today).changed, "repeat check idempotent")
        rejects({ _ = try PanelDomain.apply(.setHabitToday(id, true, DateOnly("2026-10-24")!), to: habitState, now: now, today: today) }, "day changed refuses stale click")
        let habitDeleted = try PanelDomain.apply(.deleteHabit(id), to: marked.state, now: now, today: today)
        expect(try habitDeleted.undo(on: habitDeleted.state).habits == marked.state.habits, "all marks restored on Undo")
        var cities = state
        for city in ["a", "b", "c", "d"] { cities = try PanelDomain.apply(.addCity(city), to: cities, now: now, today: today, validCityIDs: ["a","b","c","d","e"]).state }
        rejects({ _ = try PanelDomain.apply(.addCity("e"), to: cities, now: now, today: today, validCityIDs: ["e"]) }, "fifth city rejected")
        rejects({ _ = try PanelDomain.apply(.addCity("unknown"), to: state, now: now, today: today) }, "unknown city rejected without catalog")
        let cityDeleted = try PanelDomain.apply(.deleteCity("b"), to: cities, now: now, today: today)
        expect(try cityDeleted.undo(on: cityDeleted.state).worldClockCities.map(\.id) == ["a","b","c","d"], "city index restored")
        let roundtrip = try JSONDecoder().decode(BoardState.self, from: JSONEncoder().encode(marked.state))
        expect(roundtrip == marked.state, "typed records roundtrip")
        try boundaryChecks()
        try golden()
        try generated()
        print("PanelDomainTests: \(assertions) assertions passed")
    }
    static func boundaryChecks() throws {
        let today = DateOnly("2026-10-25")!
        let now = try Instant("2026-10-25T00:00:00.000Z")
        let old = try Instant("2026-10-22T00:00:00.000Z")
        let pair = PanelRatePair(currency:"USD", krwPerUnit:"1300", rateDate:DateOnly("2026-10-21")!, fetchedAt:old)
        let rates = PanelRates(state:.fresh, entries:[pair])
        let summary = try PanelMath.reduceSubscriptions([MonthlySubscription(amount:"1",currency:"USD",cycle:.monthly)], rates:rates, now:now)
        expect(summary.state == .stale && summary.oldestPairFetchedAt == old, "retained pair freshness uses its own fetchedAt")
        for raw in ["0", "-1", "1e3", "100000000", "1.000000001"] {
            let invalid = PanelRates(state:.fresh, entries:[PanelRatePair(currency:"USD",krwPerUnit:raw,rateDate:today,fetchedAt:now)])
            rejects({ _ = try PanelMath.reduceSubscriptions([MonthlySubscription(amount:"1",currency:"USD",cycle:.monthly)], rates:invalid) }, "invalid fx rejected \(raw)")
        }
        let huge = Array(repeating:MonthlySubscription(amount:"999999999999.9999",currency:"USD",cycle:.weekly),count:2000)
        let hugeRate = PanelRates(state:.fresh,entries:[PanelRatePair(currency:"USD",krwPerUnit:"99999999.99999999",rateDate:today,fetchedAt:now)])
        rejects({ _ = try PanelMath.reduceSubscriptions(huge,rates:hugeRate) }, "coefficient at 10^37 rejected before rounding")
        rejects({ _ = try PanelMath.reduceSubscriptions([MonthlySubscription](),rates:PanelRates(state:.fresh,entries:[pair,pair])) }, "duplicate pair rejected")
        var metadata = PanelMetadata(); metadata.currencyMinorUnits["USD"] = 5
        rejects({ _ = try PanelMath.reduceSubscriptions([MonthlySubscription](),rates:PanelRates(),metadata:metadata) }, "out-of-range minor unit rejected")
        let id1 = UUID(), id2 = UUID()
        var state = BoardState()
        state.subscriptions = [Subscription(id:id1,name:"first",nextDate:today,cycle:.monthly,amount:"1",currency:"KRW",anchorDate:today,scheduleID:UUID()),
                               Subscription(id:id2,name:"second",nextDate:today,cycle:.monthly,amount:"1",currency:"KRW",anchorDate:today,scheduleID:UUID())]
        expect(PanelDomain.displaySubscriptions(state.subscriptions).map(\.id) == [id1,id2], "display ties preserve original order")
        let rolled = try PanelDomain.rolloverSubscriptions(state, today:DateOnly("2026-12-01")!)
        expect(rolled.subscriptions.map(\.id) == [id1,id2] && rolled.subscriptions[0].scheduleID == state.subscriptions[0].scheduleID, "rollover keeps identity and array order")
        expect(PanelDomain.recentDays(today:DateOnly("2024-03-01")!).map(\.description) == ["2024-02-24","2024-02-25","2024-02-26","2024-02-27","2024-02-28","2024-02-29","2024-03-01"], "recent week uses civil leap-day arithmetic")
        let deleted = try PanelDomain.apply(.deleteSubscription(id1),to:state,now:now,today:today)
        var later = deleted.state; later.notes = "unrelated later note"; later.networkBudgetInitialized = true
        expect(try deleted.undo(on:later).notes == later.notes && deleted.undo(on:later).networkBudgetInitialized, "Undo preserves unrelated notes and budget marker")
        let wire = try JSONSerialization.jsonObject(with:JSONEncoder().encode(state)) as! [String:Any]
        var unknown = wire
        var records = unknown["subscriptions"] as! [[String:Any]]; records[0]["future"] = true; unknown["subscriptions"] = records
        rejects({ _ = try JSONDecoder().decode(BoardState.self,from:JSONSerialization.data(withJSONObject:unknown)) }, "unknown typed record field protects source")
        for key in ["subscriptions","todos","habits","worldClockCities","focusTimer","focusSessions","notificationAttempts","networkBudgetInitialized"] {
            var null = wire; null[key] = NSNull()
            rejects({ _ = try JSONDecoder().decode(BoardState.self,from:JSONSerialization.data(withJSONObject:null)) }, "explicit null is not silently dropped for \(key)")
        }
        var bad = state; bad.layout.slots["railTop"] = .projects
        rejects({ try bad.validate() }, "duplicate slot assignment rejected")
        var partial = state; partial.layout.slots.removeValue(forKey:"wide")
        rejects({ try partial.validate() }, "partial slot map rejected")
        let sessionID = UUID(), intervalID = UUID()
        let from = try Instant("2026-10-25T00:00:00.000Z"), to = try Instant("2026-10-25T00:01:00.000Z")
        let interval = FocusInterval(id:intervalID,from:from,to:to,day:today,timeZone:"UTC",durationMilliseconds:60000)
        let session = FocusSession(id:sessionID,mode:.focus,plannedSeconds:60,startedAt:from,intervals:[interval],completedAt:to,completionKind:.finished)
        var focus = BoardState(); focus.focusSessions = [session]
        try focus.validate()
        expect(try JSONDecoder().decode(BoardState.self,from:JSONEncoder().encode(focus)) == focus, "focus ledger typed roundtrip")
        var duplicate = session; duplicate.id = UUID(); focus.focusSessions.append(duplicate)
        rejects({ try focus.validate() }, "duplicate interval across sessions cannot double credit")
    }

    static func golden() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/panel-math.json")
        let fixture = try JSONDecoder().decode(PanelGolden.self, from: Data(contentsOf: url))
        for row in fixture.summaries {
            let result = try PanelMath.reduceSubscriptions(row.subscriptions, rates: row.rates, metadata: fixture.metadata)
            expect(result == row.expected, "summary golden \(row.name)")
        }
        for row in fixture.rollover {
            let value = try PanelDomain.rollover(anchor: row.anchor, nextDate: row.nextDate, cycle: row.cycle, today: row.today)
            expect(value == row.expected, "anchor golden \(row.name)")
            expect(try PanelDomain.rollover(anchor: row.anchor, nextDate: value, cycle: row.cycle, today: row.today) == value, "rollover idempotent")
        }
        for row in fixture.streak { expect(PanelDomain.streak(row.marks, today: row.today) == row.expected, "streak golden \(row.name)") }
    }
    static func generated() throws {
        // Exhaustive bounded generation, no package dependency. Foundation UTC is an independent date oracle.
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        for year in 1996...2032 {
            for month in 1...12 {
                for day in [1, 28, 29, 30, 31] {
                    guard let anchor = DateOnly(String(format: "%04d-%02d-%02d", year, month, day)) else { continue }
                    let today = DateOnly(String(format: "%04d-03-01", year + 4))!
                    for cycle in SubscriptionCycle.allCases {
                        let next = try PanelDomain.rollover(anchor: anchor, nextDate: anchor, cycle: cycle, today: today)
                        expect(next >= today, "generated schedule catches up")
                        expect(try PanelDomain.rollover(anchor: anchor, nextDate: next, cycle: cycle, today: today) == next, "generated rollover is idempotent")
                        let roundtrip = try JSONDecoder().decode(DateOnly.self, from: JSONEncoder().encode(next))
                        expect(roundtrip == next, "generated civil date roundtrip")
                        if cycle == .weekly { expect((next.ordinal - anchor.ordinal) % 7 == 0 && next.ordinal - today.ordinal < 7, "weekly lattice") }
                        else {
                            let length = calendar.range(of: .day, in: .month, for: next.date(in: calendar.timeZone))!.count
                            expect(next.day == min(anchor.day, length), "clamp preserves original anchor day")
                        }
                    }
                }
            }
        }
        for count in 0...150 {
            let input = (0..<count).map { _ in MonthlySubscription(amount: "0.01", currency: "USD", cycle: .yearly) }
            let result = try PanelMath.reduceSubscriptions(input, rates: PanelRates(), metadata: PanelMetadata())
            // Independent integer oracle: each item is one annual cent; round count/12 cents once.
            let cents = (count + 6) / 12
            let expected = String(format:"%d.%02d",cents / 100,cents % 100)
            expect(result.byCurrency.first?.monthlyAmount == expected || count == 0, "generated annual cents aggregate before rounding")
            let reverse = try PanelMath.reduceSubscriptions(Array(input.reversed()), rates:PanelRates(),metadata:PanelMetadata())
            expect(reverse == result, "sum invariant under permutation")
        }
    }
}

struct PanelGolden: Decodable {
    var metadata: PanelMetadata
    var summaries: [SummaryRow]
    var rollover: [RolloverRow]
    var streak: [StreakRow]
    struct SummaryRow: Decodable { var name: String; var subscriptions: [MonthlySubscription]; var rates: PanelRates; var expected: SubscriptionSummary }
    struct RolloverRow: Decodable { var name: String; var anchor: DateOnly; var nextDate: DateOnly; var cycle: SubscriptionCycle; var today: DateOnly; var expected: DateOnly }
    struct StreakRow: Decodable { var name: String; var marks: [DateOnly]; var today: DateOnly; var expected: Int }
}
