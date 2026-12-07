#!/usr/bin/env bash
# Pre-apply checks for win11-ref. Exits non-zero if any check fails.
#
#   scripts/preflight.sh                  # everything (Phase 2 gate)
#   scripts/preflight.sh --media-optional # Phase 0: media checks warn instead of fail,
#                                         # and the plan is made without the media
#   scripts/preflight.sh --skip-smoke     # skip the smoke-test VM
#
# Read-only against the target, except the smoke test, which creates and then
# deletes a tagged VM named <instance>-smoke.

source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

MEDIA_OPTIONAL=0
SKIP_SMOKE=0
for arg in "$@"; do
    case "${arg}" in
        --media-optional) MEDIA_OPTIONAL=1 ;;
        --skip-smoke) SKIP_SMOKE=1 ;;
        -h | --help) sed -n '2,12p' "$0"; exit 0 ;;
        *) die "unknown argument: ${arg}" ;;
    esac
done

require_tools tofu incus jq

# ---------------------------------------------------------------------------
section "Tool versions"

tofu_pin="$(tr -d '[:space:]' <"${TOFU_DIR}/.opentofu-version")"
tofu_have="$(tofu version -json | jq -r .terraform_version)"
expect_eq "tofu version (pin in tofu/.opentofu-version)" "${tofu_pin}" "${tofu_have}"

load_settings
info "target ${CFG_REMOTE}: project=${CFG_PROJECT} pool=${CFG_POOL} network=${CFG_NETWORK} instance=${CFG_NAME}"

client_have="$(incus version 2>/dev/null | sed -n 's/^Client version: //p')"
expect_eq "incus client version" "${EXPECT_INCUS_VERSION}" "${client_have}"

