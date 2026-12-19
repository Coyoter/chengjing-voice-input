#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEPS_DIR="${ROOT_DIR}/.build-deps/transcribe.cpp"
PINNED_COMMIT="fcdf11ce393741db1bf7a84c9d3b6d74c6684866"

mkdir -p "${ROOT_DIR}/.build-deps"

if [ ! -d "${DEPS_DIR}/.git" ]; then
  git clone --depth 1 https://github.com/handy-computer/transcribe.cpp.git "${DEPS_DIR}"
fi

cd "${DEPS_DIR}"
CURRENT_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"
if [ "${CURRENT_HEAD}" != "${PINNED_COMMIT}" ]; then
  git fetch --depth 1 origin "${PINNED_COMMIT}"
  git checkout "${PINNED_COMMIT}"
fi
git submodule update --init --recursive --depth 1
echo "transcribe.cpp ready at $(git rev-parse HEAD)"
