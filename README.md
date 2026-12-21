# pipewire-ldac-receiver

Enable **LDAC A2DP Sink** on Arch Linux with PipeWire + WirePlumber — i.e. let a
phone (or any LDAC-capable A2DP Source) **send** LDAC audio to your PC — without
replacing Arch's packaged PipeWire stack.

> **LDAC isn't actually beneficial for most people.** It's another lossy codec
> with more link budget than SBC and a slightly higher theoretical bitrate. This
> project exists for curiosity and because the setup is fun. Don't do it on a
> machine whose audio you depend on.

## What this does

PipeWire 1.6 can decode LDAC, but only when built with the unofficial
`bluez5-codec-ldac-dec` option and linked against an unofficial reverse-engineered
decoder library (`libldacdec`). Arch's `pipewire` package does **not** enable this.

This project installs the minimum needed to receive LDAC:

1. `libldacdec` — the unofficial LDAC decoder (AUR package, with a one-line
   build-target fix).
2. `libspa-codec-bluez5-ldac.so` — rebuilt from PipeWire source matching your
   installed PipeWire version, with `bluez5-codec-ldac-dec=enabled`.
3. A home-directory plugin overlay (copy, not symlink).
4. A single `wireplumber.service` drop-in setting `SPA_PLUGIN_DIR`.

## What this does NOT do

- Does not replace or modify Arch's `pipewire` package or `/usr/lib/spa-0.2`.
- Does not add a `pipewire.service` drop-in. (Ablation during development
  confirmed only WirePlumber needs `SPA_PLUGIN_DIR`.)
- Does not add WirePlumber Bluetooth role/codec config. (WirePlumber's defaults
  already include `a2dp_sink` and `ldac`.)
- Does not patch BlueZ or replace your Bluetooth stack.

## Requirements

- Arch Linux with `pipewire`, `wireplumber`, `bluez` installed and working.
- Build tooling: `base-devel`, `meson`, `ninja`, `git`, `curl`, `pkg-config`,
  `patchelf`.
- A phone (or other device) that supports LDAC as an A2DP **Source**.
- Run as your normal user (not root). `makepkg` will refuse root.

## Quick start

```bash
git clone https://example.invalid/your-user/pipewire-ldac-receiver.git
cd pipewire-ldac-receiver
chmod +x install.sh uninstall.sh rebuild.sh

./install.sh
```

`install.sh` will:

1. Build and install `libldacdec` (sudo password prompt at the install step).
2. Download the matching PipeWire source and build only the LDAC codec plugin.
3. Copy the plugin into `~/.local/lib/pipewire-spa-test/bluez5/`.
4. Write `~/.config/systemd/user/wireplumber.service.d/ldac.conf`.
5. Restart WirePlumber and verify the plugin + decoder loaded into it.
6. Prompt you to **power-cycle Bluetooth and reconnect your phone**.
7. Verify the BlueZ A2DP transport shows the Sony/LDAC config bytes.

If everything works you will see:

```
>>> LDAC configuration detected on /org/bluez/hci0/dev_XX_XX_XX_XX_XX_XX/fd0
==> LDAC transport detected - SUCCESS
```

## Verify manually

With audio playing from the phone:

```bash
# BlueZ transport should show Codec=255 (vendor-specific), LDAC config bytes
busctl introspect org.bluez /org/bluez/hci0/dev_XX_.../fd0 \
  | grep -E 'MediaTransport1|\.Codec|\.Configuration|\.State'

# A bluez_input.<mac> source should be routed to your speakers
wpctl status -n | sed -n '/Streams:/,/^Video/p'
```

The `.Configuration` bytes start `8 45 1 0 0 170 0 ...`. Parsed:
`45 1 0 0` = Sony vendor ID (0x0000012D), `170 0` = LDAC codec ID (0x00AA).

> **Note on `pactl list cards`:** the phone card may still show only
> `off` and `audio-gateway` even when LDAC is working. That's cosmetic — the
> audio path is the `bluez_input.<mac>` source node, not an `a2dp-sink`
> profile label. Do not chase the card profiles.

## Rebuild after a PipeWire update

A PipeWire update changes the SPA codec ABI version the plugin links against.
Re-run:

```bash
./rebuild.sh
```

It detects the new PipeWire version, downloads the matching source, rebuilds
the plugin, updates the overlay, and restarts WirePlumber. Reconnect the phone
afterward.

## Undo

```bash
./uninstall.sh            # remove drop-in, overlay, libldacdec; keep build dirs
./uninstall.sh --purge    # also remove build dirs and install notes
```

## Caveats

- **Unofficial decoder.** `libldacdec` is a reverse-engineered C library that
  parses audio data sent by devices you've paired. The risk is small, but it's
  more exposure than a normal package.
- **Unofficial build.** The plugin is built from PipeWire source with a
  non-default option. It is not supported by upstream.
- **Breaks on PipeWire updates** unless you re-run `rebuild.sh`.
- **Silent failure mode.** There are reports of the LDAC decoder failing at
  runtime (LDAC advertised, audio silently stops) rather than falling back to
  SBC/AAC. If you lose audio after a reconnect, check:
  `journalctl --user -u wireplumber -b | grep -iE 'ldac|decoder'`.
- **LDAC isn't beneficial** for most listening; SBC/AAC are fine.

## Files created

| Path | What |
|---|---|
| `~/.local/lib/pipewire-spa-test/bluez5/libspa-codec-bluez5-ldac.so` | Custom decoder-enabled plugin |
| `~/.config/systemd/user/wireplumber.service.d/ldac.conf` | `SPA_PLUGIN_DIR` drop-in |
| `~/build-pipewire/pipewire-<ver>/` | PipeWire source + build dir |
| `~/build-libldacdec/` | AUR clone used to build `libldacdec` |
| `~/ldac-install-notes/` | Install logs |

System files touched: **none** (except `libldacdec` package install, removed by `uninstall.sh`).

## Credits & license

- `libldacdec` (AUR) by EliasofWaffle, based on
  [anonymix007/libldacdec](https://github.com/anonymix007/libldacdec) (Apache-2.0).
- PipeWire itself and its LDAC codec plugins (MIT).
- This repository's scripts: **MIT**.

The decoder is unofficial and reverse-engineered. Use at your own risk.
