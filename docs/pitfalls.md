# Pitfalls

What broke in this project, and the measured cost of each mistake. Almost none
of these showed up in code review: most only appeared when running, and several
had the program **reporting that everything was fine** while it was not.

They are here because none of them is specific to this app.

---

## Verification that lets itself be fooled

### Searching a log for a word does not prove anything happened

`ggml` initializes the Metal device just to enumerate it, even when inference
runs on the CPU. A log from `whisper-cli -ng` (explicit CPU) contains **37
lines** with the word "metal", including `using embedded metal library`.

A `grep -qi metal` accepted a CPU run as proof of GPU. Cost, measured on the
same model and audio: **a 1635 ms encode on CPU against 143 ms on Metal**. The
whole bench was reporting CPU numbers as if they were the app's.

The real discriminator is the backend that was chosen, and the guard requires the
positive **and** rejects the negative:

```bash
metal_is_active() {
  local log="$1"
  grep -q 'whisper_backend_init_gpu: no GPU found' "$log" && return 1
  grep -Eq 'whisper_backend_init_gpu:.*MTL' "$log"
}
```

Inside the process, the correct version does not even look at a log: it
enumerates `ggml_backend_dev_count()` and reads `ggml_backend_dev_name()`.

**Rule:** logs contain the vocabulary of things that did **not** happen.

### A magic number is not compared as text

The ggml magic is `0x67676d6c`, written as a little-endian uint32. The bytes on
disk come out reversed: `6c 6d 67 67`, which read as text is **`lmgg`**, not
`ggml`.

`head -c 4 file` = `"ggml"` rejected **every valid model**, including the
reference one distributed by Homebrew. Compare in hexadecimal.

### The magic alone does not validate a file

An interrupted download has the right first bytes. Worse, whisper.cpp accepts a
truncated model as an "empty model for testing" and returns a **valid**
context. The first inference kills the process with `std::out_of_range`, a C++
exception that no Swift `try` intercepts.

Reproduced: 100 KB of the real model on the production path → `exit 134`, no
warning, no icon, no menu. The app simply did not open.

**Rule:** magic **and** a size floor proportional to the real artifact. A 50 MB
floor for a 547 MB model approves a truncated download.

And a written rule is not an applied rule: until 2026-08-29 this paragraph
already existed and the floor was 50 MB in three of the five places that
validate the model (`ModelStore.minimumBytes` in the app, `fetch-model.sh` and
`setup-bench.sh`); only `install.sh` and `verify-install.sh` used 400. It became
400 MB in all five, and on the bench the floor is per model (130 MB for the
181 MB `small`). Since 2026-12-22 there are four: `fetch-model.sh` compares the
SHA-256 pinned in it, which refuses a cut download at any size, and the floor
of 400 MB stays in the app, `install.sh`, `verify-install.sh` and
`setup-bench.sh`. Cost of checking: one `grep` for the number.

---

### The installer shipped a two day old binary and everything downstream agreed

`install.sh` compiled only when `build/NeverType.app` was missing:

```bash
if [ ! -d "$SOURCE" ]; then
  bash "$REPO_ROOT/scripts/build-app.sh" || fail "the build failed."
fi
```

Measured 2026-09-06. Three commits of source changes, `bash scripts/install.sh`,
and the app in `/Applications` was the bundle built two days earlier. Nothing
complained. The script quit the running instance, copied, ran `codesign --verify
--deep --strict`, passed, reopened the app, and printed `done`. The signature
was valid because the stale bundle was correctly signed.

It is the Don't from `conventions.md`, reusing a compiled artifact because the
file exists, and it lands on the outcome the `pkill` comment eleven lines below
is written to prevent: the person keeps running the old binary thinking they
updated. `update.sh` was never affected, because it calls `build-app.sh`
explicitly before `install.sh`. The trap is for whoever changes code and runs
`install.sh` alone, which is the loop `CLAUDE.md` describes.

**Two checks agreed with the wrong answer before one disagreed.** The binary in
`/Applications` had today's mtime, because `cp` writes one. Its SHA-256 matched
`build/NeverType.app`, which proved only that a stale artifact matches a copy of
itself. `strings | grep -c TranscriptionProgress` returned 0, and that looked
like evidence until the same grep returned 0 on the old binary too: a test that
answers the same thing in both worlds measures nothing.

What settled it was a **control**. `FocusHandback`, a type that exists in both
versions, appeared 4 times in the bytes while the new type appeared 0. The
difference between the two counts is the measurement; either count alone is
noise.

```bash
grep -ac NewTypeName  /Applications/App.app/Contents/MacOS/App   # 0
grep -ac OldTypeName  /Applications/App.app/Contents/MacOS/App   # 4, so the test works
```

