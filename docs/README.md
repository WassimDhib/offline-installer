# Offline Installer Framework

Générateur d'installateurs shell auto-contenus pour infrastructure sans accès réseau (air-gapped).

## Structure du projet

```
offline-installer/
├── make-installer.sh          # Builder : génère l'installateur final
├── installer.conf             # Paramètres injectés dans l'installateur
├── templates/
│   └── installer.sh.tpl       # Template du script installateur cible
├── artifacts/                 # Artefacts à embarquer (à créer)
│   ├── tarballs/  *.tar.gz    # Binaires / librairies
│   ├── packages/  *.deb       # Paquets Debian
│   ├── images/    *.tar       # Images Docker (docker save)
│   └── scripts/   *.sh        # Scripts de configuration post-install
└── docs/
    └── README.md
```

## Utilisation

### 1. Préparer les artefacts

```bash
mkdir -p artifacts/{tarballs,packages,images,scripts}

# Ajouter des paquets .deb
cp /chemin/vers/monpaquet.deb artifacts/packages/

# Exporter une image Docker
docker save mon-image:1.0 -o artifacts/images/mon-image.tar

# Ajouter des binaires
tar -czf artifacts/tarballs/mon-binaire-1.0.tar.gz -C /chemin/vers/binaire .

# Ajouter un script de configuration
cp mon-script-config.sh artifacts/scripts/
```

### 2. Configurer les paramètres

Éditer `installer.conf` pour définir les variables runtime injectées dans l'installateur :

```bash
vim installer.conf
```

### 3. Générer l'installateur

```bash
chmod +x make-installer.sh

./make-installer.sh \
  --name monapp \
  --version 2.1.0 \
  --artifacts ./artifacts \
  --config ./installer.conf \
  --output /tmp/install-monapp-2.1.0.sh
```

### 4. Déployer sur la machine cible (offline)

```bash
# Copie vers la machine cible
scp /tmp/install-monapp-2.1.0.sh user@target:/tmp/

# Exécution (nécessite root)
ssh user@target 'sudo bash /tmp/install-monapp-2.1.0.sh'

# Ou avec options
ssh user@target 'sudo bash /tmp/install-monapp-2.1.0.sh --install-dir /srv/monapp'
```

## Architecture du script généré

L'installateur généré est un script shell **self-extracting** :

```
┌─────────────────────────────────────┐
│  Logique d'installation (bash)      │  ← template/installer.sh.tpl
│  - Détection OS / architecture      │
│  - Vérification des dépendances     │
│  - Extraction de la payload         │
│  - Installation par catégorie       │
│  - Vérification d'intégrité (SHA256)│
├─────────────────────────────────────┤
│  ####ENDOFSCRIPTMARK####            │
├─────────────────────────────────────┤
│  ####BEGINPAYLOAD####               │
│  <base64 d'une archive tar.gz>      │  ← artefacts encodés dynamiquement
│  contenant :                        │
│    tarballs/  packages/             │
│    images/    scripts/  MANIFEST    │
└─────────────────────────────────────┘
```

Le script localise lui-même le marqueur `####BEGINPAYLOAD####` pour extraire
et décoder la payload sans dépendance externe autre que `base64`, `tar` et `gzip`.

## Options de l'installateur généré

| Option            | Description                                        |
|-------------------|----------------------------------------------------|
| `--dry-run`       | Simule sans modifier le système                    |
| `--no-docker`     | Ignore le chargement des images Docker             |
| `--no-packages`   | Ignore l'installation des paquets .deb             |
| `--install-dir`   | Répertoire d'installation (défaut: /opt/<nom>)    |
| `--log-file`      | Chemin du log (défaut: /var/log/<nom>-install.log) |

## Vérification d'intégrité

Un fichier `MANIFEST` est automatiquement généré lors du build et embarqué dans
la payload. Il contient les checksums SHA256 de chaque artefact. L'installateur
vérifie ces checksums avant toute installation.

## Idempotence

Après une installation réussie, un fichier `.install-info` est créé dans le
répertoire d'installation. Vous pouvez utiliser son existence et son contenu
pour conditionner une réinstallation.

## Dépendances requises

**Sur la machine de build :**
- `base64`, `gzip`, `tar`, `sha256sum` (présents sur tout système Debian/Ubuntu)

**Sur la machine cible :**
- Debian / Ubuntu x86_64
- `bash` ≥ 4.0
- `dpkg` (pour les paquets .deb)
- `docker` (optionnel, pour les images Docker)
