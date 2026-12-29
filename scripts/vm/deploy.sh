#!/usr/bin/env bash
# scripts/vm/deploy.sh — Rebuild/push image and roll-restart Krill on the running VM.
#
# Set SKIP_BUILD=1 to pull and restart using the already-pushed image tag.
# Set SKIP_ENV=1   to skip re-uploading the local .env file.

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

resolve_project

SKIP_BUILD="${SKIP_BUILD:-0}"
SKIP_ENV="${SKIP_ENV:-0}"

if ! vm_exists; then
    die "VM '${VM_NAME}' does not exist in ${VM_ZONE}. Run 'make vm-up' first."
fi

if [[ "${SKIP_BUILD}" != "1" ]]; then
    "${SCRIPT_DIR}/image.sh"
fi

upload_env_flag=1
[[ "${SKIP_ENV}" == "1" ]] && upload_env_flag=0
upload_compose_and_env "${upload_env_flag}"

log "Pulling ${IMAGE_URI} and restarting Krill on '${VM_NAME}'..."
vm_ssh "sudo env \"PATH=/snap/bin:\$PATH\" gcloud auth configure-docker '${AR_HOST}' --quiet >/dev/null 2>&1 || true; \
        sudo docker compose --env-file /opt/krill/.compose.env -f /opt/krill/docker-compose.yml pull && \
        sudo docker compose --env-file /opt/krill/.compose.env -f /opt/krill/docker-compose.yml up -d --remove-orphans && \
        sudo docker image prune -f >/dev/null"

ok "Deployed ${IMAGE_URI} to '${VM_NAME}'."
