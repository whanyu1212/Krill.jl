# Krill.jl Makefile — Local dev & GCP Compute Engine VM lifecycle
#
# Customize defaults by copying `.env.vm.example` -> `.env.vm` (gitignored),
# or override per command:
#   make vm-up VM_SPOT=1
#   make vm-up VM_MACHINE_TYPE=e2-standard-4
#   make vm-image BUILD_REMOTE=1

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

VM_SCRIPTS := scripts/vm

.PHONY: help \
	run test test-fast test-jet \
	vm-init vm-image vm-up vm-deploy vm-env \
	vm-status vm-logs vm-ssh vm-exec \
	vm-auth-codex vm-auth-agy vm-auth-gh \
	vm-stop vm-start vm-down vm-nuke

help: ## Show available local dev and Compute Engine VM targets
	@printf 'Krill.jl — Local Dev & Compute Engine VM Lifecycle\n\n'
	@printf 'Usage: make <target> [VAR=value ...]\n\n'
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'
	@printf '\nCommon overrides (or copy .env.vm.example -> .env.vm):\n'
	@printf '  GCP_PROJECT=<id>  VM_ZONE=asia-southeast1-c  VM_MACHINE_TYPE=e2-standard-2\n'
	@printf '  VM_SPOT=1         BUILD_REMOTE=1             SKIP_BUILD=1  FORCE=1  NUKE_ALL=1\n'

# ── Local development ─────────────────────────────────────────────────────────

run: ## Run Krill locally with krill.toml
	julia --project=. --threads=auto bin/krill.jl

test: ## Run full parallel test suite
	bash scripts/test.sh

test-fast: ## Run fast test suite (KRILL_FAST_TESTS=1)
	bash scripts/test_fast.sh

test-jet: ## Run JET static analysis
	bash scripts/test_jet.sh

# ── GCP Compute Engine VM provisioning & deploy ───────────────────────────────

vm-init: ## One-time GCP setup (APIs, Artifact Registry, VM service account, IAP SSH rule)
	bash $(VM_SCRIPTS)/init.sh

vm-image: ## Build & push Dockerfile.vm (linux/amd64; set BUILD_REMOTE=1 for Cloud Build)
	bash $(VM_SCRIPTS)/image.sh

vm-up: ## Spin up Compute Engine VM, attach/create persistent disk, and start Krill
	bash $(VM_SCRIPTS)/up.sh

vm-deploy: ## Rebuild image, sync .env, and roll-restart Krill on the running VM
	bash $(VM_SCRIPTS)/deploy.sh

vm-env: ## Re-upload local .env (or re-sync Secret Manager) and restart Krill
	SKIP_BUILD=1 bash $(VM_SCRIPTS)/deploy.sh

# ── Inspection & one-time CLI authentication (persisted on data disk) ─────────

vm-status: ## Show VM status, persistent disk info, and Krill container health
	@bash -euo pipefail -c ' \
		source "$(VM_SCRIPTS)/common.sh"; resolve_project; \
		gcloud compute instances describe "$$VM_NAME" --project="$$GCP_PROJECT" --zone="$$VM_ZONE" \
			--format="table(name,status,machineType.basename(),scheduling.provisioningModel,networkInterfaces[0].accessConfigs[0].natIP:label=EXTERNAL_IP)" 2>/dev/null || echo "VM $$VM_NAME: NOT FOUND"; \
		gcloud compute disks describe "$$VM_DATA_DISK_NAME" --project="$$GCP_PROJECT" --zone="$$VM_ZONE" \
			--format="table(name,sizeGb,type.basename(),status)" 2>/dev/null || echo "Disk $$VM_DATA_DISK_NAME: NOT FOUND"; \
		if vm_exists; then vm_ssh "sudo docker ps --filter name=krill --format \"table {{.Names}}\t{{.Status}}\t{{.Image}}\""; fi \
	'

vm-logs: ## Tail live Krill container logs over IAP SSH
	@bash -euo pipefail -c 'source "$(VM_SCRIPTS)/common.sh"; resolve_project; vm_ssh_tty "sudo docker logs -f --tail 100 krill"'

vm-ssh: ## Open an interactive shell on the Compute Engine VM host
	@bash -euo pipefail -c 'source "$(VM_SCRIPTS)/common.sh"; resolve_project; ssh_flags; gcloud compute ssh "$$VM_NAME" "$${SSH_COMMON_FLAGS[@]}"'

vm-exec: ## Open an interactive bash shell inside the running Krill container
	@bash -euo pipefail -c 'source "$(VM_SCRIPTS)/common.sh"; resolve_project; vm_ssh_tty "sudo docker exec -it krill bash"'

vm-auth-codex: ## One-time interactive Codex CLI login (persisted to /mnt/krill-data/auth/codex)
	@bash -euo pipefail -c 'source "$(VM_SCRIPTS)/common.sh"; resolve_project; vm_ssh_tty "sudo docker exec -it krill codex login"'

vm-auth-agy: ## One-time interactive Antigravity (agy) CLI login (persisted to /mnt/krill-data/auth/gemini)
	@bash -euo pipefail -c 'source "$(VM_SCRIPTS)/common.sh"; resolve_project; vm_ssh_tty "sudo docker exec -it krill agy"'

vm-auth-gh: ## One-time interactive GitHub CLI (gh) login (persisted to /mnt/krill-data/auth/gh)
	@bash -euo pipefail -c 'source "$(VM_SCRIPTS)/common.sh"; resolve_project; vm_ssh_tty "sudo docker exec -it krill gh auth login"'

# ── Pause & teardown ──────────────────────────────────────────────────────────

vm-stop: ## Stop (pause) the Compute Engine VM without deleting it
	@bash -euo pipefail -c 'source "$(VM_SCRIPTS)/common.sh"; resolve_project; gcloud compute instances stop "$$VM_NAME" --project="$$GCP_PROJECT" --zone="$$VM_ZONE"'

vm-start: ## Start a stopped Compute Engine VM (Krill auto-starts via Docker)
	@bash -euo pipefail -c 'source "$(VM_SCRIPTS)/common.sh"; resolve_project; gcloud compute instances start "$$VM_NAME" --project="$$GCP_PROJECT" --zone="$$VM_ZONE"'

vm-down: ## Delete VM (compute cost = $0), PRESERVING persistent data disk & CLI auth
	bash $(VM_SCRIPTS)/down.sh

vm-nuke: ## Permanently delete VM + persistent disk + firewall (NUKE_ALL=1 for SA & AR too)
	bash $(VM_SCRIPTS)/nuke.sh
