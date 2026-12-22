#!/bin/bash
# Puts the model where the app looks for it: the copy already installed, the
# one brought into models/, or a download, in that order, and only bytes with
# the pinned sha256.
#
# The file is the one ggml publishes on Hugging Face, and it is byte for byte
# what converting OpenAI's checkpoint produces: four conversions in four, with
# torch 2.8.0, 2.13.0 and 2.16.0, Python 3.9.6 to 3.15.3 and three
# whisper-quantize versions, gave this sha256 (measured 2026-12-22). Until then
# every Mac converted it, which took Homebrew, cmake, Python and 3.6 GB of
# downloads for the one model the app loads. scripts/setup-bench.sh still
# builds it from the original, for a network that blocks Hugging Face.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL="ggml-large-v3-turbo-q5_0.bin"
# The address names a commit of the Hugging Face repository, not `main`: a
# branch moves, and the sha256 below would then refuse every download. The
# address answers 302 to another domain and then 200, 574041195 bytes.
MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin"
MODEL_SHA256="394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"
SOURCE="$REPO_ROOT/models/$MODEL"
DEST_DIR="$HOME/Library/Application Support/NeverType/models"
DEST="$DEST_DIR/$MODEL"

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m  %s\n' "$*"; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# The checksum, and not magic and size: a filtering proxy's HTML page under the
# model's name, a download cut at any point and a same-size file with other
# bytes all fail it, and no floor tells the last two apart from the model.
has_pinned_bytes() {
  [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "$MODEL_SHA256" ]
}

size_mb() { echo "$(( $(stat -f%z "$1") / 1048576 ))"; }

# The receipt that setup-bench.sh used to put next to the model is no longer
# read; one left from that time goes when the model is replaced, so nothing
# stale sits beside it.
promote() {
  rm -f "$DEST.sha256"
  mv "$1" "$DEST"
  ok "$(size_mb "$DEST") MB at $DEST"
}

ways_out="Two ways out:
      - bring $MODEL from another Mac into models/
        and run bash scripts/fetch-model.sh again; only the .bin is needed
      - build it from OpenAI's original with bash scripts/setup-bench.sh,
        which needs Homebrew and Python, then run bash scripts/fetch-model.sh"

if has_pinned_bytes "$DEST"; then
  ok "model already installed ($(size_mb "$DEST") MB)"
  echo "  $DEST"
  exit 0
fi

# In the destination folder, so the last step is a rename on the same volume:
# an interrupted run leaves the old model or the new one, never half of one.
# A folder the person cannot write in, as one left by a run under sudo, used
# to end on mktemp's own line, with no `error:` and nothing about the model.
cannot_write="cannot write in $DEST_DIR. Nothing was changed: the model that
      was installed, if any, is as it was. Make the folder writable for you and
      run again."
mkdir -p "$DEST_DIR" 2>/dev/null || fail "$cannot_write"
partial="$(mktemp "$DEST_DIR/.model.XXXXXX" 2>/dev/null)" || fail "$cannot_write"
trap 'rm -f "$partial"' EXIT

if [ -f "$SOURCE" ]; then
  if has_pinned_bytes "$SOURCE"; then
    info "Installing the model from models/"
    cp "$SOURCE" "$partial"
    has_pinned_bytes "$partial" || fail "the copy of models/$MODEL does not match its source. Run again."
    promote "$partial"
    exit 0
  fi
  warn "models/$MODEL does not match the pinned sha256; leaving it there and downloading"
fi

info "Downloading the model (547 MB)"
# A connection that does not open gives up after 30 s, and a transfer with no
# byte for 60 s counts as stalled. There is no limit on the whole download: the
# runners took 9 and 12 s, a slow link can take an hour, and slow is not broken.
#
# `%{errormsg}` is curl's own reason, written to stdout, which carries nothing
# else here; the progress bar stays on the terminal.
curl_rc=0
curl_error="$(curl --fail --location --progress-bar \
  --connect-timeout 30 --speed-limit 1 --speed-time 60 \
  --write-out '%{errormsg}' --output "$partial" "$MODEL_URL")" || curl_rc=$?
if [ "$curl_rc" -ne 0 ]; then
  fail "could not download the model: ${curl_error:-curl exited with $curl_rc}.
      The model that was installed, if any, is as it was.
      $ways_out"
fi

if ! has_pinned_bytes "$partial"; then
  fail "the download finished, but it is not the model: $(stat -f%z "$partial") bytes
      with another sha256, where the model is 574041195 bytes. A network that
      filters downloads answers with a page of its own, and this is how that
      shows up. The model that was installed, if any, is as it was.
      $ways_out"
fi
promote "$partial"
