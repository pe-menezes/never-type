#!/bin/bash
# Prepares the latency bench: installs whisper.cpp, proves the Metal backend
# loads, and builds the quantized ggml models in models/.
#
# Idempotent: running again redoes nothing that is already done.
#
# Installing the app does not need this script: scripts/fetch-model.sh gets the
# one model the app loads, from Hugging Face or, on a network that blocks it,
# from OpenAI's original. This one is for the bench, which compares three
# models. It gets OpenAI's .pt checkpoints and converts them with the same
# scripts/convert-checkpoint.py, here with Homebrew's libggml-base.dylib, which
# comes with whisper.cpp. The three come out with the bytes whisper.cpp's own
# converter and whisper-quantize gave (measured 2026-12-22); large-v3-turbo-q5_0 is
# also the file Hugging Face publishes, so fetch-model.sh accepts it from
# models/, and the other two keep their .sha256 receipts.
#
# Homebrew's ggml is not pinned to a version, and nothing here watches it: it
# serves only the bench, and the receipts record what it made
# (.vibeflow/patterns/terceiros-pinados.md).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/scripts/model-artifacts.sh"
MODELS_DIR="$REPO_ROOT/models"
BUILD_DIR="$REPO_ROOT/.cache"
PT_CACHE="$HOME/.cache/whisper"
CDN="https://openaipublic.azureedge.net/main/whisper/models"

# Candidates from the spec. Turbo is the favorite; small is the latency floor.
# Format: ggml-name : openai-name : sha256 (also the path on the CDN) : quant : floor in MB
#
# Size floors reject clearly incomplete output. Completed models also require a
# matching SHA-256 receipt before reuse; size alone cannot detect truncation.
MODELS=(
  "large-v3-turbo-q5_0:large-v3-turbo:aff26ae408abcba5fbf8813c21e62b0941638c5f6eebfb145be0c9839262a19a:q5_0:400"
  "medium-q5_0:medium:345ae4da62f9b3d59415adc60127b97c714f32e89e936602e85993674d08dcb1:q5_0:400"
  "small-q5_1:small:9ecf779972d90ba49c06d968637d720dd632c55bbf19d441fb42bf17a411e794:q5_1:130"
)

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m  %s\n' "$*"; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

size_mb() { echo "$(( $(stat -f%z "$1") / 1048576 ))"; }

# --- prerequisites ------------------------------------------------------------

[ "$(uname -s)" = "Darwin" ] || fail "this bench only makes sense on macOS."
[ "$(uname -m)" = "arm64" ]  || fail "Apple Silicon is required: without Metal the measurement says nothing."
command -v brew >/dev/null   || fail "Homebrew not found. Install it from https://brew.sh"

info "Checking whisper.cpp"
if command -v whisper-cli >/dev/null 2>&1; then
  ok "whisper-cli already installed"
else
  info "Installing whisper.cpp via Homebrew (brings ggml with Metal in the bottle)"
  brew install whisper.cpp
fi
command -v whisper-cli >/dev/null || fail "whisper-cli did not end up on the PATH."

# --- smoke test: does the Metal backend load? ---------------------------------
#
# ggml loads backends dynamically. If Metal does not come in, inference falls
# back to the CPU WITH NO ERROR — it just gets ~11x slower (encode 1635 ms
# against 143 ms, measured; see below). Finding that out now, with the tiny
# model Homebrew itself installs, costs seconds. Finding out later costs the
# credibility of every number in the bench.

info "Metal backend smoke test"

# Where Homebrew puts the fixtures depends on when the keg was built, not on
# what the formula is called today. `pkgshare` is `share/<formula name>`, and
# the formula was renamed whisper-cpp -> whisper.cpp, so a keg from before the
# rename has them under share/whisper-cpp and one installed after, under
# share/whisper.cpp. `brew --prefix` does not settle it: asked for either name
# it answers with the current one, /opt/homebrew/opt/whisper.cpp, and exits 0
# even on a machine where that path does not exist (measured on a keg from
# 2026-04-18). Under `set -e` that gets you the next line's error, about a
# directory nobody has, instead of this one. So try every layout and take the
# first that actually holds both files.
BREW_PREFIX="$(brew --prefix)"
WHISPER_OPT="$(brew --prefix whisper.cpp 2>/dev/null || true)"
SHARE_DIR=""
for candidate in "$WHISPER_OPT/share/whisper.cpp" \
                 "$BREW_PREFIX/share/whisper.cpp" \
                 "$BREW_PREFIX/opt/whisper-cpp/share/whisper-cpp" \
                 "$BREW_PREFIX/share/whisper-cpp"; do
  if [ -f "$candidate/for-tests-ggml-tiny.bin" ] && [ -f "$candidate/jfk.wav" ]; then
    SHARE_DIR="$candidate"
    break
  fi
