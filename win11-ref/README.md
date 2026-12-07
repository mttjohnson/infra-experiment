# win11-ref

Reference implementation: a **Windows 11 VM on an Incus host**, from prepared
install media to a validated, snapshotted install.

| Part | File | Who runs it |
|---|---|---|
| 1. Prepare install media | [PREPARE-INSTALL-MEDIA.md](PREPARE-INSTALL-MEDIA.md) | Media owner, from a workstation with the Incus client |
| 2. Create the VM | [tofu/](tofu/) + [scripts/](scripts/) | Agent (or anyone with tofu + the Incus client) |
| 3. Install Windows | [INSTALL-WINDOWS.md](INSTALL-WINDOWS.md) | A human at the VM console; the agent validates around it |

The one hand-off between Part 1 and Part 2 is an Incus **custom ISO volume**
named `win11-24h2-install` in the target pool, with its provenance in the
volume `description`. Tofu only *reads* it, so `tofu destroy` can never remove
it. The discovered target environment is in [docs/ENVIRONMENT.md](docs/ENVIRONMENT.md).

Tools: OpenTofu, the Incus CLI and shell scripts. No Ansible, and no other
homelab components. Unlike the other implementations in this repo there is no
`gitman.yml`: the shared `infra-components` repo only holds Ansible content,
and none of it applies here.

## Roles and ownership

```
  Workstation (incus client)               Build host (any Incus host)
  ─────────────────────────────            ─────────────────────────────────────
  original ISO + archive         ─push──▶   disposable build VM (distrobuilder)
  artifact set (.incus.iso etc.) ◀─pull──
        │
        └── incus storage volume import ──────────────┐
                                                       ▼
  Agent sandbox (incus client, tofu) ─────────▶  Target host
    tofu plan/apply/destroy                        ISO volume win11-24h2-install (media owner's)
    scripts/*.sh                                   VM win11-ref (tofu's)
```

- Every Incus object the agent creates is tagged `user.managed-by=agent-win11-ref`
  and named `win11-ref*` or `winmedia-dryrun-*`. Scripts check the tag before
  any delete. (Custom ISO volumes can't carry `user.*` keys on Incus 7.7; see
  docs/ENVIRONMENT.md.)
- The VM uses **no profiles** (every device is declared in tofu), so the host's
  `default` profile is neither used nor changed.
- Tofu state is local to whoever runs tofu and is git-ignored.

## The VM

| Setting | Value | Where |
|---|---|---|
| type / image | `virtual-machine`, empty (no image) | `incus_instance.win11` |
| CPU / memory / root | 4 / 8GiB / 100GiB on the chosen pool | variables |
| Secure Boot | `security.secureboot=true` | tofu |
| TPM | `vtpm`: `type=tpm`, `path=/dev/tpm0` | tofu |
| NIC | `eth0` on the managed DHCP network | tofu (network checked by a data source) |
| `image.os` / `image.release` | `Windows` / `11` | `scripts/first-start.sh` (see below) |
| Install media | `install`: `pool` + `source=win11-24h2-install`, no `boot.priority` | `attach_install_media` (default `true`) |
| Agent media | `agent`: `source=agent:config` | `attach_agent_media` (default `false`) |
| Tag | `user.managed-by=agent-win11-ref` | tofu |
| Snapshot | `clean-install` (provider-managed) | `clean_install_snapshot` (default `false`) |

### Why `image.os`/`image.release` (and a pinned UUID) are set by a script

The pinned provider (`lxc/incus` 1.2.1) rejects any instance config key
starting with `image.` or `volatile.`. Incus itself rejects `image.*` keys in
profiles. But `image.os` must say Windows **before the first boot** for Incus
to use its Windows VM handling. It is exactly `Windows`, with the version in
`image.release`: the server accepts any value containing "windows", but the
Incus 7.7 client only resolves `incus shell` to `cmd.exe` on an exact match
(see docs/ENVIRONMENT.md). So:

1. tofu creates the VM **stopped** (`running = false`, then
   `ignore_changes = [running]`, so tofu never fights over power state);
2. `terraform_data.first_start` runs [`scripts/first-start.sh`](scripts/first-start.sh),
   which sets `image.os` and `image.release` (and `volatile.uuid` if `pinned_uuid` is set), then
   starts the VM.

The provider treats both prefixes as computed, so this causes no drift
(verified: `plan` stays clean).

### Boot handling

Three approaches were compared. The tests were run on the target host
(Incus 7.7) and are recorded in docs/ENVIRONMENT.md.

| | Approach | Result |
|---|---|---|
| (a) | `boot.priority=10` on the ISO, detach it after install | Works, but the CD outranks the disk on **every** boot. Each of setup's reboots shows "Press any key to boot from CD", and a stray key press loops back into the installer. |
| (b) | `boot.priority=skip` on the ISO + `incus start --override-boot` | **Not possible on 7.7**: a skipped disk device makes the VM fail to start (`The bootindex 0 has already been used`). `--override-boot` also needs an NVRAM `Boot####` entry for the CD, which only exists after a boot that saw the CD. |
| **(c)** | **ISO at the default priority (below the root disk) + `--override-boot` for recovery** | **Chosen.** The root disk has an implicit priority of 1 and the ISO 0. On the empty disk the firmware fails over to the CD, so the first boot runs the installer. Once Setup has written its boot loader, every reboot boots the disk, so it **can't loop back**. `scripts/boot-installer.sh` uses `--override-boot` to boot the CD once (interrupted setup, reinstall). |

