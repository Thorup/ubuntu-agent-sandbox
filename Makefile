# Single-entry lifecycle CLI for ubuntu-agent-sandbox (Incus VM + cloud-init)
SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c
.ONESHELL:
.DEFAULT_GOAL := help

-include .env

VM_NAME ?= agent-sandbox
PROFILE_NAME ?= agent-sandbox
VM_IMAGE ?= images:ubuntu/26.04/cloud
WORKSPACE_PATH ?= /home/youruser/projects/my-project
SSH_PUBKEY_PATH ?= ~/.ssh/id_ed25519.pub
VM_CPU ?= 4
VM_MEMORY ?= 8GiB
VM_DISK ?= 40GiB

export VM_NAME PROFILE_NAME VM_IMAGE WORKSPACE_PATH SSH_PUBKEY_PATH VM_CPU VM_MEMORY VM_DISK

# Prefer unprivileged incus socket access when writable; fall back to sudo incus.
INCUS := $(if $(shell test -w /var/lib/incus/unix.socket 2>/dev/null && echo yes),incus,sudo incus)
BUILD_DIR := .build

.PHONY: help bootstrap render up ssh-config shell stop start verify destroy

help: ## Show available targets and usage
	@printf '%s\n' \
		"ubuntu-agent-sandbox commands:" \
		"  make bootstrap   Install Incus, apply preseed.yaml, configure ACL/UFW/Docker" \
		"  make render      Render and validate cloud-init and Incus profile templates" \
		"  make up          Create/update profile, launch VM, and wait for cloud-init" \
		"  make ssh-config  Write ~/.ssh/config.d/<VM_NAME> for VS Code Remote - SSH" \
		"  make shell       Open an interactive SSH session as 'agent'" \
		"  make stop        Stop the sandbox VM" \
		"  make start       Start a stopped sandbox VM and wait for incus-agent" \
		"  make verify      Run isolation, mount, UID/GID, SSH, and rule-file checks" \
		"  make destroy     Remove VM, profile, SSH entry, and build files (keeps workspace)"

bootstrap: ## Install Incus, initialize preseed.yaml, and configure firewall coexistence
	@set -euo pipefail
	if [ ! -e /dev/kvm ]; then
		echo "ERROR: /dev/kvm not found. Enable CPU virtualization (VT-x/AMD-V) or nested KVM." >&2
		exit 1
	fi

	if ! dpkg -s incus jq python3 python3-yaml acl openssh-client >/dev/null 2>&1; then
		echo "==> Installing Incus and host prerequisites..."
		sudo apt-get update
		sudo apt-get install -y incus jq python3 python3-yaml acl openssh-client
	else
		echo "==> Host packages already installed."
	fi

	echo "==> Enabling incus.socket..."
	sudo systemctl enable --now incus.socket
	sudo incus admin waitready --timeout=30

	TARGET_USER="$${SUDO_USER:-$$USER}"
	if ! getent group incus-admin | grep -qw "$$TARGET_USER"; then
		echo "==> Adding $$TARGET_USER to incus-admin group..."
		sudo usermod -aG incus-admin "$$TARGET_USER"
	else
		echo "==> $$TARGET_USER is already in incus-admin."
	fi

	if sudo incus storage show default >/dev/null 2>&1 && sudo incus network show incusbr0 >/dev/null 2>&1; then
		echo "==> Incus default storage pool and incusbr0 already exist; skipping preseed."
	else
		echo "==> Applying preseed.yaml..."
		sudo incus admin init --preseed < preseed.yaml
	fi

	if [ -S /var/lib/incus/unix.socket ]; then
		echo "==> Granting same-session socket ACL to $$TARGET_USER..."
		sudo setfacl -m "u:$${TARGET_USER}:rw" /var/lib/incus/unix.socket
	fi

	if command -v ufw >/dev/null 2>&1 && sudo ufw status | head -n1 | grep -q "Status: active"; then
		echo "==> UFW is active; ensuring narrow incusbr0 DNS/DHCP and NAT routing rules..."
		sudo ufw allow in on incusbr0 to any port 53 comment 'incusbr0 DNS'
		sudo ufw allow in on incusbr0 to any port 67 proto udp comment 'incusbr0 DHCPv4'
		sudo ufw allow in on incusbr0 to any port 547 proto udp comment 'incusbr0 DHCPv6'
		sudo ufw route allow in on incusbr0 comment 'incusbr0 outbound NAT'
		sudo ufw route allow out on incusbr0 comment 'incusbr0 inbound NAT'
	else
		echo "==> UFW inactive or not installed; skipping UFW rules."
	fi

	if command -v iptables >/dev/null 2>&1 && sudo iptables -nL DOCKER-USER >/dev/null 2>&1; then
		echo "==> Docker DOCKER-USER chain detected; ensuring incusbr0 forwarding rules..."
		sudo iptables -C DOCKER-USER -i incusbr0 -j ACCEPT 2>/dev/null || \
			sudo iptables -I DOCKER-USER 1 -i incusbr0 -j ACCEPT
		sudo iptables -C DOCKER-USER -o incusbr0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
			sudo iptables -I DOCKER-USER 1 -o incusbr0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
	else
		echo "==> DOCKER-USER chain not present; skipping Docker iptables rules."
	fi

	echo "==> Bootstrap complete. Run 'newgrp incus-admin' (or re-login) for persistent group membership."
	echo "    Same-session ACL is active, so 'make up' works immediately in this session."

