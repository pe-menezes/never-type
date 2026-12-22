#!/bin/bash
# Checks what can be checked from the outside about a NeverType installation.
#
# Exists because the installation has a failure mode that is easy to miss:
# without Accessibility the app cannot insert text. A trigger is now blocked
# before recording and opens an alert with the repair path; the slashed icon,
# menu and log repeat the same diagnosis.
#
# Permissions are not checked from the outside: TCC belongs to the system. What
# the script does is read the last `permissions:` line the app wrote to its log,
# and say exactly which one is missing. That is a warning and never a failure:
# `update.sh` runs this script, and a permission still being granted is not a
# broken installation. What matters is still dictation inserting text, and the
# end of the script says so out loud.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL="$HOME/Library/Application Support/NeverType/models/ggml-large-v3-turbo-q5_0.bin"
# Truncated at every launch, and the app writes a `permissions:` line at launch
# and whenever a reading changes (`PermissionLog` in NeverTypeCore holds the
# format).
APP_LOG="$HOME/Library/Application Support/NeverType/nevertype.log"

# The ggml magic is 0x67676d6c written as a little-endian uint32, so in the file
# it comes out reversed: 6c6d6767, which read as text becomes "lmgg". Comparing
# in hexadecimal avoids that trip-up — and catches the case that matters most
# here, which is a filtering proxy returning an HTML error page under a model's
# name.
GGML_MAGIC_HEX=6c6d6767
# 400 MB for a 547 MB model — the same floor as ModelStore.minimumBytes in the
# app and install.sh; fetch-model.sh compares the sha256. A low floor would
# approve an interrupted download: reproduced with 100 KB of the real model,
# whisper.cpp accepts it as an "empty model" and the process dies on the first
# inference (docs/pitfalls.md).
MODEL_MIN_MB=400

# The VAD model that ships inside the bundle. 800 KB for an 864 KB file, the
# same floor as ModelStore.minimumVoiceActivityBytes in the Swift code.
VAD_MODEL="ggml-silero-v6.2.0.bin"
VAD_MIN_KB=800

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m  %s\n' "$*"; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# `problem` instead of `fail` in the body, on purpose: whoever reads this script
# is usually an agent, and exiting on the first error would make it fix one
# thing, run again, discover the second. Here it sees the whole list at once.
problems=0
problem() {
  printf '\033[1;31m  x\033[0m  %s\n' "$*" >&2
  problems=$((problems + 1))
}

[ "$(uname -s)" = "Darwin" ] || fail "only runs on macOS."
[ "$(uname -m)" = "arm64" ]  || fail "needs Apple Silicon: without Metal, transcription is far too slow."

# Checked at the start because every fix message below says to run
# `bash scripts/...`, and that only works from inside the repository. An agent
# that copied this script somewhere else would get instructions that do not
# work.
[ -x "$REPO_ROOT/scripts/install.sh" ] || fail "could not find $REPO_ROOT/scripts/install.sh.
      Run this script from inside the cloned repository, not from a loose copy."
[ -f "$REPO_ROOT/scripts/app-location.sh" ] || fail "could not find $REPO_ROOT/scripts/app-location.sh.
      Run this script from inside the cloned repository, not from a loose copy."
# shellcheck source=app-location.sh
source "$REPO_ROOT/scripts/app-location.sh"

# --- the app ------------------------------------------------------------------

# Where the app is, not where it would go: this script checks and never
# installs, so a /Applications this user cannot write changes nothing here.
find_installed_app
APP="$APP_PATH"
USER_APP="$HOME/Applications/$APP_BUNDLE"

info "Application"
if [ -n "$APP" ]; then
  ok "installed at $APP"
  if [ -n "$APP_OTHER_COPY" ]; then
    warn "a second copy of NeverType is at $APP_OTHER_COPY; checked $APP, the one
      install.sh and update.sh keep up to date. Nothing deletes the other one."
  fi
  # The diagnostics go to a variable instead of /dev/null: a signature that does
  # not verify needs to say why, or the next step is guessing.
  if signature="$(codesign --verify --strict "$APP" 2>&1)"; then
    ok "signature verifies"
  else
    problem "the signature of $APP does not verify:
      ${signature:-no output from codesign}
      Rebuild and reinstall: bash scripts/build-app.sh && bash scripts/install.sh"
  fi
  # The VAD model lives inside the bundle, not in Application Support, and the
  # app refuses to start transcribing without it. Checking only the signature
  # would call a bundle healthy that fails on the first dictation with
  # "voice activity model not found".
  vad="$APP/Contents/Resources/$VAD_MODEL"
  if [ ! -f "$vad" ]; then
    problem "the voice activity model is missing at $vad.
      Rebuild and reinstall: bash scripts/build-app.sh && bash scripts/install.sh"
  else
    vad_magic="$(head -c 4 "$vad" | xxd -p)"
    vad_kb=$(( $(stat -f%z "$vad") / 1024 ))
    if [ "$vad_magic" != "$GGML_MAGIC_HEX" ]; then
      problem "the file at $vad is not a ggml: magic $vad_magic, expected $GGML_MAGIC_HEX.
      Rebuild and reinstall: bash scripts/build-app.sh && bash scripts/install.sh"
    elif [ "$vad_kb" -lt "$VAD_MIN_KB" ]; then
      problem "truncated voice activity model: $vad_kb KB, minimum $VAD_MIN_KB KB.
      Rebuild and reinstall: bash scripts/build-app.sh && bash scripts/install.sh"
    else
      ok "voice activity model present ($vad_kb KB)"
    fi
  fi
