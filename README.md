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

Un service tourne en root dès le démarrage du Mac. Dès qu'une caméra s'allume (app, navigateur, script ou macOS lui-même), il coupe les pilotes caméra. Pour la réautoriser, il faut le mot de passe admin. La rebloquer est instantané.

- icône dans la barre des menus : état, nombre de tentatives bloquées, bouton Autoriser / Bloquer
- notification à chaque tentative bloquée
- bonus : `camguard/iphone/creer-profil.sh` crée un profil qui désactive la caméra d'un iPhone **supervisé**

**⚠️ À lire avant**
- Le service tourne en **root** et tue des processus système d'Apple (`appleh16camerad`, `cameracaptured`, `VDCAssistant`…). Lis le code avant de l'installer.
- `install.sh` ajoute une règle `sudoers` qui permet de **bloquer** la caméra sans mot de passe (jamais de l'autoriser).
- L'app remet à zéro les autorisations caméra de macOS (`tccutil reset Camera`) quand elle bloque : tes apps redemanderont l'accès.
- **Aucun logiciel ne remplace un cache physique.** Une ancienne version a déjà laissé passer la caméra. Si le voyant vert est allumé, quelqu'un peut te voir.

<br clear="right">

---

Licence MIT. Fais-en ce que tu veux.
