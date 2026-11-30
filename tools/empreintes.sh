#!/bin/bash
# Met à jour les empreintes SHA-256 dans install.sh. À lancer avant chaque nouvelle version,
# une fois les fichiers commités, puis : changer REF dans install.sh, commiter, créer l'étiquette.
set -euo pipefail
cd "$(dirname "$0")/.."
LIST="$(git ls-files camguard vibreur | while read -r f; do shasum -a 256 "$f"; done)"
LIST="$LIST" python3 -I - <<'PY'
import os, re
p = "install.sh"
s = open(p).read()
block = "MANIFEST='\n" + os.environ["LIST"].strip() + "\n'"
s2 = re.sub(r"MANIFEST='\n.*?\n?'", lambda m: block, s, count=1, flags=re.S)
open(p, "w").write(s2)
print(f"{len(os.environ['LIST'].splitlines())} empreintes écrites")
PY
