#!/usr/bin/env bash
# scripts/vm/startup.sh — Idempotent GCE startup-script run as root on VM boot.
#
# Responsibilities:
#   1. Install Docker Engine + docker-compose-plugin if not already present.
#   2. Format (first time only) and mount the persistent data disk at /mnt/krill-data.
#   3. Ensure persistent directory structure for Krill data, workspaces, CLI auth, and secrets.
#   4. Configure Docker auth for Artifact Registry using the VM service account.
#   5. Optionally pull secrets from GCP Secret Manager if configured in instance metadata.
#   6. Start Krill automatically on reboots if /opt/krill/docker-compose.yml already exists.

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export PATH="/snap/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH}"

META_BASE="http://metadata.google.internal/computeMetadata/v1/instance/attributes"
get_meta() {
    curl -fsS -H "Metadata-Flavor: Google" "${META_BASE}/$1" 2>/dev/null || true
}

AR_HOST="$(get_meta krill-ar-host)"
DATA_DEVICE_NAME="$(get_meta krill-data-device)"
DATA_DEVICE_NAME="${DATA_DEVICE_NAME:-krill-data}"
SECRET_NAME="$(get_meta krill-secret-manager-secret)"
GCP_PROJECT="$(curl -fsS -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/project/project-id" 2>/dev/null || true)"

MOUNT_POINT="/mnt/krill-data"
DISK_DEV="/dev/disk/by-id/google-${DATA_DEVICE_NAME}"

# ── 1. Install Docker Engine + Compose plugin ─────────────────────────────────
if ! command -v docker >/dev/null 2>&1; then
    apt-get update -y
    apt-get install -y --no-install-recommends ca-certificates curl gnupg lsb-release
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo \
        "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
        $(. /etc/os-release && echo "${VERSION_CODENAME}") stable" \
        > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y --no-install-recommends docker-ce docker-ce-cli containerd.io docker-compose-plugin
    systemctl enable --now docker
fi

# ── 2. Mount persistent data disk (format only if blank) ──────────────────────
for _ in $(seq 1 30); do
    [[ -b "${DISK_DEV}" ]] && break
    sleep 1
done

if [[ ! -b "${DISK_DEV}" ]]; then
    echo "ERROR: Persistent data disk device ${DISK_DEV} did not appear." >&2
    exit 1
fi

if ! blkid "${DISK_DEV}" >/dev/null 2>&1; then
    mkfs.ext4 -m 0 -E lazy_itable_init=0,lazy_journal_init=0,discard "${DISK_DEV}"
fi

mkdir -p "${MOUNT_POINT}"
if ! mountpoint -q "${MOUNT_POINT}"; then
    mount -o discard,defaults "${DISK_DEV}" "${MOUNT_POINT}"
fi

DISK_UUID="$(blkid -s UUID -o value "${DISK_DEV}")"
if [[ -n "${DISK_UUID}" ]] && ! grep -q "UUID=${DISK_UUID}" /etc/fstab; then
    echo "UUID=${DISK_UUID} ${MOUNT_POINT} ext4 discard,defaults,nofail 0 2" >> /etc/fstab
fi

# ── 3. Persistent directory layout ────────────────────────────────────────────
mkdir -p \
    "${MOUNT_POINT}/krill" \
    "${MOUNT_POINT}/workspaces" \
    "${MOUNT_POINT}/secrets" \
    "${MOUNT_POINT}/auth/codex" \
    "${MOUNT_POINT}/auth/gemini" \
    "${MOUNT_POINT}/auth/gh" \
    /opt/krill
chmod 0700 "${MOUNT_POINT}/secrets"

# ── 4. Artifact Registry Docker auth (via VM service account) ─────────────────
if [[ -n "${AR_HOST}" ]] && command -v gcloud >/dev/null 2>&1; then
    gcloud auth configure-docker "${AR_HOST}" --quiet || true
fi

# ── 5. Optional Secret Manager sync ───────────────────────────────────────────
if [[ -n "${SECRET_NAME}" && -n "${GCP_PROJECT}" ]] && command -v gcloud >/dev/null 2>&1; then
    (
        umask 077
        tmp_env="$(mktemp "${MOUNT_POINT}/secrets/.env.tmp.XXXXXX")"
        gcloud secrets versions access latest \
            --secret="${SECRET_NAME}" \
            --project="${GCP_PROJECT}" > "${tmp_env}"
        chmod 0600 "${tmp_env}"
        mv -f "${tmp_env}" "${MOUNT_POINT}/secrets/.env"
    )
fi

# ── 6. Auto-start Krill on reboot if compose config & secrets already exist ───
if [[ -f /opt/krill/docker-compose.yml && -f /opt/krill/.compose.env && -s "${MOUNT_POINT}/secrets/.env" ]]; then
    docker compose --env-file /opt/krill/.compose.env -f /opt/krill/docker-compose.yml up -d || true
fi

touch /var/run/krill-vm-ready
