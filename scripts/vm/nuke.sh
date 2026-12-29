#!/usr/bin/env bash
# scripts/vm/nuke.sh — Full destructive teardown of Krill Compute Engine resources.
#
# Deletes:
#   - Compute Engine VM (`VM_NAME`)
#   - Persistent data disk (`VM_DATA_DISK_NAME`) — PERMANENTLY deletes memory, sessions, workspaces, CLI auth
#   - IAP SSH firewall rule (`VM_FIREWALL_RULE`)
#
# Set NUKE_ALL=1 to ALSO delete the VM service account (`VM_SA_NAME`) and Artifact Registry repo (`AR_REPO`).
# Set FORCE=1    to skip the interactive confirmation prompt.

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

resolve_project

FORCE="${FORCE:-0}"
NUKE_ALL="${NUKE_ALL:-0}"

printf 'The following GCP resources in project "%s" will be PERMANENTLY DELETED:\n' "${GCP_PROJECT}"
printf '  - Compute Engine VM:   %s (%s)\n' "${VM_NAME}" "${VM_ZONE}"
printf '  - Persistent disk:     %s (%s) [ALL memory, sessions, workspaces, CLI auth]\n' "${VM_DATA_DISK_NAME}" "${VM_ZONE}"
printf '  - Firewall rules:      %s, %s\n' "${VM_FIREWALL_RULE}" "${VM_DENY_SSH_FIREWALL_RULE}"
if [[ "${NUKE_ALL}" == "1" ]]; then
    printf '  - Service account:     %s\n' "${SA_EMAIL}"
    printf '  - Artifact Registry:   %s (%s)\n' "${AR_REPO}" "${VM_REGION}"
fi
printf '\n'

if [[ "${FORCE}" != "1" ]]; then
    read -r -p "Type 'yes' to confirm permanent deletion: " reply
    if [[ "${reply}" != "yes" ]]; then
        die "Aborted."
    fi
fi

if vm_exists; then
    log "Deleting VM '${VM_NAME}'..."
    gcloud compute instances delete "${VM_NAME}" \
        --project="${GCP_PROJECT}" \
        --zone="${VM_ZONE}" \
        --quiet
else
    ok "VM '${VM_NAME}' not found (already deleted)."
fi

if disk_exists; then
    log "Deleting persistent disk '${VM_DATA_DISK_NAME}'..."
    gcloud compute disks delete "${VM_DATA_DISK_NAME}" \
        --project="${GCP_PROJECT}" \
        --zone="${VM_ZONE}" \
        --quiet
else
    ok "Persistent disk '${VM_DATA_DISK_NAME}' not found (already deleted)."
fi

for fw_rule in "${VM_FIREWALL_RULE}" "${VM_DENY_SSH_FIREWALL_RULE}"; do
    if gcloud compute firewall-rules describe "${fw_rule}" \
        --project="${GCP_PROJECT}" >/dev/null 2>&1; then
        log "Deleting firewall rule '${fw_rule}'..."
        gcloud compute firewall-rules delete "${fw_rule}" \
            --project="${GCP_PROJECT}" \
            --quiet
    else
        ok "Firewall rule '${fw_rule}' not found (already deleted)."
    fi
done

if [[ "${NUKE_ALL}" == "1" ]]; then
    if gcloud iam service-accounts describe "${SA_EMAIL}" \
        --project="${GCP_PROJECT}" >/dev/null 2>&1; then
        log "Deleting service account '${SA_EMAIL}'..."
        gcloud iam service-accounts delete "${SA_EMAIL}" \
            --project="${GCP_PROJECT}" \
            --quiet
    else
        ok "Service account '${SA_EMAIL}' not found (already deleted)."
    fi

    if gcloud artifacts repositories describe "${AR_REPO}" \
        --project="${GCP_PROJECT}" \
        --location="${VM_REGION}" >/dev/null 2>&1; then
        log "Deleting Artifact Registry repository '${AR_REPO}'..."
        gcloud artifacts repositories delete "${AR_REPO}" \
            --project="${GCP_PROJECT}" \
            --location="${VM_REGION}" \
            --quiet
    else
        ok "Artifact Registry repository '${AR_REPO}' not found (already deleted)."
    fi
fi

ok "Teardown complete."
