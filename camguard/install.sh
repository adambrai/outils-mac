#!/bin/bash
# Installe CamGuard : service root lancé au démarrage du Mac + icône de contrôle dans la barre de menu.
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" -eq 0 ] && { echo "Lance ce script SANS sudo (il le demandera)."; exit 1; }
ME="$(id -un)"

echo "→ Compilation"
mkdir -p build/CamGuard.app/Contents/MacOS
cp Info.plist build/CamGuard.app/Contents/
swiftc -O -o build/camguardd daemon/main.swift CMIO.swift -framework CoreMediaIO
swiftc -O -o build/CamGuard.app/Contents/MacOS/CamGuard app/main.swift CMIO.swift -framework AppKit -framework CoreMediaIO
codesign -s - --force build/camguardd >/dev/null 2>&1
codesign -s - --force build/CamGuard.app >/dev/null 2>&1

echo "→ Service root (mot de passe admin demandé)"
sudo launchctl bootout system/local.camguardd 2>/dev/null || true
sudo install -d -o root -g wheel -m 755 /usr/local/libexec
sudo install -o root -g wheel -m 755 build/camguardd /usr/local/libexec/camguardd
sudo install -o root -g wheel -m 755 camguard-ctl /usr/local/libexec/camguard-ctl
sudo rm -f /usr/local/libexec/camguard-kill

# Sans mot de passe : uniquement BLOQUER. Autoriser exige toujours le mot de passe admin.
TMP="$(mktemp)"
echo "$ME ALL=(root) NOPASSWD: /usr/local/libexec/camguard-ctl block" > "$TMP"
sudo visudo -cf "$TMP" >/dev/null
sudo install -o root -g wheel -m 440 "$TMP" /etc/sudoers.d/camguard
rm -f "$TMP"

TMP="$(mktemp)"
cat > "$TMP" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.camguardd</string>
  <key>ProgramArguments</key><array><string>/usr/local/libexec/camguardd</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/var/log/camguardd.log</string>
  <key>StandardErrorPath</key><string>/var/log/camguardd.log</string>
</dict></plist>
PLIST
sudo install -o root -g wheel -m 644 "$TMP" /Library/LaunchDaemons/local.camguardd.plist
rm -f "$TMP"
sudo launchctl bootstrap system /Library/LaunchDaemons/local.camguardd.plist

echo "→ Icône dans /Applications"
launchctl bootout "gui/$(id -u)/local.camguard" 2>/dev/null || true
pkill -x CamGuard 2>/dev/null || true
rm -rf /Applications/CamGuard.app
cp -R build/CamGuard.app /Applications/
PL="$HOME/Library/LaunchAgents/local.camguard.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PL" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.camguard</string>
  <key>ProgramArguments</key><array><string>/Applications/CamGuard.app/Contents/MacOS/CamGuard</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$PL"

echo "→ Icône sur le Bureau"
rm -f "$HOME/Desktop/CamGuard"
osascript -e 'tell application "Finder" to make alias file to POSIX file "/Applications/CamGuard.app" at (path to desktop folder)' -e 'tell application "Finder" to set name of result to "CamGuard"' >/dev/null 2>&1 || ln -sf /Applications/CamGuard.app "$HOME/Desktop/CamGuard"

sleep 1
echo "✓ CamGuard installé. Caméra bloquée dès le démarrage du Mac."
sudo tail -n 1 /var/log/camguardd.log
