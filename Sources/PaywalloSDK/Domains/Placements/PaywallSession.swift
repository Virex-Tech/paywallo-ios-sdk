import Foundation

/// One presentation started by `register`, including the eventual exit offer (which does
/// not chain).
@MainActor
final class PaywallSession {
    private struct Shown {
        var outcome: CloseOutcome
        let gated: Bool
        var appeared = false
        var isTest = false
    }

    /// Offers opened by the SDK itself: they belong to who saw the paywall, not to who came next.
    private static let automaticOffers: Set<String> = ["paywall_decline", "transaction_abandon", "transaction_fail"]

    private unowned let engine: PlacementEngine
    private let runtime: PlacementRuntime
    private let presenter: PlacementPresenting
    private let snapshot: PlacementSnapshot
    private let match: PlacementMatch
    private let placement: String
    private let handler: PlacementHandler?
    private let feature: (() -> Void)?

    private var replacement: Task<Shown?, Never>?
    /// The replacement took the open paywall off the screen: its result is the one awaited.
    private var swapping = false
    /// Changes when the user goes back to buying, which drops a replacement still loading.
    private var replacementRound = 0
    /// The running replacement is the offer of a cancelled or failed purchase.
    private var purchaseSwap = false
    /// It may have been paid without the store saying so: no exit offer over it.
    private var mayHavePaid = false
    /// Paid with the paywall open: the result is `purchased`, whatever comes next.
    private var paid = false
    private var closed = false
    private var cancelled = false
    private var presented = false
    /// Opened by `cancel()` to stop waiting for content.
    private var loading: DeadlineGate?

    init(
        engine: PlacementEngine,
        runtime: PlacementRuntime,
        presenter: PlacementPresenting,
        snapshot: PlacementSnapshot,
        match: PlacementMatch,
        call: PlacementCall
    ) {
        self.engine = engine
        self.runtime = runtime
        self.presenter = presenter
        self.snapshot = snapshot
        self.match = match
        self.placement = call.placement
        self.handler = call.handler
        self.feature = call.feature
    }

    /// Returns what is left to do after the paywall (callbacks and feature).
    func run() async -> @MainActor () async -> Void {
        let first = await show(snapshot, match, placement, primary: true)
        closed = true
        var final = first
        // A replacement still loading is not waited for.
        if swapping, let replaced = await replacement?.value {
            final = replaced
        } else if first.appeared, first.outcome == .declined, !cancelled, !mayHavePaid {
            // `$paywall_decline` itself comes from the presenter.
            final = await showAutomatic("paywall_decline", [:], stillWanted: { !self.cancelled }) ?? first
        }
        if paid { final.outcome = .purchased }
        let shown = final
        return { await self.conclude(shown) }
    }

    /// `dismissPaywall()`: closes by the closing rule, without any exit offer.
    func cancel() {
        closed = true
        cancelled = true
        if let loading {
            Task { await loading.fire() }
        }
    }

    /// Offer that replaces the open paywall (abandoned/failed purchase, custom placement).
    func replace(_ placement: String, _ params: [String: JSONValue], afterPurchase: Bool = false) {
        guard !closed, replacement == nil else { return }
        purchaseSwap = afterPurchase && runtime.config.document?.campaigns(for: placement).isEmpty == false
        let round = replacementRound
        replacement = Task { [weak self] () -> Shown? in
            guard let self else { return nil }
            let shown = await self.showAutomatic(placement, params, stillWanted: {
                !self.closed && round == self.replacementRound
            })
            // Nothing to show: a later trigger may still try.
            if shown == nil, round == self.replacementRound { self.replacement = nil }
            return shown
        }
    }

    private func dropLoadingReplacement() {
        guard !swapping else { return }
        replacementRound += 1
        replacement = nil
    }

    private func isOfferForGoneUser(_ placement: String) -> Bool {
        Self.automaticOffers.contains(placement) && userChanged(since: snapshot.distinctId)
    }

