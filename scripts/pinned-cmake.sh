#!/bin/bash
# Finds the cmake that scripts/build-app.sh compiles whisper.cpp with: the one
# on the PATH, or else Kitware's official macOS package, pinned by sha256.
#
# A Mac with only the Command Line Tools has no cmake, and asking for Homebrew
# to get one was the heaviest step of the install. With this package and the
# system PATH alone, build-app.sh built the app in 118 s on macos-15 and 132 s
# on macos-26 (measured 2026-12-22).
#
# Functions only, sourced like model-artifacts.sh: build-app.sh unlocks the
# signing keychain before it gets here, and this way a test runs the logic
# without it. The caller owns the strict mode, the messages and the cleanup of
# the folder it passes in.

CMAKE_URL="https://github.com/Kitware/CMake/releases/download/v4.5.2/cmake-4.5.2-macos-universal.tar.gz"
CMAKE_SHA256="55d0cc30ab949dfa074a84cce5b90b45554ed035e032cd6470bc8dae09e86778"
CMAKE_BYTES=92800526
CMAKE_ARCHIVE="cmake-4.5.2-macos-universal.tar.gz"

cmake_package_checks_out() {
  [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "$CMAKE_SHA256" ]
}

# locate_cmake <cache folder> <empty folder to extract into>
# Sets CMAKE_BIN on success, and CMAKE_ERROR with the reason on failure.
#
# The package stays in the cache, checked on every use, because it is 89 MB
# and a rebuild of vendor/ would download it again. What does not check out is
# deleted and downloaded again. The extracted tree, 276 MB, lives only in the
# folder the caller passes, which the caller removes on exit.
locate_cmake() {
  local cache="$1" work="$2" archive partial reason rc
  CMAKE_BIN=""
  CMAKE_ERROR=""
  if CMAKE_BIN="$(command -v cmake)"; then
    return 0
  fi
  archive="$cache/$CMAKE_ARCHIVE"
  if [ -f "$archive" ] && ! cmake_package_checks_out "$archive"; then
    printf '  !  %s does not match its sha256; downloading it again\n' "$archive" >&2
    rm -f "$archive"
  fi
  if [ ! -f "$archive" ]; then
    mkdir -p "$cache" || { CMAKE_ERROR="could not create $cache"; return 1; }
    partial="$(mktemp "$cache/.cmake.XXXXXX")" || { CMAKE_ERROR="could not write in $cache"; return 1; }
    printf '==> Downloading cmake 4.5.2 from Kitware (89 MB), since there is none on the PATH\n' >&2
    # Same limits as fetch-model.sh: 30 s for a connection that does not
    # open, 60 s with no byte for one that stalled, none for a slow one.
    rc=0
    reason="$(curl --fail --location --progress-bar \
      --connect-timeout 30 --speed-limit 1 --speed-time 60 \
      --write-out '%{errormsg}' --output "$partial" "$CMAKE_URL")" || rc=$?
    if [ "$rc" -ne 0 ]; then
      rm -f "$partial"
      CMAKE_ERROR="could not download cmake: ${reason:-curl exited with $rc}"
      return 1
    fi
    if ! cmake_package_checks_out "$partial"; then
      CMAKE_ERROR="the cmake download is not the pinned package: $(stat -f%z "$partial") bytes with another sha256, where it is $CMAKE_BYTES"
      rm -f "$partial"
      return 1
    fi
    mv "$partial" "$archive" || { rm -f "$partial"; CMAKE_ERROR="could not move the cmake package into $cache"; return 1; }
  fi
  tar -xzf "$archive" -C "$work" || { CMAKE_ERROR="could not extract $archive"; return 1; }
  # The package holds a single folder, and the program sits in its CMake.app.
  local found=("$work"/*/CMake.app/Contents/bin/cmake)
  if [ "${#found[@]}" -ne 1 ] || [ ! -x "${found[0]}" ]; then
    CMAKE_ERROR="the cmake package has no CMake.app/Contents/bin/cmake in a single folder"
    return 1
  fi
  CMAKE_BIN="${found[0]}"
}
