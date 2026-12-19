# Incus VM profile template for ubuntu-agent-sandbox.
# Rendered by `make up` with values from `.env` and `cloud-init/user-data.yaml`.
name: "${PROFILE_NAME}"
description: Hardened kernel-isolated Ubuntu VM profile for AI coding agents
config:
  limits.cpu: "${VM_CPU}"
  limits.memory: "${VM_MEMORY}"
  cloud-init.user-data: |
${CLOUD_INIT_USER_DATA}
devices:
  eth0:
    name: eth0
    network: incusbr0
    type: nic
  root:
    path: /
    pool: default
    size: "${VM_DISK}"
    type: disk
  workspace:
    path: /home/agent/workspace
    source: "${WORKSPACE_PATH}"
    type: disk
