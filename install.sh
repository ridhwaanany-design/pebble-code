#!/bin/bash
# Installs Pebble Code and, if it isn't there yet, the Pebble SDK.
#
#   curl -fsSL https://raw.githubusercontent.com/ridhwaanany-design/pebble-code/main/install.sh | bash
#
# The app goes in /Applications (or ~/Applications if that isn't writable).
# The SDK uses Homebrew for node, libpng and uv, then uv for the pebble tool.

set -euo pipefail

REPO="ridhwaanany-design/pebble-code"
ZIP_URL="https://github.com/$REPO/releases/latest/download/PebbleCode.zip"
APP_NAME="Pebble Code.app"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
note() { printf '  %s\n' "$*"; }
fail() { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || fail "Pebble Code is a Mac app."
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 15 ] || fail "Pebble Code needs macOS 15 or later (you have $(sw_vers -productVersion))."

# Prompts (Homebrew's password, the SDK's questions) read from the terminal, not from this pipe.
tty_in=/dev/null
if [ -r /dev/tty ]; then tty_in=/dev/tty; fi

# 1. The app
bold "Installing Pebble Code"
dest="/Applications"
if [ ! -w "$dest" ]; then dest="$HOME/Applications"; mkdir -p "$dest"; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fL --progress-bar "$ZIP_URL" -o "$tmp/PebbleCode.zip" || fail "Couldn't download the app from GitHub."
ditto -x -k "$tmp/PebbleCode.zip" "$tmp/app"
[ -d "$tmp/app/$APP_NAME" ] || fail "The download didn't contain $APP_NAME."
osascript -e 'quit app "Pebble Code"' >/dev/null 2>&1 || true
rm -rf "$dest/$APP_NAME"
ditto "$tmp/app/$APP_NAME" "$dest/$APP_NAME"
xattr -dr com.apple.quarantine "$dest/$APP_NAME" 2>/dev/null || true
note "Installed in $dest"

# 2. The Pebble SDK
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
if command -v pebble >/dev/null 2>&1 && pebble sdk list 2>/dev/null | grep -q '(active)'; then
  bold "Pebble SDK already installed"
else
  bold "Installing the Pebble SDK"
  if ! command -v brew >/dev/null 2>&1; then
    note "Homebrew is needed for the SDK and isn't installed."
    note "Install it from https://brew.sh, then run this command again."
    note "Pebble Code itself is installed and will open now."
    open "$dest/$APP_NAME"
    exit 0
  fi
  brew install node libpng uv
  command -v pebble >/dev/null 2>&1 || uv tool install pebble-tool --python 3.13
  pebble sdk install latest < "$tty_in"
fi

bold "Done. Opening Pebble Code."
open "$dest/$APP_NAME"
