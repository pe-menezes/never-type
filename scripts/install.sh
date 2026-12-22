#!/bin/bash
# Installs NeverType into /Applications, or into ~/Applications when this user
# cannot write in /Applications.
#
# The folder is decided once, by scripts/app-location.sh, and an installed app
# is replaced where it is: together with the stable signing identity, the fixed
# place is what makes the Accessibility permission survive. Moving the app
# afterwards breaks the grant and macOS asks again.
#
# The order is the point: checks, compile, model, quit the running app, swap,
# open. Everything that can fail on the network or on the compiler happens while
# the installed app is still the old one and still running.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$REPO_ROOT/build/NeverType.app"
# shellcheck source=app-location.sh
source "$REPO_ROOT/scripts/app-location.sh"
MODEL_DIR="$HOME/Library/Application Support/NeverType/models"
MODEL="ggml-large-v3-turbo-q5_0.bin"

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m  %s\n' "$*"; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "only runs on macOS."
[ "$(uname -m)" = "arm64" ]  || fail "needs Apple Silicon: without Metal, transcription is far too slow."

# Decided now, not after minutes of compiling: on a managed Mac or with a
# non-admin user, /Applications is not writable, and finding out at the end that
# the installed app cannot be replaced is the surest way to make the person give
# up. Until 2026-12-22 this refused outright and said to copy the app by hand
# into ~/Applications, where neither verify-install.sh nor update.sh found it.
locate_app || fail "$APP_ERROR"
DEST="$APP_PATH"
if [ "$APP_INSTALLED" = no ] && [ "$APP_FOLDER" != "$SYSTEM_APPLICATIONS" ]; then
  info "$SYSTEM_APPLICATIONS is not writable for this user, so NeverType goes into $APP_FOLDER, which needs no administrator"
fi
if [ -n "$APP_OTHER_COPY" ]; then
  warn "a second copy of NeverType is at $APP_OTHER_COPY. It is left as it is; the one updated here is $DEST."
fi

# --- the app ------------------------------------------------------------------

# Always, and not only when build/ is missing.
#
# The guard used to be `[ ! -d "$SOURCE" ]`, and a directory left over from an
# earlier build made this script copy that one to /Applications without
# compiling anything. Measured 2026-09-06: after three commits of source
# changes, `install.sh` shipped a bundle from two days before, stamped with the
# commit from back then, and the app kept running the old binary. It is the
# Don't from conventions.md, reusing a compiled artifact because the file
# exists, and it is the same outcome the pkill comment below is written to
# prevent.
#
# Cheap to always run: build-app.sh checks the vendor manifest before touching
# whisper.cpp, and `swift build` decides for itself whether anything needs
# compiling. With nothing changed it takes about 4 s.
info "Compiling (the first build takes a few minutes)"
bash "$REPO_ROOT/scripts/build-app.sh" || fail "the build failed."
[ -d "$SOURCE" ] || fail "could not find $SOURCE."

# --- the model ----------------------------------------------------------------
#
# Before the running app is quit and before the installed one is touched: a
# model that does not come leaves the person with the app they had, and not
# with a new app that opens to "model not found".
#
# The check is the app's own (ModelStore in Transcriber.swift): magic in
# hexadecimal and a 400 MB floor for a 547 MB file. A low floor would approve an
# interrupted download: reproduced with 100 KB of the real model, whisper.cpp
# accepts it as an "empty model" and the process dies on the first inference
# (exit 134, see docs/pitfalls.md). No sha256 here, on purpose: an update never
# touches a model the app accepts, so a model someone built with setup-bench.sh
# or brought from elsewhere stays, and an update needs no network for it.
GGML_MAGIC_HEX=6c6d6767
MODEL_MIN_MB=400
model="$MODEL_DIR/$MODEL"

info "Checking the model"
if [ -f "$model" ] && [ "$(head -c 4 "$model" | xxd -p)" = "$GGML_MAGIC_HEX" ] \
    && [ "$(( $(stat -f%z "$model") / 1048576 ))" -ge "$MODEL_MIN_MB" ]; then
  ok "model present ($(( $(stat -f%z "$model") / 1048576 )) MB)"
else
  bash "$REPO_ROOT/scripts/fetch-model.sh" || fail "the model did not come, so nothing was replaced:
      the app that was installed, running or not, is as it was.
      Once the model is in place, run again: bash scripts/install.sh"
fi

# --- the app ------------------------------------------------------------------

info "Installing into $DEST"
# `pkill`, not `osascript quit`.
#
# Sending an Apple event to a new app requires TCC Automation authorization, and
# macOS opens a modal dialog asking for it — hanging the installer right after
# "Installing into /Applications", with no hint of why. And it waits for the
# process to actually die: with a fixed `sleep`, an app that takes a while to
# quit survives, the single-instance guard blocks the new one, and the person
# keeps running the old binary thinking they updated.
if pgrep -x NeverType >/dev/null; then
  info "Quitting the running instance"
  pkill -x NeverType || true
  for _ in $(seq 1 30); do
    pgrep -x NeverType >/dev/null || break
    sleep 0.2
  done
  pgrep -x NeverType >/dev/null && fail "NeverType did not quit. Quit it from the menu bar menu and run again."
fi
mkdir -p "$APP_FOLDER"
rm -rf "$DEST"
cp -R "$SOURCE" "$DEST"
codesign --verify --deep --strict "$DEST" || fail "the signature does not verify at $DEST."
ok "installed and verified"

# The build/ copy is a build artifact and stays there. Opening it by mistake
# does not duplicate the app — the second instance yields to the first —, but
# it confuses.
[ -d "$SOURCE" ] && warn "the build/ copy is still in the repository; always use $DEST"

# --- permissions --------------------------------------------------------------

# Unquoted so the Accessibility paragraph names the folder decided above: the
# app lives in one of two places, and the + button in System Settings needs the
# right one.
cat <<MSG

==> Two permissions are left for you to grant

  Open the app and macOS will ask for them one at a time: the microphone first,
  and Accessibility only after the microphone prompt is answered. Both are
  required:

    Microphone      without it there is no audio
    Accessibility   without it the app cannot paste at the cursor. If you try to
                    dictate, recording is blocked before audio is captured and
                    an alert offers to open the right System Settings page

  If no microphone prompt appears within about 10 seconds, run
  bash scripts/verify-install.sh and follow what it says about the microphone.

  If the Accessibility window does not show up, go to
  System Settings › Privacy & Security › Accessibility and turn on NeverType.
  If it is not in the list, click + and choose $DEST.

==> How to use

  Hold Right ⌘, speak, release. The text appears wherever the cursor is.
  Pressing any regular key (or Esc) during the hold cancels and discards the audio.

  Hands-free: two quick taps on the key lock the recording; one tap finishes
  and transcribes; Esc discards. While locked, typing does not cancel. A second
  key can lock with one tap: "Choose a hands-free key…" under "Hands-free".

  In the menu bar menu: the key (the three quick picks Right ⌘, Right ⌥ and
  Right ⌃, or another supported modifier, Fn or an extra mouse button through
  "Other key or mouse button…", which takes the next press) and the sounds are
  under "Hotkey"; the latest transcriptions under "Copy Last Transcription" and
  "History", where clicking copies; "Clear History…" asks, then deletes the
  transcriptions and the audio kept on disk; terms and replacements under
  "Vocabulary…". Clicking the floating orb opens that
  same menu, which is how you reach it in full screen. Holding Option as it
  opens adds the trigger, the model and the version.

MSG

info "Opening"
open "$DEST"
ok "done"
