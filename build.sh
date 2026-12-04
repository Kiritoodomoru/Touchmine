#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="Touchmine"
BUILD_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
BRIDGING_HEADER="${ROOT_DIR}/Sources/TouchLyrics/Bridging/TouchLyrics-Bridging-Header.h"
INFO_PLIST="${ROOT_DIR}/Resources/Info.plist"
APP_ICON="${ROOT_DIR}/Resources/AppIcon.icns"

MIN_MACOS="13.0"
HOST_ARCH="$(uname -m)"
ARCH_MODE="universal"
SDK_PATH="$(xcrun --show-sdk-path)"
OPT_FLAGS=(-O -whole-module-optimization)
RUN_AFTER_BUILD=false
RUN_TESTS=false
CREATE_DMG=false
INSTALL_APP=false

while [ "$#" -gt 0 ]; do
    case "$1" in
        --debug)
            OPT_FLAGS=(-Onone -g)
            shift
            ;;
        --run)
            RUN_AFTER_BUILD=true
            shift
            ;;
        --test)
            RUN_TESTS=true
            shift
            ;;
        --dmg)
            CREATE_DMG=true
            shift
            ;;
        --install)
            INSTALL_APP=true
            shift
            ;;
        --arch)
            ARCH_MODE="${2:-universal}"
            shift 2
            ;;
        -h|--help)
            cat <<EOF
Usage: ./build.sh [options]

Options:
  --arch <mode>   Target architecture: universal (default), arm64, or x86_64
  --debug         Build with debug symbols and no optimization
  --install       Install Touchmine.app into /Applications
  --run           Launch Touchmine.app after compiling (or installing)
  --test          Compile and run unit tests (host arch: ${HOST_ARCH})
  --dmg           Package a drag-and-drop Touchmine .dmg installer
  -h,--help       Show this help message
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

mkdir -p "${BUILD_DIR}"

if [ "$RUN_TESTS" = true ]; then
    TEST_TRIPLE="${HOST_ARCH}-apple-macos${MIN_MACOS}"
    echo "==> Compiling unit tests (${TEST_TRIPLE})..."
    TEST_BIN="${BUILD_DIR}/TouchLyricsTests"
    swiftc \
        -target "${TEST_TRIPLE}" \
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
        "${ROOT_DIR}/Sources/TouchLyrics/Services/UpdateService.swift" \
        "${ROOT_DIR}/Sources/TouchLyrics/UI/BeatWaveView.swift" \
        "${ROOT_DIR}/Tests/TouchLyricsTests.swift" \
        -o "${TEST_BIN}"
    echo "==> Running unit tests..."
    "${TEST_BIN}"
    exit 0
fi

SWIFT_SOURCES=(
    "${ROOT_DIR}/Sources/TouchLyrics/Models/NowPlayingTrack.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Models/LyricLine.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/LRCParser.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/LRCLIBService.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/ArtworkService.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/AudioSpectrumAnalyzer.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/NowPlayingMonitor.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/LyricsSyncController.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/Services/UpdateService.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/UI/BeatWaveView.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/UI/SyncOffsetHUD.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/UI/TouchBarPillView.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/UI/TouchBarManager.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/AppDelegate.swift"
    "${ROOT_DIR}/Sources/TouchLyrics/main.swift"
)

compile_slice() {
    local arch="$1"
    local out_bin="$2"
    local triple="${arch}-apple-macos${MIN_MACOS}"
    echo "==> Compiling ${APP_NAME} slice (${triple})..."
    swiftc \
        -target "${triple}" \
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
        -o "${out_bin}"
}

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

case "${ARCH_MODE}" in
    universal)
        ARM_BIN="${BUILD_DIR}/${APP_NAME}-arm64"
        X64_BIN="${BUILD_DIR}/${APP_NAME}-x86_64"
        compile_slice "arm64" "${ARM_BIN}"
        compile_slice "x86_64" "${X64_BIN}"
        echo "==> Combining arm64 + x86_64 into Universal binary..."
        lipo -create "${ARM_BIN}" "${X64_BIN}" -output "${MACOS_DIR}/${APP_NAME}"
        rm -f "${ARM_BIN}" "${X64_BIN}"
        ;;
    arm64|x86_64)
        compile_slice "${ARCH_MODE}" "${MACOS_DIR}/${APP_NAME}"
        ;;
    *)
        echo "Unsupported --arch mode: ${ARCH_MODE} (expected universal, arm64, or x86_64)" >&2
        exit 1
        ;;
esac

cp "${INFO_PLIST}" "${CONTENTS_DIR}/Info.plist"
if [ -f "${APP_ICON}" ]; then
    cp "${APP_ICON}" "${RESOURCES_DIR}/AppIcon.icns"
fi
printf "APPL????" > "${CONTENTS_DIR}/PkgInfo"

# Ad-hoc codesign so macOS launches the bundle cleanly without linker/signature warnings.
if command -v codesign >/dev/null 2>&1; then
    codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null 2>&1 || true
fi

echo "==> Built (${ARCH_MODE}): ${APP_BUNDLE}"
echo "    Launch with: open \"${APP_BUNDLE}\""

if [ "$INSTALL_APP" = true ]; then
    INSTALL_DEST="/Applications/${APP_NAME}.app"
    echo "==> Installing to ${INSTALL_DEST}..."
    rm -rf "${INSTALL_DEST}"
    cp -R "${APP_BUNDLE}" "${INSTALL_DEST}"
    echo "==> Installed: ${INSTALL_DEST}"
fi

if [ "$CREATE_DMG" = true ]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${INFO_PLIST}")"
    DMG_STAGE="${BUILD_DIR}/dmg-stage"
    DMG_PATH="${BUILD_DIR}/Touchmine-v${VERSION}-${ARCH_MODE}.dmg"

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
    if [ "$INSTALL_APP" = true ]; then
        echo "==> Launching /Applications/${APP_NAME}.app..."
        open "/Applications/${APP_NAME}.app"
    else
        echo "==> Launching ${APP_NAME}.app..."
        open "${APP_BUNDLE}"
    fi
fi
