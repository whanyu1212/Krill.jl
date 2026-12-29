# Deployment

Krill is a long-running polling bot with background tasks (cron, subagents, in-memory session state) and optional VM-local coding-agent handoffs (`codex`, `agy`). The recommended production setup is **GCP Compute Engine** with Docker and a separate **Persistent Disk** — a dedicated VM avoids serverless constraints (no scale-to-zero, no CPU throttling, persistent local filesystem) while remaining one command to spin up and one command to tear down.

## Platform Comparison

| Platform | Est. Monthly Cost | Always-on | Local Filesystem | Notes |
|---|---|---|---|---|
| **GCP Compute Engine `e2-standard-2` (On-Demand)** | ~$49/month (+ ~$4/mo 40 GB disk) | ✅ | ✅ | **Recommended default** (2 vCPU, 8 GB RAM). Plenty of headroom for Julia JIT + `codex` / `agy` + repo test suites. |
| **GCP Compute Engine `e2-standard-2` (Spot)** | ~$15/month (+ ~$4/mo 40 GB disk) | ✅* | ✅ | Opt in with `VM_SPOT=1`. ~70% cheaper; persistent disk + Docker `restart: unless-stopped` recover cleanly on restart. |
| **GCP Compute Engine `e2-medium`** | ~$24/month | ✅ | ✅ | 2 shared vCPU, 4 GB RAM. Suitable for lightweight chat only (heavy coding/test runs can OOM). |
| **GCP Cloud Run (`min-instances=1`)** | ~$42–52/month | ✅ | ❌ | Not recommended. Scale-to-zero + CPU throttling + stateless disk fight long-running polling bots. |
| **Mac Mini (M4, base)** | ~$0/month (after hardware) | ✅ | ✅ | ~7W idle. Great for self-hosted personal use with zero recurring cloud bills. |
| **Hetzner VPS (CX22)** | ~€4/month | ✅ | ✅ | Strong value in EU if EU latency is acceptable. |

## Persistent Storage & Auth-Once Layout

Session data, memory, cron state, and tool profiles are written to `data_dir` (configured via `KRILL_DATA_DIR` in `krill.toml`, defaulting to `~/.krill`).

For Compute Engine deployments managed by `Makefile` + `docker-compose.vm.yml`, **compute is disposable** while **all state and CLI credentials live on a separate GCP Persistent Disk** (`krill-data`, mounted at `/mnt/krill-data`):

| Persistent Disk Path | Container Mount | What Lives Here |
|---|---|---|
| `/mnt/krill-data/krill` | `/data/krill` (`KRILL_DATA_DIR`) | Sessions, memory, cron jobs, persisted tool profiles, logs |
| `/mnt/krill-data/workspaces` | `/workspaces` | Cloned git repositories that `codex` / `agy` work on |
| `/mnt/krill-data/auth/codex` | `/root/.codex` | OpenAI Codex CLI login & thread state |
| `/mnt/krill-data/auth/gemini` | `/root/.gemini` | Antigravity (`agy`) CLI headless OAuth credentials & config |
| `/mnt/krill-data/auth/gh` | `/root/.config/gh` | GitHub CLI (`gh`) authentication |
| `/mnt/krill-data/secrets/.env` | `env_file` (`0600`) | API tokens (`TELEGRAM_BOT_TOKEN`, `OPENAI_API_KEY`, etc.) |

Because the persistent disk has `auto-delete=no`, tearing down the VM with `make vm-down` stops compute billing immediately while keeping every session, memory file, repo, and CLI login intact for the next `make vm-up`.

## Local

Running locally is the simplest option for development:

```bash
make run
# or directly:
julia --project=. --threads=auto bin/krill.jl
```

## GCP Compute Engine (Recommended — `Makefile` Lifecycle)

The repository ships a complete, idempotent `gcloud`-backed workflow (`Makefile`, `Dockerfile.vm`, `docker-compose.vm.yml`, and `scripts/vm/*.sh`).

### Recommended VM Spec (Defaults)

| Setting | Default (`Makefile` / `.env.vm`) | Notes |
|---|---|---|
| `VM_MACHINE_TYPE` | `e2-standard-2` (2 vCPU, 8 GB RAM) | Override with `e2-standard-4` (16 GB) for parallel coding jobs or `e2-medium` (4 GB) for chat-only |
| `VM_SPOT` | `0` (On-Demand) | Pass `VM_SPOT=1` to use Spot pricing (~70% lower compute cost) |
| `VM_REGION` / `VM_ZONE` | `asia-southeast1` / `asia-southeast1-c` | Change in `.env.vm` to your nearest GCP region |
| `VM_BOOT_DISK_GB` | `30` (`pd-balanced`, auto-deleted) | Ubuntu 24.04 LTS + Docker image layers |
| `VM_DATA_DISK_GB` | `40` (`pd-balanced`, **preserved** on `vm-down`) | Separate persistent disk mounted at `/mnt/krill-data` |
| Networking | No public inbound ports (`USE_IAP=1`) | Telegram/Discord use outbound connections; SSH tunnels through Identity-Aware Proxy (IAP) |
| Service Account | `krill-vm-sa` | Least privilege: `roles/artifactregistry.reader` (+ `roles/secretmanager.secretAccessor` if using Secret Manager) |

