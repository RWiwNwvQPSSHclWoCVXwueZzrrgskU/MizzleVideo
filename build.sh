#!/bin/bash
# Builds "Mizzle Video.app" (and Mizzle Video.zip for sharing) next to this script.
# Needs the Xcode command line tools, the same ones that build Mizzle.
#
# Optional: put a file called AppIcon.icns (or Mizzle.icns) here and it becomes the Dock icon.
# Other video formats (mkv, avi, webm and more) need VLCKit:
# OPTIONAL: playing mkv, avi, webm, wmv, flv and other formats macOS can't play.
#   Mizzle Video uses VLCKit (VideoLAN's player engine) for those. To turn it on:
#     1. Download VLCKit for macOS from VideoLAN (https://code.videolan.org/videolan/VLCKit , or the
#        "cocoapods/prod" folder on download.videolan.org: get the newest file named VLCKit-3.x.x-....tar.xz).
#     2. Unpack it (double-click the .tar.xz) and drop the unpacked folder, or just VLCKit.framework,
#        into this folder, next to Video.swift. (If you only have the VLCKit source folder, VLCKit-master,
#        put that here instead: the script reads Packaging/VLCKit.json in it and downloads the built version.)
#     3. Run this script. It finds VLCKit.framework by itself, builds it into the app, and says so.
#   Without it the app still builds and works; only those extra formats are unavailable.
#
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Mizzle Video"
EXEC_NAME="MizzleVideo"
BUNDLE_ID="com.example.MizzleVideo"
SOURCES=(main.swift Video.swift Scrub.swift FastPlayer.swift FFWDEngine.swift FileInfo.swift Outputs.swift FullScreen.swift)
VERSION="1.5.1"
MIN_MACOS="13.0"

for f in "${SOURCES[@]}"; do
    if [ ! -f "$f" ]; then echo "Error: $f not found next to this script." >&2; exit 1; fi
done

VLC_FW=""
VLC_FW=""
if [ -d "VLCKit.framework" ]; then
    VLC_FW="VLCKit.framework"