The bundle also stamps `NeverTypeCommit` in `Info.plist`, and it said `c65361e`
against a HEAD of `0736d3e`. That comparison is one line and would have caught
it first:

```bash
[ "$(defaults read /Applications/NeverType.app/Contents/Info.plist NeverTypeCommit)" \
  = "$(git rev-parse --short HEAD)" ] || echo "installed app is not this checkout"
```

**Rule:** a build step that can be skipped will be skipped on the run that
matters. Let the compiler decide whether there is work, instead of guessing from
a directory's existence: `swift build` with nothing changed costs about 4 s. And
when checking whether an artifact contains a change, measure a difference
against a control, never a single count.

## Concurrency the compiler does not see

### A closure inside a `@MainActor` method inherits the isolation

This one took the app down twice, and the first fix did not work.

The `AVCaptureDevice.requestAccess` callback arrives on a background queue.
Using `MainActor.assumeIsolated` there is asserting something false, and Swift
checks it at runtime: `EXC_BREAKPOINT` in `_swift_task_checkIsolatedSwift`.

The obvious fix (swapping the body for `Task { @MainActor in }`) **does not
solve it**. Closures written inside a `@MainActor` method inherit that isolation
by inference, and the check trips in the **outer** closure, before reaching the
body.

The way out was the async API, which has no closure:

```swift
Task { @MainActor in
    let granted = await AVCaptureDevice.requestAccess(for: .audio)
    self.render(granted ? .idle : .blocked)
}
```

**Cruel detail:** the path only runs when the permission is *undetermined*. In
any test with the permission already granted, the bug does not appear.

### `AVAudioNodeTapBlock` is not `Sendable`, and the build comes out clean

The audio tap runs on a real-time thread; `stop()` runs on main. Both touched the
same `AVAudioFile` and the same converter with no synchronization. Swift 6 with
strict concurrency **does not complain**, because the block's type is not
marked.

The fix: the tap only copies the buffer and dispatches to a serial queue that
owns the state; `stop()` uses `queue.sync` as a barrier. `removeTap` does not
guarantee the absence of a callback in flight.

### The SDK annotates `@Sendable` underneath the code, and the build breaks with nobody touching it

The opposite of the previous item: here the compiler started seeing **more**, on
another machine, in code that did not change.

`Resampler.convert(_:)` handed the converter a block that captured a `var`
(`supplied`) and the input `AVAudioPCMBuffer`. It compiled on the machine where
the project was born, with Command Line Tools only. The compiler version there
**was not recorded**, which is half of this pitfall. On a clean clone of
the same commit (`0d7efbe`), with Apple Swift 6.2.3 (swiftlang-6.2.3.3.21), full
Xcode and SDK MacOSX26.2, `swift build --build-tests` and `swift test` exit with
1 and three errors, measured on 2026-08-29:

```
AudioRecorder.swift:90:20: error: capture of 'input' with non-Sendable type 'AVAudioPCMBuffer' in a '@Sendable' closure
AudioRecorder.swift:84:16: error: reference to captured var 'supplied' in concurrently-executing code
AudioRecorder.swift:88:13: error: mutation of captured var 'supplied' in concurrently-executing code
```

The last line of the output is `error: fatalError`, which says nothing. The
cause is above. And it is the block's type. Read in the header,
`AVFAudio.framework/Headers/AVAudioConverter.h`, line 154 (the same line in the
Command Line Tools' `MacOSX26.2.sdk` and in Xcode 26.2's `MacOSX.sdk`):

```objc
typedef AVAudioBuffer * __nullable (^ NS_SWIFT_SENDABLE AVAudioConverterInputBlock)(AVAudioPacketCount inNumberOfPackets, AVAudioConverterInputStatus* outStatus);
```

The `NS_SWIFT_SENDABLE` is in `MacOSX26.sdk` (26.0) and in 26.2, and **is not in
`MacOSX15.4.sdk`**: `grep -c "NS_SWIFT_SENDABLE AVAudioConverterInputBlock"`
gives 0 there. The annotation came in with SDK 26.0, and Apple's public
documentation still shows the `typealias` without it: the docs are not the SDK.
In Swift 6 with strict concurrency, every type Apple starts marking becomes an
error in code nobody touched.

The origin machine measured macOS 26.2 on 2026-08-28 and compiled. The only
explanation consistent with the facts is that the Command Line Tools there have
a 15.x SDK, not updated. That is inference, not measurement: nobody checked
there, and the compiler version there is still unknown.

The fix: the buffer sits in an `OSAllocatedUnfairLock<AVAudioPCMBuffer?>`
(`Sendable`, macOS 13+), which the block empties on the first call and answers
`.noDataNow` afterwards. No `@preconcurrency import`, no looser
`-strict-concurrency`, no `@unchecked Sendable`: each of those erases the
diagnostic instead of handling the case, and an honest red is worth more than a
green obtained by loosening the ruler. On which thread the converter calls the
block Apple does not document (only that the parameter is non-escaping); the
lock costs nanoseconds and makes the answer unnecessary.

