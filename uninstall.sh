#!/usr/bin/env bash
# pipewire-ldac-receiver/uninstall.sh
# Reverses install.sh. Only removes libldacdec if this project installed it.
# Never modifies /usr/lib/spa-0.2.

set -euo pipefail

VERSION="0.2.3"
MARKER="pipewire-ldac-receiver"
PURGE=0
REMOVE_PKG=1
FORCE_LEGACY=0

for arg in "$@"; do
  case "$arg" in
    --purge)        PURGE=1 ;;
    --no-package)   REMOVE_PKG=0 ;;
    --force-legacy) FORCE_LEGACY=1 ;;
    -h|--help)
      cat <<'HLP'
Usage: uninstall.sh [--purge] [--no-package] [--force-legacy]
  --purge         Also remove build dirs, notes, and state file
  --no-package    Do not run pacman -Rns libldacdec
  --force-legacy  Also remove legacy pipewire.service drop-ins if present
HLP
      exit 0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

OVERLAY_DIR="${HOME}/.local/lib/pipewire-spa-test"
OVERLAY_SO="${OVERLAY_DIR}/bluez5/libspa-codec-bluez5-ldac.so"
DROPIN_DIR="${HOME}/.config/systemd/user/wireplumber.service.d"
DROPIN_FILE="${DROPIN_DIR}/ldac.conf"
BUILD_LIB="${HOME}/build-libldacdec"
BUILD_PW="${HOME}/build-pipewire"
NOTES_DIR="${HOME}/ldac-install-notes"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/${MARKER}"
STATE_FILE="${STATE_DIR}/state"
EXPECTED_LINE="Environment=\"SPA_PLUGIN_DIR=${OVERLAY_DIR}:/usr/lib/spa-0.2\""

info() { printf '\n==> %s\n' "$*"; }
warn() { printf '\n!!! %s\n' "$*" >&2; }

info "${MARKER} uninstall v${VERSION}"

is_ours() {
  local f="$1"
  [ -f "$f" ] || return 1
  # Match the exact comment line install.sh writes, not a bare substring, so
  # an unrelated file that merely mentions the project name is not removed.
  if grep -Fxq "# $MARKER" "$f"; then return 0; fi
  if grep -Fxq "$EXPECTED_LINE" "$f"; then return 0; fi
  return 1
}

read_state() {
  local key="$1" default="$2" v
  # head -n1: state files are rewritten wholesale, but be defensive against
  # duplicate keys so a malformed file can't produce a multi-line value.
  v="$(grep -oE "^${key}=.*" "$STATE_FILE" 2>/dev/null | head -n1 | cut -d= -f2- || true)"
  printf '%s' "${v:-$default}"
}

if [ -f "$DROPIN_FILE" ]; then
  if is_ours "$DROPIN_FILE"; then
    info "Removing drop-in: $DROPIN_FILE"
    rm -fv "$DROPIN_FILE"
  else
    warn "Drop-in at $DROPIN_FILE does not look like ours; leaving it alone"
  fi

  mapfile -t BACKUPS < <(command ls -1t "${DROPIN_FILE}".bak.* 2>/dev/null || true)
  if [ "${#BACKUPS[@]}" -gt 0 ]; then
    RESTORED=0
    for b in "${BACKUPS[@]}"; do
      if is_ours "$b"; then
        rm -fv "$b"
        continue
      fi
      if [ "$RESTORED" -eq 0 ] && [ ! -f "$DROPIN_FILE" ]; then
        info "Restoring previous drop-in from: $b"
        cp -fv "$b" "$DROPIN_FILE"
        rm -fv "$b"
        RESTORED=1
      else
        warn "Leaving backup untouched: $b"
      fi
    done
    [ "$RESTORED" -eq 0 ] && info "No previous drop-in to restore"
  fi

  rmdir "$DROPIN_DIR" 2>/dev/null || true
else
  warn "drop-in not present: $DROPIN_FILE"
fi

LEGACY_FILES=()
for legacy in "$HOME/.config/systemd/user/pipewire.service.d/ldac-test.conf" \
              "$HOME/.config/systemd/user/pipewire.service.d/ldac.conf"; do
  [ -f "$legacy" ] && LEGACY_FILES+=("$legacy")
done
if [ "${#LEGACY_FILES[@]}" -gt 0 ]; then
  for legacy in "${LEGACY_FILES[@]}"; do
    if [ "$FORCE_LEGACY" -eq 1 ]; then
      info "Removing legacy drop-in: $legacy"
      rm -fv "$legacy"
    else
      warn "Legacy drop-in present but NOT removed: $legacy (use --force-legacy)"
    fi
  done
  [ "$FORCE_LEGACY" -eq 1 ] && rmdir "$HOME/.config/systemd/user/pipewire.service.d" 2>/dev/null || true
fi

if [ -f "$OVERLAY_SO" ]; then
  info "Removing plugin: $OVERLAY_SO"
  rm -fv "$OVERLAY_SO"
else
  warn "plugin not present: $OVERLAY_SO"
fi
rmdir "$OVERLAY_DIR/bluez5" 2>/dev/null || true
rmdir "$OVERLAY_DIR" 2>/dev/null || true
rmdir "$HOME/.local/lib" 2>/dev/null || true

info "Reloading systemd user units and restarting WirePlumber"
systemctl --user daemon-reload
systemctl --user restart wireplumber.service || warn "wireplumber restart failed"

STATE_LIB="$(read_state installed_libldacdec no)"
STATE_COMPLETE="$(read_state install_complete no)"

if [ "$REMOVE_PKG" -eq 1 ]; then
  if ! pacman -Q libldacdec >/dev/null 2>&1; then
    warn "libldacdec not installed"
  elif [ "$STATE_LIB" = "yes" ]; then
    if [ "$STATE_COMPLETE" = "no" ]; then
      warn "Previous install did not complete, but this project installed libldacdec"
      warn "Removing it now"
    fi
    info "Removing libldacdec (installed by ${MARKER})"
    sudo pacman -Rns libldacdec
  else
    warn "libldacdec was already installed before ${MARKER}; leaving it in place"
    warn "  Use --no-package to silence, or remove manually"
  fi
else
  warn "skipping pacman -Rns libldacdec (--no-package)"
fi

if [ "$PURGE" -eq 1 ]; then
  info "Purging build dirs, notes, and state"
  rm -rfv "$BUILD_LIB" "$BUILD_PW" "$NOTES_DIR" "$STATE_DIR"
else
  info "Keeping build dirs, notes, and state (use --purge to remove)"
fi

info "Uninstall complete."