#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

DEV_DIR="${CHENGJING_DEVELOPER_DIR:-${DEVELOPER_DIR:-}}"
if [ -z "${DEV_DIR}" ] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  DEV_DIR="/Applications/Xcode.app/Contents/Developer"
fi

if [ -n "${DEV_DIR}" ] && [ -x "${DEV_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift" ]; then
  SWIFT_BIN="${DEV_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
  SDK_PATH="${DEV_DIR}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
  XCODE_FW="${DEV_DIR}/Platforms/MacOSX.platform/Developer/Library/Frameworks"
  XCODE_LIB="${DEV_DIR}/Platforms/MacOSX.platform/Developer/usr/lib"
  XCTEST_BIN="${DEV_DIR}/usr/bin/xctest"
else
  SWIFT_BIN="$(xcrun --find swift)"
  SDK_PATH="$(xcrun --show-sdk-path)"
  XCODE_FW=""
  XCODE_LIB=""
  XCTEST_BIN="$(xcrun --find xctest 2>/dev/null || true)"
fi

echo "==> Building ChengjingCoreTests..."
if [ -n "${XCODE_FW}" ] && [ -d "${XCODE_FW}" ]; then
  "${SWIFT_BIN}" build --target ChengjingCoreTests \
    --sdk "${SDK_PATH}" \
    -Xswiftc -F -Xswiftc "${XCODE_FW}" \
    -Xswiftc -I -Xswiftc "${XCODE_LIB}" \
    -Xlinker -F -Xlinker "${XCODE_FW}" \
    -Xlinker -L -Xlinker "${XCODE_LIB}" \
    -Xlinker -rpath -Xlinker "${XCODE_FW}" \
    -Xlinker -rpath -Xlinker "${XCODE_LIB}"

  BUNDLE="$(find "${ROOT_DIR}/.build" -name "ChengjingCoreTests.xctest" -maxdepth 5 | head -n 1)"
  echo "==> Running XCTest bundle: ${BUNDLE}"
  DYLD_FRAMEWORK_PATH="${XCODE_FW}" DYLD_LIBRARY_PATH="${XCODE_LIB}" "${XCTEST_BIN}" "${BUNDLE}"
else
  "${SWIFT_BIN}" test
fi