Afterwards, measured on 2026-08-29 on the same machine and the same tree:
`swift build --build-tests` exits 0, **0 errors, 6 warnings (the same 6 as the
broken round, none new)**; `swift test --disable-xctest
--enable-swift-testing` exits 0, **81 of 81 tests in 12 suites**, 1.507 s.

**Rule:** "it compiles here" without `swift --version` and
`xcrun --show-sdk-version` written down is not reproducible. Record both along
with the measurement. Apple moves the `Sendable` ruler with every SDK.

### An older toolchain refuses what CI's newer one accepts

The twin of the item above, running in the other direction. There the compiler
started seeing more and broke code nobody had touched. Here the compiler on the
documented install path sees less than the one CI uses, and the commit that CI
approved does not build.

`FocusHandback` reached `main` in #6 with four call sites shaped
`(hide ?? Self.systemHide)()`, an unapplied reference to a `@MainActor` static
serving as the default for an injected closure. CI passed on the commit: run
33884872858, `macos-15` and `macos-26`, conclusion `success` on
`9e2a0750d6027bcb1357d5fb3c27728bf1dff5f6`. On a colleague's machine the same
commit failed on 2026-09-04 with four errors, one per call site:

```
FocusHandback.swift:63:28: error: call to main actor-isolated static method 'systemIsActive()' in a synchronous nonisolated context
```

Measured there: Apple Swift 6.0.3 (swiftlang-6.0.3.1.10), `xcode-select -p`
answering `/Library/Developer/CommandLineTools`, macOS 26.2, Apple Silicon.
6.0.3 forms the function value from `Self.systemIsActive` in a nonisolated
context and rejects it at the reference, ahead of any call. 6.2.3 accepts the
same line: `swiftc -typecheck -swift-version 6` of the committed file exits 0
on the author's machine, so nothing local reproduces the failure.

What made the construct look safe is that `TextInjector` carries the identical
`??` shape in three places and compiles on both toolchains. Its statics are
nonisolated, so the value being formed is a plain `() -> Bool`. The four in
`FocusHandback` are isolated through the type, and the value has to be
`@MainActor () -> Bool`.

The fix is a closure literal at each site, `?? { Self.systemHide() }`, which
takes `@MainActor` from the contextual type and calls the static from a body
already on the main actor. The same inference the first item of this section
warns about is the one that rescues this one. Verified on 6.0.3 by the
colleague, exit 1 with 4 errors before and exit 0 with no warnings after, and on
6.2.3 here, `swift build` plus 169 of 169 tests, exit 0.

The gap: the runners select a full Xcode, and `docs/INSTALL.md` sends the person
to `xcode-select --install` with no floor on the version. A Command Line Tools
install that has sat unupdated satisfies that sentence and carries 6.0.3. No job
builds with it.

Closed the same day. A third matrix entry selects Xcode 16.2 on `macos-15`,
which reports `Apple Swift version 6.0.3 (swiftlang-6.0.3.1.10)` and SDK 15.2,
the same swiftlang build the colleague measured. Every job now prints
`xcode-select -p`, `swift --version` and the SDK version, because the report had
to say the CI Swift version was not measured.

### The floor was a guess, and the job caught it in one run

The first pin on that job was Xcode 16, Swift 6.0.0 and SDK 15.0, chosen so the
job would test the floor the documentation claimed. It failed on the first run,
in a file nobody had touched:

```
AudioRecorder.swift:402:29: error: capture of 'self' with non-sendable type 'AudioRecorder' in a `@Sendable` closure
AudioRecorder.swift:402:41: error: capture of 'copy' with non-sendable type 'AVAudioPCMBuffer' in a `@Sendable` closure
```

This is the `NS_SWIFT_SENDABLE` item above appearing a third time. In that one, a
newer SDK started marking a type and broke code nobody had touched. In this one,
the same two captures compile from 6.0.3 onward and stop compiling on 6.0.0.
Which change between those two releases moved the line was not chased: the job
answers the question that mattered, which is the oldest toolchain to support.

So `scripts/build-app.sh` enforces 6.0.3, not the 6.0 of the manifest's
`swift-tools-version`, and it compares with `sort -V` so that 6.0.10 counts as
newer than 6.0.3. The boundary was exercised with a fake `swift` on PATH:
5.10, 6.0, 6.0.0 and 6.0.2 refused, 6.0.3, 6.0.10, 6.1, 6.2.3 and 7.0 accepted.

**Rule:** a green CI proves the commit builds on the runner's toolchain. The
toolchain in the install instructions is a second one, and while no job runs it,
the person installing is the test. A minimum version that no job compiles is a
guess: this one was read off the manifest and was wrong by three patch releases.

