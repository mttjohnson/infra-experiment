#!/usr/bin/env bash
# Post-install checks inside Windows, through the Incus agent. Exits non-zero on failure.
#
#   scripts/verify-windows.sh               # Phase 5
#   scripts/verify-windows.sh --snapshot    # also require the clean-install snapshot
#
# Read-only. Report-only (never fail): activation, BitLocker, Media Feature Pack.

source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

WANT_SNAPSHOT=0
EXPECT_EDITION="${EXPECT_EDITION:-Windows 11 Education N}"
EXPECT_BUILD="${EXPECT_BUILD:-26100}"
for arg in "$@"; do
    case "${arg}" in
        --snapshot) WANT_SNAPSHOT=1 ;;
        -h | --help) sed -n '2,7p' "$0"; exit 0 ;;
        *) die "unknown argument: ${arg}" ;;
    esac
done

require_tools tofu incus jq iconv base64
load_settings
target="${CFG_REMOTE}:${CFG_NAME}"
p=(--project "${CFG_PROJECT}")
PS='C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
info "target ${target}"

# Run a PowerShell script in the guest; stdout only.
ps_run() {
    local enc
    enc="$(printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)"
    incus exec "${target}" "${p[@]}" -- "${PS}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "${enc}"
}

# ---------------------------------------------------------------------------
section "Incus agent"

if out="$(timeout 60 incus exec "${target}" "${p[@]}" -- cmd.exe /c ver 2>&1)"; then
    pass "agent answers (incus exec): $(tr -d '\r' <<<"${out}" | grep -v '^$' | head -1)"
else
    fail "incus exec failed; is the agent installed and running? $(head -3 <<<"${out}")"
    summary
    exit 1
fi

# Interactive shell. Incus 7.7's built-in `shell` alias is `exec @ARGS@ --
# @LOGIN@`; the *client* turns @LOGIN@ into cmd.exe only when image.os is
# exactly "windows" (case-insensitive), otherwise into `su -l`, which fails on
# Windows with "Command not found". The server, by contrast, treats any image.os
# containing "windows" as Windows. Test the real alias and plain cmd.
shell_out="$(printf 'echo SHELL-%s-OK\r\nexit\r\n' "MARKER" \
    | timeout 60 incus exec -T "${target}" "${p[@]}" -- cmd 2>&1 \
    | tr -d '\r')"
if grep -q 'SHELL-MARKER-OK' <<<"${shell_out}"; then
    pass "interactive cmd.exe session works (incus exec ${target} -- cmd)"
else
    fail "no interactive cmd.exe session over incus exec"
    detail <<<"${shell_out}"
fi
login_out="$(printf 'echo LOGIN-%s-OK\r\nexit\r\n' "MARKER" \
    | timeout 60 incus shell "${target}" -T "${p[@]}" 2>&1 \
    | tr -d '\r')"
if grep -q 'LOGIN-MARKER-OK' <<<"${login_out}"; then
    pass "incus shell ${target} opens cmd.exe"
else
    fail "incus shell ${target} fails; image.os is '$(jq -r '.config["image.os"]' <<<"$(instance_json)")' (the 7.7 client needs exactly 'Windows')"
    detail <<<"${login_out}"
fi

state="$(iq "/1.0/instances/${CFG_NAME}/state")"
net_cidr="$(iq "/1.0/networks/${CFG_NETWORK}" | jq -r '.config["ipv4.address"]')"
ipv4s="$(jq -r '.network // {} | to_entries[] | select(.key != "lo") | .value.addresses[]?
              | select(.family == "inet" and .scope == "global") | .address' <<<"${state}")"
