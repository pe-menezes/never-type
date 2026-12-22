Português: [INSTALL.pt-BR.md](INSTALL.pt-BR.md)

# Installing NeverType

Follow this guide yourself or give it to a coding agent. Steps marked
**STOP AND ASK** require interaction from the person installing.

NeverType compiles on the installation machine and uses a local certificate
to keep its identity across updates. A prebuilt distribution is not available
yet. What the machine needs is Apple's Command Line Tools: one command builds
the app, downloads the model, installs and opens it. Homebrew, Python and a
`cmake` of your own are not needed.

## Before you start

See [pitfalls.md](pitfalls.md) for details of known installation and build
problems.

**Four things in this walkthrough need the person, and no agent solves them:**
installing the Command Line Tools, granting Microphone, granting Accessibility,
and dictating the sentence that proves the installation. They are marked
**STOP AND ASK** below, with the text to say.

## What you can fix on your own, and what you cannot

| You can | Stop and ask |
|---|---|
| Run `xcode-select --install` and wait | Anything involving `security list-keychains` |
| Rebuild after a build failure | Deleting `~/Library/Keychains/nevertype-signing.keychain-db` |
| Retry an interrupted download | Writing outside the repository and `~/Library/Application Support/NeverType/` |
| Run `bash scripts/fetch-model.sh` for a missing or invalid model | Replacing an app when this user cannot write in it or in its folder |
| | Moving the app between `/Applications` and `~/Applications`, or deleting a copy |
| | Disabling a check to make a step pass |

The keychain line is not excess caution. `security list-keychains -s`
**replaces the whole list**: getting it wrong there removes the person's login
keychain, and their Wi-Fi, Safari and app passwords may become unavailable until the list
is restored. `build-app.sh`
has a guard rail for exactly that reason. Do not improvise on that command.

And deleting the signing keychain **revokes the Accessibility permission**: the
person will have to grant everything again.

## 1. Prerequisites

```bash
uname -s   # must be Darwin
uname -m   # must be arm64
sw_vers -productVersion   # must be 14 or higher
```

Intel or an old macOS: **stop**. Without Metal, transcription is ~11× slower, and
the project refuses on purpose.

### Command Line Tools: STOP AND ASK

```bash
xcode-select -p   # if it fails, they are not installed
```

If missing, run `xcode-select --install` and tell the person:

> A macOS window opened asking to install the Command Line Tools. Click
> **Install** and accept the terms. It takes a few minutes. Let me know when it
> finishes.

They carry the Swift 6 toolchain and the macOS SDK the build uses. Full Xcode is
**not** required. Confirm with `xcode-select -p` before moving on; do not accept
"I already installed it" without checking.

An install from a while back answers `xcode-select -p` while carrying a Swift
older than the build needs, and what the build prints then names nothing useful.
Check the version as well:

```bash
swift --version   # 6.0.3 or later
```

Below 6.0.3 they have to be updated, which is a **STOP AND ASK**. The build
refuses first, naming the version it found and the toolchain it came from.

## 2. Clone

```bash
git clone https://github.com/pe-menezes/never-type.git nevertype && cd nevertype
```

## 3. Install with one command

```bash
bash scripts/install.sh
```

In this order, it checks the Mac and decides where the app goes, compiles, gets
the model, copies the new app beside the installed one and verifies its
signature there, quits a running NeverType, swaps the new app in and opens it.
The swap is two renames in the app's folder, and the previous app is deleted
only once the new one is in place: if anything fails or the run is cut short,
the person still has the app they had. **It takes a few minutes the first
time.** That is normal; do not interrupt it. Run again, it redoes no finished
work.

- **Compiling.** `build-app.sh` clones whisper.cpp at a pinned commit, checks
  it, compiles it statically and signs the app. It uses the `cmake` on the
  `PATH` if there is one. Without one, it downloads Kitware's official `cmake`
  package (89 MB), pinned by SHA-256, keeps it in `.cache/` and extracts it
  only for that build.
- **The model.** See below. Everything that can fail on the network happens
  before the installed app is touched.

It refuses unsupported systems.

### Where the app goes

`/Applications/NeverType.app` when this user can write in `/Applications`, and
`~/Applications/NeverType.app` when they cannot, as on a company Mac without
an administrator: `install.sh` creates `~/Applications` if it is missing and
says in one line that it needs no administrator there. `verify-install.sh` and
`update.sh` find the app in either place.

An app already installed is replaced **where it is**, and never moved: macOS
ties Accessibility to the app in that place, and moving it means granting the
permission again. An app this user cannot replace stops everything before
compiling, in either folder, and it is a **STOP AND ASK**:

- **This user cannot write in the app's folder**, as `/Applications` on a Mac
  without an administrator.
