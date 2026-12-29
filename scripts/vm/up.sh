#!/usr/bin/env bash
# scripts/vm/up.sh — Provision the Compute Engine VM + persistent disk and start Krill.
#
# Idempotent:
#   - Reuses existing persistent data disk (`VM_DATA_DISK_NAME`) if present (preserving memory & CLI auth).
#   - Reuses existing VM if already created (starts it if STOPPED), or creates a new one.
#   - Waits for startup provisioning, uploads compose + secrets, pulls image, and starts Krill.

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

resolve_project

# ── 1. Ensure persistent data disk exists ─────────────────────────────────────
if disk_exists; then
    ok "Reusing existing persistent data disk '${VM_DATA_DISK_NAME}' (${VM_ZONE})."
else
    log "Creating persistent data disk '${VM_DATA_DISK_NAME}' (${VM_DATA_DISK_GB}GB ${VM_DATA_DISK_TYPE})..."
    gcloud compute disks create "${VM_DATA_DISK_NAME}" \
        --project="${GCP_PROJECT}" \
        --zone="${VM_ZONE}" \
        --size="${VM_DATA_DISK_GB}GB" \
        --type="${VM_DATA_DISK_TYPE}" \
        --labels="${RESOURCE_LABELS}"
fi

# ── 2. Ensure Compute Engine VM exists and is running ─────────────────────────
if vm_exists; then
    status="$(gcloud compute instances describe "${VM_NAME}" \
        --project="${GCP_PROJECT}" \
        --zone="${VM_ZONE}" \
        --format="value(status)")"
    if [[ "${status}" == "TERMINATED" || "${status}" == "STOPPED" ]]; then
        log "VM '${VM_NAME}' is ${status}; starting..."
        gcloud compute instances start "${VM_NAME}" \
            --project="${GCP_PROJECT}" \
            --zone="${VM_ZONE}"
    else
        ok "VM '${VM_NAME}' already exists (status=${status})."
    fi
else
    pricing_label="on-demand"
    SPOT_FLAGS=()
    if [[ "${VM_SPOT}" == "1" ]]; then
        pricing_label="spot"
        SPOT_FLAGS=(
            --provisioning-model=SPOT
            --instance-termination-action=STOP
        )
    fi

    log "Creating Compute Engine VM '${VM_NAME}' (${VM_MACHINE_TYPE}, ${pricing_label}, zone=${VM_ZONE})..."

    METADATA_VALS="krill-ar-host=${AR_HOST},krill-data-device=${VM_DATA_DEVICE_NAME}"
    if [[ -n "${SECRET_MANAGER_SECRET}" ]]; then
        METADATA_VALS+=",krill-secret-manager-secret=${SECRET_MANAGER_SECRET}"
    fi

    gcloud compute instances create "${VM_NAME}" \
        --project="${GCP_PROJECT}" \
        --zone="${VM_ZONE}" \
        --machine-type="${VM_MACHINE_TYPE}" \
        --image-family=ubuntu-2404-lts-amd64 \
        --image-project=ubuntu-os-cloud \
        --boot-disk-size="${VM_BOOT_DISK_GB}GB" \
        --boot-disk-type="${VM_BOOT_DISK_TYPE}" \
        --boot-disk-auto-delete \
        --disk="name=${VM_DATA_DISK_NAME},device-name=${VM_DATA_DEVICE_NAME},mode=rw,boot=no,auto-delete=no" \
        --service-account="${SA_EMAIL}" \
        --scopes=cloud-platform \
        --tags="${VM_NETWORK_TAG}" \
        --labels="${RESOURCE_LABELS}" \
        --metadata="${METADATA_VALS}" \
        --metadata-from-file="startup-script=${SCRIPT_DIR}/startup.sh" \
        "${SPOT_FLAGS[@]}"
fi

# ── 3. Wait for SSH + startup-script completion ───────────────────────────────
log "Waiting for VM SSH and startup provisioning (Docker + persistent disk mount)..."
ready=0
for i in $(seq 1 40); do
    if vm_ssh "test -f /var/run/krill-vm-ready" >/dev/null 2>&1; then
        ready=1
        break
    fi
    printf '  ...waiting (%d/40)\n' "${i}"
    sleep 5
done

if [[ "${ready}" != "1" ]]; then
    die "Timed out waiting for VM startup-script. Check logs with: make vm-ssh and run 'sudo journalctl -u google-startup-scripts -n 50'."
fi
ok "VM is provisioned and /mnt/krill-data is mounted."

# ── 4. Upload compose manifest & secrets, then start Krill ────────────────────
upload_compose_and_env 1

log "Pulling ${IMAGE_URI} and starting Krill container..."
vm_ssh "sudo env \"PATH=/snap/bin:\$PATH\" gcloud auth configure-docker '${AR_HOST}' --quiet >/dev/null 2>&1 || true; \
        sudo docker compose --env-file /opt/krill/.compose.env -f /opt/krill/docker-compose.yml pull && \
        sudo docker compose --env-file /opt/krill/.compose.env -f /opt/krill/docker-compose.yml up -d"

ok "Krill is running on '${VM_NAME}' (${VM_MACHINE_TYPE}, ${VM_ZONE})."
printf '\nNext steps:\n'
printf '  • Stream logs:             make vm-logs\n'
printf '  • One-time Codex login:    make vm-auth-codex\n'
printf '  • One-time agy CLI login:  make vm-auth-agy\n'
printf '  • One-time GitHub login:   make vm-auth-gh\n'
printf '  • Tear down VM (keep disk): make vm-down\n'
