#!/usr/bin/env bash
# shellcheck disable=SC2034  # CFG_* and constants are used by the scripts that source this
# Shared helpers for the win11-ref scripts. Source it; don't run it.
#
# Settings come from the tofu configuration itself (variables.tf defaults +
# variables.auto.tfvars), read through `tofu console`, so the scripts and tofu
# can never disagree. TF_VAR_* and TF_WORKSPACE are honoured the same way tofu
# honours them.

set -uo pipefail

LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
IMPL_DIR="$(dirname -- "${LIB_DIR}")"
TOFU_DIR="${TOFU_DIR:-${IMPL_DIR}/tofu}"
ARTIFACT_DIR="${ARTIFACT_DIR:-${IMPL_DIR}/artifacts}"
EXPECT_INCUS_VERSION="${EXPECT_INCUS_VERSION:-7.7}"

# EFI global variable GUID (Boot####, BootOrder) for the NVRAM API.
EFI_GLOBAL_GUID="8be4df61-93ca-11d2-aa0d-00e098032b8c"

# --- Output -------------------------------------------------------------------

if [[ -t 1 ]]; then
    C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YEL=$'\e[33m' C_BLU=$'\e[36m' C_BLD=$'\e[1m' C_RST=$'\e[0m'
else
    C_RED="" C_GRN="" C_YEL="" C_BLU="" C_BLD="" C_RST=""
fi

N_PASS=0
N_FAIL=0
N_WARN=0
N_HUMAN=0

section() { printf '\n%s== %s ==%s\n' "${C_BLD}" "$*" "${C_RST}"; }
pass()    { printf '  %s[PASS]%s  %s\n' "${C_GRN}" "${C_RST}" "$*"; N_PASS=$((N_PASS + 1)); }
fail()    { printf '  %s[FAIL]%s  %s\n' "${C_RED}" "${C_RST}" "$*"; N_FAIL=$((N_FAIL + 1)); }
warn()    { printf '  %s[WARN]%s  %s\n' "${C_YEL}" "${C_RST}" "$*"; N_WARN=$((N_WARN + 1)); }
info()    { printf '  [INFO]  %s\n' "$*"; }
human()   { printf '  %s[HUMAN]%s %s\n' "${C_BLU}" "${C_RST}" "$*"; N_HUMAN=$((N_HUMAN + 1)); }
detail()  { sed 's/^/          /'; }
die()     { printf '%sERROR:%s %s\n' "${C_RED}" "${C_RST}" "$*" >&2; exit 2; }

# check <description> <command...>: PASS if the command succeeds.
check() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then pass "${desc}"; else fail "${desc}"; fi
}

# expect_eq <description> <expected> <actual>
expect_eq() {
    if [[ "$2" == "$3" ]]; then
        pass "$1 = $3"
    else
        fail "$1: expected '$2', got '$3'"
    fi
}

summary() {
    section "Summary"
    printf '  %d passed, %d failed, %d warnings, %d human checks\n' \
        "${N_PASS}" "${N_FAIL}" "${N_WARN}" "${N_HUMAN}"
    if ((N_FAIL > 0)); then
        printf '  %sRESULT: FAIL%s\n' "${C_RED}" "${C_RST}"
        return 1
    fi
    printf '  %sRESULT: PASS%s\n' "${C_GRN}" "${C_RST}"
    return 0
}

require_tools() {
    local t
    for t in "$@"; do
        command -v "${t}" >/dev/null 2>&1 || die "required tool '${t}' not found on PATH"
    done
}

# --- Settings from tofu -------------------------------------------------------

tofu_q() { tofu -chdir="${TOFU_DIR}" "$@"; }

ensure_tofu_init() {
    if [[ ! -d "${TOFU_DIR}/.terraform" ]]; then
        tofu_q init -input=false -no-color >/dev/null || die "tofu init failed in ${TOFU_DIR}"
    fi
}