### A Swift 6 compiler can load a PackageDescription older than itself

Reported on 2026-09-01 by someone installing from these instructions. `swift
build` fails at the manifest, and so does a package whose whole content is
`print("hi")`:

```
Invalid manifest
ld: symbol(s) not found for architecture arm64
  Package.__allocating_init(... swiftLanguageVersions: [SwiftVersion]? ...)
```

Two machines, macOS 15.3.1 with CLT 16.4 and macOS 26.5.1 with CLT 26.6. The
first reading is that Apple's Command Line Tools are broken, and it points at
the wrong thing. In SwiftPM 6 `SwiftVersion` is a typealias of
`SwiftLanguageMode`, so a 6.x dylib does export that initializer, mangled under
the new name. A healthy CLT 26.2 builds the same smoke package here, and the
manifest object references `swiftLanguageModes`.

The tell is the other error the same person saw, `extra argument
'swiftLanguageModes'`. It says the compiler loaded a **pre-6 PackageDescription
from outside the Command Line Tools directory**: a second toolchain on the
machine, an environment variable (`TOOLCHAINS`, `SWIFT_EXEC`, `SDKROOT`,
`DEVELOPER_DIR`) or a stale module cache.

Root cause on that machine is still unconfirmed. It is written down anyway,
because the symptom names the wrong culprit and the next person will read the
linker error the same way.

`build-app.sh` refuses below Swift 6.0.3 since 2026-09-04, naming the version
and the `xcode-select -p` path. That guard reads the compiler, so it does
**not** catch this one: the compiler is fine and the library sitting next to it
is not. What separates the two:

```bash
xcode-select -p                                        # which developer dir
swift --version                                        # compiler version
env | grep -E 'TOOLCHAINS|SWIFT_EXEC|SDKROOT|DEVELOPER_DIR'
swift build -vv 2>&1 | grep -i packagedescription      # prints on a manifest compile
```

**Rule:** a version check on the compiler says nothing about which
PackageDescription it will load. When a manifest fails on a toolchain that
should support it, read the environment before blaming the vendor.

### Query-then-decide is not mutual exclusion

`NSRunningApplication.runningApplications(withBundleIdentifier:)` to guarantee a
single instance fails on simultaneous launches: it is two steps, and the
LaunchServices registration is asynchronous. **3 out of 3** attempts ended with
two instances.

With two global key monitors, one dictation becomes two recordings, two
transcriptions and two ⌘V. `flock` solves it in one indivisible step.

### `.timeLimit` does not end a test stuck on a continuation nobody resumes

The audit of 2026-10-15 reintroduced a bug on purpose: the launch rule asking
again for a microphone already answered. The test's fake prompt was a
continuation only the test resumed, the test was not expecting a request, and
instead of failing the suite stopped. The process was killed after **10 minutes**.

The obvious fix is a `.timeLimit`, and it went in. It does not do the job. On
2026-10-16, with `.timeLimit(.minutes(1))` on the test, the same shape of hang
ran for **4 min 11 s** with no time-limit issue in the output, until the process
was killed with `kill`. Measured again on 2026-11-05, one run each way: under a
pseudoterminal the time-limit issue comes out at **65.7 s** and the test stays
stuck; through a pipe not one swift-testing line appears before the `kill`,
because the buffered output is lost with the process. A test that hangs is worse
than one that fails: the run has no verdict, and in CI it spends the job's
timeout to say nothing.

The way out is a test that does not wait on something that may not come back.
The fake answers at once unless the test is about to hold it open, so a
regression fails on the recorded steps:

```swift
if journal.holdsAnswer && journal.pendingAnswer == nil {
    await withCheckedContinuation { journal.pendingAnswer = $0 }
}
```

Where the test does hold it, it runs the code in a separate `Task` and waits a
bounded number of `Task.yield()` turns for the state it expects, then resumes
what it opened. The sabotage of the first paragraph then dies in **0.71 s**.

**Rule:** a time limit is a net, not a way out. A test that awaits a continuation
has to be the one guaranteed to resume it, on every path, including the one where
the code under test is wrong.

---

## Audio

### Silence at the end becomes a sentence nobody said

Whisper does not treat silence as an absolute constraint. It predicts plausible
text, and a quiet final window can become a short continuation of the sentence
before it. This appeared repeatedly in daily use, usually as a final question.

Measured 2026-09-06 on one 28.6 s dictation. The recording's speech ended with
`De verdade?` and its last 2.2 s were silence and room noise. The text saved by
the app ended with `De verdade? O que é isso?`. Transcribing the WAV again
dropped the invented question, which also showed that the decoder result can
change after tiny differences in input precision: the app reads float samples
from memory and the WAV holds their 16-bit copy.

