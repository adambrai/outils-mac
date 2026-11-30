#!/bin/bash
# Désinstalle Vibreur et CamGuard (ce qui est installé).
#
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/adambrai/outils-mac/main/uninstall.sh)"
set -u

if [ -d /Applications/Vibreur.app ] || [ -f "$HOME/Library/LaunchAgents/local.vibreur.plist" ]; then
  launchctl bootout "gui/$(id -u)/local.vibreur" 2>/dev/null
  rm -f "$HOME/Library/LaunchAgents/local.vibreur.plist" "$HOME/Library/Logs/Vibreur.log"
  pkill -x Vibreur 2>/dev/null
  rm -rf /Applications/Vibreur.app
  tccutil reset SystemPolicyAllFiles local.vibreur >/dev/null 2>&1
  echo "✓ Vibreur désinstallé."
fi

if [ -d /Applications/CamGuard.app ] || [ -f /Library/LaunchDaemons/local.camguardd.plist ]; then
  echo "→ CamGuard : mot de passe admin demandé"
  sudo launchctl bootout system/local.camguardd 2>/dev/null
  sudo rm -f /Library/LaunchDaemons/local.camguardd.plist /usr/local/libexec/camguardd /usr/local/libexec/camguard-ctl \
             /usr/local/libexec/camguard-kill /etc/sudoers.d/camguard /var/log/camguardd.log
  sudo rm -rf "/Library/Application Support/CamGuard"
  launchctl bootout "gui/$(id -u)/local.camguard" 2>/dev/null
  rm -f "$HOME/Library/LaunchAgents/local.camguard.plist"
  pkill -x CamGuard 2>/dev/null
  rm -rf /Applications/CamGuard.app "$HOME/Desktop/CamGuard"
  echo "✓ CamGuard désinstallé. La caméra remarche normalement."
fi

echo "Terminé."
