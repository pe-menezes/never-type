#!/bin/bash
# Puts the model where the app looks for it: the copy already installed, the
# one brought into models/, a download from Hugging Face or, when Hugging Face
# is out of reach, a build from OpenAI's original checkpoint on this Mac, in
# that order, and only bytes with the pinned sha256.
#
# The file is the one ggml publishes on Hugging Face, and it is byte for byte
# what converting OpenAI's checkpoint produces: four conversions in four, with
# whisper.cpp's own converter on three versions of its Python packages, Python
# 3.9.6 to 3.15.3 and three whisper-quantize versions, gave this sha256, and so
# did scripts/convert-checkpoint.py, with the standard library and the
# libggml-base of vendor/ (measured 2026-12-22). That is what lets a network
# that blocks Hugging Face, as company networks often do, still end here without
# Homebrew or Python packages: OpenAI's CDN, which serves the original, is
# rarely on the same blocklist.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL="ggml-large-v3-turbo-q5_0.bin"
# The address names a commit of the Hugging Face repository, not `main`: a
# branch moves, and the sha256 below would then refuse every download. The
# address answers 302 to another domain and then 200, 574041195 bytes.
MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin"
MODEL_SHA256="394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"
MODEL_BYTES=574041195
# OpenAI's original, 1617941637 bytes. The path on the CDN is its sha256, so
# the address cannot serve other bytes and still check out.
ORIGINAL_URL="https://openaipublic.azureedge.net/main/whisper/models/aff26ae408abcba5fbf8813c21e62b0941638c5f6eebfb145be0c9839262a19a/large-v3-turbo.pt"
ORIGINAL_SHA256="aff26ae408abcba5fbf8813c21e62b0941638c5f6eebfb145be0c9839262a19a"
ORIGINAL_BYTES=1617941637
SOURCE="$REPO_ROOT/models/$MODEL"
DEST_DIR="$HOME/Library/Application Support/NeverType/models"
DEST="$DEST_DIR/$MODEL"
CACHE="$REPO_ROOT/.cache"
# Where OpenAI's own whisper package keeps it. Used when it checks out, and
# never deleted: it is not this script's.
USER_ORIGINAL="$HOME/.cache/whisper/large-v3-turbo.pt"
# Where this script keeps the one it downloads, until the model is in place.
OWN_ORIGINAL="$CACHE/large-v3-turbo.pt"
VENDOR="$REPO_ROOT/vendor/whisper"
VENDOR_GGML_BASE="$VENDOR/lib/libggml-base.a"

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m  %s\n' "$*"; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }

# The checksum, and not magic and size: a filtering proxy's HTML page under the
# model's name, a download cut at any point and a same-size file with other
# bytes all fail it, and no floor tells the last two apart from the model.
has_pinned_bytes() {
  [ -f "$1" ] && [ "$(sha256_of "$1")" = "$MODEL_SHA256" ]
}

has_original_bytes() {
  [ -f "$1" ] && [ "$(sha256_of "$1")" = "$ORIGINAL_SHA256" ]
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

ways_out="The way out that is left: bring $MODEL from another Mac
      into models/ and run bash scripts/fetch-model.sh again; only the .bin is needed"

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
original_partial=""
work=""
# Each name only once it is set: an empty one would reach rm as a path.
trap 'rm -f "$partial"; [ -z "$original_partial" ] || rm -f "$original_partial"; [ -z "$work" ] || rm -rf "$work"' EXIT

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
# The write-out goes to stdout, which carries nothing else here, and the
# progress bar stays on the terminal: the last HTTP status, the bytes that came
# down and curl's own reason. They tell a network that never let the model
# through from one that let it start and then dropped.
curl_rc=0
curl_out="$(curl --fail --location --progress-bar \
  --connect-timeout 30 --speed-limit 1 --speed-time 60 \
  --write-out '%{http_code} %{size_download} %{errormsg}' --output "$partial" "$MODEL_URL")" || curl_rc=$?
http_code=""
downloaded=""
curl_error=""
read -r http_code downloaded curl_error <<<"$curl_out" || true

if [ "$curl_rc" -eq 0 ] && has_pinned_bytes "$partial"; then
  promote "$partial"
  exit 0
fi

if [ "$curl_rc" -ne 0 ]; then
  # Bytes of a 200 that stopped coming: the network let Hugging Face through,
  # and building from the original would download 1.6 GB to make up for a
  # dropped connection. Anything else (no connection, an HTTP error, a
  # certificate the Mac does not trust) is a network that does not let it.
  case "$http_code" in
    2*)
      if [ "${downloaded:-0}" -gt 0 ] 2>/dev/null; then
        # Running again comes first, since most drops do not repeat. A proxy
        # with a size limit per file cuts at the same point every time, and
        # for that one the other Mac is the way.
        fail "the model started to come down from Hugging Face and the connection
      dropped: ${curl_error:-curl exited with $curl_rc}, after $downloaded bytes.
      This network does not block Hugging Face, so nothing else was downloaded,
      and the model that was installed, if any, is as it was.
      Run bash scripts/fetch-model.sh again. If it drops the same way again,
      bring $MODEL from another Mac into models/
      and run bash scripts/fetch-model.sh again; only the .bin is needed"
      fi
      ;;
  esac
  reason="${curl_error:-curl exited with $curl_rc}"
