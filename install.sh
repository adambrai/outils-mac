#!/bin/bash
# Installe Vibreur et/ou CamGuard en une commande.
#
#   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/adambrai/outils-mac/main/install.sh)"
#
# Options : --vibreur (seulement Vibreur), --camguard (seulement CamGuard), --tout (les deux, sans question)
#
# Le script installe toujours la version figée REF ci-dessous (pas la branche main en cours de
# modification) et vérifie l'empreinte SHA-256 de chaque fichier avant de compiler quoi que ce soit.
set -euo pipefail

REPO="adambrai/outils-mac"
REF="v1.2"
# >>> empreintes (générées par tools/empreintes.sh, ne pas modifier à la main)
MANIFEST='
aa6b16e6f0b8dbdd6f3114c23d632bbc9fd8283fdb75281731b0b181dd5634fb  camguard/CMIO.swift
8a118762ec6226194cae1510d955ccfe5c3faa3ceb2e648442b453d271443cad  camguard/Info.plist
4187907a2a46423b8e0577ebe85adf26e0ddfc68578815194a145018519b1dfb  camguard/app/main.swift
553e76715a3026a8d11e22ff05c139ccffa7857f90297d25badaeda1b2a12143  camguard/camguard-ctl
dc9a910f95c29902961fd0c05e5777fad4cf0ad4a7d578b34c7705746cfd59af  camguard/daemon/main.swift
5b5f751f22c4493fb7b40f834769915671e0a893d1b1fab0eff20a4f8457a628  camguard/install.sh
82d621e28cda6d70da6839f5b87780fde9af20ea98f054a42f47ee355dbd6a45  camguard/iphone/creer-profil.sh
4e417261c2964c626fc42e54b0812ed502116d696bea799d7ad990e6a57bbcbf  camguard/uninstall.sh
fbcb786a27c3eba1c4105ccd5d23ca32c18a4321b0764d36ba046c629562137f  vibreur/build.sh
f997c2a312d257f84f1725eb16b4444577f0cab6abe5584efc3402aba3407606  vibreur/install.sh
3249c4b73e16aeb3c2ee2b1012ed296d5a66a4fc82d3dfea69c466b871989f39  vibreur/main.swift
08e3f59e46ac57aa74d07c897029e48f31b2118018b3dc023e705456d058b9dc  vibreur/uninstall.sh
'
# <<< empreintes
B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
say()  { echo "${B}→ $*${N}"; }
ok()   { echo "${G}✓ $*${N}"; }
warn() { echo "${Y}⚠︎ $*${N}"; }
die()  { echo "${R}✗ $*${N}" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || die "Ces apps ne marchent que sur Mac."
[ "$(id -u)" -ne 0 ] || die "Lance ce script SANS sudo (il demandera le mot de passe quand il le faut)."

# --- Que faut-il installer ? -------------------------------------------------
WANT_V=0; WANT_C=0
for a in "$@"; do
  case "$a" in
    --vibreur) WANT_V=1 ;;
    --camguard) WANT_C=1 ;;
    --tout) WANT_V=1; WANT_C=1 ;;
    *) die "Option inconnue : $a" ;;
  esac
done
if [ $WANT_V -eq 0 ] && [ $WANT_C -eq 0 ]; then
  echo
  echo "${B}outils-mac${N}"
  echo "  1) Les deux"
  echo "  2) 📳 Vibreur  : le Mac vibre à chaque notif, même en Ne pas déranger"
  echo "  3) 🚫📷 CamGuard : la caméra reste coupée tant que tu ne l'autorises pas"
  read -r -p "Ton choix [1] : " c < /dev/tty || c=1
  case "${c:-1}" in
    1) WANT_V=1; WANT_C=1 ;;
    2) WANT_V=1 ;;
    3) WANT_C=1 ;;
    *) die "Choix invalide." ;;
  esac
fi

# --- Outils de compilation ---------------------------------------------------
if ! xcrun --find swiftc >/dev/null 2>&1; then
  warn "Il faut les outils de développement d'Apple (gratuits, environ 1 Go)."
  xcode-select --install 2>/dev/null || true
  die "Clique « Installer » dans la fenêtre qui vient de s'ouvrir, puis relance cette commande."
fi

# --- Code source : le dossier du script, sinon téléchargé depuis GitHub -------
# verify <dossier> <préfixe> : compare chaque fichier (du préfixe) aux empreintes de la version REF.
verify() {
  local base="$1" prefix="$2" bad=0 sum file got
  while read -r sum file; do
    [ -n "${file:-}" ] || continue
    case "$file" in "$prefix"*) ;; *) continue ;; esac
    got="$(shasum -a 256 "$base/$file" 2>/dev/null | cut -d' ' -f1 || true)"
    [ "$got" = "$sum" ] || { warn "$file ne correspond pas à la version $REF"; bad=1; }
  done <<< "$MANIFEST"
  return $bad
}
DOWNLOADED=0
SRC=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/vibreur/main.swift" ]; then
  SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
