#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${ROOT_DIR}/.build-worker"
SRC_DIR="${ROOT_DIR}/Native/ChengjingNanoWorker"

"${ROOT_DIR}/Native/fetch-transcribe-cpp.sh"

# Resolve developer toolchain: respect CHENGJING_DEVELOPER_DIR / DEVELOPER_DIR,
# otherwise use /Applications/Xcode.app if present, or system default.
DEV_DIR="${CHENGJING_DEVELOPER_DIR:-${DEVELOPER_DIR:-}}"
if [ -z "${DEV_DIR}" ] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  DEV_DIR="/Applications/Xcode.app/Contents/Developer"
fi

if [ -n "${DEV_DIR}" ] && [ -x "${DEV_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang++" ]; then
  export CC="${DEV_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"
  export CXX="${DEV_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang++"
  SDK_PATH="${DEV_DIR}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
else
  SDK_PATH="$(xcrun --show-sdk-path)"
fi

cmake -S "${SRC_DIR}" -B "${BUILD_DIR}" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_OSX_SYSROOT="${SDK_PATH}" \
  -DGGML_NATIVE=OFF \
  -DTRANSCRIBE_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DTRANSCRIBE_BUILD_TESTS=OFF \
  -DTRANSCRIBE_BUILD_EXAMPLES=OFF \
  -DTRANSCRIBE_BUILD_TOOLS=OFF \
  -DTRANSCRIBE_BUILD_SHARED=OFF

cmake --build "${BUILD_DIR}" --target ChengjingNanoWorker -j "$(sysctl -n hw.ncpu)"

WORKER_BIN="${BUILD_DIR}/bin/ChengjingNanoWorker"
if [ ! -x "${WORKER_BIN}" ]; then
  WORKER_BIN="${BUILD_DIR}/ChengjingNanoWorker"
fi

echo "Built worker: ${WORKER_BIN}"
file "${WORKER_BIN}"
otool -L "${WORKER_BIN}"
otool -l "${WORKER_BIN}" | grep -A 3 LC_BUILD_VERSION || true
"${WORKER_BIN}" --version
"${WORKER_BIN}" --self-check
