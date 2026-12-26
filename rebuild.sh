#!/usr/bin/env bash
# pipewire-ldac-receiver/rebuild.sh
# Rebuilds libspa-codec-bluez5-ldac.so to match the CURRENTLY installed
# PipeWire version. Run after a PipeWire update.

set -euo pipefail

VERSION="0.2.3"
MARKER="pipewire-ldac-receiver"
OVERLAY_DIR="${HOME}/.local/lib/pipewire-spa-test"
OVERLAY_SO="${OVERLAY_DIR}/bluez5/libspa-codec-bluez5-ldac.so"
BUILD_PW="${HOME}/build-pipewire"

info() { printf '\n==> %s\n' "$*"; }
warn() { printf '\n!!! %s\n' "$*" >&2; }
die()  { printf '\n!!! %s\n' "$*" >&2; exit 1; }

info "${MARKER} rebuild v${VERSION}"

[ "$(id -u)" -ne 0 ] || die "Do not run as root."
for c in pacman meson ninja gcc curl pkg-config spa-inspect nm sha256sum install \
         systemctl busctl bluetoothctl; do
  command -v "$c" >/dev/null 2>&1 || die "missing command: $c"
done
pkg-config --exists ldacBT-dec || die "ldacBT-dec not found; run install.sh first"
[ -f "$OVERLAY_SO" ] || die "overlay .so not found; run install.sh first"

# systemctl --user needs a user D-Bus session; fail early (before any builds)
# when running over e.g. a bare SSH session.
if [ -z "${XDG_RUNTIME_DIR:-}" ] || [ ! -d "${XDG_RUNTIME_DIR:-/nonexistent}" ]; then
  die "XDG_RUNTIME_DIR is not set; run from a graphical/local session, not a bare SSH login"
fi
systemctl --user show-environment >/dev/null 2>&1 \
  || die "cannot talk to the systemd user manager (no user D-Bus session?)"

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

# If we are interrupted (Ctrl-C) or die mid-build, put the previous build dir
# back so it is not orphaned and `build` is not left missing.
cleanup_build() {
  if [ -n "$PREV" ] && [ -d "$PREV" ] && [ ! -d build ]; then
    mv "$PREV" build
    warn "Interrupted; restored previous build dir from $PREV"
  fi
}
trap cleanup_build EXIT

build_failed() {
  local msg="$1"
  warn "$msg"
  rm -rf build
  if [ -n "$PREV" ] && [ -d "$PREV" ]; then
    mv "$PREV" build
    info "Previous build dir restored from $PREV"
  fi
  die "$msg"
}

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
  build_failed "meson setup failed; see $MESON_OUT"
fi

grep -qE 'LDAC DEC[[:space:]]*:[[:space:]]*YES' "$MESON_OUT" \
  || build_failed "LDAC DEC not enabled in meson output"
grep -qE 'ldacbt-dec found:[[:space:]]*YES' "$MESON_OUT" \
  || build_failed "ldacbt-dec dependency not found"

info "Building libspa-codec-bluez5-ldac.so"
if ! ninja -C build spa/plugins/bluez5/libspa-codec-bluez5-ldac.so; then
  build_failed "ninja build failed"
fi

[ -n "$PREV" ] && rm -rf "$PREV"
PREV=""  # build succeeded; nothing left for the trap to restore

PLUGIN_SO="${SRC_DIR}/build/spa/plugins/bluez5/libspa-codec-bluez5-ldac.so"
[ -f "$PLUGIN_SO" ] || die "plugin .so not produced"
LDD_OUT="$(ldd "$PLUGIN_SO")"
grep -q 'libldacBT_dec\.so => ' <<<"$LDD_OUT" \
  || die "not linked against decoder"
! grep -q 'not found' <<<"$LDD_OUT" \
  || die "unresolved shared library dependency in plugin"
