#!/usr/bin/env bash
# Boot the install ISO once, using the UEFI one-time boot entry (incus start --override-boot).
#
#   scripts/boot-installer.sh [--force-stop] [--console]
#
# Normally NOT needed: the install media sorts below the root disk, so the
# firmware only falls through to it while the disk is empty (first install).
# Use this when the disk already has a boot loader and you need the installer
# again (setup was interrupted after its first reboot, or a reinstall/repair).
#
#   --force-stop  stop the VM first if it is running (hard stop!)
#   --console     attach the VGA console immediately, to catch
#                 "Press any key to boot from CD or DVD"
#
# Boot#### entries only exist after the VM has booted at least once with the
# media attached. With no entry it falls back to a plain start.

source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

FORCE_STOP=0
CONSOLE=0
for arg in "$@"; do
    case "${arg}" in
        --force-stop) FORCE_STOP=1 ;;
        --console) CONSOLE=1 ;;
        -h | --help) sed -n '2,18p' "$0"; exit 0 ;;
        *) die "unknown argument: ${arg}" ;;
    esac
done

require_tools tofu incus jq
load_settings
target="${CFG_REMOTE}:${CFG_NAME}"
p=(--project "${CFG_PROJECT}")

inst="$(instance_json)" || die "instance ${CFG_NAME} not found"
[[ "$(jq -r '.config["user.managed-by"] // ""' <<<"${inst}")" == "${CFG_TAG}" ]] \
    || die "${CFG_NAME} is not tagged user.managed-by=${CFG_TAG}"
jq -e '.expanded_devices.install' <<<"${inst}" >/dev/null \
    || die "no 'install' device attached; set attach_install_media = true and tofu apply first"

if [[ "$(jq -r .status <<<"${inst}")" == "Running" ]]; then
    ((FORCE_STOP)) || die "${CFG_NAME} is running; re-run with --force-stop to hard-stop it first"
    incus stop "${target}" "${p[@]}" --force
    echo "stopped ${CFG_NAME}"
fi

entries="$(iq "/1.0/instances/${CFG_NAME}/nvram/${EFI_GLOBAL_GUID}" "recursion=1" 2>/dev/null \
    | jq -r 'to_entries[] | select(.key | test("^Boot[0-9A-F]{4}$"))
             | select(.value.data.description // "" | test("CD-ROM"))
             | "\(.key)\t\(.value.data.description)\t\(.value.data.paths[0][0] // "")"')"
count="$(grep -c . <<<"${entries}" || true)"

start_args=()
case "${count}" in
    0) echo "no CD-ROM boot entry in NVRAM yet (never booted with media); plain start" ;;
    1)
        entry="$(cut -f1 <<<"${entries}")"
        echo "one-time boot: ${entry} ($(cut -f2,3 <<<"${entries}"))"
        start_args+=("--override-boot=${entry}")
        ;;
    *)
        echo "several CD-ROM entries (install + agent media?); choose interactively:"
        printf '%s\n' "${entries}" | sed 's/^/  /'
        start_args+=("--override-boot=ask")
        ;;
esac
((CONSOLE)) && start_args+=("--console=vga")

set -x
incus start "${target}" "${p[@]}" "${start_args[@]}"