done
[ -n "$SHARE_DIR" ] || fail "Homebrew's test files (for-tests-ggml-tiny.bin, jfk.wav) are in none
      of the layouts this script knows, under $BREW_PREFIX.
      Try: brew reinstall whisper.cpp"
ok "fixtures at $SHARE_DIR"

# ggml initializes the Metal device just to enumerate it, even when inference
# runs on the CPU: a `whisper-cli -ng` log contains 37 lines with the word
# "metal". Searching for "metal" proves the dylib loaded, not that the GPU was
# used — that false negative is what the Part 1 audit caught. The real
# discriminator is the backend whisper chose. Cost of the mistake, measured:
# encode 1635 ms on CPU against 143 ms on Metal, same model and audio.
metal_is_active() {
  local log="$1"
  grep -q 'whisper_backend_init_gpu: no GPU found' "$log" && return 1
  grep -Eq 'whisper_backend_init_gpu:.*MTL' "$log"
}

SMOKE_LOG="$(mktemp -t nevertype-smoke)"
trap 'rm -f "$SMOKE_LOG"' EXIT
whisper-cli -m "$SHARE_DIR/for-tests-ggml-tiny.bin" -f "$SHARE_DIR/jfk.wav" -nt \
  >/dev/null 2>"$SMOKE_LOG" || { cat "$SMOKE_LOG" >&2; fail "whisper-cli failed in the smoke test."; }

if metal_is_active "$SMOKE_LOG"; then
  ok "Metal active:"
  grep -E 'whisper_backend_init_gpu:' "$SMOKE_LOG" | head -3 | sed 's/^/      /'
else
  echo "--- log ---" >&2; cat "$SMOKE_LOG" >&2; echo "-----------" >&2
  fail "the Metal backend did NOT load — inference would run on the CPU.
      Any number measured this way is misleading, so the bench stops here.
      Check: brew reinstall ggml whisper.cpp"
fi

# --- what is still missing ----------------------------------------------------

mkdir -p "$MODELS_DIR" "$PT_CACHE"

# ggml's little-endian magic is 6c6d6767 ("lmgg"). Check it with the size
# floor before generating or verifying a checksum receipt.
GGML_MAGIC_HEX=6c6d6767
is_valid_ggml() {  # <file> <floor in MB>
  [ -f "$1" ] || return 1
  [ "$(head -c 4 "$1" | xxd -p)" = "$GGML_MAGIC_HEX" ] || return 1
  [ "$(( $(stat -f%z "$1") / 1048576 ))" -ge "$2" ]
}

pending=()
for entry in "${MODELS[@]}"; do
  IFS=':' read -r ggml_name _ _ _ min_mb <<< "$entry"
  if ! is_valid_ggml "$MODELS_DIR/ggml-${ggml_name}.bin" "$min_mb" \
      || ! model_has_receipt "$MODELS_DIR/ggml-${ggml_name}.bin"; then
    pending+=("$entry")
  fi
done

