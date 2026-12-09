#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="3.13.1"
SHA256="19e45a5a7192d690565229983dad900e76b513a02306c12053fb9a262cbeca7d"
ARCH="${OPENUU_LIBAOM_ARCH:-$(uname -m)}"
PREFIX="${OPENUU_LIBAOM_PREFIX:-$ROOT_DIR/build/libaom-${VERSION}-macos-${ARCH}}"
ARCHIVE="${OPENUU_LIBAOM_ARCHIVE:-$ROOT_DIR/build/cache/libaom-${VERSION}.tar.gz}"

case "$ARCH" in arm64|x86_64) ;; *) echo "unsupported architecture: $ARCH" >&2; exit 2 ;; esac

if [[ -f "$PREFIX/lib/libaom.a" && -f "$PREFIX/include/aom/aom_encoder.h" &&
      -f "$PREFIX/LICENSE" && -f "$PREFIX/PATENTS" && -f "$PREFIX/.openuu-libaom" ]] &&
   grep -qx "sha256=$SHA256" "$PREFIX/.openuu-libaom" &&
   grep -qx "arch=$ARCH" "$PREFIX/.openuu-libaom" &&
   grep -qx 'deployment_target=14.0' "$PREFIX/.openuu-libaom"; then
    printf '%s\n' "$PREFIX"
    exit 0
fi

mkdir -p "$(dirname "$ARCHIVE")"
if [[ ! -f "$ARCHIVE" ]]; then
    curl -fL --retry 3 --connect-timeout 20 "https://storage.googleapis.com/aom-releases/libaom-${VERSION}.tar.gz" -o "$ARCHIVE" >&2
fi
actual_sha="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
[[ "$actual_sha" == "$SHA256" ]] || { echo "libaom archive SHA256 mismatch: $actual_sha" >&2; exit 1; }

WORK_DIR="$ROOT_DIR/build/libaom-build-${VERSION}-${ARCH}"
mkdir -p "$WORK_DIR/src"
tar -xzf "$ARCHIVE" -C "$WORK_DIR/src" --strip-components=1
cmake -S "$WORK_DIR/src" -B "$WORK_DIR/build" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DBUILD_SHARED_LIBS=OFF -DENABLE_DOCS=OFF -DENABLE_EXAMPLES=OFF \
    -DENABLE_TESTS=OFF -DENABLE_TOOLS=OFF -DCONFIG_AV1_HIGHBITDEPTH=0 \
    -DCONFIG_REALTIME_ONLY=1 -DCONFIG_TUNE_VMAF=0 >&2
cmake --build "$WORK_DIR/build" --parallel "$(sysctl -n hw.ncpu)" >&2
cmake --install "$WORK_DIR/build" >&2
cp "$WORK_DIR/src/LICENSE" "$PREFIX/LICENSE"
cp "$WORK_DIR/src/PATENTS" "$PREFIX/PATENTS"
cat > "$PREFIX/.openuu-libaom" <<EOF
version=$VERSION
sha256=$SHA256
arch=$ARCH
deployment_target=14.0
EOF
printf '%s\n' "$PREFIX"