define RENDER_SCRIPT
import base64
import os
import pathlib
import sys
import yaml

allow_no_dotenv = os.environ.get("ALLOW_NO_DOTENV") == "1"
if not allow_no_dotenv and not pathlib.Path(".env").is_file():
    sys.exit("ERROR: .env not found. Run: cp .env.example .env and edit WORKSPACE_PATH")

ws_raw = os.environ.get("WORKSPACE_PATH", "").strip()
if not ws_raw:
    sys.exit("ERROR: WORKSPACE_PATH is empty.")
ws_path = os.path.realpath(os.path.expanduser(ws_raw))
home_path = os.path.realpath(os.path.expanduser("~"))
if not os.path.isdir(ws_path):
    sys.exit(f"ERROR: WORKSPACE_PATH does not exist or is not a directory: {ws_path}")
if ws_path == "/":
    sys.exit("ERROR: Refusing to mount host root filesystem '/' into the sandbox.")
if ws_path == home_path:
    sys.exit(f"ERROR: Refusing to mount host home directory '{home_path}' into the sandbox.")

pubkey_raw = os.environ.get("SSH_PUBKEY_PATH", "").strip()
if not pubkey_raw:
    sys.exit("ERROR: SSH_PUBKEY_PATH is empty.")
pubkey_path = pathlib.Path(os.path.expanduser(pubkey_raw))
if not pubkey_path.is_file():
    sys.exit(f"ERROR: SSH_PUBKEY_PATH not found: {pubkey_path}")

ssh_pubkey = ""
for line in pubkey_path.read_text(encoding="utf-8").splitlines():
    stripped = line.strip()
    if stripped and not stripped.startswith("#"):
        ssh_pubkey = stripped
        break
if not ssh_pubkey.startswith(("ssh-", "ecdsa-", "sk-")):
    sys.exit(f"ERROR: Invalid SSH public key format in {pubkey_path}")

host_uid = os.environ.get("SUDO_UID") or str(os.getuid())
host_gid = os.environ.get("SUDO_GID") or str(os.getgid())

def encode_rule(path_str: str) -> str:
    p = pathlib.Path(path_str)
    content = p.read_text(encoding="utf-8") if p.is_file() else "# Baseline rules placeholder\n"
    return base64.b64encode(content.encode("utf-8")).decode("ascii")

gemini_b64 = encode_rule("rules/GEMINI.md")
claude_b64 = encode_rule("rules/CLAUDE.md")

ud_tpl = pathlib.Path("cloud-init/user-data.yaml").read_text(encoding="utf-8")
ud_rendered = (
    ud_tpl
    .replace("$${HOST_UID}", host_uid)
    .replace("$${HOST_GID}", host_gid)
    .replace("$${SSH_PUBKEY}", ssh_pubkey)
    .replace("$${GEMINI_RULES_B64}", gemini_b64)
    .replace("$${CLAUDE_RULES_B64}", claude_b64)
)
ud_parsed = yaml.safe_load(ud_rendered)
if not isinstance(ud_parsed, dict):
    sys.exit("ERROR: Rendered cloud-init/user-data.yaml did not parse to a YAML mapping.")

