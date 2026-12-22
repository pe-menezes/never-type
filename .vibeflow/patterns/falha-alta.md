---
tags: [error-handling, observability, fail-fast, degradation, user-feedback]
modules: [Sources/NeverTypeCore/, Sources/NeverType/, scripts/]
applies_to: [services, commands, handlers]
confidence: inferred
---
# Pattern: Falha alta, nunca degradação silenciosa

<!-- vibeflow:auto:start -->
## What

Nada neste projeto pode falhar em silêncio nem funcionar pior sem avisar.
Degradação de desempenho é erro, não aviso; erro que o usuário não vê é erro que
não existe; e um caminho de falha que ninguém exercita é código morto.

## Where

Todo o repositório. É a convenção mais repetida e a que mais nasceu de defeito.

## The Pattern

**Degradação silenciosa é tratada como falha.** O `ggml` cai para CPU sem erro —
só fica ~11× mais lento. A bancada aborta em vez de reportar um número enganoso:

```bash
# scripts/bench.sh:124
if ! metal_is_active "$log"; then
  echo "SEM METAL"
  grep -E 'whisper_backend_init_gpu:' "$log" >&2 || true
  fail "a inferência não rodou em Metal nesta execução.
      Qualquer tempo medido assim é de CPU e não representa o app."
fi
```

**Erro em thread de background chega ao usuário.** O `catch` do tap de áudio
escrevia só em stderr — que não vai a lugar nenhum quando o app abre pelo Finder.
Hoje ele sobe até o ícone:

```swift
// Sources/NeverTypeCore/AudioRecorder.swift
/// Chamado quando a gravação falha no meio. Sem isto, o erro morria num
/// stderr que não vai a lugar nenhum quando o app é aberto pelo Finder: o
/// ícone seguia vermelho e `stop()` devolvia a URL como se tivesse dado certo.
public var onError: (@MainActor @Sendable (String) -> Void)?
```

**A mensagem diz o que fazer, não só o que houve:**

```swift
// Sources/NeverTypeCore/Transcriber.swift
case .modelMissing(let u):
    return "model not found at \(u.path). Run scripts/fetch-model.sh"
case .modelInvalid(let u):
    return "the file at \(u.path) is not a complete ggml model (truncated or corrupt). Run scripts/fetch-model.sh"
```

## Rules

- Perda de desempenho por fallback (GPU → CPU) é **erro**, não aviso. Exceção
  escrita: no app, sem Metal o ditado segue na CPU, com o ícone cortado
  (`ModelState.noMetal` em `StatusIcon.swift`) e "CPU (SLOW)" na linha do
  modelo no menu, porque devagar é melhor que nada. Na bancada continua sendo
  erro.
- Toda mensagem de erro nomeia a ação de saída: o script a rodar, o ajuste a abrir.
- Erro fora da main thread tem canal até a interface. Log sozinho não conta:
  o app é acessório, as três janelas dele quase nunca estão à frente, e o
  stderr se perde.
- Todo caminho de falha precisa ser exercitável. Se não dá para exercitar, ele
  não conta como implementado.
- `>/dev/null 2>&1` em comando que pode falhar exige que o diagnóstico seja
  gravado em algum lugar e citado na mensagem.

## Examples from this codebase

File: `Sources/NeverTypeCore/DictationCycle.swift`: falha de transcrição deixou
de ser `nil` opaco, carrega a causa e fica no ícone e na bolinha até o próximo
ditado gravar (desde 2026-12-21; `transcriptionFailure` em
`DictationCycleTests.swift`):
```swift
case .failure(let failure):
    // Visible signal: without this the dictation vanished in
    // silence: the icon is already back at rest, the app has
    // no window, and stderr goes nowhere when opened from Finder.
    // It stays until the next recording, through any redraw at
    // rest, because `showsFailure` keeps the rule's slash.
    self.surroundings.writeLog("TRANSCRIPTION FAILED: \(failure.reason)")
    self.failUntilTheNextRecording()
```

File: `scripts/build-app.sh` — o diagnóstico do cmake era engolido; hoje vai para
log e é citado:
```bash
    || fail "configuração do cmake falhou. Diagnóstico em: $log
      $(tail -3 "$log" | sed 's/^/      /')"
```
<!-- vibeflow:auto:end -->

## Anti-patterns

- **`try?` que engole exceção que não existe.** `warmUp()` usava `try?` achando
  que protegia de falha do modelo. O modo de falha real era exceção de C++
  (`std::out_of_range`), que `try` nenhum do Swift intercepta — o `try?`
  mascarava só o que não acontecia. Hoje `warmUp()` devolve `Bool` e o status
  diz `WARM-UP FAILED`.
- **Fallback inalcançável.** `[ -n "$load_ms" ] || load_ms=0` nunca rodava:
  `set -e` mais `pipefail` derrubavam o script na atribuição quando o `grep` não
  casava. Sob `pipefail`, um `grep` que pode não casar vai entre
  `{ grep ... || true; }`.
