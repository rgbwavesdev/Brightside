#!/bin/zsh
# Builds Brightside.app.
#   ./build.sh             build and install to ~/Applications
#   ./build.sh --package   build and pack a disk image in dist/ for sharing (doesn't install)
#
# Signing: with a "Developer ID Application" certificate in the keychain, every build is signed with it and
# the hardened runtime, so local builds behave like shared ones. Without one, builds are signed ad hoc,
# which is all a Mac needs to run an app it built itself.
# Packages are also notarized and stapled when a notarytool profile works. Save one in the login keychain:
#   xcrun notarytool store-credentials notary --apple-id <Apple Account> --team-id <Team ID> \
#     --keychain ~/Library/Keychains/login.keychain-db
set -e
cd "${0:A:h}"
MODE=install
case ${1:-} in
  "") ;;
  --package) MODE=package ;;
  *) echo "usage: $0 [--package]" >&2; exit 2 ;;
esac
mkdir -p build

APP="build/Brightside.app"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macos14 \
  Sources/*.swift -o "$APP/Contents/MacOS/Brightside"
cp Info.plist "$APP/Contents/Info.plist"

if [[ ! -f build/AppIcon.icns || Tools/make_icon.swift -nt build/AppIcon.icns ]]; then
  ICONSET=build/AppIcon.iconset
  rm -rf $ICONSET && mkdir -p $ICONSET
  swift Tools/make_icon.swift build/icon.png
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon.png --out $ICONSET/icon_${s}x${s}.png >/dev/null
    sips -z $((s*2)) $((s*2)) build/icon.png --out $ICONSET/icon_${s}x${s}@2x.png >/dev/null
  done
  iconutil -c icns $ICONSET -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp LICENSE "$APP/Contents/Resources/LICENSE"

IDENTITY=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)
if [[ -n $IDENTITY ]]; then
  # A secure timestamp needs Apple's server, so only packages, which notarization requires it for, get one.
  STAMP=--timestamp=none
  [[ $MODE == package ]] && STAMP=--timestamp
  codesign --force --options runtime $STAMP --sign "$IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"

if [[ $MODE == install ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/Brightside.app
  cp -R "$APP" ~/Applications/
  echo "Installed to ~/Applications/Brightside.app, signed with ${IDENTITY:-an ad-hoc signature}"
  exit 0
fi

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
NOTARY_PROFILE=${NOTARY_PROFILE:-notary}
# The login keychain file, not notarytool's default (the data protection keychain), where a saved profile
# once vanished within minutes.
NOTARY_KEYCHAIN=${NOTARY_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}
NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE" --keychain "$NOTARY_KEYCHAIN")

# notarize <file>: submits it to Apple's notary service, waits, and stops with Apple's log if it's rejected.
notarize() {
  echo "Notarizing ${1:t} (usually a few minutes)…"
  local out id
  out=$(xcrun notarytool submit "$1" $NOTARY_ARGS --wait 2>&1) || true
  id=$(print -r -- "$out" | sed -n 's/^ *id: //p' | head -1)
  if ! print -r -- "$out" | grep -q "status: Accepted"; then
    print -r -- "$out" >&2
    [[ -n $id ]] && xcrun notarytool log "$id" $NOTARY_ARGS >&2
    echo "Notarization of ${1:t} failed." >&2
    exit 1
  fi
}

# A brand-new account answers "No submission history.", so look for an error rather than the exit code.
NOTARIZE=0
if [[ -n $IDENTITY ]] && ! xcrun notarytool history $NOTARY_ARGS 2>&1 | grep -q "^Error"; then
  NOTARIZE=1
fi
if (( NOTARIZE )); then
  ditto -c -k --keepParent "$APP" build/Brightside-notarize.zip
  notarize build/Brightside-notarize.zip
  rm -f build/Brightside-notarize.zip
  xcrun stapler staple -q "$APP"
fi

DMG="dist/Brightside-$VERSION.dmg"   # no spaces: GitHub renames release files that have them
STAGE=build/dmg
rm -rf $STAGE && mkdir -p $STAGE dist
ditto "$APP" $STAGE/Brightside.app
ln -s /Applications $STAGE/Applications
rm -f "$DMG"
hdiutil create -volname Brightside -srcfolder $STAGE -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf $STAGE
[[ -n $IDENTITY ]] && codesign --sign "$IDENTITY" --timestamp "$DMG"
if (( NOTARIZE )); then
  notarize "$DMG"
  xcrun stapler staple -q "$DMG"
  echo "Packaged $DMG: signed with $IDENTITY, notarized and stapled"
else
  echo "Packaged $DMG: not notarized, so macOS asks whoever opens it to approve it in Privacy & Security"
fi
