#!/bin/zsh
# Publie TRIELV comme release GitHub (canal de MAJ depuis la 2.1).
# Dépôt : elviskouame777/trielv — l'app lit l'API releases/latest.
# Usage : ./publish.sh <version>        ex. ./publish.sh 2.2
#   - construit l'app + le .pkg (via build.sh)
#   - crée/met à jour la release vX.Y et y attache le .pkg
#   - marque la release comme "latest" (lue par l'app pour les MAJ auto)
set -e
cd "${0:A:h}"
V="${1:?Donne la version, ex: ./publish.sh 2.2}"
REPO="elviskouame777/trielv"
TAG="v$V"
PKG="TRIELV-$V.pkg"

command -v gh >/dev/null || { echo "gh (GitHub CLI) introuvable. Installe-le : brew install gh"; exit 1; }

echo "▶ Build $V"
./build.sh "$V" >/dev/null
[[ -f "$PKG" ]] || { echo "pkg introuvable : $PKG"; exit 1; }

NOTES="${2:-Nouvelle version $V de TRIELV.}"

if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  echo "▶ Release $TAG existe déjà — mise à jour du .pkg"
  gh release upload "$TAG" "$PKG" --repo "$REPO" --clobber
  gh release edit "$TAG" --repo "$REPO" --latest --notes "$NOTES"
else
  echo "▶ Création de la release $TAG"
  gh release create "$TAG" "$PKG" --repo "$REPO" \
    --title "TRIELV $V" --notes "$NOTES" --latest
fi

echo "✅ Publié : https://github.com/$REPO/releases/tag/$TAG  (version $V)"
