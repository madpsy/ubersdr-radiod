# ubersdr-radiod

Container build for [ka9q-radio](https://github.com/ka9q/ka9q-radio)'s `radiod`,
as UberSDR uses it.

**This is a build wrapper, not a fork.** Upstream source is fetched at build time
and compiled unmodified. What this repo adds is the container, our configuration,
and the entrypoint. It replaces the old `madpsy/ka9q-radio` fork, whose local
changes have either been absorbed upstream or moved into UberSDR itself.

## Layout

```
UPSTREAM_REF                  upstream commit this image is pinned to
HL2_REF                       hermeslite2 commit the hl2 driver is built from
VERSION                       release number published alongside :latest
sync-upstream.sh              keeps upstream/ (untracked) at the pinned commit
Dockerfile                    two-stage build: fetch + compile, then a slim runtime
build.sh                      buildx wrapper (multi-arch, pin management)
config/radiod@ubersdr.conf    seeded into the config volume on first run (RX888)
config/radiod@ubersdr-hl2.conf    the same for a Hermes-Lite 2 (RADIOD_FRONTEND=hl2)
config/radiod@ubersdr-web888.conf    the same for a Web-888 (RADIOD_FRONTEND=web888)
drivers/web888.c              the web888 driver, copied from kiwi-offload; see drivers/README.md
config/presets.conf           baked to /etc/radio/presets.conf, overrides upstream's
entrypoint/start-radiod.sh    config migration, rx888 firmware, multicast, exec radiod
entrypoint/*.py              background helpers the UberSDR admin panel reads
patches/                      empty by design; see patches/README.md
```

## Build

```sh
./build.sh --amd64                     # local single-arch build, loaded into docker
./build.sh                             # amd64 + arm64, result stays in the build cache
./build.sh --tag testing --push        # publish madpsy/ka9q-radio:testing
./build.sh --latest --push             # publish the VERSION number and move :latest to it
```

### CPU targets

On amd64 radiod and the hl2 and web888 drivers are compiled for **x86-64-v3** (AVX2, FMA): the
image needs a CPU with AVX2, as UberSDR's install-hub.sh has long required, and its
entrypoint says so and stays idle on one without. On arm64 they are compiled for
the ARMv8-A baseline (NEON). FFTW stays Ubuntu's package on purpose: wisdom loads
only into the FFTW build that generated it, so changing the library would leave
every instance's wisdom, and the community catalog's, unreadable.

### Image name and the `latest` tag

Images publish to **`madpsy/ka9q-radio`** — the same Docker Hub repository the
old fork used. That is deliberate: deployments already pull
`madpsy/ka9q-radio:latest`, so finishing the migration is a single tag push
rather than a compose edit on every instance.

The consequence is that this repository holds two lineages: fork builds up to
`0.8.3`, and upstream-based builds from `testing` onward. So `latest` is
strictly opt-in:

- it is written **only** when you pass `--latest`
- an ordinary `--tag` push never writes or moves it
- `--tag latest` is refused outright
- the script prints the tag list and whether `latest` is affected before building

**Moving `latest` switches every deployment on its next pull.** To roll back to
the last fork build:

```sh
docker buildx imagetools create -t madpsy/ka9q-radio:latest madpsy/ka9q-radio:0.8.3
```

`0.8.3` and the pre-migration `latest` are the same digest
(`sha256:ebbafeab…`), so that retag restores exactly what was running before.

### The `VERSION` file

`VERSION` holds the release number this repository publishes — a single line,
`0.9.0` for the first upstream-based release, picking up from the fork's `0.8.3`.

`--latest` always publishes that number as a tag alongside `latest`:

```sh
./build.sh --latest --push     # publishes :0.9.0 and points :latest at it
```

The two move together on purpose. `latest` on its own is a moving target nobody
can name; pairing it with a fixed number means whatever is running is always
pullable by version, which is exactly what the rollback above needs.

Bump `VERSION` in the same commit as the change it ships. Pushing a version that
is already on Docker Hub is refused — the script checks before building:

```
madpsy/ka9q-radio:0.9.0 is already published.
Bump VERSION for this release, or pass --force-version to overwrite it.
```

`--tag` is unaffected and still ignores `VERSION`, so throwaway pushes
(`--tag testing --push`) never consume a release number.

`docker-compose.yml` in the UberSDR repo should point its radiod service at this
directory as the build context.

## Upstream version

`UPSTREAM_REF` pins the exact commit built. It is a commit SHA rather than a tag
because ka9q-radio publishes no tags — releases are marked by commit message.

```sh
./build.sh --ref main         # one-off build against upstream tip
./build.sh --update           # move the pin to tip and build
./build.sh --no-sync          # don't refresh the upstream/ checkout
```

### Reading the code that was built

The Dockerfile fetches upstream itself, shallow, inside the build — right for the
build, useless for reading, because nothing lands on disk. `sync-upstream.sh`
keeps a full checkout at `upstream/` on the same commit:

```sh
./sync-upstream.sh              # put upstream/ at the pinned UPSTREAM_REF
./sync-upstream.sh --ref main   # ...at upstream tip instead
```

`build.sh` runs it before every build, so `upstream/` matches the image you just
made; `--no-sync` skips that. It is advisory — if the sync fails (offline, or you
have edits in `upstream/`) the build still goes ahead and prints a warning, since
the image never depends on this copy.

`upstream/` is gitignored and in `.dockerignore`, and the checkout is detached.
It is disposable: delete it and re-run to get it back. Keeping it out of the tree
is the point of the repo — `UPSTREAM_REF` stays the single source of truth for
what gets built, and there is no second copy of upstream to quietly drift from
it. The full history is what makes it worth having:

```sh
git -C upstream log --oneline <old-pin>..<new-pin>   # what a bump actually changes
git -C upstream apply --check ../patches/*.patch     # do our patches still apply?
```

Pinning is deliberate. Upstream moves quickly and has made changes that break us
silently rather than loudly — `blocktime` switched from milliseconds to seconds,
the rx888 `calibrate` key was replaced by `reference`, the `pl` binary was
dropped. A floating build turns any of those into a mystery outage. `--update`
prints the checklist worth walking before shipping a bump.

## What the entrypoint does

1. Seeds `/etc/ka9q-radio` from the packaged template on first run: the RX888
   one, or with `RADIOD_FRONTEND=hl2` or `web888` the Hermes-Lite 2 or Web-888
   one (see Configuration).
2. **Migrates legacy config in place.** That directory is a persistent volume:
   seeded once, never updated, so an existing deployment still holds old syntax
   and no operator can be expected to know it moved. Handled automatically:
   - `blocktime` in milliseconds → seconds (any value ≥ 1 is divided by 1000;
     idempotent, since legal second-values are all < 1)
   - rx888 `calibrate` → `reference = 27e6 × (1 + calibrate)`, preserving a
     calibrated receiver's correction rather than silently discarding it
   The original is kept once as `<config>.pre-upstream`, and every change is
   logged with a `MIGRATION:` prefix.
3. **Programs an unprogrammed RX888.** Upstream moved FX3 firmware loading out
   of radiod into the separate `rx888_boot` daemon, launched by a udev rule and
   a systemd unit. radiod's `firmware` key now defaults to empty and its device
   scan matches only the programmed product id `0x00f1`, so a device sitting in
   bootloader mode at `04b4:00f3` is ignored and radiod exits with
   `rx888_usb_init() failed`. This image has neither udev nor systemd, so the
   entrypoint runs `rx888_boot` itself — same binary, same firmware, read from
   upstream's `/etc/radio/rx888_bootfile.conf` — then polls
   `/sys/bus/usb/devices` until the device reappears at `04b4:00f1`, up to
   `RX888_SETTLE_SECONDS` (10). A no-op with any other front end, and on a
   restart where the device is already programmed.
4. Enables multicast on `eth0` and `lo`.
5. Signals UberSDR that radiod has restarted.
6. Starts the restart watcher and the per-thread CPU stats writer.
7. `exec`s radiod as PID 1.

## Configuration

**`config/radiod@ubersdr.conf`** is a template. It is copied into the config
volume on first run and is editable after that, including through the UberSDR
admin panel.

**`config/radiod@ubersdr-hl2.conf`** is its counterpart for a Hermes-Lite 2, and
**`config/radiod@ubersdr-web888.conf`** for a Web-888. The front end is chosen
once, at install, by the container's environment:

| variable | |
|---|---|
| `RADIOD_FRONTEND` | `rx888` (the default), `hl2` or `web888`: which template seeds the volume |
| `HL2_ADDRESS` | with `hl2`: the radio's address, written into `[hl2]` (without it the driver looks for the radio by broadcast) |
| `WEB888_ADDRESS` | with `web888`: its address, written into `[web888]` (without it `169.254.88.88`, which a Web-888 gives itself with no DHCP server) |

They are read only when the volume is empty. An existing config is never
replaced, so setting them later changes nothing, and an install without them
gets the RX888 config as before. An unknown front end or a malformed address
stops the container before anything is written.

**`config/presets.conf`** is not. It is baked to `/etc/radio/presets.conf`, which
radiod's `dist_path()` checks before its own packaged copy — so it overrides
upstream without modifying it.

It is kept out of the volume on purpose. UberSDR hardcodes values that must agree
with these presets: sample rate per mode (`GetSampleRateForMode` in `config.go`),
the AGC defaults, and the always-open FM squelch that lets UberSDR gate audio
itself. An operator editing presets breaks audio in ways that look like UberSDR
bugs. Change it here, in version control, and rebuild.

Upstream's own `presets.conf` differs from ours in ways that matter — its `am`
and `sam` run at 12k where UberSDR expects 24k, its FM presets omit the
always-open squelch, and it has none of the wide `iq48`/`iq96`/`iq192`/`iq384`
modes. Ours is the authority; diff the two on each upstream bump.

## Drivers

Built as `.so` plugins, selected by `ENABLE_*` build args. airspy, airspyhf,
bladerf, funcube, hackrf, rtlsdr, rx888 and sig_gen are on. `fobos` and
`hydrasdr` are off because Ubuntu 24.04 packages no `libfobos-dev` or
`libhydrasdr-dev`; `sdrplay` is off upstream too, for its proprietary API.

```sh
docker buildx build --build-arg ENABLE_BLADERF=0 ...
```

**hl2** (the Hermes-Lite 2) is not in upstream. Its driver is `radiod/hl2.c` in
[hermeslite2](https://github.com/madpsy/hermeslite2/tree/main/radiod), fetched
at the commit in `HL2_REF` and compiled against this same patched tree, because
a driver uses radiod's structures directly. It is a single file built by
upstream's own `%.so: %.o` rule, so no patch is involved. `ENABLE_HL2=0` leaves
it out. The image records it in `/usr/local/share/ka9q-radio/EXTRA_DRIVERS`
(next to `APPLIED_PATCHES`). To move it, put the new hermeslite2 commit SHA in
`HL2_REF`. `config/radiod@ubersdr-hl2.conf` is the config for it, seeded with
`RADIOD_FRONTEND=hl2`; hermeslite2's `radiod/README.md` has the rest of its keys
and the networking and CPU notes. The template's `[hl2]` section lists the usual
keys commented out, among them `filter = hpf` for a radio with an N2ADR filter
board (its receive high-pass filter keeps medium wave out of the ADC).

**web888** (a Web-888 running [kiwi-offload](https://github.com/madpsy/kiwi-offload#web-888)
from its [SD card image](https://github.com/madpsy/kiwi-offload/releases/tag/web888-card))
is not in upstream either. Its driver is `drivers/web888.c`, a copy of kiwi-offload's
(`drivers/README.md` says why it is copied), built the same way; `ENABLE_WEB888=0`
leaves it out. It gives radiod 0-32.4 MHz at 64.8 MS/s, an RX888's rate, so the
FFT and its wisdom are an RX888's. `config/radiod@ubersdr-web888.conf` is its
config, and kiwi-offload's `radiod/README.md` has the rest of its keys. The stream
is about 930 Mbit/s: the Web-888 needs a network port of its own, reached over a
macvlan network or host networking, not through Docker's bridge, whose address
translation does not let the stream back in.

## Related

`UPSTREAM_RADIOD_MIGRATION.md` in the `ka9q_ubersdr` repo records why the fork
was retired, which of its changes were absorbed upstream, what moved into
UberSDR, and the verification steps for the switchover.

## Licence

[ka9q-radio](https://github.com/ka9q/ka9q-radio) is Copyright Phil Karn KA9Q and
licensed under the GNU General Public License v3. It is fetched at build time
and compiled unmodified; none of it is vendored here.

`config/presets.conf` is the exception: it is a modified copy of upstream's
`share/presets.conf`, so it is GPLv3 too, and carries that notice in its header.

The rest — Dockerfile, entrypoint, build script — is original to this repo.
