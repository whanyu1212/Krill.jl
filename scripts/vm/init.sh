#!/usr/bin/env bash
# scripts/vm/init.sh — One-time idempotent GCP setup for Compute Engine deployment.
#
# Enables required APIs, creates the Artifact Registry repo, provisions the
# least-privilege VM service account, and adds an IAP-only SSH firewall rule.

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

resolve_project

log "Initializing GCP project '${GCP_PROJECT}' (region=${VM_REGION}, zone=${VM_ZONE})..."

APIS=(
    compute.googleapis.com
    artifactregistry.googleapis.com
    iap.googleapis.com
)
if [[ -n "${SECRET_MANAGER_SECRET}" ]]; then
    APIS+=(secretmanager.googleapis.com)
fi
if [[ "${BUILD_REMOTE}" == "1" ]]; then
    APIS+=(cloudbuild.googleapis.com)
fi

log "Enabling GCP APIs: ${APIS[*]}"
gcloud services enable "${APIS[@]}" --project="${GCP_PROJECT}"

log "Ensuring Artifact Registry repository '${AR_REPO}' in ${VM_REGION}..."
if ! gcloud artifacts repositories describe "${AR_REPO}" \
    --project="${GCP_PROJECT}" \
    --location="${VM_REGION}" >/dev/null 2>&1; then
    gcloud artifacts repositories create "${AR_REPO}" \
        --project="${GCP_PROJECT}" \
        --repository-format=docker \
        --location="${VM_REGION}" \
        --description="Krill.jl container images" \
        --labels="${RESOURCE_LABELS}"
else
    ok "Artifact Registry repository '${AR_REPO}' already exists."
fi

log "Ensuring VM service account '${SA_EMAIL}'..."
if ! gcloud iam service-accounts describe "${SA_EMAIL}" \
    --project="${GCP_PROJECT}" >/dev/null 2>&1; then
    gcloud iam service-accounts create "${VM_SA_NAME}" \
        --project="${GCP_PROJECT}" \
        --display-name="Krill Compute Engine VM Service Account"
else
    ok "Service account '${SA_EMAIL}' already exists."
fi

log "Granting Artifact Registry Reader to '${SA_EMAIL}'..."
gcloud projects add-iam-policy-binding "${GCP_PROJECT}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="roles/artifactregistry.reader" \
    --condition=None >/dev/null

if [[ -n "${SECRET_MANAGER_SECRET}" ]]; then
    log "Granting Secret Manager Secret Accessor to '${SA_EMAIL}'..."
    gcloud projects add-iam-policy-binding "${GCP_PROJECT}" \
        --member="serviceAccount:${SA_EMAIL}" \
        --role="roles/secretmanager.secretAccessor" \
        --condition=None >/dev/null
fi

if [[ "${USE_IAP}" == "1" ]]; then
    log "Ensuring IAP SSH allow rule '${VM_FIREWALL_RULE}' (priority 1000)..."
    if ! gcloud compute firewall-rules describe "${VM_FIREWALL_RULE}" \
        --project="${GCP_PROJECT}" >/dev/null 2>&1; then
        gcloud compute firewall-rules create "${VM_FIREWALL_RULE}" \
            --project="${GCP_PROJECT}" \
            --priority=1000 \
            --direction=INGRESS \
            --action=ALLOW \
            --rules=tcp:22 \
            --source-ranges=35.235.240.0/20 \
            --target-tags="${VM_NETWORK_TAG}" \
            --description="Allow SSH to Krill VM exclusively through Google Identity-Aware Proxy"
    else
        ok "Firewall rule '${VM_FIREWALL_RULE}' already exists."
    fi

    log "Ensuring public SSH deny rule '${VM_DENY_SSH_FIREWALL_RULE}' (priority 1010, overrides default-allow-ssh)..."
    if ! gcloud compute firewall-rules describe "${VM_DENY_SSH_FIREWALL_RULE}" \
        --project="${GCP_PROJECT}" >/dev/null 2>&1; then
        gcloud compute firewall-rules create "${VM_DENY_SSH_FIREWALL_RULE}" \
            --project="${GCP_PROJECT}" \
            --priority=1010 \
            --direction=INGRESS \
            --action=DENY \
            --rules=tcp:22 \
            --source-ranges=0.0.0.0/0 \
            --target-tags="${VM_NETWORK_TAG}" \
            --description="Block direct public SSH to Krill VM so port 22 is reachable only via IAP"
    else
        ok "Firewall rule '${VM_DENY_SSH_FIREWALL_RULE}' already exists."
    fi
else
    warn "USE_IAP=0: skipping IAP-only SSH firewall rules (direct public SSH allowed if default-allow-ssh is enabled)."
fi

if command -v docker >/dev/null 2>&1; then
    log "Configuring local Docker authentication for ${AR_HOST}..."
    gcloud auth configure-docker "${AR_HOST}" --quiet
fi

ok "GCP initialization complete."
printf '\nNext steps:\n'
printf '  1. Build and push the VM image:  make vm-image\n'
printf '  2. Spin up the VM and start bot: make vm-up\n'
