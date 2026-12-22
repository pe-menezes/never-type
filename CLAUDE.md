# NeverType

Voice dictation with local transcription on macOS, in Portuguese or English,
whichever is spoken. Holding the
key (Right ⌘ by default; a supported modifier, Fn or an extra mouse button,
chosen from the menu by pressing it) records, releasing transcribes, two taps
or a second key lock into hands-free, and the text is inserted wherever the
cursor is.
**No network calls at run time, with one exception the person starts**:
`Check for Updates…` in the menu runs `git fetch` on the source checkout when
clicked, and nothing else in the app ever opens a connection. Nothing checks on
a timer or at launch, and applying an update opens Terminal on
`scripts/update.sh`; the app never updates itself from the inside. The rule
behind it: the app never opens a socket on its own; network is a script's job,
and scripts run in a terminal (`.vibeflow/decisions.md`, 2026-09-18). The
promise is the constraint that justifies the project's existence, and each spec
includes a DoD item for source and binary checks. These checks are manual; CI
does not verify the claim.

Accessory menu bar app (no Dock; the only windows are the floating pill, the
vocabulary one and the panel that captures the key). macOS 14+, Apple Silicon.
Swift 6 with strict concurrency, SwiftPM, **no Xcode**: Command Line Tools only.

## Before writing code, read

1. `.vibeflow/index.md`: structure, budget per task, known debts (`.vibeflow/`
   is in Portuguese; see Language below)
2. `.vibeflow/conventions.md`: conventions and the **Don'ts** section
3. The relevant pattern docs in `.vibeflow/patterns/` (there are eight)
4. `docs/pitfalls.md`: the mistakes already made, with the measured cost

The fourth is not optional. Several defects in this project **would pass code
review** and only showed up when running. Most of them had the program
reporting that everything was fine while it was not.

## The rules that most often catch newcomers

- **Verify the effect, not the intention.** Searching a log for a word does not
  prove something happened: a CPU run's log contains 37 lines with "metal".
  Enumerate the device, compare the bytes, measure from outside the process.
- **A magic number is compared in hex**, and never alone. `head -c 4` of a ggml
  model is `lmgg`, not `ggml`. A truncated file has the right bytes.
- **Concurrency isolation goes in the type.** `MainActor.assumeIsolated` only
  where the API documents the main thread **and** the order of events matters. A
  closure written inside a `@MainActor` method **inherits** the isolation by
  inference. That took the app down twice.
- **System state is queried, never stored.** Permissions change from outside.
- **swift-testing, never XCTest.** XCTest requires full Xcode.
- **Every failure path has to be exercisable.** If it cannot be exercised, it
  does not count as implemented: in four audits, no unexercised failure path
  was correct.
- **A comment explains why, and what broke before**, with the measured number.
  It does not explain what the code does.

## Commands

**First thing, on a fresh clone:**

```bash
bash scripts/build-app.sh     # compiles the static whisper.cpp into vendor/
```

`vendor/` is not versioned (they are binaries), and without it `swift build`
fails with `could not build Objective-C module 'CWhisper'`, a message that does
not say the cause. The script clones whisper.cpp at a pinned commit, checks it,
compiles it and stores the result. It takes a few minutes the first time, ~1 s
afterwards. With no `cmake` on the `PATH` it downloads Kitware's package,
pinned by SHA-256 in `scripts/pinned-cmake.sh`, into `.cache/`.

After that:

```bash
swift build && swift test     # swift-testing
bash scripts/install.sh       # the one install command: builds, gets the model,
                              # installs into /Applications (~/Applications when
                              # /Applications is not writable) and opens the app
python3 scripts/test-install-scripts.py   # the install scripts, against 127.0.0.1
python3 scripts/test-install-audit.py     # the same, when a run is cut short, two
                                          # runs go at once, a folder cannot be written
                                          # in, or a path has spaces and accents
python3 scripts/test-blocked-network-audit.py   # the build from OpenAI's original: how
                                          # Hugging Face fails, space, interruptions,
                                          # paths and the converter's Python
python3 scripts/test-convert-checkpoint.py   # the model converter, on a small checkpoint
bash scripts/bench.sh         # measures latency and quality per model
```

