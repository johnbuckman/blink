#!/bin/bash
# Build Blink, sign it with the Developer ID and install it in /Applications/AI Apps.
#   ./build.sh            build + sign + install
#   NOTARIZE=1 ./build.sh also notarize and staple (needed only to share the app)
set -e
cd "$(dirname "$0")"

APP_NAME="Blink"
EXE="Blink"
BUNDLE_ID="com.decentespresso.blink"
VERSION="1.5.2"
DEST="${BLINK_DEST:-$( [ -d "/Applications/AI Apps" ] && echo "/Applications/AI Apps" || echo /Applications )}"
# The first Developer ID in the keychain (or set BLINK_IDENTITY); ad-hoc signing if there is none.
IDENTITY="${BLINK_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)}"
IDENTITY="${IDENTITY:--}"
NOTARY_PROFILE="${BLINK_NOTARY_PROFILE:-}"   # a `notarytool store-credentials` profile name

echo "== Building =="
swift build -c release --arch arm64
# Ask SwiftPM where it put the products: newer toolchains moved them (.build/out/Products/Release),
# and a stale copy in the old folder would otherwise be packaged without complaint.
BIN="$(swift build -c release --arch arm64 --show-bin-path)/$EXE"
[ -f "$BIN" ] || { echo "No $EXE at $BIN" >&2; exit 1; }

# The STEP reader: a helper built from OpenCASCADE (run tools/build-occt.sh once first).
# Without it Blink still opens STEP through FreeCAD, if that's installed.
STEP_HELPER=.build/blink-step
OCCT=.occt/install
if [ -d "$OCCT/lib" ]; then
    if [ ! -x "$STEP_HELPER" ] || [ tools/blink-step.cpp -nt "$STEP_HELPER" ]; then
        echo "== Building blink-step (OpenCASCADE) =="
        clang++ -std=c++17 -O2 -arch arm64 -mmacosx-version-min=14.0 -I"$OCCT/include/opencascade" \
            tools/blink-step.cpp "$OCCT"/lib/libTK*.a -framework Foundation -framework AppKit -dead_strip -o "$STEP_HELPER"
        strip -x "$STEP_HELPER"
    fi
    cp "$STEP_HELPER" "$(dirname "$BIN")/blink-step"     # for runs straight from .build
else
    echo "(no OpenCASCADE in $OCCT: STEP files will need FreeCAD; run tools/build-occt.sh)"
    STEP_HELPER=
fi