After the install, `attach_install_media = false` removes the device **live**
(hot-unplug, no reboot, verified) and the state stays clean. Nothing outside
tofu is needed for the normal path. The two optional out-of-tofu steps are
scripted: `first-start.sh` (runs automatically during apply) and
`boot-installer.sh` (manual recovery only).

## Phases

| Phase | Who | What | Exit criteria |
|---|---|---|---|
| 0. Discover and build | Agent | Environment recorded; files written; `preflight.sh --media-optional` passes; smoke test passes; media-prep dry run done and torn down; full lifecycle rehearsed with a test ISO | **Done** (2026-12-05). Hand to the media owner. |
| 1. Prepare media | Media owner | PREPARE-INSTALL-MEDIA.md steps 4–13 | Reports the import is done. |
| 2. Apply and test | Agent | `preflight.sh`, then the lifecycle tests (below); VM left at the installer | All pass. Hand over. |
| 3. Install Windows | Human at console | INSTALL-WINDOWS.md §2–4 | Desktop reached. |
| 4. Agent media | Agent, then human | Agent swaps the media (§5); human installs viosock if needed and the agent (§6) | `incus exec` works. |
| 5. Final validation | Agent | `verify-windows.sh`; `clean_install_snapshot = true`; `verify-windows.sh --snapshot` | All pass. |

### Lifecycle tests (Phase 2)

```sh
scripts/preflight.sh                                  # must pass, media checks included
tofu -chdir=tofu apply                                # 1. apply
scripts/verify-apply.sh --expect-boot=cdrom
# 2. toggle the media in tofu/variables.auto.tfvars, apply, verify, plan clean
scripts/verify-apply.sh
# revert the toggle and apply again
tofu -chdir=tofu destroy                              # 3. destroy
scripts/verify-apply.sh --after-destroy               #    instance gone, ISO volume unchanged
tofu -chdir=tofu apply                                # 4. from scratch; leave it at the installer
scripts/verify-apply.sh --expect-boot=cdrom
```

## Scripts

All of them read their settings from the tofu configuration (through
`tofu console`), print `[PASS]`/`[FAIL]`/`[WARN]`/`[HUMAN]` lines, and exit
non-zero on any failure. They query Incus with `incus query` + `jq`, not table
scraping. Run them from anywhere.

| Script | When | Changes anything? |
|---|---|---|
| [`scripts/preflight.sh`](scripts/preflight.sh) `[--media-optional] [--skip-smoke]` | Before any apply | Only the smoke test: creates, starts and deletes the tagged empty VM `win11-ref-smoke` (Secure Boot + vTPM + NIC) |
| [`scripts/verify-apply.sh`](scripts/verify-apply.sh) `[--expect-boot=cdrom\|disk] [--after-destroy]` | After every apply/destroy | No. Saves a VGA screenshot and a media fingerprint under `artifacts/` |
| [`scripts/verify-windows.sh`](scripts/verify-windows.sh) `[--snapshot]` | After the agent is installed | No. Saves the Windows facts JSON under `artifacts/` |
| [`scripts/first-start.sh`](scripts/first-start.sh) | Run by `tofu apply` | Sets `image.os`/`image.release`/`volatile.uuid` before the first boot; first start |
| [`scripts/boot-installer.sh`](scripts/boot-installer.sh) `[--force-stop] [--console]` | Recovery only | Starts the VM once from the install CD |

Settings can be overridden the way tofu allows: `TF_VAR_*` for variables not
set in `variables.auto.tfvars`, and `TF_WORKSPACE` for a separate state. The
Phase 0 rehearsal used a `rehearsal` workspace with
`TF_VAR_instance_name=win11-ref-rehearsal` and a small test ISO.

## Layout

```
win11-ref/
├── README.md                    # this file
├── PREPARE-INSTALL-MEDIA.md     # Part 1
├── INSTALL-WINDOWS.md           # Part 3 (+ licensing and activation)
├── docs/ENVIRONMENT.md          # discovered target + verified Incus 7.7 behaviour
├── tofu/
│   ├── .opentofu-version  opentofu_version.tf  provider_incus.tf  state.tf
│   ├── variables.tf  variables.auto.tfvars  compute.tf  output.tf
│   └── README.md
├── scripts/
│   ├── lib.sh  preflight.sh  verify-apply.sh  verify-windows.sh
│   └── first-start.sh  boot-installer.sh
└── .gitignore                   # *.iso, artifacts/, state, plans, .terraform/
```

The tofu file names follow the other implementations in this repo
(`opentofu_version.tf`, `provider_incus.tf`, `compute.tf`, `output.tf`,
`variables.auto.tfvars`) rather than `versions.tf`/`main.tf`/`outputs.tf`. As
in those implementations, the environment's values are in the committed
`variables.auto.tfvars`; for another environment, edit that file.
