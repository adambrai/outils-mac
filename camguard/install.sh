#!/bin/bash
# Installe ou met à jour CamGuard :
#  - service root camguardd, lancé au démarrage du Mac avant toute session ;
#  - icône de contrôle dans la barre des menus, pour tous les comptes du Mac.
# Lance-le SANS sudo : il demande le mot de passe admin une fois.
#
# Tout ce qui tournera en root est d'abord copié dans un dossier que seul root peut modifier,
# compilé et vérifié là, puis installé. Les anciens fichiers ne sont remplacés qu'à la fin,
# et la protection n'est jamais arrêtée avant que la nouvelle version soit prête.
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" -ne 0 ] || { echo "Lance ce script SANS sudo (il le demandera)."; exit 1; }
ME_UID="$(id -u)"

# Lancé depuis un dossier que ton compte peut modifier, ce script ne peut pas savoir si un programme
# l'a modifié avant toi : la commande d'installation en ligne, elle, vérifie chaque fichier.
if [ "$(stat -f %u .)" != 0 ]; then
  echo "ℹ︎ Installation depuis un dossier modifiable par ton compte : fais-le seulement sur un Mac sain."
fi

HELPERS=/Library/PrivilegedHelperTools
STATE_DIR="/Library/Application Support/CamGuard"
APP="$STATE_DIR/CamGuard.app"
DAEMON_PLIST=/Library/LaunchDaemons/local.camguardd.plist
AGENT_PLIST=/Library/LaunchAgents/local.camguard.plist
LOG=/private/var/log/camguardd.log

for f in daemon/main.swift app/main.swift CMIO.swift Info.plist camguard-ctl; do
  [ -f "$f" ] || { echo "✗ Fichier manquant : $f"; exit 1; }
done
xcrun --find swiftc >/dev/null 2>&1 || { echo "✗ Installe d'abord les outils de développement : xcode-select --install"; exit 1; }

# Les dossiers qui reçoivent du code ou de la config root ne doivent être modifiables que par root.
check_dir() {
  local d="$1"
  while [ "$d" != "/" ]; do
    if [ -e "$d" ] || [ -L "$d" ]; then
      [ ! -L "$d" ] || { echo "✗ $d est un lien symbolique : installation annulée."; exit 1; }
      local o m
      o="$(stat -f %u "$d")"; m="$(stat -f %Lp "$d")"
      if [ "$o" != 0 ] || [ $(( 0$m & 022 )) -ne 0 ]; then
        echo "✗ $d n'appartient pas à root ou est modifiable par d'autres (propriétaire $o, droits $m) : installation annulée."
        exit 1
      fi
    fi
    d="$(dirname "$d")"
  done
}
for d in "$HELPERS" "$STATE_DIR" /Library/LaunchDaemons /Library/LaunchAgents /private/etc/sudoers.d /private/etc/newsyslog.d /private/var/log; do
  check_dir "$d"
done

echo "→ Mot de passe admin (une seule fois)"
sudo -v

STAGE="$(sudo mktemp -d /private/var/tmp/camguard.XXXXXX)"
sudo chmod 700 "$STAGE"
cleanup() { sudo rm -rf "$STAGE"; [ -n "${CAMGUARD_KEEP_SUDO:-}" ] || sudo -k; }
trap cleanup EXIT
# Si une étape échoue après l'arrêt de l'ancien service, on le relance quoi qu'il arrive.
restore() { sudo launchctl bootstrap system "$DAEMON_PLIST" 2>/dev/null || true; }

echo "→ Copie des sources dans un dossier root"
sudo mkdir -p "$STAGE/src/daemon" "$STAGE/src/app" "$STAGE/tmp" "$STAGE/out/CamGuard.app/Contents/MacOS"
sudo cp daemon/main.swift "$STAGE/src/daemon/"
sudo cp app/main.swift "$STAGE/src/app/"
sudo cp CMIO.swift Info.plist camguard-ctl "$STAGE/src/"

echo "→ Compilation (en root, environnement vide)"
build() {
  sudo env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME=/var/root TMPDIR="$STAGE/tmp/" \
    xcrun swiftc -O -module-cache-path "$STAGE/mc" "$@"
}
build -o "$STAGE/out/camguardd" "$STAGE/src/daemon/main.swift" "$STAGE/src/CMIO.swift" -framework CoreMediaIO
build -o "$STAGE/out/CamGuard.app/Contents/MacOS/CamGuard" "$STAGE/src/app/main.swift" "$STAGE/src/CMIO.swift" -framework AppKit -framework CoreMediaIO
sudo cp "$STAGE/src/Info.plist" "$STAGE/out/CamGuard.app/Contents/"
# Hardened runtime : seules des bibliothèques signées par Apple peuvent être chargées dans ces programmes.
sudo codesign -s - -f -o runtime "$STAGE/out/camguardd" >/dev/null 2>&1
sudo codesign -s - -f -o runtime "$STAGE/out/CamGuard.app" >/dev/null 2>&1
sudo "$STAGE/out/camguardd" --probe | grep -q '^#[0-9]' || { echo "✗ Le service compilé ne répond pas : installation annulée."; exit 1; }

