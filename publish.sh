#!/bin/zsh
# Publie TRIELV sur https://maj.evostudio.fr/trielv/ (servi depuis ~/MAJ/trielv).
# Usage : ./publish.sh <version>        ex. ./publish.sh 1.7
#   - construit l'app + le .pkg (via build.sh)
#   - copie le .pkg dans ~/MAJ/trielv/
#   - écrit latest.json (lu par l'app pour les mises à jour auto)
#   - génère la page de téléchargement + ajoute/rafraîchit la carte sur l'accueil
set -e
cd "${0:A:h}"
V="${1:?Donne la version, ex: ./publish.sh 1.7}"
MAJ="$HOME/MAJ/trielv"

echo "▶ Build $V"
./build.sh "$V" >/dev/null
[[ -f "TRIELV-$V.pkg" ]] || { echo "pkg introuvable : TRIELV-$V.pkg"; exit 1; }

mkdir -p "$MAJ"
# binaire d'abord, puis latest.json (l'app ne voit la version qu'une fois le .pkg en place)
cp "TRIELV-$V.pkg" "$MAJ/.TRIELV-$V.pkg.part" && mv "$MAJ/.TRIELV-$V.pkg.part" "$MAJ/TRIELV-$V.pkg"

cat > "$MAJ/latest.json" <<JSON
{
  "version": "$V",
  "url": "https://maj.evostudio.fr/trielv/TRIELV-$V.pkg",
  "notes": "Nouvelle version $V de TRIELV."
}
JSON

# Page de téléchargement (si le générateur maison est présent)
if [[ -f "$HOME/MAJ-serveur/page.py" ]]; then
  NOTES=$(mktemp); echo "# TRIELV $V" > "$NOTES"
  python3 "$HOME/MAJ-serveur/page.py" "$MAJ" "TRIELV" "$V" "$NOTES" \
    "TRIELV-$V.pkg=Mac (Apple Silicon) — installateur" >/dev/null || true
  rm -f "$NOTES"
fi

# Carte sur la page d'accueil ~/MAJ/index.html
python3 - "$V" <<'PY' || true
import os,re,sys
p=os.path.expanduser('~/MAJ/index.html')
if os.path.exists(p):
    h=open(p,encoding='utf-8').read(); v=sys.argv[1]
    card=f'<a class="app" href="trielv/"><b>TRIELV</b><span>Gestionnaire de comptes par domaine (site:email:mdp) — Mac (Apple Silicon) · version {v}</span></a>'
    h=re.sub(r'<a class="app" href="trielv/">.*?</a>',card,h) if 'href="trielv/"' in h else h.replace('<footer>',card+'<footer>',1)
    open(p+'.tmp','w',encoding='utf-8').write(h); os.replace(p+'.tmp',p)
PY

# Nettoie les anciens .pkg de TRIELV
find "$MAJ" -maxdepth 1 -name 'TRIELV-*.pkg' ! -name "TRIELV-$V.pkg" -delete 2>/dev/null || true

echo "✅ Publié : https://maj.evostudio.fr/trielv/  (version $V)"
