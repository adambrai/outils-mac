#!/bin/bash
# Désinstalle CamGuard (toutes versions) et remet les pilotes caméra de macOS en service.
# Lance-le SANS sudo : il demande le mot de passe admin.
set -u
[ "$(id -u)" -ne 0 ] || { echo "Lance ce script SANS sudo (il le demandera)."; exit 1; }
ME_UID="$(id -u)"
STATE_DIR="/Library/Application Support/CamGuard"

echo "→ Mot de passe admin"
sudo -v || exit 1

# 1. Arrêter le service avant de rendre les pilotes, sinon il les recouperait.
sudo launchctl bootout system/local.camguardd 2>/dev/null
sudo pkill -9 -x camguardd 2>/dev/null

# 2. Rendre les pilotes caméra que CamGuard a pu désactiver, pour tous les comptes.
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
    if [ "$u" = "$ME_UID" ]; then
      sudo launchctl print "gui/$u/$l" >/dev/null 2>&1 || sudo launchctl bootstrap "gui/$u" "$p" 2>/dev/null
    fi
  done
done

# 3. Retirer les fichiers (version actuelle et anciennes).
sudo rm -f /Library/LaunchDaemons/local.camguardd.plist /Library/LaunchAgents/local.camguard.plist \
           /Library/PrivilegedHelperTools/camguardd /Library/PrivilegedHelperTools/camguard-ctl \
           /usr/local/libexec/camguardd /usr/local/libexec/camguard-ctl /usr/local/libexec/camguard-kill \
           /private/etc/sudoers.d/camguard /private/etc/newsyslog.d/camguard.conf
sudo rm -f /private/var/log/camguardd.log /private/var/log/camguardd.log.*
sudo rm -rf "$STATE_DIR"
launchctl bootout "gui/$ME_UID/local.camguard" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/local.camguard.plist"
pkill -x CamGuard 2>/dev/null
[ -d /Applications/CamGuard.app ] && sudo rm -rf /Applications/CamGuard.app
# Le raccourci du Bureau seulement : jamais un vrai dossier ou fichier qui porterait ce nom.
DESK="$HOME/Desktop/CamGuard"
if [ -L "$DESK" ] || { [ -f "$DESK" ] && file -b "$DESK" | grep -qi alias; }; then rm -f "$DESK"; fi
sudo -k

echo "✓ CamGuard désinstallé. La caméra remarche (si elle ne revient pas tout de suite, redémarre le Mac)."