provider_pin="$(sed -n 's/^ *version *= *"\([^"]*\)".*/\1/p' "${TOFU_DIR}/opentofu_version.tf" | head -1)"
provider_lock="$(grep -A1 'registry.opentofu.org/lxc/incus' "${TOFU_DIR}/.terraform.lock.hcl" 2>/dev/null \
    | sed -n 's/^ *version *= *"\([^"]*\)".*/\1/p')"
expect_eq "lxc/incus provider (lock file vs pin)" "${provider_pin}" "${provider_lock}"

# ---------------------------------------------------------------------------
section "Target host"

if server="$(incus query "${CFG_REMOTE}:/1.0" 2>/dev/null)"; then
    pass "remote ${CFG_REMOTE} reachable"
    expect_eq "client is trusted" "trusted" "$(jq -r .auth <<<"${server}")"
    expect_eq "incus server version" "${EXPECT_INCUS_VERSION}" "$(jq -r .environment.server_version <<<"${server}")"
    if jq -e '.environment.driver | split(" | ") | index("qemu")' <<<"${server}" >/dev/null; then
        pass "server has the qemu (VM) driver"
    else
        fail "server has no qemu driver: $(jq -r .environment.driver <<<"${server}")"
    fi
    for ext in instance_nvram instance_console_screenshot vm_boot_priority_skip; do
        if jq -e --arg e "${ext}" '.api_extensions | index($e)' <<<"${server}" >/dev/null; then
            pass "API extension ${ext}"
        else
            warn "API extension ${ext} missing (boot evidence/override helpers degrade)"
        fi
    done
else
    fail "remote ${CFG_REMOTE} not reachable (incus remote list; check client cert trust)"
    summary
    exit 1
fi

check "project ${CFG_PROJECT} exists" incus query "${CFG_REMOTE}:/1.0/projects/${CFG_PROJECT}"

if pool="$(incus query "${CFG_REMOTE}:/1.0/storage-pools/${CFG_POOL}" 2>/dev/null)"; then
    pass "storage pool ${CFG_POOL} exists (driver $(jq -r .driver <<<"${pool}"), status $(jq -r .status <<<"${pool}"))"
    pres="$(incus query "${CFG_REMOTE}:/1.0/storage-pools/${CFG_POOL}/resources" 2>/dev/null)"
    if [[ -n "${pres}" ]]; then
        info "pool space: $(jq -r '"\((.space.used/1073741824*10|floor)/10) GiB used of \((.space.total/1073741824*10|floor)/10) GiB"' <<<"${pres}")"
    fi
else
    fail "storage pool ${CFG_POOL} not found"
fi

if net="$(iq "/1.0/networks/${CFG_NETWORK}" 2>/dev/null)"; then
    pass "network ${CFG_NETWORK} exists (type $(jq -r .type <<<"${net}"))"
    expect_eq "network ${CFG_NETWORK} managed" "true" "$(jq -r .managed <<<"${net}")"
    v4="$(jq -r '.config["ipv4.address"] // "none"' <<<"${net}")"
    dhcp="$(jq -r '.config["ipv4.dhcp"] // "true (default)"' <<<"${net}")"
    if [[ "${v4}" != "none" && "${dhcp}" != "false" ]]; then
        pass "network ${CFG_NETWORK} serves DHCP: ipv4.address=${v4} ipv4.dhcp=${dhcp}"
    else
        fail "network ${CFG_NETWORK} does not serve IPv4 DHCP: ipv4.address=${v4} ipv4.dhcp=${dhcp}"
    fi
else
    fail "network ${CFG_NETWORK} not found in project ${CFG_PROJECT}"
fi

if existing="$(instance_json)"; then
    owner="$(jq -r '.config["user.managed-by"] // ""' <<<"${existing}")"
    if [[ "${owner}" == "${CFG_TAG}" ]]; then
        info "instance ${CFG_NAME} already exists and is ours (status $(jq -r .status <<<"${existing}"))"
    else
        fail "instance ${CFG_NAME} exists but is NOT tagged user.managed-by=${CFG_TAG}; pick another instance_name"
    fi
else
    info "instance ${CFG_NAME} does not exist yet"
fi

# ---------------------------------------------------------------------------
section "Install media: ${CFG_POOL}/${CFG_MEDIA}"

media_problem() {
    if ((MEDIA_OPTIONAL)); then warn "$*"; else fail "$*"; fi
    MEDIA_OK=0
}
MEDIA_OK=1

if mj="$(media_json)"; then
    pass "volume ${CFG_MEDIA} exists"
    ctype="$(jq -r .content_type <<<"${mj}")"
    [[ "${ctype}" == "iso" ]] && pass "content_type = iso" || media_problem "content_type is '${ctype}', not 'iso'"

    meta="$(media_meta_json <<<"${mj}")"
    vol_size="$(jq -r '.config.size // ""' <<<"${mj}")"
    info "description: $(jq -r .description <<<"${mj}")"
    for key in sha256 size distrobuilder virtio-win viosock built; do
        val="$(jq -r --arg k "${key}" '.[$k] // ""' <<<"${meta}")"
        if [[ -n "${val}" ]]; then pass "metadata ${key}=${val}"; else media_problem "metadata '${key}=' missing from the volume description"; fi
    done
    # The QEMU fw_cfg driver isn't injected by distrobuilder; PREPARE-INSTALL-MEDIA.md
    # step 8b adds it. Without it Windows has a driverless (hidden) ACPI\QEMU0002 device.
    fwcfg="$(jq -r '.fwcfg // ""' <<<"${meta}")"
    if [[ "${fwcfg}" == "yes" ]]; then
        pass "metadata fwcfg=yes (QEMU fw_cfg driver added by step 8b)"
    else
        media_problem "metadata fwcfg=yes required, got '${fwcfg:-missing}': media built without PREPARE-INSTALL-MEDIA.md step 8b"
    fi
    meta_size="$(jq -r '.size // ""' <<<"${meta}")"
    if [[ -n "${meta_size}" && "${meta_size}" == "${vol_size}" ]]; then
        pass "volume size ${vol_size} bytes matches the manifest size"
    else
        media_problem "volume size '${vol_size}' does not match manifest size '${meta_size}' (truncated or wrong import?)"
    fi
    sha="$(jq -r '.sha256 // ""' <<<"${meta}")"
    [[ "${sha}" =~ ^[0-9a-f]{64}$ ]] || media_problem "metadata sha256 is not a 64-hex digest"
    used_by="$(jq -r '.used_by | length' <<<"${mj}")"
    info "volume used by ${used_by} instance(s)"
else
    media_problem "volume ${CFG_MEDIA} not found in pool ${CFG_POOL}"
fi

if ((!MEDIA_OK)); then
    cat <<EOF | detail
What the media owner needs to do (PREPARE-INSTALL-MEDIA.md, step 13):
  incus storage volume import "${CFG_REMOTE}:${CFG_POOL}" <artifact>.incus.iso ${CFG_MEDIA} --type=iso
  incus storage volume set "${CFG_REMOTE}:${CFG_POOL}" ${CFG_MEDIA} --property \\
    description="\$(cat <artifact>.description.txt)"
The description must contain: sha256= size= distrobuilder= virtio-win= viosock= fwcfg=yes built=
and size= must equal the ISO size in bytes. fwcfg=yes means the media was built with
step 8b (QEMU fw_cfg driver). Then tell the agent the import is done.
EOF
fi

# ---------------------------------------------------------------------------
if ((SKIP_SMOKE)); then
    section "Smoke test (skipped)"
else
    section "Smoke test: empty VM + Secure Boot + vTPM on ${CFG_REMOTE}"
    SMOKE="${CFG_NAME}-smoke"
    smoke_cleanup() {
        if iq "/1.0/instances/${SMOKE}" >/dev/null 2>&1; then
            delete_owned_instance "${SMOKE}" >/dev/null 2>&1
        fi
    }
    trap smoke_cleanup EXIT INT TERM

    if iq "/1.0/instances/${SMOKE}" >/dev/null 2>&1; then
        info "leftover ${SMOKE} found; deleting it first (tag-checked)"
        delete_owned_instance "${SMOKE}" >/dev/null || { summary; exit 1; }
    fi

    smoke_ok=1
    smoke_log="$(mktemp)"
    {
        incus init "${CFG_REMOTE}:${SMOKE}" --project "${CFG_PROJECT}" --empty --vm --no-profiles \
            -c "user.managed-by=${CFG_TAG}" -c security.secureboot=true -c "image.os=${CFG_IMAGE_OS}" -c "image.release=${CFG_IMAGE_RELEASE}" \
            -c limits.cpu=1 -c limits.memory=1GiB \
            -s "${CFG_POOL}" -d root,size=1GiB &&
            incus config device add "${CFG_REMOTE}:${SMOKE}" --project "${CFG_PROJECT}" vtpm tpm path=/dev/tpm0 &&
            incus config device add "${CFG_REMOTE}:${SMOKE}" --project "${CFG_PROJECT}" eth0 nic "network=${CFG_NETWORK}"
    } >"${smoke_log}" 2>&1 || smoke_ok=0
    if ((smoke_ok)); then
        pass "created ${SMOKE} (tagged, Secure Boot on, vtpm, NIC on ${CFG_NETWORK})"
    else
        fail "could not create ${SMOKE}"
        detail <"${smoke_log}"
    fi

    if ((smoke_ok)); then
        if incus start "${CFG_REMOTE}:${SMOKE}" --project "${CFG_PROJECT}" >"${smoke_log}" 2>&1; then
            status=""
            for _ in $(seq 1 15); do
                status="$(iq "/1.0/instances/${SMOKE}" | jq -r .status)"
                [[ "${status}" == "Running" ]] && break
                sleep 2
            done
            expect_eq "${SMOKE} status after start" "Running" "${status}"
            # Give the firmware a moment, then prove OVMF ran.
            sleep 8
            if firmware_boot_lines "${SMOKE}" | grep -q .; then
                pass "UEFI firmware ran (BdsDxe boot attempts in console log)"
            else
                warn "no BdsDxe lines in console log yet (firmware still initialising?)"
            fi
            sb="$(iq "/1.0/instances/${SMOKE}" | jq -r '.expanded_config["security.secureboot"]')"
            expect_eq "${SMOKE} security.secureboot" "true" "${sb}"
        else
            fail "${SMOKE} failed to start (vTPM/swtpm, Secure Boot firmware or NIC problem)"
            detail <"${smoke_log}"
        fi
        if delete_owned_instance "${SMOKE}" >"${smoke_log}" 2>&1; then
            pass "deleted ${SMOKE}"
        else
            fail "could not delete ${SMOKE}"
            detail <"${smoke_log}"
        fi
        if iq "/1.0/instances/${SMOKE}" >/dev/null 2>&1; then
            fail "${SMOKE} still exists after delete"
        else
            pass "nothing left behind (${SMOKE} gone)"
        fi
    fi
    rm -f "${smoke_log}"
    trap - EXIT INT TERM
fi

# ---------------------------------------------------------------------------
section "OpenTofu"

check "tofu fmt -check" tofu_q fmt -check -recursive
if out="$(tofu_q validate -no-color 2>&1)"; then pass "tofu validate"; else fail "tofu validate"; detail <<<"${out}"; fi

plan_args=(-input=false -no-color -lock=false -out=preflight.tfplan)
if ((!MEDIA_OK)); then
    plan_args+=(-var attach_install_media=false)
    warn "media not ready: planning with attach_install_media=false (the real plan will add the 'install' device)"
fi

plan_out="$(tofu_q plan "${plan_args[@]}" 2>&1)"
plan_rc=$?
if ((plan_rc != 0)); then
    fail "tofu plan failed"
    tail -20 <<<"${plan_out}" | detail
else
    pass "tofu plan succeeded"
    plan_json="$(tofu_q show -json preflight.tfplan)"
    changes="$(jq -c '[.resource_changes[] | select(.change.actions != ["no-op"] and .change.actions != ["read"])
                      | {address, actions: .change.actions}]' <<<"${plan_json}")"
    in_state="$(tofu_q state list 2>/dev/null | grep -c '^incus_instance.win11$' || true)"

    if ((in_state == 0)); then
        expected_changes='[{"address":"incus_instance.win11","actions":["create"]},{"address":"terraform_data.first_start","actions":["create"]}]'
        if jq -e --argjson e "${expected_changes}" 'sort_by(.address) == $e' <<<"${changes}" >/dev/null; then
            pass "plan: one instance (incus_instance.win11) + its first-start step, nothing else"
        else
            fail "plan: expected ${expected_changes}, got ${changes}"
        fi
        devices="$(jq -c '[.resource_changes[] | select(.address=="incus_instance.win11") | .change.after.device[] | .name] | sort' <<<"${plan_json}")"
        expected='["eth0","root","vtpm"'
        if ((MEDIA_OK)) && [[ "${CFG_ATTACH_INSTALL}" == "true" ]]; then expected+=',"install"'; fi
        [[ "${CFG_ATTACH_AGENT}" == "true" ]] && expected+=',"agent"'
        expected="$(jq -c 'sort' <<<"${expected}]")"
        expect_eq "plan: devices" "${expected}" "${devices}"
        after="$(jq -c '.resource_changes[] | select(.address=="incus_instance.win11") | .change.after' <<<"${plan_json}")"
        expect_eq "plan: type" "virtual-machine" "$(jq -r .type <<<"${after}")"
        expect_eq "plan: image (empty VM)" "null" "$(jq -r .image <<<"${after}")"
        expect_eq "plan: profiles" "[]" "$(jq -c .profiles <<<"${after}")"
        expect_eq "plan: limits.cpu" "${CFG_VCPU}" "$(jq -r '.config["limits.cpu"]' <<<"${after}")"
        expect_eq "plan: limits.memory" "${CFG_MEMORY}" "$(jq -r '.config["limits.memory"]' <<<"${after}")"
        expect_eq "plan: security.secureboot" "true" "$(jq -r '.config["security.secureboot"]' <<<"${after}")"
        expect_eq "plan: user.managed-by" "${CFG_TAG}" "$(jq -r '.config["user.managed-by"]' <<<"${after}")"
        expect_eq "plan: root size" "${CFG_ROOT_SIZE}" "$(jq -r '.device[] | select(.name=="root") | .properties.size' <<<"${after}")"
    else
        if jq -e 'length == 0' <<<"${changes}" >/dev/null; then
            pass "plan: no changes (instance already applied)"
        else
            warn "plan: instance already exists and the plan has changes: ${changes}"
        fi
    fi
fi
rm -f "${TOFU_DIR}/preflight.tfplan"

summary
