#!/usr/bin/env bash
# Cross-compile libmeow.so for HarmonyOS arm64-v8a.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${OHOS_NATIVE_HOME:-/tmp/ohos-sdk/native/native}"
TARGET="aarch64-unknown-linux-ohos"
OUT="$ROOT/libs/arm64-v8a"
SUBMODULE="$ROOT/meow/meow-rs"

if [[ ! -x "$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang" ]]; then
  echo "OHOS native SDK not found at $SDK" >&2
  exit 1
fi

if [[ ! -f "$SUBMODULE/Cargo.toml" ]]; then
  git -C "$ROOT/.." submodule update --init proxy_core/meow/meow-rs
fi
if [[ ! -f "$SUBMODULE/Cargo.toml" ]]; then
  echo "meow-rs submodule is missing at $SUBMODULE" >&2
  exit 1
fi

export PATH="$SDK/llvm/bin:$PATH"
export CC_aarch64_unknown_linux_ohos="$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
export CXX_aarch64_unknown_linux_ohos="$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang++"
export AR_aarch64_unknown_linux_ohos="$SDK/llvm/bin/llvm-ar"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER="$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_unknown_linux_ohos="--sysroot=$SDK/sysroot"
export CFLAGS_aarch64_unknown_linux_ohos="--sysroot=$SDK/sysroot"
export CXXFLAGS_aarch64_unknown_linux_ohos="--sysroot=$SDK/sysroot"

# quiche's build script links -lstdc++, while the OHOS toolchain ships libc++.
LINKDIR="$ROOT/meow/ohos-link"
mkdir -p "$LINKDIR"
ln -sfn "$SDK/llvm/lib/aarch64-linux-ohos/c++/libc++_shared.so" "$LINKDIR/libstdc++.so"
export RUSTFLAGS="${RUSTFLAGS:-} -L $LINKDIR"

cd "$ROOT/meow"
rustup target add "$TARGET" >/dev/null
cargo build --release --target "$TARGET"

mkdir -p "$OUT"
"$CXX_aarch64_unknown_linux_ohos" -shared -fPIC -std=c++17 \
  --sysroot="$SDK/sysroot" \
  -I"$SDK/sysroot/usr/include" \
  "$ROOT/src/main/cpp/meow_napi.cpp" \
  -L"$ROOT/meow/target/$TARGET/release" -lmeow_engine \
  -lace_napi.z -lhilog_ndk.z \
  -lc++ -ldl -lm -lpthread \
  -Wl,-soname,libmeow.so \
  -o "$OUT/libmeow.so"

echo "wrote $OUT/libmeow.so"
file "$OUT/libmeow.so"
