#!/usr/bin/env bash
# scripts/vm/image.sh — Build and push Dockerfile.vm (linux/amd64) to Artifact Registry.
#
# Set BUILD_REMOTE=1 to build on GCP Cloud Build instead of local Docker.

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

resolve_project

log "Target image: ${IMAGE_URI}"
log "Build args:   INSTALL_CODEX=${INSTALL_CODEX} INSTALL_AGY=${INSTALL_AGY}"

if [[ "${BUILD_REMOTE}" == "1" ]]; then
    cb_cfg="$(mktemp)"
    trap 'rm -f "${cb_cfg}"' EXIT
    cat > "${cb_cfg}" <<EOF
steps:
  - name: gcr.io/cloud-builders/docker
    args:
      - build
      - --platform=linux/amd64
      - -f
      - Dockerfile.vm
      - --build-arg
      - INSTALL_CODEX=${INSTALL_CODEX}
      - --build-arg
      - INSTALL_AGY=${INSTALL_AGY}
      - -t
      - ${IMAGE_URI}
      - .
images:
  - ${IMAGE_URI}
EOF
    log "Submitting remote build via Cloud Build..."
    gcloud builds submit "${REPO_ROOT}" \
        --project="${GCP_PROJECT}" \
        --region="${VM_REGION}" \
        --config="${cb_cfg}"
else
    require_cmd docker
    log "Configuring Docker auth for ${AR_HOST}..."
    gcloud auth configure-docker "${AR_HOST}" --quiet

    log "Building linux/amd64 image locally from Dockerfile.vm..."
    docker build \
        --platform linux/amd64 \
        -f "${REPO_ROOT}/Dockerfile.vm" \
        --build-arg "INSTALL_CODEX=${INSTALL_CODEX}" \
        --build-arg "INSTALL_AGY=${INSTALL_AGY}" \
        -t "${IMAGE_URI}" \
        "${REPO_ROOT}"

    log "Pushing ${IMAGE_URI}..."
    docker push "${IMAGE_URI}"
fi

ok "Image pushed: ${IMAGE_URI}"