NM_OUT="$(nm -D --defined-only "$PLUGIN_SO")"
grep -q spa_handle_factory_enum <<<"$NM_OUT" \
  || die "spa_handle_factory_enum symbol missing"

OLD_SHA="$(sha256sum "$OVERLAY_SO" | awk '{print $1}')"
NEW_SHA="$(sha256sum "$PLUGIN_SO"  | awk '{print $1}')"
info "Overlay sha256 before: $OLD_SHA"
info "New plugin sha256:     $NEW_SHA"
[ "$OLD_SHA" = "$NEW_SHA" ] && info "Plugin binary unchanged"

info "Updating overlay"
install -m 0755 "$PLUGIN_SO" "$OVERLAY_SO"
SPA_OUT="$(spa-inspect "$OVERLAY_SO" 2>&1)" \
  || die "spa-inspect failed on new overlay .so"
grep -q "api.codec.bluez5.media.ldac" <<<"$SPA_OUT" \
  || die "LDAC factory not found in spa-inspect output"

info "Restarting WirePlumber"
systemctl --user restart wireplumber.service
sleep 1
WP_PID="$(systemctl --user show wireplumber.service -p MainPID --value)"
MAPS="/proc/${WP_PID}/maps"
grep -Fq "$OVERLAY_SO" "$MAPS" \
  || die "LDAC SPA plugin not loaded into WirePlumber"
grep -Fq "libldacBT_dec" "$MAPS" \
  || die "LDAC decoder library not loaded into WirePlumber"
info "Plugin and decoder both confirmed loaded in WirePlumber"

info "Checking for active LDAC transport"
# busctl get-property output is unambiguous: `s "active"`, `y 255`,
# `ay 8 45 1 0 0 170 0 ...` (byte arrays are space-separated decimals).
get_prop() {  # get_prop <obj> <prop> -> value without signature prefix
  busctl get-property org.bluez "$1" org.bluez.MediaTransport1 "$2" 2>/dev/null \
    | sed -E 's/^[a-y][svyay]*[[:space:]]+//' || true
}

LDAC_FOUND=0
mapfile -t OBJS < <(busctl tree org.bluez 2>/dev/null \
                    | grep -oE '/org/bluez/hci[0-9]+/dev_[^ ]+/fd[0-9]+' || true)
for obj in "${OBJS[@]}"; do
  intro="$(busctl introspect org.bluez "$obj" 2>/dev/null || true)"
  [ -z "$intro" ] && continue
  has_iface=0
  if grep -q 'org.bluez.MediaTransport1' <<<"$intro"; then has_iface=1; fi
  state="$(get_prop "$obj" State | tr -d '"')"
  cfg="$(get_prop "$obj" Configuration)"
  dev_mac="$(echo "$obj" | grep -oE 'dev_[0-9A-Fa-f_]+' | sed 's/^dev_//; s/_/:/g' | tr 'a-f' 'A-F' || true)"
  # LDAC A2DP config: Sony vendor ID bytes 45 1 0 0 (0x0000012D LE) followed
  # by LDAC codec ID 170 0 (0x00AA LE).
  is_ldac=0
  if grep -qE '(^| )45 1 0 0( |$)' <<<"$cfg" && grep -qE '(^| )170 0( |$)' <<<"$cfg"; then
    is_ldac=1
  fi
  if [ "$has_iface" -eq 1 ] && [ "$state" = "active" ] && [ "$is_ldac" -eq 1 ]; then
    BT_INFO="$(bluetoothctl info "$dev_mac" 2>/dev/null || true)"
    if [ -n "$dev_mac" ] && grep -q 'Connected: yes' <<<"$BT_INFO"; then
      LDAC_FOUND=1
      info "Active LDAC transport confirmed for $dev_mac"
    fi
  fi
done

if [ "$LDAC_FOUND" -eq 0 ]; then
  warn "No active LDAC transport yet - reconnect the phone to renegotiate LDAC"
fi

info "Rebuild complete."