#!/usr/bin/env bash
# pipewire-ldac-receiver/install.sh
# Non-destructive installer for LDAC A2DP Sink (receiving audio FROM a phone)
# on Arch Linux with PipeWire + WirePlumber.
#
# Undo:    ./uninstall.sh
# Rebuild: ./rebuild.sh

set -euo pipefail

VERSION="0.2.3"
MARKER="pipewire-ldac-receiver"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

NOTES_DIR="${HOME}/ldac-install-notes"
mkdir -p "$NOTES_DIR"
LOG="${NOTES_DIR}/install-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

OVERLAY_DIR="${HOME}/.local/lib/pipewire-spa-test"
OVERLAY_SO="${OVERLAY_DIR}/bluez5/libspa-codec-bluez5-ldac.so"
DROPIN_DIR="${HOME}/.config/systemd/user/wireplumber.service.d"
DROPIN_FILE="${DROPIN_DIR}/ldac.conf"
BUILD_LIB="${HOME}/build-libldacdec"
BUILD_PW="${HOME}/build-pipewire"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/${MARKER}"
STATE_FILE="${STATE_DIR}/state"

info()  { printf '\n==> %s\n' "$*"; }
warn()  { printf '\n!!! %s\n' "$*" >&2; }
die()   { printf '\n!!! %s\n' "$*" >&2; exit 1; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

info "${MARKER} install v${VERSION}"

[ "$(id -u)" -ne 0 ] || die "Do not run as root; makepkg will refuse."
for c in pacman git makepkg gcc make meson ninja patchelf pkg-config curl \
         spa-inspect bluetoothctl busctl systemctl nm sha256sum ldd install; do
  require_cmd "$c"
done
pacman -Q pipewire    >/dev/null 2>&1 || die "pipewire not installed"
pacman -Q wireplumber >/dev/null 2>&1 || die "wireplumber not installed"
pacman -Q bluez       >/dev/null 2>&1 || die "bluez not installed"

PW_PKG_VER="$(pacman -Q pipewire | awk '{print $2}')"
PW_VER="$(printf '%s' "$PW_PKG_VER" | sed -E 's/^[0-9]+://; s/-[0-9][0-9.]*$//')"
info "Installed PipeWire: ${PW_PKG_VER} (parsed: ${PW_VER})"

systemctl --user is-active --quiet wireplumber.service \
  || warn "WirePlumber is not currently active"

for f in "$HOME/.config/systemd/user/pipewire.service.d/ldac-test.conf" \
         "$HOME/.config/systemd/user/pipewire.service.d/ldac.conf"; do
  [ -f "$f" ] && warn "Legacy pipewire.service drop-in present: $f (see uninstall.sh --force-legacy)"
done

read_state() {
  local key="$1" default="$2" v
  v="$(grep -oE "^${key}=.*" "$STATE_FILE" 2>/dev/null | head -n1 | cut -d= -f2- || true)"
  printf '%s' "${v:-$default}"
}

write_state() {
  local lib="$1" complete="$2"
  mkdir -p "$STATE_DIR"
  {
    echo "installed_libldacdec=${lib}"
    echo "install_complete=${complete}"
    echo "version=${VERSION}"
  } > "$STATE_FILE"
}

PREV_LIB="$(read_state installed_libldacdec no)"
PREV_COMPLETE="$(read_state install_complete no)"

verify_libldacdec() {
  pkg-config --exists ldacBT-dec || return 1
  [ -f /usr/lib/libldacBT_dec.so ] || return 1
  local tmpd rc
  tmpd="$(mktemp -d)"
  cat > "$tmpd/t.c" <<'EOF'
#include <ldacBT_dec.h>
int main(void) { return 0; }
EOF
  gcc "$tmpd/t.c" -Wl,--no-as-needed \
      $(pkg-config --cflags --libs ldacBT-dec) \
      -o "$tmpd/t" 2>/dev/null
  rc=$?
  rm -rf "$tmpd"
  return $rc
}

apply_pkgbuild_fix() {
  local pb="$1"
  # Upstream PKGBUILD builds the CLI demo (`make ldacdec`), whose -lldacdec
  # propagates to libldacdec.so and creates a circular link failure.
  if grep -qE '^[[:space:]]*make ldacdec[[:space:]]*$' "$pb"; then
    [ -f "${pb}.orig" ] || cp -n "$pb" "${pb}.orig"
    sed -i -E 's|^([[:space:]]*)make ldacdec[[:space:]]*$|\1make libldacdec.so|' "$pb"
    info "Applied build-target fix to $pb"
  fi
  grep -qE '^[[:space:]]*make libldacdec\.so[[:space:]]*$' "$pb" \
    || die "PKGBUILD fix not applied; inspect $pb"
}

verify_wireplumber_maps() {
  local maps="/proc/${1}/maps"
  grep -Fq "$OVERLAY_SO" "$maps" \
    || die "LDAC SPA plugin not loaded into WirePlumber"
  grep -Fq "libldacBT_dec" "$maps" \
    || die "LDAC decoder library not loaded into WirePlumber"
  info "Plugin and decoder both confirmed loaded in WirePlumber"
}

# Only wireplumber.service needs SPA_PLUGIN_DIR; pipewire.service does not.
# Verified by ablation during development.

info "Step 1: libldacdec"

NEED_LIB_BUILD=1
if pacman -Q libldacdec >/dev/null 2>&1; then
  if verify_libldacdec; then
    info "libldacdec already installed and usable: $(pacman -Q libldacdec)"
    NEED_LIB_BUILD=0
  else
    warn "libldacdec installed but failed verification; rebuilding"
  fi
fi

if [ -d "$BUILD_LIB/.git" ] && [ -f "$BUILD_LIB/PKGBUILD" ]; then
  apply_pkgbuild_fix "$BUILD_LIB/PKGBUILD"
fi

INSTALLED_LIB=0
if [ "$NEED_LIB_BUILD" -eq 1 ]; then
  if [ ! -d "$BUILD_LIB/.git" ]; then
    git clone https://aur.archlinux.org/libldacdec.git "$BUILD_LIB"
  else
    ( cd "$BUILD_LIB" && git pull --ff-only ) || warn "git pull failed; using existing checkout"
  fi
  apply_pkgbuild_fix "$BUILD_LIB/PKGBUILD"
  info "Building and installing libldacdec (sudo password prompt expected)"
  ( cd "$BUILD_LIB" && LDFLAGS="" makepkg -siC )
  verify_libldacdec || die "libldacdec built but verification failed"
  INSTALLED_LIB=1
  # Record ownership the moment we install; survives a later failure.
  write_state yes "$PREV_COMPLETE"
fi

info "libldacdec OK: $(pkg-config --modversion ldacBT-dec)"

info "Step 2: LDAC SPA plugin (PipeWire ${PW_VER})"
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

# On any early exit (error or Ctrl-C), put the previous build dir back.
# PREV is cleared once the build succeeds.
restore_build() {
  if [ -n "$PREV" ] && [ -d "$PREV" ]; then
    rm -rf build
    mv "$PREV" build
    info "Previous build dir restored"
  fi
}
trap restore_build EXIT

build_failed() { die "$1"; }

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

info "Building only libspa-codec-bluez5-ldac.so"
if ! ninja -C build spa/plugins/bluez5/libspa-codec-bluez5-ldac.so; then
  build_failed "ninja build failed"
fi

[ -n "$PREV" ] && rm -rf "$PREV"
PREV=""

PLUGIN_SO="${SRC_DIR}/build/spa/plugins/bluez5/libspa-codec-bluez5-ldac.so"
[ -f "$PLUGIN_SO" ] || die "plugin .so not produced"
LDD_OUT="$(ldd "$PLUGIN_SO")"
grep -q 'libldacBT_dec\.so => ' <<<"$LDD_OUT" \
  || die "plugin not linked against decoder"
! grep -q 'not found' <<<"$LDD_OUT" \
  || die "unresolved shared library dependency in plugin"
NM_OUT="$(nm -D --defined-only "$PLUGIN_SO")"
grep -q spa_handle_factory_enum <<<"$NM_OUT" \
  || die "spa_handle_factory_enum symbol missing"
sha256sum "$PLUGIN_SO"

info "Step 3: overlay"
mkdir -p "$OVERLAY_DIR/bluez5"
install -m 0755 "$PLUGIN_SO" "$OVERLAY_SO"
sha256sum "$OVERLAY_SO"
SPA_OUT="$(spa-inspect "$OVERLAY_SO" 2>&1)" \
  || die "spa-inspect failed on overlay .so"
grep -q "api.codec.bluez5.media.ldac" <<<"$SPA_OUT" \
  || die "LDAC factory not found in spa-inspect output"

info "Step 4: WirePlumber SPA_PLUGIN_DIR drop-in"
mkdir -p "$DROPIN_DIR"
if [ -f "$DROPIN_FILE" ]; then
  cp -a "$DROPIN_FILE" "${DROPIN_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
fi
cat > "$DROPIN_FILE" <<EOF
# ${MARKER}
[Service]
Environment="SPA_PLUGIN_DIR=${OVERLAY_DIR}:/usr/lib/spa-0.2"
EOF
cat "$DROPIN_FILE"
systemctl --user daemon-reload
systemctl --user show wireplumber.service -p Environment -p DropInPaths

info "Step 5: restart WirePlumber"
systemctl --user restart wireplumber.service
sleep 1
WP_PID="$(systemctl --user show wireplumber.service -p MainPID --value)"
info "WirePlumber PID: $WP_PID"
verify_wireplumber_maps "$WP_PID"

# Installation is now functionally complete. Mark it before the interactive step.
FINAL_LIB="$PREV_LIB"
[ "$INSTALLED_LIB" -eq 1 ] && FINAL_LIB="yes"
write_state "$FINAL_LIB" yes

cat <<'PROMPT'

============================================================
ACTION REQUIRED: reconnect your phone

  1. Power-cycle Bluetooth:  bluetoothctl power off; sleep 2; bluetoothctl power on
  2. Reconnect the phone to this PC.
  3. Start playing audio on the phone.
  4. Press Enter here to run the LDAC verification.
============================================================

PROMPT
read -r -p "Press Enter when the phone is reconnected and playing... " _

CONNECTED_DEVS="$(bluetoothctl devices Connected 2>/dev/null | awk '{print $2}' || true)"
if [ -z "$CONNECTED_DEVS" ]; then
  warn "No Bluetooth device currently connected"
else
  info "Connected device(s): $(echo "$CONNECTED_DEVS" | tr '\n' ' ')"
fi

info "Step 6: BlueZ transport check"
mapfile -t OBJS < <(busctl tree org.bluez 2>/dev/null \
                    | grep -oE '/org/bluez/hci[0-9]+/dev_[^ ]+/fd[0-9]+' || true)
if [ "${#OBJS[@]}" -eq 0 ]; then
  warn "No MediaTransport objects found. Is the phone connected and playing?"
fi

# get-property prints `<signature> <value>`; strip the signature.
get_prop() {
  busctl get-property org.bluez "$1" org.bluez.MediaTransport1 "$2" 2>/dev/null \
    | sed -E 's/^[a-y]+[[:space:]]+//' || true
}

LDAC_FOUND=0
for obj in "${OBJS[@]}"; do
  intro="$(busctl introspect org.bluez "$obj" 2>/dev/null || true)"
  if [ -z "$intro" ]; then
    echo "-- $obj (unreadable) --"
    continue
  fi

  has_iface=0
  if grep -q 'org.bluez.MediaTransport1' <<<"$intro"; then has_iface=1; fi
  state="$(get_prop "$obj" State | tr -d '"')"
  codec="$(get_prop "$obj" Codec)"
  cfg_line="$(get_prop "$obj" Configuration)"
  dev_mac="$(echo "$obj" | grep -oE 'dev_[0-9A-Fa-f_]+' | sed 's/^dev_//; s/_/:/g' | tr 'a-f' 'A-F' || true)"

  echo
  echo "-- $obj --"
  echo "   device:  ${dev_mac:-unknown}"
  echo "   iface:   $([ "$has_iface" -eq 1 ] && echo 'MediaTransport1' || echo 'MISSING')"
  echo "   codec:   ${codec:-?}"
  echo "   state:   ${state:-?}"
  [ -n "$cfg_line" ] && echo "   config:  $cfg_line"

  if grep -qE '45 1 0 0 170 0' <<<"$cfg_line"; then
    echo "   decoded: Sony vendor 0x0000012D, LDAC codec 0x00AA"
  fi

  if [ "$has_iface" -eq 1 ] \
     && [ "$state" = "active" ] \
     && grep -qE '45 1 0 0 170 0' <<<"$cfg_line"; then
    if [ -n "$dev_mac" ] && grep -q 'Connected: yes' <<<"$(bluetoothctl info "$dev_mac" 2>/dev/null)"; then
      LDAC_FOUND=1
      echo "   >>> LDAC active transport confirmed for connected device $dev_mac"
    else
      warn "   transport is LDAC+active but device $dev_mac not reported as Connected"
    fi
  fi
done

if [ "$LDAC_FOUND" -eq 1 ]; then
  info "LDAC transport detected and active - SUCCESS"
  echo
  echo "-- PipeWire streams --"
  wpctl status -n 2>/dev/null | sed -n '/Streams:/,/^Video/p' || true
else
  warn "No active LDAC transport detected yet."
  echo "    journalctl --user -u wireplumber -b | grep -iE 'ldac|a2dp|bluez'"
  echo "    journalctl -b -u bluetooth | grep -iE 'endpoint|a2dp'"
  echo "    pactl list cards | awk '/bluez_card/{p=1} p'"
fi

info "Install log: $LOG"
info "Undo with:   ${SELF_DIR}/uninstall.sh"
info "Rebuild:     ${SELF_DIR}/rebuild.sh"