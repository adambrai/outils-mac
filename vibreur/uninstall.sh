#!/bin/zsh
launchctl bootout "gui/$(id -u)/local.vibreur" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/local.vibreur.plist"
pkill -x Vibreur 2>/dev/null
rm -rf /Applications/Vibreur.app
echo "✓ Vibreur désinstallé."
