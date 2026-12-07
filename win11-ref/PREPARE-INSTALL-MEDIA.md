# Prepare the Windows 11 install media

Run by the **media owner, from a workstation with the Incus client** (written
for macOS; any Unix shell works). It turns a stock Windows 11 ISO into an ISO
with the VirtIO drivers injected, archives the result, and imports it into the
target Incus host as the ISO volume the OpenTofu configuration boots from.

The output volume is the **hand-off contract** with the rest of this
implementation:

| | |
|---|---|
| Volume name | `win11-24h2-install` |
| Pool | the target pool (`TARGET_POOL`; for the reference target, see [docs/ENVIRONMENT.md](docs/ENVIRONMENT.md)) |
| Type / content type | `custom` / `iso` |
| Metadata | in the volume **`description`**, as `key=value` tokens (see step 13) |

Steps marked **(not dry-run tested)** could not be run by the agent, because
they need the Windows ISO. Everything else was executed in a dry run on the
target host (see "Dry run record" at the end).

---

## 1. Purpose and overview

`distrobuilder repack-windows` mounts the Windows ISO, injects the VirtIO
drivers (storage, network, balloon, input, RNG, serial, **viosock**, GPU, fs)
into both `boot.wim` (the installer) and every image in `install.wim` (the
installed OS), and writes a new UEFI-bootable ISO. With the drivers in place,
Windows Setup sees the VirtIO SCSI disk and network without a driver disk.

distrobuilder **does not run in an Incus container**: it needs loop mounts
(UDF and ISO9660) and an overlay filesystem, which an unprivileged container
can't do. So the build runs in a **disposable VM**, which is deleted at the end.

```
  Workstation (incus client)               Build host (any Incus host)
  ──────────────────────────               ──────────────────────────────
  SRC_ISO + ARCHIVE_DIR          ─push──▶   BUILD_VM (Ubuntu LTS, distrobuilder)
  ARTIFACT_DIR (.incus.iso etc.) ◀─pull──     /root/build/{src,out,cache}
        │
        └── incus storage volume import ──────────────┐
                                                       ▼
                                          Target host: TARGET_POOL/win11-24h2-install
                                          (read, never owned, by tofu)
```

The build host and the target host may be the same machine.

## 2. Prerequisites and version checks

- Incus client and servers 7.x (written and tested against **7.7**).
- The build host can run a VM with 4 vCPU, 4 GiB RAM and a 50 GiB disk, and
  has a managed network with outbound internet (the build VM downloads
  packages, Go modules and the VirtIO ISO).
- On the workstation: `shasum`, about 2× the ISO size of free disk in
  `ARTIFACT_DIR` and `ARCHIVE_DIR` (roughly 15 GB in total).
- The source ISO: `en-us_windows_11_consumer_editions_version_24h2_x64_dvd_1d5fcad3.iso`
  (multi-edition consumer media; the edition is picked at install time).

```sh
incus version                                    # client 7.7
incus remote list
incus info "$BUILD_REMOTE:"  | grep server_version
incus info "$TARGET_REMOTE:" | grep server_version
```

## 3. Variables

Set these once per shell. Nothing below hard-codes a host, remote or path.

```sh
# Where the build VM runs, and where the volume ends up
BUILD_REMOTE=my-build-host          # incus remote name
BUILD_POOL=default                  # storage pool on the build host
BUILD_NETWORK=incusbr0              # managed network with outbound internet on the build host
TARGET_REMOTE=my-target-host        # incus remote name of the target host
TARGET_POOL=default                 # pool for the ISO volume (same pool the VM's root disk uses)
TARGET_VOLUME=win11-26h2-install    # the hand-off contract name; don't change

# Build VM
BUILD_DATE=$(date -u +%Y%m%d)
BUILD_VM=winmedia-build-$BUILD_DATE
BUILD_IMAGE=images:ubuntu/26.04     # Ubuntu 26.04 LTS VM image
BUILD_TAG=user.managed-by=winmedia-build

# Pinned tool versions
DISTROBUILDER_VERSION=v3.4.0
VIRTIO_VERSION=0.1.302-1
VIRTIO_URL=https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso
VIRTIO_SHA256=303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d  # recorded in the dry run

# Workstation paths
SRC_ISO=$PWD/Windows11_Client_x64_en-us_26300_9457.iso
SRC_SHA256=bd4307df32bc8af33b39ccecb1174aeb345386630f89a2b86c7a4e36b55ea650
ARTIFACT_DIR=$PWD/win11-media/artifacts
ARCHIVE_DIR=$PWD/archive/os-media/windows

# Derived
SRC_NAME=$(basename "$SRC_ISO")
OUT_VERSION="26h2"
OUT_BASE=win11-${OUT_VERSION}-consumer-x64-virtio-${VIRTIO_VERSION%-*}-$BUILD_DATE
OUT_ISO=$OUT_BASE.incus.iso
```

