#!/bin/zsh
# Compile Vibreur, l'installe dans /Applications et le lance à chaque ouverture de session.
set -e
cd "$(dirname "$0")"
./build.sh
pkill -x Vibreur 2>/dev/null || true
launchctl bootout "gui/$(id -u)/local.vibreur" 2>/dev/null || true
rm -rf /Applications/Vibreur.app && cp -R Vibreur.app /Applications/
PL="$HOME/Library/LaunchAgents/local.vibreur.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PL" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.vibreur</string>
  <key>ProgramArguments</key><array><string>/Applications/Vibreur.app/Contents/MacOS/Vibreur</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$PL"
echo "✓ Vibreur installé. Donne-lui l'Accès complet au disque (Réglages → Confidentialité et sécurité),"
echo "  puis relance-le : launchctl kickstart -k gui/$(id -u)/local.vibreur"
