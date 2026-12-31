# Changelog

Todas as mudanças relevantes deste projeto são documentadas aqui.

O formato segue [Keep a Changelog](https://keepachangelog.com/en/1.0.0/) e o versionamento
segue [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Esta distribuição acompanha o SDK Paywallo para React Native — os números de versão são
compartilhados entre as plataformas. Itens exclusivos de Android (Play Install Referrer,
GAID, Android ID) não têm equivalente aqui e foram omitidos.

## [2.12.0] - Não lançado

### Precisa agir?

**Talvez, em quatro pontos.**

1. **Fim do preload automático.** O `initialize` não busca mais a campanha principal nem
   todas as ativas. Quem depende disso passa `autoPreloadCampaign` ou chama
   `preloadCampaign`/`preloadPlacements`.
2. **URL padrão da API** passou a ser `https://serverjs.paywallo.com.br`.
3. **Fim da validação de compra no servidor.** A transação verificada pelo StoreKit 2 vira o
   evento `transaction`; validações antigas presas na fila são convertidas na abertura, quando a
   loja confirma a transação.
4. **Compra pendente** (Ask to Buy) devolve `success: false`, `pending: true` e `error: nil`.

### Adicionado

- Paywalls v2: `register`, `getPresentationResult` (`PaywalloPresentationResult`),
  `preloadPlacements` e `dismissPaywall`.
- Paywalls v2, funções do editor: compra que mantém o paywall aberto, resultado da compra e
  capacidades do SDK para a página, `onCustomCallback` no `PlacementHandler` (resposta em até
  10 s), respostas de formulário (`$paywall_form_response`) e link dentro do app.
- Paywalls v2: pesquisas ao fechar ou depois de comprar (`$survey_response`), antes da oferta
  de saída. `reset()` tira da tela a pesquisa aberta.
- Paywalls v2, filtros novos de audiência: `ipCountry`, `storefrontCountry`, `localHour`,
  `localWeekday`, `localDate`, `minutesSinceInstall`, `minutesSinceLastPaywallView`, `deviceType`,
  `connectionType`, `isLowPowerMode`, `appBuild` e `subscriptionState` em `device`; origem, mídia,
  termo, conteúdo, canal e tipo do código de clique em `user.acquisition_*`. Os ids de campanha,
  conjunto e anúncio vêm de qualquer rede, e não só do TikTok.
- Paywalls v2, modo de teste: para o testador marcado no painel, a compra e a restauração são
  simuladas numa folha do SDK, sem loja, cobrança nem evento de venda, também na compra direta pelo
  `IAPService`. O acesso simulado aparece em `hasActiveSubscription` e `getSubscription`, só no
  aparelho, e some ao reabrir o app do zero ou no prazo do painel.
- Paywalls v2, aviso de fim do teste grátis: uma notificação local por assinatura, configurada no
  editor. A permissão só é pedida com o paywall já fechado e se o app ainda não perguntou.
- Prévia do editor por QR: o app repassa a URL a `handleDeepLink`. Ela não gera evento, não
  chama a loja para comprar e não dispara `deepLink_open`.
- `PurchaseResult.restored`: `purchase()` devolve `success: true` e `restored: true` quando o
  comprador já tinha o produto. Libere o acesso; não houve venda nova.
- `price_source: "store"` no evento `transaction` quando o valor e a moeda vêm da própria
  transação do StoreKit.

### Corrigido

- Evento logo antes de `reset()` saía no nome do usuário seguinte. Agora fica com quem o gerou.
  Com `deleteUserData()`, o que ainda não saiu de quem apagou os dados é descartado.
- Quem deixou a assinatura vencer consegue assinar de novo. Com uma renovação antiga ainda
  aberta, a App Store a devolvia no lugar da compra: o acesso era liberado sem cobrança. Agora
  o SDK registra e finaliza essa renovação vencida, de quem quer que seja, e abre a folha. Quem
  ainda tem direito, como no prazo extra de cobrança, continua entrando como restaurado.
- Renovação que vencia com o app fechado saía como `canceled` e não contava como receita. Agora
  sai como `renewed`, com a data e o valor dela.
- `restorePurchases()` só perguntava ao servidor: quem reinstalava o app e já assinava recebia
  `success: false`. Agora valem também as compras ativas na App Store.
- Paywalls v2: o aquecimento do renderizador para quando um paywall abre; numa rede lenta os dois
  disputavam o download e o paywall podia fechar sem aparecer.
- A medição da rede volta depois de `fullReset()` seguido de um novo `initialize()`.
- Transação só é finalizada com o evento gravado em disco; o evento de transação não é
  descartado por erro 4xx/5xx nem expulso da fila.
- Compra pendente não é esquecida por um novo toque cancelado; a venda vai para o usuário
  que iniciou a compra, e renovações levam valor e moeda.
- O SDK só finaliza na loja a transação que ele iniciou; as demais são registradas uma vez
  e continuam abertas para o app. Acesso recebido por família, organização ou grupo vale
  para o acesso, mas não é registrado como venda.
- Venda sem valor ou moeda não é enviada nem finalizada: fica para uma nova tentativa.
- `clearOfflineQueue()` não apaga mais eventos de venda (`deleteUserData()` apaga), e o
  reenvio usa a `appKey` atual.
- Paywalls v2: paywall sem produto da Apple abre; oferta de saída só depois de um paywall
  que apareceu e não terminou em compra ou restauração, sem atrasar o fechamento; após
  `reset()` nada é gravado no usuário novo, e ele não recebe a oferta do anterior.
- Paywalls v2: a loja que não responde não prende o usuário (busca do produto com prazo de
  10 s; o fechamento espera a compra ou restauração por até 15 s).
- Uma resposta "sem assinatura" do servidor não é guardada em cache por 10 minutos após uma
  venda, e um status de assinatura desconhecido não derruba mais a resposta.
- A página do paywall v2 calcula o preço por período; o SDK não o envia mais a ela.
- Paywalls v2: assinatura que o servidor confirma como ativa já depois do vencimento
  (carência, renovação a caminho) vale por 1 h; confirmada antes, deixa de valer no
  vencimento, e o SDK pergunta de novo antes de decidir.
- Paywalls v2: variante de um tipo que esta versão não conhece não é exibida nem
  pré-carregada.
- A folha de compra é ancorada na tela (`purchase(confirmIn:)` a partir do iOS 17); sem
  âncora a compra pode ficar pendente para sempre no iOS 27.
- Renovação não é mais atribuída à compra em aberto, e cada compra responde a uma única
  transação.
- Tocar em comprar já tendo o produto: a renovação atual ou a compra antiga que a loja devolve
  não é venda nova do paywall. A renovação é registrada como `renewed`, o paywall fecha como
  restauração (`restored`), sem pesquisa nem oferta de saída, e o acesso é liberado.
  `purchase()` devolve `success: true` e `restored: true`. Compra antiga que nunca foi
  registrada continua virando venda.
- Transação com o `appAccountToken` de alguém que não comprou neste aparelho (outro aparelho da
  mesma conta Apple, ou token definido por outro SDK) continua registrada uma vez, agora com
  `other_account: true` no evento `transaction`. Ela não responde à compra em aberto nem é
  finalizada, salvo o consumível que a loja devolve ao tocar em comprar: aberto, ele impediria a
  compra nova. Venda e renovação de quem comprou neste aparelho vão para essa pessoa.
- A renovação de assinatura que o SDK vendeu é finalizada na loja depois de registrada; antes ficava
  aberta e voltava a cada abertura do app. A de assinatura vendida pelo app ou por outro SDK
  continua aberta para quem a vendeu.
- Tocar em comprar o que a família já compartilha fecha como restauração, sem registrar venda.
- `deleteUserData()` também esquece as compras em aberto do usuário apagado.
- Consumível que a loja devolve de novo não é entregue duas vezes: o segundo `purchase()` falha,
  mesmo depois de reabrir o app.
- Consumível pago que ninguém recebeu (paywall fechado antes da resposta da loja, aprovação com o
  paywall fechado, app encerrado no meio) é entregue uma vez no próximo toque no mesmo produto,
  sem abrir a loja nem cobrar de novo, seja quem for o usuário (depois de `reset()` o id de quem
  pagou não volta). A venda continua no nome de quem comprou, e a entrega guardada não expira.
  Nesse caso `purchase()` devolve `receipt` vazio.
  Tocar em outro produto não o gasta. Vale também para a compra direta cuja `Task` foi cancelada
  com a folha aberta: ela responde `pending: true`, e o próximo `purchase()` do produto o entrega.
- Compra pendente de um usuário, aprovada depois de `reset()`, não fecha como comprado o paywall
  que outro usuário abriu nem gasta a entrega: só um toque no produto a recebe.
- A folha e o aviso da loja com a mesma transação ao mesmo tempo: uma venda só, sempre
  finalizada.
- Compra aprovada com o paywall aberto não é entregue de novo se a loja a devolver no toque
  seguinte.
- A venda é sempre de quem tocou em comprar, mesmo sem `distinctId` em `purchase()` (que agora
  usa o usuário atual, inclusive no `appAccountToken`) e mesmo que o usuário mude antes da
  resposta da loja. Um novo toque não apaga a tentativa que a loja ainda não respondeu.
- `purchase()` não abre a folha da loja se a tentativa não puder ser gravada no aparelho.
- Oferta introdutória sem preço na transação e no catálogo espera o valor, em vez de sair com o
  preço cheio.
- iOS 15 e 16: reassinatura concluída com o app fechado é reconhecida como a compra em aberto.
- `reset()` e `deleteUserData()` liberam a compra que a loja nunca respondeu. A compra em aberto
  de um usuário apagado, aprovada depois, sai com `other_account: true` também sem token, e é
  finalizada. Vale também para a folha da loja que estava aberta no `deleteUserData()`.
- O placement `session_start` dispara ao abrir o app ou depois de 30 minutos fora, não a cada
  volta. Os eventos de sessão não mudaram.
- App aberto em segundo plano (push silencioso, tarefa agendada, pré-aquecimento do iOS):
  `app_install`, `app_launch` e `session_start` esperam o app ficar ativo pela primeira vez. Se o
  processo morrer antes disso, `app_install` sai na próxima abertura, uma vez só.
- Loja que não responde: a decisão do placement espera até 2 s pelas compras do aparelho (sem
  resposta, o status fica desconhecido, nunca "sem assinatura"); restaurar e finalizar a
  transação esperam até 10 s. A venda já está gravada quando a finalização começa.
- Regras de navegação da página do paywall valem também no app compilado com Xcode 16 ou mais novo.
- Depois de `fullReset()`, `hasActiveSubscription()` não responde mais pelo usuário anterior.
- `hasActiveSubscription()` só perguntava ao servidor: quem assinou por RevenueCat ou Superwall
  perdia o acesso ao migrar. Agora vale também a compra ativa na App Store. Compra única só conta
  se o produto estiver cadastrado no painel. Vale para `requireSubscription` e `gateContent`.
  `getSubscription()` continua trazendo só os detalhes do servidor.
- Restaurar no paywall: vale qualquer assinatura ativa, ou compra única de um produto do paywall.
- Prévia: link comum da página não sai do app, e o aviso espera o app ter uma janela.
- Compra que a loja devolve como cancelada ou com erro e cobra em seguida (até 1 h) é
  registrada como do comprador, e o paywall aberto fecha como comprado.
- Depois de cancelar, a compra do mesmo produto por outro SDK, sem o token da conta, não é mais
  tomada como do paywall nem finalizada.
- Tentativa sem resposta da loja vale 24 h (compra pendente segue com 30 dias).
- O status "ativo" guardado sobrevive à reabertura do app, inclusive sem rede; um
  "sem assinatura" de uma abertura anterior não é usado como resposta. `deleteUserData()`
  descarta o status guardado.
- Validação antiga só vira venda com a transação confirmada pela loja, com o produto, o valor e
  a data dela; sem a confirmação, espera a próxima abertura. A de renovação sai como `renewed`;
  valor zero que não é teste grátis não é enviado.
- iPad com várias cenas: a folha de compra é ancorada na cena do paywall.
- Menos consultas de status na abertura, e sem corrida na troca de usuário.

## [2.11.2] - 2026-12-29

### Corrigido

- **Revisor da Apple contado como usuário de produção**: o SDK não lia o ambiente do aparelho — sem `config.environment` e com `debug` desligado, tudo saía como produção, inclusive a compra feita na revisão do app. Agora, nesse caso, sai como sandbox quando o app tem `embedded.mobileprovision` (Xcode, ad hoc, enterprise), recibo `sandboxReceipt` (TestFlight) ou o `AppTransaction` verificado pela Apple diz sandbox (revisão; só iOS 16+). No macOS nada muda. Erro, resposta não verificada ou demora acima de 1 s continuam como produção.

### Precisa agir?

**Não** — sem mudança de API. Atualize o pacote e gere um build novo. Builds de Xcode, ad hoc, enterprise e TestFlight passam a aparecer como sandbox, como no SDK React Native, e o `initialize` pode esperar até 1 s pela resposta da Apple. Quem fixa `environment` no `PaywalloInitConfig` continua enviando o valor fixado.

## [2.11.1] - 2026-12-22

### Alterado

- Só o número da versão (`sdkVersion`, enviado ao servidor); o comportamento é o mesmo da 2.11.0.

## [2.11.0] - 2026-12-21

### Adicionado

- **Apple Ads (AdServices) no install**: o SDK lê o token de atribuição do Apple Ads (`AppleAdsTokenProvider`) e o envia no install, com retry pelo `InstallTracker`. Tolera o framework ausente e espera no máximo 2 s.
- `onboardingBranch(key:value:)`: registra a resposta de uma ramificação do onboarding para o painel mostrar o abandono por caminho. `key`: letras ASCII, dígitos, `_ . -` (1–64); `value`: texto livre de 1–64 caracteres (sem controle, fora `__none__`/`__other__`/`__all__`); fora disso é ignorado com aviso (`print`, sempre). Ex.: `onboardingBranch(key: "objetivo", value: "perder peso")`.

## [2.9.1] - 2026-09-15

### Precisa agir?

**Não**, mas se o seu app chama `Paywallo.identify` passando `properties["userId"]`, o
valor agora chega ao servidor — antes era descartado. O painel vai começar a ligar
compras ao id de usuário do seu app a partir desta versão.

### Corrigido

- **`identify` envia `properties["userId"]` como `external_user_id`.** O roteamento de
  `properties` só reconhecia as chaves de `traits` e de `attribution`; `userId` não estava
  em nenhum dos dois conjuntos e era descartado em silêncio, apesar de a documentação
  ensinar exatamente esse caminho. Na prática nenhum app Swift conseguia ligar o próprio
  id de usuário ao aparelho: a compra não era costurada ao usuário nem ao clique do
  anúncio que trouxe o install. O valor agora vai no campo `external_user_id` de nível
  raiz, com a mesma regra do SDK React Native — string não vazia entra, qualquer outro
  tipo é ignorado em vez de convertido.

## [2.9.0] - 2026-09-01

Consolida no SDK iOS tudo que entrou no SDK React Native entre a 2.6.0 e a 2.9.0.

### Precisa agir?

**Sim, em três pontos.**

1. **`requestATT` saiu de `PaywalloInitConfig`.** O SDK **não pede mais o prompt do ATT** —
   se o seu app dependia disso, o prompt **não aparece mais**. Peça você mesmo, antes de
   inicializar (exemplo no README). O momento do prompt decide a taxa de opt-in, e só o app
   sabe a hora certa; além disso o install não pode ficar preso esperando a resposta.

2. **Audiences do Superwall por origem de anúncio** exigem
   `await Paywallo.syncSuperwallAttributes(timeoutMs: 1500)` imediatamente antes de cada
   `register()`. O Superwall avalia as audiences on-device no `register()` e a variante
   escolhida ali gruda no usuário até o assignment ser resetado.

3. **`pw_is_paid` mudou de significado**: passou a ser "veio de um link rastreado", não
   "veio de mídia paga". Qualquer `utm_source` que não seja carimbo de loja marca `true`.
   Se você tem uma audience `pw_is_paid is false` esperando "não veio de anúncio", ela
   agora casa só com install direto de loja — revise antes de atualizar.

### Removed

- **Fila offline durável** (`OfflineQueue`, `QueueProcessor` e o wrapper `ApiClientQueue`).
  Ver `docs/incidents/2026-08-03-critical-event-loss.md`. A API pública
  (`getOfflineQueueSize`, `clearOfflineQueue`, `processOfflineQueue`) continua existindo
  como no-op `@available(*, deprecated)` e sai na 3.0.0; `offlineQueueEnabled` é aceito e
  ignorado.
- `OnboardingType.drop` — o evento não tem consumidor no servidor.

### Added

- **`PendingRetry`** — retry durável e limitado (2 tentativas, 1min/5min, cap de 50) só
  para eventos críticos, que sobrevive a restart. O body é `Data` e é repostado **byte a
  byte**; nunca é transformado, re-embrulhado ou juntado com outro.
- **SKAdNetwork** — `SkanManager` como dono do conversion value, ponte nativa e observação
  dos marcos do funil. Desligável com `skan: false` quando outro SDK do app já é dono do
  valor (dois escritores corrompem o sinal).
- **Classificação de install** — `installClassification` (`new_install`, `app_update`,
  `relaunch`, `unknown_residue`, `stale_restore`) e `installSignals`, um objeto com os
  sinais brutos que sustentaram a decisão, permitindo reclassificação retroativa do
  histórico sem novo release.
- **Retry do deferred match** — write-ahead do payload, backoff 30s→2min→10min com jitter,
  teto de 24h, respeito a `Retry-After`.
- **Deferred deep link** na resposta do match — o usuário clica num anúncio de uma oferta
  específica, instala, e o app pode abrir naquela oferta. `getDeferredDeepLink()` e
  `onDeferredDeepLink(_:)`.
- **Identidade sincronizada via iCloud Keychain** (`kSecAttrSynchronizable`) como sinal de
  reinstall/restore. Telemetria pura — nunca realimenta a classificação.
- **Política de retry de rede** — 2 tentativas, backoff com jitter simétrico de ±25%,
  respeito a `Retry-After`, circuit breaker (5 falhas consecutivas → 5min) e **SSL tratado
  como erro permanente** (não retenta).
- **`apiUrl` com validação** — aceita `https`, ou `http` em localhost/192.168.x para teste
  local. URL inválida **lança** em vez de cair em produção em silêncio.
- **`deleteUserData()`** — erase LGPD/GDPR: sinaliza o servidor, limpa PII local e os
  retries pendentes, e emite um anonId novo imediatamente. Não toca no `deviceId`.
- **`devResetInstallState()`** — só-DEV (exige build de debug **e** `debug: true`). Apaga
  os marcadores de install do Keychain, que sobrevivem a desinstalar o app e voltam de
  backup do iCloud.
- **User-Agent rico** (`User-Agent` + `x-sdk-user-agent`), ASCII-safe.
- **`zipCode`** aceito e enviado no `identify`.
- **`syncSuperwallAttributes(timeoutMs:)`** → `.synced` / `.timeout` / `.skipped`.
- Novos atributos do Superwall: **`pw_ad_network`** (normalizado), **`pw_match_type`**
  (`deterministic` / `probabilistic` / valor cru) e **`pw_match_type_raw`** (veredito
  granular do servidor), além de `pw_paywallo_id`.
- Fluxo de **pré-prompt** de push (o SDK nunca renderiza UI — devolve a cópia e os
  callbacks), `PushPermissionStatus` com 4 valores, e callbacks
  `onNotificationReceived/Opened/Dismissed`.
- `preloadPaywall`/`preloadPaywalls` reportando sucesso e erro; `tertiaryProductId` no
  paywall.

### Fixed

- **Install sem match parou de selar o device.** O servidor sempre responde `matched:true`
  (o fallback orgânico nunca falha) e o SDK tratava isso como resposta final: gravava o
  flag de concluído e nunca mais perguntava. Quem não casou na primeira tentativa — comum
  no iOS, onde o clique pode não ter sido processado ainda ou o IP mudou entre clique e
  install — ficava sem atribuição em definitivo. Agora só sela quando vem atribuição ou
  deep link de verdade.
- **`install_event_id` divergia do SDK React Native.** O hash era SHA256 com a seed
  invertida e saída maiúscula; agora é FNV-1a nos mesmos moldes, com seed
  `"{appKey}:{stableKey}"` e saída minúscula. Sem isso o dedup de install do servidor não
  reconhecia o evento.
- **A resposta do deferred match era descartada em silêncio.** O parsing ignorava o
  envelope `{data:{…}}` e o sub-objeto `attribution`, então todos os campos vinham nulos.
- **A atribuição resolvida pelo servidor agora promove por cima de um sinal fraco** — só
  quando o device não tem click ID nem rede resolvida; um deep link com clid real nunca é
  sobrescrito. `capturedAt` é preservado.
- **`pw_ad_network` vem normalizado.** `facebook`, `fb`, `ig`, `instagram`,
  `apps.facebook.com`, `fb4a` e afins viram `meta`; as variações de TikTok e Google viram
  `tiktok` e `google`. Antes o atributo carregava o `utm_source` cru, então uma audience
  `pw_ad_network is meta` não casava com a maioria dos usuários de Meta Ads. Carimbo de
  loja (`google-play`, `organic`, `(not set)`) deixou de ser tratado como rede.
- **Um `AnyCodable` aninhado, um inteiro não-`Int` (`UInt64`) ou um `Optional.none` boxed
  lançavam no encode e derrubavam o envelope inteiro** — um campo ruim apagava todos os
  outros do evento, e não só a si mesmo.
- **`transaction {renewed}` nunca era emitido**: o listener de `Transaction.updates`
  existia mas não tinha chamador. Refund e cancelamento também não chegavam ao servidor, e
  o marco SKAN `Retained` era inalcançável.
- **`transaction {completed}` era emitido antes da validação do servidor**, então uma
  compra rejeitada por 4xx gerava um evento de compra falso.
- **`checkout_started`** passou a ser evento próprio, `critical`, sempre com `amount` e
  `currency`; a chave da transação virou `tx_id`.
- **O `debug` nunca chegava ao subsistema de notificações**, então todo log dele era mudo
  mesmo com `debug: true`. O rastreio de eventos de push (`delivered`/`clicked`/
  `dismissed`) não estava ligado a nada.
- **Campanha não encontrada era reportada como `skippedReason: "subscriber"`** — os dois
  casos colapsavam em `nil` e viravam o mesmo resultado.
- **`waitForPreload` dormia 2s em todo caminho frio**, mesmo sem preload em voo, custando
  essa latência em cada apresentação de campanha.
- **Erro de rede no preload de campanha virava cache** com TTL cheio, bloqueando a campanha
  por 5 minutos após uma falha transitória.
- **`isOnline()` era otimista** quando o monitor ainda não tinha inicializado, o que fazia
  o retry durável queimar as duas tentativas offline em ~6 minutos.
- **`identify` era `normal` e tinha o corpo duplicado** em dois lugares que já divergiam;
  agora é `critical` e tem uma única fonte da verdade. `country` deixou de sumir do payload
  (é copiado para o contexto, não movido).
- **O IDFA concedido após o prompt do ATT podia se perder** numa falha de rede — o POST de
  enriquecimento agora é durável.
- **`installEventId` e `installClassification` não eram promovidos no envelope V2**, então
  o dedup de install do servidor não funcionava.
- O cap do install referrer subiu de 2048 para 4096 — o blob criptografado da Meta passa de
  2048, e truncar no meio mata o match determinístico.
- Migração da chave legada do heartbeat de paywall (`@panel:`), que nunca era lida.
- Eventos de paywall usam `sessionId` (camelCase) em `viewed` e `closed`; antes o `viewed`
  ia com `session_id` e ficava sem sessão no servidor.
- `close_reason` desconhecido deixou de ser mascarado como `dismiss`.
- Fechamento de paywall passou a ser emitido quando o controller é descartado pelo host sem
  passar por `closePaywall`.

---

## [2.6.0] - 2026-07-23

Primeira distribuição pública do SDK iOS/macOS em Swift — paywalls, assinaturas, analytics
e atribuição, em paridade com os SDKs Android (Kotlin) e React Native.