build_dir = pathlib.Path(os.environ["BUILD_DIR"])
build_dir.mkdir(parents=True, exist_ok=True)
(build_dir / "user-data.yaml").write_text(ud_rendered, encoding="utf-8")

indented_ud = "\n".join(f"    {line}" if line else "" for line in ud_rendered.splitlines())
prof_tpl = pathlib.Path("profile.yaml.tpl").read_text(encoding="utf-8")
prof_rendered = (
    prof_tpl
    .replace("$${PROFILE_NAME}", os.environ["PROFILE_NAME"])
    .replace("$${VM_CPU}", os.environ["VM_CPU"])
    .replace("$${VM_MEMORY}", os.environ["VM_MEMORY"])
    .replace("$${VM_DISK}", os.environ["VM_DISK"])
    .replace("$${WORKSPACE_PATH}", ws_path)
    .replace("$${CLOUD_INIT_USER_DATA}", indented_ud)
)
prof_parsed = yaml.safe_load(prof_rendered)
if not isinstance(prof_parsed, dict):
    sys.exit("ERROR: Rendered profile.yaml did not parse to a YAML mapping.")
nested_ud = yaml.safe_load(prof_parsed["config"]["cloud-init.user-data"])
if not isinstance(nested_ud, dict):
    sys.exit("ERROR: Nested config['cloud-init.user-data'] did not parse to a YAML mapping.")

(build_dir / "profile.yaml").write_text(prof_rendered, encoding="utf-8")
print(f"==> Rendered {build_dir / 'user-data.yaml'} and {build_dir / 'profile.yaml'}")
print(f"    WORKSPACE_PATH={ws_path} -> /home/agent/workspace (UID:GID={host_uid}:{host_gid})")
endef

define IP_EXTRACT_SCRIPT
import json, sys
data = json.load(sys.stdin)
if data:
    nets = (data[0].get("state") or {}).get("network") or {}
    for iface, info in nets.items():
        if iface == "lo":
            continue
        for addr in info.get("addresses") or []:
            if addr.get("family") == "inet" and addr.get("scope") == "global":
                print(addr["address"])
                sys.exit(0)
endef

define SSH_CONFIG_SCRIPT
import os
import pathlib

vm_name = os.environ["VM_NAME"]
vm_ip = os.environ["VM_IP"]
pubkey_path = pathlib.Path(os.path.expanduser(os.environ["SSH_PUBKEY_PATH"]))
privkey_path = pubkey_path.with_suffix("") if pubkey_path.suffix == ".pub" else pubkey_path

ssh_dir = pathlib.Path.home() / ".ssh"
config_d = ssh_dir / "config.d"
known_hosts = ssh_dir / f"known_hosts_{vm_name}"
host_cfg = config_d / vm_name
main_cfg = ssh_dir / "config"

ssh_dir.mkdir(mode=0o700, exist_ok=True)
config_d.mkdir(mode=0o700, exist_ok=True)
os.chmod(ssh_dir, 0o700)
os.chmod(config_d, 0o700)

if known_hosts.exists():
    known_hosts.unlink()

entry = (
    f"Host {vm_name}\n"
    f"  HostName {vm_ip}\n"
    f"  User agent\n"
    f"  IdentityFile {privkey_path}\n"
    f"  IdentitiesOnly yes\n"
    f"  ForwardAgent no\n"
    f"  StrictHostKeyChecking accept-new\n"
    f"  UserKnownHostsFile ~/.ssh/known_hosts_{vm_name}\n"
    f"  ServerAliveInterval 30\n"
    f"  ServerAliveCountMax 3\n"
)
host_cfg.write_text(entry, encoding="utf-8")
os.chmod(host_cfg, 0o600)

include_line = "Include config.d/*"
if main_cfg.is_file():
    existing = main_cfg.read_text(encoding="utf-8")
    lines = existing.splitlines()
    has_include_before_host = False
    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        lower = stripped.lower()
        if lower.startswith(("host ", "match ")):
            break
        if lower == "include config.d/*":
            has_include_before_host = True
            break
    if not has_include_before_host:
        updated = f"{include_line}\n\n{existing.lstrip()}"
        main_cfg.write_text(updated, encoding="utf-8")