else
  problem "NeverType is not installed: neither $SYSTEM_APPLICATIONS/$APP_BUNDLE nor $USER_APP exists.
      Run: bash scripts/install.sh"
  # Named for the messages below, which say how to open and where to find it.
  APP="$SYSTEM_APPLICATIONS/$APP_BUNDLE or $USER_APP"
fi

# --- the process --------------------------------------------------------------

info "Process"
if pid="$(pgrep -x NeverType)"; then
  ok "running (pid $pid)"
elif [ -n "$APP_PATH" ]; then
  problem "NeverType is not running.
      Open it: open $APP"
else
  problem "NeverType is not running, and it is not installed (above)."
fi

# --- the model ----------------------------------------------------------------

# Every bad model gets the same one command: fetch-model.sh checks the sha256,
# replaces a file that does not match on its own, and names the way out when
# the network blocks the download. Telling an agent to `rm` first only added a
# step that deletes.
info "Model"
if [ ! -f "$MODEL" ]; then
  problem "model missing at $MODEL.
      Run: bash scripts/fetch-model.sh"
else
  model_magic="$(head -c 4 "$MODEL" | xxd -p)"
  model_mb=$(( $(stat -f%z "$MODEL") / 1048576 ))
  if [ "$model_magic" != "$GGML_MAGIC_HEX" ]; then
    problem "the file at $MODEL is not a ggml: magic $model_magic, expected $GGML_MAGIC_HEX.
      A filtering proxy returns an HTML error page under a model's name, and
      this is exactly how that shows up.
      Run: bash scripts/fetch-model.sh"
  elif [ "$model_mb" -lt "$MODEL_MIN_MB" ]; then
    problem "truncated model: $model_mb MB, minimum $MODEL_MIN_MB MB.
      The first bytes of an interrupted download are right, so the magic alone
      does not catch this.
      Run: bash scripts/fetch-model.sh"
  else
    ok "valid ($model_mb MB)"
  fi
fi

# --- permissions, as the app last read them -----------------------------------

# Before the count of problems, so it shows even when something else failed,
# and with `warn` only: the exit code stays the structure's.
#
# Added on 2026-10-15: a person installed through an agent, macOS showed the
# Accessibility prompt and never the microphone one, and the trigger did nothing.
# Nothing the agent could read said which permission was missing.
info "Permissions (as NeverType last read them)"
permissions_line=""
if [ -f "$APP_LOG" ]; then
  permissions_line="$(grep -E '^nevertype: permissions: ' "$APP_LOG" | tail -n 1 || true)"
fi
if [ -z "$permissions_line" ]; then
  warn "no permissions line in $APP_LOG.
      The app writes one at launch. Open NeverType (or quit and reopen it) and
      run this script again."
else
  mic_state="$(printf '%s\n' "$permissions_line" | sed -nE 's/.* microphone=([A-Za-z]+).*/\1/p')"
  ax_state="$(printf '%s\n' "$permissions_line" | sed -nE 's/.* accessibility=([A-Za-z]+).*/\1/p')"
  case "$mic_state" in
    authorized)
      ok "microphone: authorized" ;;
    notDetermined)
      warn "microphone: never answered. The macOS prompt did not appear, or nobody clicked it.
      Quit NeverType and open it again: it asks for the microphone at launch.
      System Settings may not list NeverType under Microphone until it is answered." ;;
    denied)
      warn "microphone: denied. macOS will not ask again.
      Open System Settings › Privacy & Security › Microphone and turn on NeverType." ;;
    restricted)
      warn "microphone: restricted. A configuration profile or Screen Time blocks it,
      and the switch in System Settings is not the person's to turn on. Ask whoever
      manages this Mac." ;;
    *)
      warn "microphone: unreadable in the log line: $permissions_line" ;;
  esac
  case "$ax_state" in
    granted)
      ok "accessibility: granted" ;;
    missing)
      warn "accessibility: missing. Without it the text cannot be inserted.
      Open System Settings › Privacy & Security › Accessibility and turn on
      NeverType. If it is not in the list, click + and choose $APP." ;;
    *)
      warn "accessibility: unreadable in the log line: $permissions_line" ;;
  esac
fi

# --- what this script does not know -------------------------------------------

echo
if [ "$problems" -gt 0 ]; then
  fail "$problems check(s) failed. Fix the above and run again."
fi

info "The part only you can verify"
cat <<'MSG'
  The permissions above are what NeverType last read, not proof that dictation
  works. With either one missing, a trigger is blocked before recording and an
  alert says why. Accessibility missing, or the microphone denied or
  restricted: the alert offers to open the right System Settings page. The
  microphone never answered: the app asks again, and if no answer comes the
  alert says to quit NeverType and open it again. The menu also says
  "Accessibility: missing" or "Microphone: missing", each with its item under
  it.

  Prove it by dictating:

    1. Open any text field.
    2. Hold Right ⌘, say a sentence, release.
    3. The text has to appear where the cursor is.

  Did it not appear? System Settings › Privacy & Security › Accessibility, and
  turn on NeverType. Try again; if macOS still reports it missing, quit and reopen
  the app.
MSG
ok "structure verified"