else
  say "Téléchargement de la version $REF"
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  curl -fsSL "https://github.com/$REPO/archive/refs/tags/$REF.tar.gz" | tar -xz -C "$TMP"
  SRC="$(echo "$TMP"/outils-mac-*)"
  [ -d "$SRC" ] || die "Archive inattendue."
  DOWNLOADED=1
  say "Vérification des empreintes"
  verify "$SRC" "" || die "Fichiers différents de la version publiée : installation annulée."
  ok "Fichiers conformes à la version $REF"
fi

# --- Vibreur -----------------------------------------------------------------
install_vibreur() {
  echo; echo "${B}📳 Vibreur${N}"
  local LOG="$HOME/Library/Logs/Vibreur.log"
  # Une ancienne autorisation ne marche plus après recompilation : on l'efface pour repartir propre.
  tccutil reset SystemPolicyAllFiles local.vibreur >/dev/null 2>&1 || true
  : > "$LOG" 2>/dev/null || true
  say "Compilation et installation"
  "$SRC/vibreur/install.sh" >/dev/null
  ok "Installé dans Applications, démarre avec le Mac"

  # Accès complet au disque : macOS interdit de le donner par script, c'est voulu.
  # On ouvre la bonne page et on montre l'app, il reste un glisser-déposer.
  sleep 2
  if grep -q "Base des notifications ouverte" "$LOG" 2>/dev/null; then
    ok "Accès complet au disque déjà donné"
  else
    echo
    echo "${B}Une seule étape à faire toi-même${N} (macOS ne laisse aucun script le faire) :"
    echo "  Glisse ${B}Vibreur${N} depuis la fenêtre Finder vers la liste « Accès complet au disque »,"
    echo "  puis vérifie que son interrupteur est activé."
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    sleep 1
    open -R /Applications/Vibreur.app
    printf "En attente"
    local i=0
    until grep -q "Base des notifications ouverte" "$LOG" 2>/dev/null; do
      sleep 2; printf "."; i=$((i + 1))
      if [ $((i % 5)) -eq 0 ]; then launchctl kickstart -k "gui/$(id -u)/local.vibreur" >/dev/null 2>&1 || true; fi
      if [ $i -ge 150 ]; then
        echo; warn "Pas d'accès après 5 minutes. Tu pourras le donner plus tard : Vibreur le prendra en compte tout seul."
        return
      fi
    done
    echo; ok "Accès complet au disque OK"
  fi
  ok "Vibreur est prêt. Dans l'icône 📳 de la barre des menus : « Tester la vibration » et choix de l'intensité."
}

# --- CamGuard ----------------------------------------------------------------
install_camguard() {
  echo; echo "${B}🚫📷 CamGuard${N}"
  warn "CamGuard installe un service root qui désactive et coupe les pilotes caméra d'Apple. Ton mot de passe admin va être demandé."
  # On ne lance jamais du code root depuis un dossier que ton compte peut modifier : copie dans un
  # dossier root, nouvelle vérification des empreintes là-bas, puis installation depuis cette copie.
  local RS
  sudo -v
  RS="$(sudo mktemp -d /private/var/tmp/outils-mac.XXXXXX)"
  sudo chmod 755 "$RS"
  sudo cp -R "$SRC/camguard" "$RS/"
  if [ "$DOWNLOADED" -eq 1 ]; then
    verify "$RS" camguard/ || { sudo rm -rf "$RS"; die "Fichiers CamGuard modifiés pendant l'installation : annulé."; }
  fi
  CAMGUARD_KEEP_SUDO=1 "$RS/camguard/install.sh" || { sudo rm -rf "$RS"; sudo -k; die "Installation de CamGuard échouée."; }
  sudo rm -rf "$RS"
  sudo -k
  local st="/Library/Application Support/CamGuard/status" u
  u="$(sed -n 's/^updated=//p' "$st" 2>/dev/null || true)"
  if [ -n "$u" ] && [ $(( $(date +%s) - u )) -le 5 ]; then
    ok "CamGuard est actif : caméra bloquée, même après redémarrage."
    echo "  Pour l'autoriser : icône caméra dans la barre des menus → Autoriser la caméra (mot de passe)."
    warn "Garde quand même un cache sur ta caméra : aucun logiciel n'est infaillible."
  else
    warn "Le service CamGuard ne répond pas. Relance la commande d'installation."
  fi
}

[ $WANT_C -eq 1 ] && install_camguard
[ $WANT_V -eq 1 ] && install_vibreur
echo; ok "Terminé. Pour tout enlever : /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/$REPO/main/uninstall.sh)\""