else:
    main_cfg.write_text(f"{include_line}\n", encoding="utf-8")
os.chmod(main_cfg, 0o600)

print(f"==> Wrote {host_cfg} (Host {vm_name} -> {vm_ip})")
print(f"    Reset {known_hosts} for clean host-key verification.")
endef

define VERIFY_VM_JSON_SCRIPT
import json, os, sys
data = json.loads(os.environ["VM_JSON"])
if not data:
    sys.exit("FAIL: VM not found.")
inst = data[0]
assert inst.get("type") == "virtual-machine", f"FAIL: expected virtual-machine, got {inst.get('type')}"
assert inst.get("status") == "Running", f"FAIL: expected Running, got {inst.get('status')}"
print("OK: Instance type is virtual-machine and status is Running")
endef

export BUILD_DIR RENDER_SCRIPT IP_EXTRACT_SCRIPT SSH_CONFIG_SCRIPT VERIFY_VM_JSON_SCRIPT

render: ## Render and validate cloud-init/user-data.yaml and profile.yaml.tpl
	@python3 -c 'import os; exec(os.environ["RENDER_SCRIPT"])'

up: render ## Create/update Incus profile, launch VM, and wait for cloud-init
	@set -euo pipefail
	if ! $(INCUS) profile show "$(PROFILE_NAME)" >/dev/null 2>&1; then
		echo "==> Creating Incus profile '$(PROFILE_NAME)'..."
		$(INCUS) profile create "$(PROFILE_NAME)"
	fi
	echo "==> Updating Incus profile '$(PROFILE_NAME)'..."
	$(INCUS) profile edit "$(PROFILE_NAME)" < "$(BUILD_DIR)/profile.yaml"

	if ! $(INCUS) info "$(VM_NAME)" >/dev/null 2>&1; then
		echo "==> Launching VM '$(VM_NAME)' from $(VM_IMAGE)..."
		$(INCUS) launch "$(VM_IMAGE)" "$(VM_NAME)" --vm --profile "$(PROFILE_NAME)"
	else
		STATE="$$($(INCUS) list "$(VM_NAME)" --format json | jq -r '.[0].status // empty')"
		if [ "$$STATE" != "Running" ]; then
			echo "==> Starting existing VM '$(VM_NAME)' (state: $$STATE)..."
			$(INCUS) start "$(VM_NAME)"
		else
			echo "==> VM '$(VM_NAME)' is already running."
		fi
	fi

	echo "==> Waiting for incus-agent inside '$(VM_NAME)'..."
	READY=0
	for i in $$(seq 1 60); do
		if $(INCUS) exec "$(VM_NAME)" -- true >/dev/null 2>&1; then
			READY=1
			break
		fi
		sleep 2
	done
	if [ "$$READY" -ne 1 ]; then
		echo "ERROR: Timed out waiting for incus-agent in '$(VM_NAME)' after 120s." >&2
		exit 1
	fi

	echo "==> Waiting for cloud-init completion..."
	rc=0
	$(INCUS) exec "$(VM_NAME)" -- cloud-init status --wait || rc=$$?
	if [ "$$rc" -eq 0 ] || [ "$$rc" -eq 2 ]; then
		echo "==> cloud-init finished (exit code: $$rc)."
	else
		echo "ERROR: cloud-init failed (exit code: $$rc):" >&2
		$(INCUS) exec "$(VM_NAME)" -- cloud-init status --long || true
		exit "$$rc"
	fi

stop: ## Stop the sandbox VM without losing state
	@set -euo pipefail
	if $(INCUS) info "$(VM_NAME)" >/dev/null 2>&1; then
		STATE="$$($(INCUS) list "$(VM_NAME)" --format json | jq -r '.[0].status // empty')"
		if [ "$$STATE" = "Running" ]; then
			echo "==> Stopping VM '$(VM_NAME)'..."
			$(INCUS) stop "$(VM_NAME)"
		else
			echo "==> VM '$(VM_NAME)' is already stopped (state: $$STATE)."
		fi
	else
		echo "==> VM '$(VM_NAME)' does not exist."
	fi