APP="$APP_NAME.app"
echo "== Assembling $APP =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/$EXE"
cp "$(dirname "$BIN")/libBlinkViewers.dylib" "$APP/Contents/Frameworks/"
strip -x "$APP/Contents/MacOS/$EXE" "$APP/Contents/Frameworks/libBlinkViewers.dylib"
cp Resources/Blink.icns "$APP/Contents/Resources/"
cp Resources/*.hdr "$APP/Contents/Resources/"   # STL lighting panoramas (CC0, Poly Haven)
if [ -n "$STEP_HELPER" ]; then
    mkdir -p "$APP/Contents/Helpers"
    cp "$STEP_HELPER" "$APP/Contents/Helpers/blink-step"
fi

doctype() {  # name, then UTIs
    local name="$1"; shift
    echo "<dict><key>CFBundleTypeName</key><string>$name</string>"
    echo "<key>CFBundleTypeRole</key><string>Viewer</string>"
    echo "<key>LSHandlerRank</key><string>Alternate</string>"
    echo "<key>LSItemContentTypes</key><array>"
    for t in "$@"; do echo "<string>$t</string>"; done
    echo "</array></dict>"
}

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>       <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>        <string>$BUNDLE_ID</string>
    <key>CFBundleVersion</key>           <string>$VERSION</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleExecutable</key>        <string>$EXE</string>
    <key>CFBundleIconFile</key>          <string>Blink</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>LSMinimumSystemVersion</key>    <string>14.0</string>
    <key>NSHighResolutionCapable</key>   <true/>
    <key>NSSupportsAutomaticTermination</key><false/>
    <key>NSHumanReadableCopyright</key>  <string>GPL-3.0 · github.com/johnbuckman/blink</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        $(doctype Image public.image)
        $(doctype PDF com.adobe.pdf)
        $(doctype CSV public.comma-separated-values-text public.tab-separated-values-text)
        $(doctype Email com.apple.mail.email com.apple.mail.emlx)
        $(doctype Spreadsheet org.openxmlformats.spreadsheetml.sheet com.microsoft.excel.xls)
        $(doctype GPX com.topografix.gpx com.apple.dt.document.gpx)
        $(doctype Movie public.movie)
        $(doctype Audio public.audio)
        $(doctype Markdown net.daringfireball.markdown)
        $(doctype Text public.plain-text)
        $(doctype Word public.rtf com.microsoft.word.doc org.openxmlformats.wordprocessingml.document)
        $(doctype Source com.netscape.javascript-source org.tcl.tcl-source com.aolserver.adp)
        $(doctype "3D Model" public.standard-tesselated-geometry-format com.microsoft.3mf com.clari3d.3mf org.iso.step public.geometry-definition-format)
    </array>
    <key>UTImportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>com.microsoft.3mf</string>
            <key>UTTypeDescription</key><string>3MF 3D model</string>
            <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.3d-content</string></array>
            <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>3mf</string></array></dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key><string>org.iso.step</string>
            <key>UTTypeDescription</key><string>STEP CAD model</string>
            <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.3d-content</string></array>
            <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>step</string><string>stp</string><string>p21</string></array></dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key><string>com.topografix.gpx</string>
            <key>UTTypeDescription</key><string>GPS Exchange file</string>
            <key>UTTypeConformsTo</key><array><string>public.xml</string></array>
            <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>gpx</string></array></dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key><string>net.daringfireball.markdown</string>
            <key>UTTypeDescription</key><string>Markdown document</string>
            <key>UTTypeConformsTo</key><array><string>public.plain-text</string></array>
            <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>md</string><string>markdown</string></array></dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key><string>org.tcl.tcl-source</string>
            <key>UTTypeDescription</key><string>Tcl script</string>
            <key>UTTypeConformsTo</key><array><string>public.script</string><string>public.plain-text</string></array>
            <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>tcl</string></array></dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key><string>com.aolserver.adp</string>
            <key>UTTypeDescription</key><string>AOLserver dynamic page</string>
            <key>UTTypeConformsTo</key><array><string>public.source-code</string><string>public.plain-text</string></array>
            <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>adp</string></array></dict>
        </dict>
    </array>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "== Signing =="
codesign --force --options runtime --timestamp=$( [ "$IDENTITY" = - ] && echo none || echo http://timestamp.apple.com/ts01 ) --sign "$IDENTITY" "$APP/Contents/Frameworks/libBlinkViewers.dylib"
if [ -x "$APP/Contents/Helpers/blink-step" ]; then
    codesign --force --options runtime --timestamp=$( [ "$IDENTITY" = - ] && echo none || echo http://timestamp.apple.com/ts01 ) --sign "$IDENTITY" "$APP/Contents/Helpers/blink-step"
fi
codesign --force --options runtime --timestamp=$( [ "$IDENTITY" = - ] && echo none || echo http://timestamp.apple.com/ts01 ) --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"

if [ -n "$NOTARIZE" ]; then
    [ -n "$NOTARY_PROFILE" ] || { echo "set BLINK_NOTARY_PROFILE"; exit 1; }
    echo "== Notarizing =="
    ditto -c -k --keepParent "$APP" Blink.zip
    xcrun notarytool submit Blink.zip --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    rm Blink.zip
    # The download: the stapled app, zipped for a GitHub release.
    ditto -c -k --keepParent "$APP" "Blink-$VERSION.zip"
    echo "Release zip: Blink-$VERSION.zip"
fi

echo "== Installing to $DEST =="
mkdir -p "$DEST"
pkill -x "$EXE" 2>/dev/null || true
rm -rf "$DEST/$APP"
cp -R "$APP" "$DEST/"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST/$APP"
# The `blink` command (blink render …), when installing into Applications.
case "$DEST" in
    /Applications*)
        if [ -w /usr/local/bin ]; then
            sed "s|/Applications/AI Apps/Blink.app|$DEST/$APP|" tools/blink > /usr/local/bin/blink
            chmod +x /usr/local/bin/blink
            echo "Command: /usr/local/bin/blink"
        fi ;;
esac
echo "Done: $DEST/$APP"
