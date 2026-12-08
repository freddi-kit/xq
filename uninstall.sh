#!/bin/zsh
# Removes xq, xq-menu and the login item installed by ./install.sh (with the same PREFIX, if you gave one).
# Your settings (~/.xq) and the queue's state (~/Library/Application Support/xq/) are kept; delete them yourself if you like.
set -eu
BIN_DIR="${PREFIX:-$HOME/.local}/bin"
SHARE_DIR="${PREFIX:-$HOME/.local}/share/xq"
LABEL="io.github.freddi-kit.xq-menu"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"

# The login item, only if it starts this copy of xq-menu (another PREFIX may own it)
if [[ -f "$AGENT" ]] && grep -qF "<string>$BIN_DIR/xq-menu</string>" "$AGENT"; then
  launchctl bootout "gui/$(id -u)/$LABEL" > /dev/null 2>&1 || true
  rm -f "$AGENT"
  echo "Removed $AGENT"
fi
# This copy of the menu bar app, if it runs without the login item
pkill -xf "$BIN_DIR/xq-menu" > /dev/null 2>&1 || true

for f in "$BIN_DIR/xq" "$BIN_DIR/xq-menu" "$SHARE_DIR"; do
  if [[ -e "$f" ]]; then rm -rf "$f"; echo "Removed $f"; fi
done
echo "Kept $HOME/.xq and $HOME/Library/Application Support/xq"
