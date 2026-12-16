#!/bin/zsh
# Builds ShyDock.app into ./build.
#   ./build.sh           build
#   ./build.sh run       build, then run it in this terminal with debug logging
#   ./build.sh install   build, then copy it to /Applications (or ~/Applications)
# ARCHS="arm64 x86_64" ./build.sh  builds a universal binary (default: this Mac's arch)
set -euo pipefail
cd "${0:A:h}"

APP=build/ShyDock.app
ARCH_LIST=(${=ARCHS:-$(uname -m)})
SDK=$(xcrun --show-sdk-path)
FLAGS=(-O -swift-version 5 -sdk "$SDK")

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
SLICES=()
for ARCH in $ARCH_LIST; do
  swiftc "${FLAGS[@]}" -target "$ARCH-apple-macos13.0" Sources/*.swift -o "build/ShyDock-$ARCH"
  SLICES+=("build/ShyDock-$ARCH")
done
lipo -create "${SLICES[@]}" -output "$APP/Contents/MacOS/ShyDock"
rm -f "${SLICES[@]}"

# Sign with a real identity if there is one (Accessibility permission then
# survives rebuilds); otherwise ad-hoc.
IDENTITY=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID/ {print $2; exit}')}
codesign --force --sign "${IDENTITY:--}" --identifier dev.shydock.ShyDock "$APP" >/dev/null
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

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