The install tests never run the real scripts: they run copies with the pinned
address, SHA-256 and `/Applications` swapped, a temporary HOME (so
`~/Applications` is temporary too), and stubs for `pgrep`, `pkill`, `open`,
`codesign`, `security`, `defaults`, `ioreg` and `mktemp`, so they are safe on a
Mac whose NeverType is in use. `rm`, `cp`, `mkdir` and `mv` go through a guard
that refuses any path outside the test's folder, and any path with `..` as a
part. The guard covers those four and nothing else: the `tar` extraction in
`pinned-cmake.sh` writes past it, into a folder made by the `mktemp` stub under
the test's `TMPDIR`. A script under test may name any of these only by its
bare name, and may not change what the bare name finds: before it is copied, a
script is refused if, outside a comment line, it has the full path of one of
them anywhere (the one exception is the argument
`-T /usr/bin/codesign` of `security import` in `build-app.sh`), assigns `PATH`,
uses `command -p`, `env -i` or a login shell, or calls `killall`, `launchctl` or
`osascript`.

On a network that blocks Hugging Face, `fetch-model.sh` builds the model on the
Mac from OpenAI's original (1.6 GB) with `scripts/convert-checkpoint.py`, which
uses only the Python standard library of the Command Line Tools and the
`libggml-base.a` that `build-app.sh` compiled into `vendor/`. The result has to
have the same pinned SHA-256 as Hugging Face's file. No script installs a Python
package; the bench uses the same converter with Homebrew's ggml.

Where the app lives, `/Applications` or `~/Applications`, is answered in one
place, `scripts/app-location.sh`, which `install.sh`, `verify-install.sh` and
`update.sh` all read. An installed app is replaced in its own folder and never
moved, or not at all when this user cannot write in it or in its folder, and no
script deletes a second copy: Accessibility belongs to the app in that place.

Outside version control and rebuildable: `models/` (empty for most people: it is
where a model brought from another Mac goes, checked against the SHA-256 pinned
in `fetch-model.sh`; with the bench, 1.2 GB of three models, the app loading one
of 547 MB), `vendor/` (static whisper.cpp), `fixtures/` (recordings),
`bench-out/`, `.cache/` (the whisper.cpp source, the `cmake` package, the
`openai/whisper` assets and, until the model is in place, OpenAI's original),
`build/`.

**Never delete** `~/Library/Keychains/nevertype-signing.keychain-db`: deleting
it revokes the Accessibility permission and the user has to grant it again.

## Language

English everywhere: code, APIs, comments, error messages, interface text, log
lines, test names, scripts, docs, and commit messages from here on (the commits
already in the log stay as they are). Two exceptions:

- `.vibeflow/` stays in Portuguese. It is the working notes of whoever drives
  the repo. These notes are versioned and published with the source, except
  `audits/` and `progresso/`, the agents' work reports: git ignores them, so a
  test comment that cites one points to a file outside this repository.
- `README.md` and `docs/INSTALL.md` have Portuguese mirrors, `README.pt-BR.md`
  and `docs/INSTALL.pt-BR.md`, and a change to one side is a change to both.
  `INSTALL.pt-BR.md` exists because the four literal speech blocks in it are
  read aloud to the person installing, so their language is the installer's,
  not the repository's.

Names on disk keep what they were (`historico.json`, `vocabulario.json`,
`ultima-transcricao.txt`, the `somDasAcoes` key): renaming them would need a
migration for a gain no user sees. And the app transcribes Portuguese and
English, picking per dictation from the audio (`DictationLanguage.swift` and
`Transcriber.swift`); that is product behavior, not a language rule.

## State

Works end to end: ~600 ms per dictation with the model warm, with a swift-testing suite. Several
people besides the author have installed it, as of 2026-09-04.

One thing is missing: **a distributable package that does not require
compiling**. Every installation still compiles on its own machine. Open at
login, transcription history and custom vocabulary are off the list: they are
implemented (`LoginItem.swift`, `TranscriptHistory.swift`, `Vocabulary.swift`),
with tests, and what they still lack is checking in real use, noted item by
item in `.vibeflow/backlog.md`.

## Known and accepted risk

The app is signed with a local certificate, and macOS ties Microphone and
Accessibility to that certificate. Whoever already runs code on the machine can
use it. It is inherent to a local certificate; the alternative makes macOS
revoke the permission on every build. Read "Signing, and what it costs" in
`docs/reference.md` before touching `scripts/build-app.sh`.