start: ## Start a stopped sandbox VM and wait for incus-agent
	@set -euo pipefail
	if ! $(INCUS) info "$(VM_NAME)" >/dev/null 2>&1; then
		echo "ERROR: VM '$(VM_NAME)' does not exist. Run 'make up' first." >&2
		exit 1
	fi
	STATE="$$($(INCUS) list "$(VM_NAME)" --format json | jq -r '.[0].status // empty')"
	if [ "$$STATE" != "Running" ]; then
		echo "==> Starting VM '$(VM_NAME)'..."
		$(INCUS) start "$(VM_NAME)"
	fi
	READY=0
	for i in $$(seq 1 60); do
		if $(INCUS) exec "$(VM_NAME)" -- true >/dev/null 2>&1; then
			READY=1
			break
		fi
		sleep 2
	done
	if [ "$$READY" -ne 1 ]; then
		echo "ERROR: Timed out waiting for incus-agent in '$(VM_NAME)' after 120s." >&2
		exit 1
	fi
	echo "==> VM '$(VM_NAME)' is ready."

destroy: ## Delete VM, profile, SSH entry, and build artifacts (leaves host workspace untouched)
	@set -euo pipefail
	if $(INCUS) info "$(VM_NAME)" >/dev/null 2>&1; then
		echo "==> Deleting VM '$(VM_NAME)'..."
		$(INCUS) delete "$(VM_NAME)" --force
	fi
	if $(INCUS) profile show "$(PROFILE_NAME)" >/dev/null 2>&1; then
		echo "==> Deleting Incus profile '$(PROFILE_NAME)'..."
		$(INCUS) profile delete "$(PROFILE_NAME)"
	fi
	rm -f "$$HOME/.ssh/config.d/$(VM_NAME)" "$$HOME/.ssh/known_hosts_$(VM_NAME)"
	rm -rf "$(BUILD_DIR)"
	echo "==> Destroy complete. Host workspace directory was left untouched."

ssh-config: ## Write rebuild-safe ~/.ssh/config.d/<VM_NAME> entry for VS Code Remote - SSH
	@set -euo pipefail
	VM_IP=""
	for i in $$(seq 1 15); do
		VM_IP="$$($(INCUS) list "$(VM_NAME)" --format json | python3 -c 'import os; exec(os.environ["IP_EXTRACT_SCRIPT"])')"
		if [ -n "$$VM_IP" ]; then
			break
		fi
		sleep 2
	done
	if [ -z "$$VM_IP" ]; then
		echo "ERROR: Could not determine global IPv4 address for VM '$(VM_NAME)'." >&2
		exit 1
	fi
	VM_IP="$$VM_IP" python3 -c 'import os; exec(os.environ["SSH_CONFIG_SCRIPT"])'

shell: ## Open an interactive SSH session as 'agent' inside the sandbox VM
	@ssh "$(VM_NAME)"

