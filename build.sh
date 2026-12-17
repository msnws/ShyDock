#!/bin/zsh
# Builds ShyDock.app into ./build.
#   ./build.sh           build
#   ./build.sh run       build, then run it in this terminal with debug logging
#   ./build.sh install   build, then copy it to /Applications (or ~/Applications)
#   ./build.sh cert      once: add a signing certificate to your login keychain,
#                        so Accessibility permission survives rebuilds
set -euo pipefail
cd "${0:A:h}"

CERT="ShyDock Local Signing"

if [[ ${1:-} == cert ]]; then
  if [[ $(security find-identity -p codesigning) == *"\"$CERT\""* ]]; then
    echo "\"$CERT\" is already in your keychain"
    exit
  fi
  # A self-signed code-signing certificate. It isn't trusted system-wide and
  # needn't be: macOS ties Accessibility permission to whichever certificate
  # signed the app. The key is made in a private temporary folder, which is
  # deleted afterwards, and imported so that it can't be exported again (-x)
  # and only codesign may use it (-T). This is macOS's own openssl: its
  # PKCS#12 files are ones `security import` can read.
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
  cat > "$TMP/cert.cnf" <<EOF
[req]
prompt = no
distinguished_name = dn
x509_extensions = ext
[dn]
CN = $CERT
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
  PASS=$(/usr/bin/openssl rand -hex 16)
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>"$TMP/log" || { cat "$TMP/log" >&2; exit 1; }
  /usr/bin/openssl pkcs12 -export -name "$CERT" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -passout "pass:$PASS" -out "$TMP/id.p12"
  security import "$TMP/id.p12" -k ~/Library/Keychains/login.keychain-db -f pkcs12 -P "$PASS" -x -T /usr/bin/codesign
  # codesign needs your OK once to use the key. Ask for it now, by signing a
  # throwaway copy of a tool, rather than in the middle of the next build.
  echo "Added \"$CERT\" to your login keychain."
  echo "macOS now asks for your login password so codesign can use it:"
  echo "type it, then click Always Allow. (Allow, or Return, only lasts one signing.)"
  cp /usr/bin/true "$TMP/probe"
  codesign --force --sign "$CERT" "$TMP/probe" 2>/dev/null ||
    { echo "codesign wasn't allowed to use it: the next build will ask again" >&2; exit 1; }
  echo "Done. Builds now sign with it."
  exit
fi

APP=build/ShyDock.app
ARCH=$(uname -m)
SDK=$(xcrun --show-sdk-path)
FLAGS=(-O -swift-version 5 -target "$ARCH-apple-macos13.0" -sdk "$SDK")

# Some Command Line Tools installs leave a stale usr/include/swift/module.modulemap
# beside bridging.modulemap, and every Swift build then fails with
# "redefinition of module 'SwiftBridging'". Hide the stale copy from the compiler
# (nothing on disk changes). The real fix: sudo rm that module.modulemap.
STALE="$(dirname "$(dirname "$(xcrun -f swiftc)")")/include/swift/module.modulemap"
if [[ -f "$STALE" && -f "${STALE:h}/bridging.modulemap" ]]; then
  mkdir -p build/vfs
  : > build/vfs/empty.modulemap
  cat > build/vfs/overlay.yaml <<EOF
{ "version": 0, "case-sensitive": "false", "roots": [
  { "type": "file", "name": "$STALE", "external-contents": "$PWD/build/vfs/empty.modulemap" } ] }
EOF
  FLAGS+=(-vfsoverlay build/vfs/overlay.yaml -Xcc -ivfsoverlay -Xcc "$PWD/build/vfs/overlay.yaml")
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/Info.plist"
swiftc "${FLAGS[@]}" Sources/*.swift -o "$APP/Contents/MacOS/ShyDock"

# Sign with a lasting identity, so Accessibility permission survives rebuilds:
# $SIGN_IDENTITY if set, else the certificate `./build.sh cert` makes, else an
# Apple Development or Developer ID one. With none of them, sign ad-hoc.
IDENTITY=${SIGN_IDENTITY:-}
NAME=$IDENTITY
if [[ -z $IDENTITY ]]; then
  IDENTITY=$(security find-identity -p codesigning 2>/dev/null | awk -v n="\"$CERT\"" 'index($0, n) && !h {h = $2} END {print h}')
  NAME=${IDENTITY:+$CERT}
fi
if [[ -z $IDENTITY ]]; then
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID/ && !n {n = $2} END {print n}')
  NAME=$IDENTITY
fi
codesign --force --sign "${IDENTITY:--}" --identifier dev.shydock.ShyDock "$APP" >/dev/null
echo "Built $APP (signed: ${NAME:-ad-hoc})"

case "${1:-}" in
  run)
    SHYDOCK_DEBUG=1 "$APP/Contents/MacOS/ShyDock"
    ;;
  install)
    DEST=/Applications
    [[ -w $DEST ]] || DEST=~/Applications
    mkdir -p "$DEST"
    pkill -x ShyDock 2>/dev/null && sleep 1 || true
    rm -rf "$DEST/ShyDock.app"
    cp -R "$APP" "$DEST/"
    open "$DEST/ShyDock.app"
    echo "Installed to $DEST/ShyDock.app and opened it"
    ;;
esac
