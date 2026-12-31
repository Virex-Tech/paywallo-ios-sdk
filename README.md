# Paywallo iOS SDK

SDK oficial da **[Paywallo](https://paywallo.com.br)** para apps iOS/macOS em Swift — paywalls, assinaturas, analytics e atribuição.

[![SwiftPM](https://img.shields.io/badge/SwiftPM-compatible-brightgreen.svg)](https://swift.org/package-manager)
[![Platform](https://img.shields.io/badge/platform-iOS%2016%2B%20%7C%20macOS%2012%2B-blue.svg)](#requisitos)
[![License](https://img.shields.io/badge/license-MIT-lightgrey.svg)](LICENSE)

## Requisitos

- iOS 16+ / macOS 12+
- Swift 5.9+

## Instalação (Swift Package Manager)

No `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Virex-Tech/paywallo-ios-sdk.git", from: "2.12.0")
]
```

Ou no Xcode: **File → Add Package Dependencies…** e cole a URL do repositório.

```swift
import PaywalloSDK
```

## Recursos

- **Paywalls & campanhas** — apresentação, preload e placements
- **Assinaturas & IAP** — compra verificada pelo StoreKit 2 (sem validação no servidor), restore, status
- **Analytics** — 7 famílias de eventos canônicas; evento posta direto, com retry durável só para os críticos
- **Atribuição** — deferred match com retry, SKAdNetwork, bridges Meta/Superwall
- **Identidade** — identify, install tracking com classificação, LGPD/GDPR erase
- **Onboarding**, **sessão/lifecycle** e **push notifications (APNs)**

## Paywalls v2 (placements)

```swift
Paywallo.shared.register(placement: "onboarding_end", feature: { startPremiumFlow() })
```

O SDK decide no aparelho qual paywall mostrar. `getPresentationResult`, `preloadPlacements`
e `dismissPaywall` completam a API. Os paywalls das campanhas ativas são pré-carregados ao
iniciar; `preloadPlacements` adianta os placements que você escolher. As campanhas de
paywalls v1 não têm mais preload automático: peça com `autoPreloadCampaign`.

Um callback do paywall (validar um cupom, por exemplo) chega em `onCustomCallback`, e a
página espera a resposta por até 10 s:

```swift
let handler = PlacementHandler(onCustomCallback: { request in
    let isValid = await validateCoupon(request.variables["coupon"] as? String)
    return PlacementCallbackReply(isValid ? .success : .failure)
})
Paywallo.shared.register(placement: "onboarding_end", handler: handler)
```

Para a prévia do editor por QR abrir no app, repasse toda URL recebida, inclusive a que abre
o app do zero: `await Paywallo.shared.handleDeepLink(url)`.

No modo de teste do painel, a compra do testador é simulada nos paywalls v2 e na compra direta pelo
`IAPService`. O acesso simulado some ao reabrir o app do zero, e o paywall volta a aparecer.
`restorePurchases()` e `IAPService.restore` devolvem só as compras simuladas, sem ir à loja. Quem
acaba de virar testador é reconhecido na próxima abertura do app.

## Compras

A transação verificada pelo StoreKit 2 é a prova da venda: não há validação no servidor. A
transação só é finalizada depois que o evento está gravado em disco (até 200 pendentes; além
disso ela fica aberta e a App Store a reentrega). Ask to Buy devolve
`PurchaseResult(pending: true)`, sem `error`.

Consumível pago que não chegou ao app (tela fechada antes da resposta da loja, por exemplo) é
entregue uma vez no próximo toque no mesmo produto, seja quem for o usuário, sem nova cobrança e
com `receipt` vazio. Tocar em comprar o que o usuário já tem (assinatura ativa ou produto
vitalício) devolve `success: true` e `restored: true`: libere o acesso; não houve venda nova.

`hasActiveSubscription()` vale o "sim" do servidor ou uma compra ativa na App Store do aparelho.
Assim quem assinou por RevenueCat ou Superwall não perde o acesso ao migrar. Compra única só conta
se o produto estiver cadastrado no painel. A loja só é consultada
se o servidor não disser "sim", por até 2 s. `getSubscription()` e `getSubscriptionStatus()` trazem
só os detalhes do servidor.

A URL padrão da API é `https://serverjs.paywallo.com.br`.

## App Tracking Transparency

**O SDK não exibe o prompt do ATT.** O momento do prompt decide a taxa de opt-in, e só o
app sabe a hora certa — peça você mesmo, antes de montar o SDK:

```swift
import AppTrackingTransparency

await ATTrackingManager.requestTrackingAuthorization()
try await Paywallo.initialize(PaywalloInitConfig(appKey: "pk_..."))
```

O SDK apenas **lê** o status já resolvido. Se o usuário responder depois, o IDFA é
recoletado no próximo foreground e enviado ao servidor automaticamente.

## Superwall — audiences por origem de anúncio

Se você usa audiences do Superwall segmentadas por origem de anúncio, chame
`syncSuperwallAttributes` **imediatamente antes de cada `register()`**:

```swift
await Paywallo.syncSuperwallAttributes(timeoutMs: 1500)
Superwall.shared.register(placement: "campaign_trigger")
```

O Superwall avalia as audiences on-device dentro do `register()`, e a variante escolhida
ali gruda no usuário até o assignment ser resetado — atributo que chega depois não
reclassifica ninguém. Como a atribuição do Paywallo resolve segundos após o primeiro open
(deferred match), pular essa chamada deixa quem veio de anúncio avaliado como orgânico em
definitivo.

Retorna `.synced`, `.timeout` ou `.skipped` — dá para logar quando o sync não chegou a
tempo. Ignorar o retorno continua válido.

## SKAdNetwork

Ligado por padrão. Passe `skan: false` se **outro SDK do mesmo app já for dono do
conversion value** — são dois escritores num valor único e monotônico por app, e eles se
corrompem mutuamente.

## Integrações opcionais

O SDK detecta em runtime (via `canImport`) e integra automaticamente quando presentes:

- `FBSDKCoreKit` (Meta)
- `SuperwallKit`

Nenhuma é dependência obrigatória — o SDK funciona sem elas.

## Versão

Esta distribuição está na versão **2.12.0**, da linha 2.12 do SDK Paywallo; o número de correção pode diferir do usado em Android (Kotlin), Flutter e React Native. A 2.9.1 conserta só o lado iOS, que passou a preencher no `identify` o `external_user_id` que as outras plataformas já enviavam.

Histórico de mudanças em [CHANGELOG.md](CHANGELOG.md).

## Licença

[MIT](LICENSE)
