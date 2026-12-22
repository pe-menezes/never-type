<p align="center">
  <img src="assets/NeverTypeIcon.svg" width="112" height="112" alt="NeverType logo">
</p>

<h1 align="center">NeverType</h1>

<p align="center">
  Local voice dictation for macOS.<br>
  <sub>Audio, model and transcription stay on your Mac.</sub>
</p>

<p align="center"><a href="README.pt-BR.md">Português</a></p>

<p align="center">
  <a href="https://github.com/pe-menezes/never-type/actions/workflows/ci.yml"><img src="https://github.com/pe-menezes/never-type/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
</p>

Hold **Right ⌘**, speak in Portuguese or English, and release to paste the
transcription at the cursor. NeverType hears which one you spoke; there is
nothing to set. It runs in the menu bar and transcribes on your Mac using
Whisper. The only network connection it ever opens is the update check you
start from the menu.

Short dictations measured about **600 ms** with the model warm on a MacBook Pro
M4 Pro. See the [model comparison](docs/model-choice.md) for measurements and
coverage.

## Features

- Hold to record, or double-tap to speak hands-free. Tap again to finish; Esc
  discards the recording.
- Choose a supported modifier key, Fn or an extra mouse button from the menu.
  An optional second key starts hands-free recording with one tap.
- A floating indicator shows recording activity and transcription progress.
  Click it to open the menu, including in full-screen apps.
- Copy recent transcriptions, add vocabulary hints and text replacements, or
  enable launch at login.

Wait for transcription to finish before starting another dictation.

The [reference](docs/reference.md) covers controls, accepted keys and settings.

## Requirements

- Apple Silicon Mac running macOS 14 or later.
- Swift 6.0.3 or later, supplied by Xcode Command Line Tools or Xcode.
- Nothing else to install first: the installer downloads the 547 MB Whisper
  model, stored separately from the app, and a pinned `cmake` for the build
  when there is none.

## Install

NeverType currently ships as source. Installation compiles the app locally and
creates a local signing certificate.

With the Command Line Tools installed:

```bash
git clone https://github.com/pe-menezes/never-type.git
cd never-type
bash scripts/install.sh  # builds, downloads the model, installs and opens the app
```

The first run takes a few minutes. If your network blocks Hugging Face, the
installer builds the model on the Mac from OpenAI's original, a 1.6 GB
download; if OpenAI's CDN is blocked too, or you already have the model file,
the [installation guide](docs/INSTALL.md#if-the-network-blocks-the-download)
explains how to bring it from another Mac.

Grant **Microphone** and **Accessibility** when macOS asks, then dictate into a
text field to verify the installation. The [installation guide](docs/INSTALL.md)
has the complete walkthrough, troubleshooting and update instructions; a coding
agent can follow it too.

## Privacy

The installed app makes no network request on its own. The one exception is
**Check for Updates…** in the menu: when you click it, the app runs `git fetch`
on the source checkout it was built from and tells you whether there is a newer
version. Nothing checks on a timer or at launch. Applying an update opens
Terminal and runs `scripts/update.sh` there; the app never updates itself from
the inside. The install and update scripts download source code, the pinned
`cmake` package and the model file when you run them: the whisper.cpp source is
checked against a pinned commit, and the `cmake` package and the model against
a pinned SHA-256. A new version of NeverType itself comes from its own
repository, without that check.

NeverType stores the last 30 transcriptions, the last dictation's audio, the
audio of each dictation whose transcription failed (kept until **Transcribe
Again**, in the menu, turns it into text, or you delete it), your vocabulary
and a diagnostic log in
`~/Library/Application Support/NeverType/`, without app-level encryption. The
log records transcription timing and size, not the text. **Clear History…**, at
the root of the menu, asks first and then deletes the stored transcriptions and
audio, and tells you if a file could not be deleted.

Insertion uses the clipboard. By default, the previous clipboard contents are
restored after 0.6 s, provided the clipboard has not changed in the meantime.
If automatic pasting is blocked, the transcription stays on the clipboard for
manual pasting. Dictated text is marked as concealed, but clipboard managers
that ignore that mark can retain it. Explicitly copying a history item leaves
it on the clipboard.

The network claim is based on manual source inspection; CI does not verify it.
The [reference](docs/reference.md#the-check-behind-no-network-at-run-time)
documents the checks and their limits.

## Limitations

- NeverType transcribes Portuguese and English and picks one per dictation
  from the audio, with no setting. The first dictation after you switch
  language takes about twice as long, because it is decoded again in the new
  one. A very short dictation, up to 1.5 s of speech, follows the language of
  the one before it when the audio cannot tell, so it never moves NeverType to
  English. A dictation that mixes both is decoded in one of them, and any other
  language comes out as Portuguese or English. English was measured with
  synthetic macOS voices and one human recording; real accents have not been
  measured.
- Longer recordings take longer to transcribe: 404 s of speech measured about
  13 s. The floating indicator shows progress during transcription.
- With a Bluetooth headset as the default input and the lid open, NeverType
  records from the Mac's built-in microphone on its own, without changing the
  system setting. The headset is used as the microphone only with the lid
  closed, when the Mac does not report whether the lid is open, or on a Mac
  with no built-in microphone, and its Bluetooth microphone mode lowers audio
  quality.
- The local signing certificate can be used by other code running as your user
  to impersonate NeverType and inherit its permissions. See
  [signing](docs/reference.md#signing-and-what-it-costs).

## Development

```bash
bash scripts/build-app.sh  # builds the native whisper.cpp dependency and app
swift build && swift test # swift-testing
```

The generated `vendor/` directory is required before running SwiftPM directly.
Model and audio integration tests are conditional; a passing run without those
assets does not exercise transcription.

- [Technical reference](docs/reference.md): architecture, controls and storage.
- [Model choice](docs/model-choice.md): quality and latency measurements.
- [Pitfalls](docs/pitfalls.md): failures encountered and their fixes.
- [Launch at login](docs/launch-at-login.md): startup measurements.
- [Bench fixtures](fixtures/README.md): recording samples for local evaluation.

## License

MIT. Depends on [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (MIT) and
OpenAI's Whisper model (MIT, code and weights).
