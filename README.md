# ubuntu-agent-sandbox

A declarative, single-command **Incus Profile YAML + `Makefile`** workflow to spin up a hardened, kernel-isolated Ubuntu 26.04 VM on any Ubuntu host—keeping AI coding agents (Antigravity, Claude Code, Gemini CLI) isolated from host files, SSH keys, browser sessions, and local services while preserving a seamless **VS Code Remote - SSH** developer experience.

## Overview

`ubuntu-agent-sandbox` stays zero-dependency beyond native Ubuntu and Incus tooling. Every sandbox VM boots from `images:ubuntu/26.04/cloud` with a single explicitly mounted project workspace and baked-in global agent guardrails.

### Non-Goals
- No OpenTofu/Terraform state files to sync across machines.
- No host-side GUI forwarding (X11/Wayland) inside the VM—all interaction happens over SSH or VS Code **Remote - SSH**.
- No shared host `/home` directory or Docker socket (`/var/run/docker.sock`) pass-through.

### Security & Isolation Boundaries

| Boundary | Enforcement Mechanism | Result |
| :--- | :--- | :--- |
| **Kernel & Process** | Incus `--vm` (QEMU/KVM) | Full kernel separation from the Ubuntu host; safe to run nested Docker/systemd inside the guest. |
| **Filesystem** | Explicit Incus `disk` device mount | Only `WORKSPACE_PATH` is mounted at `/home/agent/workspace`. Host `~/.ssh`, `~/.config`, and browser profiles remain invisible. |
| **Network** | Dedicated Incus bridge (`incusbr0`) + optional egress ACLs | Guest cannot reach host `localhost` services directly unless explicitly forwarded. |
| **Privilege** | Dedicated `agent` user inside VM; unprivileged host access | Even `sudo` inside the VM is confined to the guest kernel and cannot escalate to the host. |
| **Agent Guardrails** | Embedded `cloud-init` `write_files` (`encoding: b64`, `defer: true`) | Baseline `GEMINI.md` and `CLAUDE.md` rules are baked into every freshly created VM automatically. |

### Repository Structure

```text
ubuntu-agent-sandbox/
├── Makefile                  # Single-entry CLI (bootstrap, render, up, ssh-config, shell, stop, start, verify, destroy)
├── profile.yaml.tpl          # Incus VM profile template (CPU, RAM, root disk, workspace mount, cloud-init)
├── preseed.yaml              # Minimal `incus admin init --preseed` config (dir pool + incusbr0)
├── cloud-init/
│   └── user-data.yaml        # UID/GID alignment, packages, agent user, SSH key, deferred b64 rules
├── rules/
│   ├── GEMINI.md             # Global agent guardrails -> /home/agent/.gemini/GEMINI.md
│   └── CLAUDE.md             # Global agent guardrails -> /home/agent/.claude/CLAUDE.md
├── .env.example              # Local overrides template (VM name, workspace path, CPU/RAM/disk, pubkey)
└── README.md                 # Setup, testing, VS Code Remote - SSH, and hardening guide
```

## Architecture & Tech Stack

```mermaid
flowchart LR
    subgraph Host["Ubuntu Host (KVM)"]
        ENV[".env + rules/*.md"] --> MAKE["Makefile (make up)"]
        MAKE --> PROF["Incus Profile (agent-sandbox)"]
        WS["WORKSPACE_PATH"] -- "virtiofs disk device (only mount)" --> VM_WS
        SSH_CFG["~/.ssh/config.d/agent-sandbox"] -- "SSH / VS Code Remote-SSH" --> VM_SSH
        SECRETS["~/.ssh, ~/.config, /var/run/docker.sock, localhost"] -. "Isolated" .-x VM
    end

    subgraph VM["Incus QEMU/KVM VM (images:ubuntu/26.04/cloud)"]
        VM_SSH["sshd (agent @ host UID:GID)"]
        VM_WS["/home/agent/workspace"]
        VM_RULES["~/.gemini/GEMINI.md & ~/.claude/CLAUDE.md"]
    end
```