ip2int() { local IFS=.; read -r a b c d <<<"$1"; echo $(((a << 24) + (b << 16) + (c << 8) + d)); }
in_net() {
    local ip="$1" base="${net_cidr%/*}" bits="${net_cidr#*/}" mask
    mask=$(((0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF))
    (($(($(ip2int "${ip}") & mask)) == $(($(ip2int "${base}") & mask))))
}
dhcp_ip=""
for ip in ${ipv4s}; do in_net "${ip}" && dhcp_ip="${ip}" && break; done
if [[ -n "${dhcp_ip}" ]]; then
    pass "IPv4 ${dhcp_ip} from ${CFG_NETWORK} (${net_cidr})"
else
    fail "no IPv4 address from ${CFG_NETWORK} (${net_cidr}); got: ${ipv4s:-none}"
fi
info "incus list: $(incus list "${CFG_REMOTE}:" "${p[@]}" -c n4 --format csv "name=^${CFG_NAME}$" 2>/dev/null | head -1)"

# ---------------------------------------------------------------------------
section "Windows facts"

read -r -d '' FACTS_PS <<'PSEOF'
$ErrorActionPreference = 'Stop'
function Try-Get([scriptblock]$b) { try { & $b } catch { @{ error = $_.Exception.Message } } }
$os  = Get-CimInstance Win32_OperatingSystem
$cv  = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$pnp = @(Get-PnpDevice -PresentOnly)
[pscustomobject]@{
  caption        = $os.Caption
  build          = [string]$cv.CurrentBuildNumber
  ubr            = [string]$cv.UBR
  display_ver    = [string]$cv.DisplayVersion
  edition_id     = [string]$cv.EditionID
  smbios_uuid    = (Get-CimInstance Win32_ComputerSystemProduct).UUID
  secure_boot    = Try-Get { Confirm-SecureBootUEFI }
  tpm            = Try-Get { Get-Tpm | Select-Object TpmPresent, TpmReady, TpmEnabled, TpmActivated, ManufacturerIdTxt }
  problem_devs   = @($pnp | Where-Object Status -ne 'OK' | Select-Object FriendlyName, Class, Status, InstanceId)
  virtio_devs    = @($pnp | Where-Object InstanceId -like 'PCI\VEN_1AF4*' | Select-Object FriendlyName, Class, Status, Service, InstanceId)
  fwcfg_dev      = Try-Get { Get-PnpDevice -InstanceId 'ACPI\QEMU0002\*' | Select-Object FriendlyName, Class, Status, InstanceId, @{n='Problem'; e={ [string]$_.Problem }} }
  fwcfg_log      = Try-Get { $l = "$env:WINDIR\Setup\Scripts\fwcfg-install.log"; if (Test-Path $l) { (Get-Content $l -Raw).Trim() } else { $null } }
  viosock_svcs   = @(Get-Service -Name VirtioSocket, VirtioSocketWSP -ErrorAction SilentlyContinue | Select-Object Name, Status, StartType)
  net_adapters   = @(Get-NetAdapter | Select-Object Name, InterfaceDescription, Status, MacAddress)
  agent_svc      = Try-Get { Get-Service -Name Incus-Agent | Select-Object Name, Status, StartType }
  agent_task     = Try-Get { $t = Get-ScheduledTask -TaskName 'Incus Agent Setup'; [pscustomobject]@{ State = [string]$t.State; Triggers = @($t.Triggers | ForEach-Object { $_.CimClass.CimClassName }) } }
  cdroms         = @(Get-CimInstance Win32_CDROMDrive | Select-Object Drive, VolumeName, Caption)
  activation     = Try-Get { Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" | Select-Object Name, LicenseStatus }
  bitlocker      = Try-Get { Get-BitLockerVolume -MountPoint $env:SystemDrive | Select-Object MountPoint, VolumeStatus, ProtectionStatus, EncryptionPercentage }
  media_pack     = Try-Get { @(Get-WindowsCapability -Online | Where-Object Name -like 'Media.MediaFeaturePack*' | Select-Object Name, State) }
} | ConvertTo-Json -Depth 6 -Compress
PSEOF

if ! raw="$(ps_run "${FACTS_PS}" 2>&1)"; then
    fail "PowerShell fact collection failed"
    detail <<<"${raw}"
    summary
    exit 1
fi
facts="$(tr -d '\r' <<<"${raw}" | grep -m1 '^{')"
if ! jq -e . >/dev/null 2>&1 <<<"${facts}"; then
    fail "could not parse PowerShell output"
    detail <<<"${raw}"
    summary
    exit 1
fi
mkdir -p "${ARTIFACT_DIR}"
jq . <<<"${facts}" >"${ARTIFACT_DIR}/windows-facts-${CFG_NAME}.json"
info "raw facts saved: ${ARTIFACT_DIR}/windows-facts-${CFG_NAME}.json"
f() { jq -r "$1" <<<"${facts}"; }

caption="$(f .caption)"
[[ "${caption}" == *"${EXPECT_EDITION}"* ]] && pass "edition: ${caption}" || fail "edition: expected '${EXPECT_EDITION}', got '${caption}'"
build="$(f .build)"
[[ "${build}" == "${EXPECT_BUILD}" ]] && pass "build ${build}.$(f .ubr) (${EXPECT_BUILD} = 24H2 family), DisplayVersion $(f .display_ver)" \
    || fail "build ${build}.$(f .ubr): expected the ${EXPECT_BUILD} (24H2) family"

expect_eq "Secure Boot (Confirm-SecureBootUEFI)" "true" "$(f '.secure_boot | tostring')"
expect_eq "TPM present" "true" "$(f '.tpm.TpmPresent | tostring')"
expect_eq "TPM ready" "true" "$(f '.tpm.TpmReady | tostring')"

# ACPI\QEMU0002 is QEMU's fw_cfg device (hidden in Device Manager by QEMU's
# ACPI _STA). distrobuilder doesn't inject virtio-win's fwcfg driver;
# PREPARE-INSTALL-MEDIA.md step 8b adds it, recorded as fwcfg=yes in the media
# description. A driverless fw_cfg device fails on such media, and is only a
# warning on older media (fwcfg token absent or "no").
media_fwcfg="$(media_json | media_meta_json | jq -r '.fwcfg // "missing"')"
FWCFG_JQ='(.InstanceId | startswith("ACPI\\QEMU0002\\"))'
devs='(.problem_devs | if type=="object" then [.] else . end)'
nprob="$(f "[${devs}[] | select(${FWCFG_JQ} | not)] | length")"
nfwcfg="$(f "[${devs}[] | select(${FWCFG_JQ})] | length")"
if ((nprob == 0)); then
    pass "no devices with problems, other than fw_cfg (checked next)"
else
    fail "${nprob} device(s) with problems"
    f "${devs}[] | select(${FWCFG_JQ} | not) | \"\\(.Status)  \\(.Class)  \\(.FriendlyName)  \\(.InstanceId)\"" | detail
fi
fwcfg_dev="$(f '.fwcfg_dev | if type=="array" then first else . end | select(. != null) | "\(.Status) \(.FriendlyName // "(no name)") [\(.Problem)]"')"
if [[ "${fwcfg_dev}" == OK* ]] && ((nfwcfg == 0)); then
    pass "QEMU fw_cfg driver installed: ${fwcfg_dev}"
elif [[ "${media_fwcfg}" == "yes" ]]; then
    fail "QEMU fw_cfg device has no working driver (${fwcfg_dev:-not found}), but the media has fwcfg=yes: see PREPARE-INSTALL-MEDIA.md step 8b troubleshooting"
else
    warn "QEMU fw_cfg device has no driver (${fwcfg_dev:-not found}); media fwcfg=${media_fwcfg} (built without step 8b). Harmless; fix: pnputil fallback in PREPARE-INSTALL-MEDIA.md step 8b"
fi
fwcfg_log="$(f '.fwcfg_log | if type=="object" then "error: \(.error)" else (. // "") end')"
if [[ -n "${fwcfg_log}" ]]; then
    info "SetupComplete fwcfg-install.log: $(grep -E 'installed on device|Failed|error' <<<"${fwcfg_log}" | head -2 | tr '\n' ' ')"
else
    info "SetupComplete fwcfg-install.log: none (SetupComplete.cmd didn't run, or media without step 8b)"
fi

f '.virtio_devs[] | "\(.Status)  \(.Service // "-")  \(.FriendlyName)"' | detail
viosock_dev="$(f '[.virtio_devs[] | select(.InstanceId | test("DEV_1053|DEV_1012"))] | first // empty | "\(.Status) \(.FriendlyName) [\(.Service)]"')"
if [[ "${viosock_dev}" == OK* ]]; then pass "viosock device: ${viosock_dev}"; else fail "viosock device missing or not OK: ${viosock_dev:-none}"; fi
wsp="$(f '.viosock_svcs[] | select(.Name=="VirtioSocketWSP") | "\(.Status)/\(.StartType)"')"
info "viosock services: $(f '[.viosock_svcs[] | "\(.Name)=\(.Status)/\(.StartType)"] | join(", ")')"
[[ -n "${wsp}" ]] && pass "VirtioSocketWSP service present (${wsp})" || warn "VirtioSocketWSP service not found"
netkvm="$(f '[.net_adapters[] | select(.InterfaceDescription | test("VirtIO|Red Hat"; "i"))] | first // empty | "\(.Status) \(.InterfaceDescription)"')"
if [[ "${netkvm}" == Up* ]]; then pass "network driver: ${netkvm}"; else fail "VirtIO network adapter not Up: ${netkvm:-none}"; fi

expect_eq "Incus-Agent service status" "4" "$(f '.agent_svc.Status | tostring')"   # 4 = Running
info "Incus-Agent StartType=$(f '.agent_svc.StartType') (Manual by design; started each boot by the scheduled task)"
task_trig="$(f '.agent_task.Triggers // [] | join(",")')"
if [[ "${task_trig}" == *MSFT_TaskBootTrigger* && "$(f '.agent_task.State')" != "Disabled" ]]; then
    pass "scheduled task 'Incus Agent Setup' runs at startup (state $(f '.agent_task.State'))"
else
    fail "scheduled task 'Incus Agent Setup' missing/disabled or not an at-startup trigger: $(f '.agent_task | tostring')"
fi

# ---------------------------------------------------------------------------
section "Install media out of the boot path"

inst="$(instance_json)"
if jq -e '.expanded_devices.install' <<<"${inst}" >/dev/null; then
    fail "install media device is still attached (set attach_install_media = false and apply)"
else
    pass "no 'install' device on the instance"
fi
info "CD drives seen by Windows: $(f '[.cdroms[] | "\(.Drive) \(.VolumeName // "-")"] | join(", ")')"
boot_order="$(iq "/1.0/instances/${CFG_NAME}/nvram/${EFI_GLOBAL_GUID}" "recursion=1" 2>/dev/null \
    | jq -r '. as $v | (.BootOrder.data // [])[] | "\(.)=\($v[.].data.description // "?")"' | tr '\n' ';')"
info "UEFI BootOrder: ${boot_order:-unavailable}"
last_start="$(firmware_boot_lines | grep -E '^BdsDxe: starting' | tail -1)"
if [[ -n "${last_start}" && "${last_start}" != *CD-ROM* ]]; then
    pass "current boot started from: ${last_start#BdsDxe: starting }"
else
    warn "current boot's firmware start: ${last_start:-not in console log}"
fi

# ---------------------------------------------------------------------------
section "Identity (what activation is tied to)"

win_uuid="$(f .smbios_uuid | tr 'A-Z' 'a-z')"
inc_uuid="$(jq -r '.config["volatile.uuid"]' <<<"${inst}" | tr 'A-Z' 'a-z')"
info "Windows SMBIOS UUID : ${win_uuid}"
info "Incus volatile.uuid : ${inc_uuid}"
if [[ "${win_uuid}" == "${inc_uuid}" ]]; then pass "SMBIOS UUID matches volatile.uuid"; else warn "SMBIOS UUID differs from volatile.uuid"; fi
info "NIC hwaddr          : $(jq -r '.config["volatile.eth0.hwaddr"]' <<<"${inst}")"

# ---------------------------------------------------------------------------
section "Report only"

lic="$(f '.activation.LicenseStatus // empty | tostring')"
case "${lic}" in
    1) info "activation: LICENSED ($(f .activation.Name))" ;;
    "") info "activation: no product key installed (unactivated; expected for the test instance)" ;;
    *) info "activation: not activated, LicenseStatus=${lic} (expected for the test instance)" ;;
esac
info "BitLocker: $(f '.bitlocker | if .error then "unavailable (\(.error))" else "VolumeStatus=\(.VolumeStatus) ProtectionStatus=\(.ProtectionStatus) \(.EncryptionPercentage)%" end')"
# State is the DISM PackageFeatureState enum, serialized as a number.
info "Media Feature Pack: $(f '.media_pack
  | if type=="object" and has("error") then "unknown (\(.error))"
    else (if type=="object" then [.] else . end)
      | if length==0 then "no capability listed"
        else map("\(.Name)=\(if (.State|type)=="number" then (["NotPresent","UninstallPending","Staged","Removed","Installed","InstallPending","Superseded","PartiallyInstalled"][.State] // .State) else .State end)") | join(", ") end
    end')"

if ((WANT_SNAPSHOT)); then
    section "Snapshot"
    if iq "/1.0/instances/${CFG_NAME}/snapshots/clean-install" >/dev/null 2>&1; then
        pass "snapshot clean-install exists ($(iq "/1.0/instances/${CFG_NAME}/snapshots/clean-install" | jq -r .created_at))"
    else
        fail "snapshot clean-install missing (set clean_install_snapshot = true and tofu apply)"
    fi
fi

summary
