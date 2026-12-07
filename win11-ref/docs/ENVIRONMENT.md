# Discovered target environment

Discovered by the agent from its sandbox on **2026-12-05**. No secrets: the
Incus client certificate and config are referenced, never copied. The values
used by tofu are in [`tofu/variables.auto.tfvars`](../tofu/variables.auto.tfvars).

## Tools (agent sandbox)

| Item | Found | How |
|---|---|---|
| OpenTofu | 1.11.2 (pinned in `tofu/.opentofu-version`) | `tofu version` |
| Incus client | 7.7 | `incus version` |
| Incus provider | `lxc/incus` 1.2.1 (pinned exactly) | `.terraform.lock.hcl` |
| Helpers | `jq`, `iconv`, `base64`, `shellcheck` | `which` |

## Target host

| Item | Found | How |
|---|---|---|
| Remote | `tauro` (TLS, trusted client cert). The only other remote, `local:`, has no daemon in the sandbox. | `incus remote list` |
| Server version | 7.7 (QEMU 11.1.3, LXC 7.0.0; Ubuntu 24.04 host, kernel 7.0) | `incus query tauro:/1.0` |
| Capacity (light check) | 4 CPU threads, 16 GiB RAM | `incus query tauro:/1.0/resources` |
| Project | `default` (the only project) | `incus project list tauro:` |
| Storage pool | **`local`**, driver `zfs`, ~128 GiB free of 132.7 GiB. The other pool, `nas_lab_backup` (`dir`, NFS-backed), is for backups, not VM disks. | `incus storage list tauro:`, `incus storage info tauro:local` |
| DHCP network | **`internalbr0`**: managed bridge, `ipv4.address=172.31.254.1/24`, `ipv4.nat=true`, `ipv4.dhcp` unset (default `true`), IPv6 none. The only managed network; `externalbr0` and `eno1` are unmanaged. | `incus network list tauro:`, `incus network show tauro:internalbr0` |
| Default profile | `eth0` → `internalbr0`, `root` → pool `local`; no config. **Not used or changed**: the VM is created with no profiles. | `incus profile show tauro:default` |
| Pre-existing instances (not ours, untouched) | `exp-incus-standalone` (VM), `prometheus` (container), both stopped | `incus list tauro:` |
| API extensions relied on | `instance_nvram`, `instance_console_screenshot`, `vm_boot_priority_skip` | `scripts/preflight.sh` |
| VM image for the media build VM | `images:ubuntu/26.04` (Ubuntu 26.04.1 LTS) | `incus image list images: ubuntu/26.04 type=virtual-machine` |

There was one plausible pool and one plausible DHCP network, so neither choice
needed asking about.

## Platform behaviour verified on this host (Incus 7.7)

Each was tested with a throwaway, tagged object that was deleted afterwards.

| Question | Result |
|---|---|
| `boot.priority=skip` on a disk | **Broken.** The VM fails to start: `Failed adding block device for disk device "install": ... The bootindex 0 has already been used`. The same happens on an `agent:config` disk. A skipped disk isn't in the boot-index map, so the QEMU driver gives it index 0, which collides with the top-priority device. Not used. |
| ISO with no `boot.priority` on an empty VM | The firmware tries the root disk (`Not Found`), then falls through and boots the CD-ROM. This is the boot design used. |
| `incus start --override-boot=Boot####` | Works. It selects an existing UEFI `Boot####` entry (the CD-ROM appears after the first boot with the media attached). It is wrapped in `scripts/boot-installer.sh`. |
| Live changes on a running VM | `attached=false`/`true` (eject/insert), removing the ISO device, and adding `agent:config` all work hot. Through tofu, the media swap applied with the QEMU PID unchanged. |
| Non-interactive boot evidence | The serial console log (`incus console --show-log`) has OVMF `BdsDxe: loading/starting/failed ... Boot####` lines for any guest. `GET /1.0/instances/<vm>/console?type=vga` (`incus query --raw`) returns a PNG screenshot. `BootCurrent` is volatile and is **not** in the NVRAM API. |
| Custom ISO volume metadata | `incus storage volume set ... user.x=y` fails with `Custom ISO volume config cannot be changed`. `--property description=...` works. `config.size` is set by Incus to the exact byte size. |
| `volatile.uuid` at creation | Can be set with `incus init -c volatile.uuid=...`, or with `incus config set` before the first start. `volatile.uuid.generation` follows it. |
| Provider 1.2.1 and `image.*` / `volatile.*` | The `incus_instance` resource **rejects** config keys with these prefixes (`Config key cannot have "volatile." or "image." prefix`). Incus rejects `image.*` in profiles (`Image keys can only be set on instances`). So both are set by `scripts/first-start.sh`; the provider ignores them in state (verified: no drift). |
| Provider: empty VM (no `image`) | Works. |
| Provider: `incus_storage_volume` data source | Works. A missing volume fails `plan` with `Storage pool volume not found`. |
| Provider: remotes | With no `remote` block, the provider uses the remotes and certificate from the Incus CLI config. |
