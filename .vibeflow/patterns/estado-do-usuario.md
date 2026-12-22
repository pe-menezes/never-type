---
tags: [user-data, pasteboard, reversibility, privacy, side-effects]
modules: [Sources/NeverTypeCore/, Sources/NeverType/]
applies_to: [services, handlers]
confidence: inferred
---
# Pattern: Estado do usuário que se toca, se devolve

<!-- vibeflow:auto:start -->
## What

Este app precisa mexer em coisas que são da pessoa — a área de transferência, o
microfone, o teclado. Toda alteração tem devolução garantida, inclusive no
caminho de erro, e nada do que a pessoa disse é perdido nem duplicado em lugar
que ela não escolheu.

## Where

- `Sources/NeverTypeCore/TextInjector.swift` — área de transferência
- `Sources/NeverTypeCore/AudioRecorder.swift` — microfone
- `Sources/NeverType/main.swift` — última transcrição

## The Pattern

**A cópia é completa, não só a parte que interessa.** Guardar só o texto perderia
a imagem, o arquivo ou o HTML que a pessoa tinha copiado antes de ditar:

```swift
// Sources/NeverTypeCore/TextInjector.swift
/// Full copy of the pasteboard: every item, every type.
struct Snapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]
```

**O que a pessoa ditou não vaza para onde ela não pediu:**

```swift
// Sources/NeverTypeCore/TextInjector.swift
/// Mark that well-behaved clipboard managers honor so as not to record the
/// item in their history. Without it, every dictation would enter Raycast's
/// or Maccy's history and survive the restoration.
static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
```

**O recurso é liberado quando não está em uso.** Um motor parado mas vivo mantém a
entrada configurada, e o macOS deixa aceso o indicador laranja do microfone. Num
app cujo argumento é privacidade, nem o indicador é aceitável:

```swift
// Sources/NeverTypeCore/AudioRecorder.swift
// The engine is born and dies with each dictation, instead of living with the
// app.
private var engine: AVAudioEngine?
```

E o caminho de erro também libera:

```swift
var started = false
defer { if !started { self.engine?.reset(); self.engine = nil } }
```

## Rules

- Alteração em recurso do usuário tem devolução no caminho de sucesso **e** no de
  erro.
- A cópia guarda todos os tipos, não só o que o app entende.
- Conteúdo ditado é marcado como oculto para gestores de clipboard.
- Recurso de privacidade (microfone, câmera) é adquirido no uso e liberado
  imediatamente depois — inclusive quando a aquisição falha no meio.
- Nada que a pessoa falou é descartado sem que exista outro caminho até ele.

## Examples from this codebase

File: `Sources/NeverTypeCore/UnreadableFile.swift`: arquivo da pessoa que não
abre é posto de lado antes de qualquer gravação, e nunca por cima de outro:
```swift
/// - A file that exists and cannot be read or decoded is renamed in the same
///   folder to `<stem>.unreadable-<YYYYMMDD-HHMMSS>.json`. A name already taken
///   gets a numeric suffix; an existing file is never overwritten.
/// - If the rename fails, the original stays untouched and the caller must not
///   save over it while the app runs (`Load.blocked`).
public struct UnreadableFile: Sendable {
```

File: `Sources/NeverTypeCore/TranscriptHistory.swift`: apagar o histórico apaga
todas as cópias do que a pessoa disse, inclusive as postas de lado:
```swift
public func clear() -> [URL] {
    entries.removeAll()
    // Removes the file, not just the contents: an empty file named like a
    // history still says a history existed.
    try? FileManager.default.removeItem(at: url)
    // A set-aside unreadable history is one more copy of what the person
    // said, and "Clear History" promises none is left.
    for copy in setAsideCopies {
        try? FileManager.default.removeItem(at: copy)
    }
```

O que fica em disco está listado em `docs/reference.md`, "What stays on disk":
`historico.json`, `recording.wav`, `last.wav`, `pending/<data>.wav` (o áudio que
não virou texto, desde 21/12/2026, `KeptAudio`), `nevertype.log` (sem texto desde
29/08/2026), `vocabulario.json`, `.instance.lock` e os `*.unreadable-*.json`.
"Clear History…" pergunta antes e apaga o JSON, os `historico.unreadable-*.json`,
o `last.wav`, o áudio em `pending/` e um `recording.wav` sem ditado em curso,
e avisa o que não conseguiu apagar; o vocabulário posto de lado fica.

File: `Sources/NeverTypeCore/TextInjector.swift` — sem colar não há o que
restaurar, então o texto fica, oculto para os gestores de clipboard:
```swift
if (secureInput ?? IsSecureEventInputEnabled)() {
    leave(text, on: pasteboard)
    return .blockedBySecureInput
}
// ...
private static func leave(_ text: String, on pasteboard: NSPasteboard) {
    pending[pasteboard.name] = nil
    pasteboard.clearContents()
    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    item.setData(Data(), forType: concealed)
    _ = pasteboard.writeObjects([item])
}
```
<!-- vibeflow:auto:end -->

## Anti-patterns

- **Motor de áudio vivo entre ditados.** Mantinha o indicador de microfone do
  macOS aceso o tempo todo.
- **Restauração incondicional e agendada.** Ver `estado-consultado.md`: destruía
  o que a pessoa copiava nos 600 ms seguintes.
- **`clearContents()` sem restauração** em `copyLastTranscript` e nos itens do
  histórico — aceito por ser ação explícita do usuário, mas é a única escrita no
  pasteboard sem devolução, e vai sem `ConcealedType`: entra no histórico de
  qualquer gestor de clipboard (declarado no README desde 29/08/2026).
- **Log com o texto da transcrição.** `nevertype.log` guardou o texto de cada
  ditado da sessão até 29/08/2026, fora de "Limpar histórico" e de qualquer doc.
  Hoje a linha é `transcribed in N ms: M chars`.
