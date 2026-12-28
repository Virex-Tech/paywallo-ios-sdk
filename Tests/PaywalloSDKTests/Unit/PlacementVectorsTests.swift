import XCTest
@testable import PaywalloSDK

private typealias Obj = [String: Any]

private func data(_ any: Any) -> Data { try! JSONSerialization.data(withJSONObject: any) }
private func jsonMap(_ any: Any?) -> [String: JSONValue] {
    try! JSONDecoder().decode([String: JSONValue].self, from: data(any ?? Obj()))
}
private func num(_ any: Any?) -> Double { (any as! NSNumber).doubleValue }
private func str(_ any: Any?) -> String? { any as? String }

private final class VectorStub: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, Data))?
    static var posts: [String] = []
    static func hasPosts() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !posts.isEmpty
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.lock.lock()
        if request.httpMethod == "POST" { Self.posts.append(request.url!.path) }
        let handler = Self.handler
        Self.lock.unlock()
        let (status, body) = handler?(request) ?? (500, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
private final class VectorPresenter: PlacementPresenting {
    var isAvailable = true
    var busy = false
    var appears = false
    var opened = false
    var isPresenting: Bool { busy }
    var isBusy = false
    func present(_ request: PresentRequest, events: PresentEvents) async -> CloseOutcome {
        opened = true
        if appears { events.onVisible() }
        return .programmatic
    }
    func preload(_ request: PresentRequest) async {}
    func dismiss() {}
}

/// Same cases the TypeScript engine runs (server docs/paywalls-v2/vectors).
@MainActor
final class PlacementVectorsTests: XCTestCase {
    private func load(_ name: String) throws -> JSONValue {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Vectors"))
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    }

    private func variants(_ value: JSONValue?) throws -> [ConfigVariant] {
        let data = try JSONEncoder().encode(XCTUnwrap(value))
        return try JSONDecoder().decode([ConfigVariant].self, from: data)
    }

    /// Files that hold no case for this SDK, and who runs them.
    private static let notApplicable = [
        "document-v2": "web editor and server",
        "play-offers": "Google Play",
        "purchases": "Google Play",
    ]

    /// Cases of each group, all run by the tests of this file and of `PaywallFlowVectorsTests`.
    private static let groups: [String: [String: Int]] = [
        "bucket": ["cases": 40, "pick": 7, "assignment": 4],
        "conditions": ["cases": 83],
        "decision": ["names": 31, "configs": 28, "cases": 70, "subscriptions": 10, "preload": 10],
        "frequency": ["limits": 31, "occurrences": 13, "resets": 1],
        "bridge": ["webToNative": 29, "nativeToWeb": 20, "exchanges": 17, "pageViewTiming": 4],
        "device-time": ["cases": 6],
        "surveys": ["parse": 22, "draw": 7, "moments": 23, "customText": 14, "events": 6],
    ]

    /// A file, group or case that arrives without a test fails here instead of being skipped.
    func testNoVectorIsIgnored() throws {
        let urls = try XCTUnwrap(Bundle.module.urls(forResourcesWithExtension: "json", subdirectory: "Vectors"))
        let files = Set(urls.map { $0.deletingPathExtension().lastPathComponent })
        XCTAssertEqual(files, Set(Self.groups.keys).union(Self.notApplicable.keys))
        for (file, expected) in Self.groups {
            var found: [String: Int] = [:]
            for (group, value) in try XCTUnwrap(load(file).objectValue) {
                if let count = value.arrayValue?.count ?? value.objectValue?.count { found[group] = count }
            }
            XCTAssertEqual(found, expected, file)
        }
    }

    func testBucketVectors() throws {
        let vectors = try load("bucket")
        let cases = try XCTUnwrap(vectors["cases"]?.arrayValue)
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let distinctId = try XCTUnwrap(item["distinctId"]?.stringValue)
            let key = try XCTUnwrap(item["key"]?.stringValue)
            XCTAssertEqual(Double(Murmur3.hash("\(distinctId):\(key)")), item["hash"]?.numberValue, distinctId)
            XCTAssertEqual(Double(Murmur3.bucket(distinctId: distinctId, key: key)), item["bucket"]?.numberValue)
        }

        for item in try XCTUnwrap(vectors["pick"]?.arrayValue) {
            let bucket = try XCTUnwrap(item["bucket"]?.numberValue)
            let picked = Murmur3.pickVariant(try variants(item["variants"]), bucket: Int(bucket))
            XCTAssertEqual(picked?.id, item["expected"]?.stringValue, "bucket \(bucket)")
        }

        for item in try XCTUnwrap(vectors["assignment"]?.arrayValue) {
            let stored: (epoch: Int, variantId: String)? = item["stored"]?.objectValue.flatMap { object in
                guard let epoch = object["epoch"]?.numberValue, let id = object["variantId"]?.stringValue
                else { return nil }
                return (Int(epoch), id)
            }
            let assigned = Murmur3.assignVariant(
                try variants(item["variants"]),
                epoch: Int(try XCTUnwrap(item["epoch"]?.numberValue)),
                stored: stored,
                bucket: Int(try XCTUnwrap(item["bucket"]?.numberValue))
            )
            XCTAssertEqual(assigned?.id, item["expected"]?.stringValue, item["name"]?.stringValue ?? "")
        }
    }

    func testConditionVectors() throws {
        let vectors = try load("conditions")
        let now = try XCTUnwrap(Comparison.isoTime(XCTUnwrap(vectors["now"])))
        let cases = try XCTUnwrap(vectors["cases"]?.arrayValue)
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let name = item["name"]?.stringValue ?? "?"
            let scopes = item["context"]?.objectValue ?? [:]
            var context = EvaluationContext(
                user: scopes["user"]?.objectValue ?? [:],
                device: scopes["device"]?.objectValue ?? [:],
                params: scopes["params"]?.objectValue ?? [:],
                event: scopes["event"]?.objectValue ?? [:],
                now: now
            )
            for (event, dates) in item["occurrences"]?.objectValue ?? [:] {
                for date in dates.arrayValue ?? [] {
                    let at = try XCTUnwrap(Comparison.isoTime(date), name)
                    context.occurrences[event] = Occurrences.add(context.occurrences[event], at: at)
                }
            }
            XCTAssertEqual(
                ConditionEvaluator.evaluate(item["condition"], context),
                try XCTUnwrap(item["expected"]?.boolValue, name),
                name
            )
        }
    }

    func testDeviceTimeVectors() throws {
        for item in try XCTUnwrap(load("device-time")["cases"]?.arrayValue) {
            let name = item["now"]?.stringValue ?? "?"
            let offset = try XCTUnwrap(item["timezoneOffsetMinutes"]?.numberValue, name)
            let now = try XCTUnwrap(item["nowMs"]?.numberValue, name)
            let installedAt = try XCTUnwrap(item["installedAtMs"]?.numberValue, name)
            let timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: Int(offset) * 60), name)
            let got = PlacementAttributes.time(
                now: now, installedAt: installedAt, lastViewAt: item["lastViewAtMs"]?.numberValue, timeZone: timeZone
            )
            let expected = try XCTUnwrap(item["expected"]?.objectValue, name)
            XCTAssertEqual(got.compactMapValues { $0 }, expected.filter { $0.value != .null }, name)
        }
    }

    private func loadObject(_ name: String) throws -> Obj {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Vectors"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Obj)
    }

    private func storage() -> NativeStorage {
        let suite = "vec.\(UUID().uuidString)"
        return NativeStorage(service: suite, defaults: UserDefaults(suiteName: suite)!)
    }

    private func seed(_ store: PlacementStore, _ state: Obj) {
        for (id, times) in (state["hits"] as? [String: [NSNumber]]) ?? [:] { times.forEach { store.recordHit(id, at: $0.doubleValue) } }
        for (name, times) in (state["occurrences"] as? [String: [NSNumber]]) ?? [:] { times.forEach { store.recordOccurrence(name, at: $0.doubleValue) } }
        for (id, a) in (state["assignments"] as? [String: Obj]) ?? [:] {
            store.setAssignment(StoredAssignment(audienceId: id, epoch: Int(num(a["epoch"])), variantId: a["variantId"] as! String, assignedAt: "2027-01-01T00:00:00Z", synced: true))
        }
    }

    private func limit(_ any: Any?) throws -> FrequencyLimit? {
        guard let object = any as? Obj else { return nil }
        return try JSONDecoder().decode(FrequencyLimit.self, from: data(object))
    }

    func testFrequencyVectors() throws {
        let doc = try loadObject("frequency")
        var count = 0
        for c in doc["limits"] as! [Obj] {
            let store = PlacementStore(storage: storage())
            (c["hits"] as! [NSNumber]).forEach { store.recordHit("aud", at: $0.doubleValue) }
            if let r = c["repeatHits"] as? Obj { for _ in 0..<Int(num(r["times"])) { store.recordHit("aud", at: num(r["at"])) } }
            XCTAssertEqual(store.allows("aud", try limit(c["limit"]), now: num(c["now"])), c["allowed"] as! Bool, c["name"] as! String)
            count += 1
        }
        for c in doc["occurrences"] as! [Obj] {
            let name = c["name"] as! String
            var record: OccurrenceRecord?
            (c["events"] as! [NSNumber]).forEach { record = Occurrences.add(record, at: $0.doubleValue) }
            let expected = try JSONDecoder().decode(OccurrenceRecord.self, from: data(c["record"]!))
            XCTAssertEqual(record ?? OccurrenceRecord(total: 0, last: 0, buckets: [:]), expected, name)
            for q in c["queries"] as! [Obj] {
                XCTAssertEqual(Occurrences.count(record, window: q["window"] as! String, now: num(q["now"])), (q["count"] as? NSNumber)?.intValue, "\(name) \(q)")
            }
            for s in c["since"] as! [Obj] {
                let map: OccurrenceMap = record.map { ["evento": $0] } ?? [:]
                XCTAssertEqual(Occurrences.timeSince(s["key"] as! String, map, now: num(s["now"])), (s["value"] as? NSNumber)?.intValue, "\(name) \(s)")
            }
            count += 1
        }
        for c in doc["resets"] as! [Obj] {
            let store = PlacementStore(storage: storage())
            seed(store, c)
            store.clear()
            XCTAssertTrue(store.allows("aud", try limit(c["limit"]), now: num(c["now"])))
            XCTAssertNil(store.state.occurrences["evento"])
            XCTAssertNil(store.state.assignments["aud"])
            count += 1
        }
    }

    func testNameAndSubscriptionVectors() throws {
        let doc = try loadObject("decision")
        for c in doc["names"] as! [Obj] {
            XCTAssertEqual(PlacementName.isValid(c["name"] as! String), c["valid"] as! Bool, c["name"] as! String)
        }
        for c in doc["subscriptions"] as! [Obj] {
            let remote = try (c["server"] as? Obj).map { try JSONDecoder().decode(SubscriptionStatusResponse.self, from: data($0)) }
            let products = try JSONDecoder().decode([String: ConfigProduct].self, from: data(c["products"]!))
            let got = SubscriptionSnapshot.resolve(localProductIds: c["localProductIds"] as! [String], remote: remote, products: products)
            let expected = c["expected"] as! Obj
            XCTAssertEqual(got.status.rawValue, str(expected["status"]), c["name"] as! String)
            XCTAssertEqual(got.entitlements.sorted(), expected["entitlements"] as! [String], c["name"] as! String)
        }
    }

    func testPreloadVectors() throws {
        let doc = try loadObject("decision")
        let configs = doc["configs"] as! Obj
        for c in doc["preload"] as! [Obj] {
            let name = c["name"] as! String
            let config = PlacementConfigDocument.decode(data(configs[c["config"] as! String]!))!
            let store = PlacementStore(storage: storage())
            seed(store, c["state"] as! Obj)
            let sub = c["subscription"] as! Obj
            let remote = try JSONDecoder().decode(SubscriptionStatusResponse.self, from: data(sub["server"]!))
            let snapshot = PlacementSnapshot(
                config: config, distinctId: c["distinctId"] as! String,
                subscription: .resolve(localProductIds: sub["localProductIds"] as! [String], remote: remote, products: config.products ?? [:]),
                context: EvaluationContext(user: jsonMap(c["user"]), event: ["name": .string("")], occurrences: store.state.occurrences, now: num(c["now"]))
            )
            var got: [[String]] = []
            for campaign in config.campaigns {
                got += PlacementDecision.preloadCandidates(campaign, snapshot, store).map { [$0.campaign.id, $0.audience.id, $0.variant.id, $0.variant.paywallId!] }
            }
            let expected = ((c["expected"] as! Obj)["candidates"] as! [Obj]).map { [str($0["campaignId"])!, str($0["audienceId"])!, str($0["variantId"])!, str($0["paywallId"])!] }
            XCTAssertEqual(got, expected, name)
        }
    }

    func testRegisterVectors() async throws {
        let doc = try loadObject("decision")
        let configs = doc["configs"] as! Obj
        var count = 0
        for c in doc["cases"] as! [Obj] {
            let name = c["name"] as! String
            let expected = c["expected"] as! Obj
            let config = str(c["config"]).map { data(configs[$0]!) }
            let sync = data(c["syncResponse"] ?? ["assignments": [Any]()])
            VectorStub.lock.lock()
            VectorStub.posts = []
            VectorStub.handler = { request in
                let path = request.url!.path
                if path.hasSuffix("/paywall-config") { return config.map { (200, $0) } ?? (500, Data()) }
                if path.contains("/paywall-content/") {
                    return (200, Data(#"{"versionId":"\#(request.url!.lastPathComponent)","paywallId":"x","craftData":"{}"}"#.utf8))
                }
                return (200, sync)
            }
            VectorStub.lock.unlock()

            let storage = storage()
            let seeded = PlacementStore(storage: storage)
            seeded.load(firstSeen: Date(timeIntervalSince1970: 1), isNewInstall: false)
            seed(seeded, c["state"] as! Obj)

            let session = URLSessionConfiguration.ephemeral
            session.protocolClasses = [VectorStub.self]
            let http = HttpClient(baseUrl: "https://api.test.com", retryConfig: RetryConfig(maxRetries: 0), session: URLSession(configuration: session))
            var triggers: [Obj] = []
            let distinctId = c["distinctId"] as! String
            var dependencies = PlacementDependencies(
                api: ApiClient(httpClient: http, appKey: "pk_test"),
                distinctId: { distinctId },
                track: { name, properties, _ in
                    MainActor.assumeIsolated { if name == "$paywall_trigger" { triggers.append(properties.mapValues { $0.value }) } }
                }
            )
            dependencies.storage = storage
            dependencies.contentDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("vec-\(UUID().uuidString)")
            let sub = c["subscription"] as! Obj
            let local = sub["localProductIds"] as! [String]
            let remote = try (sub["server"] as? Obj).map { try JSONDecoder().decode(SubscriptionStatusResponse.self, from: data($0)) }
            dependencies.localProductIds = { local }
            let confirmedAt = Date(timeIntervalSince1970: num(c["now"]) / 1000)
            dependencies.remoteSubscription = {
                remote.map { ConfirmedSubscription(status: $0, confirmedAt: confirmedAt) }
            }
            let user = c["user"] as! Obj
            dependencies.userProperties = { user.mapValues { AnyCodable($0) } }
            let now = num(c["now"])
            dependencies.now = { now }
            let presenter = VectorPresenter()
            let kind = c["presenter"] as! String
            presenter.isAvailable = kind != "none"
            presenter.appears = c["paywallAppears"] as! Bool
            let engine = PlacementEngine()
            engine.start(dependencies, presenter: presenter)
            await engine.preload([])
            presenter.busy = kind == "busy"

            var skips: [String] = [], errors: [String] = []
            var features = 0
            var call = PlacementCall(placement: c["placement"] as! String)
            call.params = jsonMap(c["params"])
            call.handler = PlacementHandler(onSkip: { skips.append($0.rawValue) }, onError: { errors.append($0.code) })
            call.feature = { features += 1 }
            await engine.register(call).value
            // The assignment sync runs on its own: wait for it, or give it time not to happen.
            let expectsPost = expected["assignmentSent"] as! Bool
            for _ in 0..<400 where expectsPost && !VectorStub.hasPosts() {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            if !expectsPost { try await Task.sleep(nanoseconds: 100_000_000) }

            // The server's answer to the sync is adopted after the request leaves.
            if let a = expected["assignment"] as? Obj {
                let id = expected["audienceId"] as! String
                for _ in 0..<400 where engine.runtime!.store.state.assignments[id]?.variantId != str(a["variantId"]) {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
            }

            let state = engine.runtime!.store.state
            let result = !errors.isEmpty ? "error" : !skips.isEmpty ? (skips[0] == "holdout" ? "holdout" : "skipped") : "paywall"
            XCTAssertEqual(result, str(expected["result"]), name)
            XCTAssertEqual(errors.first ?? skips.first, str(expected["reason"]), name)
            XCTAssertEqual(presenter.opened, str(expected["result"]) == "paywall", "\(name): opened")
            let want = (expected["trigger"] as? Obj).map { [$0] } ?? []
            XCTAssertEqual(triggers as NSArray, want as NSArray, "\(name): trigger")
            if let runs = expected["featureRuns"] as? Bool { XCTAssertEqual(features, runs ? 1 : 0, "\(name): feature") }
            XCTAssertEqual(state.occurrences[c["placement"] as! String]?.total ?? 0, Int(num(expected["occurrenceTotal"])), "\(name): occurrences")
            let before = (c["state"] as! Obj)["hits"] as! [String: [NSNumber]]
            let added = state.hits.filter { $0.value.total > (before[$0.key]?.count ?? 0) }.map(\.key)
            XCTAssertEqual(added, str(expected["hitAdded"]).map { [$0] } ?? [], "\(name): hit")
            let sent = VectorStub.hasPosts()
            XCTAssertEqual(sent, expected["assignmentSent"] as! Bool, "\(name): sent")
            if let a = expected["assignment"] as? Obj {
                let got = state.assignments[expected["audienceId"] as! String]
                XCTAssertEqual(got?.variantId, str(a["variantId"]), "\(name): variant")
                XCTAssertEqual(got?.epoch, Int(num(a["epoch"])), "\(name): epoch")
            }
            engine.stop()
            count += 1
        }
    }
}