else
  # A network that filters downloads answers with a page of its own, and this
  # is how that shows up.
  reason="it sent $(stat -f%z "$partial") bytes with another sha256, where the model is $MODEL_BYTES bytes"
fi
: > "$partial"

# --- the original, converted on this Mac --------------------------------------

if has_original_bytes "$USER_ORIGINAL"; then
  original="$USER_ORIGINAL"
  plan="already on this Mac at $original"
elif has_original_bytes "$OWN_ORIGINAL"; then
  original="$OWN_ORIGINAL"
  plan="already downloaded by an earlier run"
else
  original=""
  plan="a 1.6 GB download"
fi
warn "Hugging Face is out of reach ($reason), so the model is built here from OpenAI's original: $plan"

# Everything that fails cheaply comes before the 1.6 GB: the library, the
# space, the two assets.
#
# The quantization is ggml's own, from the libggml-base.a that build-app.sh
# compiled at the pinned whisper.cpp commit and listed in its manifest.
# install.sh compiles before it fetches the model, so on that path it is here.
if [ ! -f "$VENDOR_GGML_BASE" ] || [ ! -f "$VENDOR/MANIFEST" ]; then
  fail "vendor/whisper, with the ggml library that builds the model, is not
      there yet. Run bash scripts/install.sh, which compiles it before it
      fetches the model.
      $ways_out"
fi
if ! grep -qxF "$(sha256_of "$VENDOR_GGML_BASE")  ./libggml-base.a" "$VENDOR/MANIFEST"; then
  fail "vendor/whisper/lib/libggml-base.a is not the one vendor/whisper/MANIFEST
      lists. Run bash scripts/install.sh, which rebuilds vendor/ from the pinned
      whisper.cpp.
      $ways_out"
fi
# shellcheck source=model-artifacts.sh
source "$REPO_ROOT/scripts/model-artifacts.sh"

# .cache/ takes the two assets even when the original comes from
# ~/.cache/whisper/. In a folder this user cannot write in, as one left by a run
# under sudo, git and mktemp would each fail on a line of their own, with no
# `error:`. The probe is a real write.
cache_probe=""
if ! mkdir -p "$CACHE" 2>/dev/null \
    || ! cache_probe="$(mktemp "$CACHE/.probe.XXXXXX" 2>/dev/null)"; then
  fail "cannot write in $CACHE, where the conversion keeps its files.
      Nothing was downloaded, and the model that was installed, if any, is as it
      was. Make the folder writable for you and run again.
      $ways_out"
fi
rm -f "$cache_probe"
# The original goes into .cache/ and the model into the destination folder,
# and the two can be on different volumes. The converter itself takes about
# 630 MB of memory and no disk (measured 2026-12-22).
# The volume is df's too, which follows a link: stat -f%d answers for the
# link's own volume, and would count a .cache/ linked to an external disk on
# the internal one.
free_kb() { df -Pk "$1" | awk 'NR == 2 { print $4 }'; }
volume_of() { df -Pk "$1" | awk 'NR == 2 { print $1 }'; }
need_dest=$(( MODEL_BYTES / 1024 + 1 ))
need_cache=0
[ -n "$original" ] || need_cache=$(( ORIGINAL_BYTES / 1024 + 1 ))
if [ "$(volume_of "$CACHE")" = "$(volume_of "$DEST_DIR")" ]; then
  need_dest=$(( need_dest + need_cache ))
  need_cache=0
