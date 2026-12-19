<p align="center">
  <img src="assets/banner.jpg" alt="ubuntu-agent-sandbox — Hardened Ubuntu 26.04 LTS KVM Sandbox for Autonomous AI Agents" width="760">
</p>

# `ubuntu-agent-sandbox` — Hardened Ubuntu 26.04 LTS KVM Sandbox for Autonomous AI Agents

An isolated **Ubuntu 26.04 LTS** virtual machine (`agent-sandbox`) where autonomous AI coding agents (**Antigravity**, **Claude Code**, **Gemini CLI**, **Codex**, or custom agents) can run freely inside their own Linux kernel while staying **strictly separated from your Ubuntu host**.

---

## Security & Isolation Guarantees

| Boundary | Default Policy | Controlled Bridge |
| :--- | :--- | :--- |
| **Kernel & Processes** | Full QEMU/KVM virtual machine (Incus `--vm`) with its own Linux kernel. | Run Docker, `systemd`, and `sudo` freely inside the VM without risking your host OS. |
| **Host Filesystem** | Host `$HOME`, `~/.ssh`, `~/.config`, browser profiles, and `/var/run/docker.sock` are hidden. | Only your chosen `WORKSPACE_PATH` is mounted at `/home/agent/workspace` (`/` and `$HOME` are refused). |
| **File Permissions** | Guest `agent` user automatically matches your host UID and GID. | Edit files from either the host or the VM without permission mismatches. |
| **SSH & Keys** | Host private keys stay on the host; SSH agent forwarding is disabled (`ForwardAgent no`). | Dedicated `~/.ssh/config.d/<VM_NAME>` entry with its own `known_hosts` file so VM rebuilds never break SSH. |
| **Network** | Isolated NAT bridge (`incusbr0`); the VM cannot reach `localhost` ports on your host. | Outbound internet works out of the box (including alongside UFW and Docker), with an optional LAN block below. |
| **Agent Guardrails** | Baseline safety rules are preloaded into every new VM automatically. | Customize `rules/GEMINI.md` and `rules/CLAUDE.md` to set global guardrails for Gemini and Claude agents. |

---

## Prerequisites

- **Ubuntu 24.04 LTS or 26.04 LTS** (or newer) with CPU virtualization (`/dev/kvm`) and `sudo` access.
- **An SSH keypair** on your host (for example `~/.ssh/id_ed25519.pub`):
  ```bash
  ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519
  ```
- *(Optional)* **Antigravity** or **VS Code** with the **Remote - SSH** extension.

---

## Quick Start

```bash
# 1. Clone the repository:
git clone https://github.com/Thorup/ubuntu-agent-sandbox.git
cd ubuntu-agent-sandbox

# 2. Configure your local .env (set WORKSPACE_PATH to the project folder you want to share):
cp .env.example .env

# 3. Run one-time host setup (installs Incus, configures storage/network, and sets UFW/Docker rules):
make bootstrap

# 4. Launch the Ubuntu 26.04 VM and configure SSH:
make up && make ssh-config

# 5. Open a shell inside the sandbox (or verify isolation at any time):
make shell
make verify
```

---

## Configuration (`.env` & Agent Rules)

### 1. Choose Your Workspace & VM Size (`.env`)

Edit `.env` (gitignored) to pick which project folder to share and how much CPU, RAM, and disk the VM gets:

```ini
VM_NAME=agent-sandbox
PROFILE_NAME=agent-sandbox
VM_IMAGE=images:ubuntu/26.04/cloud

# Only this folder is shared inside the VM at /home/agent/workspace
WORKSPACE_PATH=/home/youruser/projects/my-project
SSH_PUBKEY_PATH=~/.ssh/id_ed25519.pub

VM_CPU=4
VM_MEMORY=8GiB
VM_DISK=40GiB
```

> **Safety Check:** `make render` and `make up` automatically refuse to mount `/` or your full `$HOME` directory.

### 2. Customize Global Agent Guardrails (`rules/`)

Every fresh VM receives baseline safety rules (workspace boundaries, secret deny-lists, and Git safety) from:
- `rules/GEMINI.md` → `/home/agent/.gemini/GEMINI.md`
- `rules/CLAUDE.md` → `/home/agent/.claude/CLAUDE.md`

Edit those files before running `make up` to tailor the rules baked into new sandboxes.

---

## Connecting Antigravity / VS Code Remote - SSH

1. Launch **Antigravity** or **VS Code** on your Ubuntu host.
2. Open the Command Palette (`Ctrl+Shift+P`) and run **`Remote-SSH: Connect to Host...`**.
3. Select **`agent-sandbox`** (or your custom `VM_NAME` from `.env`).
4. Open folder **`/home/agent/workspace`**.

---

## Optional: Block Local LAN Access

By default, the VM can access the internet through `incusbr0` while your host `localhost` ports stay isolated. If you also want to block the VM from reaching devices on your home or office LAN (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`):

```bash
GATEWAY_IP="$(incus network get incusbr0 ipv4.address | cut -d/ -f1)"
incus network acl create agent-egress
incus network acl rule add agent-egress egress action=allow destination="${GATEWAY_IP}/32" protocol=udp destination_port=53,67 description="Allow DNS and DHCPv4 to incusbr0"
incus network acl rule add agent-egress egress action=allow destination="${GATEWAY_IP}/32" protocol=tcp destination_port=53 description="Allow DNS TCP to incusbr0"
incus network acl rule add agent-egress egress action=reject destination=10.0.0.0/8 description="Block RFC1918 10/8"
incus network acl rule add agent-egress egress action=reject destination=172.16.0.0/12 description="Block RFC1918 172.16/12"
incus network acl rule add agent-egress egress action=reject destination=192.168.0.0/16 description="Block RFC1918 192.168.0.0/16"
incus network acl rule add agent-egress egress action=allow description="Allow public internet egress"
incus network set incusbr0 security.acls=agent-egress
```

To remove the LAN restriction later:

```bash
incus network unset incusbr0 security.acls
incus network acl delete agent-egress
```

---

## Lifecycle Commands

- `make bootstrap` — One-time host setup: checks `/dev/kvm`, installs Incus and helper tools, initializes `incusbr0`, and configures UFW/Docker coexistence.
- `make up` — Renders config, launches (or starts) the Ubuntu 26.04 KVM VM, and waits for `cloud-init` provisioning to finish.
- `make ssh-config` — Writes `~/.ssh/config.d/<VM_NAME>` so `ssh` and Antigravity / VS Code Remote - SSH connect right away.
- `make shell` — Opens an interactive SSH terminal inside the VM as `agent`.
- `make verify` — Runs automated checks for VM health, UID/GID sync, read/write workspace mount, hidden host SSH keys and Docker socket, agent rule files, and SSH login.
- `make stop` / `make start` — Stops or restarts the sandbox VM without losing installed packages or tools.
- `make destroy` — Removes the VM, Incus profile, SSH config entry, and `.build/` files while leaving your host `WORKSPACE_PATH` untouched.
- `make render` — Renders and validates `.build/user-data.yaml` and `.build/profile.yaml` locally without starting a VM.
- `make help` — Lists all available commands.

---

## License

Licensed under the [GNU General Public License v3.0](LICENSE).