Changing a text threshold cannot prove which words had sound behind them. The
fix runs Silero VAD, already supported by the pinned whisper.cpp, before the
decoder. The 864 KB VAD model ships inside the signed app. It is checked by
magic, size and a pinned SHA-256 during the build. A 200 ms pad protects the
edges of speech, and silences shorter than 500 ms remain natural pauses.

The warm-up bypasses VAD deliberately. Its input is one second of silence, so
VAD would return before Whisper ran and the first real dictation would pay the
decoder's warm-up cost again.

The 28.6 s recording is gone, and re-transcribing its 16-bit copy already
dropped the question, so it never served as an A/B for the filter. The
reproduction that does: 26 s of `fixtures/04-long-dictation.wav` from 12.2 s,
which ends at a natural pause, plus 2.2 s of low-level noise. Without VAD the
text gains `E aí,` after the last real word, or an ellipsis at a quieter tail
level; with VAD it stops at the word. Deterministic across repeated runs.

A synthesized voice is not a substitute here. On a `say` clip of the same
shape, VAD **added** a repetition, `De verdade? De verdade?`, at 200, 225 and
300 ms of padding and not at 150, 175 or 250. Truncating the same audio by hand
to the lengths VAD produces never repeated, so it was the filter and not the
length. It never appeared on recorded audio: 4 arbitrary 26 s slices and 5
slices ending at a natural pause, at six padding values, showed ordinary
punctuation variation and no repetition. The padding stayed at 200 ms on that
evidence.

`whisper_full_n_vad_segments` reports a stale count. In the pinned v1.9.2,
`whisper_vad_filter` clears `state->vad_segments` only in the branch it takes
when it found at least one segment, so a silent run leaves the previous run's
vector in place. The app holds one `Transcriber` for its lifetime, so a silent
dictation after a 400 s one reported 67 segments while returning empty text.
`Transcriber` reads the count only when the call produced text.

**Rule:** remove non-speech before asking a generative speech model for text.
An empty decoding is stronger evidence than a plausible sentence over silence.

### The converter holds back samples, and the end of the speech disappears

`AVAudioConverter` keeps samples inside the resampling filter between calls.
During the recording that does not matter: the residue comes out on the next
call. At the end, it matters: **982 frames held back in 1 s of audio at
48 kHz**, which is 61 ms. That is exactly where the end of the sentence is.

Without draining, the last word of every dictation vanished.

### One call does not drain the converter

The converter fills up to the capacity of the output buffer and keeps the rest.
Assuming one call is enough worked for downsampling and truncated on upsampling:
**3744 frames lost** converting 8 kHz (a Bluetooth headset in HFP mode) to
16 kHz. It has to be pumped until dry.

### A stopped audio engine still holds the microphone

An `AVAudioEngine` that is stopped but alive keeps the input node configured, and
macOS keeps counting the app as a microphone user. The system indicator stays
lit the whole time. The instance has to be born and die with each use, including
on the error path:

```swift
var started = false
defer { if !started { self.engine?.reset(); self.engine = nil } }
```

### Opening a Bluetooth headset mic loses the start of dictation

Opening the default AirPods Pro input switched the headset from A2DP to HFP.
On 2026-12-13, the first **1.4 s were exact digital zeros** in an 11.5 s
`last.wav`. Speech began at 1.5 s. When a Bluetooth input is the default and
the lid is known to be open, NeverType selects an available built-in mic for
its own engine. A closed lid disconnects the built-in mic in hardware, so a
closed or unreadable lid leaves the system default in use.

The engine is created and released for each dictation to free the microphone
between uses. Keeping the headset mic open would keep the system microphone
indicator lit and hold playback in HFP at phone quality.

### The first audio use of a process waits for the component list

The first `AVAudioEngine` of a process, and its input node, make macOS hand
over the audio component list. That call is synchronous. When the service that
answers it (`com.apple.audio.AudioComponentRegistrar`) is down, launchd starts
it and it scans the Carbon components before replying. On 2026-12-22 the first
dictation after launch took **1,527 ms** from the key to the microphone; the
next three took 68, 71 and 72 ms. The scan alone took 1.31 s, the main thread
was stuck the whole time, and the speech in it was not recorded. Two taps made
during the wait arrived together at the end: a dictation of 0 samples and a
refusal. The service quits and comes back by itself through the day: 12 scans
of 1.1 to 2.8 s between 07:20 and 16:03.

At launch, NeverType looks up the HAL output unit with `AudioComponentFindNext`
on a detached high priority task (`AudioComponents.warmUp`), which pays the
wait while nobody speaks. With the service up the lookup costs 3 to 14 ms in a
new process and 0.001 ms the second time. The session log says
`audio components: ready in N ms`.

### A stuck microphone holds `engine.start()` for 10 s