verify: ## Run isolation, mount, UID/GID, SSH, and rule-file verification checks
	@set -euo pipefail
	echo "==> Verifying sandbox VM '$(VM_NAME)'..."

	VM_JSON="$$($(INCUS) list "$(VM_NAME)" --format json)"
	VM_JSON="$$VM_JSON" python3 -c 'import os; exec(os.environ["VERIFY_VM_JSON_SCRIPT"])'

	CI_OUT="$$($(INCUS) exec "$(VM_NAME)" -- cloud-init status || true)"
	echo "$$CI_OUT" | grep -q "status: done" || {
		echo "FAIL: cloud-init status is not done: $$CI_OUT" >&2
		exit 1
	}
	echo "OK: cloud-init status is done"

	HOST_UID="$${SUDO_UID:-$$(id -u)}"
	HOST_GID="$${SUDO_GID:-$$(id -g)}"
	GUEST_UID="$$($(INCUS) exec "$(VM_NAME)" -- id -u agent)"
	GUEST_GID="$$($(INCUS) exec "$(VM_NAME)" -- id -g agent)"
	if [ "$$GUEST_UID" != "$$HOST_UID" ] || [ "$$GUEST_GID" != "$$HOST_GID" ]; then
		echo "FAIL: UID:GID mismatch (guest=$$GUEST_UID:$$GUEST_GID, host=$$HOST_UID:$$HOST_GID)" >&2
		exit 1
	fi
	echo "OK: Guest agent UID:GID matches host ($$GUEST_UID:$$GUEST_GID)"

	$(INCUS) exec "$(VM_NAME)" -- mountpoint -q /home/agent/workspace
	WS_REAL="$$(python3 -c 'import os; print(os.path.realpath(os.path.expanduser(os.environ["WORKSPACE_PATH"])))')"
	PROBE=".sandbox-verify-probe-$$$$"
	HOST_PROBE="$$WS_REAL/$$PROBE"
	GUEST_PROBE="/home/agent/workspace/$$PROBE"
	cleanup_probe() { rm -f "$$HOST_PROBE"; }
	trap cleanup_probe EXIT
	echo "host-to-guest" > "$$HOST_PROBE"
	test "$$($(INCUS) exec "$(VM_NAME)" -- su - agent -c "cat '$$GUEST_PROBE'")" = "host-to-guest"
	$(INCUS) exec "$(VM_NAME)" -- su - agent -c "echo 'guest-to-host' > '$$GUEST_PROBE'"
	test "$$(cat "$$HOST_PROBE")" = "guest-to-host"
	rm -f "$$HOST_PROBE"
	trap - EXIT
	echo "OK: /home/agent/workspace is mounted and bidirectionally writable by agent"

	$(INCUS) exec "$(VM_NAME)" -- sh -c '
		for k in id_ed25519 id_rsa id_ecdsa; do
			if [ -e "/home/agent/.ssh/$$k" ]; then
				echo "FAIL: host private key /home/agent/.ssh/$$k found inside guest" >&2
				exit 1
			fi
		done
		if [ -e /var/run/docker.sock ]; then
			echo "FAIL: /var/run/docker.sock exposed inside guest" >&2
			exit 1
		fi
	'
	echo "OK: Host SSH private keys and /var/run/docker.sock are absent inside guest"

	for pair in "rules/GEMINI.md:/home/agent/.gemini/GEMINI.md" "rules/CLAUDE.md:/home/agent/.claude/CLAUDE.md"; do
		LOCAL_FILE="$${pair%%:*}"
		REMOTE_FILE="$${pair#*:}"
		OWNER="$$($(INCUS) exec "$(VM_NAME)" -- stat -c '%U:%G' "$$REMOTE_FILE")"
		if [ "$$OWNER" != "agent:agent" ]; then
			echo "FAIL: $$REMOTE_FILE owned by $$OWNER, expected agent:agent" >&2
			exit 1
		fi
		if [ -f "$$LOCAL_FILE" ]; then
			LOCAL_SHA="$$(sha256sum "$$LOCAL_FILE" | awk '{print $$1}')"
			REMOTE_SHA="$$($(INCUS) exec "$(VM_NAME)" -- sha256sum "$$REMOTE_FILE" | awk '{print $$1}')"
			if [ "$$LOCAL_SHA" != "$$REMOTE_SHA" ]; then
				echo "FAIL: $$REMOTE_FILE SHA-256 mismatch with $$LOCAL_FILE" >&2
				exit 1
			fi
			echo "OK: $$REMOTE_FILE matches $$LOCAL_FILE (owner agent:agent)"
		else
			echo "OK: $$REMOTE_FILE exists (owner agent:agent; repo rule file not yet present)"
		fi
	done

	if [ -f "$$HOME/.ssh/config.d/$(VM_NAME)" ]; then
		SSH_USER="$$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$(VM_NAME)" "id -un")"
		if [ "$$SSH_USER" != "agent" ]; then
			echo "FAIL: SSH login returned user '$$SSH_USER', expected 'agent'" >&2
			exit 1
		fi
		echo "OK: SSH BatchMode login succeeded as 'agent'"
	else
		echo "NOTE: $$HOME/.ssh/config.d/$(VM_NAME) not found; run 'make ssh-config' to also verify SSH login."
	fi

	echo "==> All verification checks passed for '$(VM_NAME)'!"
