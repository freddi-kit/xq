#!/bin/zsh
# Removes xq, xq-menu and the login item installed by ./install.sh (with the same PREFIX, if you gave one).
# For xq installed with Homebrew, use brew services stop freddi-kit/xq/xq and brew uninstall freddi-kit/xq/xq instead.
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
  # Homebrew's links (PREFIX=/opt/homebrew) belong to brew: brew uninstall removes them
  if [[ -L "$f" && "$(readlink "$f")" == *"/Cellar/"* ]]; then
    echo "Kept $f (Homebrew's)"
  elif [[ -e "$f" || -L "$f" ]]; then
    rm -rf "$f"
    echo "Removed $f"
  fi
done
echo "Kept $HOME/.xq and $HOME/Library/Application Support/xq"
if command -v brew > /dev/null 2>&1 && [[ -e "$(brew --prefix)/opt/xq/bin/xq-menu" ]]; then
  echo "xq installed with Homebrew is still there. Remove it with: brew services stop freddi-kit/xq/xq; brew uninstall freddi-kit/xq/xq"
fi
