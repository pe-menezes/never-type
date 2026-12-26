# NeverType reference

What the app does once it is installed, item by item. The `README.md` covers
what it is, what it requires and how to install it.

## Recording

- Hold the key, speak, release. Any regular key, or Esc, pressed during the hold
  cancels and discards the audio. Locked in hands-free, only Esc does, and the
  log says which one it was (`cancelled: Esc pressed in hands-free` or
  `cancelled: regular key pressed during the hold`).
- The key is a modifier on either side, Fn, or a mouse button from the third
  on. Not every modifier: ⇧ and Left ⌘ are refused, and the table under
  [Choosing the key](#choosing-the-key) says why. A modifier pressed on its own is inert for the application in front and
  for the system, which lets NeverType observe it in listen mode without
  intercepting the event. A mouse button is listened to the same way, and its
  click still reaches the app in front: in a browser, button 4 is Back. A
  button remapped by the mouse software never reaches NeverType, and neither
  does Fn on a keyboard that handles it in firmware. The menu keeps three quick
  picks, Right ⌘, ⌥ and ⌃, and the rest is chosen by pressing it, in the panel
  described under [Choosing the key](#choosing-the-key).
- Switching keys in the middle of a hold ends that recording and keeps what was
  said: it is transcribed into the history, under **Copy Last Transcription**,
  and not pasted, since the menu has taken the focus from where you were
  speaking. The new key works at once, without waiting for the transcription.
  The log says why the recording ended and, once the text is ready, that it
  went to the history without pasting.
- Two taps lock into hands-free, and the recording continues with the key up.
  One tap finishes and transcribes, Esc discards, and a regular key leaves the
  recording running. A keystroke or Esc cancels while the modifier is down,
  where it means you were pressing a shortcut, and also in the 300 ms after a
  first tap, with the key already up. A tap is a hold under 250 ms, and the
  second one has 300 ms to arrive.
- Hands-free can be turned off, in its own item in the menu. Off, two taps no
  longer lock: the key records while it is held, the release finishes it, and a
  tap under 250 ms concludes on the release, with no 300 ms wait for a second
  one. Switching it while a recording is running ends that recording, because
  the gesture holding it open goes with the switch, and keeps what was said in
  the history, without pasting, the same as changing the key mid-recording.
- A second key can lock hands-free with one tap. **Choose a hands-free key…**,
  in the Hands-free submenu, opens the same panel for it: one tap locks the
  recording, the next tap finishes and transcribes, Esc discards, and the
  trigger's own tap finishes as well. The press asks and the release decides,
  so a regular key in between cancels, the rule the trigger's own hold has:
  with Left ⌃ chosen, pressing ⌃C is a shortcut and not the start of a locked
  dictation. Locked, the same shortcut only takes the finish back, since typing
  never ends a hands-free dictation. The tap also works while the trigger is
  still held: hold Right ⌥, speak, tap Right ⌘, and the recording is locked
  without releasing the trigger and without a second tap. That is the chord this app can
  offer. A chord with a regular key, ⌘ Space or ⌥ Space, would reach the app
  in front (Spotlight, Raycast, Alfred, a non-breaking space), since the app
  listens without intercepting. The panel refuses the trigger for that
  role (`That is the push-to-talk key. Pick another one for hands-free.`), and
  picking the hands-free key as the trigger from the quick picks removes it,
  with `hands-free key removed: it is now the trigger` in the log. The choice
  is saved and comes back on the next launch. With hands-free off, the second
  key does nothing and its items leave the submenu. The choice stays saved and
  waits for the mode to come back.
- An empty transcription is dropped. The app writes one line to the log and
  leaves the history as it was. Under one second of audio that is all: a tap
  or a key held by mistake. From one second on, or after the recorder reported
  an error during that dictation, the pill and the menu bar icon show the
  failure for two seconds: the app cannot tell speech that was lost from
  silence, and whoever spoke needs to know nothing came out.
- Bluetooth headsets go into narrowband HFP (8 kHz) when their microphone
  opens, and macOS cuts the music on top of it. So with a Bluetooth headset as
  the default input and the lid open, NeverType records from the Mac's
  built-in microphone on its own, without changing the system's choice
  (`InputRouting.swift`; the cost that led to it is in `docs/pitfalls.md`,
  "Opening a Bluetooth headset mic loses the start of dictation"). The headset
  is the microphone only with the lid closed or its state unreadable, or on a
  Mac with no built-in microphone. Then the conversion up to 16 kHz works
  (`upsamplesFromBluetoothHandsFreeRate`, in
  `Tests/NeverTypeCoreTests/AudioRecorderTests.swift`), and recognition on
  8 kHz audio is worse.

### Choosing the key

**Other key or mouse button…**, in the Hotkey submenu, opens a panel titled
`Choose the trigger`. It says `Press the key or mouse button to hold while you
dictate.` and, under that, `A modifier key on either side, Fn, or a mouse
button from the third on. Esc closes.` The next press decides:

| Answer | Keys | What the panel says |
|---|---|---|
| Accepted | Right ⌘, Right ⌥, Right ⌃, Left ⌃ | |
| Accepted with a caveat | Fn | Fn also opens the emoji picker unless System Settings > Keyboard sets "Press 🌐 key to" to "Do Nothing". Some keyboards handle Fn on their own, and macOS never sees it. |
| Accepted with a caveat | Left ⌥ | On a US layout, Left ⌥ types the accents, and every accent would start a recording. |
| Accepted with a caveat | A mouse button | The click still reaches the app in front: in a browser, button 4 is Back. A button remapped by the mouse software never reaches NeverType. |
| Refused | A regular key, a combination, or a click with a modifier held | One key on its own. A regular key or a combination would also reach the app in front. |
| Refused | ⇧, either side | Not ⇧: every capital letter would start a recording. |
| Refused | Left ⌘ | Not Left ⌘: every shortcut would start a recording. |
| Refused | Caps Lock | Not Caps Lock: it toggles the keyboard state and cannot be held. |
| Refused | The primary or secondary click | Not the primary or secondary click. A mouse button from the third on works. |

A modifier is accepted on its release, and only if nothing else was pressed in
between: a combination is refused. An accepted key closes the panel and takes
effect at once. A caveat waits for the **Use <key>** button (Return confirms)
before the key counts. A refusal leaves the panel waiting for the next press.
Esc closes it without choosing a key. Five seconds with no press at all show
`Nothing arrived. Some keyboards handle Fn on their own, and a button remapped
by the mouse software never reaches NeverType. Esc closes.` While the panel is
open the current key does not record: the log says `capture panel open:
trigger monitor off`, and `capture panel closed: trigger monitor back on` on
the way out. Opening the panel also ends a recording in progress, hands-free
included, and keeps what was said in the history, without pasting: with the
monitor stopped no key could finish it or discard it, so it would leave the
microphone open with no way out. Closing the panel gives the
focus back to the app you were in, and the orb stays where it was.

The refused keys are refused because of what a false start costs: pressing the
trigger switches the microphone on, plays the start tone and shows the pill,
and the cancel plays the discard tone. A key that is part of typing or of
everyday shortcuts would do all of that on each of them.

## The floating pill

The overlay remains a 34 px orb across all five states. At rest it shows the
NeverType mark. During recording, including hands-free, the mark's same three
bars become a live waveform without changing thickness or position. Bars that
do not move mean no sound is coming in, and the transcription will come back
empty. After the release, the bars collapse into three moving dots in place and
the mark's cursor stays unchanged while the model works. While it works, the
orb's border fills clockwise from the top as the transcription advances, and it
never runs backwards (`TranscriptionProgress.swift`); VoiceOver reads the same
percentage. The menu bar uses the same identity.

When a dictation fails, the orb shows the whole mark crossed by one slash, with
a gap around the slash so it stays readable at 34 px, and VoiceOver reads
`Needs attention`, the menu bar icon's word for its own slash. It shows even
with **Always Show Pill** off, and the menu bar icon stays slashed for as long
as the orb says so:

| What happened | How long |
|---|---|
| The transcription failed | Until the next dictation starts recording |
| The recorder did not open | Until the next dictation starts recording |
| The recorder had an error and no sample at all when it stopped (the log has a line, and the recorder's own error follows) | Until the next dictation starts recording |
| The text could not go in (secure input, no editable field, the paste failed) | Two seconds |
| An empty transcription from one second of audio on, or after a recorder error | Two seconds |
| **Transcribe Again** ended with a file still in `pending/` after failing | Until the next dictation starts recording |
| **Transcribe Again** ended with nothing failed and an empty text from one second of audio on | Two seconds |

A transcription that failed keeps its audio in `pending/`, under the name its
log line gives, until it becomes text or you delete it (below, under What
stays on disk). A recording the menu ended keeps its audio there too when its
transcription fails, and shows the same failure. A dictation whose file never
opened has nothing to keep, and its log line says the audio could not be kept.
**Transcribe Again** in the menu sends what is in `pending/` back to the model
(below, under The menu bar menu), and clicking it also puts away a failure
that stays, as a dictation that starts recording does. The end of an older
two-second failure never takes away a newer one, a dictation that has started
since, or a failure that lasts until the next recording. A recorder error in
the middle of a recording slashes the menu bar icon until the release, and the
orb keeps showing the recording, because the microphone is still open. A
refusal from the menu (**Start NeverType with macOS**, **Check for Updates…**)
and a missing permission slash only the menu bar icon.

Pressing the key when the model did not load at launch does not record. With
both permissions granted, the menu bar icon is slashed, the log says
`model not loaded: recording did not start`, and an alert with one button, OK,
says that recording did not start, gives the reason the load gave (the same
text as the "Model:" line under Option, which names the script to run when
there is one), and says to quit NeverType and open it again once that is
fixed, because the model only loads at launch. The orb does not change, as for
a missing permission. A missing permission comes first: its alert has a way
out that works with the app open. While the model is still loading, and
without Metal, the key records as before.

Pressing the key when the microphone does not answer within 3 s does not
record either (`MicrophoneStart.swift`). The orb and the menu bar icon show the
failure, and an alert names the apps that have the microphone open
(`MicrophoneUsers.swift`). It happens when the Mac wakes from sleep with the
microphone open in another app, and it clears when every app lets go of it:
quitting and reopening NeverType does not help. macOS takes 10 s to give up on
a microphone like that, and until then each press is refused at once with the
same alert.

The pill stays on screen the whole time, idle included, and serves as a
heartbeat, since a windowless app that dies leaves the screen looking exactly as
before. It is born in the bottom right corner and it is draggable. Drop it near
an edge and it snaps, and the position is remembered. It also survives
full-screen applications, where the menu bar is hidden.

Clicking it opens the same menu the menu bar icon opens, next to the orb. The
two gestures share one button, and 3 px of travel separate them: under that it
is a click, and from there on the orb follows the pointer and no menu opens. The
cursor is the ordinary arrow, and it turns into a closed hand once the orb is
really moving. Near an edge of the screen, which is where the orb tends to live,
macOS flips the menu to whichever side fits. While the menu is open the orb
drops below it, so a menu that lands on top of the orb covers it.

A short tone marks start, finish, lock and discard, and the pitch says which one
it was. The finishing tone is lower than the starting one, and the locking tone
goes up.

## Insertion

The text goes in by pasting. Before posting the ⌘V, the app reads the text back
out of the clipboard, so a paste that would have landed with your old contents
does not happen at all. Whatever you had copied comes back 0.6 s later, images,
files and HTML included.

The app holds the paste back when the focused element takes no text, and when
macOS secure input is on:

- **The focused element.** The app asks the Accessibility API what has the
  focus, and it holds the ⌘V back on a positive answer alone: a button, a
  checkbox, a slider, an image, a menu, a menu bar item. A text field, a text
  area, a combo box, and anything whose value macOS reports as settable, get the
  paste. So does everything else: an app with no Accessibility support, an app
  that answers with a role nobody listed, a terminal that draws its own screen,
  a list or a table where a cell may be editable. The reasoning is in
  [`pitfalls.md`](pitfalls.md).
- **Secure input.** The macOS flag of that name exists to protect password
  typing, and it is session-wide. Any process can turn it on, including in the
  background, and some apps turn it on and forget to turn it off. A refusal
  while you type into an ordinary text field means some other process holds the
  flag. The app then leaves the text on the clipboard, marked as concealed, and
  in the menu.

Whenever the insertion cannot happen, the menu bar shows the NeverType mark
with a slash for two seconds, the orb shows the failure for the same two
seconds, and the log has the reason. Both then go back to normal, except the
menu bar icon, which stays slashed while a permission is missing, the model
failed to load or there is no Metal. The text stays under **Copy Last
Transcription** in the menu and in `historico.json`.

Pasting replaces the selection, the same way a ⌘V would.

## Settings with no menu item

Both live in `UserDefaults`, domain `com.nevertype.app`, and the log line
written at launch (`insertion: …`) prints the values in effect.

```bash
defaults write com.nevertype.app clipboardRestoreDelay -float 1.2   # 0.1 s to 5 s, default 0.6
defaults write com.nevertype.app checkFocusBeforePaste -bool false  # default true
```

The 0.6 s came from what other tools do, and nobody here measured it.
[`pitfalls.md`](pitfalls.md) tells that story, including the attempt to replace
the timer with a signal from the system. During those 0.6 s the text carries
`org.nspasteboard.ConcealedType`. Raycast and Maccy honor the mark, and a
manager that ignores it records every dictation in its history. "Copy Last
Transcription" and the History items copy like a plain ⌘C, unmarked, and the
clipboard keeps the text, since those are copies you asked for.

## Custom vocabulary

The terms go into whisper's `initial_prompt`, a recognition hint the model
weighs against the audio, and a listed term can still come out wrong.

The replacements run over the finished text and are deterministic. They fix "X
came out, I wanted Y", so they require you to already know what the term gets
confused with. A word that comes out wrong in a different way every time gives
them nothing stable to match.

## The tooltip

Rest the pointer on the menu bar icon, or on the orb, and after a moment it
says `NeverType. Hold Right ⌘ to dictate. Click for the menu.`, naming whichever
key is chosen. It is the only thing the app says without being clicked, and it
exists because reading the menu means having already worked out that there is a
menu to open.

On the icon this is the ordinary menu bar behavior. On the orb it is a tooltip
inside a borderless panel that never becomes the active window, which needed the
panel to accept mouse-moved events and the view to keep tracking marked
`.activeAlways`. Whether macOS draws it there was not watched happening. The app
was built, installed and exercised by hand on 2026-09-01, and in that pass nobody
rested the pointer on the orb to look.

## The menu bar menu

It opens from two places, the menu bar icon and a click on the orb, and it is
rebuilt from scratch every time, so it never shows stale state. In full screen
the orb is the only one of the two that exists.

```
Hotkey: Right ⌘            >
Hands-free: double tap     >
Vocabulary…
Always Show Pill
Pause Media While Dictating
──────────────
Transcribe Again (2)
Copy Last Transcription
History (30)               >
Clear History…
──────────────
Start NeverType with macOS
Check for Updates…
Quit NeverType             ⌘Q
```

- **Hotkey: Right ⌘**: the title carries the key in use, so the line teaches the
  gesture to somebody who opened the menu for something else. The submenu offers
  Right ⌘, ⌥ and ⌃ as quick picks, with a check on the current one. A key
  chosen through the panel that is not one of the three shows up as a fourth
  line, checked. Under a separator, **Other key or mouse button…** opens the
  panel described in [Choosing the key](#choosing-the-key). The choice is
  saved and comes back on the next launch.
- **Sounds**: a toggle in the same submenu, on by default, for whoever works in
  a shared room. The volume is fixed.
- **Hands-free: double tap**: the submenu holds the switch, on by default, and
  three lines of instruction under it: `Double-tap Right ⌘ to lock`, `Tap once
  to finish · Esc discards`, `Typing does not cancel while locked`. Under a
  separator comes the second key. While none is chosen, the item is **Choose a
  hands-free key…**. With one chosen, the submenu shows the line `Tap Right ⌥
  to lock, tap again to finish`, then **Change hands-free key…** and **Remove
  hands-free key**, and the title reads **Hands-free: double tap or Right ⌥**,
  so both ways in are taught from the menu itself. Turned off, the item reads
  **Hands-free: off** and the submenu keeps one
  line, `Right ⌘ only records while held`. The second key stays saved and does
  nothing until the mode is on again. The choice is saved. This is the way out
  for somebody who locked by accident: turning it off ends the recording that
  was running.
- **Vocabulary…**: opens the vocabulary window, with two tabs (**Vocabulary**,
  for the terms, and **Replacements**), plus and minus buttons, and a save on
  every edited cell. Closing gives the focus back to the app you were in, and
  the counts show up in the item itself, as in `Vocabulary (1 term,
  3 replacements)…`.
- **Always Show Pill**: on by default. Off, the floating pill appears only while
  you dictate and goes away the moment the text lands, and it comes back on its
  own to show a failure. What that costs is on the
  tooltip and in `PillVisibility`: the pill is the only way to open this menu in
  full screen, where macOS hides the menu bar, and the idle pill is the only
  sign that an app with no Dock tile and no window is still running. VoiceOver
  is a third cost, unmeasured: a hidden panel leaves the accessibility
  hierarchy, so the progress the pill announces is out of reach until it comes
  back. The line governs the pill alone. The menu bar icon is always there.
- **Pause Media While Dictating**: at the root, below Always Show Pill, for the
  reason that one sits there: it applies to every dictation, whichever key
  starts it. It shipped beside Sounds, in the Hotkey submenu, and the author
  opened the menu after updating and did not find it (2026-10-03). A new
  install starts with it on, and an install that ran before the switch existed
  starts with it off.
  Whoever already dictates with NeverType is used to the music going on under
  the voice, and some call that a quality, so an update leaves it off for them.
  Whoever installs now has no habit to break. The app tells the two apart at
  the first launch of a build that has the switch: `nevertype.log` already
  being there means an earlier launch, because every launch since 2026-08-29
  creates it and nothing in the app deletes it. The folder proves nothing,
  since `install.sh` creates it with the model before the first launch. The
  value is stored either way, the menu item changes it, and that first launch's
  log says which way it went. On, a recording that starts while an app is
  playing sound sends pause to it, and the end of the recording, kept or
  discarded, sends play, but only after an app that was playing has gone quiet.
  With nothing playing, nothing is sent, so finishing a dictation never starts
  music out of nowhere. A call in Zoom keeps putting out sound through the
  pause and never gets a play. The pause goes through MediaRemote, the private
  framework behind the keyboard's play key; telling whether anything is playing
  goes through CoreAudio, because MediaRemote's own answer to that is `false`
  for apps outside Apple's list. Measured with Spotify on macOS 27.0: the music
  stops at once, the output goes quiet ~2.3 s after the pause, and comes back
  ~45 ms after play, so a dictation shorter than 2.3 s waits that long before
  the music returns. Measured again on macOS 26.6.2 on 2026-10-02: 2209 to
  2316 ms to the quiet and 35 to 71 ms back. A pause that reached nothing is in
  the log: `media: 1 app kept playing through the pause; not sending play`.
  What it covers is an app with a Dock tile that plays from its own process,
  which Spotify does. A browser tab is not covered. Chrome plays through
  `Google Chrome Helper`, a process CoreAudio lists but `NSRunningApplication`
  does not know, so the app sees nothing playing and sends nothing, and YouTube
  keeps playing under the voice exactly as with the switch off (measured
  2026-10-02, Chrome 154). Arc ships the same helpers, and Safari plays through
  `com.apple.WebKit.GPU`, both inferred and not measured. Three costs come with
  it on. Every press of the trigger pauses the music, including the press that
  turns into a shortcut or a short tap, so Right ⌘ V with Right ⌘ as the key is
  a ~2.3 s hole in the music. If you paused the music yourself less than ~2.3 s
  before dictating, its output is still running, and the play at the end starts
  it again. And a player that takes longer than 3.5 s to go quiet after the
  pause looks like one the pause never reached, so it gets no play and stays
  paused until you press play. Only Spotify was measured, at ~2.3 s. A
  Bluetooth headset cuts the music by itself only when it is the microphone,
  which happens with the lid closed, when the Mac does not report whether the
  lid is open, or with no built-in microphone, as the HFP note earlier in this
  file says.
- **Transcribe Again (N)**: appears while `pending/` holds audio that never
  became text, with how many files. It sends them to the model again, oldest
  first by the date of each file, with the same vocabulary a dictation uses.
  What becomes text gets the replacements and goes to the top of the history,
  never pasted and never on the clipboard, and its audio becomes `last.wav`
  only once the history with that text is saved on disk. When the history
  cannot be saved (a full disk, or a history file that could not be set
  aside), the text stays in the menu, the audio stays in `pending/`, a line in
  the log says the history could not be saved, and the queue goes on, with no
  failure on the orb: one copy too many, never one too few. What comes back
  empty, or with only spaces after the replacements, becomes `last.wav` too,
  as a dictation's does. What fails again stays in `pending/` with a line in
  the log, and so does a file that does not open, is not a WAV, or is not in
  the recorder's format (16 kHz, mono, 16-bit): the app does not convert other
  formats. One click turns at most 30 audios into text, the size of the
  history, so none of its texts pushes out another of the same click; the
  rest waits for another click, and the summary line in the log says why. That
  is not a failure, and the end is the usual one. Files that fail do not count
  toward the 30.

  Clicking it puts away a failure that stays, as a dictation that starts
  recording does. The orb says it is transcribing, with the progress of the
  file running, from zero for each file, and at the end it rests if
  everything became text, shows the failure that stays until the next
  recording if a file failed, or shows the two-second failure if none failed
  and one of a second or more came back empty. The line is greyed during a
  dictation, and reads **Transcribing Again…**, greyed, while the queue runs.
  Nothing repeats on its own, at launch or later: there is no cap on attempts
  and no deadline, and deleting is yours, with **Clear History…**.

  A dictation comes first. Pressing the key in the middle records at once, the
  orb becomes the dictation's, and its text is pasted as always. The file
  running ends, because the model does one transcription at a time and cannot
  stop halfway, so the dictation's text waits for it; the rest of the queue
  waits for another click. From then on the queue's progress and end leave the
  orb and the menu bar icon alone, so they never hide a newer failure. A
  recording that is cancelled is not a dictation: a shortcut with a modifier
  key as the trigger starts recording and cancels when the other key arrives,
  and Esc cancels hands-free. If the file running has not ended, the orb goes
  back to the queue, transcribing, and the queue goes on; if it ended during
  the press, the rest waits for another click. An audio deleted while it is
  transcribed again does not come back as text, and the queue stops there.
- **Copy Last Transcription**: appears from the first transcription on, with the
  preview in the tooltip.
- **History**: the last 30, most recent first, with the time and a 44-character
  preview. The submenu appears from the second one on, clicking copies, and the
  full text is in the tooltip.
- **Clear History…**: at the root, under the history block, whenever anything
  of what you said is kept: a transcription, `last.wav`, audio in `pending/`, a
  set-aside `historico.unreadable-*.json`, or a `recording.wav` left with no
  dictation running. It asks first, with how many transcriptions and how many
  recordings that never became text it deletes; **Cancel**, Esc and closing
  the alert delete nothing. It deletes only what the question showed: if a
  dictation or **Transcribe Again** ends while the alert is open and the lists
  change, **Delete** brings the question back, saying the history changed,
  with the new numbers, and nothing goes until those are confirmed. It deletes
  everything under What stays on disk that holds what you said, the audio
  being transcribed again included, but never the `recording.wav` of a
  dictation that is recording or being transcribed. Afterwards it checks: a
  file it could not delete gets a log line and an alert with its name.
- **Start NeverType with macOS**: the app checks its own path when you click,
  since the login item must point at `/Applications` or `~/Applications`. A copy
  running from any other folder is turned down with a log line that says to
  run `install.sh` and a slash on the menu bar icon. The slash lasts two
  seconds; if they end in the middle of a recording or a transcription, it
  goes away when that recording or that transcription ends. If you turn it off
  in System Settings, the menu says so and offers a shortcut to that pane.
  What it costs at boot is measured in
  [`launch-at-login.md`](launch-at-login.md).
- **Check for Updates…**: runs `git fetch` on the checkout this build came from
  (`build-app.sh` stamps the path into the bundle) and answers with an alert:
  `NeverType is up to date`, `Update available` with the installed and the
  newest commit, or `Could not check for updates` with git's own reason.
  **Update Now** opens Terminal running `scripts/update.sh`; the app quits and
  reopens updated when the script ends, and a failure stays readable in the
  Terminal window. **Later** closes the alert and remembers nothing. This is
  the one click that reaches the network, and the only time the app does:
  nothing checks on a timer or at launch. The line only shows while the
  checkout exists with its `scripts/update.sh`; a copy built without the stamp,
  or whose checkout moved, has no line. Clicked mid-dictation, it refuses with
  a slash on the menu bar icon. The slash lasts two seconds; if they end in
  the middle of a recording or a transcription, it goes away when that
  recording or that transcription ends. If a dictation starts while the fetch
  is still running, the alert waits for it to end rather than taking the focus
  from the window your text is about to land in.
- **Quit NeverType** (⌘Q). Opening the app while it is already running activates
  the running copy, and the new process exits.

### The lines that only show up when they are needed

- **Accessibility: missing** and **Microphone: missing**, queried from the system
  every time the menu opens. Granted, they take no line at all. Missing, they
  open the menu, above everything else, each with its item right under it:
  - Accessibility missing: **Open Accessibility Settings…**.
  - Microphone never answered: **Ask for Microphone Access…**, which shows the
    macOS prompt again. If a request is already open, the request comes back
    still unanswered, or no answer comes within 10 seconds, an alert says the
    app is waiting, with one button, OK.
    The Microphone page is not offered here: until the prompt is answered the
    app may not be in that list, and it has no + to add it.
  - Microphone denied or restricted: **Open Microphone Settings…**.

  While either one is missing, the menu bar icon is slashed. The app reads both
  again every second until they are granted. For Accessibility, the slash goes
  away by itself about a second after the switch is turned on in System
  Settings, with no key press and no relaunch. For the Microphone, turning the
  switch on with the app open makes macOS offer **Quit & Reopen**, and the app
  that opens again reads the permission at launch. A slash from the model or
  from Metal (below, under Diagnostics) stays.
- **turned off in Login Items**, with **Open Login Items…** under it, when the
  login item is registered and you turned it off in System Settings.

### Diagnostics, under Option

Hold Option as you open the menu, from the icon or from the orb, and the
diagnostic lines come back:

- **Trigger: Right ⌘ (hold and speak)** opens the menu, and under it the summary
  `double-tap locks · tap to finish · Esc discards`. The summary describes the
  double tap, so it only shows while hands-free is on. With hands-free off, hold
  and speak is the whole cycle and the line above it already says it.
- **Model**, in a block of its own above the login item, shown as
  `Metal · load N ms · warm-up N ms`: the backend ggml
  registered, how long the model took to load and how long the warm-up took
  (1 s of silence transcribed at launch). `CPU (SLOW)` in place of `Metal` is
  the Metal failure below, and a model that failed to load puts its error on
  this line, with the script to run.
- **Version**: the commit the binary was built from. The Finder shows a fixed
  0.1.0.

The key is read once, at the moment the menu is built. Holding Option after the
menu is already on screen changes nothing: close it and open it again with the
key down.

Two launch failures open with the icon slashed. The ggml device enumeration at
launch may list no Metal device, and the model may fail to load. Both say so in
the log, and on the "Model:" line under Option. Neither granting a permission
nor finishing a dictation clears this slash. Neither changes the orb. Without
Metal the key records and transcribes on the CPU; without a model it does not
record, and says why (above, next to the orb's failures).

A history or vocabulary that cannot be read at launch is a third: the file is
set aside or, if that fails, left untouched (below, under What stays on disk),
and the log has one line for each, with the file names and the error, never
the contents. This problem leaves the icon as it is. The app reads both only
once it holds the instance lock, so a second copy opened at the same time
quits before touching either. The same goes for a `recording.wav` left by a
session that ended mid-dictation: after the lock and the log, it gets its
header repaired and moves to `pending/`, with a line in the log. Nothing is
transcribed on its own at launch, because an audio that brought the app down
would bring it down at every launch.

## What stays on disk

Everything in `~/Library/Application Support/NeverType/` is unencrypted.
The app does not implement encryption at rest. Access depends on the macOS
account and filesystem protections.

| | |
|---|---|
| `historico.json` | the last 30 transcriptions |
| `recording.wav` | the dictation being recorded or transcribed. The transcription runs on the samples in memory, and this file is their backup copy: a file or folder that fails to open, or a write that fails, never stops or shortens a dictation: the menu bar icon is slashed until the release, and the log says the file failed and the recording went on. A converter that does not open still stops the recording. Cancelling, or a microphone that does not open, leaves no file |
| `last.wav` | the audio of the last dictation that became text or came back empty, which replaces the one before only once the text is in the history and delivered, or of the last audio from `pending/` that **Transcribe Again** turned into text or that came back empty, once the history with its text is saved on disk. A recording with no samples, or a cancelled one, leaves the previous `last.wav` |
| `pending/<YYYYMMDD-HHMMSS>.wav` | the audio of a dictation whose transcription failed, or of one the app died in (moved at the next launch), kept until **Transcribe Again** turns it into text, with the history saved on disk, or you delete it. The name is the date of the file's last write, with a numeric suffix when taken; nothing in this folder is overwritten. Every file that enters it has its WAV header repaired; one that is not a WAV, or whose repair fails, goes as it is, and the log line says so. The log line of the failure gives the name. Each minute of dictation is about 1.9 MB. A rename that fails leaves the file as `recording.wav`, with a log line, and the next dictation moves it to `pending/` before opening its own |
| `nevertype.log` | the session's diagnostics, truncated on every launch. It keeps the time and size of each transcription, never the text |
| `vocabulario.json` | the terms and replacements you entered |
| `historico.unreadable-<date>.json`, `vocabulario.unreadable-<date>.json` | a history or vocabulary that existed and could not be read at launch, renamed aside before anything was saved over it, with the date and time it was found. The list starts empty. If the rename fails, the original stays where it was and nothing is saved over it until the app quits |
| `.instance.lock` | an empty file held locked while the app runs, so a second copy quits at launch |
| `models/` | the model, 547 MB, checked against the SHA-256 pinned in `scripts/fetch-model.sh`. A `.sha256` receipt left next to it by older versions is removed the next time the model is replaced |

**Clear History…** deletes `historico.json`, the set-aside
`historico.unreadable-*.json`, `last.wav`, the audio in `pending/` and a
`recording.wav` no dictation is using, the files that hold what you said. In
`pending/` it counts and deletes only the names it gives. A set-aside
vocabulary stays.

Outside that folder, `UserDefaults` holds nine keys: the trigger, hands-free
and its second key, the sounds toggle, the pill's position and whether it is
always visible, the media pause, `clipboardRestoreDelay` and
`checkFocusBeforePaste`. None of them holds text. The `ultima-transcricao.txt`
from earlier versions is deleted at launch.

## The check behind "no network at run time"

On 2026-08-29, `Sources/` and `Tests/` were grepped for URL loading
(`URLSession`, `NSURLSession`, `NSURLConnection`, `CFNetwork`, `URLRequest`),
Network.framework (`import Network`, `NWConnection`, `NWBrowser`, `NWListener`,
`NWPathMonitor`, `NWEndpoint`), sockets and streams (`socket(`, `connect(`,
`getaddrinfo`, `gethostbyname`, `sockaddr`, `inet_pton`, `CFStream`, `CFSocket`,
`CFHost`, `NSStream`), subprocesses (`Process(`, `posix_spawn`), and `curl`,
`wget` and any `http://` or `https://` literal. At the time, nothing hit. Since
2026-09-18, `Process(` hits once, in `Sources/NeverTypeCore/UpdateCheck.swift`,
where the menu's **Check for Updates…** runs `/usr/bin/git` (a `fetch`, then
three questions answered from the checkout) and `/usr/bin/open -a Terminal` on
`scripts/update.sh`. Both run only on that click, the fetch with a 30 s timeout,
and nothing in the app runs them on a timer or at launch. The other patterns in
the list still do not hit. Since 2026-10-02, `dlopen(` belongs on the list and
hits once, in `Sources/NeverTypeCore/MediaPause.swift`: **Pause Media While
Dictating** loads
`/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote` by path
at run time and resolves `MRMediaRemoteSendCommand` from it, the first private
framework in the app. Loaded that way it is invisible to `otool -L`, and `nm -u`
shows only `_dlopen` and `_dlsym` for it, so the binary check below cannot
vouch for it; a grep for `dlopen(` can, and a second hit would need the same
reading as this one. MediaRemote talks to `mediaremoted` over XPC. Measured on
2026-10-02 on macOS 26.6.2: `lsof -a -p PID -i` and `lsof -a -p PID -U` on a
process holding a pause command listed no socket of either kind. The sources
import AVFoundation, AppKit, Carbon.HIToolbox, CoreAudio, CoreGraphics,
Foundation, ServiceManagement, `os` and the bundled CWhisper, `Package.swift`
declares no external package, and the one `Data(contentsOf:)` call, in
`UnreadableFile.swift`, reads `vocabulario.json` and `historico.json` from disk.

A Definition of Done item on each spec covers the claim, in the sources and in
the binary. CI builds the app and runs the suite, and it runs neither of those
two checks. The source inspection above is a manual snapshot, not continuous
verification.

The scripts do download, which is a separate thing. `fetch-model.sh` curls
the model from Hugging Face, at an address pinned to a commit and checked
against a pinned SHA-256, and only when neither the installed model nor the
copy in `models/` has those bytes. When Hugging Face does not serve it, it
curls OpenAI's original checkpoint (1.6 GB, pinned by SHA-256, its address on
OpenAI's CDN) unless one that checks out is already in `~/.cache/whisper/`, and
fetches `openai/whisper` at a pinned commit through `git`, 7 MB, for two small
files in it.
`build-app.sh` clones whisper.cpp at its
pinned commit and, when there is no `cmake` on the `PATH`, curls Kitware's
official `cmake` package, pinned by SHA-256 and kept in `.cache/`; both happen
only when whisper.cpp has to compile. `update.sh` runs `git fetch` and
`git pull`. The bench is the one that needs more: `setup-bench.sh` curls three
checkpoints from OpenAI's CDN, installs `whisper.cpp` through Homebrew, and
fetches the same two `openai/whisper` files. No script installs a Python
package. These network operations run when
you invoke the scripts. The installed app runs none of them on its own: the
update check above is the one it runs on a click, and applying hands the rest to
Terminal.

The binary side keeps no record. `Package.swift` links Foundation, Metal,
MetalKit and Accelerate plus six static whisper and ggml archives, and names no
network framework, which is the build recipe and not the built file. On an
installed copy, `otool -L` on
`/Applications/NeverType.app/Contents/MacOS/NeverType` (or the same under
`~/Applications`) lists the libraries it
links, and `nm -u` on the same path lists the symbols it leaves undefined. The
grep above does not reach the whisper.cpp compiled into those archives either.
Nobody ran either command for this text.

## Signing, and what it costs

The app runs with the hardened runtime, which turns on library validation. The
process then refuses to load code that is not signed along with it. NeverType
holds Accessibility, the permission to read and inject keys across the whole
system, and library validation keeps foreign code out of a process with that
power. The validation also refuses third-party dylibs, which forces whisper.cpp
to be compiled in statically ([`pitfalls.md`](pitfalls.md)).

For the Accessibility permission to survive rebuilds, the app is signed with a
stable local certificate, and macOS ties Microphone and Accessibility to that
certificate. **Anyone who already runs code as you on this machine can sign
themselves as NeverType and inherit those permissions.** A local certificate
carries that risk by nature, and the choice was made knowingly. The alternative,
ad-hoc signing, makes macOS revoke the permission on every build. The mitigations
in place narrow the exposure to that attack:

- the keychain password is derived from the machine's identifier and stays out
  of the repository
- the private key is released to `codesign` alone
- the keychain sits in mode 600 and is locked at the end of every build

For distribution beyond personal use, the right thing is an Apple Developer ID.

The keychain lives in `~/Library/Keychains/nevertype-signing.keychain-db`.
Deleting it makes the next build generate another certificate, and macOS asks
for Accessibility again. The app is installed in `/Applications`, or in
`~/Applications` when the user cannot write in `/Applications`, and has to stay
where it was installed: the fixed path and the stable signature together keep
Accessibility alive across rebuilds. `scripts/app-location.sh` is the one place
the three install scripts read that path from, and an app that is already
installed is replaced in its own folder, never moved, or not at all when this
user cannot write in it or in its folder (`.vibeflow/decisions.md`,
2026-12-22).

## How it works

| | |
|---|---|
| Model | Whisper `large-v3-turbo`, quantized (q5_0), 547 MB. Loaded once at launch and warmed up on one second of silence, so each dictation pays the inference alone |
| Engine | [whisper.cpp](https://github.com/ggml-org/whisper.cpp), statically compiled, Metal backend |
| Capture | `AVAudioEngine`, converted to 16 kHz mono |
| Voice detection | Silero VAD (`ggml-silero-v6.2.0.bin`, 864 KB), shipped inside the app bundle. whisper.cpp cuts the silence out before the model sees the audio, so a quiet tail does not come back as invented words (`Transcriber.swift`) |
| Global key | `NSEvent` global monitor in listen mode, for the modifier keys and the extra mouse buttons alike, and the event still reaches the application |
| Insertion | clipboard + synthetic ⌘V, with the focused element checked first |
| Language | Portuguese or English, decided by the audio with no setting (`Transcriber.swift`, `DictationLanguage.swift`). Each dictation is decoded in the previous one's language, starting in Portuguese, then one decoder step over what the encoder already holds compares the two language tokens: English needs its logit 2 or more ahead and 1.5 s of speech or more, under 1.5 s the previous language stays, and anything else is Portuguese; a switch decodes the dictation again, once. Above 30 s the question is asked before the second window, and a switch abandons the pass there. The first dictation after a switch takes about twice as long; a dictation that mixes both is decoded in one; any other language comes out as one of the two. English was measured with synthetic voices and one recording, not with real accents |

Installing needs the Command Line Tools and nothing else: `cmake`, when there
is none, comes as Kitware's pinned package, and the model comes ready from
Hugging Face or, on a network that blocks it, is built on the Mac from OpenAI's
original by `scripts/convert-checkpoint.py`, with the `python3` of the Command
Line Tools and the ggml that `build-app.sh` compiled. Homebrew serves only the
bench. The installed app runs on macOS's own frameworks plus the
whisper.cpp inside its bundle, and what it needs from outside is the model and,
on the first launch, the two permissions.

## The repository

| | |
|---|---|
| `Sources/NeverTypeCore/` | audio conversion, key, transcription, insertion, vocabulary, history, tones and login item: the testable part |
| `Sources/NeverType/` | menu bar app: icon, menu, pill, vocabulary window |
| `scripts/setup-bench.sh` | builds the three bench models from OpenAI's checkpoints, with `convert-checkpoint.py` and Homebrew's ggml (requires Homebrew) |
| `scripts/fetch-model.sh` | installs the model with the pinned SHA-256: keeps the installed one, promotes the copy in `models/`, downloads it or, when Hugging Face is out of reach, builds it from OpenAI's original |
| `scripts/convert-checkpoint.py` | OpenAI's `.pt` checkpoint to the quantized ggml model, with the Python standard library and a `libggml-base` passed in; opens only the pickle names the original uses |
| `scripts/model-artifacts.sh` | functions only: the pinned `openai/whisper` assets and the bench's `.sha256` receipts |
| `scripts/record-fixture.sh` | records bench fixtures in 16 kHz mono (requires `ffmpeg`) |
| `scripts/bench.sh` | measures latency and quality per model |
| `scripts/build-app.sh` | compiles static whisper, assembles and signs |
| `scripts/pinned-cmake.sh` | functions only: the `cmake` on the `PATH`, or Kitware's package pinned by SHA-256 |
| `scripts/app-location.sh` | functions only: where the app lives, `/Applications` or `~/Applications`, and whether this user can replace it |
| `scripts/install.sh` | the one install command: decides the folder, compiles, gets the model, quits the running app, installs into `/Applications` (or `~/Applications` without write permission there) and opens it |
| `scripts/verify-install.sh` | checks app (in either folder), signature, process and model by bytes; warns about permissions from the app log |
| `scripts/update.sh` | fetches the remote, rebuilds, reinstalls in place and verifies |
| [`INSTALL.md`](INSTALL.md) | installation guide written for a coding agent to execute |
| [`pitfalls.md`](pitfalls.md) | what broke, and why |
| [`model-choice.md`](model-choice.md) | why `large-v3-turbo`, with the numbers |
| [`launch-at-login.md`](launch-at-login.md) | what opening at login costs, measured |
| `fixtures/README.md` | how to record the bench fixtures, and the three clips it asks for |
