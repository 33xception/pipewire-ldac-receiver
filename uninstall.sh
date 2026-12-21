#!/usr/bin/env bash
# pipewire-ldac-receiver/uninstall.sh
# Reverses install.sh. Does NOT touch /usr/lib/spa-0.2 or WirePlumber defaults.
#
# Usage:
#   ./uninstall.sh                    # remove drop-in, overlay, libldacdec; keep build dirs
#   ./uninstall.sh --purge            # also remove build dirs and install notes
#   ./uninstall.sh --no-package       # skip pacman -Rns libldacdec
#   ./uninstall.sh --force-legacy     # remove legacy pipewire.service drop-ins (off by default)

set -euo pipefail

VERSION="0.2.1"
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
  --purge         Also remove ~/build-pipewire, ~/build-libldacdec, ~/ldac-install-notes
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

info() { printf '\n==> %s\n' "$*"; }
warn() { printf '\n!!! %s\n' "$*" >&2; }

info "pipewire-ldac-receiver uninstall v${VERSION}"

# Expected content we would have written, used to identify our own backups
EXPECTED_DROPIN="Environment=\"SPA_PLUGIN_DIR=${OVERLAY_DIR}:/usr/lib/spa-0.2\""

# 1. WirePlumber drop-in (ours) + restore backup if a non-ours one exists
if [ -f "$DROPIN_FILE" ]; then
  info "Removing drop-in: $DROPIN_FILE"
  rm -fv "$DROPIN_FILE"

  mapfile -t BACKUPS < <(command ls -1t "${DROPIN_FILE}".bak.* 2>/dev/null || true)
  if [ "${#BACKUPS[@]}" -gt 0 ]; then
    RESTORED=0
    for b in "${BACKUPS[@]}"; do
      if grep -Fq "$EXPECTED_DROPIN" "$b"; then
        # Our own config from a prior install.sh run — not worth restoring
        continue
      else
        info "Restoring previous drop-in from backup: $b"
        cp -fv "$b" "$DROPIN_FILE"
        RESTORED=1
        break
      fi
    done
    # Clean up all backups
    for b in "${BACKUPS[@]}"; do
      rm -fv "$b"
    done
    [ "$RESTORED" -eq 0 ] && info "All backups matched our own config; nothing to restore"
  fi

  rmdir "$DROPIN_DIR" 2>/dev/null || true
else
  warn "drop-in not present: $DROPIN_FILE"
fi

# Legacy pipewire.service drop-ins — warn only unless --force-legacy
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
      warn "Legacy drop-in present but NOT removed: $legacy"
      warn "  Use --force-legacy to remove, or delete manually."
    fi
  done
  [ "$FORCE_LEGACY" -eq 1 ] && rmdir "$HOME/.config/systemd/user/pipewire.service.d" 2>/dev/null || true
fi

# 2. Overlay
if [ -d "$OVERLAY_DIR" ]; then
  info "Removing overlay: $OVERLAY_DIR"
  rm -rfv "$OVERLAY_DIR"
  rmdir "$HOME/.local/lib" 2>/dev/null || true
else
  warn "overlay not present: $OVERLAY_DIR"
fi

# 3. Reload + restart
info "Reloading systemd user units and restarting WirePlumber"
systemctl --user daemon-reload
systemctl --user restart wireplumber.service || warn "wireplumber restart failed"

# 4. libldacdec package
if [ "$REMOVE_PKG" -eq 1 ]; then
  if pacman -Q libldacdec >/dev/null 2>&1; then
    info "Removing libldacdec (sudo password prompt expected)"
    sudo pacman -Rns libldacdec
  else
    warn "libldacdec not installed"
  fi
else
  warn "skipping pacman -Rns libldacdec (--no-package)"
fi

# 5. Optional purge
if [ "$PURGE" -eq 1 ]; then
  info "Purging build dirs and install notes"
  rm -rfv "$BUILD_LIB" "$BUILD_PW" "$NOTES_DIR"
else
  info "Keeping build dirs and notes (use --purge to remove)"
fi

info "Uninstall complete."
info "Stock Arch now exposes only off/audio-gateway for the phone card (expected)."