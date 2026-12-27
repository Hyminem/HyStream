#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FRAMEWORKS_DIR="${ROOT_DIR}/ios/Frameworks"
VLCKIT_VERSION="${VLCKIT_VERSION:-3.7.2}"
VLCKIT_URL="${VLCKIT_URL:-https://download.videolan.org/pub/cocoapods/prod/MobileVLCKit-3.7.2-3e42ae47-79128878.tar.xz}"

DEST="${FRAMEWORKS_DIR}/MobileVLCKit.xcframework"
if [[ -d "${DEST}" ]]; then
    echo "MobileVLCKit.xcframework already exists at ${DEST}"
    exit 0
fi

mkdir -p "${FRAMEWORKS_DIR}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

ARCHIVE="${TMP_DIR}/MobileVLCKit.tar.xz"
echo "Downloading official MobileVLCKit ${VLCKIT_VERSION} from VideoLAN..."
curl -fL --http1.1 --retry 5 --retry-delay 3 --retry-all-errors \
    -o "${ARCHIVE}" "${VLCKIT_URL}"

echo "Extracting MobileVLCKit.xcframework..."
tar -xJf "${ARCHIVE}" -C "${TMP_DIR}"

FOUND="$(find "${TMP_DIR}" -maxdepth 4 -type d -name "MobileVLCKit.xcframework" | head -n 1)"
if [[ -z "${FOUND}" ]]; then
    echo "ERROR: MobileVLCKit.xcframework not found in downloaded archive!" >&2
    find "${TMP_DIR}" -maxdepth 3 >&2
    exit 1
fi

mv "${FOUND}" "${DEST}"
echo "Installed MobileVLCKit.xcframework to ${DEST}"

# Inspect binary slice type for CI diagnostics
SLICE_BIN="$(find "${DEST}" -path "*ios-arm64*" -name "MobileVLCKit" -type f | head -n 1 || true)"
if [[ -n "${SLICE_BIN}" ]]; then
    file "${SLICE_BIN}"
fi