    private func userChanged(since distinctId: String) -> Bool {
        runtime.dependencies.distinctId() != distinctId || runtime.store.generation != snapshot.generation
    }

    /// What the user gave up on: without it an exit campaign applies to every paywall.
    private var offerOrigin: [String: JSONValue] {
        [
            "paywall_id": match.variant.paywallId.map(JSONValue.string) ?? .null,
            "presented_by_event_name": .string(placement),
        ]
    }

    /// `nil` when the offer did not get on screen: what counts is the last paywall seen.
    private func showAutomatic(
        _ placement: String, _ params: [String: JSONValue], stillWanted: () -> Bool
    ) async -> Shown? {
        guard let config = runtime.config.document, !isOfferForGoneUser(placement) else { return nil }
        let campaigns = config.campaigns(for: placement)
        let given = Self.automaticOffers.contains(placement) ? params.merging(offerOrigin) { $1 } : params
        let snapshot = await engine.takeSnapshot(
            config, placement: placement, params: given, needsSubscription: !campaigns.isEmpty
        )
        // The generation of the original `register`: after a `reset()` nothing is written.
        let current = self.snapshot.generation == runtime.store.generation
        if current { runtime.store.recordOccurrence(placement, at: snapshot.context.now) }
        if campaigns.isEmpty { return nil }
        guard let match = PlacementDecision.match(campaigns, snapshot, runtime.store) else {
            engine.trackTrigger(placement, result: "skipped", reason: "no_audience_match")
            return nil
        }
        guard stillWanted() else { return nil }
        if current { engine.recordAssignment(snapshot.distinctId, match) }
        engine.trackTrigger(placement, result: match.variant.isHoldout ? "holdout" : "paywall", match: match)
        if match.variant.isHoldout {
            if current { runtime.store.recordHit(match.audience.id, at: runtime.dependencies.now()) }
            return nil
        }
        // The content comes first: the open paywall only leaves for an offer that is ready.
        guard var request = await engine.buildRequest(snapshot, match, placement: placement),
              stillWanted(), !isOfferForGoneUser(placement) else { return nil }
        if case .string(let productId)? = params["productId"] { request.awaitedProductId = productId }
        if !closed {
            // The user went back to buying: nothing covers that.
            if presenter.isBusy { return nil }
            swapping = true
            presenter.dismiss()
        }
        await waitUntilFree()
        guard !cancelled, !isOfferForGoneUser(placement) else { return nil }
        let shown = await present(request, snapshot, match, primary: false)
        // A late charge may close the offer before it shows: that is still a purchase.
        return shown.appeared || shown.outcome == .purchased ? shown : nil
    }

    private func show(
        _ snapshot: PlacementSnapshot, _ match: PlacementMatch, _ placement: String, primary: Bool
    ) async -> Shown {
        let gated = isGated(snapshot, match)
        let gate = DeadlineGate()
        let box = DeadlineBox<PresentRequest>()
        loading = gate
        if cancelled { await gate.fire() }
        let engine = engine
        Task {
            box.value = await engine.buildRequest(snapshot, match, placement: placement)
            await gate.fire()
        }
        await gate.wait()
        loading = nil
        // The editor's preview gives way to the app's paywall.
        if box.value != nil, !cancelled, presenter.isPreviewing { await presenter.closePreview() }
        if cancelled { return Shown(outcome: .programmatic, gated: gated) }
        guard let request = box.value else { return Shown(outcome: .loadFailed, gated: gated) }
        return await present(request, snapshot, match, primary: primary)
    }

    /// A paywall missing from the config counts as gated: its failure must not unlock the feature.
    private func isGated(_ snapshot: PlacementSnapshot, _ match: PlacementMatch) -> Bool {
        snapshot.config.paywall(match.variant.paywallId)?.isGated ?? true
    }

    private func present(
        _ request: PresentRequest, _ snapshot: PlacementSnapshot, _ match: PlacementMatch, primary: Bool
    ) async -> Shown {
        let visible = Flag()
        let isTest = Flag()
        isTest.value = request.isTest
        let events = events(match, snapshot.distinctId, visible: visible, isTest: isTest, primary: primary)
        let outcome = await presenter.present(request, events: events)
        return Shown(
            outcome: outcome, gated: isGated(snapshot, match), appeared: visible.value, isTest: isTest.value
        )
    }

