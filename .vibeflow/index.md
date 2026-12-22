# Project: NeverType
> Analyzed: 2026-08-28
> Stack: Swift 6 (SwiftPM, sem Xcode) + whisper.cpp estático + shell. macOS 14+, Apple Silicon.
> Type: aplicativo nativo de menu bar (acessório, sem Dock, com três janelas: o painel flutuante, a do vocabulário e o painel que captura a tecla) com ferramental de build e medição
> Suggested budget: ≤ 4 files per task

## Structure

Ditado por voz com transcrição local. Segurar ⌘ direito grava, soltar transcreve
e o texto é inserido onde o cursor estiver. Nenhuma chamada de rede em uso,
salvo o `git fetch` que roda no clique em `Check for Updates…`.

A lógica vive numa biblioteca (`NeverTypeCore`) porque um alvo executável do
SwiftPM não é importável por um alvo de teste; o executável é só a casca que
monta a menu bar. O whisper.cpp é compilado estático em `vendor/` pelo próprio
script de build — linkagem dinâmica é incompatível com o hardened runtime, que é
o que fecha injeção de código num processo que detém Acessibilidade.

Os artefatos pesados (`models/`, `vendor/`, `fixtures/`,
`bench-out/`, `.cache/`, `build/`) ficam fora do controle de versão.

## Structural Units

- **`Sources/NeverTypeCore/`**: captura e conversão de áudio, gatilho global
  (qualquer modificador dos dois lados, Fn ou botão extra do mouse, escolhido
  apertando; trava de mãos-livres por duplo toque ou por uma segunda tecla), a
  regra de captura da tecla, a devolução do foco ao fechar janela, transcrição,
  inserção de texto, vocabulário, histórico de transcrições, tons do retorno
  auditivo e login item. É o que tem teste.
- **`Sources/NeverType/`** — `NSApplication` acessória, ícone de bandeja, painel
  flutuante de gravação, janela do vocabulário, painel que captura a tecla, ator
  dono do modelo. Orquestra, não decide.
- **`Sources/CWhisper/`** — module map apontando para `vendor/whisper`.
- **`Tests/NeverTypeCoreTests/`**: testes de comportamento em swift-testing.
- **`scripts/`** — bancada de latência, build e assinatura, instalação,
  verificação e atualização.
- **`docs/`** — armadilhas encontradas e a escolha do modelo, com os números.
- **`.vibeflow/`** — convenções e padrões extraídos do código.

## Pattern Registry

<!-- vibeflow:patterns:start -->
patterns:
  - file: patterns/nucleo-testavel.md
    tags: [testability, dependency-injection, module-boundaries, swiftpm, system-apis]
    modules: [Sources/NeverTypeCore/, Sources/NeverType/, Tests/NeverTypeCoreTests/]
  - file: patterns/falha-alta.md
    tags: [error-handling, observability, fail-fast, degradation, user-feedback]
    modules: [Sources/NeverTypeCore/, Sources/NeverType/, scripts/]
  - file: patterns/verificacao-estrutural.md
    tags: [verification, integrity, binary-formats, false-negatives, guards]
    modules: [Sources/NeverTypeCore/, scripts/]
  - file: patterns/isolamento-tipado.md
    tags: [concurrency, swift6, main-actor, actors, thread-safety]
    modules: [Sources/NeverTypeCore/, Sources/NeverType/]
  - file: patterns/estado-consultado.md
    tags: [state-management, permissions, staleness, system-apis, ui-refresh]
    modules: [Sources/NeverType/, Sources/NeverTypeCore/]
  - file: patterns/estado-do-usuario.md
    tags: [user-data, pasteboard, reversibility, privacy, side-effects]
    modules: [Sources/NeverTypeCore/, Sources/NeverType/]
  - file: patterns/scripts-shell.md
    tags: [shell, idempotency, build-scripts, cli, developer-experience]
    modules: [scripts/]
  - file: patterns/terceiros-pinados.md
    tags: [supply-chain, dependencies, integrity, build-security, provenance]
    modules: [scripts/, vendor/]
<!-- vibeflow:patterns:end -->

## Pattern Docs Available

