#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="TouchLyrics"
BUILD_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
BRIDGING_HEADER="${ROOT_DIR}/Sources/TouchLyrics/Bridging/TouchLyrics-Bridging-Header.h"
INFO_PLIST="${ROOT_DIR}/Resources/Info.plist"

TARGET_TRIPLE="arm64-apple-macos15.0"
SDK_PATH="$(xcrun --show-sdk-path)"
OPT_FLAGS=(-O -whole-module-optimization)
RUN_AFTER_BUILD=false
RUN_TESTS=false
CREATE_DMG=false

for arg in "$@"; do
    case "$arg" in
        --debug)
            OPT_FLAGS=(-Onone -g)
            ;;
        --run)
            RUN_AFTER_BUILD=true
            ;;
        --test)
            RUN_TESTS=true
            ;;
        --dmg)
            CREATE_DMG=true
            ;;
        -h|--help)
            cat <<EOF
Usage: ./build.sh [options]

Options:
  --debug   Build with debug symbols and no optimization
  --run     Launch build/TouchLyrics.app after compiling
  --test    Compile and run unit tests
  --dmg     Package a drag-and-drop Touchmine .dmg installer
  -h,--help Show this help message
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

mkdir -p "${BUILD_DIR}"

if [ "$RUN_TESTS" = true ]; then
    echo "==> Compiling unit tests (${TARGET_TRIPLE})..."
    TEST_BIN="${BUILD_DIR}/TouchLyricsTests"
    swiftc \
        -target "${TARGET_TRIPLE}" \
        -sdk "${SDK_PATH}" \
        -Onone -g \
        -framework AppKit \
        -framework Foundation \
        -framework QuartzCore \
        -framework CoreAudio \
        -framework Accelerate \
        "${ROOT_DIR}/Sources/TouchLyrics/Models/NowPlayingTrack.swift" \
        "${ROOT_DIR}/Sources/TouchLyrics/Models/LyricLine.swift" \
        "${ROOT_DIR}/Sources/TouchLyrics/Services/LRCParser.swift" \
        "${ROOT_DIR}/Sources/TouchLyrics/Services/LRCLIBService.swift" \
        "${ROOT_DIR}/Sources/TouchLyrics/Services/AudioSpectrumAnalyzer.swift" \
        "${ROOT_DIR}/Sources/TouchLyrics/Services/NowPlayingMonitor.swift" \
        "${ROOT_DIR}/Sources/TouchLyrics/UI/BeatWaveView.swift" \
        "${ROOT_DIR}/Tests/TouchLyricsTests.swift" \
        -o "${TEST_BIN}"
    echo "==> Running unit tests..."
    "${TEST_BIN}"
    exit 0
fi

echo "==> Building ${APP_NAME}.app for ${TARGET_TRIPLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

SWIFT_SOURCES=(
    "${ROOT_DIR}/Sources/TouchLyrics/Models/NowPlayingTrack.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Models/LyricLine.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/LRCParser.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/LRCLIBService.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/ArtworkService.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/AudioSpectrumAnalyzer.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/NowPlayingMonitor.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/LyricsSyncController.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/UI/BeatWaveView.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/UI/SyncOffsetHUD.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/UI/TouchBarPillView.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/UI/TouchBarManager.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/AppDelegate.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/main.swift"
)

swiftc \
    -target "${TARGET_TRIPLE}" \
    -sdk "${SDK_PATH}" \
    "${OPT_FLAGS[@]}" \
    -import-objc-header "${BRIDGING_HEADER}" \
    -F "${SDK_PATH}/System/Library/PrivateFrameworks" \
    -framework AppKit \
    -framework Foundation \
    -framework QuartzCore \
    -framework CoreAudio \
    -framework Accelerate \
    -framework DFRFoundation \
    "${SWIFT_SOURCES[@]}" \
    -o "${MACOS_DIR}/${APP_NAME}"

cp "${INFO_PLIST}" "${CONTENTS_DIR}/Info.plist"
printf "APPL????" > "${CONTENTS_DIR}/PkgInfo"

# Ad-hoc codesign so macOS launches the bundle cleanly without linker/signature warnings.
if command -v codesign >/dev/null 2>&1; then
    codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null 2>&1 || true
fi

echo "==> Built: ${APP_BUNDLE}"
echo "    Launch with: open \"${APP_BUNDLE}\""

if [ "$CREATE_DMG" = true ]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${INFO_PLIST}")"
    DMG_STAGE="${BUILD_DIR}/dmg-stage"
    DMG_PATH="${BUILD_DIR}/Touchmine-v${VERSION}-arm64.dmg"

    echo "==> Packaging drag-and-drop installer: ${DMG_PATH}..."
    rm -rf "${DMG_STAGE}" "${DMG_PATH}"
    mkdir -p "${DMG_STAGE}"
    cp -R "${APP_BUNDLE}" "${DMG_STAGE}/${APP_NAME}.app"
    ln -s /Applications "${DMG_STAGE}/Applications"

    hdiutil create \
        -volname "Touchmine" \
        -srcfolder "${DMG_STAGE}" \
        -ov \
        -format UDZO \
        "${DMG_PATH}" >/dev/null

    rm -rf "${DMG_STAGE}"
    echo "==> Created DMG: ${DMG_PATH}"
fi

if [ "$RUN_AFTER_BUILD" = true ]; then
    echo "==> Launching ${APP_NAME}.app..."
    open "${APP_BUNDLE}"
fi