On 2026-12-26 the Mac woke up with the microphone open in another app since
before the sleep. From then on the built-in microphone gave no audio to
anybody: macOS logs `could not establish a timeline after waiting 10000000
microseconds` and returns `kAudioHardwareNotRunningError` (1937010544, `'stop'`)
after those 10 s. `engine.start()` ran on the main thread, so seven presses
froze the app for 71 s out of 97, and the presses made during one wait arrived
together and started the next. The first instant nobody held the microphone, it
opened in 34 ms.

`MicrophoneStart` runs the start on a queue of its own and waits 3 s, six times
the slowest of 96 healthy starts (median 40 ms, maximum 511 ms). A start still
running then is abandoned: it closes its own engine when it returns, and until
then every press is refused before touching CoreAudio.

**Rule:** a synchronous call that waits on hardware gets a deadline, and the
thread that gives up never touches what the other one is still using.

---

## macOS: things that vanish without an error

### A global key event does not prove Accessibility is available

The app checked Accessibility at launch and assumed the global modifier monitor
would receive nothing without it. On a real installation, macOS still delivered
the trigger: the app recorded the whole dictation, transcribed it and only then
failed to post the synthetic ⌘V. The person saw every sign of success until no
text appeared.

The permission is now queried on every trigger. If it is missing, recording is
blocked before audio is captured and a modal warning offers the exact System
Settings page. A slashed menu icon and a log line are diagnostics, not feedback
for an action the person just attempted.

**Rule:** validate the permission at the operation it protects, and make a
refusal reach the person without requiring them to open a menu or read a log.

### An `NSStatusItem` created before `setActivationPolicy` is discarded

And the object keeps answering `isVisible = true` and `frame.width = 30`. The
app's log said everything was fine while nothing was drawn on screen.

Create the item inside `applicationDidFinishLaunching`, after the policy.

### A non-template image is black on a black background

A *template* image is the one macOS repaints to match the bar's background.
Setting `isTemplate = false` to be able to tint it red made the symbol be drawn
in its natural color (black) and vanish against the dark bar.

And `contentTintColor` **only tints template images**, so the intended red did
not happen either. The icon was invisible exactly while recording.

The red tint was retired on 2026-08-30 when the microphone symbol became the
custom monochrome NeverType mark. The image remains a template so macOS always
chooses a legible color. `contentTintColor` is deliberately nil. Recording now
changes the menu bar mark into a waveform, and the always-visible overlay moves
the same three bars with the live microphone level.

**Rule:** keep menu bar artwork as a template for contrast. A tint is an
optional state signal and requires the template flag too.

### In full screen there is no menu bar

An app whose only feedback is the tray icon has no feedback at all in the mode
most applications are used in. The way out is an `NSPanel` with
`level = .screenSaver` and a `collectionBehavior` that includes
`.fullScreenAuxiliary`.

### `IsSecureEventInputEnabled()` is a session-wide flag

It is not "password field in focus", despite what the name suggests. Any process
can turn it on (including one with no interface, in the background), and some
apps turn it on and forget to turn it off. An app that depends on it to decide
whether to paste can stay mute indefinitely because of another program.

That failure shape decided the design of the second query of the same family,
added on 2026-08-30: asking the Accessibility API whether the focused element
takes text, so the ⌘V does not go out as an arbitrary shortcut. The API answers
for a button and a menu item, and on an Electron window, a Java window, a
terminal that draws its own screen or an app with no Accessibility support it
answers something nobody can classify. A check like that has two ways to be
wrong, and they do not cost the same: pasting where it should not have leaves a
stray ⌘V, and refusing where it should have pasted leaves the person with a
dictation they already spoke and an app that did nothing. So only a positive
"this takes no text" stops the paste. An API error, a missing permission, a
timeout and an unrecognized role all mean "paste", and the whole check is
switchable off with a `defaults write`.

**Rule:** a check whose false negative makes the app look broken answers "yes"
whenever it does not know, and it ships with a way to turn it off.

### `security find-identity -v -p codesigning` filters by trust

A self-signed certificate never appears in that list, **even while working
perfectly** for `codesign`. Using that command as an existence test makes the
script recreate the certificate on every run. On macOS that revokes the
Accessibility permission every time, because TCC anchors on the certificate.

Use `security find-identity <keychain>`, without the filters.

### Hardened runtime is incompatible with third-party dylibs

Turning on `--options runtime` enables library validation, which refuses to load
code signed by another team. With Homebrew dylibs the app dies in dyld:

```
code signature not valid for use in process:
mapping process and mapped file (non-platform) have different Team IDs
```

There is no middle ground: either static linking, or no protection. For a process
that holds Accessibility (able to read and inject keys across the whole system),
the protection is worth the work of compiling statically.

### Quitting with the model loaded ended in SIGABRT