if [ ${#pending[@]} -eq 0 ]; then
  info "Models in $MODELS_DIR"
  for entry in "${MODELS[@]}"; do
    IFS=':' read -r ggml_name _ _ _ _ <<< "$entry"
    printf '  %-26s %5s MB\n' "$ggml_name" "$(size_mb "$MODELS_DIR/ggml-${ggml_name}.bin")"
  done
  echo
  ok "Bench ready."
  echo "  Next: record 3 fixtures with scripts/record-fixture.sh (see fixtures/README.md),"
  echo "        then run scripts/bench.sh"
  exit 0
fi

# --- conversion tooling -------------------------------------------------------
#
# Only looked for when there is a model to build. The converter is the
# project's, with the standard library of the Command Line Tools' Python; the
# quantization is ggml's, from the libggml-base.dylib that Homebrew installs
# with whisper.cpp. Until 2026-12-22 this took a virtual environment with about
# 300 MB of Python packages from PyPI, an export of the system certificates for
# a TLS-inspecting proxy, a downloaded copy of whisper.cpp's converter and
# whisper-quantize.

mkdir -p "$BUILD_DIR"
WHISPER_REPO="$BUILD_DIR/whisper-repo"
GGML_OPT="$(brew --prefix ggml 2>/dev/null || true)"
GGML_BASE=""
for candidate in "$GGML_OPT/lib/libggml-base.dylib" "$BREW_PREFIX/lib/libggml-base.dylib"; do
  if [ -f "$candidate" ]; then
    GGML_BASE="$candidate"
    break
  fi
done
[ -n "$GGML_BASE" ] || fail "Homebrew's libggml-base.dylib is in none of the places this script knows,
      under $BREW_PREFIX. Try: brew reinstall ggml whisper.cpp"
ok "ggml at $GGML_BASE"

ensure_pinned_assets "$WHISPER_REPO" "$OPENAI_WHISPER_URL" "$OPENAI_WHISPER_COMMIT" \
  || fail "could not prepare the pinned openai/whisper assets. Check the error above and rerun."

# --- building the models ------------------------------------------------------

for entry in "${pending[@]}"; do
  IFS=':' read -r ggml_name pt_name sha quant min_mb <<< "$entry"
  pt_file="$PT_CACHE/${pt_name}.pt"
  out_ggml="$MODELS_DIR/ggml-${ggml_name}.bin"

  info "Model $ggml_name"

  # 1. .pt checkpoint on OpenAI's CDN (the sha256 is also the path)
  if [ -f "$pt_file" ] && [ "$(shasum -a 256 "$pt_file" | cut -d' ' -f1)" = "$sha" ]; then
    ok "checkpoint already cached ($(size_mb "$pt_file") MB)"
  else
    [ -f "$pt_file" ] && warn "checkpoint with the wrong checksum, downloading again"
    curl -L --fail --retry 5 --retry-delay 3 --progress-bar \
         -o "$pt_file" "$CDN/$sha/${pt_name}.pt" \
      || fail "download of ${pt_name}.pt failed.
      If it returned 403, check whether OpenAI's CDN is also on your network's blocklist:
        curl -sIL $CDN/$sha/${pt_name}.pt"
    [ "$(shasum -a 256 "$pt_file" | cut -d' ' -f1)" = "$sha" ] \
      || { rm -f "$pt_file"; fail "${pt_name}.pt downloaded corrupt (checksum) and was removed."; }
    ok "downloaded and verified ($(size_mb "$pt_file") MB)"
  fi

  # The converter writes into a temporary file. A killed conversion must
  # never become a model on the next run.
  out_partial="$(mktemp "$MODELS_DIR/.${ggml_name}.XXXXXX")"
  trap 'rm -f "$SMOKE_LOG" "${out_partial:-}"' EXIT
  info "  converting to $quant"
  # The Command Line Tools' Python, with -I: the python3 first on the PATH can
  # be a pyenv shim that does not run, and PYTHONPATH could shadow a module of
  # the standard library.
  /usr/bin/python3 -I "$REPO_ROOT/scripts/convert-checkpoint.py" "$pt_file" "$WHISPER_REPO/whisper/assets" \
      "$GGML_BASE" "$quant" "$out_partial" \
    || fail "conversion of $pt_name failed."
  is_valid_ggml "$out_partial" "$min_mb" \
    || fail "conversion produced an invalid file."
  # Clear the old receipt before replacement: interruption between the two
  # renames causes a safe rebuild, never approval of unverified bytes.
  rm -f "$out_ggml.sha256"
  mv "$out_partial" "$out_ggml"
  model_write_receipt "$out_ggml" || fail "could not record the model checksum."
  ok "$ggml_name ready ($(size_mb "$out_ggml") MB)"
done

# --- summary ------------------------------------------------------------------

echo
info "Models in $MODELS_DIR"
missing=0
for entry in "${MODELS[@]}"; do
  IFS=':' read -r ggml_name _ _ _ min_mb <<< "$entry"
  f="$MODELS_DIR/ggml-${ggml_name}.bin"
  if is_valid_ggml "$f" "$min_mb" && model_has_receipt "$f"; then
    printf '  %-26s %5s MB\n' "$ggml_name" "$(size_mb "$f")"
  else
    printf '  %-26s %s\n' "$ggml_name" "MISSING"
    missing=$((missing + 1))
  fi
done
echo
[ "$missing" -eq 0 ] || fail "$missing model(s) missing. Run the script again."

ok "Bench ready."
echo "  Next: record 3 fixtures with scripts/record-fixture.sh (see fixtures/README.md),"
echo "        then run scripts/bench.sh"