- [`nucleo-testavel.md`](patterns/nucleo-testavel.md) — biblioteca separada do executável, e chamada de sistema entrando por parâmetro para o teste poder trocá-la
- [`falha-alta.md`](patterns/falha-alta.md) — degradação de desempenho é erro; erro que o usuário não vê é erro que não existe
- [`verificacao-estrutural.md`](patterns/verificacao-estrutural.md) — verificar por bytes, campos e checksums, nunca por palavra em log
- [`isolamento-tipado.md`](patterns/isolamento-tipado.md) — contrato de thread declarado no tipo, com `assumeIsolated` só onde a ordem importa mais que a pureza
- [`estado-consultado.md`](patterns/estado-consultado.md) — permissão e área de transferência consultadas na hora, nunca copiadas para variável
- [`estado-do-usuario.md`](patterns/estado-do-usuario.md) — o que se toca, se devolve, inclusive no caminho de erro
- [`scripts-shell.md`](patterns/scripts-shell.md): o contrato dos scripts de shell
- [`terceiros-pinados.md`](patterns/terceiros-pinados.md) — commit fixo, checksum conferido, rigor proporcional ao impacto

## Key Files

| Arquivo | Papel |
|---|---|
| `Package.swift` | Divisão em 4 alvos e as flags de link estático do whisper |
| `Sources/NeverType/main.swift` | Delegate, ator do modelo, trava de instância; responde ao ciclo do ditado pela extensão `DictationSurroundings`, que só repassa |
| `Sources/NeverTypeCore/DictationCycle.swift` | O ciclo do ditado: gravar, transcrever, entregar e cada falha, sob teste de comportamento com um app falso |
| `Sources/NeverTypeCore/AudioRecorder.swift` | `Resampler`, `RecordingSink` (memória antes do disco, `RecordingEnd`) e o gravador; fila serial dona do estado |
| `Sources/NeverTypeCore/AudioComponents.swift` | Pede a lista de componentes de áudio na abertura, fora da main, para o primeiro ditado não esperar a varredura do sistema (1.527 ms medidos em 2026-12-22); escreve `audio components: ready in N ms` no log |
| `Sources/NeverTypeCore/KeptAudio.swift` | Onde fica o áudio pelo que aconteceu com ele (`recording.wav`, `last.wav`, `pending/`), a recuperação na abertura e o conserto do cabeçalho WAV (`WAVHeader.repair`) |
| `Sources/NeverTypeCore/Transcriber.swift` | `ModelStore` e a ponte com o whisper.cpp; enumeração de backends |
| `Sources/NeverTypeCore/TextInjector.swift` | Inserção via área de transferência, com retrato e devolução |
| `Sources/NeverTypeCore/HotkeyMonitor.swift` | O gatilho: push-to-talk com qualquer modificador, Fn ou botão extra do mouse; trava por duplo toque ou pela segunda tecla, desligável no menu; `Trigger` com a tabela das nove teclas e o identificador em disco |
| `Sources/NeverTypeCore/TriggerCapture.swift` | A regra pura do painel de captura: aceito, com ressalva ou recusado, com o texto de cada resposta |
| `Sources/NeverTypeCore/FocusHandback.swift` | Devolve o foco ao app anterior ao fechar uma janela, sem esconder o orb (hotfix de 2026-09-04) |
| `Sources/NeverTypeCore/Vocabulary.swift` | Termos (viram `initial_prompt`) e substituições determinísticas |
| `Sources/NeverTypeCore/TranscriptHistory.swift` | As últimas 30 transcrições, com teto e escrita atômica |
| `Sources/NeverTypeCore/TranscriptionSession.swift` | Impede ditados sobrepostos e descarta callbacks de inferências encerradas |
| `Sources/NeverTypeCore/Tone.swift` | Gera os WAV do retorno auditivo, com envelope contra o estalo |
| `Sources/NeverTypeCore/LoginItem.swift` | Abrir com o sistema, com a guarda de caminho antes de registrar |
| `Sources/NeverType/RecordingOverlay.swift` | Indicador que sobrevive a apps em tela cheia |
| `Sources/NeverType/VocabularyWindow.swift` | As duas listas do vocabulário, em abas editáveis |
| `Sources/NeverType/TriggerCapturePanel.swift` | O painel que espera a próxima tecla ou botão: os dois monitores, a linha de status, a dica de 5 s |
| `scripts/build-app.sh` | Compila o whisper estático, monta o bundle, assina com identidade estável |
| `scripts/pinned-cmake.sh` | Só funções: o `cmake` do PATH, ou o pacote da Kitware fixado por sha256 |
| `scripts/fetch-model.sh` | Põe o modelo no lugar: o instalado, o de `models/`, o download do Hugging Face ou, quando ele não atende, o montado no Mac a partir do original da OpenAI, sempre com o sha256 fixado |
| `scripts/convert-checkpoint.py` | Do `.pt` da OpenAI ao modelo quantizado, só com a biblioteca padrão e a `libggml-base` por `ctypes`; abre no pickle só os nomes que o original usa |
| `scripts/model-artifacts.sh` | Só funções e o pino do `openai/whisper`: os dois arquivos de apoio da conversão e os recibos da bancada |
| `scripts/setup-bench.sh` | Constrói os três modelos da bancada a partir do CDN da OpenAI, com o mesmo conversor e a ggml do Homebrew |
| `scripts/bench.sh` | Mede latência e qualidade por modelo |
| `scripts/app-location.sh` | Só funções: onde o app mora (`/Applications` ou `~/Applications`) e se este usuário consegue trocá-lo; a única resposta que `install.sh`, `verify-install.sh` e `update.sh` leem |
| `scripts/install.sh` | O comando único: decide a pasta, compila, busca o modelo, encerra o app, troca no lugar decidido, abre e conduz as permissões |
| `scripts/test-install-scripts.py` | Os scripts de instalação contra um servidor em 127.0.0.1, em cópias com os valores fixados e `/Applications` trocados, HOME temporário e um repositório local como remoto do `update.sh` |
| `scripts/test-install-audit.py` | Os mesmos scripts quando a rodada não segue o caminho simples: interrompida, duas ao mesmo tempo, pasta sem escrita, primeira instalação, caminho com espaço e acento, atualização |
| `scripts/test-blocked-network-audit.py` | O quarto passo do `fetch-model.sh`, a montagem pelo original: cada jeito de o Hugging Face não entregar, espaço (com `.cache/` em outro volume), interrupção no download e na conversão, duas rodadas, caminhos com espaço, acento e vírgula, e o Python do conversor |
| `docs/model-choice.md` | Qual modelo foi escolhido, com os números |
| `docs/pitfalls.md` | O que quebrou, e o custo medido de cada erro |