Quit from the menu worked on screen, and macOS logged it as `exited due to
SIGABRT` (2026-12-22). `NSApplication.terminate(_:)` ends in `exit()`, and
`exit()` runs the C++ static destructors. ggml's Metal backend keeps its
devices in one, and freeing a device asserts that no Metal resource is left
(`GGML_ASSERT([rsets->data count] == 0)` in `ggml-metal-device.m`, whisper.cpp
v1.9.2). The model is still in GPU memory at that point, on purpose.

Measured in a test app with the same `vendor/` libraries and the
`large-v3-turbo-q5_0` model: the order of a normal quit is
`applicationWillTerminate`, then `windowWillClose` of each open window, then
the `exit()` handlers, then the abort, with the model idle and mid
transcription. Calling `_exit(0)` from `applicationWillTerminate` exits clean,
and `windowWillClose` never comes, which is where the vocabulary window saves.

The app registers `atexit { _exit(0) }` in `applicationWillTerminate`. The
handlers run last registered first, and ggml's is queued when the model loads,
so this one runs ahead of it, after the windows close. In the same test app
that gave `exited due to exit(0)` with the model idle, loading and mid
transcription. SIGTERM from the install scripts runs none of this and is
unaffected.

CI cannot see this crash. What the model leaves on the GPU is a Metal residency
set, and GitHub's Macs return nil for one (Apple Paravirtual device, macOS 15
and 26), so the app without the handler left with `exit(0)` there too. On a real
Mac, quit from the menu and read how launchd recorded it:

```bash
log show --last 5m --style compact --predicate 'process == "launchd"
  AND eventMessage BEGINSWITH "exited due to"
  AND subsystem CONTAINS "com.nevertype.app"'
```

---

## User state

### A scheduled restoration needs guards

Inserting text through the clipboard requires saving and giving back what was
there. Giving it back after a fixed delay, unconditionally, destroys data in two
ways:

1. **Any write in the following N ms is reverted**: a ⌘C by the user, Universal
   Clipboard, a clipboard manager.
2. **Two insertions inside the window** leave the first one's text in place of
   the original contents, permanently: the second one snapshots the pasteboard
   already contaminated by the first.

Three guards solve it: a **generation** per operation (only the most recent
restoration counts), the **inherited snapshot** of a pending restoration (it
gives back the original contents, not the intermediate ones) and the
**`changeCount`** (it gives up if someone wrote in between).

And mark the item with `org.nspasteboard.ConcealedType`, or every insertion
enters the history of clipboard managers and survives the restoration.

The delay itself has no right value that anyone here measured, and it was fixed
at 0.6 s until 2026-08-30. Two things came out of looking at what other tools
do. First, everybody times it: espanso restores after 300 ms, QuiCopy after
100 ms, and the one attempt in this repository to replace the timer with a
signal from the system worked and broke pasting in Slack (that is its own story,
in `.vibeflow/specs/devolucao-observada-do-pasteboard.md`). A number nobody
measured belongs to the person running the app, so it moved into a
`UserDefaults` key.

Second, espanso also waits 300 ms **before** firing the paste shortcut, because
firing it before the content is on the clipboard makes the operation fail. That
one was not copied. `NSPasteboard.writeObjects` is synchronous, its result was
already checked, and the item carries concrete bytes with no data provider to
defer anything: what was missing was confirming it by effect. Reading the string
back out of the pasteboard and comparing it costs one round trip and proves what
a 300 ms wait only assumes. A wait of 300 ms would also have been half the cost
of the whole dictation.

**Rule:** when a fixed delay is standing in for a check, look for the check
first. When there is no check to be had, the number belongs to whoever pays for
it being wrong.

### A privacy comment ages with nobody watching

`main.swift` opened with: *"A single file, overwritten… the app keeps no history
of anything you said."* It was true when it was written. On 2026-08-29 there were
three copies of what the person said on disk: `historico.json` (30
transcriptions), `nevertype.log` (the text of **every** transcription of the
session, which no document mentioned and "Clear History" did not delete) and
`last.wav` (the whole recording, which "Clear History" did not delete either).

None of them was a behavior defect. The history is deliberate and documented.
The defect was the sentence: a categorical negative inside the source, for
whoever asked "does it keep what I said?". Today the log keeps time and size,
never the text; "Clear History" deletes the JSON and the WAV; and the comment
lists the files.

**Rule:** a privacy claim is checked against the disk (`ls` in the app's folder
after dictating), not against the intention of whoever wrote it.

---

## Shell

### `set -e` plus `pipefail` make fallbacks unreachable

```bash
load_ms=$(grep -i 'load time' "$log" | sed ... )
[ -n "$load_ms" ] || load_ms=0     # never runs
```

