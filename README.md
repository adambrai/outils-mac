# outils-mac

Deux petites apps pour la barre des menus du Mac, écrites en Swift, sans dépendance.

| | |
|---|---|
| **📳 Vibreur** | Ton Mac vibre quand tu reçois une notif. Oui, même en Ne pas déranger. |
| **🚫📷 CamGuard** | La caméra reste coupée tant que tu ne l'autorises pas toi-même. |

## Installer (une seule commande)

Ouvre le **Terminal** et colle :

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/adambrai/outils-mac/main/install.sh)"
```

Le script te demande si tu veux les deux apps ou une seule, les compile, les installe et les fait démarrer avec le Mac.
Il t'accompagne pour la seule étape que macOS interdit d'automatiser : donner l'Accès complet au disque à Vibreur (un glisser-déposer, la bonne fenêtre s'ouvre toute seule).

Pour tout enlever :

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/adambrai/outils-mac/main/uninstall.sh)"
```

Il te faut les outils de développement d'Apple. S'ils manquent, le script ouvre leur installation, puis tu relances la commande.

---

## 📳 Vibreur

<img src="captures/vibreur-menu.png" width="240" align="right" alt="Menu de Vibreur">

Tu vis en mode Ne pas déranger mais tu veux quand même sentir passer tes messages ?
Vibreur fait vibrer le trackpad (le Taptic Engine) à chaque nouvelle notification.
Pas de son, pas de bannière, juste un petit *bzz* sous les doigts… ou pas, ça marche aussi sans toucher le trackpad.

- 4 intensités : Léger, Normal, Fort, Très fort
- démarre tout seul avec le Mac
- marche avec le trackpad des MacBook (Force Touch) et le Magic Trackpad 2 ou plus récent

**Pourquoi l'Accès complet au disque ?** C'est nécessaire parce que Vibreur lit la liste des notifications du Mac pour savoir quand en arrive une nouvelle. Il ne lit rien d'autre et n'envoie rien nulle part.

> Tu réinstalles ? Relance simplement la commande d'installation : elle efface l'ancienne autorisation et te redemande la nouvelle.

**Bon à savoir**
- La vibration passe par une partie privée de macOS (`MultitouchSupport`). Une mise à jour peut la casser un jour : l'app arrêterait juste de vibrer.
- Le moteur du trackpad est le même que celui qui fait le « clic » à chaque appui, donc il est fait pour encaisser des millions de coups. En « Fort », une notif = 16 petits coups, moins que tes clics d'une journée.

<br clear="right">

---

## 🚫📷 CamGuard

<img src="captures/camguard-menu.png" width="340" align="right" alt="Menu de CamGuard">

Un service tourne en root dès le démarrage du Mac, avant même l'ouverture de session. Tant que la caméra est bloquée :

1. **il désactive les pilotes caméra de macOS** dans launchd, donc aucune app ne peut les démarrer (seulement si macOS le permet : un test le vérifie une fois, sinon CamGuard passe au point 2) ;
2. **il coupe en moins de 10 ms** chaque processus du compte système des caméras, et tout programme qui ouvre une webcam USB en direct (sans passer par macOS) ;
3. **il surveille les caméras** en direct, avec une seconde vérification indépendante toutes les 5 secondes.

Pour réautoriser la caméra (15 min, 1 h ou jusqu'au redémarrage), il faut le mot de passe admin. La rebloquer est instantané, et elle se rebloque toute seule au redémarrage.

- icône dans la barre des menus : état, tentatives bloquées, alerte si la protection s'arrête ou ne voit plus la caméra. Si un programme la ferme, le service la relance.
- bonus : `camguard/iphone/creer-profil.sh` crée un profil qui désactive la caméra d'un iPhone **supervisé**

**⚠️ À lire avant**
- Le service tourne en **root**, désactive et coupe des services système d'Apple (`appleh16camerad`, `cameracaptured`…). Lis le code avant de l'installer.
- **Désinstalle toujours avec la commande de désinstallation** : c'est elle qui remet les pilotes caméra en service. Si tu supprimes les fichiers à la main, la caméra peut rester coupée.
- Bloquer ne demande jamais de mot de passe. **CamGuard ne demande ton mot de passe que si TU cliques « Autoriser »** : toute autre fenêtre qui le réclame au nom de CamGuard est suspecte.
- L'app remet à zéro les autorisations caméra de macOS (`tccutil reset Camera`) quand elle bloque : tes apps redemanderont l'accès.
- La commande d'installation en ligne vérifie l'empreinte de chaque fichier et compile depuis un dossier que seul root peut modifier. Un `./install.sh` lancé depuis ton propre dossier ne peut pas le garantir : un programme malveillant déjà présent sur ton compte pourrait l'avoir modifié. Installe depuis un Mac sain.
- Si quelqu'un obtient ton mot de passe admin, il peut tout désactiver : aucun logiciel ne résiste à root.
- **Aucun logiciel ne remplace un cache physique.** Si le voyant vert est allumé, quelqu'un peut te voir.

<br clear="right">

---

Licence MIT. Fais-en ce que tu veux.
