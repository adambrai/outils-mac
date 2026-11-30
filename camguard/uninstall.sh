#!/bin/bash
set -u
sudo launchctl bootout system/local.camguardd 2>/dev/null
sudo rm -f /Library/LaunchDaemons/local.camguardd.plist /usr/local/libexec/camguardd /usr/local/libexec/camguard-ctl /usr/local/libexec/camguard-kill /etc/sudoers.d/camguard
sudo rm -rf "/Library/Application Support/CamGuard"
launchctl bootout "gui/$(id -u)/local.camguard" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/local.camguard.plist"
pkill -x CamGuard 2>/dev/null
rm -rf /Applications/CamGuard.app "$HOME/Desktop/CamGuard"
echo "✓ CamGuard désinstallé."