echo "→ Préparation de la configuration"
sudo tee "$STAGE/daemon.plist" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.camguardd</string>
  <key>ProgramArguments</key><array><string>$HELPERS/camguardd</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict></plist>
PLIST
sudo tee "$STAGE/agent.plist" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.camguard</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/CamGuard</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
sudo plutil -lint "$STAGE/daemon.plist" "$STAGE/agent.plist" >/dev/null
# Journal : lisible par root seulement, archivé à 1 Mo (5 archives).
printf '%s\troot:wheel\t600\t5\t1024\t*\tJ\n' "$LOG" | sudo tee "$STAGE/newsyslog.conf" >/dev/null

echo "→ Installation"
sudo install -d -o root -g wheel -m 755 "$HELPERS" "$STATE_DIR"
sudo install -o root -g wheel -m 755 "$STAGE/out/camguardd" "$HELPERS/camguardd.new"
sudo mv -f "$HELPERS/camguardd.new" "$HELPERS/camguardd"
sudo install -o root -g wheel -m 755 "$STAGE/src/camguard-ctl" "$HELPERS/camguard-ctl.new"
sudo mv -f "$HELPERS/camguard-ctl.new" "$HELPERS/camguard-ctl"
sudo rm -rf "$APP.new"
sudo ditto "$STAGE/out/CamGuard.app" "$APP.new"
sudo chown -R root:wheel "$APP.new"
sudo rm -rf "$APP"
sudo mv "$APP.new" "$APP"
# Plus de règle sudo : bloquer passe par la boîte de dépôt du service, autoriser par le mot de passe.
sudo rm -f /private/etc/sudoers.d/camguard
sudo install -d -o root -g wheel -m 1733 "$STATE_DIR/requests"
sudo install -o root -g wheel -m 644 "$STAGE/newsyslog.conf" /private/etc/newsyslog.d/camguard.conf
sudo install -o root -g wheel -m 644 "$STAGE/agent.plist" "$AGENT_PLIST"
sudo touch "$LOG"
sudo chown root:wheel "$LOG"
sudo chmod 600 "$LOG"

echo "→ Bascule du service (l'ancien tourne jusqu'ici)"
trap 'restore; cleanup' EXIT
sudo install -o root -g wheel -m 644 "$STAGE/daemon.plist" "$DAEMON_PLIST"
sudo launchctl bootout system/local.camguardd 2>/dev/null || true
sudo launchctl bootstrap system "$DAEMON_PLIST"
trap cleanup EXIT

echo "→ Nettoyage de l'ancienne version"
sudo rm -f /usr/local/libexec/camguardd /usr/local/libexec/camguard-ctl /usr/local/libexec/camguard-kill
launchctl bootout "gui/$ME_UID/local.camguard" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/local.camguard.plist"
pkill -x CamGuard 2>/dev/null || true
[ -d /Applications/CamGuard.app ] && sudo rm -rf /Applications/CamGuard.app

echo "→ Icône dans la barre des menus"
launchctl bootstrap "gui/$ME_UID" "$AGENT_PLIST"
# Raccourci sur le Bureau : on ne remplace qu'un ancien raccourci, jamais un vrai dossier ou fichier.
DESK="$HOME/Desktop/CamGuard"
if [ -L "$DESK" ] || { [ -f "$DESK" ] && file -b "$DESK" | grep -qi alias; }; then rm -f "$DESK"; fi
[ -e "$DESK" ] || ln -s "$APP" "$DESK"

echo "→ Vérification"
ok=0
for _ in $(seq 1 20); do
  sleep 0.5
  u="$(sed -n 's/^updated=//p' "$STATE_DIR/status" 2>/dev/null || true)"
  if [ -n "$u" ] && [ $(( $(date +%s) - u )) -le 3 ]; then ok=1; break; fi
done
if [ $ok -eq 1 ]; then
  sleep 2
  echo "✓ CamGuard installé. Caméra bloquée, dès le démarrage du Mac."
  sed -nE 's/^(state|prevention|devices_watch|devices_probe|kills)=/  \1 = /p' "$STATE_DIR/status"
else
  echo "⚠︎ Le service ne répond pas encore. Dernières lignes du journal :"
fi
sudo tail -n 4 "$LOG"
