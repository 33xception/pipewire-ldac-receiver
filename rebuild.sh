#!/usr/bin/env bash
# pipewire-ldac-receiver/rebuild.sh
# Rebuilds libspa-codec-bluez5-ldac.so to match the CURRENTLY installed
# PipeWire version. Run this after any PipeWire update.
#
# Does NOT touch libldacdec.
# Does NOT touch the WirePlumber drop-in.

set -euo pipefail

VERSION="0.2.0"
OVERLAY_DIR="${HOME}/.local/lib/pipewire-spa-test"
OVERLAY_SO="${OVERLAY_DIR}/bluez5/libspa-codec-bluez5-ldac.so"
BUILD_PW="${HOME}/build-pipewire"

info() { printf '\n==> %s\n' "$*"; }
warn() { printf '\n!!! %s\n' "$*" >&2; }
die()  { printf '\n!!! %s\n' "$*" >&2; exit 1; }

info "pipewire-ldac-receiver rebuild v${VERSION}"

[ "$(id -u)" -ne 0 ] || die "Do not run as root."
for c in pacman meson ninja gcc curl pkg-config spa-inspect nm sha256sum install; do
  command -v "$c" >/dev/null 2>&1 || die "missing command: $c"
done
pkg-config --exists ldacBT-dec || die "ldacBT-dec not found; run install.sh first"
[ -f "$OVERLAY_SO" ] || die "overlay .so not found; run install.sh first"

PW_PKG_VER="$(pacman -Q pipewire | awk '{print $2}')"
PW_VER="$(printf '%s' "$PW_PKG_VER" | sed -E 's/^[0-9]+://; s/-[0-9][0-9.]*$//')"
info "Installed PipeWire: ${PW_PKG_VER} (parsed: ${PW_VER})"

SRC_DIR="${BUILD_PW}/pipewire-${PW_VER}"
TARBALL="${BUILD_PW}/pipewire-${PW_VER}.tar.gz"
URL="https://gitlab.freedesktop.org/pipewire/pipewire/-/archive/${PW_VER}/pipewire-${PW_VER}.tar.gz"
MESON_OUT="${BUILD_PW}/meson-output-${PW_VER}.log"

mkdir -p "$BUILD_PW"
if [ ! -d "$SRC_DIR" ]; then
  info "Downloading $URL"
  curl -fL -o "$TARBALL" "$URL"
  tar -xzf "$TARBALL" -C "$BUILD_PW"
fi
[ -d "$SRC_DIR" ] || die "PipeWire source dir missing: $SRC_DIR"

cd "$SRC_DIR"
PREV=""
if [ -d build ]; then
  PREV="build.prev.$(date +%s)"
  mv build "$PREV"
fi

info "Meson setup"
if ! ( meson setup build \
        -Dbluez5=enabled \
        -Dbluez5-codec-ldac=enabled \
        -Dbluez5-codec-ldac-dec=enabled \
        -Dsession-managers='[]' \
        -Dtests=disabled \
        -Dexamples=disabled \
        -Ddocs=disabled \
        -Dman=disabled \
        2>&1 | tee "$MESON_OUT" ); then
  warn "meson setup failed; restoring previous build dir"
  rm -rf build
  if [ -n "$PREV" ] && [ -d "$PREV" ]; then
    mv "$PREV" build
    info "Previous build dir restored: $PREV -> build"
  fi
  die "meson setup failed; see $MESON_OUT"
fi
[ -n "$PREV" ] && rm -rf "$PREV"

grep -qE 'LDAC DEC[[:space:]]*:[[:space:]]*YES' "$MESON_OUT" \
  || die "LDAC DEC not enabled in meson output"

info "Building libspa-codec-bluez5-ldac.so"
ninja -C "${SRC_DIR}/build" spa/plugins/bluez5/libspa-codec-bluez5-ldac.so

PLUGIN_SO="${SRC_DIR}/build/spa/plugins/bluez5/libspa-codec-bluez5-ldac.so"
[ -f "$PLUGIN_SO" ] || die "plugin .so not produced"
ldd "$PLUGIN_SO" | grep -q 'libldacBT_dec\.so' || die "not linked against decoder"
nm -D --defined-only "$PLUGIN_SO" | grep -q spa_handle_factory_enum \
  || die "spa_handle_factory_enum symbol missing"

OLD_SHA="$(sha256sum "$OVERLAY_SO" | awk '{print $1}')"
NEW_SHA="$(sha256sum "$PLUGIN_SO"  | awk '{print $1}')"
info "Overlay sha256 before: $OLD_SHA"
info "New plugin sha256:     $NEW_SHA"
[ "$OLD_SHA" = "$NEW_SHA" ] && info "Plugin binary unchanged (same PipeWire version?)"

info "Updating overlay"
install -m 0755 "$PLUGIN_SO" "$OVERLAY_SO"
SPA_OUT="$(spa-inspect "$OVERLAY_SO" 2>&1)" \
  || die "spa-inspect failed on new overlay .so"
echo "$SPA_OUT" | grep -q "api.codec.bluez5.media.ldac" \
  || die "LDAC factory not found in spa-inspect output"

info "Restarting WirePlumber"
systemctl --user restart wireplumber.service
sleep 1
WP_PID="$(systemctl --user show wireplumber.service -p MainPID --value)"
grep -qE "$OVERLAY_DIR|libldacBT_dec" "/proc/${WP_PID}/maps" \
  || die "plugin not visible in WirePlumber maps after rebuild"

info "Rebuild complete. Reconnect the phone to renegotiate LDAC."