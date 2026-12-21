#!/usr/bin/env bash
# pipewire-ldac-receiver/uninstall.sh
# Reverses install.sh. Only removes libldacdec if the installer installed it
# (per the state file). Never modifies /usr/lib/spa-0.2.

set -euo pipefail

VERSION="0.2.2"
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
  grep -Fq "$MARKER" "$f" && return 0
  grep -Fq "$EXPECTED_LINE" "$f" && return 0
  return 1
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

if [ -d "$OVERLAY_DIR" ]; then
  info "Removing overlay: $OVERLAY_DIR"
  rm -rfv "$OVERLAY_DIR"
  rmdir "$HOME/.local/lib" 2>/dev/null || true
else
  warn "overlay not present: $OVERLAY_DIR"
fi

info "Reloading systemd user units and restarting WirePlumber"
systemctl --user daemon-reload
systemctl --user restart wireplumber.service || warn "wireplumber restart failed"

INSTALLED_LIB_BY_US=no
if [ -f "$STATE_FILE" ]; then
  STATE_VAL="$(grep -oE '^installed_libldacdec=.*' "$STATE_FILE" | cut -d= -f2 || true)"
  [ -n "${STATE_VAL:-}" ] && INSTALLED_LIB_BY_US="$STATE_VAL"
fi

if [ "$REMOVE_PKG" -eq 1 ]; then
  if ! pacman -Q libldacdec >/dev/null 2>&1; then
    warn "libldacdec not installed"
  elif [ "$INSTALLED_LIB_BY_US" = "yes" ]; then
    info "Removing libldacdec (installed by ${MARKER})"
    sudo pacman -Rns libldacdec
  else
    warn "libldacdec was already installed before ${MARKER}; leaving it in place"
    warn "  Pass --no-package to silence this, or remove manually if you want"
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