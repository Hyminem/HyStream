#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:---device-only}"

IOS_GENERATED_DIR="${ROOT_DIR}/ios/HyStream/Generated"
IOS_FRAMEWORKS_DIR="${ROOT_DIR}/ios/Frameworks"
XCFRAMEWORK_OUT="${IOS_FRAMEWORKS_DIR}/HyStreamCore.xcframework"
HEADERS_STAGE="$(mktemp -d)"
trap 'rm -rf "${HEADERS_STAGE}"' EXIT

cd "${ROOT_DIR}"

echo "==> Building Rust staticlib for iOS device (aarch64-apple-ios)..."
rustup target add aarch64-apple-ios
cargo build --release -p hystream-ffi --target aarch64-apple-ios

DEVICE_LIB="${ROOT_DIR}/target/aarch64-apple-ios/release/libhystream_ffi.a"
if [[ ! -f "${DEVICE_LIB}" ]]; then
    echo "ERROR: Expected staticlib not found at ${DEVICE_LIB}" >&2
    exit 1
fi

SIM_LIB=""
if [[ "${MODE}" == "--all" ]]; then
    echo "==> Building Rust staticlib for iOS Simulator (aarch64-apple-ios-sim)..."
    rustup target add aarch64-apple-ios-sim
    cargo build --release -p hystream-ffi --target aarch64-apple-ios-sim
    SIM_LIB="${ROOT_DIR}/target/aarch64-apple-ios-sim/release/libhystream_ffi.a"
fi

echo "==> Generating Swift bindings via uniffi-bindgen..."
BINDGEN_OUT="$(mktemp -d)"
trap 'rm -rf "${HEADERS_STAGE}" "${BINDGEN_OUT}"' EXIT

cargo run --release -p hystream-ffi --features bindgen-cli --bin uniffi-bindgen -- \
    generate \
    --library "${DEVICE_LIB}" \
    --language swift \
    --out-dir "${BINDGEN_OUT}"

mkdir -p "${IOS_GENERATED_DIR}" "${IOS_FRAMEWORKS_DIR}"
rm -f "${IOS_GENERATED_DIR}"/hystream_ffi*.swift \
      "${IOS_GENERATED_DIR}"/hystream_ffiFFI.h \
      "${IOS_GENERATED_DIR}"/hystream_ffiFFI.modulemap

cp "${BINDGEN_OUT}/hystream_ffi.swift" "${IOS_GENERATED_DIR}/hystream_ffi.swift"

# Stage C header + module.modulemap strictly inside the XCFramework headers folder
# to avoid duplicate modulemap errors in Xcode.
cp "${BINDGEN_OUT}/hystream_ffiFFI.h" "${HEADERS_STAGE}/hystream_ffiFFI.h"
cp "${BINDGEN_OUT}/hystream_ffiFFI.modulemap" "${HEADERS_STAGE}/module.modulemap"

echo "==> Creating ${XCFRAMEWORK_OUT}..."
rm -rf "${XCFRAMEWORK_OUT}"

XCFRAMEWORK_ARGS=(
    -create-xcframework
    -library "${DEVICE_LIB}"
    -headers "${HEADERS_STAGE}"
)

if [[ -n "${SIM_LIB}" ]]; then
    XCFRAMEWORK_ARGS+=(
        -library "${SIM_LIB}"
        -headers "${HEADERS_STAGE}"
    )
fi

XCFRAMEWORK_ARGS+=(-output "${XCFRAMEWORK_OUT}")
xcodebuild "${XCFRAMEWORK_ARGS[@]}"

echo "==> Done! Generated:"
echo "    - ${IOS_GENERATED_DIR}/hystream_ffi.swift"
echo "    - ${XCFRAMEWORK_OUT}"
