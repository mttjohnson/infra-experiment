# Install Windows 11 on the VM

The interactive part. A **human at the VM console** installs Windows; the
**agent** (whoever runs tofu and `scripts/`) validates before and after, and
swaps the media. Placeholders: `<remote>` is the Incus remote (`incus_remote`),
`win11-ref` is the instance name (`instance_name`).

Marks used: **(human check)**: only a person at the console can confirm it.
**(unverified)**: not yet confirmed on this build; record what you saw, with the date.

---

## 1. Pre-flight (agent)

Before handing over, the agent runs:

```sh
scripts/preflight.sh                          # media, host, smoke-test VM, tofu plan
tofu -chdir=tofu apply
scripts/verify-apply.sh --expect-boot=cdrom   # config, firmware started the CD, no drift
```

and records the results here:

| Check | Result |
|---|---|
| Preflight (incl. media metadata, smoke test) | PASS |
| Lifecycle tests (apply, media toggle, destroy, re-apply) | PASS |
| Firmware started the install CD | PASS |
| VGA screenshot | *pending* |

The VM is left **running at the installer** for you.

## 2. Open the console

The graphical console needs a SPICE viewer (`remote-viewer`, from virt-viewer)
on the machine running the `incus` client. On macOS, how you install it is
**(unverified)**: Homebrew has a `virt-viewer` package.

The agent's boot already ran past Windows' **"Press any key to boot from CD or
DVD..."** prompt (it waits about 5 seconds, then gives up and the firmware moves
on). So restart the VM with the console attached and press a key as soon as the
prompt appears:

```sh
incus restart <remote>:win11-ref --force --console=vga
```

If you miss it (you see the UEFI "Boot Manager" or "No bootable option"
screen), close the viewer and run the same command again. Restarting is safe
until Windows Setup starts copying files.

To just look at the screen without restarting:

```sh
incus console <remote>:win11-ref --type=vga
```

## 3. Setup

**This reference/test instance is installed without a product key.**

1. Language, time and keyboard → **Next** → **Install Windows 11**. On the 24H2
   setup, tick the box that everything will be deleted.
2. Product key: choose **I don't have a product key**.
3. Edition: choose **Windows 11 Education N**. It will run unactivated, which
   is expected and fine for proving the implementation.
   *In a permanent ("prod") environment, enter the product key here instead:
   with this multi-edition media the key selects the edition. See
   [Licensing and activation](#licensing-and-activation).*
4. Accept the licence terms.
5. Choose the custom install / "Select location to install Windows 11". The
   **100 GiB disk must be listed** (as about 100.0 GB of unallocated space).
   That proves the VirtIO SCSI driver from the repacked media works
   **(human check)**. If no disk is listed, stop: the media wasn't repacked
   with drivers.
6. Select the disk → **Next/Install**.
7. **During setup's own reboots, don't press a key.** With this
   implementation's boot order, every reboot after Setup has written to the
   disk boots the disk, not the CD (see README "Boot handling"), so
   the prompt shouldn't even appear. If it does, leave it alone.

If Setup was interrupted after its first reboot and you need the installer
again, ask the agent to run `scripts/boot-installer.sh --force-stop --console`,
which boots the CD exactly once.

## 4. First-boot setup (OOBE)

Account options for **Education** on 24H2. Microsoft keeps changing these, so
treat them as **(unverified)** and record below which one worked.

- **Work or school account (Microsoft Entra ID)**: the default path for
  Education.
- **Local account**, in order of what to try:
  1. **Sign-in options → Domain join instead**. Education and Pro editions have
     offered this; it leads to a local account.
  2. At the network screen, **Shift+F10** opens `cmd`, then `oobe\bypassnro`
     reboots into an OOBE with an "I don't have internet" option. Present in
     24H2 RTM builds, removed from later builds.
  3. **Shift+F10**, then `start ms-cxh:localonly` opens a local-account dialog
     (reported on 2025 builds; also being removed).

Record: *method that worked on this build: **Sign-in options → Domain join
instead** (2026-12-06, Windows 11 Education N, 24H2 media). It asked for a
user name, a password and three security questions, then the privacy screens.
No network screen appeared: the VirtIO NIC driver from the repacked media had
the VM online during OOBE (DHCP address on the bridge), so options 2 and 3
weren't needed.*

**"Something went wrong ... OOBEREGION" (Skip / Try again)** can appear on the
region page. It's a known Windows OOBE glitch, not caused by this setup (seen
2026-12-06). Click **Try again** once; if it repeats, **Skip**. The region then
comes from the language choice at the start of setup; change it later in
Settings → Time & language → Language & region. Skip any similar
`OOBE<PAGE>` errors that follow the same way. If OOBE loops, **Shift+F10** →
`shutdown /r /t 0` restarts OOBE without losing the install.

Privacy screens: choose what you like; nothing in this implementation depends
on them. After them, OOBE may reboot and install updates before the sign-in
screen. Sign in to reach the desktop.