    private func waitUntilFree() async {
        for _ in 0..<40 where presenter.isPresenting {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func events(
        _ match: PlacementMatch, _ distinctId: String, visible: Flag, isTest: Flag, primary: Bool
    ) -> PresentEvents {
        // The one of the original `register`, for the offers too.
        let generation = snapshot.generation
        var events = PresentEvents(
            onVisible: { [self] in
                guard !visible.value else { return }
                visible.value = true
                let now = runtime.dependencies.now()
                if generation == runtime.store.generation {
                    runtime.store.recordHit(match.audience.id, at: now)
                    runtime.store.recordView(at: now)
                }
                guard !presented else { return }
                presented = true
                handler?.onPresent?()
            },
            onCustomAction: { [self] name in handler?.onCustomAction?(name) },
            onCustomPlacement: { [weak self] name, params in
                if primary { self?.replace(name, params) }
            },
            onUserAttributes: { [runtime] attributes in
                guard generation == runtime.store.generation else { return }
                var primitives: [String: AnyCodable] = [:]
                for (key, value) in attributes where value.arrayValue == nil && value.objectValue == nil {
                    primitives[key] = AnyCodable(value.foundation)
                }
                Task { await runtime.dependencies.updateProperties(primitives) }
            },
            onPurchaseProblem: { [weak self] trigger, productId in
                if primary { self?.replace(trigger, ["productId": .string(productId)], afterPurchase: true) }
            }
        )
        events.onCustomCallback = handler?.onCustomCallback
        events.claimSurvey = { [runtime] survey in
            let key = "\(distinctId)|\(survey.id)|\(match.variant.paywallId ?? "")"
            return survey.isDrawn(for: distinctId) && runtime.store.claimSurvey(key, generation: generation)
        }
        events.surveyOwnerChanged = { [weak self] in self?.userChanged(since: distinctId) ?? true }
        events.onTestMode = { isTest.value = true }
        events.onPurchased = { [weak self, runtime] in
            if let self {
                self.paid = true
                // Who just paid does not get the offer of who gave up.
                if self.purchaseSwap { self.dropLoadingReplacement() }
            }
            // A simulated purchase has nothing to refresh on the server.
            if isTest.value { return }
            // The status changes now, not when the paywall closes.
            Task { await runtime.dependencies.purchaseCompleted() }
        }
        guard primary else { return events }
        events.onStoreStart = { [weak self] in self?.dropLoadingReplacement() }
        events.pendingSwap = { [weak self] in
            guard let self, self.purchaseSwap, let replacement = self.replacement else { return nil }
            return Task { await replacement.value != nil }
        }
        events.onFinish = { [weak self] mayHavePaid in
            self?.closed = true
            if mayHavePaid { self?.mayHavePaid = true }
        }
        return events
    }

    /// The table of CONTRATO §4.
    private func conclude(_ shown: Shown) async {
        if shown.outcome == .loadFailed {
            handler?.onError?(PlacementError(code: PlacementErrorCode.loadFailed))
            // Declining the offer would give the feature: our failure must not block it.
            if !shown.gated { feature?() }
            return
        }
        let paid = shown.outcome == .purchased || shown.outcome == .restored
        // Refreshing the status goes to the network: what was paid for does not wait for it.
        if paid, !shown.isTest {
            let completed = runtime.dependencies.purchaseCompleted
            Task { await completed() }
        }
        switch shown.outcome {
        case .purchased: handler?.onDismiss?(.purchased)
        case .restored: handler?.onDismiss?(.restored)
        default: handler?.onDismiss?(.declined)
        }
        if !paid, shown.gated {
            guard await engine.subscription(snapshot.config).status == .active else { return }
        }
        feature?()
    }
}

@MainActor
private final class Flag {
    var value = false
}
