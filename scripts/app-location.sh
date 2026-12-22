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
#   installed in     this user writes in its folder and in it  answer
#   /Applications    yes                                        /Applications, a second copy named
#   /Applications    no                                         stop
#   ~/Applications   yes                                        ~/Applications
#   ~/Applications   no                                         stop
#   nowhere                                                     /Applications when writable, else
#                                                               ~/Applications, made if missing
#
# With a copy in each, the one in /Applications is the installed one.
#
# An app is replaced by renaming it inside its folder, which needs write
# permission on the folder, and on macOS 15 on the app too: renaming an app
# this user cannot write in failed there with "Permission denied", and worked
# on macOS 26 (2026-12-22). It stops on both: such an app belongs to another
# account of the Mac, or to root after a `sudo bash scripts/install.sh`, and
# each account signs the app with its own certificate, so replacing it would
# take Accessibility away from the account it belongs to.
#
# Sets APP_PATH, APP_FOLDER, APP_INSTALLED (yes or no) and APP_OTHER_COPY.
# Returns 1 when the installed app is one this user cannot replace, with
# APP_ERROR worded for the person and every way out in it.
locate_app() {
  local user="$HOME/Applications" reason="" owner="" place
  APP_ERROR=""
  find_installed_app
  if [ -z "$APP_PATH" ]; then
    APP_INSTALLED=no
    if [ -w "$SYSTEM_APPLICATIONS" ]; then
      APP_FOLDER="$SYSTEM_APPLICATIONS"
    else
      APP_FOLDER="$user"
    fi
    APP_PATH="$APP_FOLDER/$APP_BUNDLE"
    return 0
  fi
  APP_INSTALLED=yes
  APP_FOLDER="$(dirname "$APP_PATH")"
  owner="$(stat -f%Su "$APP_PATH")"
  if [ ! -w "$APP_FOLDER" ]; then
    reason="this user cannot write in $APP_FOLDER"
  elif [ ! -w "$APP_PATH" ]; then
    reason="this user cannot write in it, and it belongs to $owner"
  else
    return 0
  fi
  # Where install.sh would install once the app is removed: the second copy
  # is found then, and with no copy the folder follows the writing in
  # /Applications.
  if [ -n "$APP_OTHER_COPY" ] || [ ! -w "$SYSTEM_APPLICATIONS" ]; then
    place="$user, which needs no administrator"
  else
    place="$SYSTEM_APPLICATIONS"
  fi
  APP_ERROR="NeverType is installed at $APP_PATH, and this user cannot replace it: $reason.
      Nothing was changed: the app that was installed, running or not, is as it was."
  if [ -n "$APP_OTHER_COPY" ]; then
    APP_ERROR="$APP_ERROR
      A second copy is at $APP_OTHER_COPY; it stays untouched while the one in
      $SYSTEM_APPLICATIONS exists, because that is the one the scripts update."
  fi
  APP_ERROR="$APP_ERROR
      What can be done:
        - Use the version that is there: this user needs only the model, and
          bash scripts/fetch-model.sh gets it."
  if [ "$owner" != "$(id -un)" ]; then
    APP_ERROR="$APP_ERROR
        - Update it from the account it belongs to, $owner."
  fi
  APP_ERROR="$APP_ERROR
        - Install a new one: someone who administers this Mac removes $APP_PATH; then
          bash scripts/install.sh installs into $place. macOS may ask for
          Accessibility again."
  return 1
}