## Dependencies (critical only)

- **whisper.cpp** (`306c88f4…`, MIT) — motor de transcrição, compilado estático
- **Whisper large-v3-turbo** (OpenAI, MIT, código e pesos): modelo, 547 MB, fora do repo. O arquivo q5_0 vem do Hugging Face, fixado por revisão e sha256, com os mesmos bytes da conversão do original, que o `fetch-model.sh` faz no Mac quando o Hugging Face não atende
- **cmake**: só para compilar, o da pessoa ou o pacote oficial da Kitware 4.5.2 fixado por sha256. O app instalado roda sem ele
- Nenhuma dependência SwiftPM externa

## Known Issues / Tech Debt

- **Orçamento sugerido vs realidade observada.** A regra dá ≤4 arquivos para um
  projeto de 17 fontes, e é razoável para manutenção. As quatro partes
  implementadas precisaram de 5 a 9 arquivos cada, porque construíam do zero.
  Spec nova de manutenção deve caber em 4; spec que cria subsistema, não.
- **O atraso de 0,6 s antes de devolver a área de transferência continua sem
  medição**, e desde 30/08 é ajustável pela pessoa (`clipboardRestoreDelay`), com
  0,6 s de padrão. O ⌘V agora só sai depois que o texto é lido de volta do
  pasteboard. Falta uso real (backlog D1).
- **O ⌘V consulta o elemento em foco desde 30/08** (`PasteTarget`) e só é retido
  diante de uma resposta positiva de "não aceita texto". Erro, timeout e papel
  desconhecido colam, de propósito. Falta uso real (backlog D2).
- **`IsSecureEventInputEnabled` é flag global da sessão**, não "campo de senha em
  foco". Qualquer processo pode ligá-la e esquecer de desligar.
- **Cada ditado bloqueia uma thread do pool cooperativo pela transcrição
  inteira.** ~600 ms num ditado curto, e 13 s num de 404 s: o
  `TranscriptionService` chama `whisper_full` de forma síncrona dentro do
  ator. O número subiu em 05/09/2026, quando o ditado longo passou a
  funcionar de verdade.
- **A chave de assinatura é alcançável por processo local** — risco documentado e
  aceito; sem conserto com certificado local.
- **Toda instalação ainda compila na máquina de quem instala** (backlog A1).
  Várias pessoas já percorreram esse caminho (relato do autor, 2026-09-04).
- Doc comment em `TextInjector.pending` mistura dois assuntos (geração e
  indexação por pasteboard) num bloco só.
