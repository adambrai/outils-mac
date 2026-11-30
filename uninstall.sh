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

if [ -d "/Library/Application Support/CamGuard" ] || [ -f /Library/LaunchDaemons/local.camguardd.plist ] || [ -d /Applications/CamGuard.app ]; then
  echo "→ CamGuard : mot de passe admin demandé"
  sudo -v || exit 1
  # Arrêter le service, puis rendre les pilotes caméra qu'il a pu désactiver (tous les comptes).
  sudo launchctl bootout system/local.camguardd 2>/dev/null
  sudo pkill -9 -x camguardd 2>/dev/null
  for l in com.apple.appleh13camerad com.apple.appleh16camerad com.apple.cameracaptured com.apple.cameraispd \
           com.apple.cmio.VDCAssistant com.apple.cmio.uvcassistantextension com.apple.cmio.videodriverkithostextension; do
    p="/System/Library/LaunchDaemons/$l.plist"
    [ -f "$p" ] || continue
    sudo launchctl enable "system/$l" 2>/dev/null
    sudo launchctl print "system/$l" >/dev/null 2>&1 || sudo launchctl bootstrap system "$p" 2>/dev/null
  done
  for u in $(dscl . -list /Users UniqueID | awk '$2 >= 500 {print $2}'); do
    for l in com.apple.cmio.ContinuityCaptureAgent com.apple.cmio.LaunchCMIOUserExtensionsAgent; do
      p="/System/Library/LaunchAgents/$l.plist"
      [ -f "$p" ] || continue
      sudo launchctl enable "gui/$u/$l" 2>/dev/null
      if [ "$u" = "$(id -u)" ]; then
        sudo launchctl print "gui/$u/$l" >/dev/null 2>&1 || sudo launchctl bootstrap "gui/$u" "$p" 2>/dev/null
      fi
    done
  done
  sudo rm -f /Library/LaunchDaemons/local.camguardd.plist /Library/LaunchAgents/local.camguard.plist \
             /Library/PrivilegedHelperTools/camguardd /Library/PrivilegedHelperTools/camguard-ctl \
             /usr/local/libexec/camguardd /usr/local/libexec/camguard-ctl /usr/local/libexec/camguard-kill \
             /private/etc/sudoers.d/camguard /private/etc/newsyslog.d/camguard.conf \
             /private/var/log/camguardd.log /private/var/log/camguardd.log.*
  sudo rm -rf "/Library/Application Support/CamGuard"
  launchctl bootout "gui/$(id -u)/local.camguard" 2>/dev/null
  rm -f "$HOME/Library/LaunchAgents/local.camguard.plist"
  pkill -x CamGuard 2>/dev/null
  [ -d /Applications/CamGuard.app ] && sudo rm -rf /Applications/CamGuard.app
  # Le raccourci du Bureau seulement, jamais un vrai dossier ou fichier qui porterait ce nom.
  DESK="$HOME/Desktop/CamGuard"
  if [ -L "$DESK" ] || { [ -f "$DESK" ] && file -b "$DESK" | grep -qi alias; }; then rm -f "$DESK"; fi
  sudo -k
  echo "✓ CamGuard désinstallé. La caméra remarche (sinon, redémarre le Mac)."
fi

echo "Terminé."