## 5. Hand back to the agent: swap the media

Tell the agent the desktop is up. The agent:

1. Edits `tofu/variables.auto.tfvars`: `attach_install_media = false`,
   `attach_agent_media = true`.
2. Runs `tofu -chdir=tofu apply`. Both changes are applied **live**: the ISO
   is hot-removed and the `agent:config` CD hot-added, with no reboot (verified
   in testing).
3. Runs `scripts/verify-apply.sh --expect-boot=disk`.

## 6. Install viosock (if needed) and the Incus agent

The agent talks to Incus over **vsock**, which needs the VirtIO socket driver.

**Check viosock first.** Open Device Manager → *System devices*: a
**VirtIO Socket Driver** device with no warning sign means the repacked media
already included it (expected with distrobuilder 3.4.0 and VirtIO 0.1.302; the
volume description says `viosock=yes|no`).

If it's missing or has a warning sign, install it from the copy that the repack
puts in the OS (Administrator PowerShell):

```powershell
pnputil /add-driver "C:\Program Files\Virtio-Win\viosock\viosock.inf" /install
```

**Check the QEMU fw_cfg driver.** This device is **hidden** in Device Manager
even when its driver works (QEMU marks it that way). Turn on **View → Show
hidden devices**, then under *System devices* look for **QEMU FwCfg Device**
with no warning sign. The media adds this driver at the end of setup
(PREPARE-INSTALL-MEDIA.md step 8b; the volume description says `fwcfg=yes`).

If it's missing, or there's an unnamed device with a warning sign, install it
from the copy on disk (Administrator PowerShell):

```powershell
pnputil /add-driver "C:\Program Files\Virtio-Win\fwcfg\fwcfg.inf" /install
```

`C:\Windows\Setup\Scripts\fwcfg-install.log` shows what happened during setup.

**Install the agent.** A CD labelled **`incus-agent`** is now attached. Every
code block below is **one command**: paste it, press Enter, then go on to the
next block.

1. Open PowerShell **as Administrator** (Start → type `powershell` →
   *Run as administrator*).
2. Allow scripts for this PowerShell window only:

   ```powershell
   Set-ExecutionPolicy -Scope Process Bypass -Force
   ```

3. Find the CD's drive letter. This prints a single letter, for example `D`:

   ```powershell
   (Get-Volume -FileSystemLabel incus-agent).DriveLetter
   ```

   If it prints nothing, open File Explorer → *This PC* and read the letter
   next to the **incus-agent** CD instead.
4. Run the installer from that drive. This command looks the letter up by
   itself, so it needs no editing:

   ```powershell
   & "$((Get-Volume -FileSystemLabel incus-agent).DriveLetter):\install.ps1"
   ```

   Or type the letter yourself, for example for drive `D`:
   `& 'D:\install.ps1'`
   (2026-12-06: the CD was `D:`. The auto-lookup in steps 3–4 is
   **(unverified)**.)

