#!/usr/bin/env bash
set -euo pipefail

# Creates a persistent self-signed local Code Signing certificate ("Furlr Local Dev")
# in the user's login keychain so `scripts/package_app.sh` keeps a stable signing identity
# across rebuilds and macOS Screen Recording TCC permissions do not reset.

CERT_NAME="Furlr Local Dev"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"${CERT_NAME}\""; then
  echo "==> Certificate '${CERT_NAME}' already exists and is valid for codesigning."
  security find-identity -v -p codesigning | grep "\"${CERT_NAME}\""
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/cert.cfg" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = codesign_ext
prompt             = no

[ req_dn ]
CN = ${CERT_NAME}

[ codesign_ext ]
keyUsage         = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

echo "==> Generating self-signed code signing certificate '${CERT_NAME}'..."
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 3650 \
  -config "$TMP_DIR/cert.cfg" 2>/dev/null

openssl pkcs12 -export \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -out "$TMP_DIR/cert.p12" \
  -passout pass:furlr-local-dev \
  -legacy 2>/dev/null || openssl pkcs12 -export \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -out "$TMP_DIR/cert.p12" \
  -passout pass:furlr-local-dev

echo "==> Importing '${CERT_NAME}' into login keychain..."
security import "$TMP_DIR/cert.p12" -k "$KEYCHAIN" -P furlr-local-dev -T /usr/bin/codesign

echo "==> Marking '${CERT_NAME}' trusted for Code Signing (macOS may prompt for your login password)..."
security add-trusted-cert -d -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem"

echo "==> Done! Available codesigning identities:"
security find-identity -v -p codesigning
