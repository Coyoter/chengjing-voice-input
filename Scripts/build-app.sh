#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

APP_DISPLAY_NAME="澄境語音輸入法"
APP_VERSION="1.1.3"
SIGN_IDENTITY="${CHENGJING_SIGN_IDENTITY:--}"

DEV_DIR="${CHENGJING_DEVELOPER_DIR:-${DEVELOPER_DIR:-}}"
if [ -z "${DEV_DIR}" ] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  DEV_DIR="/Applications/Xcode.app/Contents/Developer"
fi

if [ -n "${DEV_DIR}" ] && [ -x "${DEV_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift" ]; then
  SWIFT_BIN="${DEV_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
  SWIFTC_BIN="${DEV_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
  SDK_PATH="${DEV_DIR}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
else
  SWIFT_BIN="$(xcrun --find swift)"
  SWIFTC_BIN="$(xcrun --find swiftc)"
  SDK_PATH="$(xcrun --show-sdk-path)"
fi

echo "==> 1. Building ChengjingNanoWorker (arm64, macOS 15.0, Metal embedded)..."
"${ROOT_DIR}/Scripts/build-worker.sh"
WORKER_BIN="${ROOT_DIR}/.build-worker/ChengjingNanoWorker"
if [ ! -x "${WORKER_BIN}" ]; then
  WORKER_BIN="${ROOT_DIR}/.build-worker/bin/ChengjingNanoWorker"
fi
if [ ! -x "${WORKER_BIN}" ]; then
  echo "Error: ChengjingNanoWorker binary not found" >&2
  exit 1
fi

echo "==> 2. Generating AppIcon.icns from vector source..."
mkdir -p "${ROOT_DIR}/Resources/AppIcon" "${ROOT_DIR}/.build"
"${SWIFTC_BIN}" -sdk "${SDK_PATH}" -O "${ROOT_DIR}/Scripts/generate-icon.swift" -o "${ROOT_DIR}/.build/generate-icon"
"${ROOT_DIR}/.build/generate-icon" "${ROOT_DIR}/Resources/AppIcon"

echo "==> 3. Building ChengjingVoiceApp (Release, arm64, macOS 15.0)..."
"${SWIFT_BIN}" build -c release --arch arm64 --product ChengjingVoiceApp --sdk "${SDK_PATH}"
APP_BIN="$(find "${ROOT_DIR}/.build" -path "*Release*" -o -path "*release*" | grep -E "/ChengjingVoiceApp$" | head -n 1)"
if [ ! -x "${APP_BIN}" ]; then
  APP_BIN="$(find "${ROOT_DIR}/.build" -type f -perm +111 -name "ChengjingVoiceApp" | head -n 1)"
fi
echo "Resolved Release binary: ${APP_BIN}"

echo "==> 4. Assembling ${APP_DISPLAY_NAME}.app bundle..."
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_DISPLAY_NAME}.app"
rm -rf "${APP_BUNDLE}"
mkdir -p \
  "${APP_BUNDLE}/Contents/MacOS" \
  "${APP_BUNDLE}/Contents/Helpers" \
  "${APP_BUNDLE}/Contents/Resources"

cp "${ROOT_DIR}/Config/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
cp "${APP_BIN}" "${APP_BUNDLE}/Contents/MacOS/ChengjingVoiceApp"
cp "${WORKER_BIN}" "${APP_BUNDLE}/Contents/Helpers/ChengjingNanoWorker"
cp "${ROOT_DIR}/Resources/AppIcon/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
cp "${ROOT_DIR}/LICENSE" "${APP_BUNDLE}/Contents/Resources/LICENSE"
cp "${ROOT_DIR}/THIRD_PARTY_NOTICES.md" "${APP_BUNDLE}/Contents/Resources/THIRD_PARTY_NOTICES.md"
chmod +x "${APP_BUNDLE}/Contents/MacOS/ChengjingVoiceApp" "${APP_BUNDLE}/Contents/Helpers/ChengjingNanoWorker"

echo "==> 5. Verifying Mach-O architecture, minOS, dynamic libraries, and weak links..."
file "${APP_BUNDLE}/Contents/MacOS/ChengjingVoiceApp"
file "${APP_BUNDLE}/Contents/Helpers/ChengjingNanoWorker"

echo "--- Main binary minOS ---"
otool -l "${APP_BUNDLE}/Contents/MacOS/ChengjingVoiceApp" | grep -A 3 LC_BUILD_VERSION
echo "--- Worker binary minOS ---"
otool -l "${APP_BUNDLE}/Contents/Helpers/ChengjingNanoWorker" | grep -A 3 LC_BUILD_VERSION
echo "--- Main binary linked libraries (checking weak links & zero non-system dylibs) ---"
otool -L "${APP_BUNDLE}/Contents/MacOS/ChengjingVoiceApp"
otool -l "${APP_BUNDLE}/Contents/MacOS/ChengjingVoiceApp" | grep -B 1 -A 2 "LC_LOAD_WEAK_DYLIB" || true

# Fail if any non-system dylib (/opt/homebrew, /usr/local, etc.) leaked in
if otool -L "${APP_BUNDLE}/Contents/MacOS/ChengjingVoiceApp" "${APP_BUNDLE}/Contents/Helpers/ChengjingNanoWorker" | grep -E "/opt/homebrew|/usr/local|/Volumes/"; then
  echo "ERROR: Non-system dynamic library dependency detected!" >&2
  exit 1
fi

echo "==> 6. Code signing inside-out (helper -> main bundle, identity: ${SIGN_IDENTITY})..."
SIGN_OPTS=(--force --sign "${SIGN_IDENTITY}" --options runtime)
if [ "${SIGN_IDENTITY}" = "-" ]; then
  # Ad-hoc local signing (cannot use hardened runtime timestamp server without Developer ID)
  SIGN_OPTS=(--force --sign "-")
fi

codesign "${SIGN_OPTS[@]}" \
  --entitlements "${ROOT_DIR}/Config/ChengjingNanoWorker.entitlements" \
  "${APP_BUNDLE}/Contents/Helpers/ChengjingNanoWorker"

codesign "${SIGN_OPTS[@]}" \
  --entitlements "${ROOT_DIR}/Config/ChengjingVoice.entitlements" \
  "${APP_BUNDLE}"

codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

echo "==> 7. Packaging reproducible ZIP and SHA-256 checksum..."
ZIP_NAME="ChengjingVoice-${APP_VERSION}-arm64.zip"
ZIP_PATH="${DIST_DIR}/${ZIP_NAME}"
rm -f "${ZIP_PATH}" "${ZIP_PATH}.sha256"
ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"
(cd "${DIST_DIR}" && shasum -a 256 "${ZIP_NAME}" > "${ZIP_NAME}.sha256")
cat "${ZIP_PATH}.sha256"

echo "==> 8. Testing clean unzip and worker self-check from extracted bundle..."
VERIFY_DIR="$(mktemp -d)"
trap 'rm -rf "${VERIFY_DIR}"' EXIT
ditto -x -k "${ZIP_PATH}" "${VERIFY_DIR}"
codesign --verify --deep --strict "${VERIFY_DIR}/${APP_DISPLAY_NAME}.app"
"${VERIFY_DIR}/${APP_DISPLAY_NAME}.app/Contents/Helpers/ChengjingNanoWorker" --self-check

echo "==> Build & verification succeeded!"
echo "    App: ${APP_BUNDLE}"
echo "    ZIP: ${ZIP_PATH}"