What it does (Incus 7.7's own installer, not part of this repo):

- registers a scheduled task **Incus Agent Setup** that runs **at startup** as
  SYSTEM;
- that task copies the agent from the CD into `C:\ProgramData\Incus-Agent`,
  opens the firewall rule, creates/updates the **Incus-Agent** service, and
  starts it;
- the guest ejects the CD from its own view afterwards. That's normal.

**Automatic start comes from the scheduled task.** The service itself stays
*Manual*; the task resets it to Manual on every boot, so don't change it to
Automatic. The task only starts the agent **while the `agent:config` CD is
attached**, so `attach_agent_media` stays `true` from now on.

Check from the host. Replace `<remote>` with your Incus remote name:

```sh
incus exec <remote>:win11-ref -- cmd /c ver
```

It should print a line like `Microsoft Windows [Version 10.0.26100.xxxx]`.

For an interactive prompt, use `cmd` (or `powershell`) explicitly. Type `exit`
to leave:

```sh
incus exec <remote>:win11-ref -- cmd
```

`incus shell <remote>:win11-ref` also opens `cmd.exe`. It relies on this
implementation setting `image.os` to exactly `Windows`: with any other value
(for example `Windows 11`) the Incus 7.7 client runs `su -l` instead and fails
with `Error: Command not found` (see docs/ENVIRONMENT.md).

**Right after the VM starts, the agent isn't up yet.** `incus shell` and
`incus exec` then fail with:

```
Error: VM agent isn't currently running
```

Wait and try again. Nobody needs to log in: the agent starts by itself at the
Windows sign-in screen. Measured on 2026-12-07: about **20–30 seconds** after
the VM starts on a normal boot, and **a few minutes** on the boots that finish
installing Windows updates. To wait for it, run this from the host; it returns
as soon as the agent answers:

```sh
until incus exec <remote>:win11-ref -T -- cmd /c ver; do sleep 5; done
```

The delay is by design: the agent isn't a normal auto-start service. At every
boot the **Incus Agent Setup** scheduled task copies the agent from the
`agent:config` CD, ejects the CD, opens the firewall rule, then starts the
**Incus-Agent** service.

## 7. Hand back to the agent: final validation

```sh
scripts/verify-windows.sh
```

It checks over the agent: `incus exec` and an interactive `cmd` session; a DHCP address in
`incus list`; edition **Windows 11 Education N**, build **26100.x** (24H2);
Secure Boot on; TPM present and ready; no devices with problems; the viosock
and VirtIO network drivers; the agent service and its startup task; the install
media out of the boot path. It also records the Windows SMBIOS UUID next to
`volatile.uuid`, and reports (without failing) activation, BitLocker and the
Media Feature Pack.

When it passes, the agent sets `clean_install_snapshot = true`, applies, and
runs `scripts/verify-windows.sh --snapshot`.

## 8. Remaining manual items

- **Activation**: prod only. The test instance stays unactivated.
- **Windows Update**: run it until there's nothing left, then reboot.
- **BitLocker / device encryption**: 24H2 turns on device encryption by
  itself, and the vTPM qualifies. Seen 2026-12-06 right after OOBE: `C:`
  fully encrypted, protection **off** (`verify-windows.sh` reports
  `VolumeStatus=1 ProtectionStatus=0`). Protection switches on as soon as a
  recovery key is backed up (for example by signing in with a Microsoft or
  Entra account). Decide **before** the `clean-install` snapshot. Either:
  - **test VM: turn it off.** Settings → Privacy & security → Device
    encryption → Off, or in an Administrator PowerShell:

    ```powershell
    manage-bde -off C:
    ```

    Decryption runs in the background. Check progress with
    `manage-bde -status C:` and wait for *Fully Decrypted*.
  - **prod: keep it and save the recovery key outside the VM.** In an
    Administrator PowerShell:

    ```powershell
    manage-bde -protectors -get C:
    ```

    Or use the Microsoft account/Entra key backup.

  Losing the vTPM state (for example a copy that doesn't carry the TPM)
  without the recovery key means losing the disk.
- **Media Feature Pack**: N editions ship without Windows Media Player and the
  related codecs. If needed: Settings → System → Optional features → *Media
  Feature Pack*.
- **RDP**, if wanted: Settings → System → Remote Desktop → On. The VM's address
  is in `incus list <remote>:win11-ref`. It's on a NATed bridge, so reach it
  from the host, or add a `proxy` device.

---

## Licensing and activation

Practical guidance for permanent ("prod") instances. **Not legal advice:**
read the licence terms that came with your licence.

- **Test instances stay unactivated.** Don't spend activations on throwaway VMs.
- **One license per running instance.** Windows counts a VM as a device, so
  each Windows VM needs its own licence. Never activate clones with the same key.
- **Activation is tied to the VM's virtual hardware identity**, mainly the
  SMBIOS system UUID, which Incus takes from `volatile.uuid`. The NIC MAC
  address (`volatile.eth0.hwaddr`) and the vTPM may also count.
  - `incus snapshot restore` keeps the instance, so it keeps the identity.
  - A `tofu destroy` + `tofu apply` rebuild creates a **new** instance with a
    new UUID, so expect to have to reactivate.
  - In prod, protect the instance from accidental replacement: uncomment
    `prevent_destroy = true` in the `lifecycle` block in `tofu/compute.tf`.
  - **Pinning the UUID (verified on Incus 7.7 and provider 1.2.1):**
    `volatile.uuid` can be set before the first boot. Provider 1.2.1 refuses
    `volatile.*` keys, so this implementation sets it in
    `scripts/first-start.sh` from the `pinned_uuid` variable. A
    destroy/apply rebuild with the same `pinned_uuid` got the same
    `volatile.uuid` back (tested). The provider does **not** keep the UUID in
    its state; `pinned_uuid` in tfvars is the record. Whether Windows accepts
    the rebuilt VM as the same device also depends on the disk contents and the
    other identifiers, so treat it as a way to reduce reactivations, not a
    guarantee **(unverified with a real activation)**.
- **Moving between hosts.** Use `incus move` (which moves the instance), not
  `incus copy` (which creates a new instance with new volatile identifiers).
  Whether `volatile.uuid` and the NIC `hwaddr` survive a cross-host move on 7.7
  is **(unverified)**: this environment has a single host. Check it like this:

  ```sh
  # before
  incus config get <old-remote>:win11-ref volatile.uuid
  incus config get <old-remote>:win11-ref volatile.eth0.hwaddr
  incus exec <old-remote>:win11-ref -- powershell -NoProfile -Command "(Get-CimInstance Win32_ComputerSystemProduct).UUID"
  incus move <old-remote>:win11-ref <new-remote>:win11-ref
  # after: the same three values must match
  ```

  `scripts/verify-windows.sh` prints both UUIDs. A different host CPU can still
  trigger reactivation even when the UUID survives.
