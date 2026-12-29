#!/bin/bash
# Crée une identité de signature locale pour Murmur, à lancer une seule fois.
# Sans elle, chaque compilation ressemble à une nouvelle app pour macOS, et il faut réaccorder
# Accessibilité et Surveillance de l'entrée. Avec elle, les autorisations sont conservées.
#
# Le certificat est auto-signé et ne sert que sur ce Mac. Il vit dans un trousseau à part, dont le
# mot de passe aléatoire est lisible par toi seul : ton trousseau de session n'est pas touché.
set -euo pipefail

NAME="Murmur Local Signing"
DIR="$HOME/.config/murmur/signing"
KEYCHAIN="$DIR/murmur.keychain-db"
PASS_FILE="$DIR/password"

if [[ -f "$KEYCHAIN" && -f "$PASS_FILE" ]]; then
  echo "Identité déjà en place : $KEYCHAIN"
  exit 0
fi
if [[ -e "$DIR" ]]; then
  echo "Dossier $DIR incomplet : vérifie son contenu, puis supprime-le avant de relancer." >&2
  exit 1
fi

umask 077
mkdir -p "$DIR"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
/usr/bin/openssl rand -hex 24 > "$PASS_FILE"
PASS="$(cat "$PASS_FILE")"

cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 -config "$TMP/cert.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
  -out "$TMP/id.p12" -passout "file:$PASS_FILE"

security create-keychain -p "$PASS" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p "$PASS" "$KEYCHAIN"
security import "$TMP/id.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$PASS" "$KEYCHAIN" >/dev/null
echo "Identité créée : $KEYCHAIN (valable 10 ans)"