### Key Technologies & Design Choices
- **Incus `--vm` (QEMU/KVM)** with a `dir` storage pool and `incusbr0` NAT bridge (zero extra host dependencies).
- **Host UID/GID alignment in `cloud-init`:** `bootcmd` clears any pre-baked image user/group colliding with the host UID/GID (such as `ubuntu` at `1000:1000`) before creating `agent` with an integer `uid`, avoiding `virtiofs` permission mismatches.
- **Deferred base64 rule injection:** `rules/GEMINI.md` and `rules/CLAUDE.md` are base64-encoded during `make render` and written with `defer: true` so YAML indentation and escaping stay robust and `users:` runs before `write_files`.
- **Non-recursive `/home/agent` ownership:** `runcmd` restores `/etc/skel` files if `incus-agent` pre-created `/home/agent` while mounting the workspace early in boot, then runs non-recursive `chown` on `/home/agent` so it never traverses the mounted host workspace.
- **Rebuild-safe SSH config:** `make ssh-config` writes `~/.ssh/config.d/<VM_NAME>` with `ForwardAgent no`, `IdentitiesOnly yes`, and an isolated `UserKnownHostsFile ~/.ssh/known_hosts_<VM_NAME>` (reset on rebuild/destroy) so recreating a VM never triggers host-key mismatch errors.

## Prerequisites

- **Ubuntu host** (24.04 LTS / 26.04 LTS or newer) with hardware virtualization (`/dev/kvm`) and `sudo` access.
- **SSH keypair** on the host (for example `~/.ssh/id_ed25519` and `~/.ssh/id_ed25519.pub`):
  ```bash
  ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519
  ```