- **This user cannot write in the app itself**, as with an app another account
  of the Mac installed, or one left by `sudo bash scripts/install.sh`. Each
  account signs the app with its own certificate, so replacing it would take
  Accessibility away from the account it belongs to; on macOS 15 the rename
  fails as well.

Nothing is touched, and the message says which of the two it is, who owns the
app when it is another account, and the ways out: use the version that is
there, since this user needs only the model and `bash scripts/fetch-model.sh`
gets it; update it from the account it belongs to; or someone who administers
the Mac removes it, after which `bash scripts/install.sh` installs a new one
and macOS may ask for Accessibility again. Which one is the person's call. With
a second copy in `~/Applications`, the message names it too.

With a copy in each folder and `/Applications` writable, the scripts update the
one in `/Applications` and say where the other is. No script deletes it.

### The model

It is 547 MB and it **does not ship in the app**. `install.sh` gets it with
`scripts/fetch-model.sh`, which takes, in this order: the model already
installed, a copy in `models/`, a download from Hugging Face or, when Hugging
Face is out of reach, a build on the Mac from OpenAI's original. Each has to
have the SHA-256 pinned in the script, and a download or a build goes to a
temporary file that only replaces anything once it checks out.

A model already installed that the app accepts (the ggml magic and at least
400 MB) stays as it is: `install.sh` does not download it again and does not
compare checksums, so an update never touches it.

If the model does not come, `install.sh` stops **before** quitting the running
app and before replacing the installed one, and says that nothing was replaced.
The message from `fetch-model.sh` above it says what happened, with curl's
reason or the size of what came back, and ends with what to do next.

### If the network blocks the download

It happens on corporate networks, and Hugging Face is often on the blocklist.
The symptom can be a connection error, an HTTP error, a certificate the Mac does
not trust, or an **HTML error page saved under the model's name**, with no
error to go with it; `fetch-model.sh` refuses that page by checksum.

**The installer handles it on its own.** In any of those cases `fetch-model.sh`
says in one line why Hugging Face did not serve the model, and builds it on the
Mac from OpenAI's original, whose CDN is rarely blocked. That downloads
**1.6 GB** (the original checkpoint) instead of 547 MB, plus 7 MB of the
`openai/whisper` repository at a pinned commit, fetched for two small files in
it, and the conversion takes about half a minute. It needs nothing beyond the
Command Line Tools: the conversion is `scripts/convert-checkpoint.py`, with the
Python that comes with them and the ggml library `install.sh` has just compiled.
The result has to have the same pinned SHA-256 as the file Hugging Face
publishes, and it does. The original is deleted once the model is in place; one
that already sits in `~/.cache/whisper/` and checks out is used and left there.

If the download **started** and then the connection dropped, the network does
not block Hugging Face, and the script stops without the 1.6 GB: run the
installer again. If it drops the same way again, as a proxy with a size limit
per file does, bring the `.bin` from another Mac, as below.

**The one way out by hand**, when OpenAI's CDN is blocked too: bring the model
from another Mac. Copy only the `.bin` into `models/` in the repository, never
straight into the destination, and run the installer again:

```bash
mkdir -p models
cp /wherever/it/came/from/ggml-large-v3-turbo-q5_0.bin models/
bash scripts/install.sh
```

`fetch-model.sh` installs it only if its SHA-256 is the pinned one; a file with
other bytes stays where it is, and the script moves on to the download.

The `cmake` download can fail on its own: it is a GitHub release, and a release
download is sent to another GitHub address than the one you cloned this
repository from. The message then says to run the same command again or to put
a `cmake` of your own on the `PATH`. The whisper.cpp source comes from
`github.com`, like this repository, so a network that let you clone it lets that
through too.

## 4. Grant permissions

If you opened the app before installing or replacing the model, quit it from
the menu and reopen it. The model loads only at launch. Running `install.sh`
also quits the previous instance and opens the new one.

The app requests two permissions when it opens, one at a time: the microphone
first, and Accessibility only after the microphone prompt is answered. **Both
require your interaction.**

### Microphone: STOP AND ASK

> macOS is going to ask whether NeverType may use the microphone. Click
> **Allow**. Without it there is no audio.

If no prompt appears within about 10 seconds, run
`bash scripts/verify-install.sh` and follow what it says about the microphone:

- **never answered**: ask the person to quit NeverType from the menu bar menu
  and open it again. It asks for the microphone at launch. Do not send them to
  System Settings: until the prompt is answered NeverType may not be in the
  Microphone list, and that page has no **+** to add it.
- **denied**: ask the person to open **System Settings › Privacy & Security ›
  Microphone** and **turn on NeverType** in the list.

Do not move on to Accessibility until the person confirms the microphone is
allowed. If it is still missing later, holding the key asks again while macOS
has no answer, and an alert says the app is waiting when a prompt is already
open, when the request comes back still unanswered, or when no answer comes
within 10 seconds. Once it was denied, an alert offers to open the Microphone
page instead. The menu line "Microphone: missing" comes
with **Ask for Microphone Access…** under it while it was never answered, and
with **Open Microphone Settings…** once it was denied.