If the `grep` does not match, the pipeline returns non-zero, `set -e` takes the
script down at the assignment, and the next line does not run. Wrap it in
`{ grep ... || true; }`.

### `trap ... RETURN` does not fire on `exit`

A function that creates a temporary directory and cleans up with
`trap ... RETURN` leaves the temporary behind when the script exits through an
error. In our case a passwordless RSA key was left in `$TMPDIR`. Add a
`trap ... EXIT`.

### `osascript` to control an app asks for Automation authorization

Sending an Apple event to a new app requires a TCC grant, and macOS opens a
modal dialog, hanging the script until someone answers, with no hint of why.
Use `pkill` and wait for the process to disappear.

### A fixed `sleep` waiting for a process is not waiting

If the process takes longer than the `sleep`, the script carries on under a
false premise. In the installer, that made the person keep running the old
binary thinking they had updated. Wait for the condition, with a limit and an
explicit failure.

---

## Measurement

### Wall-clock time measures the disk cache too

The bench measured `wall − load_time` to estimate the "hot" cost. With the page
cache cold, the same model scored **5087 ms of wall-clock against 976 ms of
actual processing**. The ~4 s were the fault-in of 547 MB coming from disk,
which the internal "load" counter does not cover.

The verdict against the latency ceiling depended on whether the model was
cached or not. The fix: warm the cache before measuring, and use the process's
internal stopwatch.

### One sample is not a measurement

Latency declared within target based on **one** dictation, of the cheapest
possible size, read from the log the app itself writes. The number turned out
right, and the method did not support the conclusion: it measured no variance,
exercised no worst case, and the instrument was the very object being measured.

### The wrong language token sometimes transcribes and sometimes translates

With the language fixed at `"pt"`, the first six English utterances tried came
back with **0 errors in 160 words**, and the conclusion looked safe: the model
transcribes English even when told the speech is Portuguese. The next ten
overturned it. Measured 2026-12-22 with the app's model and parameters over 24
native English utterances, 23 macOS voices and one human recording: 6 came back
translated into Portuguese, among them the human one, whole. "My email is not
working, can you reset the password?" became "Meu email não está funcionando,
você pode resetar o password?". With `"en"`, 0 errors in 324 words. Which way
it goes depends on the utterance, not on a setting, so a small sample that
happens to land on the transcribing side proves nothing.

The fix asks the model which language it heard (`Transcriber.swift`), and that
question leans on two things the pinned whisper.cpp v1.9.2 does and does not
promise. `whisper_decode` over the context's default state reads the encoder
output `whisper_full` just left there, and calling it from inside
`encoder_begin_callback` does not disturb the window loop: on a 46 s Portuguese
dictation the text came out identical with and without the question at the
second window. And a callback that returns `false` breaks the loop with
`whisper_full` returning 0, not an error code, which is why `decode` reads the
probe's answer instead of the return value. When bumping the version, check
both in `whisper_full_with_state` (the callback's place in the seek loop and
what follows a `false`) and rerun `DictationLanguageTests`, whose long
dictation reads the progress numbers to see that the abandoned pass stopped at
its second window.

### One word is not enough to tell the language

The first version of that question took whichever logit was larger, and a
one-word Portuguese answer moved the app to English: "Não." came out "No.",
"Tá." came out "That's it.". The audit found it with macOS voices, and the
measurement behind the fix (2026-12-22, the app's model and parameters) shows
it is the short audio, not the voice: 72 of 118 short Portuguese words in five
macOS voices leaned English, by up to 5.49 in logit, and none of them had more
than 1.12 s of speech. In human speech cut to 1 to 3 s, Portuguese with 1 s or
more reached at most 0.98 of English advantage, 0.58 with 1.5 s or more, and
English never fell below 3.21.

So `DictationLanguage.heard` takes the seconds of speech VAD kept, too. English
needs its logit 2 or more ahead and 1.5 s of speech or more; under 1.5 s the
previous language stays; below 2 of advantage the answer is Portuguese at any
length. Over 329 utterances that kept 189 of 189 Portuguese ones in Portuguese
after Portuguese and, with 1.5 s or more, switched right in 42 of 42 to English
and 48 of 48 back. The way back does not wait for length: "Não, obrigado."
after English has an advantage of -8.10 and returns to Portuguese even short.

---

## The pattern behind almost all of them

The worst defects in this list have the same shape: **the program reported
health while reality was something else.**

The log said the icon had been drawn. The object said it was visible. The `grep`
found "metal". The counter said how long it took. The `try?` said it had
protected. None of them was lying: each answered precisely a question that was
not the one that mattered.

The rule that remained: **verify the effect, not the intention.** Enumerate the
device instead of searching for its name. Compare the bytes instead of the text.
Measure from outside the process. And when a failure path has never been
exercised, treat it as not implemented, because in four audits, no unexercised
failure path was correct.