else
    VLC_FW="$(find . -maxdepth 6 -type d -name VLCKit.framework \
        -not -path "*ios*" -not -path "*tvos*" -not -path "*xros*" -not -path "*.app/*" 2>/dev/null | head -1 || true)"
fi

# If you only have VLCKit's source folder (VLCKit-master), its Packaging/VLCKit.json lists the ready-built
# download. Fetch the newest one once (kept in .vlc_download so it is not downloaded again).
if [ -z "$VLC_FW" ]; then
    JSON="$(find . -maxdepth 4 -name VLCKit.json -path "*Packaging*" 2>/dev/null | head -1 || true)"
    if [ -n "$JSON" ]; then
        URL="$(grep -o '"[0-9][^"]*" *: *"https[^"]*"' "$JSON" | sed 's/"\([^"]*\)" *: *"\(.*\)"/\1 \2/' | sort -V | tail -1 | cut -d' ' -f2 || true)"
        if [ -n "$URL" ]; then
            echo "Downloading VLCKit (one time): $URL"
            mkdir -p .vlc_download
            if [ ! -f ".vlc_download/vlckit.tar.xz" ]; then
                curl -L --fail -o ".vlc_download/vlckit.tar.xz" "$URL" || rm -f ".vlc_download/vlckit.tar.xz"
            fi
            if [ -f ".vlc_download/vlckit.tar.xz" ]; then
                tar -xf ".vlc_download/vlckit.tar.xz" -C ".vlc_download" || echo "  Could not unpack the download."
                VLC_FW="$(find .vlc_download -maxdepth 6 -type d -name VLCKit.framework \
                    -not -path "*ios*" -not -path "*tvos*" -not -path "*xros*" 2>/dev/null | head -1 || true)"
            else
                echo "  The download failed. Check your internet connection and try again."
            fi
        fi
    fi
fi
# Also look in the folder that builds Mizzle, so VLCKit need not be copied again.
if [ -z "$VLC_FW" ] && [ -d "$HOME/Desktop/Github" ]; then
    VLC_FW="$(find "$HOME/Desktop/Github" -maxdepth 6 -type d -name VLCKit.framework \
        -not -path "*ios*" -not -path "*tvos*" -not -path "*xros*" -not -path "*.app/*" 2>/dev/null | head -1 || true)"
fi

# An app that was built with VLCKit has all of it inside, so one that is already installed will do.
if [ -z "$VLC_FW" ]; then
    for app in "/Applications/Mizzle Video.app" "$HOME/Applications/Mizzle Video.app" "/Applications/Mizzle.app" "$HOME/Applications/Mizzle.app"; do
        if [ -e "$app/Contents/Frameworks/VLCKit.framework/Headers/VLCKit.h" ]; then
            echo "Copying VLCKit from $app..."
            ditto "$app/Contents/Frameworks/VLCKit.framework" "VLCKit.framework"
            VLC_FW="VLCKit.framework"
            break
        fi
    done
fi

ARCHS=(arm64 x86_64)
EXTRA=()
if [ -n "$VLC_FW" ]; then
    VLC_FW="$(cd "$(dirname "$VLC_FW")" && pwd)/$(basename "$VLC_FW")"
    echo "Found VLCKit: $VLC_FW"
    xattr -cr "$VLC_FW" 2>/dev/null || true
    FW_ARCHS="$(lipo -archs "$VLC_FW/VLCKit" 2>/dev/null || echo "")"
    echo "  VLCKit architectures: ${FW_ARCHS:-unknown}"
    ARCHS=()
    case "$FW_ARCHS" in *arm64*) ARCHS+=(arm64) ;; esac
    case "$FW_ARCHS" in *x86_64*) ARCHS+=(x86_64) ;; esac
    if [ "${#ARCHS[@]}" -eq 0 ]; then
        echo "  Could not read VLCKit, building without it."
        VLC_FW=""
        ARCHS=(arm64 x86_64)
    else
        EXTRA=(-F "$(dirname "$VLC_FW")" -Xlinker -rpath -Xlinker "@executable_path/../Frameworks")
    fi
else
    echo "VLCKit not found: building without mkv/avi/webm support (see the notes at the top of this script)."
fi
rm -rf .build_tmp
mkdir -p .build_tmp

for arch in "${ARCHS[@]}"; do
    echo "Compiling for $arch (this takes a minute)..."
    swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN_MACOS" \
        ${EXTRA[@]+"${EXTRA[@]}"} \
        "${SOURCES[@]}" -o ".build_tmp/$EXEC_NAME-$arch"
done

# Only now that everything compiled: a failed build leaves the last working app in place.
echo "Replacing the old build..."
rm -rf "$APP_NAME.app" "$APP_NAME.zip"

echo "Creating the app..."
mkdir -p "$APP_NAME.app/Contents/MacOS" "$APP_NAME.app/Contents/Resources"
if [ "${#ARCHS[@]}" -eq 2 ]; then
    lipo -create ".build_tmp/$EXEC_NAME-arm64" ".build_tmp/$EXEC_NAME-x86_64" \
        -output "$APP_NAME.app/Contents/MacOS/$EXEC_NAME"
else
    cp ".build_tmp/$EXEC_NAME-${ARCHS[0]}" "$APP_NAME.app/Contents/MacOS/$EXEC_NAME"
    echo "  (built for ${ARCHS[0]} only, because that is all this VLCKit contains)"
fi

if [ -n "$VLC_FW" ]; then
    echo "Adding VLCKit to the app..."
    mkdir -p "$APP_NAME.app/Contents/Frameworks"
    ditto "$VLC_FW" "$APP_NAME.app/Contents/Frameworks/VLCKit.framework"
fi

# --- app icon (optional) ---------------------------------------------------------------------
ICON_PLIST=""
for cand in "AppIcon.icns" "Mizzle.icns"; do
    if [ -f "$cand" ]; then
        echo "Adding app icon ($cand)..."
        cp "$cand" "$APP_NAME.app/Contents/Resources/AppIcon.icns"
        ICON_PLIST="    <key>CFBundleIconFile</key>
    <string>AppIcon</string>"
        break
    fi
done

echo "Writing Info.plist..."
cat > "$APP_NAME.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>
    <string>$EXEC_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>9</string>
$ICON_PLIST
    <key>LSMinimumSystemVersion</key>
    <string>$MIN_MACOS</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

echo "Signing (ad-hoc, no Apple Developer account needed)..."
if [ -n "$VLC_FW" ]; then codesign --force --deep --sign - "$APP_NAME.app/Contents/Frameworks/VLCKit.framework"; fi
codesign --force --deep --sign - "$APP_NAME.app"

echo "Zipping for sharing..."
ditto -c -k --keepParent "$APP_NAME.app" "$APP_NAME.zip"
rm -rf .build_tmp

echo
echo "Done."
echo "  App: $(pwd)/$APP_NAME.app"
echo "  Zip: $(pwd)/$APP_NAME.zip  (send this to other people)"
if [ -n "$VLC_FW" ]; then echo "  Other video formats: ON (VLCKit included)"; else echo "  Other video formats: off (no VLCKit found)"; fi
if [ "${1:-}" != "--no-open" ]; then
    # A copy that is still running would only be brought to the front, so quit it first (asking nicely, so it
    # saves your place in the video; after 5 seconds it is stopped).
    if pgrep -x "$EXEC_NAME" >/dev/null; then
        echo "Quitting the copy of $APP_NAME that is running..."
        osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            pgrep -x "$EXEC_NAME" >/dev/null || break
            sleep 0.5
        done
        pkill -x "$EXEC_NAME" || true
        sleep 0.5
    fi
    open "$APP_NAME.app"
fi
