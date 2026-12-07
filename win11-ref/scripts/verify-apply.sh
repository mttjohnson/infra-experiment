#!/usr/bin/env bash
# Post-apply checks for win11-ref. Exits non-zero if any check fails.
#
#   scripts/verify-apply.sh                      # after every apply
#   scripts/verify-apply.sh --expect-boot=cdrom  # Phase 2: firmware must have started the install CD
#   scripts/verify-apply.sh --expect-boot=disk   # after install: firmware must have started the disk
#   scripts/verify-apply.sh --after-destroy      # after `tofu destroy`: instance gone, media untouched
#
# Read-only against the target. Writes evidence under artifacts/ (git-ignored):
#   artifacts/screens/<instance>-<ts>.png   VGA screenshot
#   artifacts/media-fingerprint-<pool>-<volume>.json  first-seen media identity

source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

EXPECT_BOOT="any"
AFTER_DESTROY=0
for arg in "$@"; do
    case "${arg}" in
        --expect-boot=cdrom | --expect-boot=disk | --expect-boot=any) EXPECT_BOOT="${arg#*=}" ;;
        --after-destroy) AFTER_DESTROY=1 ;;
        -h | --help) sed -n '2,13p' "$0"; exit 0 ;;
        *) die "unknown argument: ${arg}" ;;
    esac
done

require_tools tofu incus jq
load_settings
info "target ${CFG_REMOTE}: project=${CFG_PROJECT} instance=${CFG_NAME} (workspace $(tofu_q workspace show))"

# ---------------------------------------------------------------------------
# Media fingerprint: the ISO volume must never change because of tofu.
check_media_unchanged() {
    section "Install media untouched: ${CFG_POOL}/${CFG_MEDIA}"
    local mj fp fp_file
    fp_file="${ARTIFACT_DIR}/media-fingerprint-${CFG_POOL}-${CFG_MEDIA}.json"
    if ! mj="$(media_json)"; then
        if [[ -f "${fp_file}" ]]; then
            fail "media volume ${CFG_MEDIA} has disappeared (fingerprint was recorded in ${fp_file})"
        else
            info "media volume ${CFG_MEDIA} not present (and never fingerprinted)"
        fi
        return
    fi
    fp="$(jq -S -c '{name, content_type, created_at, description, size: .config.size}' <<<"${mj}")"
    if [[ -f "${fp_file}" ]]; then
        if [[ "$(jq -S -c . "${fp_file}")" == "${fp}" ]]; then
            pass "media volume unchanged (name, content_type, created_at, description, size)"
        else
            fail "media volume changed since first seen"
            diff <(jq -S . "${fp_file}") <(jq -S . <<<"${fp}") | detail
        fi
    else
        mkdir -p "${ARTIFACT_DIR}"
        jq -S . <<<"${fp}" >"${fp_file}"
        pass "media fingerprint recorded: ${fp_file}"
    fi
}

if ((AFTER_DESTROY)); then
    section "After destroy"
    if instance_json >/dev/null; then
        fail "instance ${CFG_NAME} still exists"
    else
        pass "instance ${CFG_NAME} is gone"
    fi
    left="$(incus query "${CFG_REMOTE}:/1.0/instances?recursion=1&project=${CFG_PROJECT}" \
        | jq -r --arg t "${CFG_TAG}" '.[] | select(.config["user.managed-by"] == $t) | .name')"
    if [[ -z "${left}" ]]; then
        pass "no instances tagged user.managed-by=${CFG_TAG} remain"
    else
        fail "tagged instances remain: ${left//$'\n'/, }"
    fi
    if [[ -z "$(tofu_q state list 2>/dev/null)" ]]; then pass "tofu state is empty"; else fail "tofu state not empty: $(tofu_q state list | tr '\n' ' ')"; fi
    check_media_unchanged
    summary
    exit $?
fi

# ---------------------------------------------------------------------------
section "Instance config: ${CFG_NAME}"

if ! inst="$(instance_json)"; then
    fail "instance ${CFG_NAME} does not exist"
    summary
    exit 1
fi
cfg="$(jq '.expanded_config' <<<"${inst}")"
dev="$(jq '.expanded_devices' <<<"${inst}")"
c() { jq -r --arg k "$1" '.[$k] // ""' <<<"${cfg}"; }
d() { jq -r --arg n "$1" --arg k "$2" '.[$n][$k] // ""' <<<"${dev}"; }

expect_eq "status" "Running" "$(jq -r .status <<<"${inst}")"
expect_eq "type" "virtual-machine" "$(jq -r .type <<<"${inst}")"
expect_eq "profiles" "[]" "$(jq -c .profiles <<<"${inst}")"
expect_eq "user.managed-by" "${CFG_TAG}" "$(c user.managed-by)"
expect_eq "limits.cpu" "${CFG_VCPU}" "$(c limits.cpu)"
expect_eq "limits.memory" "${CFG_MEMORY}" "$(c limits.memory)"
expect_eq "security.secureboot" "true" "$(c security.secureboot)"
expect_eq "image.os" "${CFG_IMAGE_OS}" "$(c image.os)"
expect_eq "image.release" "${CFG_IMAGE_RELEASE}" "$(c image.release)"
if [[ "$(c image.os | tr '[:upper:]' '[:lower:]')" == "windows" ]]; then
    pass "image.os is exactly 'Windows' (server Windows handling + client incus shell)"
