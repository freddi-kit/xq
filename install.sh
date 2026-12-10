#!/bin/zsh
# Builds xq and xq-menu from this checkout in release mode and installs them. Most people install with Homebrew
# instead (brew install freddi-kit/xq/xq); this is for building from source.
#
#   ./install.sh            install into ~/.local/bin (or $PREFIX/bin)
#   ./install.sh --login    also start the menu bar app at login (a LaunchAgent)
#
# The binaries are copied, so they keep working if this checkout moves.
# The policies that come with xq go to $PREFIX/share/xq/policies. Your settings live in ~/.xq (written with
# defaults if missing); the queue's state lives in ~/Library/Application Support/xq/.
set -eu
cd "$(dirname "$0")"

LOGIN=0
for a in "$@"; do
  case "$a" in
    --login) LOGIN=1 ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

BIN_DIR="${PREFIX:-$HOME/.local}/bin"
LABEL="io.github.freddi-kit.xq-menu"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"

SHARE_DIR="${PREFIX:-$HOME/.local}/share/xq"

# Two copies would fight over the menu bar and the PATH: use one or the other
# (homebrew-core has an unrelated formula named xq, so look for this xq's xq-menu, not the formula name)
if command -v brew > /dev/null 2>&1 && [[ -e "$(brew --prefix)/opt/xq/bin/xq-menu" ]]; then
  echo "xq is installed with Homebrew. Update it with: brew upgrade freddi-kit/xq/xq" >&2
  echo "To build from source instead, remove it first: brew services stop freddi-kit/xq/xq; brew uninstall freddi-kit/xq/xq" >&2
  exit 1
fi

# Never write over a link that Homebrew made (PREFIX=/opt/homebrew with another formula's xq, for example), nor
# through one: removing $SHARE_DIR/policies below would delete inside the keg it points to
for f in "$BIN_DIR/xq" "$BIN_DIR/xq-menu" "$SHARE_DIR" "$SHARE_DIR/policies"; do
  if [[ -L "$f" && "$(readlink "$f")" == *"/Cellar/"* ]]; then
    echo "$f belongs to a Homebrew formula ($(readlink "$f")). Use another PREFIX." >&2
    exit 1
  fi
done

nice swift build -c release --product xq
nice swift build -c release --product xq-menu
BUILT="$(swift build -c release --show-bin-path)"
mkdir -p "$BIN_DIR"
# Copy under another name, then swap, so running xq processes are not broken (overwriting in place crashes them)
for b in xq xq-menu; do
  cp "$BUILT/$b" "$BIN_DIR/.$b.new"
  mv -f "$BIN_DIR/.$b.new" "$BIN_DIR/$b"
done
# The policies that come with xq (replaced as a whole; your own go in ~/.xq/policies or a project's .xq/policies)
mkdir -p "$SHARE_DIR"
rm -rf "$SHARE_DIR/policies.new"
cp -R policies "$SHARE_DIR/policies.new"
rm -rf "$SHARE_DIR/policies"
mv "$SHARE_DIR/policies.new" "$SHARE_DIR/policies"
"$BIN_DIR/xq" config > /dev/null
echo "Installed: $BIN_DIR/xq, $BIN_DIR/xq-menu, $SHARE_DIR/policies"

if (( LOGIN )); then
  mkdir -p "$(dirname "$AGENT")"
  cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN_DIR/xq-menu</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
</dict>
</plist>
PLIST
  launchctl bootout "gui/$(id -u)/$LABEL" > /dev/null 2>&1 || true
  # bootout returns before the old job is gone, and bootstrap fails with error 5 until it is: wait, then retry
  for _ in {1..20}; do
    launchctl print "gui/$(id -u)/$LABEL" > /dev/null 2>&1 || break
    sleep 0.25
  done
  for try in {1..5}; do
    launchctl bootstrap "gui/$(id -u)" "$AGENT" 2> /dev/null && break
    if (( try == 5 )); then
      echo "Could not load $AGENT. Try: launchctl bootstrap gui/$(id -u) $AGENT" >&2
      exit 1
    fi
    sleep 1
  done
  echo "The menu bar app starts at login ($AGENT)"
fi

# If the menu bar app runs as a LaunchAgent that starts this copy, restart it with the new binary
# (a LaunchAgent written by an install with another PREFIX is left alone)
if launchctl print "gui/$(id -u)/$LABEL" > /dev/null 2>&1 && grep -qF "<string>$BIN_DIR/xq-menu</string>" "$AGENT" 2> /dev/null; then
  launchctl kickstart -k "gui/$(id -u)/$LABEL"
  echo "Restarted the menu bar app"
else
  echo "Start the menu bar app with: open -g $BIN_DIR/xq-menu   (or ./install.sh --login to start it at login)"
fi
