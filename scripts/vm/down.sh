#!/usr/bin/env bash
# scripts/vm/down.sh — Delete the Compute Engine VM while PRESERVING the persistent data disk.
#
# Compute billing stops immediately. Sessions, memory, cron jobs, workspaces,
# and CLI auth (Codex, agy, gh) stay intact on VM_DATA_DISK_NAME for the next `make vm-up`.

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

resolve_project

if ! vm_exists; then
    ok "VM '${VM_NAME}' (${VM_ZONE}) is already deleted."
else
    log "Deleting Compute Engine VM '${VM_NAME}' (${VM_ZONE})..."
    gcloud compute instances delete "${VM_NAME}" \
        --project="${GCP_PROJECT}" \
        --zone="${VM_ZONE}" \
        --quiet
    ok "VM '${VM_NAME}' deleted (compute cost is now \$0)."
fi

if disk_exists; then
    ok "Persistent disk '${VM_DATA_DISK_NAME}' was preserved (sessions, memory, workspaces, and CLI auth intact)."
    printf '  • Bring Krill back anytime: make vm-up\n'
    printf '  • Wipe disk too ($0 total): make vm-nuke\n'
fi
