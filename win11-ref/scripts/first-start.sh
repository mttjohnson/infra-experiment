#!/usr/bin/env bash
# Set the instance keys the Incus provider cannot manage, then do the first start.
#
# Run by `tofu apply` (terraform_data.first_start) with FS_* environment
# variables. Can also be run by hand; without FS_* it reads the tofu settings:
#
#   scripts/first-start.sh
#
# - image.os=Windows and image.release=<version>: set *before the first boot*
#   so Incus uses its Windows VM handling (provider 1.2.1 rejects image.* keys;
#   Incus rejects them in profiles). image.os must be exactly "Windows" for the
#   7.7 client's `incus shell` (see docs/ENVIRONMENT.md).
# - volatile.uuid (optional, FS_PINNED_UUID): only set on a never-started VM.
# - Starts the VM only if it has never been started; otherwise power state is
#   left alone.

set -euo pipefail

if [[ -z "${FS_NAME:-}" ]]; then
    source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
    set -e
    load_settings
    FS_REMOTE="${CFG_REMOTE}" FS_PROJECT="${CFG_PROJECT}" FS_NAME="${CFG_NAME}"
    FS_TAG="${CFG_TAG}" FS_IMAGE_OS="${CFG_IMAGE_OS}" FS_IMAGE_RELEASE="${CFG_IMAGE_RELEASE}"
    FS_PINNED_UUID="${CFG_PINNED_UUID}"
fi

: "${FS_REMOTE:?}" "${FS_PROJECT:?}" "${FS_NAME:?}" "${FS_TAG:?}" "${FS_IMAGE_OS:?}" "${FS_IMAGE_RELEASE:?}"
FS_PINNED_UUID="${FS_PINNED_UUID:-}"
target="${FS_REMOTE}:${FS_NAME}"
p=(--project "${FS_PROJECT}")
log() { printf 'first-start: %s\n' "$*"; }

inst="$(incus query "${FS_REMOTE}:/1.0/instances/${FS_NAME}?project=${FS_PROJECT}")"
tag="$(jq -r '.config["user.managed-by"] // ""' <<<"${inst}")"
if [[ "${tag}" != "${FS_TAG}" ]]; then
    log "refusing: ${FS_NAME} has user.managed-by='${tag}', expected '${FS_TAG}'"
    exit 1
fi

status="$(jq -r .status <<<"${inst}")"
# volatile.last_state.power is only written once the VM has been started.
never_started=0
[[ -z "$(jq -r '.config["volatile.last_state.power"] // ""' <<<"${inst}")" ]] && never_started=1

for kv in "image.os=${FS_IMAGE_OS}" "image.release=${FS_IMAGE_RELEASE}"; do
    key="${kv%%=*}" want="${kv#*=}"
    cur="$(jq -r --arg k "${key}" '.config[$k] // ""' <<<"${inst}")"
    if [[ "${cur}" != "${want}" ]]; then
        incus config set "${target}" "${p[@]}" "${key}=${want}"
        log "set ${key}='${want}' (was '${cur}')"
        if ((!never_started)) && [[ "${status}" == "Running" ]]; then
            log "note: VM already running; the server reads ${key} at the next start"
        fi
    else
        log "${key} already '${want}'"
    fi
done

if [[ -n "${FS_PINNED_UUID}" ]]; then
    cur_uuid="$(jq -r '.config["volatile.uuid"] // ""' <<<"${inst}")"
    if [[ "${cur_uuid,,}" == "${FS_PINNED_UUID,,}" ]]; then
        log "volatile.uuid already pinned"
    elif ((never_started)); then
        incus config set "${target}" "${p[@]}" volatile.uuid="${FS_PINNED_UUID}"
        log "pinned volatile.uuid=${FS_PINNED_UUID}"
    else
        log "ERROR: volatile.uuid is ${cur_uuid}, wanted ${FS_PINNED_UUID}, and the VM has already booted; not changing a booted VM's identity"
        exit 1
    fi
fi

if ((never_started)) && [[ "${status}" != "Running" ]]; then
    incus start "${target}" "${p[@]}"
    log "started ${FS_NAME} (first boot)"
else
    log "not starting: status=${status}, never_started=${never_started}"
fi