else
    fail "image.os must be exactly 'Windows'; the Incus 7.7 client's incus shell needs an exact match"
fi
if [[ -n "${CFG_PINNED_UUID}" ]]; then
    expect_eq "volatile.uuid (pinned)" "${CFG_PINNED_UUID,,}" "$(c volatile.uuid | tr 'A-Z' 'a-z')"
fi
info "volatile.uuid = $(c volatile.uuid)  (SMBIOS UUID; see INSTALL-WINDOWS.md licensing notes)"

expect_eq "root: type" "disk" "$(d root type)"
expect_eq "root: path" "/" "$(d root path)"
expect_eq "root: pool" "${CFG_POOL}" "$(d root pool)"
expect_eq "root: size" "${CFG_ROOT_SIZE}" "$(d root size)"
expect_eq "root: no source" "" "$(d root source)"
expect_eq "vtpm: type" "tpm" "$(d vtpm type)"
expect_eq "vtpm: path" "/dev/tpm0" "$(d vtpm path)"
expect_eq "eth0: type" "nic" "$(d eth0 type)"
expect_eq "eth0: network" "${CFG_NETWORK}" "$(d eth0 network)"

expected_devs='["eth0","root","vtpm"'
if [[ "${CFG_ATTACH_INSTALL}" == "true" ]]; then
    expected_devs+=',"install"'
    expect_eq "install: pool" "${CFG_POOL}" "$(d install pool)"
    expect_eq "install: source" "${CFG_MEDIA}" "$(d install source)"
    expect_eq "install: boot.priority (unset = below root disk)" "" "$(d install boot.priority)"
    expect_eq "install: attached (unset = true)" "" "$(d install attached)"
fi
if [[ "${CFG_ATTACH_AGENT}" == "true" ]]; then
    expected_devs+=',"agent"'
    expect_eq "agent: source" "agent:config" "$(d agent source)"
    expect_eq "agent: boot.priority (unset = below root disk)" "" "$(d agent boot.priority)"
fi
expect_eq "device set" "$(jq -c 'sort' <<<"${expected_devs}]")" "$(jq -c 'keys' <<<"${dev}")"

# The firmware's boot order: the root disk must outrank every CD.
root_prio="$(d root boot.priority)"
info "boot priority: root=${root_prio:-1 (implicit)}, install=$(d install boot.priority || true), agent=$(d agent boot.priority || true)"

snaps="$(iq "/1.0/instances/${CFG_NAME}/snapshots" | jq -r '.[] | split("/") | last' | tr '\n' ' ')"
if [[ "${CFG_SNAPSHOT}" == "true" ]]; then
    [[ " ${snaps} " == *" clean-install "* ]] && pass "snapshot clean-install exists" || fail "snapshot clean-install missing"
else
    info "snapshots: ${snaps:-none}"
fi

# ---------------------------------------------------------------------------
section "Boot evidence (firmware log of the current boot)"

boot_lines="$(firmware_boot_lines)"
if [[ -z "${boot_lines}" ]]; then
    warn "no BdsDxe lines in the console log (VM just started?)"
else
    detail <<<"${boot_lines}"
    started="$(grep -E '^BdsDxe: starting' <<<"${boot_lines}" | tail -1)"
    if grep -qiE 'Access Denied|Security Violation' <<<"${boot_lines}"; then
        warn "firmware reported a Secure Boot refusal in this boot (see lines above)"
    fi
    case "${EXPECT_BOOT}" in
        cdrom)
            if [[ "${started}" == *CD-ROM* ]]; then pass "firmware started the CD-ROM (install media)"; else fail "firmware did not start the CD-ROM; last start: ${started:-none}"; fi
            ;;
        disk)
            if [[ -n "${started}" && "${started}" != *CD-ROM* ]]; then pass "firmware started a disk entry: ${started#BdsDxe: starting }"; else fail "firmware did not start the disk; last start: ${started:-none}"; fi
            ;;
        any) info "last firmware start: ${started:-none}" ;;
    esac
fi

if png="$(screenshot)"; then
    pass "VGA screenshot saved: ${png}"
else
    warn "could not capture a VGA screenshot"
fi
if [[ "${CFG_ATTACH_INSTALL}" == "true" && "${EXPECT_BOOT}" == "cdrom" ]]; then
    human "Windows Setup visible and the 100 GiB disk listed: incus restart ${CFG_REMOTE}:${CFG_NAME} --force --console=vga  (press a key at 'Press any key to boot from CD or DVD')"
fi

check_media_unchanged

# ---------------------------------------------------------------------------
section "Drift"

plan_out="$(tofu_q plan -input=false -no-color -lock=false -detailed-exitcode 2>&1)"
case $? in
    0) pass "tofu plan: no changes" ;;
    2) fail "tofu plan: changes pending (drift)"; grep -E '^\s+[-+~]|will be|must be' <<<"${plan_out}" | head -30 | detail ;;
    *) fail "tofu plan errored"; tail -15 <<<"${plan_out}" | detail ;;
esac

summary
