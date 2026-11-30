#!/bin/bash
# Crée CamGuard-iPhone.mobileconfig : désactive TOUTES les caméras de l'iPhone
# (restriction allowCamera = false), protégé par un mot de passe de suppression
# que tu choisis ici. Le mot de passe n'est écrit que dans le fichier généré.
# ⚠︎ allowCamera exige un iPhone SUPERVISÉ (Apple Configurator, effacement de l'iPhone).
#   Sur un iPhone perso normal, utilise plutôt Temps d'écran → Restrictions → Appareil photo.
set -euo pipefail
umask 077
cd "$(dirname "$0")"

read -r -s -p "Mot de passe pour pouvoir retirer le profil (réactiver la caméra) : " P1; echo
read -r -s -p "Confirme le mot de passe : " P2; echo
[ -n "$P1" ] || { echo "Mot de passe vide, abandon."; exit 1; }
[ "$P1" = "$P2" ] || { echo "Les mots de passe ne correspondent pas."; exit 1; }

CAMGUARD_PW="$P1" /usr/bin/python3 -I - <<'PY'
import os, plistlib, uuid
pw = os.environ["CAMGUARD_PW"]
u = lambda: str(uuid.uuid4()).upper()
profile = {
    "PayloadType": "Configuration",
    "PayloadVersion": 1,
    "PayloadIdentifier": "local.camguard.iphone",
    "PayloadUUID": u(),
    "PayloadDisplayName": "CamGuard – caméras désactivées",
    "PayloadDescription": "Désactive toutes les caméras de l'iPhone. Supprimer ce profil (mot de passe requis) les réactive.",
    "PayloadOrganization": "CamGuard",
    "PayloadRemovalDisallowed": False,
    "PayloadContent": [
        {
            "PayloadType": "com.apple.applicationaccess",
            "PayloadVersion": 1,
            "PayloadIdentifier": "local.camguard.iphone.restrictions",
            "PayloadUUID": u(),
            "PayloadDisplayName": "Caméra désactivée",
            "allowCamera": False,
        },
        {
            "PayloadType": "com.apple.profileRemovalPassword",
            "PayloadVersion": 1,
            "PayloadIdentifier": "local.camguard.iphone.removalpassword",
            "PayloadUUID": u(),
            "PayloadDisplayName": "Mot de passe de suppression",
            "RemovalPassword": pw,
        },
    ],
}
with open("CamGuard-iPhone.mobileconfig", "wb") as f:
    plistlib.dump(profile, f)
PY
chmod 600 CamGuard-iPhone.mobileconfig
echo "✓ CamGuard-iPhone.mobileconfig créé dans : $(pwd)"
echo "  Envoie-le sur l'iPhone par AirDrop, puis Réglages → Profil téléchargé → Installer."
open -R CamGuard-iPhone.mobileconfig 2>/dev/null || true
