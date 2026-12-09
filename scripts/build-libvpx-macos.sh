#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="1.17.0"
SHA256="1020f184046187baa2985dbde38e0691f49c44088bca7a1842b0236c6081dc0a"
URL="https://codeload.github.com/webmproject/libvpx/tar.gz/refs/tags/v${VERSION}"
DEPLOYMENT_TARGET="14.0"

ARCH="${OPENUU_LIBVPX_ARCH:-$(uname -m)}"
PREFIX="${OPENUU_LIBVPX_PREFIX:-$ROOT_DIR/build/libvpx-${VERSION}-macos-${ARCH}}"
ARCHIVE="${OPENUU_LIBVPX_ARCHIVE:-$ROOT_DIR/build/cache/libvpx-${VERSION}.tar.gz}"
FORCE=0

usage() {
  cat <<'EOF'
Usage: scripts/build-libvpx-macos.sh [--prefix DIR] [--arch arm64|x86_64] [--archive FILE] [--force]
Builds the pinned libvpx static library with macOS deployment target 14.0.
The resulting prefix is printed on stdout; progress is written to stderr.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix) PREFIX="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --archive) ARCHIVE="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$ARCH" in
  arm64) TARGET="arm64-darwin23-gcc" ;;
  x86_64) TARGET="x86_64-darwin23-gcc" ;;
  *) echo "unsupported architecture: $ARCH" >&2; exit 2 ;;
esac

prefix_parent="$(dirname "$PREFIX")"
mkdir -p "$prefix_parent"
PREFIX="$(cd "$prefix_parent" && pwd)/$(basename "$PREFIX")"

log() { printf '==> %s\n' "$*" >&2; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

cache_ready() {
  local lipo_info marker="$PREFIX/.openuu-libvpx"
  [[ -f "$PREFIX/lib/libvpx.a" ]] \
    && [[ -f "$PREFIX/include/vpx/vpx_encoder.h" ]] \
    && [[ -f "$PREFIX/LICENSE" ]] \
    && [[ -f "$PREFIX/PATENTS" ]] \
    && [[ -f "$marker" ]] \
    && grep -qx "version=$VERSION" "$marker" \
    && grep -qx "sha256=$SHA256" "$marker" \
    && grep -qx "arch=$ARCH" "$marker" \
    && grep -qx "deployment_target=$DEPLOYMENT_TARGET" "$marker" \
    && grep -qx 'vp8=1' "$marker" \
    && lipo_info="$(lipo -info "$PREFIX/lib/libvpx.a" 2>/dev/null)" \
    && [[ "$lipo_info" == *"architecture: $ARCH"* ]]
}

if [[ "$FORCE" -eq 0 ]] && cache_ready; then
  log "using cached libvpx $VERSION at $PREFIX"
  printf '%s\n' "$PREFIX"
  exit 0
fi

if [[ ! -f "$ARCHIVE" ]]; then
  mkdir -p "$(dirname "$ARCHIVE")"
  log "downloading libvpx $VERSION"
  curl -fL --retry 3 --connect-timeout 20 "$URL" -o "$ARCHIVE"
fi

actual_sha="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
[[ "$actual_sha" == "$SHA256" ]] || fail "libvpx archive SHA256 mismatch: $actual_sha"

WORK_DIR="$ROOT_DIR/build/libvpx-build-${VERSION}-${ARCH}"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/src" "$WORK_DIR/build"
tar -xzf "$ARCHIVE" -C "$WORK_DIR/src" --strip-components=1

log "building libvpx $VERSION ($ARCH, deployment target $DEPLOYMENT_TARGET)"
(
  cd "$WORK_DIR/build"
  export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
  export LDFLAGS="-mmacosx-version-min=$DEPLOYMENT_TARGET ${LDFLAGS:-}"
  "$WORK_DIR/src/configure" \
    --target="$TARGET" \
    --prefix="$PREFIX" \
    --disable-shared \
    --enable-static \
    --disable-examples \
    --disable-tools \
    --disable-docs \
    --disable-unit-tests \
    --enable-vp8 \
    --enable-vp9 \
    --enable-vp9-highbitdepth \
    --disable-postproc \
    --disable-vp9-postproc \
    --enable-runtime-cpu-detect \
    --extra-cflags="-mmacosx-version-min=$DEPLOYMENT_TARGET" \
    --extra-cxxflags="-mmacosx-version-min=$DEPLOYMENT_TARGET"
  make -j"$(sysctl -n hw.ncpu)" >&2
) >&2

first_object="$(find "$WORK_DIR/build" -name '*.o' -type f -print -quit)"
[[ -n "$first_object" ]] || fail "libvpx build produced no object files"
otool -l "$first_object" > "$WORK_DIR/object-load-commands.txt"
minos="$(awk '/LC_BUILD_VERSION/{found=1} found && /minos/{print $2; exit}' "$WORK_DIR/object-load-commands.txt")"
if [[ -z "$minos" ]]; then
  minos="$(awk '/LC_VERSION_MIN_MACOSX/{found=1} found && /version/{print $2; exit}' "$WORK_DIR/object-load-commands.txt")"
fi
[[ "$minos" == "$DEPLOYMENT_TARGET" ]] || fail "libvpx object minimum macOS is $minos, expected $DEPLOYMENT_TARGET"

make -C "$WORK_DIR/build" install >&2
cp "$WORK_DIR/src/LICENSE" "$PREFIX/LICENSE"
cp "$WORK_DIR/src/PATENTS" "$PREFIX/PATENTS"
cat > "$PREFIX/.openuu-libvpx" <<EOF
version=$VERSION
sha256=$SHA256
arch=$ARCH
target=$TARGET
deployment_target=$DEPLOYMENT_TARGET
vp8=1
EOF

rm -rf "$WORK_DIR"
log "installed libvpx $VERSION at $PREFIX (object minos $minos)"
printf '%s\n' "$PREFIX"
