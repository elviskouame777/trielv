# TRIELV

Gestionnaire de comptes macOS (Apple Silicon) qui trie de très gros fichiers de
comptes au format `site:email:motdepasse` par **domaine**, et range les comptes
`email:pass` sans site par **fournisseur de messagerie** (Google, Microsoft,
Yahoo, Apple, Proton… — détection connue hors-ligne, sinon par enregistrement MX).

Conçu pour rester **fluide sur des dizaines de millions de lignes** : stockage
SQLite + agrégats pré-calculés, affichage et recherche instantanés, import en flux
sans saturer la mémoire.

## Fonctionnalités

- Import de fichiers `.txt` de plusieurs Go (dédup automatique).
- Tableau de bord : nb de comptes, de domaines, top domaines.
- Recherche instantanée par domaine.
- Détail d'un domaine, mots de passe masqués, copier / exporter
  (`site:email:pass` ou `email:pass`).
- Mises à jour automatiques via GitHub Releases.

## Compiler

```bash
./build.sh 2.1        # produit TRIELV.app + TRIELV-2.1.pkg
```

Dépend de : `swiftc` (SwiftUI, AppKit), `sqlite3` (fourni par macOS).

## Architecture

Application en un seul fichier : [`src/main.swift`](src/main.swift).

- `DB` : couche SQLite (schéma `accounts`, agrégats `domain_counts`, compteurs
  `meta`, cache MX `mxcache`). Tous les affichages lisent les agrégats
  pré-calculés plutôt que de balayer la table complète.
- `Store` : état observable, toutes les opérations base hors du thread UI.
- `Updater` : vérifie la dernière *release* GitHub et propose le téléchargement.

## Mises à jour

Distribuées via les **Releases** de ce dépôt. Pour publier, le plus simple :

```bash
./publish.sh 2.2        # build + crée la release v2.2 et y attache le .pkg
```

`publish.sh` construit l'app, crée (ou met à jour) la release `vX.Y`, y
attache `TRIELV-X.Y.pkg` et la marque `--latest`. Équivalent manuel :

```bash
gh release create vX.Y TRIELV-X.Y.pkg --repo elviskouame777/trielv --title "TRIELV X.Y" --notes "…" --latest
```

## Confidentialité

Aucune donnée de comptes n'est publiée dans ce dépôt (voir `.gitignore` :
`exemple.txt`, tout `*.txt` et les `.pkg` sont exclus).
