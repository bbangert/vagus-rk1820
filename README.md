# RK1820 for Vagus

A [Vagus](https://github.com/bbangert/vagus) app repository with one app,
`rk1820`, that brings up the Rockchip RK1820 NPU card on the Seeed reComputer
RK3576 and keeps it available to other apps.

On every start the app loads the card's firmware if the card needs it, starts
Rockchip's `rknn3_transfer_proxy`, publishes the matching client library to
`/share`, and then watches both. Apps that run inference talk to the card
through that proxy.

## Licence

This repository and the image it builds contain **no Rockchip files**: no
firmware, tools, libraries, scripts or documentation. The code here is
Apache-2.0 (see [LICENSE](LICENSE)).

The app gets Rockchip's RKNN3 runtime package
(`rknn3-rk182x-m2_v1.2.0_arm64.deb`) on your board, at first start, either by
downloading it from Rockchip's public download share or from a copy you put in
the app's config folder. You obtain and use those files under Rockchip's terms;
nothing is re-hosted by this project. The package is used only if its SHA-256
matches the pin in [`rk1820/pins.env`](rk1820/pins.env), and each file taken
from it is checked against its own pin before it runs.

## Requirements

- reComputer RK3576 with the RK1820 M.2 2280 card fitted and its 12 V lead
  plugged into the IO board's power connector.
- A Vagus release whose system image loads the `pcie-rkep` driver at boot when
  the card is present, so that `/dev/pcie-rkep-0000:01:00.0` exists before
  apps start. Vagus 0.17.0 does not do this yet.
- Network access at first start, or the package dropped in by hand (below).

## Install

1. In the app store, open **Repositories** and add
   `https://github.com/bbangert/vagus-rk1820`.
2. Install **RK1820 accelerator** and start it. It starts on every boot by
   itself from then on.
3. The log shows `card 0000:01:00.0 is Online, health OK` once the card is
   ready: about 6 s after the first start when the card needed firmware.

### Without network

Copy `rknn3-rk182x-m2_v1.2.0_arm64.deb` into the app's config folder and
restart the app. On the board that folder is
`/data/addon_configs/e3e0f8d5_rk1820/`; apps that map all app configs (Samba,
SSH) show it as `/addon_configs/e3e0f8d5_rk1820/`. The `e3e0f8d5` prefix is
Vagus's slug for this repository URL. A file with any other hash is refused
with a log line naming the hash it has and the one it needs.

The app keeps an unpacked copy in its own `/data`, so later starts need
neither the network nor the dropped file.

## Using the card from another app

The client app needs:

```yaml
host_network: true
devices:
  - /dev/dma_heap/system
map:
  - type: share
    read_only: true
```

and `LD_LIBRARY_PATH=/share/rk1820/current/lib` when it loads
`librknn3_api.so`. `current` always points at the library from the same
package as the running proxy and firmware (they must be the same build), and
`/share/rk1820/current/VERSION` names it. The image needs glibc 2.17 or newer
and libstdc++.

Clients choose cores with the core mask; concurrent clients should use
different cores.

A client started before the card is ready fails to connect; retry, or give the
client `startup: application` so it starts after this app's `initialize`
stage.

## Security

The proxy listens on `127.0.0.1:18898` and `127.0.0.1:18821` and on the
abstract unix sockets `@transfer_proxy3` and `@transfer_proxy3_<id>`, all in
the host's network namespace, without authentication. **Every host-network app
on the board, not only the ones meant to use the card, can drive it.**

Any app that maps `share` read-write can replace the library clients load from
`/share/rk1820`.

The app itself runs Rockchip's binaries as root in a container that has no
added capabilities and access to the card's device node only.

## Known limits

- **Concurrent clients need separate cores.** The card has eight NPU cores,
  and a model's core count is fixed when it is converted (`core_num` in
  RKNN3-Toolkit's config). Two clients running at once on different cores (a
  detector on core mask 0x01 with a re-ID model on 0x02, and two detectors on
  0x01 and 0x02) each ran at their solo speed. A core mask wider than the
  model was built for is rejected (`core_mask 0x3 does not match core number
  1`). More than two concurrent clients, and clients sharing one core, have not
  been measured.
- **Firmware after every boot.** A reboot puts the card back in MaskROM, so
  the firmware is pushed again each boot. Restarting the app does not re-push:
  stopping it takes under a second and leaves the card loaded.
- **Fan noise until the app starts.** The card's fan runs at full speed from
  power-on until its firmware is loaded. Booting without a network connection
  lengthens this, because Vagus holds apps back while it waits for one.
- **A wedged card needs a reboot.** If the card reports itself loaded but not
  healthy, the app logs it and waits; it never pushes firmware to a card that
  is not in MaskROM.
- **The device node is read when the app starts.** If the driver loads later,
  restart the app.
- Only `pcie_upgrade_tool` `ld`, `td` and `uf … -reset` are ever run; never the
  commands that reset the card or write its storage.

## Versions

`version` in [`rk1820/config.yaml`](rk1820/config.yaml) is
`<RKNN3 version>-<recipe revision>`, e.g. `1.2.0-1`, and is also the image tag
Vagus pulls (`ghcr.io/bbangert/vagus-rk1820:<version>`).

- A change to this repo only: bump the revision.
- A new RKNN3 release: update every pin in `rk1820/pins.env` together (the
  package and the six files in it) and set the version to
  `<new RKNN3 version>-1`. Use only the M.2 2280 package; the 2242 package's
  firmware is for a different card.

Release by tagging `v<version>` on `main`; CI builds the arm64 image, runs the
tests inside it and pushes it. CI refuses to overwrite a published version.
Vagus reads `config.yaml` from `main`, so tag right after merging a version
bump, or the store offers a version whose image does not exist yet.

## Development

```sh
sh tests/run.sh                        # the image's shell (dash)
RK1820_SH="busybox sh" sh tests/run.sh # busybox ash
sh tests/mutations.sh                  # each mutant must fail a test
shellcheck -s sh rk1820/rootfs/usr/bin/rk1820-run tests/*.sh tests/stubs/*
```

The tests run `rk1820-run` against stub tools packed into throwaway `.deb`
files; they need `dpkg-deb` and coreutils, nothing from Rockchip.
