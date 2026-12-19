#!/usr/bin/env bash
set -euo pipefail

# Build CustomLauncher.dylib for iOS ARM64 (Xcode / macOS) and optionally repack an existing GTAV iOS IPA.
# Usage:
#   ./scripts/build-and-repack-ipa.sh [path/to/GTA5_final_fix.ipa] [output.ipa] [AppDisplayName] [BundleID]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_DIR="${PROJECT_DIR}/build"
DYLIB_OUT="${BUILD_DIR}/CustomLauncher.dylib"

BASE_IPA="${1:-}"
OUT_IPA="${2:-${BUILD_DIR}/CustomGTAV-Launcher-unsigned.ipa}"
APP_NAME="${3:-GTA V Custom}"
BUNDLE_ID="${4:-com.custom.gtav.launcher}"

mkdir -p "${BUILD_DIR}"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "[1/4] Compiling CustomLauncher.mm -> ${DYLIB_OUT}"
xcrun --sdk iphoneos clang++ \
  -arch arm64 \
  -isysroot "${SDK_PATH}" \
  -miphoneos-version-min=15.0 \
  -dynamiclib \
  -fobjc-arc \
  -O2 \
  -Wall -Wextra \
  -install_name "@rpath/CustomLauncher.dylib" \
  -framework UIKit \
  -framework Foundation \
  -framework WebKit \
  -framework UniformTypeIdentifiers \
  -o "${DYLIB_OUT}" \
  "${PROJECT_DIR}/src/CustomLauncher.mm"

echo "[OK] Built ${DYLIB_OUT}"
codesign --force --sign - "${DYLIB_OUT}"
file "${DYLIB_OUT}"

if [[ -z "${BASE_IPA}" ]]; then
  echo "No base IPA supplied. Dylib build finished at: ${DYLIB_OUT}"
  exit 0
fi

WORK_DIR="${BUILD_DIR}/ipa_work"
rm -rf "${WORK_DIR}"
mkdir -p "${WORK_DIR}"

echo "[2/4] Extracting base engine IPA: ${BASE_IPA}"
unzip -q "${BASE_IPA}" -d "${WORK_DIR}"
rm -rf "${WORK_DIR}/__MACOSX"

APP_DIR="${WORK_DIR}/Payload/GTAV.app"
if [[ ! -d "${APP_DIR}" ]]; then
  echo "Error: Payload/GTAV.app not found inside ${BASE_IPA}" >&2
  exit 1
fi

echo "[3/4] Injecting @rpath/CustomLauncher.dylib & bundling FiveM-style NUI"
cp "${DYLIB_OUT}" "${APP_DIR}/Frameworks/CustomLauncher.dylib"
if [[ -d "${PROJECT_DIR}/nui" ]]; then
  rm -rf "${APP_DIR}/custom-nui"
  cp -R "${PROJECT_DIR}/nui" "${APP_DIR}/custom-nui"
fi
python3 "${SCRIPT_DIR}/inject_dylib.py" "${APP_DIR}/GTA5" "@rpath/CustomLauncher.dylib"

# Update Info.plist for custom launcher branding and guaranteed iOS Files access
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName ${APP_NAME}" "${APP_DIR}/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName ${APP_NAME}" "${APP_DIR}/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${BUNDLE_ID}" "${APP_DIR}/Info.plist"
/usr/libexec/PlistBuddy -c "Set :UIFileSharingEnabled true" "${APP_DIR}/Info.plist" || true
/usr/libexec/PlistBuddy -c "Set :LSSupportsOpeningDocumentsInPlace true" "${APP_DIR}/Info.plist" || true

# Ensure Unix executable permissions on main binary and all dylibs
chmod 755 "${APP_DIR}/GTA5" "${APP_DIR}/Frameworks/"*.dylib

# Remove old bundle signature and ad-hoc sign patched binaries so __LINKEDIT & LC_CODE_SIGNATURE are 100% valid
rm -rf "${APP_DIR}/_CodeSignature"
codesign --force --sign - "${APP_DIR}/Frameworks/CustomLauncher.dylib"
codesign --force --sign - "${APP_DIR}/GTA5"
codesign --verify --strict "${APP_DIR}/GTA5"
otool -L "${APP_DIR}/GTA5" | grep -E "CustomLauncher|libgtacompat"

echo "[4/4] Packaging unsigned IPA -> ${OUT_IPA}"
rm -f "${OUT_IPA}"
(cd "${WORK_DIR}" && zip -qry "${OUT_IPA}" Payload)

echo "[DONE] Unsigned IPA created: ${OUT_IPA}"
echo "Install with Sideloadly / AltStore / SideStore / TrollStore, then place your downloaded GTAV folder in:"
echo "  Files > On My iPhone > ${APP_NAME} > GTAV"