# Populate the CFG_* globals from the tofu variables.
load_settings() {
    ensure_tofu_init
    local raw
    raw="$(tofu_q console -no-color <<'EOF'
jsonencode({
  remote          = var.incus_remote
  project         = var.incus_project
  pool            = var.storage_pool
  network         = var.network
  name            = var.instance_name
  vcpu            = var.vcpu
  memory          = var.memory
  root_size       = var.root_disk_size
  image_os        = var.image_os
  image_release   = var.image_release
  tag             = var.implementation_tag
  media           = var.install_media_volume
  attach_install  = var.attach_install_media
  attach_agent    = var.attach_agent_media
  snapshot        = var.clean_install_snapshot
  pinned_uuid     = var.pinned_uuid
})
EOF
    )" || die "could not read tofu variables (tofu console failed)"
    SETTINGS_JSON="$(jq -r '.' <<<"${raw}")" || die "could not parse tofu console output: ${raw}"

    CFG_REMOTE="$(jq -r .remote <<<"${SETTINGS_JSON}")"
    CFG_PROJECT="$(jq -r .project <<<"${SETTINGS_JSON}")"
    CFG_POOL="$(jq -r .pool <<<"${SETTINGS_JSON}")"
    CFG_NETWORK="$(jq -r .network <<<"${SETTINGS_JSON}")"
    CFG_NAME="$(jq -r .name <<<"${SETTINGS_JSON}")"
    CFG_VCPU="$(jq -r .vcpu <<<"${SETTINGS_JSON}")"
    CFG_MEMORY="$(jq -r .memory <<<"${SETTINGS_JSON}")"
    CFG_ROOT_SIZE="$(jq -r .root_size <<<"${SETTINGS_JSON}")"
    CFG_IMAGE_OS="$(jq -r .image_os <<<"${SETTINGS_JSON}")"
    CFG_IMAGE_RELEASE="$(jq -r .image_release <<<"${SETTINGS_JSON}")"
    CFG_TAG="$(jq -r .tag <<<"${SETTINGS_JSON}")"
    CFG_MEDIA="$(jq -r .media <<<"${SETTINGS_JSON}")"
    CFG_ATTACH_INSTALL="$(jq -r .attach_install <<<"${SETTINGS_JSON}")"
    CFG_ATTACH_AGENT="$(jq -r .attach_agent <<<"${SETTINGS_JSON}")"
    CFG_SNAPSHOT="$(jq -r .snapshot <<<"${SETTINGS_JSON}")"
    CFG_PINNED_UUID="$(jq -r '.pinned_uuid // ""' <<<"${SETTINGS_JSON}")"
}

# --- Incus helpers -------------------------------------------------------------

# iq <api-path> [query-string]: GET against the target remote/project, JSON out.
iq() {
    local path="$1" qs="${2:-}"
    local sep="?"
    [[ "${path}" == *\?* ]] && sep="&"
    incus query "${CFG_REMOTE}:${path}${sep}project=${CFG_PROJECT}${qs:+&${qs}}"
}

instance_json() { iq "/1.0/instances/${1:-${CFG_NAME}}" "recursion=1" 2>/dev/null; }

media_json() { iq "/1.0/storage-pools/${CFG_POOL}/volumes/custom/${CFG_MEDIA}" 2>/dev/null; }

# Firmware boot attempts from the current boot's serial console log
# (OVMF prints "BdsDxe: loading/starting/failed to load Boot#### ...").
firmware_boot_lines() {
    incus console "${CFG_REMOTE}:${1:-${CFG_NAME}}" --project "${CFG_PROJECT}" --show-log 2>/dev/null \
        | tr -d '\r' \
        | grep -aoE 'BdsDxe: [^[]*' \
        | sed 's/ *$//'
}

# Save a PNG of the VGA console. Prints the path on success.
screenshot() {
    local name="${1:-${CFG_NAME}}"
    local dir="${ARTIFACT_DIR}/screens"
    local out
    mkdir -p "${dir}"
    out="${dir}/${name}-$(date -u +%Y%m%dT%H%M%SZ).png"
    if incus query --raw "${CFG_REMOTE}:/1.0/instances/${name}/console?type=vga&project=${CFG_PROJECT}" >"${out}" 2>/dev/null \
        && [[ "$(head -c 4 "${out}" | od -An -c | tr -d ' ')" == "211PNG" ]]; then
        printf '%s\n' "${out}"
    else
        rm -f "${out}"
        return 1
    fi
}

# Parse "key=value" tokens from the install media description into JSON.
media_meta_json() {
    jq -c '
        (.description // "") | split(" ")
        | map(select(test("^[a-z0-9.-]+=")) | capture("^(?<k>[a-z0-9.-]+)=(?<v>.*)$"))
        | map({(.k): .v}) | add // {}
    '
}

# Delete an instance only if it carries our ownership tag.
delete_owned_instance() {
    local name="$1" tag
    tag="$(iq "/1.0/instances/${name}" 2>/dev/null | jq -r '.config["user.managed-by"] // ""')"
    if [[ "${tag}" != "${CFG_TAG}" ]]; then
        fail "refusing to delete ${name}: user.managed-by='${tag}', not '${CFG_TAG}'"
        return 1
    fi
    incus delete "${CFG_REMOTE}:${name}" --project "${CFG_PROJECT}" --force
}
