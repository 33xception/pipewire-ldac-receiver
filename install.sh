#!/usr/bin/env bash
# pipewire-ldac-receiver/install.sh
# Non-destructive installer for LDAC A2DP Sink (receiving audio FROM a phone)
# on Arch Linux with PipeWire + WirePlumber.
#
# Undo:    ./uninstall.sh
# Rebuild: ./rebuild.sh   (after a PipeWire update)

set -euo pipefail

VERSION="0.2.0"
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

info()  { printf '\n==> %s\n' "$*"; }
warn()  { printf '\n!!! %s\n' "$*" >&2; }
die()   { printf '\n!!! %s\n' "$*" >&2; exit 1; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

info "pipewire-ldac-receiver install v${VERSION}"

# --- 0. Preflight ------------------------------------------------------------
info "Preflight"
[ "$(id -u)" -ne 0 ] || die "Do not run as root; makepkg will refuse. Run as your normal user."
for c in pacman git makepkg gcc make meson ninja patchelf pkg-config curl \
         spa-inspect bluetoothctl nm sha256sum ldd install; do
  require_cmd "$c"
done
pacman -Q pipewire    >/dev/null 2>&1 || die "pipewire not installed"
pacman -Q wireplumber >/dev/null 2>&1 || die "wireplumber not installed"
pacman -Q bluez       >/dev/null 2>&1 || die "bluez not installed"

PW_PKG_VER="$(pacman -Q pipewire | awk '{print $2}')"
PW_VER="$(printf '%s' "$PW_PKG_VER" | sed -E 's/^[0-9]+://; s/-[0-9][0-9.]*$//')"
info "Installed PipeWire: ${PW_PKG_VER} (parsed: ${PW_VER})"

systemctl --user is-active --quiet wireplumber.service \
  || warn "WirePlumber is not currently active; it will be started/restarted"

# Legacy drop-in detection (warn only, never remove)
for f in "$HOME/.config/systemd/user/pipewire.service.d/ldac-test.conf" \
         "$HOME/.config/systemd/user/pipewire.service.d/ldac.conf"; do
  if [ -f "$f" ]; then
    warn "Legacy pipewire.service drop-in present: $f"
    warn "  This is NOT needed by this installer and may shadow the plugin."
    warn "  Consider removing it manually (see uninstall.sh)."
  fi
done

# --- Helper: verify libldacdec is usable -------------------------------------
verify_libldacdec() {
  pkg-config --exists ldacBT-dec || return 1
  [ -f /usr/lib/libldacBT_dec.so ] || return 1
  local tmpd rc
  tmpd="$(mktemp -d)"
  cat > "$tmpd/t.c" <<'EOF'
#include <ldacBT_dec.h>
int main(void) { return 0; }
EOF
  # --no-as-needed forces the linker to actually resolve -lldacBT_dec
  gcc "$tmpd/t.c" -Wl,--no-as-needed \
      $(pkg-config --cflags --libs ldacBT-dec) \
      -o "$tmpd/t" 2>/dev/null
  rc=$?
  rm -rf "$tmpd"
  return $rc
}

# --- Helper: apply the PKGBUILD fix (idempotent) -----------------------------
apply_pkgbuild_fix() {
  local pb="$1"
  if grep -qE '^[[:space:]]*make ldacdec[[:space:]]*$' "$pb"; then
    [ -f "${pb}.orig" ] || cp -n "$pb" "${pb}.orig"
    sed -i -E 's|^([[:space:]]*)make ldacdec[[:space:]]*$|\1make libldacdec.so|' "$pb"
    info "Applied build-target fix to $pb"
  fi
  grep -qE '^[[:space:]]*make libldacdec\.so[[:space:]]*$' "$pb" \
    || die "PKGBUILD fix not applied; inspect $pb"
}

# --- 1. libldacdec -----------------------------------------------------------
info "Step 1: libldacdec"

NEED_LIB_BUILD=1
if pacman -Q libldacdec >/dev/null 2>&1; then
  if verify_libldacdec; then
    info "libldacdec already installed and usable: $(pacman -Q libldacdec)"
    NEED_LIB_BUILD=0
  else
    warn "libldacdec installed but failed verification (pkg-config/so/link test); rebuilding"
  fi
fi

# If a clone exists, keep its PKGBUILD fixed for any future manual rebuild
if [ -d "$BUILD_LIB/.git" ] && [ -f "$BUILD_LIB/PKGBUILD" ]; then
  apply_pkgbuild_fix "$BUILD_LIB/PKGBUILD"
fi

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
fi

info "libldacdec OK: $(pkg-config --modversion ldacBT-dec)"

# --- 2. Build only the LDAC SPA plugin ---------------------------------------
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

info "Meson setup (preserving any previous build dir)"
cd "$SRC_DIR"
PREV=""
if [ -d build ]; then
  PREV="build.prev.$(date +%s)"
  mv build "$PREV"
fi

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
  [ -n "$PREV" ] && [ -d "$PREV" ] && mv "$PREV" build
  die "meson setup failed; see $MESON_OUT"
fi
[ -n "$PREV" ] && rm -rf "$PREV"

grep -qE 'LDAC DEC[[:space:]]*:[[:space:]]*YES' "$MESON_OUT" \
  || die "LDAC DEC not enabled in meson output; see $MESON_OUT"
grep -qE 'ldacbt-dec found:[[:space:]]*YES' "$MESON_OUT" \
  || die "ldacbt-dec dependency not found; is pkg-config working?"

info "Building only libspa-codec-bluez5-ldac.so"
ninja -C "${SRC_DIR}/build" spa/plugins/bluez5/libspa-codec-bluez5-ldac.so

PLUGIN_SO="${SRC_DIR}/build/spa/plugins/bluez5/libspa-codec-bluez5-ldac.so"
[ -f "$PLUGIN_SO" ] || die "plugin .so not produced"
ldd "$PLUGIN_SO" | grep -q 'libldacBT_dec\.so' || die "plugin not linked against decoder"
nm -D --defined-only "$PLUGIN_SO" | grep -q spa_handle_factory_enum \
  || die "spa_handle_factory_enum symbol missing"
sha256sum "$PLUGIN_SO"

# --- 3. Overlay (copy) -------------------------------------------------------
info "Step 3: overlay"
mkdir -p "$OVERLAY_DIR/bluez5"
install -m 0755 "$PLUGIN_SO" "$OVERLAY_SO"
sha256sum "$OVERLAY_SO"
SPA_OUT="$(spa-inspect "$OVERLAY_SO" 2>&1)" \
  || die "spa-inspect failed on overlay .so; check ldd on $OVERLAY_SO"
echo "$SPA_OUT" | grep -q "api.codec.bluez5.media.ldac" \
  || die "LDAC factory not found in spa-inspect output"

# --- 4. WirePlumber drop-in --------------------------------------------------
info "Step 4: WirePlumber SPA_PLUGIN_DIR drop-in"
mkdir -p "$DROPIN_DIR"
if [ -f "$DROPIN_FILE" ]; then
  cp -a "$DROPIN_FILE" "${DROPIN_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
fi
cat > "$DROPIN_FILE" <<EOF
[Service]
Environment="SPA_PLUGIN_DIR=${OVERLAY_DIR}:/usr/lib/spa-0.2"
EOF
cat "$DROPIN_FILE"
systemctl --user daemon-reload
systemctl --user show wireplumber.service -p Environment -p DropInPaths

# --- 5. Restart + verify -----------------------------------------------------
info "Step 5: restart WirePlumber and verify plugin load"
systemctl --user restart wireplumber.service
sleep 1
WP_PID="$(systemctl --user show wireplumber.service -p MainPID --value)"
info "WirePlumber PID: $WP_PID"
grep -qE "$OVERLAY_DIR|libldacBT_dec" "/proc/${WP_PID}/maps" \
  || die "custom plugin not visible in WirePlumber maps; see: journalctl --user -u wireplumber -b"
info "Plugin and decoder confirmed loaded in WirePlumber"

# --- 6. Reconnect + LDAC transport verification ------------------------------
cat <<'PROMPT'

============================================================
ACTION REQUIRED: reconnect your phone

  1. Power-cycle Bluetooth:  bluetoothctl power off; sleep 2; bluetoothctl power on
     (or toggle Bluetooth off/on on the phone)
  2. Reconnect the phone to this PC.
  3. Start playing audio on the phone.
  4. Press Enter here to run the LDAC verification.
============================================================

PROMPT
read -r -p "Press Enter when the phone is reconnected and playing... " _

CONNECTED_DEVS="$(bluetoothctl devices Connected 2>/dev/null | awk '{print $2}' || true)"
if [ -z "$CONNECTED_DEVS" ]; then
  warn "No Bluetooth device currently connected; LDAC verification may fail"
else
  info "Connected device(s): $(echo "$CONNECTED_DEVS" | tr '\n' ' ')"
fi

info "Step 6: BlueZ transport check"
mapfile -t OBJS < <(busctl tree org.bluez 2>/dev/null \
                    | grep -oE '/org/bluez/hci[0-9]+/dev_[^ ]+/fd[0-9]+' || true)
if [ "${#OBJS[@]}" -eq 0 ]; then
  warn "No MediaTransport objects found. Is the phone connected and playing?"
fi

LDAC_FOUND=0
for obj in "${OBJS[@]}"; do
  intro="$(busctl introspect org.bluez "$obj" 2>/dev/null || true)"
  if [ -z "$intro" ]; then
    echo "-- $obj (unreadable) --"
    continue
  fi

  has_iface=0;  echo "$intro" | grep -q 'org.bluez.MediaTransport1' && has_iface=1
  state="$(echo "$intro" | grep -oE '\.State[[:space:]]+.*' | awk '{print $3}' | tr -d '"' || true)"
  codec="$(echo "$intro" | grep -oE '\.Codec[[:space:]]+.*' | awk '{print $3}' || true)"
  cfg_line="$(echo "$intro" | grep -oE '\.Configuration[[:space:]]+.*' || true)"

  dev_mac="$(echo "$obj" | grep -oE 'dev_[0-9A-Fa-f_]+' | sed 's/^dev_//; s/_/:/g' | tr 'a-f' 'A-F' || true)"

  echo
  echo "-- $obj --"
  echo "   device:  ${dev_mac:-unknown}"
  echo "   iface:   $([ "$has_iface" -eq 1 ] && echo 'MediaTransport1 ✓' || echo 'MISSING')"
  echo "   codec:   ${codec:-?}"
  echo "   state:   ${state:-?}"
  [ -n "$cfg_line" ] && echo "   config:  $cfg_line"

  # Decode config bytes when present (8 45 1 0 0 170 0 4 1)
  if echo "$cfg_line" | grep -qE '45 1 0 0.*170 0'; then
    echo "   decoded: Sony vendor 0x0000012D, LDAC codec 0x00AA"
  fi

  # Require: MediaTransport1 + state active + Sony/LDAC config
  if [ "$has_iface" -eq 1 ] \
     && [ "$state" = "active" ] \
     && echo "$cfg_line" | grep -qE '45 1 0 0.*170 0'; then
    if [ -n "$dev_mac" ] && bluetoothctl info "$dev_mac" 2>/dev/null | grep -q 'Connected: yes'; then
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
  echo "    If audio is playing on the PC, check:"
  echo "      journalctl --user -u wireplumber -b | grep -iE 'ldac|a2dp|bluez'"
  echo "      journalctl -b -u bluetooth | grep -iE 'endpoint|a2dp'"
  echo "      pactl list cards | awk '/bluez_card/{p=1} p'"
fi

info "Install log: $LOG"
info "Undo with:   ${SELF_DIR}/uninstall.sh"
info "Rebuild after PipeWire updates: ${SELF_DIR}/rebuild.sh"