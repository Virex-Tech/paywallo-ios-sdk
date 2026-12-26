import XCTest
@testable import PaywalloSDK

/// Answers `pendingSwap` when the step of the case says so.
@MainActor
private final class OfferGate {
    var continuation: CheckedContinuation<Bool, Never>?

    func answer(_ shown: Bool) {
        continuation?.resume(returning: shown)
        continuation = nil
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation = $0 }
    }
}

/// `bridge.json` and `surveys.json`: the cases the React Native SDK and the server also run.
@MainActor
final class PaywallFlowVectorsTests: XCTestCase {
    private func cases(_ file: String, _ group: String) throws -> [JSONValue] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: file, withExtension: "json", subdirectory: "Vectors"))
        let vectors = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
        return try XCTUnwrap(vectors[group]?.arrayValue)
    }

    private func title(_ item: JSONValue) -> String { item["name"]?.stringValue ?? "?" }

    // MARK: - bridge.json

    private func parsed(_ body: BridgeMessageV2.Body) -> [String: JSONValue] {
        switch body {
        case .ready: return ["type": .string("ready")]
        case .close: return ["type": .string("close")]
        case .restore: return ["type": .string("restore")]
        case .requestReview: return ["type": .string("request-review")]
        case .purchase(let productId, let closes, _):
            return ["type": .string("purchase"), "productId": .string(productId), "closeOnSuccess": .bool(closes)]
        case .openURL(let url, let inApp):
            return ["type": .string("open-url"), "url": .string(url), "mode": .string(inApp ? "in-app" : "external")]
        case .customCallback(let callbackId, let name, let variables):
            return [
                "type": .string("custom-callback"), "callbackId": .string(callbackId), "name": .string(name),
                "variables": .object(variables),
            ]
        case .formResponse(let formId, let answers):
            return ["type": .string("form-response"), "formId": .string(formId), "answers": .object(answers)]
        case .haptic(let style): return ["type": .string("haptic"), "style": .string(style)]
        case .customAction(let name): return ["type": .string("custom-action"), "name": .string(name)]
        case .customPlacement(let name, let params):
            return ["type": .string("custom-placement"), "name": .string(name), "params": .object(params)]
        case .setUserAttributes(let attributes):
            return ["type": .string("set-user-attributes"), "attributes": .object(attributes)]
        case .requestPermission(let permission):
            return ["type": .string("request-permission"), "permission": .string(permission)]
        case .pageView(let pageId, let pageName, let index):
            return [
                "type": .string("page-view"), "pageId": .string(pageId), "pageName": .string(pageName),
                "index": .number(Double(index)),
            ]
        }
    }

    /// Which keys stay is not guaranteed: only how many, and that they came from the input.
    private func assertSubset(_ got: JSONValue?, of source: JSONValue?, count: Double, _ name: String) {
        let values = got?.objectValue ?? [:]
        XCTAssertEqual(Double(values.count), count, name)
        for (key, value) in values { XCTAssertEqual(value, source?[key], "\(name): \(key)") }
    }

    func testWebToNative() throws {
        for item in try cases("bridge", "webToNative") {
            let raw = String(decoding: try JSONEncoder().encode(XCTUnwrap(item["message"])), as: UTF8.self)
            let message = BridgeMessageV2.parse(raw)
            var got = message.map { parsed($0.body) }
            if let count = item["variablesCount"]?.numberValue {
                assertSubset(got?["variables"], of: item["message"]?["payload"]?["variables"], count: count, title(item))
                got?["variables"] = nil
            }
            XCTAssertEqual(got.map { JSONValue.object($0) } ?? .null, item["parsed"], title(item))
            if message != nil { XCTAssertEqual(message?.id, item["message"]?["id"]?.stringValue, title(item)) }
        }
    }

    /// Messages of older or odd SDKs, which only the page has to understand. A Swift callback
    /// that does not throw has no "error".
    private static let onlyForThePage: Set<String> = [
        "context de SDK sem capacidades", "context com capacidades inválidas", "SDK antigo sem resultado",
        "resultado desconhecido", "app lançou erro",
    ]

    func testNativeToWeb() async throws {
        var skipped: Set<String> = []
        for item in try cases("bridge", "nativeToWeb") {
            if Self.onlyForThePage.contains(title(item)) {
                skipped.insert(title(item))
                continue
            }
            let type = try XCTUnwrap(item["message"]?["type"]?.stringValue)
            let expected = try XCTUnwrap(item["message"]?["data"])
            let got = await produce(type, expected, reply: item["appReply"])
            if let count = item["dataCount"]?.numberValue {
                assertSubset(got?["data"], of: item["appReply"]?["data"], count: count, title(item))
                XCTAssertEqual(got?["callbackId"], expected["callbackId"])
                XCTAssertEqual(got?["status"], expected["status"])
            } else {
                XCTAssertEqual(got, expected, title(item))
            }
        }
        XCTAssertEqual(skipped, Self.onlyForThePage)
    }

    /// Leads a real session to send the message the case describes.
    private func produce(_ type: String, _ expected: JSONValue, reply: JSONValue?) async -> JSONValue? {
        let presenter = FlowPresenter()
        presenter.callbackTimeoutMs = 100
        presenter.permission = expected["status"]?.stringValue ?? ""
        var events = PaywallFlow.events()
        let status = reply?["status"]?.stringValue ?? expected["status"]?.stringValue
        let data = (reply?["data"] ?? expected["data"])?.objectValue ?? [:]
        if type == "callbackResult", status != "unhandled" {
            events.onCustomCallback = { _ in
                guard let answer = status.flatMap(PlacementCallbackReply.Status.init(rawValue:)) else {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    return PlacementCallbackReply(.success)
                }
                return PlacementCallbackReply(answer, data: data.mapValues(\.foundation))
            }
        }
        var context = expected.objectValue ?? [:]
        context["capabilities"] = nil
        let show = presenter.begin(PaywallFlow.request(context: .object(type == "context" ? context : [:])), events)
        let result = Task { await show.session.run() }
        await show.render()

        switch type {
        case "context":
            break
        case "purchaseState":
            show.web("purchase", ["productId": .string(FlowPresenter.productId), "closeOnSuccess": .bool(false)])
            await eventually { presenter.store.isAsked }
            if let outcome = expected["outcome"]?.stringValue {
                guard let answer = PaywallPurchaseStatus(rawValue: outcome) else {
                    XCTFail("unknown outcome \(outcome)")
                    break
                }
                presenter.store.answer(answer)
                await eventually { show.received(type).count == 2 }
            }
        case "callbackResult":
            show.web("custom-callback", ["callbackId": expected["callbackId"] ?? .null, "name": .string("validate_coupon")])
        case "permissionResult":
            show.web("request-permission", ["permission": expected["permission"] ?? .null])
        default:
            XCTFail("unknown message \(type)")
        }
        await eventually { !show.received(type).isEmpty }
        let got = show.received(type).last
        presenter.store.release()
        show.session.finish(.programmatic)
        _ = await result.value
        return got
    }

    /// `web` and `store` steps, the same in both files.
    private func play(_ step: JSONValue, _ show: FlowShow, _ presenter: FlowPresenter, _ name: String) async {
        let store = presenter.store
        if let type = step["web"]?.stringValue {
            switch type {
            case "purchase":
                show.web(type, [
                    "productId": .string(FlowPresenter.productId), "closeOnSuccess": step["closeOnSuccess"] ?? .null,
                ])
                await eventually({ store.isAsked }, name)
            case "restore":
                show.web(type)
                await eventually({ store.isAsked }, name)
            case "close", "ready": show.web(type)
            case "page-view": show.web(type, step["payload"]?.objectValue ?? [:])
            // iOS has no back button; the escape gesture of VoiceOver plays the same part.
            case "back": show.session.dismissSurvey()
            default: XCTFail("\(name): unknown web step \(type)")
            }
        } else if let answer = step["store"]?.stringValue {
            if answer == "approved" {
                XCTAssertNotNil(store.approve, name)
                store.approve?("pro.month")
            } else if answer == "restored" {
                store.answerRestore(true)
            } else if let status = PaywallPurchaseStatus(rawValue: answer) {
                store.answer(status)
            } else {
                XCTFail("\(name): unknown store step \(answer)")
            }
        } else {
            XCTFail("\(name): unknown step \(step)")
        }
        await PaywallFlow.settle()
    }

    private func outcome(_ value: String) -> CloseOutcome? {
        switch value {
        case "purchased": return .purchased
        case "restored": return .restored
        case "declined": return .declined
        case "programmatic", "replaced": return .programmatic
        default: return nil
        }
    }

    func testExchanges() async throws {
        for item in try cases("bridge", "exchanges") {
            let name = title(item)
            let presenter = FlowPresenter()
            let offer = OfferGate()
            var events = PaywallFlow.events()
            if item["offerCampaign"]?.boolValue == true {
                events.pendingSwap = { Task { await offer.wait() } }
            }
            let show = presenter.begin(PaywallFlow.request(), events)
            let result = Task { await show.session.run() }
            await show.render()
            for step in try XCTUnwrap(item["steps"]?.arrayValue) {
                guard let answer = step["offer"]?.stringValue else {
                    await play(step, show, presenter, name)
                    continue
                }
                XCTAssertTrue(["shown", "nothing"].contains(answer), name)
                XCTAssertNotNil(offer.continuation, name)
                offer.answer(answer == "shown")
                if answer == "shown" { show.session.finish(.programmatic) }
                await PaywallFlow.settle()
            }

            let sent = show.received("purchaseState").map { state -> JSONValue in
                var fields = state.objectValue ?? [:]
                let product = fields.removeValue(forKey: "productId")
                if fields["outcome"] != nil { XCTAssertEqual(product, .string(FlowPresenter.productId), name) }
                return .object(fields)
            }
            XCTAssertEqual(sent, item["nativeSends"]?.arrayValue, name)
            let closesAs = item["closesAs"]?.stringValue
            XCTAssertEqual(show.session.left, closesAs != nil, name)
            presenter.store.release()
            offer.answer(false)
            show.session.finish(.programmatic)
            let got = await result.value
            if let closesAs { XCTAssertEqual(got, try XCTUnwrap(outcome(closesAs), name), name) }
        }
    }

    func testPageViewTiming() async throws {
        for item in try cases("bridge", "pageViewTiming") {
            let name = title(item)
            let presenter = FlowPresenter()
            let show = presenter.begin(PaywallFlow.request(), PaywallFlow.events())
            let result = Task { await show.session.run() }
            for step in try XCTUnwrap(item["steps"]?.arrayValue) {
                if let call = step["app"]?.stringValue {
                    XCTAssertEqual(call, "reload", name)
                    show.session.crashed()
                    continue
                }
                let sent = show.received("paywall").count
                let isFirstReady = step["web"] == .string("ready") && !presenter.tracked.contains { $0.name == "paywall" }
                await play(step, show, presenter, name)
                // The data goes out on the first `ready`, once the products are loaded.
                if isFirstReady, presenter.tracked.isEmpty { await eventually({ show.received("paywall").count > sent }, name) }
            }
            let got = presenter.tracked.map { event -> JSONValue in
                if event.name == "paywall" { return .object(["event": JSONValue(any: event.properties["type"]?.value)]) }
                var fields: [String: JSONValue] = ["event": .string(event.name)]
                for key in ["pageId", "pageName", "index"] { fields[key] = JSONValue(any: event.properties[key]?.value) }
                return .object(fields)
            }
            XCTAssertEqual(got, item["tracked"]?.arrayValue, name)
            show.session.finish(.programmatic)
            _ = await result.value
        }
    }

    // MARK: - surveys.json

    private func json(_ survey: Survey) -> JSONValue {
        .object([
            "id": .string(survey.id),
            "showOn": .string(survey.showOn.rawValue),
            "title": .string(survey.title),
            "message": survey.message.map { .string($0) } ?? .null,
            "options": .array(survey.options.map { .object(["id": .string($0.id), "title": .string($0.title)]) }),
            "allowOther": .bool(survey.allowOther),
            "showClose": .bool(survey.showClose),
            "percentage": .number(survey.percentage),
        ])
    }

    private func surveyJSON(
        _ showOn: String, id: String? = nil, percentage: Double = 100, showClose: Bool = true
    ) -> JSONValue {
        .object([
            "id": .string(id ?? "s-\(showOn)"), "showOn": .string(showOn), "title": .string("?"),
            "options": .array(["o1", "o2"].map { .object(["id": .string($0), "title": .string($0)]) }),
            "allowOther": .bool(true), "showClose": .bool(showClose), "percentage": .number(percentage),
        ])
    }

    func testSurveyParse() throws {
        for item in try cases("surveys", "parse") {
            XCTAssertEqual(Survey.parse(item["input"]).map { json($0) }, item["expected"]?.arrayValue, title(item))
        }
    }

    func testSurveyDraw() throws {
        for item in try cases("surveys", "draw") {
            let distinctId = try XCTUnwrap(item["distinctId"]?.stringValue)
            let bucket = Murmur3.bucket(distinctId: distinctId, key: try XCTUnwrap(item["key"]?.stringValue))
            XCTAssertEqual(Double(bucket), item["bucket"]?.numberValue, title(item))
            let survey = surveyJSON(
                "close", id: item["surveyId"]?.stringValue, percentage: try XCTUnwrap(item["percentage"]?.numberValue)
            )
            let parsed = try XCTUnwrap(Survey.parse(.array([survey])).first)
            XCTAssertEqual(parsed.isDrawn(for: distinctId), item["shown"]?.boolValue, title(item))
        }
    }

    func testSurveyCustomText() throws {
        for item in try cases("surveys", "customText") {
            let input = try XCTUnwrap(item["input"])
            let units: [UInt16]
            if let list = input["utf16"]?.arrayValue {
                units = list.compactMap { $0.numberValue.map { UInt16($0) } }
                XCTAssertEqual(units.count, list.count, title(item))
            } else {
                units = Array(try XCTUnwrap(input.stringValue).utf16)
            }
            XCTAssertEqual(Survey.cleanCustomText(units), item["expected"]?.stringValue ?? "", title(item))
        }
    }

    func testSurveyEvents() async throws {
        for item in try cases("surveys", "events") {
            let name = title(item)
            let showOn = try XCTUnwrap(item["showOn"]?.stringValue)
            func id(_ key: String) -> String { item["tracking"]?[key]?.stringValue ?? "" }
            let presenter = FlowPresenter()
            var events = PaywallFlow.events()
            events.claimSurvey = { _ in true }
            let request = PaywallFlow.request(
                paywallId: try XCTUnwrap(item["paywallId"]?.stringValue),
                surveys: Survey.parse(.array([surveyJSON(showOn, id: item["surveyId"]?.stringValue)])),
                tracking: .init(
                    placement: "p", campaignId: id("campaignId"), audienceId: id("audienceId"), epoch: 1,
                    variantId: id("variantId")
                )
            )
            let show = presenter.begin(request, events)
            let result = Task { await show.session.run() }
            await show.render()
            show.session.finish(showOn == "close" ? .declined : .purchased)
            XCTAssertEqual(show.session.survey?.showOn.rawValue, showOn, name)

            show.session.answerSurvey(
                try XCTUnwrap(item["optionId"]?.stringValue), customText: item["text"]?.stringValue ?? ""
            )

            let sent = presenter.tracked.filter { $0.name == "$survey_response" }.map { event in
                JSONValue.object(event.properties.mapValues { JSONValue(any: $0.value) })
            }
            XCTAssertEqual(sent.first ?? .null, item["properties"], name)
            XCTAssertEqual(show.session.left, !sent.isEmpty, "\(name): stays while there is no valid answer")
            show.session.finish(.programmatic)
            _ = await result.value
        }
    }

    func testSurveyMoments() async throws {
        for item in try cases("surveys", "moments") {
            let name = title(item)
            let steps = try XCTUnwrap(item["steps"]?.arrayValue)
            let presenter = FlowPresenter()
            if steps.contains(where: { $0["waitMs"] != nil }) { presenter.closeTimeoutMs = 100 }
            let showClose = item["showClose"]?.boolValue ?? true
            let surveys: JSONValue = .array([
                surveyJSON("close", showClose: showClose), surveyJSON("purchase", showClose: showClose),
            ])
            PaywallFlow.serve(config: PaywallFlow.config(
                [("home", "pw1"), ("paywall_decline", "pw2")], surveys: surveys
            ))
            var user = "user-1"
            let engine = PaywallFlow.engine(presenter, distinctId: { user })
            var dismissals: [PlacementDismissResult] = []
            let finished = engine.register(PlacementCall(
                placement: "home", handler: PlacementHandler(onDismiss: { dismissals.append($0) })
            ))
            await eventually({ presenter.shows.count == 1 }, name)
            let show = try XCTUnwrap(presenter.shows.first, name)
            if item["paywallAppears"]?.boolValue ?? true { await show.render() }

            for step in steps {
                if let wait = step["waitMs"]?.numberValue {
                    XCTAssertEqual(wait, 15_000, "\(name): only the wait for the store is known")
                    await PaywallFlow.settle(300)
                } else if let call = step["app"]?.stringValue {
                    switch call {
                    case "dismiss": engine.dismiss()
                    case "reset":
                        user = "user-2"
                        await engine.clear()
                    default: XCTFail("\(name): unknown app step \(call)")
                    }
                    await PaywallFlow.settle()
                } else {
                    await play(step, show, presenter, name)
                }
            }

            XCTAssertEqual(show.session.survey?.showOn.rawValue, item["survey"]?.stringValue, name)
            if show.session.survey != nil {
                XCTAssertEqual(presenter.shows.count, 1, "\(name): the offer waits for the survey")
                show.session.answerSurvey("o1")
            }
            guard let closesAs = item["closesAs"]?.stringValue else {
                XCTAssertFalse(show.session.left, name)
                engine.dismiss()
                await finished.value
                XCTAssertEqual(presenter.shows.count, 1, name)
                engine.stop()
                continue
            }
            XCTAssertTrue(show.session.left, name)
            if item["exitOffer"]?.boolValue == true {
                await eventually({ presenter.shows.count == 2 }, name)
                XCTAssertEqual(presenter.shows.last?.request.paywallId, "pw2", name)
                engine.dismiss()
            }
            await finished.value
            XCTAssertEqual(presenter.shows.count, item["exitOffer"]?.boolValue == true ? 2 : 1, name)
            // `register` calls every close without a sale "declined".
            let expected = PlacementDismissResult(rawValue: closesAs) ?? .declined
            XCTAssertEqual(dismissals, [expected], name)
            let reasons = presenter.tracked.filter { $0.name == "paywall" }.compactMap { $0.properties["reason"]?.value as? String }
            if item["paywallAppears"]?.boolValue ?? true {
                XCTAssertEqual(reasons.first, expected == .declined ? "dismissed" : closesAs, name)
                let declined = presenter.tracked.contains { $0.name == "$paywall_decline" }
                XCTAssertEqual(declined, closesAs == "declined", "\(name): decline event")
            }
            presenter.store.release()
            engine.stop()
        }
    }
}
