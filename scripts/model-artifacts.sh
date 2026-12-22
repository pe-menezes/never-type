#!/bin/bash
# Shared pieces for the models built on this Mac, by scripts/fetch-model.sh and
# scripts/setup-bench.sh. A receipt records bytes only after the producer
# succeeds; a size floor alone also accepts interrupted output.

# openai/whisper supplies the two assets every conversion writes into the model,
# the mel filters and the tokenizer: if they changed without notice, the model
# would come out different in silence. So the commit is pinned, and both scripts
# read it from here.
OPENAI_WHISPER_URL="https://github.com/openai/whisper.git"
OPENAI_WHISPER_COMMIT="5f86d1d86363843179951550570367b37c5d6f78"

model_has_receipt() {
  local file="$1" expected actual
  [ -f "$file" ] && [ -f "$file.sha256" ] || return 1
  expected="$(cat "$file.sha256")"
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || return 1
  actual="$(shasum -a 256 "$file" | cut -d' ' -f1)" || return 1
  [ "$actual" = "$expected" ]
}

model_write_receipt() {
  local file="$1"
  shasum -a 256 "$file" | cut -d' ' -f1 > "$file.sha256.partial" || return 1
  mv "$file.sha256.partial" "$file.sha256"
}

ensure_pinned_assets() {
  local directory="$1" url="$2" commit="$3"
  if [ ! -d "$directory/.git" ]; then
    mkdir -p "$directory" || return 1
    git -C "$directory" init -q || return 1
  fi
  # Existing modifications may be someone's work, even in the cache.
  [ -z "$(git -C "$directory" status --porcelain)" ] || {
    printf 'Local changes in %s; move them aside before retrying.\n' "$directory" >&2
    return 1
  }
  if ! git -C "$directory" cat-file -e "$commit^{commit}" 2>/dev/null; then
    git -C "$directory" fetch --depth 1 "$url" "$commit" || return 1
  fi
  git -C "$directory" checkout --detach -q "$commit" || return 1
  [ "$(git -C "$directory" rev-parse HEAD)" = "$commit" ]
}
