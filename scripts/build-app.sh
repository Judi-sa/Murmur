#!/bin/bash
# Compile Murmur.app. Ajoute --install pour la copier dans /Applications et la relancer.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Murmur"

APP="build/Murmur.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Murmur"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Signe avec une identité stable si possible (garde les autorisations entre deux builds) :
# MURMUR_SIGN_IDENTITY, sinon l'identité locale de scripts/setup-signing.sh, sinon ad hoc.
SIGN_DIR="$HOME/.config/murmur/signing"
IDENTITY="${MURMUR_SIGN_IDENTITY:-}"
KEYCHAIN_ARGS=()
if [[ -z "$IDENTITY" && -f "$SIGN_DIR/murmur.keychain-db" && -f "$SIGN_DIR/password" ]]; then
  security unlock-keychain -p "$(cat "$SIGN_DIR/password")" "$SIGN_DIR/murmur.keychain-db"
  IDENTITY="Murmur Local Signing"
  KEYCHAIN_ARGS=(--keychain "$SIGN_DIR/murmur.keychain-db")
  # codesign ne cherche que dans les trousseaux déclarés : celui-ci l'est le temps de signer,
  # puis la liste d'origine est remise en place, même en cas d'erreur.
  KEYCHAINS=()
  while IFS= read -r line; do
    line="${line#*\"}"
    KEYCHAINS+=("${line%\"*}")
  done < <(security list-keychains -d user)
  restore_keychains() { security list-keychains -d user -s ${KEYCHAINS[@]+"${KEYCHAINS[@]}"}; }
  trap restore_keychains EXIT
  security list-keychains -d user -s ${KEYCHAINS[@]+"${KEYCHAINS[@]}"} "$SIGN_DIR/murmur.keychain-db"
fi
IDENTITY="${IDENTITY:--}"
codesign --force --deep --options runtime --entitlements Resources/Murmur.entitlements \
  ${KEYCHAIN_ARGS[@]+"${KEYCHAIN_ARGS[@]}"} --sign "$IDENTITY" "$APP"
echo "App compilée : $APP (signature : $IDENTITY)"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x Murmur 2>/dev/null && sleep 1 || true
  rm -rf /Applications/Murmur.app
  cp -R "$APP" /Applications/Murmur.app
  open /Applications/Murmur.app
  echo "Installée et lancée : /Applications/Murmur.app"
fi