fi
for check in "$DEST_DIR:$need_dest" "$CACHE:$need_cache"; do
  folder="${check%:*}"
  need="${check##*:}"
  [ "$need" -gt 0 ] || continue
  free="$(free_kb "$folder")"
  if [ "$free" -lt "$need" ]; then
    fail "not enough space to build the model: $(( need / 1024 )) MB needed on the
      volume of $folder, $(( free / 1024 )) MB free.
      $ways_out"
  fi
done

# A dylib from the static library, which ctypes can open: 0.5 s with the
# Command Line Tools (measured 2026-12-22). The path goes by -Xlinker, which
# passes it whole: -Wl, splits at commas, and a clone in "projects, old" makes
# the linker look for a library named "projects".
work="$(mktemp -d "${TMPDIR:-/tmp}/nevertype-convert.XXXXXX")"
library="$work/libggml-base.dylib"
if ! xcrun clang++ -dynamiclib -mmacosx-version-min=14.0 \
    -Xlinker -force_load -Xlinker "$VENDOR_GGML_BASE" -o "$library" >"$work/link.log" 2>&1; then
  cat "$work/link.log" >&2
  fail "could not make a library of vendor/whisper/lib/libggml-base.a (the error above).
      $ways_out"
fi

# mel_filters.npz and multilingual.tiktoken, from openai/whisper at the pinned
# commit: 7.1 MB through git (measured 2026-12-22).
assets_repo="$CACHE/whisper-repo"
if ! ensure_pinned_assets "$assets_repo" "$OPENAI_WHISPER_URL" "$OPENAI_WHISPER_COMMIT" \
    || [ ! -f "$assets_repo/whisper/assets/mel_filters.npz" ] \
    || [ ! -f "$assets_repo/whisper/assets/multilingual.tiktoken" ]; then
  fail "could not get the two files the conversion needs from openai/whisper at
      commit $OPENAI_WHISPER_COMMIT (the error above).
      $ways_out"
fi

if [ -z "$original" ]; then
  rm -f "$OWN_ORIGINAL"
  info "Downloading OpenAI's original (1.6 GB)"
  original_partial="$(mktemp "$CACHE/.original.XXXXXX")"
  curl_rc=0
  curl_error="$(curl --fail --location --progress-bar \
    --connect-timeout 30 --speed-limit 1 --speed-time 60 \
    --write-out '%{errormsg}' --output "$original_partial" "$ORIGINAL_URL")" || curl_rc=$?
  if [ "$curl_rc" -ne 0 ]; then
    fail "could not download OpenAI's original either: ${curl_error:-curl exited with $curl_rc}.
      The model that was installed, if any, is as it was.
      $ways_out"
  fi
  if ! has_original_bytes "$original_partial"; then
    fail "the download from OpenAI finished, but it is not the checkpoint:
      $(stat -f%z "$original_partial") bytes with another sha256, where it is $ORIGINAL_BYTES bytes.
      The model that was installed, if any, is as it was.
      $ways_out"
  fi
  mv "$original_partial" "$OWN_ORIGINAL"
  original_partial=""
  original="$OWN_ORIGINAL"
  ok "original downloaded and checked"
fi

# About 25 s and 630 MB of memory for this model (measured 2026-12-22). A
# failure here keeps a checked original for the next run.
#
# The Command Line Tools' Python, by its path, and with -I, which leaves out
# PYTHONPATH, the user's site-packages and the folder of the script: the python3
# first on the PATH can be a pyenv shim with no version set, which would fail
# only after the 1.6 GB.
info "Building the model from the original"
if ! /usr/bin/python3 -I "$REPO_ROOT/scripts/convert-checkpoint.py" "$original" \
    "$assets_repo/whisper/assets" "$library" q5_0 "$partial"; then
  fail "could not build the model from the original (the error above). The model
      that was installed, if any, is as it was.
      $ways_out"
fi
if ! has_pinned_bytes "$partial"; then
  fail "the model built from the original does not have the pinned sha256:
      $(stat -f%z "$partial") bytes, $(sha256_of "$partial").
      The model that was installed, if any, is as it was.
      $ways_out"
fi
promote "$partial"
if [ "$original" = "$OWN_ORIGINAL" ]; then
  rm -f "$OWN_ORIGINAL"
fi