### Accessibility: STOP AND ASK

This is the easiest one to miss, and the most likely failure mode of a fresh
installation. Without it the app cannot insert text. If the person tries to
dictate anyway, recording is blocked before audio is captured and an alert
offers to open the right System Settings page. The slashed icon, the menu line
"Accessibility: missing" and `nevertype.log` carry the same diagnosis, and the
slash goes away by itself about a second after Accessibility is turned on.

> Open **System Settings › Privacy & Security › Accessibility** and **turn on
> NeverType** in the list. If it is not there, click the **+** and choose
> NeverType in the **Applications** folder. If it is not there either, it is in
> the Applications folder inside your home folder: in that window, press
> **⌘⇧H** and open **Applications**.
>
> That is what lets the app post the paste at the cursor. Without it, attempting
> a dictation opens a warning instead of recording audio that cannot be inserted.
>
> After turning it on, try the key again. If macOS still reports the permission
> as missing, **quit NeverType from the menu bar menu and open it again**.

The installer prints the path it used, in "Installing into …"; when the person
looks for the app with the **+**, tell them that one.

Do not continue until the person confirms they did it.

## 5. Verify

```bash
bash scripts/verify-install.sh
```

It checks the installed app, the signature, a live process and a model valid by
bytes. It exits with a non-zero code and lists everything that is wrong at once.
A model that is missing, is not a ggml or is cut short has one fix,
`bash scripts/fetch-model.sh`, which replaces the bad file on its own.

It also reads the last `permissions:` line the app wrote to `nevertype.log` and
says which permission is missing and where to turn it on. That part is a
warning, and it never changes the exit code. It is what the app last read, so
the only proof is still the dictation inserting text.

### The test that closes the installation: STOP AND ASK

> Open any text field, like a message or a document. Spotlight's search does not
> count.
>
> Hold the **Right ⌘**, say a sentence, and release.
>
> The text has to appear where the cursor is.

If text appears, installation is complete. If it does not, check the permission
lines in the menu and the Model diagnostic (hold Option while opening the
menu). After installing a missing model, quit and reopen the app before retrying.

## 6. Update

When the person says *"update it for me"*, it is a single command:

```bash
cd nevertype && bash scripts/update.sh
```

It checks whether there is a new version by comparing three things: the
**installed** commit (stamped in the bundle), the **local** commit and the
**remote** one. If they are all the same, it does nothing. If they differ, it
pulls, builds, installs and runs the verification. A model the app accepts
stays as it is, so an update downloads no model.

It reads the installed commit from the app where it is, in `/Applications` or
`~/Applications`, and the reinstall replaces it in that same place.

**It stops in seven cases. In three of them you stop as well:**

- **Uncommitted local changes.** It lists them and refuses. **Do not run
  `git reset --hard` or `git stash` on your own.** Committing, stashing or
  discarding is the person's decision, and discarding deletes their work.
- **A pull that is not a fast-forward.** The local branch diverged from the
  remote. Resolving that on your own can lose their commits. Ask.
- **An app that this user cannot replace.** It stops before fetching,
  pulling and compiling, with the ways out of "Where the app goes" above.
  Ask.

In the other four, the message says what to do: the directory is not a git clone
(clone it and run `build-app.sh` and `install.sh`); the clone has no remote; the
`fetch` failed (network); the branch does not track any remote branch (it gives
you the command).

The permissions survive the update, because the signing certificate is stable
across builds on the same machine. That is why
`~/Library/Keychains/nevertype-signing.keychain-db` **must never be deleted**:
deleting it revokes Accessibility and the person has to grant everything again.

After updating, the test is still the same: **dictate a sentence.**

The installed version also shows in the menu bar menu, under "Version:", with
Option held as the menu opens.

**Installed before 2026-12-22?** That installation left close to 5 GB the app
does not use: `models/` (1.2 GB) and `.cache/venv` (700 MB) in the clone, and
`~/.cache/whisper` (3.4 GB). The app loads only what is in
`~/Library/Application Support/NeverType/models`. They can go, except for
whoever uses the bench (`models/` and `~/.cache/whisper`) or OpenAI's `whisper`
package, which owns that last folder. Deleting them is the person's call: ask.

## How to use

- Hold **Right ⌘**, speak, release. The text appears where the cursor is.
- **Two quick taps** lock into hands-free; one tap finishes; **Esc** discards.
- Any regular key, or Esc, during the hold cancels and discards the audio.
- The floating pill shows the microphone level while recording; if the bars do
  not move, no sound is coming in.
- The menu bar menu has the history, the key choice and the vocabulary. "Clear
  History" deletes the stored text and the audio of the last dictation.