- **Optional:** [Visual Studio Code](https://code.visualstudio.com/) with the **Remote - SSH** (`ms-vscode-remote.remote-ssh`) extension.

`make bootstrap` automatically installs the required host packages (`incus`, `jq`, `python3`, `python3-yaml`, `acl`, and `openssh-client`).

## Local Development

### Portability Workflow (New Machine Setup)

1. Clone the repository:
   ```bash
   git clone https://github.com/Thorup/ubuntu-agent-sandbox.git
   cd ubuntu-agent-sandbox
   ```
2. Create your local override file and set `WORKSPACE_PATH` (and `SSH_PUBKEY_PATH` if different from `~/.ssh/id_ed25519.pub`):
   ```bash
   cp .env.example .env
   ```
   *(Do not set `WORKSPACE_PATH` to `/` or `$HOME`; `make render` explicitly rejects both.)*
3. Bootstrap the Ubuntu host once:
   ```bash
   make bootstrap
   ```
4. Launch the VM and generate the SSH config entry:
   ```bash
   make up && make ssh-config
   ```
5. Connect via terminal or **VS Code Remote - SSH**:
   - Terminal:
     ```bash
     make shell
     ```
   - VS Code:
     1. Open the Command Palette (`Ctrl+Shift+P`).
     2. Run **`Remote-SSH: Connect to Host...`**.
     3. Select **`agent-sandbox`** (or your custom `VM_NAME` from `.env`).
     4. Open folder **`/home/agent/workspace`**.

### `Makefile` Command Reference

| Target | Action |
| :--- | :--- |
| `make help` | Show available commands and descriptions. |
| `make bootstrap` | Verify `/dev/kvm`, install host packages, enable `incus.socket`, add user to `incus-admin`, apply `preseed.yaml` idempotently, grant same-session socket ACL, and configure UFW/`DOCKER-USER` bridge rules. |
| `make render` | Validate `.env`, reject `/` and `$HOME` mounts, base64-encode `rules/*.md`, and render/validate `.build/user-data.yaml` and `.build/profile.yaml`. |
| `make up` | Create/update the Incus profile, launch `images:ubuntu/26.04/cloud` as `--vm` (or start if stopped), wait for `incus-agent`, and wait for `cloud-init status --wait`. |
| `make ssh-config` | Extract VM global IPv4 via JSON, reset `~/.ssh/known_hosts_<VM_NAME>`, write `~/.ssh/config.d/<VM_NAME>`, and ensure `Include config.d/*` appears before any `Host`/`Match` block in `~/.ssh/config`. |
| `make shell` | Open an interactive SSH session as `agent` inside the VM. |
| `make stop` | Stop the VM without losing installed guest toolchains. |
| `make start` | Start a stopped VM and wait for `incus-agent`. |
| `make verify` | Run readiness, UID/GID, bidirectional `virtiofs` mount, isolation, SSH, and rule-file SHA-256 checks. |
| `make destroy` | Delete the VM, Incus profile, `.build/`, `~/.ssh/config.d/<VM_NAME>`, and `~/.ssh/known_hosts_<VM_NAME>` (leaves host `WORKSPACE_PATH` untouched). |

## Testing

1. **Static template rendering & Makefile dry-run checks** (no VM required):
   ```bash
   for target in bootstrap render up ssh-config shell stop start verify destroy; do
     make -n "$target" | bash -n
   done
   SCRATCH_WS="$(mktemp -d)"
   ALLOW_NO_DOTENV=1 WORKSPACE_PATH="$SCRATCH_WS" SSH_PUBKEY_PATH=~/.ssh/id_ed25519.pub make render
   rm -rf "$SCRATCH_WS" .build
   ```
2. **Live VM isolation & readiness checks:**
   ```bash
   make verify
   ```
   `make verify` asserts:
   1. Instance type is `virtual-machine` and status is `Running`.
   2. `cloud-init status` reports `done`.
   3. Guest `agent` UID:GID matches the host user UID:GID.
   4. `/home/agent/workspace` is mounted and bidirectionally writable by `agent` (probe file created and removed).
   5. Host SSH private keys (`id_ed25519`, `id_rsa`, `id_ecdsa`) and `/var/run/docker.sock` are absent inside the guest.
   6. `/home/agent/.gemini/GEMINI.md` and `/home/agent/.claude/CLAUDE.md` exist, are owned by `agent:agent`, and match `rules/GEMINI.md` and `rules/CLAUDE.md` by SHA-256.
   7. `ssh -o BatchMode=yes <VM_NAME> id -un` returns `agent` (when `~/.ssh/config.d/<VM_NAME>` is present).

## Infrastructure & Deployment

### Host Initialization (`preseed.yaml`)
`make bootstrap` applies `preseed.yaml` only when the `default` `dir` storage pool or `incusbr0` bridge does not yet exist, making repeated runs safe. It also grants a same-session POSIX ACL (`setfacl -m u:$USER:rw /var/lib/incus/unix.socket`) so `make up` works immediately without logging out after adding your user to `incus-admin` (run `newgrp incus-admin` or re-login for persistent group membership).

### UFW & Docker Firewall Coexistence
- **UFW:** When active, `make bootstrap` adds narrow rules allowing only DNS (`53`), DHCPv4 (`67/udp`), DHCPv6 (`547/udp`), and NAT routed forwarding on `incusbr0`, keeping other host listening ports closed to the guest.
- **Docker:** When the `DOCKER-USER` `iptables` chain exists, `make bootstrap` ensures outbound traffic from `incusbr0` and `RELATED,ESTABLISHED` return traffic are accepted so guest `cloud-init` package installation and internet access work alongside Docker.

### Optional Egress Hardening (Block RFC1918 / Private LAN)
By default, `incusbr0` provides standard outbound NAT internet access while isolating host `localhost`. To additionally prevent the sandbox VM from reaching private LAN devices (RFC1918 subnets) while preserving DNS/DHCP to `incusbr0` and public internet egress:

```bash
GATEWAY_IP="$(incus network get incusbr0 ipv4.address | cut -d/ -f1)"
incus network acl create agent-egress
incus network acl rule add agent-egress egress action=allow destination="${GATEWAY_IP}/32" protocol=udp destination_port=53,67 description="Allow DNS and DHCPv4 to incusbr0"
incus network acl rule add agent-egress egress action=allow destination="${GATEWAY_IP}/32" protocol=tcp destination_port=53 description="Allow DNS TCP to incusbr0"
incus network acl rule add agent-egress egress action=reject destination=10.0.0.0/8 description="Block RFC1918 10/8"
incus network acl rule add agent-egress egress action=reject destination=172.16.0.0/12 description="Block RFC1918 172.16/12"
incus network acl rule add agent-egress egress action=reject destination=192.168.0.0/16 description="Block RFC1918 192.168/16"
incus network acl rule add agent-egress egress action=allow description="Allow public internet egress"
incus network set incusbr0 security.acls=agent-egress
```

To remove the ACL later:

```bash
incus network unset incusbr0 security.acls
incus network acl delete agent-egress
```
