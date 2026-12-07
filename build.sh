#!/bin/bash
# Construit TRIELV.app + TRIELV-<version>.pkg
# Usage : ./build.sh 1.1   (numéro de version)
set -e
VERSION="${1:-1.0}"
DIR="$(cd "$(dirname "$0")" && pwd)"
# Compiler hors d'un dossier iCloud (sinon la signature casse) : dossier temp système
BUILD="$(mktemp -d /tmp/trielv-build.XXXXXX)"
APP="$BUILD/TRIELV.app"
trap 'rm -rf "$BUILD"' EXIT

echo "▶ Version $VERSION"
rm -rf "$BUILD"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>TRIELV</string>
  <key>CFBundleDisplayName</key><string>TRIELV</string>
  <key>CFBundleIdentifier</key><string>local.trielv.app</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleExecutable</key><string>TRIELV</string>
  <key>CFBundleIconFile</key><string>TRIELV</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
</dict>
</plist>
PLIST

cp "$DIR/TRIELV.icns" "$APP/Contents/Resources/TRIELV.icns"

echo "▶ Compilation Swift (arm64)…"
swiftc -O -parse-as-library -target arm64-apple-macosx13.0 \
  -framework SwiftUI -framework AppKit -lsqlite3 \
  "$DIR/src/main.swift" -o "$APP/Contents/MacOS/TRIELV"

xattr -cr "$APP"
codesign --force --deep -s - "$APP"
codesign --verify --strict "$APP"
echo "▶ App signée ✔"

echo "▶ Construction du .pkg…"
ROOT="$BUILD/root"
mkdir -p "$ROOT/Applications"
export COPYFILE_DISABLE=1
ditto --norsrc --noextattr --noacl "$APP" "$ROOT/Applications/TRIELV.app"
# Nettoyer les fichiers AppleDouble (._*) ajoutés par iCloud, qui casseraient la signature
dot_clean -m "$ROOT" 2>/dev/null || true
find "$ROOT" -name '._*' -delete 2>/dev/null || true
find "$ROOT" -name '.DS_Store' -delete 2>/dev/null || true
# Re-signer la copie stagée au propre
xattr -cr "$ROOT/Applications/TRIELV.app"
codesign --force --deep -s - "$ROOT/Applications/TRIELV.app"
codesign --verify --strict "$ROOT/Applications/TRIELV.app"

PKG="$DIR/TRIELV-$VERSION.pkg"
pkgbuild --root "$ROOT" \
         --identifier local.trielv.app \
         --version "$VERSION" \
         --install-location "/" \
         "$PKG"

# Copier aussi l'app compilée sur le Desktop (pratique pour tester sans installer)
rm -rf "$DIR/TRIELV.app"
ditto --norsrc --noextattr --noacl "$ROOT/Applications/TRIELV.app" "$DIR/TRIELV.app"

echo "✅ Terminé :"
echo "   App : $DIR/TRIELV.app"
echo "   PKG : $PKG"
echo
echo "👉 Pour publier une MAJ :"
echo "   1) upload $PKG  →  https://maj.evostudio.fr/trielv/"
echo "   2) mets à jour latest.json (version=$VERSION, url du .pkg)"