### 1. Prerequisites & Optional Configuration

Make sure `gcloud` is authenticated and pointing at your GCP project:

```bash
gcloud auth login
gcloud config set project YOUR_GCP_PROJECT_ID
```

Copy `.env.vm.example` to `.env.vm` (gitignored) if you want to customize region, machine size, or Spot defaults:

```bash
cp .env.vm.example .env.vm
```

Ensure you have a local `.env` with your bot and provider secrets (`TELEGRAM_BOT_TOKEN`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, `GH_PAT`, etc.). By default, `make vm-up` and `make vm-deploy` upload `.env` securely over IAP SSH (`chmod 0600`) onto the persistent disk (`/mnt/krill-data/secrets/.env`). If you prefer GCP Secret Manager, set `SECRET_MANAGER_SECRET=your-secret-name` in `.env.vm`.

### 2. One-Time GCP Initialization

Enables required APIs, creates the Artifact Registry repository, provisions `krill-vm-sa`, and enforces IAP-only SSH on the `krill-vm` tag (`krill-allow-iap-ssh` at priority 1000 + `krill-deny-public-ssh` at priority 1010 to override GCP's `default-allow-ssh`):

```bash
make vm-init
```

### 3. Build & Push the VM Image

Builds `Dockerfile.vm` (`linux/amd64`) containing Julia 1.12.4, precompiled Krill, Node 22, `git`, `gh`, `ripgrep`, `jq`, Python 3, OpenAI `codex`, and Antigravity `agy`:

```bash
make vm-image

# On Apple Silicon (or without local Docker), build remotely via Cloud Build:
make vm-image BUILD_REMOTE=1
```

You can opt out of either CLI agent at build time with `INSTALL_CODEX=false` or `INSTALL_AGY=false`.

### 4. Spin Up the VM & Start Krill

```bash
# On-demand e2-standard-2 (default):
make vm-up

# Or Spot VM / larger instance:
make vm-up VM_SPOT=1
make vm-up VM_MACHINE_TYPE=e2-standard-4
```

`make vm-up` creates (or reuses) the persistent data disk, boots Ubuntu 24.04 LTS with an idempotent startup script (Docker Engine + disk mount + Artifact Registry auth), uploads `docker-compose.vm.yml` and `.env`, pulls the image, and starts the container with a built-in Docker health check on internal port `8080`.

### 5. Authenticate CLI Coding Agents (Once)

Authenticate `codex`, `agy`, and `gh` inside the running container. Their credentials are written to `/mnt/krill-data/auth/` on the persistent disk, so they survive container updates and `make vm-down` / `make vm-up` cycles:

```bash
make vm-auth-codex   # OpenAI Codex CLI login
make vm-auth-agy     # Google Antigravity CLI login (prints OAuth URL over SSH)
make vm-auth-gh      # GitHub CLI login
```

### 6. Day-to-Day Operations

```bash
make vm-status       # VM state, persistent disk info, and container health
make vm-logs         # Tail live Krill logs over IAP SSH
make vm-deploy       # Rebuild image, push, sync .env, and roll-restart Krill
make vm-env          # Re-upload .env and restart without rebuilding the image
make vm-ssh          # Shell into the Compute Engine VM host
make vm-exec         # Bash shell inside the running Krill container
make vm-stop         # Pause VM without deleting it
make vm-start        # Resume a stopped VM (Krill auto-starts on boot)
```

### 7. Teardown (`vm-down` vs. `vm-nuke`)

- **Pause billing, keep all memory & CLI auth (`make vm-down`)**:

  ```bash
  make vm-down
  ```

  Deletes the Compute Engine VM (compute cost drops to $0 immediately) while **preserving** the `krill-data` persistent disk (sessions, memory, cron jobs, workspaces, and `codex`/`agy`/`gh` logins). Running `make vm-up` later reattaches the same disk and resumes right where you left off.

- **Full destructive wipe (`make vm-nuke`)**:

  ```bash
  make vm-nuke            # Deletes VM + persistent data disk + IAP firewall rule (prompts for 'yes')
  make vm-nuke NUKE_ALL=1 # Also deletes krill-vm-sa and the Artifact Registry repository
  ```

## GitHub Actions CD

Manual deployment from GitHub Actions is also configured in `.github/workflows/deploy.yml` (**Actions → Deploy to Compute Engine → Run workflow**).

## Cloud Run (Not Recommended)

Cloud Run is designed for stateless HTTP request handlers — not long-running polling bots. Krill can run on it but fights the model at every level:

- **Scale-to-zero** kills the polling loop and background tasks
- **CPU throttling** between requests stalls the poll loop
- **No local filesystem** — sessions and memory need external storage (GCS FUSE)
- **Julia cold starts** take 60–100s, hitting Cloud Run's default startup timeouts
- **No interactive auth** for CLI coding agents (`codex`, `agy`)

If you still want to use Cloud Run, the legacy `cloudrun.yaml`, `Dockerfile`, and `scripts/deploy.sh` remain preserved in the repository.
