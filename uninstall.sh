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

# Only what install.sh put there: the two binaries, and the policies folder it replaces as a whole. Homebrew's links
# (PREFIX=/opt/homebrew) belong to brew, which removes them itself
homebrews() { [[ -L "$1" && "$(readlink "$1")" == *"/Cellar/"* ]]; }
for f in "$BIN_DIR/xq" "$BIN_DIR/xq-menu"; do
  if homebrews "$f"; then
    echo "Kept $f (Homebrew's)"
  elif [[ -e "$f" || -L "$f" ]]; then
    rm -f "$f"
    echo "Removed $f"
  fi
done
if homebrews "$SHARE_DIR" || homebrews "$SHARE_DIR/policies"; then
  echo "Kept $SHARE_DIR (Homebrew's)"
elif [[ -e "$SHARE_DIR/policies" || -L "$SHARE_DIR/policies" ]]; then
  rm -rf "$SHARE_DIR/policies"
  echo "Removed $SHARE_DIR/policies"
fi
# The folder itself only if nothing else is left in it
if [[ -d "$SHARE_DIR" && ! -L "$SHARE_DIR" ]] && rmdir "$SHARE_DIR" 2> /dev/null; then
  echo "Removed $SHARE_DIR"
elif [[ -d "$SHARE_DIR" && ! -L "$SHARE_DIR" ]]; then
  echo "Kept $SHARE_DIR (it holds other files)"
fi
echo "Kept $HOME/.xq and $HOME/Library/Application Support/xq"
if command -v brew > /dev/null 2>&1 && [[ -e "$(brew --prefix)/opt/xq/bin/xq-menu" ]]; then
  echo "xq installed with Homebrew is still there. Remove it with: brew services stop freddi-kit/xq/xq; brew uninstall freddi-kit/xq/xq"
fi