Reference: https://github.com/virtio-win/virtio-win-pkg-scripts/blob/master/README.md

`VIRTIO_URL` points at the **versioned archive** directory, not
`latest-virtio/` or `stable-virtio/`, so the driver set can't change under you.
distrobuilder would otherwise download `latest-virtio/virtio-win.iso` itself;
step 8 passes the pinned file with `--drivers` instead.

## 4. Verify the source ISO (tediously tested by a human to ensure trusted results)

```sh
shasum -a 256 "$SRC_ISO"
echo "$SRC_SHA256  $SRC_ISO" | shasum -a 256 -c -
```

Stop if it doesn't match. Get the expected value from the same place you
downloaded the ISO (Microsoft's download page lists SHA-256 hashes).

## 5. Create the build VM

```sh
incus launch "$BUILD_IMAGE" "$BUILD_REMOTE:$BUILD_VM" --vm --no-profiles \
  -s "$BUILD_POOL" -n "$BUILD_NETWORK" \
  -d root,size=50GiB \
  -c limits.cpu=4 -c limits.memory=4GiB \
  -c "$BUILD_TAG" \
  --description "Disposable Windows media build VM; delete after use"

# Wait for the agent (incus exec works once it's up)
until incus exec "$BUILD_REMOTE:$BUILD_VM" -- true 2>/dev/null; do sleep 3; done

# Outbound network
incus exec "$BUILD_REMOTE:$BUILD_VM" -- bash -c \
  'until ip -4 route show default | grep -q .; do sleep 2; done;
   curl -fsSI https://fedorapeople.org >/dev/null && echo "outbound OK"'
```

`--no-profiles` with explicit `-s`/`-n`/`-d` means the build VM doesn't depend
on (or change) the build host's `default` profile.

## 6. Install distrobuilder (pinned)

distrobuilder is built from source with `go install` at an exact tag. The
alternative, the `distrobuilder` snap, tracks a channel rather than an exact
version. Extra packages: `wimtools` (`wimlib-imagex`), `libwin-hivex-perl`
(`hivexregedit`), `genisoimage` and `rsync` are what `repack-windows` checks
for at startup; `golang-go`, `gcc` and `git` build it.

```sh
incus exec "$BUILD_REMOTE:$BUILD_VM" --env DBV="$DISTROBUILDER_VERSION" -- bash -euxo pipefail -c '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  apt-get install -y -q golang-go gcc git wimtools libwin-hivex-perl genisoimage rsync
  # Build tags as in distrobuilder'"'"'s own Makefile (no C image-storage deps)
  GOFLAGS=-tags=containers_image_storage_stub,containers_image_docker_daemon_stub,containers_image_openpgp \
  GOBIN=/usr/local/bin \
    go install "github.com/lxc/distrobuilder/v3/distrobuilder@${DBV}"
  distrobuilder --version
  for t in wimlib-imagex hivexregedit genisoimage rsync; do command -v "$t"; done
  modprobe loop; modprobe udf; modprobe overlay
  mkdir -p /root/build/src /root/build/out /root/build/cache
'
```

Check the flags of the installed version (step 8 uses them exactly):

```sh
incus exec "$BUILD_REMOTE:$BUILD_VM" -- distrobuilder repack-windows -h
```

## 7. Push the source ISO and re-check it (tediously tested by a human to ensure trusted results)

If transfering across a network **This might be slow** (depending on network speed, maybe 15min)
```sh
date
incus file push "$SRC_ISO" "$BUILD_REMOTE:$BUILD_VM/root/build/src/$SRC_NAME"
date
incus exec "$BUILD_REMOTE:$BUILD_VM" -- sha256sum "/root/build/src/$SRC_NAME"
date
```

The hash must equal `SRC_SHA256`.

## 8. Repack (tediously tested by a human to ensure trusted results)

Download the pinned VirtIO ISO, verify it, and check that it carries viosock
for Windows 11 x64:

```sh
incus exec "$BUILD_REMOTE:$BUILD_VM" --env URL="$VIRTIO_URL" --env SHA="$VIRTIO_SHA256" -- bash -euxo pipefail -c '
  curl -fL --retry 3 -o /root/build/virtio-win.iso "$URL"
  echo "$SHA  /root/build/virtio-win.iso" | sha256sum -c -
  mkdir -p /mnt/virtio && mount -o loop,ro /root/build/virtio-win.iso /mnt/virtio
  ls /mnt/virtio/viosock/w11/amd64/
  umount /mnt/virtio
'
```

Then repack. **This might be slow** (~8 minutes during testing): the consumer ISO's
`install.wim` holds about ten editions, and the drivers are injected into
every one of them.

```sh
incus exec "$BUILD_REMOTE:$BUILD_VM" --env SRC="$SRC_NAME" --env OUT="$OUT_ISO" -- bash -euo pipefail -c '
date
  cd /root/build
  distrobuilder repack-windows \
    --windows-version=w11 --windows-arch=amd64 \
    --drivers=/root/build/virtio-win.iso \
    --cache-dir=/root/build/cache \
    "src/$SRC" "out/$OUT" 2>&1 | tee out/repack.log
date
'
```

- `--windows-version=w11` and `--windows-arch=amd64`: set explicitly rather than
  relying on detection from the file name.
- `--drivers`: the pinned VirtIO ISO, so distrobuilder doesn't download
  `latest-virtio`.

## 9. Artifact set (tediously tested by a human to ensure trusted results)

Record whether viosock went in, then write the manifest, the one-line volume
description and `SHA256SUMS`. All of this runs in the build VM.

```sh
incus exec "$BUILD_REMOTE:$BUILD_VM" \
  --env SRC="$SRC_NAME" --env OUT="$OUT_ISO" --env OUT_BASE="$OUT_BASE" \
  --env OUT_VERSION="$OUT_VERSION" \
  --env DBV="$DISTROBUILDER_VERSION" --env VV="$VIRTIO_VERSION" --env VURL="$VIRTIO_URL" \
  --env IMG="$BUILD_IMAGE" --env DATE="$BUILD_DATE" -- bash -euo pipefail -c '
  cd /root/build/out
  # viosock: present in the repacked install.wim for Education N?
  mkdir -p /mnt/out && mount -t udf -o loop,ro "$OUT" /mnt/out
  idx=$(wimlib-imagex info /mnt/out/sources/install.wim \
        | awk "/^Index:/{i=\$2} /^Name:/{sub(/^Name: +/,\"\"); if (\$0==\"Windows 11 Education N\") print i}")
  viosock=no
  if [ -n "$idx" ] && wimlib-imagex dir /mnt/out/sources/install.wim "$idx" --path="/Program Files/Virtio-Win/viosock" >/dev/null 2>&1 \
     && ! grep -q "driver=viosock.*Skipping" repack.log; then viosock=yes; fi
  editions=$(wimlib-imagex info /mnt/out/sources/install.wim | sed -n "s/^Name: *//p" | paste -sd ";" -)
  umount /mnt/out

  src_sha=$(sha256sum "../src/$SRC" | cut -d" " -f1)
  out_sha=$(sha256sum "$OUT" | cut -d" " -f1)
  out_size=$(stat -c%s "$OUT")
  vio_sha=$(sha256sum ../virtio-win.iso | cut -d" " -f1)
  dbv=$(distrobuilder --version)

  cat > "$OUT_BASE.manifest.txt" <<EOF
artifact:               $OUT
built:                  $DATE
source_iso:             $SRC
source_sha256:          $src_sha
output_sha256:          $out_sha
output_size_bytes:      $out_size
distrobuilder_version:  $dbv (pinned $DBV)
virtio_win_version:     $VV
virtio_win_url:         $VURL
virtio_win_sha256:      $vio_sha
viosock_included:       $viosock (Education N image index ${idx:-not found})
editions:               $editions
build_image:            $IMG
command:                distrobuilder repack-windows --windows-version=w11 --windows-arch=amd64 --drivers=/root/build/virtio-win.iso --cache-dir=/root/build/cache src/$SRC out/$OUT
EOF
  printf "%s\n" "win11-$OUT_VERSION consumer x64 + virtio sha256=$out_sha size=$out_size distrobuilder=$dbv virtio-win=$VV viosock=$viosock built=$DATE" \
    > "$OUT_BASE.description.txt"
  sha256sum "$OUT" "$OUT_BASE.manifest.txt" "$OUT_BASE.description.txt" repack.log > SHA256SUMS
  cat "$OUT_BASE.manifest.txt"
'
```

The artifact set is these five files. The ISO is **not** wrapped in a tarball.

| File | |
|---|---|
| `<OUT_BASE>.incus.iso` | the repacked ISO |
| `<OUT_BASE>.manifest.txt` | provenance: hashes, size in bytes, versions, viosock, command, image, date |
| `<OUT_BASE>.description.txt` | the one-line volume description used in step 13 |
| `repack.log` | full distrobuilder output |
| `SHA256SUMS` | checksums of the above |

## 10. Pull the artifacts to the workstation (tediously tested by a human to ensure trusted results)

If transfering across a network **This might be slow** (depending on network speed, maybe ~30min)
```sh
mkdir -p "$ARTIFACT_DIR"
for f in "$OUT_ISO" "$OUT_BASE.manifest.txt" "$OUT_BASE.description.txt" repack.log SHA256SUMS; do
  date
  incus file pull "$BUILD_REMOTE:$BUILD_VM/root/build/out/$f" "$ARTIFACT_DIR/"
done
(cd "$ARTIFACT_DIR" && shasum -a 256 -c SHA256SUMS)
date
```

## 11. Archive (tediously tested by a human to ensure trusted results)

The archive contains Microsoft media. It is for **personal use only**; don't
redistribute it.

```sh
mkdir -p "$ARCHIVE_DIR/$OUT_BASE"
cp "$ARTIFACT_DIR"/{"$OUT_ISO","$OUT_BASE".manifest.txt,"$OUT_BASE".description.txt,repack.log,SHA256SUMS} "$ARCHIVE_DIR/$OUT_BASE/"
(cd "$ARCHIVE_DIR/$OUT_BASE" && shasum -a 256 -c SHA256SUMS)
```

## 12. Tear down the build VM

Check the tag first, then delete:

```sh
incus config get "$BUILD_REMOTE:$BUILD_VM" user.managed-by     # must print: winmedia-build
incus delete "$BUILD_REMOTE:$BUILD_VM" --force
incus list "$BUILD_REMOTE:" winmedia-                           # nothing left
```

Launching the VM also left a cached copy of the Ubuntu image on the build
host (`incus image list "$BUILD_REMOTE:"`, `CACHED` entries). Incus expires it
on its own (`images.remote_cache_expiry`, 10 days by default); delete it with
`incus image delete` if you want the host back to exactly how it was.

## 13. Import into the target (the hand-off) (tediously tested by a human to ensure trusted results)

```sh
incus storage volume import "$TARGET_REMOTE:$TARGET_POOL" "$ARTIFACT_DIR/$OUT_ISO" "$TARGET_VOLUME" --type=iso
incus storage volume set "$TARGET_REMOTE:$TARGET_POOL" "$TARGET_VOLUME" \
  --property description="$(cat "$ARTIFACT_DIR/$OUT_BASE.description.txt")"
```

**Why the description and not `user.*` keys:** Incus 7.7 refuses config
changes on custom ISO volumes (`Error: Custom ISO volume config cannot be
changed`), so `user.*` keys can't be set on them. The `description` property
can be set, and Incus records the exact byte size itself in `config.size`.
The agent's preflight parses these tokens from the description:

| Token | Meaning |
|---|---|
| `sha256=` | SHA-256 of the repacked ISO |
| `size=` | its size in bytes; must equal the volume's `config.size` |
| `distrobuilder=` | distrobuilder version used |
| `virtio-win=` | VirtIO driver ISO version |
| `viosock=` | `yes`/`no`: viosock found in the Education N image |
| `built=` | build date (UTC, `yyyymmdd`) |

Check the import:

```sh
incus storage volume show "$TARGET_REMOTE:$TARGET_POOL" "$TARGET_VOLUME"
# content_type: iso; config.size equals output_size_bytes in the manifest;
# description holds the tokens above
```

Then tell the agent (or whoever runs `scripts/preflight.sh`) that the import is
done. **The volume belongs to you:** the tofu configuration only reads it, and
`tofu destroy` never removes it.

**Optional, to move the media between Incus hosts:** `incus storage volume
export <remote>:<pool> <volume> <file>.tar.gz` (Incus 7.0+) produces a backup
that `incus storage volume import` restores, description included. The plain
ISO file in the archive stays the primary artifact.

## 14. Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `Failed to mount ... at ...` / `mount: ... failed to setup loop device` | You're in a container, or the module isn't loaded. Use a VM; run `modprobe loop udf overlay` (step 6). distrobuilder must run as root. |
| `Failed to download "https://fedorapeople.org/.../latest-virtio/virtio-win.iso"` | `--drivers` wasn't passed, or the file path was wrong; distrobuilder then tries to download `latest-virtio`. Pass the pinned `--drivers=/root/build/virtio-win.iso`. If the pinned download fails, check outbound HTTPS from the VM (step 5) or `incus file push` a copy of the VirtIO ISO into the VM. |
| `Failed to detect Windows version. Please provide the version using the --windows-version flag` | Detection uses the ISO file name and WIM metadata. Pass `--windows-version=w11 --windows-arch=amd64` (already in step 8). |
| `Required tool "hivexregedit" is missing` (or `wimlib-imagex`, `genisoimage`) | Install `libwin-hivex-perl`, `wimtools`, `genisoimage` (step 6). |
| `Skipping driver not supported by Windows version` for `viosock` in `repack.log` | The VirtIO ISO has no `viosock/w11/amd64`. Use a VirtIO version that has it; `viosock=no` in the manifest means the agent needs the manual viosock install in INSTALL-WINDOWS.md. |
| Import to a **ZFS** pool fails on the large ISO | Check free space (`incus storage info $TARGET_REMOTE:$TARGET_POOL`) and the pool's `volume.size` default (`incus storage get ... volume.size`). If it persists, import into a `dir` pool and set `storage_pool`/the ISO pool accordingly. |
| `No space left on device` in the build VM | The build needs roughly 3× the ISO size (source + extracted overlay + output). Delete the VM and recreate it with a larger `root,size=`. |
| `Custom ISO volume config cannot be changed` | You tried `incus storage volume set ... user.x=y` on the ISO volume. Use `--property description=...` (step 13). |

---

## Dry run record

Run by the agent on 2026-12-05 against the reference target host (Incus 7.7,
ZFS pool, managed bridge with NAT), using these commands verbatim with
`BUILD_VM=winmedia-dryrun-20261205` and `BUILD_TAG=user.managed-by=agent-win11-ref`.

| Step | Result |
|---|---|
| 5. Create build VM | ✅ `images:ubuntu/26.04` exists (Ubuntu 26.04.1 LTS, kernel 7.0.0). Agent up; default route via DHCP; outbound HTTPS OK. Root auto-grew to 49 GB. |
| 6. Install distrobuilder | ✅ `go install …@v3.4.0` with Ubuntu's Go 1.26.8 → `distrobuilder --version` = `3.4.0`. `wimlib-imagex`, `hivexregedit`, `genisoimage`, `rsync` all on PATH. `loop`, `udf`, `overlay` modules load. |
| 6. `repack-windows -h` | ✅ `--drivers`, `--windows-version` (incl. `w11`), `--windows-arch` (incl. `amd64`) and the global `--cache-dir` all exist. |
| 8. VirtIO download | ✅ Pinned URL reachable. `virtio-win-0.1.302.iso`: 877,373,440 bytes, SHA-256 `303f7ae4…949d` (now `VIRTIO_SHA256`). The upstream `CHECKSUM` file only covers the RPMs, so this hash is pinned from first download. All 10 driver directories distrobuilder 3.4.0 injects have a `w11/amd64` build, including `viosock` (DriverVer 100.103.104.30200, with `viosockwspsvc.exe`). |
| 9. Edition-index parsing | ✅ The `awk`/`sed` snippet checked against sample `wimlib-imagex info` output. |
| 12. Tear down | ✅ Tag checked, VM deleted, no `winmedia-*` left; the cached Ubuntu image was deleted too. |
| 4, 7, 8 (repack), 9–11, 13 | **Not dry-run tested**: they need the Windows ISO. |

**viosock expectation:** distrobuilder 3.4.0 has a viosock driver template
(driver store entries plus the `VirtioSocketWSP` auto-start service), and
VirtIO 0.1.302 ships `viosock/w11/amd64`. So the repack is **expected** to
include viosock; the manifest's `viosock_included` and the description's
`viosock=` token record what actually happened, and INSTALL-WINDOWS.md
step 6 checks it inside Windows.
