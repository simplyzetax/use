#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT/build"
APP_DIR="$BUILD_DIR/Use.app"
INSTALL_DIR="/Applications/Use.app"
CERT_NAME="Use Local Code Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

ensure_signing_identity() {
    # Keep the existing Use certificate even if a new developer identity was added.
    # Only match a local private key already present in the signing keychain.
    if [[ -d "$INSTALL_DIR" ]]; then
        local requirement fingerprint
        requirement="$(codesign -dr - "$INSTALL_DIR" 2>&1 || true)"
        fingerprint="$(printf '%s\n' "$requirement" | sed -nE 's/^designated => identifier "ai\.t3\.use" and certificate root = H"([[:xdigit:]]{40})"$/\1/p' | tr '[:lower:]' '[:upper:]')"
        if [[ -n "$fingerprint" ]]; then
            if ! security find-identity -p codesigning "$KEYCHAIN" | grep -F "$fingerprint" >/dev/null; then
                echo "Installed Use signing identity unavailable. Leaving the installation unchanged." >&2
                return 1
            fi
            echo "$fingerprint"
            return 0
        fi
    fi

    # 1. Prefer an existing Apple Development / Developer ID identity if present
    local existing_apple
    existing_apple="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}')"
    if [[ -n "$existing_apple" ]]; then
        echo "$existing_apple"
        return 0
    fi

    # 2. Check for our persistent local code-signing certificate in login keychain
    local existing_local
    existing_local="$(security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | awk -F'"' -v name="$CERT_NAME" '$0 ~ name {print $2; exit}')"
    if [[ -n "$existing_local" ]]; then
        echo "$existing_local"
        return 0
    fi

    # 3. Create a persistent 10-year self-signed Code Signing cert once in login keychain
    #    so macOS TCC binds permissions to (identifier + cert) instead of changing binary cdhash!
    echo "==> Creating persistent local code-signing certificate '$CERT_NAME' (one-time setup)..." >&2
    local tmpdir
    tmpdir="$(mktemp -d)"
    trap 'rm -rf "$tmpdir"' RETURN

    cat > "$tmpdir/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_codesign
prompt = no

[dn]
CN = $CERT_NAME
O = Use Local Dev

[v3_codesign]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$tmpdir/key.pem" \
        -out "$tmpdir/cert.pem" \
        -days 3650 \
        -config "$tmpdir/cert.cnf" 2>/dev/null

    # Export PKCS#12 using legacy-compatible encryption so macOS `security import` always reads it
    openssl pkcs12 -export \
        -inkey "$tmpdir/key.pem" \
        -in "$tmpdir/cert.pem" \
        -out "$tmpdir/identity.p12" \
        -passout pass:use-local-dev \
        -legacy 2>/dev/null || \
    openssl pkcs12 -export \
        -inkey "$tmpdir/key.pem" \
        -in "$tmpdir/cert.pem" \
        -out "$tmpdir/identity.p12" \
        -passout pass:use-local-dev 2>/dev/null

    security import "$tmpdir/identity.p12" \
        -k "$KEYCHAIN" \
        -P use-local-dev \
        -T /usr/bin/codesign \
        -T /usr/bin/security >/dev/null

    echo "$CERT_NAME"
}

echo "==> Building release binaries (Use + use-cli)..."
cd "$ROOT"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
echo "==> Packaging $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_DIR/Use" "$APP_DIR/Contents/MacOS/Use"
cp "$BIN_DIR/use-cli" "$APP_DIR/Contents/MacOS/use-cli"

BUILD_COMMIT="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
if ! git -C "$ROOT" diff --quiet 2>/dev/null || ! git -C "$ROOT" diff --cached --quiet 2>/dev/null; then
    BUILD_COMMIT="${BUILD_COMMIT}-dirty"
fi

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Use</string>
    <key>CFBundleExecutable</key>
    <string>Use</string>
    <key>CFBundleIdentifier</key>
    <string>ai.t3.use</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Use</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>UseBuildCommit</key>
    <string>${BUILD_COMMIT}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Use listens to your microphone so you can steer your Mac with your voice.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Use transcribes your voice on-device to steer desktop actions in real time.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Use captures your screen so Use can see and control your apps.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Use interacts with macOS apps on your behalf.</string>
</dict>
</plist>
PLIST

IDENTITY="$(ensure_signing_identity)"
echo "==> Signing $APP_DIR with persistent identity: $IDENTITY"
# Explicit designated requirement tied to bundle ID + certificate leaf (NOT binary cdhash!)
# so macOS TCC permissions survive all future rebuilds!
codesign --force --deep --sign "$IDENTITY" "$APP_DIR"
codesign -dr - "$APP_DIR" 2>&1 || true

codesign --verify --deep --strict "$APP_DIR"
if [[ "${1:-}" == "--package-only" ]]; then
    echo "==> Signed package ready at $APP_DIR"
    exit 0
fi

if [[ -d "$INSTALL_DIR" ]]; then
    old_requirement="$(codesign -dr - "$INSTALL_DIR" 2>&1 | sed -n 's/^designated => //p')"
    new_requirement="$(codesign -dr - "$APP_DIR" 2>&1 | sed -n 's/^designated => //p')"
    if [[ -z "$old_requirement" || -z "$new_requirement" ]] ||
       ! codesign --verify --strict -R="$old_requirement" "$APP_DIR" ||
       ! codesign --verify --strict -R="$new_requirement" "$INSTALL_DIR"; then
        echo "Code signing requirements changed. Keeping the installed app and its permissions." >&2
        exit 1
    fi
fi
echo "==> Installing to $INSTALL_DIR..."
pkill -x Use 2>/dev/null || true
sleep 0.3
mkdir -p "$INSTALL_DIR"
rsync -a --delete "$APP_DIR/" "$INSTALL_DIR/"
rm -rf "$APP_DIR"

echo "==> Verifying installed app signature..."
codesign --verify --deep --strict "$INSTALL_DIR"
codesign -dr - "$INSTALL_DIR" 2>&1 || true

echo "==> Installed cleanly to $INSTALL_DIR! Launch with:"
echo "    open \"$INSTALL_DIR\""

