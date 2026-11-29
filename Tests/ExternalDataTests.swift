import Foundation

@main
@MainActor
enum ExternalDataTests {
    static var assertions = 0
    static let epoch = try! Instant("2026-10-25T00:00:00.000Z")
    static func expect(_ value: @autoclosure () throws -> Bool, _ message: String) {
        assertions += 1
        do { if try !value() { fatalError("FAIL: \(message)") } } catch { fatalError("FAIL: \(message): \(error)") }
    }
    static func rejects(_ body: () throws -> Void, _ message: String) {
        do { try body(); expect(false,message) } catch { expect(true,message) }
    }
    static func main() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--live-check" {
            try await live(CommandLine.arguments[2]); return
        }
        FileHandle.standardError.write(Data("TEST cities/adapters\n".utf8))
        try await productionTransport()
        try citiesAndAdapters()
        FileHandle.standardError.write(Data("TEST budgets\n".utf8))
        try budgets()
        try reviewBudgetQueries()
        try clockContinuity()
        FileHandle.standardError.write(Data("TEST sidecars\n".utf8))
        try sidecars()
        FileHandle.standardError.write(Data("TEST service\n".utf8))
        try service()
        try edgeCases()
        try durabilityEdges()
        print("ExternalDataTests: \(assertions) assertions passed; live HTTP requests 0 (URLProtocol-only production delegate tests)")
    }
    static func productionTransport() async throws {
        let config = URLSessionExternalTransport.configuration()
        config.protocolClasses = [ReviewTransportProtocol.self]
        let transport = URLSessionExternalTransport(configuration: config)
        let url = URL(string: "https://api.open-meteo.com/v1/forecast")!
        for scenario in ["ok", "redirect", "wrong-url", "declared-oversize", "stream-oversize", "boundary", "429"] {
            var request = ExternalRequest(kind: .weather, key: scenario, url: url, allowedHost: "api.open-meteo.com", allowedPath: "/v1/forecast")
            request.headers = ExternalHeaders(etag: scenario)
            var callbacks = 0
            let result: Result<ExternalHTTPResponse, ExternalFailure> = try await withCheckedThrowingContinuation { continuation in
                do { _ = try transport.start(request) { value in callbacks += 1; if callbacks == 1 { continuation.resume(returning: value) } } }
                catch { continuation.resume(throwing: error) }
            }
            switch scenario {
            case "ok": expect(try result.get().body == Data("bounded".utf8), "A-11 real URLSession delegate handles an offline successful response")
            case "boundary": expect(try result.get().body.count == ExternalBodyBuffer.maximumBytes, "A-11 streaming accepts exactly 256KiB")
            case "429":
                let response = try result.get()
                expect(response.status == 429 && response.body.isEmpty && response.headers.retryAfter == "7200", "A-11 429 cancels body and preserves safe retry metadata")
            default:
                if case .failure(.invalidResponse) = result { expect(true, "A-11 actual delegate rejects " + scenario) }
                else { expect(false, "A-11 expected invalidResponse for " + scenario) }
            }
            try await Task.sleep(for: .milliseconds(10))
            expect(callbacks == 1, "A-11 terminal completion remains exactly once after cancellation callbacks")
        }
    }
    static func reviewBudgetQueries() throws {
        let file = TestSidecar(), budget = NetworkBudget(persistence: file, jitter: { 0 })
        try budget.prepare(marker: false, now: epoch)
        let lease = try budget.reserve(kind: .weather, key: "rewind", now: epoch)
        try budget.settle(lease, outcome: .success, now: epoch)
        let writes = file.writes
        for second in 0..<60 {
            _ = try budget.eligibility(kind: .rates, key: "unrelated", now: epoch.adding(seconds: Double(second - 120)))
        }
        expect(file.writes == writes, "A-3 eligibility remains read-only throughout a clock rewind")
        for value in ["86401", "31536000", "999999999999999999999999999999999999", "Fri, 31 Dec 9999 23:59:59 GMT"] {
            expect(NetworkBudget.retryAfter(value, now: epoch) == epoch.adding(seconds: 86400), "A-5 Retry-After formats share a 24h cap")
        }
        for seconds in stride(from: 0, through: 100000, by: 137) {
            let result = NetworkBudget.retryAfter(String(seconds), now: epoch)!
            expect(result >= epoch && result <= epoch.adding(seconds: 86400), "A-5 generated numeric delays stay within policy bounds")
        }
        let small = NetworkBudget(persistence: file, jitter: { 0 })
        try small.prepare(marker: true, now: epoch.adding(seconds: -30))
        expect(small.effectiveQuarantineUntil == nil, "A-19 startup uses the same inclusive 30s tolerance")
        expect(try !small.eligibility(kind: .weather, key: "rewind", now: epoch.adding(seconds: -30)).allowed, "A-19 tolerance preserves original cooldown")
        let startupFile = TestSidecar(data: file.data), startup = NetworkBudget(persistence: startupFile, jitter: { 0 })
        let startupNow = epoch.adding(seconds: -31)
        try startup.prepare(marker: true, now: startupNow)
        let startupUntil = startupNow.adding(seconds: 86400)
        expect(startup.state.providers.values.allSatisfy { $0.quarantineUntil == startupUntil },
               "A-3/A-19 startup rewind durably quarantines both providers before queries")
        expect(try !startup.eligibility(kind: .rates, key: "new", now: epoch.adding(seconds: 60)).allowed,
               "A-3/A-19 catching up to a future attempt cannot release the other provider early")
        let beforeReconcile = file.writes
        try budget.reconcileClock(now: epoch.adding(seconds: -120))
        let quarantine = budget.effectiveQuarantineUntil
        expect(try budget.eligibility(kind: .rates, key: "unrelated", now: epoch.adding(seconds: -120)).nextAllowedAt == quarantine,
               "A-3 query reports the recorded quarantine without inventing a later 24h horizon")
        for second in 1..<60 {
            try budget.reconcileClock(now: epoch.adding(seconds: Double(second - 120)))
            _ = try budget.eligibility(kind: .rates, key: "unrelated", now: epoch.adding(seconds: Double(second - 120)))
        }
        expect(file.writes == beforeReconcile + 1 && budget.effectiveQuarantineUntil == quarantine,
               "A-3 explicit admission quarantines a rewind once without a sliding fsync horizon")
        let restart = NetworkBudget(persistence: file, jitter: { 0 })
        try restart.prepare(marker: true, now: epoch.adding(seconds: -60))
        expect(restart.effectiveQuarantineUntil == quarantine && file.writes == beforeReconcile + 1,
               "A-3 process restart preserves an already durable rewind quarantine")
    }
    static func clockContinuity() throws {
        for duration: Int64 in [0, 100, 1000, 60000, 10800000, 86400000] {
            for correction: Int64 in [-30000, -1000, -100, -1, 0, 1, 100, 1000, 30000] {
                var clock = NetworkClockMonitor(now: epoch, elapsedMilliseconds: 10000)
                expect(!clock.observe(now: epoch.adding(seconds: Double(duration + correction) / 1000), elapsedMilliseconds: 10000 + duration), "RV-W4B-A-1 normal elapsed time/small correction does not quarantine")
            }
            for jump: Int64 in [-30001, 30001, -3600000, 3600000] {
                var clock = NetworkClockMonitor(now: epoch, elapsedMilliseconds: 10000)
                let shifted = epoch.adding(seconds: Double(duration + jump) / 1000)
                expect(clock.observe(now: shifted, elapsedMilliseconds: 10000 + duration), "RV-W4B-A-1 actual forward/backward wall discontinuity detected")
                expect(!clock.observe(now: shifted.adding(seconds: 60), elapsedMilliseconds: 70000 + duration), "RV-W4B-A-1 a detected jump is not replayed on later normal ticks")
            }
        }
        var reset = NetworkClockMonitor(now: epoch, elapsedMilliseconds: 10000)
        expect(reset.observe(now: epoch, elapsedMilliseconds: 9999), "RV-W4B-A-1 backwards elapsed reference fails closed")
        let budget = NetworkBudget(persistence: TestSidecar(), jitter: { 0 })
        try budget.prepare(marker: false, now: epoch)
        let reservation = try budget.reserve(kind: .weather, key: "small-correction", now: epoch)
        try budget.settle(reservation, outcome: .success, now: epoch)
        expect(try !budget.eligibility(kind: .weather, key: "small-correction", now: epoch.adding(seconds: -0.1)).allowed, "RV-W4B-A-1 small backward adjustment retains cooldown")
        expect(budget.effectiveQuarantineUntil == nil, "RV-W4B-A-1 budget fallback also tolerates a small correction")
    }
    static func catalog() throws -> CityCatalog {
        try CityCatalog(data:Data(contentsOf:URL(fileURLWithPath:#filePath).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Cities.json")))
    }
    static func weather(_ code: Int = 0, day: String = "2026-10-25") -> Data {
        Data("{\"timezone\":\"Asia/Seoul\",\"daily\":{\"time\":[\"\(day)\"],\"weather_code\":[\(code)]}}".utf8)
    }
    static func rates(_ usd: String = "1.2", date: String = "2026-10-23", krw: String = "1500") -> Data {
        Data("[{\"date\":\"\(date)\",\"base\":\"EUR\",\"quote\":\"KRW\",\"rate\":\(krw)},{\"date\":\"\(date)\",\"base\":\"EUR\",\"quote\":\"USD\",\"rate\":\(usd)}]".utf8)
    }
    static func citiesAndAdapters() throws {
        let catalog = try catalog(), seoul = catalog.city("seoul")!
        expect(catalog.defaultCityID(timeZone:TimeZone(identifier:"Asia/Seoul")!) == "seoul", "local representative matches zone")
        expect(catalog.defaultCityID(timeZone:TimeZone(secondsFromGMT:0)!) == nil, "UTC has no invented location")
        expect(catalog.search("서울").map(\.id).contains("seoul") && catalog.search("SEOUL").map(\.id).contains("seoul"), "local bilingual search")
        expect(catalog.search("no such city").isEmpty && catalog.search("").count >= 20, "stable local catalog and empty search")
        expect(catalog.defaultCityID(timeZone:TimeZone(identifier:"US/Eastern")!) == "new-york", "verified zone alias")
        let request = try WeatherProviderAdapter.request(city:seoul)
        expect(request.url.scheme == "https" && request.url.query!.contains("forecast_days=16"), "fixed provider query")
        for url in ["http://api.open-meteo.com/v1/forecast", "https://api.open-meteo.com.evil/v1/forecast", "https://api.open-meteo.com:444/v1/forecast", "https://user@api.open-meteo.com/v1/forecast", "https://api.open-meteo.com/other"] {
            rejects({ try request.validate(url:URL(string:url)!) }, "exact HTTPS host/port/path/credentials boundary")
        }
        let parsed = try WeatherProviderAdapter.parse(weather(),city:seoul,now:epoch,headers:ExternalHeaders())
        expect(parsed.days.count == 1 && parsed.days[0].date == DateOnly("2026-10-25")!, "only returned forecast dates")
        expect(parsed.expiresAt == epoch.adding(seconds:10800) && parsed.staleUntil == epoch.adding(seconds:86400), "weather fresh/stale TTL")
        expect(WeatherProviderAdapter.display(code:999).emoji == nil, "unknown integer WMO has no invented emoji")
        for bad in [Data(),Data("{bad".utf8),weather(-1),weather(day:"2026-02-30"),Data(repeating:120,count:262145),Data("{\"timezone\":\"invalid\",\"daily\":{\"time\":[],\"weather_code\":[]}}".utf8)] {
            rejects({ _ = try WeatherProviderAdapter.parse(bad,city:seoul,now:epoch,headers:ExternalHeaders()) }, "strict bounded weather parser")
        }
        let rateRequest = try RateProviderAdapter.request(currencies:["USD","EUR","JPY","KRW"])
        expect(rateRequest.url.query!.contains("base=EUR") && !rateRequest.key.contains("title"), "only normalized currency query")
        let pair = try RateProviderAdapter.parse(rates(),quotes:["EUR","KRW","USD"],now:epoch,headers:ExternalHeaders(),previous:nil)
        expect(pair.pairs.first(where:{$0.currency == "USD"})?.krwPerUnit == "1250.00000000", "exact EUR cross pair")
        expect(pair.pairs.first(where:{$0.currency == "EUR"})?.krwPerUnit == "1500.00000000", "EUR identity uses the KRW quote")
        let newer = epoch.adding(seconds:90000)
        let partial = Data("[{\"date\":\"2026-10-24\",\"base\":\"EUR\",\"quote\":\"KRW\",\"rate\":1600}]".utf8)
        let merged = try RateProviderAdapter.parse(partial,quotes:["EUR","KRW","USD"],now:newer,headers:ExternalHeaders(),previous:pair)
        expect(merged.pairs.first(where:{$0.currency == "USD"}) == pair.pairs.first(where:{$0.currency == "USD"}), "missing pair retains date and fetchedAt")
        let differentDates = Data("[{\"date\":\"2026-10-24\",\"base\":\"EUR\",\"quote\":\"KRW\",\"rate\":1600},{\"date\":\"2026-10-23\",\"base\":\"EUR\",\"quote\":\"USD\",\"rate\":2}]".utf8)
        let unmixed = try RateProviderAdapter.parse(differentDates,quotes:["KRW","USD"],now:newer,headers:ExternalHeaders(),previous:pair)
        expect(unmixed.pairs.first(where:{$0.currency == "USD"}) == pair.pairs.first(where:{$0.currency == "USD"}), "never mix raw quotes across source dates")
        for bad in [Data(),Data("{}".utf8),rates("0"),rates("-1"),rates("1e999"),rates(date:"2026-02-30"),Data(repeating:120,count:262145)] {
            rejects({ _ = try RateProviderAdapter.parse(bad,quotes:["KRW","USD"],now:epoch,headers:ExternalHeaders(),previous:pair) }, "strict exact bounded rate parser")
        }
        for number in 1...100 {
            let result = try RateProviderAdapter.parse(rates(String(number),krw:String(number*1000)),quotes:["KRW","USD"],now:epoch,headers:ExternalHeaders(),previous:nil)
            expect(result.pairs[0].krwPerUnit == "1000.00000000", "generated exact ratio scale invariant")
        }
        let halfway=try RateProviderAdapter.parse(rates("1",krw:"1.234567895"),quotes:["KRW","USD"],now:epoch,headers:ExternalHeaders(),previous:nil)
        expect(halfway.pairs[0].krwPerUnit=="1.23456790", "fx half-up uses eight places once")
        rejects({ _ = try RateProviderAdapter.parse(rates("9999999999999999999999999999843373493",krw:"1234567849999999999999999999980663395"),quotes:["KRW","USD"],now:epoch,headers:ExternalHeaders(),previous:nil) }, "fx coefficient overflow is rejected rather than silently rounded at a half")
        let config = URLSessionExternalTransport.configuration()
        expect(config.httpCookieStorage == nil && config.urlCredentialStorage == nil && config.urlCache == nil && !config.httpShouldSetCookies, "ephemeral transport has no shared stores")
        expect(config.timeoutIntervalForRequest == 10 && config.timeoutIntervalForResource == 15, "bounded transport timeouts")
        var buffer = ExternalBodyBuffer()
        try buffer.append(Data(repeating:0,count:262144))
        rejects({ try buffer.append(Data([0])) }, "chunked body rejects byte 262145")
    }
    static func budgets() throws {
        let file = TestSidecar(), budget = NetworkBudget(persistence:file,jitter:{0})
        try budget.prepare(marker:false,now:epoch)
        expect(file.writes == 1, "initial empty budget is exclusively durable")
        let first = try budget.reserve(kind:.weather,key:"a",now:epoch)
        expect(try !budget.eligibility(kind:.weather,key:"a",now:epoch).allowed, "same key minimum cooldown")
        try budget.settle(first,outcome:.failure(.offline),now:epoch)
        let next = try budget.eligibility(kind:.weather,key:"a",now:epoch).nextAllowedAt
        expect(next == epoch.adding(seconds:900), "first failure backoff")
        let second = try budget.reserve(kind:.weather,key:"b",now:epoch)
        try budget.settle(second,outcome:.cancelled,now:epoch)
        let restarted = NetworkBudget(persistence:file,jitter:{0}); try restarted.prepare(marker:true,now:epoch)
        expect(try !restarted.eligibility(kind:.weather,key:"a",now:epoch.adding(seconds:899)).allowed, "A/B/A and restart cannot reset A")
        let rate = try restarted.reserve(kind:.rates,key:"r1",now:epoch)
        try restarted.settle(rate,outcome:.rateLimited(retryAfter:"7200"),now:epoch)
        expect(try restarted.eligibility(kind:.rates,key:"r2",now:epoch).nextAllowedAt == epoch.adding(seconds:7200), "429 blocks different key")
        let corrupt = TestSidecar(data:Data("broken budget".utf8))
        let quarantined = NetworkBudget(persistence:corrupt,jitter:{0}); try quarantined.prepare(marker:false,now:epoch)
        expect(corrupt.preserved == [Data("broken budget".utf8)], "corrupt budget bytes preserved")
        expect(try quarantined.eligibility(kind:.weather,key:"a",now:epoch).nextAllowedAt == epoch.adding(seconds:86400), "corrupt artifact quarantines both providers")
        let reload = NetworkBudget(persistence:corrupt,jitter:{0}); try reload.prepare(marker:true,now:epoch.adding(seconds:3600))
        expect(try reload.eligibility(kind:.rates,key:"a",now:epoch).nextAllowedAt == epoch.adding(seconds:86400), "restart does not shorten or reset quarantine")
        let missing = NetworkBudget(persistence:TestSidecar(),jitter:{0}); try missing.prepare(marker:true,now:epoch)
        expect(try !missing.eligibility(kind:.rates,key:"a",now:epoch).allowed, "missing initialized budget fail closed")
        let broken = TestSidecar(); broken.failWrites = true
        let unavailable = NetworkBudget(persistence:broken,jitter:{0})
        rejects({try unavailable.prepare(marker:false,now:epoch)}, "initial write failure stops HTTP eligibility")
        expect(try !unavailable.eligibility(kind:.weather,key:"a",now:epoch).allowed, "no success inferred after failed write")
        let pendingFile = TestSidecar(), pending = NetworkBudget(persistence:pendingFile,jitter:{0})
        try pending.prepare(marker:false,now:epoch)
        let reservation = try pending.reserve(kind:.rates,key:"q",now:epoch)
        pendingFile.failWrites = true
        rejects({try pending.settle(reservation,outcome:.success,now:epoch)}, "settlement failure is surfaced")
        pendingFile.failWrites = false
        let recovery = NetworkBudget(persistence:pendingFile,jitter:{0}); try recovery.prepare(marker:true,now:epoch)
        expect(try recovery.eligibility(kind:.rates,key:"q",now:epoch).nextAllowedAt == epoch.adding(seconds:86400), "durable unsettled forces startup quarantine")
        let hardFile = TestSidecar(), hard = NetworkBudget(persistence:hardFile,jitter:{0}); try hard.prepare(marker:false,now:epoch)
        for i in 0..<4 { let r = try hard.reserve(kind:.rates,key:"key\(i)",now:epoch); try hard.settle(r,outcome:.success,now:epoch) }
        expect(try !hard.eligibility(kind:.rates,key:"new",now:epoch).allowed, "hard rolling rates cap survives key changes")
        expect(try hard.eligibility(kind:.rates,key:"new",now:epoch).nextAllowedAt == epoch.adding(seconds:86400), "rolling allowance release time")
        try hard.quarantineForClockChange(now:epoch.adding(seconds:90000))
        expect(try !hard.eligibility(kind:.weather,key:"a",now:epoch.adding(seconds:90000)).allowed, "forward discontinuity gives no fresh allowance")
    }
    static func sidecars() throws {
        let folder = URL(fileURLWithPath:#filePath).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/tests/t014-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:folder) }
        let file = PrivateSidecarFile(url:folder.appendingPathComponent("network-budget.json"))
        let budget = NetworkBudget(persistence:file,jitter:{0}); try budget.prepare(marker:false,now:epoch)
        let token = try budget.reserve(kind:.weather,key:"test",now:epoch)
        try budget.settle(token,outcome:.success,now:epoch)
        expect((try FileManager.default.attributesOfItem(atPath:file.url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600, "budget file 0600")
        expect((try FileManager.default.attributesOfItem(atPath:folder.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700, "sidecar directory 0700")
        let original = try file.read()!
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.url.path)
        expect(try file.read() == original, "A-17 mode-only restore preserves budget bytes")
        expect((try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600,
               "A-17 owned regular sidecar repairs mode before reading")
        let again = NetworkBudget(persistence:file,jitter:{0}); try again.prepare(marker:true,now:epoch)
        expect(try !again.eligibility(kind:.weather,key:"test",now:epoch).allowed, "real atomic file retains cooldown")
        let cacheFile = TestSidecar(data:Data("bad cache".utf8))
        let cache = ExternalCache(persistence:cacheFile)
        expect(cache.state == ExternalCacheState(), "corrupt derived cache is ignored independently")
    }
    static func service() throws {
        let catalog = try catalog(), clock = TestExternalClock(now:epoch)
        let cacheFile = TestSidecar(), budgetFile = TestSidecar(), transport = TestExternalTransport()
        let budget = NetworkBudget(persistence:budgetFile,jitter:{0})
        let service = ExternalDataService(catalog:catalog,cache:ExternalCache(persistence:cacheFile),budget:budget,transport:transport,now:{clock.now})
        var marker = false
        expect(service.initializeBudget(marker:marker,commitMarker:{marker = true}), "marker initialization before requests")
        expect(marker && transport.requests.isEmpty, "budget marker alone starts no HTTP")
        let config = ExternalConfiguration(networkEnabled:true,weatherEnabled:true,cityID:"seoul",ratesEnabled:true,currencies:["USD"])
        service.configure(config,refresh:false)
        expect(service.refresh(.all).accepted && transport.requests.count == 1, "one global active HTTP, second kind queued")
        transport.finish(0,.success(ExternalHTTPResponse(status:200,headers:ExternalHeaders(),body:weather())))
        expect(transport.requests.count == 2 && service.weatherProjection().days.count == 1, "weather completion starts queued rates")
        transport.finish(1,.success(ExternalHTTPResponse(status:200,headers:ExternalHeaders(),body:rates())))
        expect(service.ratesProjection().entries.first?.krwPerUnit == "1250.00000000", "rates normalized into projection")
        expect(!service.refresh(.all).accepted && transport.requests.count == 2, "fresh cache creates no task")
        let pendingTransport = TestExternalTransport(), pendingClock = TestExternalClock(now: epoch)
        let pendingService = ExternalDataService(catalog: catalog, cache: ExternalCache(persistence: TestSidecar()), budget: NetworkBudget(persistence: TestSidecar(), jitter: { 0 }), transport: pendingTransport, now: { pendingClock.now })
        _ = pendingService.initializeBudget(marker: false, commitMarker: {})
        pendingService.configure(config, refresh: false)
        var changes = 0; pendingService.didChange = { changes += 1 }
        let suspension = pendingService.suspend(.weather)
        let beforeConfiguration = changes
        pendingService.configure(config)
        expect(pendingTransport.requests.isEmpty && changes == beforeConfiguration,
               "A-4 unchanged configuration cannot clear pending off or publish again")
        pendingService.resume(suspension)
        expect(pendingTransport.requests.count == 1, "A-4 only the owning save completion restores the durable on setting")
        var off = config; off.networkEnabled = false; service.configure(off)
        expect(service.weatherProjection().state == .off && service.weatherProjection().days.isEmpty && service.ratesProjection().entries.count == 1, "off hides weather, retains rates")
        service.configure(config,refresh:false); clock.now = epoch.adding(seconds:11000)
        expect(service.refresh(.weather).accepted, "weather expiry request")
        var changed = config; changed.cityID = "tokyo"; service.configure(changed)
        expect(transport.requests.count == 4 && transport.cancellations == 1, "new city cancels old and immediately gets permit")
        transport.finish(3,.success(ExternalHTTPResponse(status:200,headers:ExternalHeaders(),body:weather(3))))
        let tokyo = service.weatherProjection()
        transport.finish(2,.success(ExternalHTTPResponse(status:200,headers:ExternalHeaders(),body:weather(95))))
        expect(service.weatherProjection() == tokyo && service.effects.discardedCompletions == 1, "late A cannot overwrite B")
        clock.now = clock.now.adding(seconds:11000)
        _ = service.refresh(.weather)
        service.configure(off)
        transport.finish(4,.success(ExternalHTTPResponse(status:200,headers:ExternalHeaders(),body:weather(95))))
        expect(service.weatherProjection().days.isEmpty && service.effects.discardedCompletions == 2, "off rejects late data")
        let restarted = NetworkBudget(persistence:budgetFile,jitter:{0}); try restarted.prepare(marker:true,now:clock.now)
        expect(try !restarted.eligibility(kind:.weather,key:transport.requests[4].key,now:clock.now).allowed, "cancel consumed durable cooldown")
        let noMarkerFile = TestSidecar(), noMarkerTransport = TestExternalTransport()
        let noMarker = ExternalDataService(catalog:catalog,cache:ExternalCache(persistence:TestSidecar()),budget:NetworkBudget(persistence:noMarkerFile,jitter:{0}),transport:noMarkerTransport,now:{epoch})
        expect(!noMarker.initializeBudget(marker:false,commitMarker:{throw BoardStorageError(.writeFailed)}), "marker board commit failure")
        noMarker.configure(config)
        expect(noMarkerTransport.requests.isEmpty, "failed marker commit produces zero HTTP")
        for failure in [ExternalFailure.offline,.timeout,.serviceUnavailable,.invalidResponse] {
            let fake = TestExternalTransport(), files = TestSidecar()
            let subject = ExternalDataService(catalog:catalog,cache:ExternalCache(persistence:TestSidecar()),budget:NetworkBudget(persistence:files,jitter:{0}),transport:fake,now:{epoch})
            _ = subject.initializeBudget(marker:false,commitMarker:{})
            subject.configure(config,refresh:false); _ = subject.refresh(.weather)
            fake.finish(0,.failure(failure))
            expect(subject.weatherProjection().reasonCode == failure && !subject.refresh(.weather).accepted, "safe failure and durable backoff \(failure)")
        }
        for response in [ExternalHTTPResponse(status:500,headers:ExternalHeaders(),body:Data()),ExternalHTTPResponse(status:302,headers:ExternalHeaders(),body:Data()),ExternalHTTPResponse(status:200,headers:ExternalHeaders(),body:Data(repeating:120,count:262145)),ExternalHTTPResponse(status:304,headers:ExternalHeaders(),body:Data())] {
            let fake = TestExternalTransport(), subject = ExternalDataService(catalog:catalog,cache:ExternalCache(persistence:TestSidecar()),budget:NetworkBudget(persistence:TestSidecar(),jitter:{0}),transport:fake,now:{epoch})
            _ = subject.initializeBudget(marker:false,commitMarker:{})
            subject.configure(config,refresh:false); _ = subject.refresh(.weather); fake.finish(0,.success(response))
            expect(subject.weatherProjection().state == .unavailable && !subject.refresh(.weather).accepted, "HTTP/parser error cannot create successful cache")
        }
    }
    static func edgeCases() throws {
        let catalog=try catalog(),clock=TestExternalClock(now:epoch)
        let config=ExternalConfiguration(networkEnabled:true,weatherEnabled:true,cityID:"seoul",ratesEnabled:false,currencies:[])
        func make(_ transport:TestExternalTransport,_ cache:TestSidecar=TestSidecar(),_ file:TestSidecar=TestSidecar())->ExternalDataService {
            let value=ExternalDataService(catalog:catalog,cache:ExternalCache(persistence:cache),budget:NetworkBudget(persistence:file,jitter:{0}),transport:transport,now:{clock.now})
            _ = value.initializeBudget(marker:false,commitMarker:{})
            value.configure(config,refresh:false);return value
        }
        let previewTransport=TestExternalTransport(),preview=make(previewTransport)
        _ = preview.refresh(.weather)
        preview.suspend(.weather)
        expect(!preview.refresh(.weather).accepted && previewTransport.requests.count==1, "pending off blocks Retry before settings ACK")
        expect(preview.weatherProjection().state == .off, "off preview immediately hides weather")
        preview.configure(config,refresh:false)
        expect(!preview.refresh(.weather).accepted, "rollback keeps consumed cooldown")
        let reservationFile=TestSidecar(),reservationTransport=TestExternalTransport(),reservation=make(reservationTransport,TestSidecar(),reservationFile)
        reservationFile.failWrites=true
        expect(!reservation.refresh(.weather).accepted && reservationTransport.requests.isEmpty, "preflight write failure returns accepted=false and zero task")
        let taskTransport=TestExternalTransport();taskTransport.failStarts=true
        let task=make(taskTransport)
        expect(!task.refresh(.weather).accepted && task.effects.budgetReservations==1 && task.effects.weatherAttempts==0, "task creation failure consumes durable reservation")
        let etagTransport=TestExternalTransport(),etagCache=TestSidecar(),etagService=make(etagTransport,etagCache)
        _ = etagService.refresh(.weather)
        etagTransport.finish(0,.success(ExternalHTTPResponse(status:200,headers:ExternalHeaders(etag:"synthetic-etag"),body:weather())))
        clock.now=epoch.adding(seconds:11000);_ = etagService.refresh(.weather)
        expect(etagTransport.requests[1].headers.etag=="synthetic-etag", "conditional header only from matching successful cache")
        etagTransport.finish(1,.success(ExternalHTTPResponse(status:304,headers:ExternalHeaders(),body:Data())))
        expect(etagService.weatherProjection().state == .fresh && etagService.weatherProjection().fetchedAt==clock.now, "matching 304 revalidates existing forecast")
        let successful=etagService.weatherProjection().days
        clock.now=clock.now.adding(seconds:11000);_ = etagService.refresh(.weather)
        etagTransport.finish(2,.success(ExternalHTTPResponse(status:200,headers:ExternalHeaders(),body:Data("bad".utf8))))
        expect(etagService.weatherProjection().days==successful && etagService.weatherProjection().state == .stale, "malformed response preserves last valid weather")
        clock.now=epoch.adding(seconds:100000)
        expect(etagService.weatherProjection().days.isEmpty && etagService.weatherProjection().state == .unavailable, "weather older than 24h is hidden")
        clock.now=epoch
        let cacheFailureFile=TestSidecar(),cacheFailureTransport=TestExternalTransport(),cacheFailure=make(cacheFailureTransport,cacheFailureFile)
        cacheFailureFile.failWrites=true
        _ = cacheFailure.refresh(.weather)
        cacheFailureTransport.finish(0,.success(ExternalHTTPResponse(status:200,headers:ExternalHeaders(),body:weather())))
        expect(cacheFailure.weatherProjection().days.isEmpty && !cacheFailure.refresh(.weather).accepted && cacheFailure.effects.budgetReservations==1, "cache write failure cannot reset allowance")
        let settlementFile=TestSidecar(),settlementTransport=TestExternalTransport(),settlement=make(settlementTransport,TestSidecar(),settlementFile)
        _ = settlement.refresh(.weather);settlementFile.failWrites=true
        settlementTransport.finish(0,.success(ExternalHTTPResponse(status:429,headers:ExternalHeaders(retryAfter:"7200"),body:Data())))
        expect(settlement.effects.budgetWriteFailures==1 && settlement.weatherProjection().reasonCode == .requestBudgetUnavailable, "settlement fault blocks live service")
        expect(settlement.effects.quarantineUntil==epoch.adding(seconds:86400),"effective quarantine includes fail-closed memory block")
        settlementFile.failWrites=false
        let recovery=NetworkBudget(persistence:settlementFile,jitter:{0});try recovery.prepare(marker:true,now:epoch)
        expect(try recovery.eligibility(kind:.weather,key:"new",now:epoch).nextAllowedAt==epoch.adding(seconds:86400), "service unsettled record forces restart quarantine")
        let lateFile=TestSidecar(),lateTransport=TestExternalTransport(),late=make(lateTransport,TestSidecar(),lateFile)
        _ = late.refresh(.weather)
        var other=config;other.cityID="tokyo";late.configure(other)
        lateTransport.finish(0,.success(ExternalHTTPResponse(status:429,headers:ExternalHeaders(retryAfter:"7200"),body:Data())))
        let lateState=try NetworkBudgetFile.decode(lateFile.data!)
        expect(lateState.providers["weather"]!.providerBlockedUntil==epoch.adding(seconds:7200), "late 429 records a provider block while B remains in flight")
        lateTransport.finish(1,.success(ExternalHTTPResponse(status:200,headers:ExternalHeaders(),body:weather())))
        let final=NetworkBudget(persistence:lateFile,jitter:{0});try final.prepare(marker:true,now:epoch)
        expect(try final.eligibility(kind:.weather,key:"third-city",now:epoch).nextAllowedAt==epoch.adding(seconds:7200), "late 429 persists provider-wide block without new reservation")
        expect(late.effects.budgetReservations==2 && late.effects.discardedCompletions==1, "late completion does not allocate another attempt")
        for currency in ["KRW","VND"] {
            let fake=TestExternalTransport(),subject=make(fake)
            let config=ExternalConfiguration(networkEnabled:true,weatherEnabled:false,cityID:nil,ratesEnabled:true,currencies:[currency])
            subject.configure(config)
            expect(fake.requests.isEmpty, "KRW or unsupported-only currencies do not trigger HTTP")
            if currency=="VND" {expect(subject.ratesProjection().reasonCode == .unsupportedCurrency, "unsupported amount stays unconverted")}
        }
        let oversizedTransport=TestExternalTransport(),oversized=make(oversizedTransport)
        _ = oversized.refresh(.weather)
        oversizedTransport.finish(0,.success(ExternalHTTPResponse(status:429,headers:ExternalHeaders(retryAfter:"7200"),body:Data(repeating:120,count:262145))))
        oversized.configure(other)
        expect(oversizedTransport.requests.count==1 && oversized.weatherProjection().reasonCode == .rateLimited, "known 429 blocks new city even if error body is oversized")
        let capacityFile=TestSidecar()
        var document=NetworkBudgetFile()
        for n in 0..<64 {document.providers["weather"]!.keys["k\(n)"]=NetworkKeyBudget(lastAttemptAt:epoch,nextAllowedAt:epoch.adding(seconds:172800),consecutiveFailures:3)}
        document.providers["weather"]!.lastAttemptAt=epoch
        capacityFile.data=try JSONEncoder().encode(document)
        let capacity=NetworkBudget(persistence:capacityFile,jitter:{0});try capacity.prepare(marker:true,now:epoch)
        expect(try !capacity.eligibility(kind:.weather,key:"new",now:epoch.adding(seconds:86401)).allowed && capacity.state.providers["weather"]!.keys.count==64, "unexpired cooldown map is never evicted")
        let released=try capacity.reserve(kind:.weather,key:"new",now:epoch.adding(seconds:172801))
        expect(capacity.state.providers["weather"]!.keys.count==1, "keys removed only after both retention horizons")
        try capacity.settle(released,outcome:.success,now:epoch.adding(seconds:172801))
        let retryFile=TestSidecar(),backoff=NetworkBudget(persistence:retryFile,jitter:{0});try backoff.prepare(marker:false,now:epoch)
        var instant=epoch
        for expected in [900.0,3600.0,10800.0,10800.0] {
            let attempt=try backoff.reserve(kind:.weather,key:"a",now:instant);try backoff.settle(attempt,outcome:.failure(.offline),now:instant)
            expect(try backoff.eligibility(kind:.weather,key:"a",now:instant).nextAllowedAt==instant.adding(seconds:expected), "bounded progressive key backoff")
            instant=instant.adding(seconds:expected)
        }
        expect(NetworkBudget.retryAfter("Sun, 25 Oct 2026 02:00:00 GMT",now:epoch)==epoch.adding(seconds:7200), "HTTP-date Retry-After")
        let wrong=ExternalHeaders(retryAfter:"1\r\nInjected: yes",etag:"bad\nheader")
        expect(wrong.retryAfter==nil && wrong.etag==nil, "response headers cannot inject request headers")
    }

    static func durabilityEdges() throws {
        let folder=URL(fileURLWithPath:#filePath).standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("build/tests/t014-durable-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:folder)}
        let url=folder.appendingPathComponent("network-budget.json"),file=PrivateSidecarFile(url:folder.appendingPathComponent("network-budget.json"))
        let budget=NetworkBudget(persistence:file,jitter:{0});try budget.prepare(marker:false,now:epoch)
        let original=try file.read()!
        file.fault={phase in if phase == .beforeWrite {throw SidecarStorageError(committed:false)}}
        rejects({_ = try budget.reserve(kind:.weather,key:"a",now:epoch)},"pre-replace sidecar fault cannot reserve HTTP")
        expect(try file.read()==original,"pre-replace budget bytes unchanged")
        file.fault=nil;try budget.prepare(marker:true,now:epoch)
        file.fault={phase in if phase == .afterReplace {throw SidecarStorageError(committed:true)}}
        rejects({_ = try budget.reserve(kind:.weather,key:"a",now:epoch)},"post-replace verification fault still starts no HTTP")
        expect(try NetworkBudgetFile.decode(file.read()!).providers["weather"]!.unsettled.count==1,"uncertain durable reservation remains unsettled")
        let healthy=PrivateSidecarFile(url:url),restart=NetworkBudget(persistence:healthy,jitter:{0});try restart.prepare(marker:true,now:epoch)
        expect(try restart.eligibility(kind:.weather,key:"b",now:epoch).nextAllowedAt==epoch.adding(seconds:86400),"post-replace fault quarantines next process")
        let corrupted=Data("{future budget bytes".utf8);try healthy.write(corrupted,exclusive:false)
        let recovered=NetworkBudget(persistence:healthy,jitter:{0});try recovered.prepare(marker:true,now:epoch)
        let backups=try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil).filter{$0.lastPathComponent.contains(".preserved-")}
        expect(try backups.count==1 && Data(contentsOf:backups[0])==corrupted,"real corrupt artifact preserved byte exactly")
        expect((try FileManager.default.attributesOfItem(atPath:backups[0].path)[.posixPermissions] as? NSNumber)?.intValue==0o600,"preserved budget private")
        let symlink=folder.appendingPathComponent("linked.json")
        try FileManager.default.createSymbolicLink(at:symlink,withDestinationURL:url)
        rejects({_ = try PrivateSidecarFile(url:symlink).read()},"sidecar symlink rejected")
        let stable=try healthy.read()!
        rejects({try healthy.write(Data("overwrite".utf8),exclusive:true)},"exclusive budget initialization cannot overwrite existing artifact")
        expect(try healthy.read()==stable,"failed exclusive creation keeps source bytes")
        let quotaFile=TestSidecar(),quota=NetworkBudget(persistence:quotaFile,jitter:{0});try quota.prepare(marker:false,now:epoch)
        for n in 0..<24 {
            let token=try quota.reserve(kind:.weather,key:"city-\(n)",now:epoch)
            try quota.settle(token,outcome:.success,now:epoch)
            expect(try NetworkBudgetFile.decode(quotaFile.data!)==quota.state,"generated budget mutation serialization roundtrip")
        }
        rejects({_ = try quota.reserve(kind:.weather,key:"new",now:epoch)},"weather rolling hard cap is 24 across keys")
        let quotaRestart=NetworkBudget(persistence:quotaFile,jitter:{0});try quotaRestart.prepare(marker:false,now:epoch)
        expect(try !quotaRestart.eligibility(kind:.weather,key:"new",now:epoch).allowed,"false marker and missing cache cannot reinitialize existing consumed budget")
        let clock=NetworkBudget(persistence:TestSidecar(),jitter:{0});try clock.prepare(marker:false,now:epoch)
        let token=try clock.reserve(kind:.weather,key:"a",now:epoch);try clock.settle(token,outcome:.success,now:epoch)
        let rewind=epoch.adding(seconds:-3600)
        expect(try !clock.eligibility(kind:.weather,key:"new",now:rewind).allowed,"running process detects a backwards clock before new key transport")
        expect(clock.state.providers["weather"]!.attemptInstants==[epoch],"future attempt preserved after rollback")
        let catalog=try catalog(),fake=TestExternalTransport(),badBudget=TestSidecar(data:Data("bad".utf8))
        let quarantined=ExternalDataService(catalog:catalog,cache:ExternalCache(persistence:TestSidecar()),budget:NetworkBudget(persistence:badBudget,jitter:{0}),transport:fake,now:{epoch})
        _ = quarantined.initializeBudget(marker:true,commitMarker:{})
        quarantined.configure(ExternalConfiguration(networkEnabled:true,weatherEnabled:true,cityID:"seoul",ratesEnabled:false,currencies:[]))
        expect(fake.requests.isEmpty && quarantined.weatherProjection().reasonCode == .requestBudgetUnavailable,"durable quarantine has a safe inline reason")
        var invalid=NetworkBudgetFile();invalid.providers["weather"]!.attemptInstants=[epoch];invalid.providers["weather"]!.lastAttemptAt=epoch
        invalid.providers["weather"]!.keys["a"]=NetworkKeyBudget(lastAttemptAt:epoch,nextAllowedAt:epoch,consecutiveFailures:0)
        let malformed=NetworkBudget(persistence:TestSidecar(data:try JSONEncoder().encode(invalid)),jitter:{0});try malformed.prepare(marker:true,now:epoch)
        expect(try !malformed.eligibility(kind:.weather,key:"a",now:epoch).allowed,"invalid stored minimum cooldown is quarantined")
        let lateFile=TestSidecar(),lateFake=TestExternalTransport()
        let late=ExternalDataService(catalog:catalog,cache:ExternalCache(persistence:TestSidecar()),budget:NetworkBudget(persistence:lateFile,jitter:{0}),transport:lateFake,now:{epoch})
        _ = late.initializeBudget(marker:false,commitMarker:{})
        late.configure(ExternalConfiguration(networkEnabled:true,weatherEnabled:true,cityID:"seoul",ratesEnabled:false,currencies:[]))
        late.suspend(.weather);lateFile.failWrites=true
        lateFake.finish(0,.success(ExternalHTTPResponse(status:429,headers:ExternalHeaders(retryAfter:"7200"),body:Data())))
        lateFile.failWrites=false
        let lateRestart=NetworkBudget(persistence:lateFile,jitter:{0});try lateRestart.prepare(marker:true,now:epoch)
        expect(try lateRestart.eligibility(kind:.weather,key:"new-city",now:epoch).nextAllowedAt==epoch.adding(seconds:86400),"failed late-429 settlement retains a durable lease through cancellation")
    }

    static func live(_ kind: String) async throws {
        let catalog = try catalog(), now = Instant(date:Date()), transport = URLSessionExternalTransport()
        let request: ExternalRequest
        if kind == "weather" { request = try WeatherProviderAdapter.request(city:catalog.city("seoul")!) }
        else if kind == "rates" { request = try RateProviderAdapter.request(currencies:["USD","EUR","JPY","KRW"]) }
        else { throw ExternalFailure.invalidResponse }
        let response = try await withCheckedThrowingContinuation { continuation in
            do { _ = try transport.start(request) { continuation.resume(with:$0) } }
            catch { continuation.resume(throwing:error) }
        }
        guard response.status == 200 else { print("LIVE \(kind): HTTP \(response.status), \(response.body.count) bytes"); throw ExternalFailure.serviceUnavailable }
        if kind == "weather" {
            let parsed = try WeatherProviderAdapter.parse(response.body,city:catalog.city("seoul")!,now:now,headers:response.headers)
            print("LIVE weather: status=200 bytes=\(response.body.count) dates=\(parsed.days.count) first=\(parsed.days.first!.date) last=\(parsed.days.last!.date) parser=PASS")
        } else {
            let parsed = try RateProviderAdapter.parse(response.body,quotes:["EUR","JPY","KRW","USD"],now:now,headers:response.headers,previous:nil)
            print("LIVE rates: status=200 bytes=\(response.body.count) rateDates=\(Set(parsed.entries.map(\.rateDate)).sorted()) quotes=\(parsed.entries.map(\.quote).sorted()) pairs=\(parsed.pairs.count) parser=PASS")
        }
    }
}

@MainActor final class TestExternalClock { var now: Instant; init(now:Instant){self.now=now} }
@MainActor final class TestSidecar: SidecarPersistence {
    var data:Data?
    var writes = 0
    var preserved:[Data] = []
    var failWrites = false
    init(data:Data? = nil){self.data=data}
    func read() throws -> Data? {data}
    func write(_ value:Data,exclusive:Bool) throws {
        if failWrites {throw SidecarStorageError(committed:false)}
        if exclusive && data != nil {throw SidecarStorageError(committed:false)}
        data=value; writes+=1
    }
    func preserveCurrent() throws {if let data {preserved.append(data)}}
}
@MainActor final class TestCancel: ExternalCancellation {
    var action:()->Void
    init(_ action:@escaping ()->Void){self.action=action}
    func cancel(){action()}
}
@MainActor final class TestExternalTransport: ExternalTransport {
    var requests:[ExternalRequest] = []
    var completions:[@MainActor @Sendable (Result<ExternalHTTPResponse,ExternalFailure>)->Void] = []
    var cancellations=0
    var failStarts=false
    func start(_ request:ExternalRequest,completion:@escaping @MainActor @Sendable (Result<ExternalHTTPResponse,ExternalFailure>)->Void) throws -> any ExternalCancellation {
        if failStarts {throw ExternalFailure.serviceUnavailable}
        requests.append(request);completions.append(completion)
        return TestCancel {self.cancellations+=1}
    }
    func finish(_ i:Int,_ result:Result<ExternalHTTPResponse,ExternalFailure>){completions[i](result)}
}

/// Intercepts every request before any socket exists; responses still traverse the production delegate.
final class ReviewTransportProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let scenario = request.value(forHTTPHeaderField: "If-None-Match") ?? "ok"
        let original = request.url!
        let url = scenario == "wrong-url" ? URL(string: "https://unapproved.invalid/other")! : original
        if scenario == "redirect" {
            let redirected = URLRequest(url: URL(string: "https://unapproved.invalid/other")!)
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: HTTPURLResponse(url: original, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": redirected.url!.absoluteString])!)
            return
        }
        var headers = [String: String]()
        if scenario == "declared-oversize" { headers["Content-Length"] = "262145" }
        if scenario == "429" { headers["Retry-After"] = "7200" }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: scenario == "429" ? 429 : 200, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        if scenario == "stream-oversize" || scenario == "boundary" {
            for _ in 0..<4 { client?.urlProtocol(self, didLoad: Data(repeating: 120, count: 65536)) }
            if scenario == "stream-oversize" { client?.urlProtocol(self, didLoad: Data([120])) }
        } else { client?.urlProtocol(self, didLoad: Data("bounded".utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
