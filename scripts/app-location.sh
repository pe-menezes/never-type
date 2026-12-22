#!/bin/bash
# Says where NeverType lives: /Applications or ~/Applications. The one answer
# install.sh, verify-install.sh and update.sh read.
#
# Two folders because a Mac without an administrator, like a company one, does
# not let the person write in /Applications (root:admin, mode 775). The signed
# app opens from ~/Applications, its signature checks out there and the model
# loads on Metal with /Applications read-only, on macos-15 and macos-26
# (measured 2026-12-22 with `sudo chmod g-w /Applications`).
#
# The app never changes folders on its own: Accessibility belongs to the app in
# that place, and moving it makes macOS ask again. And no script deletes the
# second copy: it says where it is, and the person decides.
#
# Functions only, sourced like pinned-cmake.sh: deciding touches nothing on disk,
# so a test runs every row with a temporary folder. The caller owns the strict
# mode, the messages and creating the folder.

SYSTEM_APPLICATIONS="/Applications"
APP_BUNDLE="NeverType.app"

# find_installed_app
# Where the app is, without asking whether it can be replaced. Sets APP_PATH to
# the copy in /Applications if there is one, else to the one in ~/Applications,
# else to empty; APP_OTHER_COPY to the second copy, when both exist.
#
# /Applications first because it is where install.sh puts it whenever the folder
# accepts writing, so with two copies it is the one the scripts keep up to date.
find_installed_app() {
  local system="$SYSTEM_APPLICATIONS/$APP_BUNDLE" user="$HOME/Applications/$APP_BUNDLE"
  APP_PATH=""
  APP_OTHER_COPY=""
  if [ -d "$system" ]; then
    APP_PATH="$system"
    if [ -d "$user" ]; then
      APP_OTHER_COPY="$user"
    fi
  elif [ -d "$user" ]; then
    APP_PATH="$user"
  fi
  return 0
}

# locate_app
# Where install.sh and update.sh put the app, from the table:
#
#   in /Applications  in ~/Applications  /Applications writable  answer
#   yes               no                 yes                     /Applications
#   yes               no                 no                      stop
#   no                yes                either                  ~/Applications
#   yes               yes                yes                     /Applications, second copy named
#   yes               yes                no                      stop
#   no                no                 yes                     /Applications
#   no                no                 no                      ~/Applications, made if missing
#
# Sets APP_PATH, APP_FOLDER, APP_INSTALLED (yes or no) and APP_OTHER_COPY.
# Returns 1 when the installed app is one this user cannot replace, with
# APP_ERROR worded for the person and both ways out in it.
locate_app() {
  local user="$HOME/Applications"
  APP_ERROR=""
  find_installed_app
  if [ -n "$APP_PATH" ]; then
    APP_INSTALLED=yes
    APP_FOLDER="$(dirname "$APP_PATH")"
  else
    APP_INSTALLED=no
    if [ -w "$SYSTEM_APPLICATIONS" ]; then
      APP_FOLDER="$SYSTEM_APPLICATIONS"
    else
      APP_FOLDER="$user"
    fi
    APP_PATH="$APP_FOLDER/$APP_BUNDLE"
  fi
  if [ "$APP_FOLDER" = "$SYSTEM_APPLICATIONS" ] && [ "$APP_INSTALLED" = yes ] \
      && [ ! -w "$SYSTEM_APPLICATIONS" ]; then
    APP_ERROR="NeverType is installed at $APP_PATH, and this user cannot write in $SYSTEM_APPLICATIONS, so it cannot be replaced.
      Nothing was changed: the app that was installed, running or not, is as it was."
    if [ -n "$APP_OTHER_COPY" ]; then
      APP_ERROR="$APP_ERROR
      A second copy is at $APP_OTHER_COPY; it stays untouched while the one in
      $SYSTEM_APPLICATIONS exists, because that is the one the scripts update."
    fi
    APP_ERROR="$APP_ERROR
      Two ways out:
        1. Someone who administers this Mac updates it there.
        2. Someone who administers this Mac can remove $APP_PATH; then
           bash scripts/install.sh installs into $user, which needs no administrator.
           macOS asks for Accessibility again, for the app in its new place."
    return 1
  fi
  return 0
}
