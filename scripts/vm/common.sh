#!/usr/bin/env bash
# scripts/vm/common.sh — Shared configuration and helpers for Compute Engine lifecycle scripts.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# Load optional .env.vm without overwriting values already set in the environment
# (preserves precedence: CLI args > exported env > .env.vm > defaults).
load_vm_env_file() {
    local env_path="${1:-${REPO_ROOT}/.env.vm}"
    [[ -f "${env_path}" ]] || return 0

    local line key val
    while IFS= read -r line || [[ -n "${line}" ]]; do
        # Trim leading/trailing whitespace
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "${line}" || "${line}" == \#* ]] && continue
        [[ "${line}" == *=* ]] || continue

        key="${line%%=*}"
        val="${line#*=}"
        key="${key#"${key%%[![:space:]]*}"}"
        key="${key%"${key##*[![:space:]]}"}"
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"

        # Strip optional matching single or double quotes
        if [[ ( "${val}" == \"*\" && "${val}" == *\" ) || ( "${val}" == \'*\' && "${val}" == *\' ) ]]; then
            val="${val:1:${#val}-2}"
        fi

        if [[ "${key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [[ -z "${!key+x}" ]]; then
            export "${key}=${val}"
        fi
    done < "${env_path}"
}

load_vm_env_file "${VM_ENV_FILE:-${REPO_ROOT}/.env.vm}"

# ── Defaults ──────────────────────────────────────────────────────────────────
VM_REGION="${VM_REGION:-asia-southeast1}"
VM_ZONE="${VM_ZONE:-asia-southeast1-c}"
VM_NAME="${VM_NAME:-krill-vm}"
VM_MACHINE_TYPE="${VM_MACHINE_TYPE:-e2-standard-2}"
VM_SPOT="${VM_SPOT:-0}"

VM_BOOT_DISK_GB="${VM_BOOT_DISK_GB:-30}"
VM_BOOT_DISK_TYPE="${VM_BOOT_DISK_TYPE:-pd-balanced}"

VM_DATA_DISK_NAME="${VM_DATA_DISK_NAME:-krill-data}"
VM_DATA_DISK_GB="${VM_DATA_DISK_GB:-40}"
VM_DATA_DISK_TYPE="${VM_DATA_DISK_TYPE:-pd-balanced}"
VM_DATA_DEVICE_NAME="${VM_DATA_DEVICE_NAME:-krill-data}"

VM_SA_NAME="${VM_SA_NAME:-krill-vm-sa}"
VM_NETWORK_TAG="${VM_NETWORK_TAG:-krill-vm}"
VM_FIREWALL_RULE="${VM_FIREWALL_RULE:-krill-allow-iap-ssh}"
VM_DENY_SSH_FIREWALL_RULE="${VM_DENY_SSH_FIREWALL_RULE:-krill-deny-public-ssh}"

AR_REPO="${AR_REPO:-krill}"
IMAGE_NAME="${IMAGE_NAME:-krill-vm}"
IMAGE_TAG="${IMAGE_TAG:-latest}"

INSTALL_CODEX="${INSTALL_CODEX:-true}"
INSTALL_AGY="${INSTALL_AGY:-true}"
BUILD_REMOTE="${BUILD_REMOTE:-0}"

ENV_FILE="${ENV_FILE:-.env}"
SECRET_MANAGER_SECRET="${SECRET_MANAGER_SECRET:-}"
USE_IAP="${USE_IAP:-1}"

RESOURCE_LABELS="app=krill,managed-by=krill-makefile"

# ── Helpers ───────────────────────────────────────────────────────────────────
log() {
    printf '▶ %s\n' "$*"
}

ok() {
    printf '✓ %s\n' "$*"
}

warn() {
    printf '⚠ %s\n' "$*" >&2
}

die() {
    printf '✗ %s\n' "$*" >&2
    exit 1
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Required command '$1' not found on PATH."
}

resolve_project() {
    require_cmd gcloud
    if [[ -z "${GCP_PROJECT:-}" ]]; then
        GCP_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
    fi
    if [[ -z "${GCP_PROJECT}" || "${GCP_PROJECT}" == "(unset)" ]]; then
        die "GCP_PROJECT is not set. Run 'gcloud config set project YOUR_PROJECT_ID' or set GCP_PROJECT in .env.vm."
    fi
    export GCP_PROJECT
    AR_HOST="${VM_REGION}-docker.pkg.dev"
    IMAGE_URI="${AR_HOST}/${GCP_PROJECT}/${AR_REPO}/${IMAGE_NAME}:${IMAGE_TAG}"
    SA_EMAIL="${VM_SA_NAME}@${GCP_PROJECT}.iam.gserviceaccount.com"
}

resolve_env_file_path() {
    if [[ "${ENV_FILE}" == /* ]]; then
        printf '%s\n' "${ENV_FILE}"
    else
        printf '%s\n' "${REPO_ROOT}/${ENV_FILE}"
    fi
}

ssh_flags() {
    SSH_COMMON_FLAGS=(
        --project="${GCP_PROJECT}"
        --zone="${VM_ZONE}"
    )
    if [[ "${USE_IAP}" == "1" ]]; then
        SSH_COMMON_FLAGS+=(--tunnel-through-iap)
    fi
}

vm_ssh() {
    ssh_flags
    gcloud compute ssh "${VM_NAME}" "${SSH_COMMON_FLAGS[@]}" -- "$@"
}

vm_ssh_tty() {
    ssh_flags
    gcloud compute ssh "${VM_NAME}" "${SSH_COMMON_FLAGS[@]}" -- -t "$@"
}

vm_scp() {
    ssh_flags
    gcloud compute scp "${SSH_COMMON_FLAGS[@]}" "$@"
}

vm_exists() {
    gcloud compute instances describe "${VM_NAME}" \
        --project="${GCP_PROJECT}" \
        --zone="${VM_ZONE}" >/dev/null 2>&1
}

disk_exists() {
    gcloud compute disks describe "${VM_DATA_DISK_NAME}" \
        --project="${GCP_PROJECT}" \
        --zone="${VM_ZONE}" >/dev/null 2>&1
}

upload_compose_and_env() {
    local upload_env="${1:-1}"
    local remote_tmp_compose="/tmp/krill-docker-compose.$$.yml"
    local remote_tmp_meta="/tmp/krill-compose-env.$$"
    local local_meta
    local_meta="$(mktemp)"
    trap 'rm -f "${local_meta}"' RETURN

    printf 'KRILL_IMAGE=%s\n' "${IMAGE_URI}" > "${local_meta}"

    log "Uploading docker-compose.vm.yml and image config..."
    vm_scp "${REPO_ROOT}/docker-compose.vm.yml" "${VM_NAME}:${remote_tmp_compose}"
    vm_scp "${local_meta}" "${VM_NAME}:${remote_tmp_meta}"
    vm_ssh "sudo mkdir -p /opt/krill && \
            sudo install -m 0644 -o root -g root '${remote_tmp_compose}' /opt/krill/docker-compose.yml && \
            sudo install -m 0644 -o root -g root '${remote_tmp_meta}' /opt/krill/.compose.env && \
            rm -f '${remote_tmp_compose}' '${remote_tmp_meta}'"

    if [[ "${upload_env}" == "1" ]]; then
        if [[ -n "${SECRET_MANAGER_SECRET}" ]]; then
            log "Pulling secrets from GCP Secret Manager (${SECRET_MANAGER_SECRET})..."
            vm_ssh "sudo mkdir -p /mnt/krill-data/secrets && \
                    sudo chmod 0700 /mnt/krill-data/secrets && \
                    tmp_env=\$(mktemp) && chmod 0600 \"\${tmp_env}\" && \
                    gcloud secrets versions access latest --secret='${SECRET_MANAGER_SECRET}' --project='${GCP_PROJECT}' > \"\${tmp_env}\" && \
                    sudo install -m 0600 -o root -g root \"\${tmp_env}\" /mnt/krill-data/secrets/.env && \
                    rm -f \"\${tmp_env}\""
        else
            local local_env_path
            local_env_path="$(resolve_env_file_path)"
            if [[ -f "${local_env_path}" ]]; then
                local remote_tmp_env="/tmp/krill-secrets.$$.env"
                log "Uploading secrets from ${ENV_FILE} (chmod 0600 on persistent disk)..."
                vm_scp "${local_env_path}" "${VM_NAME}:${remote_tmp_env}"
                vm_ssh "sudo mkdir -p /mnt/krill-data/secrets && \
                        sudo chmod 0700 /mnt/krill-data/secrets && \
                        sudo install -m 0600 -o root -g root '${remote_tmp_env}' /mnt/krill-data/secrets/.env && \
                        rm -f '${remote_tmp_env}'"
            else
                if vm_ssh "sudo test -s /mnt/krill-data/secrets/.env" 2>/dev/null; then
                    warn "Local ${ENV_FILE} not found; keeping existing /mnt/krill-data/secrets/.env on persistent disk."
                else
                    die "Local secrets file '${local_env_path}' not found and no secrets exist on the persistent disk. Create .env (or set SECRET_MANAGER_SECRET)."
                fi
            fi
        fi
    fi
}
