#!/usr/bin/env bats
# bats file_tags=core
# The agent deployments: two networks split by authority, and every program a
# Quadlet names is inside the image it runs.
#
# One file of the suite that was tests/core/app-quadlets.bats, split so bats can
# run the sections as parallel files (a file is one job). The tables, the
# file-scope sources and every checker more than one section calls are in
# tests/core/app-quadlets-lib.bash; the checkers only this file uses stay here.
#
#   bats tests/core/app-quadlets-agents.bats
load ../helpers
load ./app-quadlets-lib

setup_file() { aq_setup_file; }
setup() { aq_setup; }

# 11. The agent deployments (#711). Two networks split by authority: the personal
#     side denies egress with a route and therefore has no way off the host, the
#     general side has egress and is the only side that can spend a hosted key --
#     which it does not hold. These are the properties a misread of the units
#     would silently undo.
readonly agent_local=hosts/server/units/quadlet/agent-local.container
readonly agent_general=hosts/server/units/quadlet/agent-general.container
readonly agent_model=hosts/server/units/quadlet/agent-model.container
readonly agent_proxy=hosts/server/units/quadlet/agent-proxy.container
readonly tinyfish_proxy=hosts/server/units/quadlet/tinyfish-proxy.container
readonly agent_media=hosts/server/units/quadlet/agent-media.container

# `Internal=true` cannot be the personal side's answer: netavark skips port
# forwarding entirely for internal networks, so the gateway and the web UI would
# listen while their published ports stayed dead. Egress is denied by the route.
@test "the personal network has no default route" {
  grep -qxF 'Options=no_default_route=true' hosts/server/units/quadlet/agent-local.network
}

@test "the personal network is not an internal network" {
  ! grep -q '^Internal=' hosts/server/units/quadlet/agent-local.network
}

# `podman network create --ignore` leaves an existing network's config alone, so
# an option change without this is silently ignored until someone deletes the
# network by hand.
@test "the personal network is recreated from this file at every boot" {
  grep -qxF 'NetworkDeleteOnStop=true' hosts/server/units/quadlet/agent-local.network
}

@test "the general network has egress" {
  ! grep -q '^Internal=' hosts/server/units/quadlet/agent-general.network
}

for _q in "$agent_local" "$agent_general" "$agent_model" "$agent_proxy"; do
  registered "$_q declares exactly one network" declares_exactly_one_network "$_q"
done
unset _q

gateway_network() { # quadlet
  sed -n 's/^Network=//p' "$1"
}

@test "the personal gateway is on the sealed network only" {
  assert_equal "$(gateway_network "$agent_local")" agent-local.network
}

@test "the general gateway is on the egress network only" {
  assert_equal "$(gateway_network "$agent_general")" agent-general.network
}

# The personal plane is three explicit mounts (SDLC #1000): a read-only root, the
# writable todo list and notes, and the vault nested read-only. A volume that
# dropped a mode would hand the agent a writable vault or an unwritable list and
# nothing else in the stack would notice.
@test "the personal gateway mounts a read-only root with writable todos and notes" {
  run grep -E '^Volume=/srv/files:/srv/files:ro$' "$agent_local"
  assert_success
  run grep -E '^Volume=/srv/files/todos:/srv/files/todos:rw$' "$agent_local"
  assert_success
  run grep -E '^Volume=/srv/files/notes:/srv/files/notes:rw$' "$agent_local"
  assert_success
  run grep -E '^Volume=/srv/files/vault:/srv/files/vault:ro$' "$agent_local"
  assert_success
  # Without the mount the shell sees an empty /srv/files and the agent reports a
  # plane that has no data rather than a mount that never happened.
  run grep -F 'zfs-ready@raw-files.service' "$agent_local"
  assert_success
}

# The libraries and the API feeds (design #1204): the agent reads each source
# where it already lives instead of through a replica. Photos and music are
# Restic-backed trees, and the feed dataset is the only copy of four API sources,
# so all three are read-only. /opt/data is the read-write state root, which makes
# the feed a nested read-only bind: the deeper mount wins at the kernel, the same
# shape the vault uses under /srv/files.
@test "the personal gateway mounts the libraries and the feeds read-only" {
  run grep -qxF 'Volume=/var/lib/agent/local:/opt/data:z' "$agent_local"
  assert_success
  run grep -qxF 'Volume=/srv/photos:/srv/photos:ro' "$agent_local"
  assert_success
  run grep -qxF 'Volume=/srv/music:/srv/music:ro' "$agent_local"
  assert_success
  run grep -qxF 'Volume=/var/lib/agent/feeds:/opt/data/feeds:ro' "$agent_local"
  assert_success
  # A bind over a mountpoint whose dataset is not up yet is an empty directory:
  # the agent would read a library or a feed that is not there and say nothing.
  run grep -F 'zfs-ready@raw-photos.service' "$agent_local"
  assert_success
  run grep -F 'zfs-ready@raw-music.service' "$agent_local"
  assert_success
  run grep -F 'zfs-ready@state-agent-feeds.service' "$agent_local"
  assert_success
}

# The mount set is the boundary, so it is asserted as one: every mount of the
# personal plane except todos/ and notes/ is read-only. A future writable mount
# on either side fails here rather than in an incident review.
volume_host_paths() { # quadlet -> one host path per Volume= line
  sed -n 's/^Volume=\([^:]*\):.*/\1/p' "$1"
}

@test "every personal-plane mount but todos and notes is read-only" {
  local line
  while IFS= read -r line; do
    case $line in
      /srv/files/todos:* | /srv/files/notes:*) continue ;;
    esac
    if [[ $line != *:ro ]]; then
      printf '%s mounts %s writable\n' "$agent_local" "$line" >&2
      return 1
    fi
  done < <(sed -n 's/^Volume=//p' "$agent_local" |
    grep -E '^/srv/(files|photos|music)|^/var/lib/agent/feeds')
}

# The replica is the thing this feature deletes: it is a second copy the agent
# could write, and the whole point of the mounts above is that there is one copy
# per source. Any replica path in either unit is that design coming back.
@test "no agent unit mounts a replica path" {
  local path
  while IFS= read -r path; do
    if [[ $path =~ (^|/)replica(/|$) ]]; then
      printf '%s mounts the replica at %s\n' "$agent_local" "$path" >&2
      return 1
    fi
  done < <(volume_host_paths "$agent_local")
}

# The general plane is mounted, not served: `/srv/git` and `/srv/books` are the
# two live trees and the agent writes both (SDLC #995). A unit that dropped either
# line would leave a shell with an empty directory and no error.
@test "the general gateway mounts the repo and book trees read-write" {
  run grep -E '^Volume=/srv/git:/srv/git$' "$agent_general"
  assert_success
  run grep -E '^Volume=/srv/books:/srv/books$' "$agent_general"
  assert_success
  # Both datasets must be up first, or the bind mounts an empty directory over
  # the mountpoint and the agent reads a plane that is not there yet.
  run grep -F 'zfs-ready@raw-git.service' "$agent_general"
  assert_success
  run grep -F 'zfs-ready@raw-books.service' "$agent_general"
  assert_success
}

@test "the proxy is on the egress network only" {
  assert_equal "$(gateway_network "$agent_proxy")" agent-general.network
}

@test "the model server is on the sealed network only" {
  assert_equal "$(gateway_network "$agent_model")" agent-local.network
}

# The stateful runtimes cannot be read-only; the model server can, and the proxy
# holds the credential file, so it is.
@test "the model server and the proxy have a read-only root filesystem" {
  grep -q '^ReadOnly=true$' "$agent_model" && grep -q '^ReadOnly=true$' "$agent_proxy"
}

gateway_is_writable_state_under_hardening() { # quadlet
  grep -q '^ReadOnly=false$' "$1" && grep -q '^NoNewPrivileges=true$' "$1"
}

# nanobot runs unprivileged from the start, so the platform uid is declared rather
# than reached through an image-side remap, and there is no capability left to
# keep.
gateway_runs_as_uid_1000() { # quadlet
  grep -q '^User=1000:1000$' "$1" &&
    grep -q '^DropCapability=ALL$' "$1" &&
    ! grep -q '^Environment=HERMES_' "$1"
}

for _q in "$agent_local" "$agent_general"; do
  registered "$_q is writable state under the same hardening" gateway_is_writable_state_under_hardening "$_q"
  registered "$_q runs as uid 1000 with every capability dropped" gateway_runs_as_uid_1000 "$_q"
done
unset _q

# GPU access is a device plus the SELinux type the device nodes carry: without the
# type, NVML answers "Insufficient Permissions" instead of a GPU.
@test "the model server addresses the GPU through the CDI device and its label" {
  grep -q '^AddDevice=nvidia.com/gpu=all$' "$agent_model" &&
    grep -q '^SecurityLabelType=nvidia_container_t$' "$agent_model"
}

# The CDI spec only hands the container a device node; SELinux decides whether
# llama.cpp may mmap it. crun creates that node as container_file_t and
# nvidia_container_t has no `map` on the type, so the server silently ran on CPU
# with nvidia-smi showing nothing. The rule ships as a CIL file and is loaded
# before the model server starts.
@test "the rule that lets the model server map the GPU ships" {
  grep -qF '(allow nvidia_container_t container_file_t (chr_file (map)))' \
    hosts/server/rootfs/usr/share/selinux/homelab/homelab.cil
}

@test "the rule is loaded before the model server starts" {
  local map_unit=hosts/server/units/systemd/selinux-nvidia-map.service
  grep -qxF 'Before=agent-model.service' "$map_unit" &&
    grep -qF 'semodule -i /usr/share/selinux/homelab/homelab.cil' "$map_unit" &&
    grep -qE '^(Wants|Requires)=.*selinux-nvidia-map\.service' "$agent_model" &&
    grep -qE '^After=.*selinux-nvidia-map\.service' "$agent_model"
}

@test "the CDI spec is generated before the model container starts" {
  grep -q 'nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml' \
    hosts/server/units/systemd/nvidia-cdi.service &&
    grep -q '^Before=agent-model.service$' hosts/server/units/systemd/nvidia-cdi.service &&
    grep -qE '^(Requires|After)=.*nvidia-cdi.service' "$agent_model"
}

# The provider key is one file, read by one program. Nothing else may name it.
@test "only the proxy names the hosted key" {
  local key_mentioning
  key_mentioning=$(grep -l 'agent-hosted-key' hosts/server/units/quadlet/*.container "${agent_templates[@]}" 2>/dev/null |
    sort | paste -sd' ')
  assert_equal "$key_mentioning" "$agent_proxy"
}

# The general deployment authenticates to the proxy, not to the provider, and the
# personal model server authenticates nothing. A real key in either template would
# mean the credential moved out of agent-proxy.
@test "no agent config template carries a real api key" {
  local template key
  for template in "${agent_templates[@]}"; do
    key=$(jq -r '.providers.custom.apiKey' "$template")
    if [[ $key != none ]]; then
      printf '%s carries an api key\n' "$template" >&2
      return 1
    fi
  done
}

@test "the proxy unit runs the shipped program" {
  grep -q '^Exec=/usr/libexec/agent-proxy$' "$agent_proxy" &&
    grep -qF 'apps/agent_proxy/proxy.py /usr/libexec/agent-proxy' images/agent-runtime/Containerfile
}

# The browsing collector reads the account's history through this binary
# instead of a browser, so the pin and the checksum are what make the bytes that
# ship the bytes that were reviewed: a moved tag cannot change the reader.
@test "the runtime image ships the pinned sync reader and verifies its checksum" {
  grep -qE '^ARG FFS_CLIENT_VERSION=v[0-9]+\.[0-9]+\.[0-9]+$' images/agent-runtime/Containerfile &&
    grep -qE '^ARG FFS_CLIENT_SHA256=[0-9a-f]{64}$' images/agent-runtime/Containerfile &&
    grep -qF 'releases/download/${FFS_CLIENT_VERSION}/ffsclient_linux-amd64-static' \
      images/agent-runtime/Containerfile &&
    grep -qF 'echo "${FFS_CLIENT_SHA256}  /tmp/ffsclient" | sha256sum -c -' \
      images/agent-runtime/Containerfile &&
    grep -qF 'install -m 0755 /tmp/ffsclient /usr/local/bin/ffsclient' \
      images/agent-runtime/Containerfile
}

# The runtime image's entrypoint is a dispatcher into an s6 tree that boots the
# gateway; the proxy is one program, and it also refuses an arbitrary --user.
@test "the proxy bypasses the runtime entrypoint and runs as uid 1000" {
  grep -q '^Entrypoint=python3$' "$agent_proxy" && grep -q '^User=1000:1000$' "$agent_proxy"
}
# The proxy holds the egress route on the general side and faces the sealed
# personal agent on its own bridge, so both deployments get search without either
# container gaining a default route.
@test "the tinyfish proxy is on both agent networks" {
  grep -qxF 'Network=agent-general.network' "$tinyfish_proxy" &&
    grep -qxF 'Network=agent-local.network' "$tinyfish_proxy"
}

# The search key is the same boundary as the model key: one process holds it, the
# agent names the local proxy, and the proxy names the pinned upstream.
@test "the tinyfish proxy runs unprivileged with a read-only root" {
  grep -q '^User=1000:1000$' "$tinyfish_proxy" &&
    grep -q '^ReadOnly=true$' "$tinyfish_proxy" &&
    grep -q '^DropCapability=ALL$' "$tinyfish_proxy"
}

@test "the tinyfish proxy mounts the search key and publishes loopback only" {
  grep -q '^Secret=tinyfish-api-key,type=mount,target=/run/secrets/tinyfish-api-key,uid=1000,gid=1000,mode=0400$' "$tinyfish_proxy" &&
    grep -qxF 'PublishPort=127.0.0.1:18009:18009' "$tinyfish_proxy"
}

@test "only the tinyfish proxy names the search key" {
  local key_mentioning
  key_mentioning=$(grep -l 'tinyfish-api-key' hosts/server/units/quadlet/*.container "${agent_templates[@]}" 2>/dev/null |
    sort | paste -sd' ')
  assert_equal "$key_mentioning" "$tinyfish_proxy"
}

# The sidecar (SDLC #1266) is the agent's capability boundary: it faces the
# sealed personal agent on its own bridge, reaches Immich on Immich's network
# and the mail and calendar hosts on the collectors' egress network. It is
# deliberately absent from the general network, which holds hosted-model
# authority.
@test "the agent-media sidecar joins the local, Immich and collector networks" {
  grep -qxF 'Network=agent-local.network' "$agent_media" &&
    grep -qxF 'Network=immich.network' "$agent_media" &&
    grep -qxF 'Network=agent-collect.network' "$agent_media"
}

@test "the agent-media sidecar cannot reach the general deployment" {
  ! grep -qxF 'Network=agent-general.network' "$agent_media"
}

# Same boundary as the proxy: one process holds the credentials, the agent names
# a local container, and nothing in the sidecar is written at runtime.
@test "the agent-media sidecar runs unprivileged with a read-only root" {
  grep -q '^User=1000:1000$' "$agent_media" &&
    grep -q '^ReadOnly=true$' "$agent_media" &&
    grep -q '^Tmpfs=/tmp$' "$agent_media" &&
    grep -q '^NoNewPrivileges=true$' "$agent_media" &&
    grep -q '^DropCapability=ALL$' "$agent_media"
}

# No published port is the point: the agent dials the container name on its own
# bridge, so the sidecar has no host listener to keep off the tailnet.
@test "the agent-media sidecar publishes no port" {
  ! grep -q '^PublishPort=' "$agent_media"
}

# The two credentials are the sidecar's alone. The agent reaches it by container
# name over agent-local.network, so a Secret= line in the agent's own unit would
# hand it the value the whole arrangement exists to keep away.
@test "the agent-media sidecar mounts the two credentials read-only" {
  local secret
  for secret in agent-immich-api-key agent-thundermail-app-password; do
    grep -qxF "Secret=$secret,type=mount,target=/run/secrets/$secret,uid=1000,gid=1000,mode=0400" \
      "$agent_media"
  done
  ! grep -q '^Secret=' hosts/server/units/quadlet/agent-local.container
}

# The general deployment is the only one with a GitHub identity. The tokens are
# mounted files the wrappers read; the personal deployment has no token and no
# egress, so it never gets them. quadlet-secrets is the writer both mounts depend
# on, and the tmpfs is where the read-only root can still create the mount point.
@test "agent-general mounts the two GitHub token files and agent-local mounts none" {
  local secret
  for secret in agent-machine-github-token sdlc-github-token; do
    grep -qxF "Secret=$secret,type=mount,target=/run/secrets/$secret,uid=1000,gid=1000,mode=0400" \
      "$agent_general"
  done
  run grep -q '^Secret=' "$agent_local"
  assert_failure
  grep -q '^Tmpfs=/run/secrets:' "$agent_general"
  grep -qE '^Requires=.*quadlet-secrets\.service' "$agent_general" &&
    grep -qE '^After=.*quadlet-secrets\.service' "$agent_general"
}

# The proxy resolves to agent-general.network; nanobot's SSRF guard refuses a
# private address unless the config names its range. The network file pins the
# subnet, so the whitelist cannot drift when netavark picks the next /24.
# The Podman allocator hands out the bridge /24s; pinning one is a race with the
# networks created around it. Both configs name the whole pool instead.
@test "both configs whitelist the podman bridge pool" {
  local state
  for state in general local; do
    jq -e '.tools.ssrf_whitelist | index("10.89.0.0/16")' \
      "hosts/server/rootfs/usr/share/homelab/agent/$state-config.json" >/dev/null
  done
  if grep -q '^Subnet=' hosts/server/units/quadlet/agent-local.network hosts/server/units/quadlet/agent-general.network; then
    printf 'a network pins a subnet; the allocator hands out the /24s\n' >&2
    return 1
  fi
}

# A config seeded before this feature exists on disk and the seed is `cp -n`, so
# the platform-owned fields are reconciled at every boot instead.
@test "the seed reconciles both deployments' tinyfish entry and whitelist" {
  grep -qF 'tools.setdefault("mcp_servers", {})["tinyfish"]' "$seed_script" &&
    grep -qF 'SUBNET = "10.89.0.0/16"' "$seed_script" &&
    grep -qF '"enabled_tools": ["search", "fetch_content"]' "$seed_script" &&
    grep -qF 'tools["web"] = {"enable": False}' "$seed_script"
}

@test "the general config searches through the tinyfish proxy" {
  local config=hosts/server/rootfs/usr/share/homelab/agent/general-config.json
  assert_equal "$(jq -r '.tools.mcp_servers.tinyfish.url' "$config")" \
    http://tinyfish-proxy:18009/mcp
  assert_equal "$(jq -r '.tools.mcp_servers.tinyfish.enabled_tools | join(",")' "$config")" \
    search,fetch_content
  # No header, so no key: the proxy is the only holder.
  assert_equal "$(jq -r '.tools.mcp_servers.tinyfish.headers // {} | length' "$config")" 0
}

@test "the personal config searches through the tinyfish proxy too" {
  local config=hosts/server/rootfs/usr/share/homelab/agent/local-config.json
  assert_equal "$(jq -r '.tools.mcp_servers.tinyfish.url' "$config")" \
    http://tinyfish-proxy:18009/mcp
  assert_equal "$(jq -r '.tools.mcp_servers.tinyfish.enabled_tools | join(",")' "$config")" \
    search,fetch_content
  assert_equal "$(jq -r '.tools.mcp_servers.tinyfish.headers // {} | length' "$config")" 0
}

# The media sidecar serves the personal deployment alone: its URL resolves on
# agent-local.network, and the general deployment names neither the host nor the
# tools. The config and the Quadlet carry one reviewed list, so a tool enabled
# on one side without the other is a drift the suite refuses.
@test "the personal config names the media sidecar and the general one does not" {
  local personal=hosts/server/rootfs/usr/share/homelab/agent/local-config.json
  local general=hosts/server/rootfs/usr/share/homelab/agent/general-config.json
  assert_equal "$(jq -r '.tools.mcp_servers["agent-media"].url' "$personal")" \
    http://agent-media:18010/mcp
  assert_equal "$(jq -r '.tools.mcp_servers["agent-media"].type' "$personal")" streamableHttp
  assert_equal "$(jq -r '.tools.mcp_servers["agent-media"].tool_timeout' "$personal")" 60
  refute jq -e '.tools.mcp_servers["agent-media"]' "$general"
}

@test "the sidecar's tool list is the same in the config and the Quadlet" {
  local personal=hosts/server/rootfs/usr/share/homelab/agent/local-config.json
  local config_tools quadlet_tools name
  config_tools=$(jq -r '.tools.mcp_servers["agent-media"].enabled_tools | join(",")' "$personal")
  quadlet_tools=$(sed -n 's/^Environment=AGENT_MEDIA_ENABLED_TOOLS=//p' "$agent_media")
  assert_equal "$quadlet_tools" "$config_tools"
  for name in $(jq -r '.tools.mcp_servers["agent-media"].enabled_tools[]' "$personal"); do
    grep -qF "\"$name\"" hosts/server/scripts/agent-config-seed.sh ||
      { printf 'the seed does not reconcile %s\n' "$name" >&2; return 1; }
  done
}

@test "the seed reconciles the media sidecar for the personal deployment only" {
  grep -qF 'if state == "local":' hosts/server/scripts/agent-config-seed.sh &&
    grep -qF 'tools.setdefault("mcp_servers", {})["agent-media"] = {' hosts/server/scripts/agent-config-seed.sh &&
    grep -qF 'http://agent-media:18010/mcp' hosts/server/scripts/agent-config-seed.sh
}

@test "the tinyfish image ships the proxy as its entrypoint" {
  grep -qF 'apps/tinyfish_proxy/proxy.py /usr/libexec/tinyfish-proxy' \
    apps/tinyfish_proxy/image/Containerfile &&
    grep -qxF 'ENTRYPOINT ["python3", "/usr/libexec/tinyfish-proxy"]' \
      apps/tinyfish_proxy/image/Containerfile
}

# The runtime refuses a model under 64,000 tokens, so the server's window and the
# config's pin are one decision in two files.
# `-c` is the TOTAL context and llama.cpp divides it across --parallel slots, so
# the config's context_length is one slot: c / parallel, never c itself. A unit
# that changes --parallel without -c shrinks every slot under the runtime's floor.
each_model_slot_is_pinned() {
  local model_context slot_parallel config_context
  model_context=$(sed -n 's/^Exec=.*-c \([0-9]*\).*/\1/p' "$agent_model")
  slot_parallel=$(sed -n 's/^Exec=.*--parallel \([0-9]*\).*/\1/p' "$agent_model")
  config_context=$(jq -r '.agents.defaults.contextWindowTokens' hosts/server/rootfs/usr/share/homelab/agent/local-config.json)
  if [[ -z $model_context || -z $slot_parallel || $slot_parallel -le 0 ]] ||
    ((model_context % slot_parallel != 0)) ||
    ((model_context / slot_parallel != config_context)) || ((config_context < 64000)); then
    printf 'model=%s parallel=%s config=%s\n' "$model_context" "$slot_parallel" "$config_context" >&2
    return 1
  fi
}

_model_context=$(jq -r '.agents.defaults.contextWindowTokens' hosts/server/rootfs/usr/share/homelab/agent/local-config.json)
registered "each model slot is pinned to $_model_context tokens like the config" each_model_slot_is_pinned
unset _model_context

@test "the model server runs flash attention with a quantized cache" {
  grep -qE '^Exec=.*-fa on' "$agent_model" && grep -qE '^Exec=.*-ctk q8_0' "$agent_model"
}


@test "the two deployments point at their own model endpoint" {
  assert_equal     "$(jq -r '.providers.custom.apiBase' hosts/server/rootfs/usr/share/homelab/agent/general-config.json)"     http://agent-proxy:18003/v1
  assert_equal     "$(jq -r '.providers.custom.apiBase' hosts/server/rootfs/usr/share/homelab/agent/local-config.json)"     http://agent-model:8080/v1
}

# The WebUI is the only way into either deployment, so the password gate is the
# one config field a template must not turn off. The password itself is written by
# the seed unit, never shipped in the image.
@test "both templates require a WebUI token on the published port" {
  local template
  for template in "${agent_templates[@]}"; do
    assert_equal "$(jq -r '.channels.websocket.websocketRequiresToken' "$template")" true
    assert_equal "$(jq -r '.channels.websocket.port' "$template")" 8765
    # The host bind is the container's eth0: Serve forwards to a published port
    # through host-side DNAT, which never reaches a loopback listener. It lives in
    # the unit, where the wildcard-address check can see and excuse it.
    grep -qxF 'Environment=NANOBOT_CHANNELS__WEBSOCKET__HOST=0.0.0.0' \
      hosts/server/units/quadlet/agent-local.container
    grep -qxF 'Environment=NANOBOT_CHANNELS__WEBSOCKET__HOST=0.0.0.0' \
      hosts/server/units/quadlet/agent-general.container
  done
}

# Subagents are wanted, and they are the one runtime default the personal side
# keeps on purpose: a child inherits this process's provider and toolsets, so it
# adds concurrency, not authority. The cap is what keeps it inside the llama.cpp
# slots; the general side pays a hosted provider, so its cap is lower still.
@test "the personal subagent cap is two" {
  assert_equal "$(jq -r '.agents.defaults.maxConcurrentSubagents'     hosts/server/rootfs/usr/share/homelab/agent/local-config.json)" 2
}

@test "the general subagent cap is three" {
  assert_equal "$(jq -r '.agents.defaults.maxConcurrentSubagents'     hosts/server/rootfs/usr/share/homelab/agent/general-config.json)" 3
}

# The web tools are the only tools nanobot adds that the sealed personal network
# cannot serve; leaving them on would report every fetch as a fault.
@test "the personal config switches the web tools off" {
  assert_equal "$(jq -r '.tools.web.enable'     hosts/server/rootfs/usr/share/homelab/agent/local-config.json)" false
}

# nanobot 0.4.2 has one switch for web_search and web_fetch, so the MCP server is
# the search and fetch path on both sides and the built-in tools are off.
@test "both configs switch the built-in web tools off" {
  assert_equal "$(jq -r '.tools.web.enable' \
    hosts/server/rootfs/usr/share/homelab/agent/general-config.json)" false
  assert_equal "$(jq -r '.tools.web.enable' \
    hosts/server/rootfs/usr/share/homelab/agent/local-config.json)" false
}

# nanobot has no _FILE variant for its WebUI password, so the seed unit writes it
# into the config at every boot -- from the decrypted ciphertext, on descriptor 3
# rather than in argv. The config copy itself is `cp -n`: the runtime and the
# operator own the rest of the document.

# shellcheck disable=SC2016  # the matched text is the seed script's own source line
@test "the seed unit derives both WebUI passwords from their ciphertext" {
  grep -qF 'for spec in personal:local general:general; do' "$seed_script" &&
    grep -qF 'ui_password=$secrets_dir/agent-ui-$deployment-password.yaml' "$seed_script" &&
    grep -qF 'render_platform_fields "$config" "$ui_password" "$state"' "$seed_script" &&
    grep -qF '3<"$2"' "$seed_script" &&
    grep -q 'Entrypoint=/usr/libexec/agent-config-seed' "$seed_quadlet"
}

# The seeder is a Quadlet of the runtime image (SDLC #1241): what it must keep is
# the ordering -- both datasets and the decrypt before it, both gateways after it,
# which is the only reason it exists as its own unit -- and the uid and mount set
# that let it chown what it writes.
@test "the seed quadlet orders the datasets before the gateways and runs as root" {
  grep -qE '^Requires=.*zfs-ready@state-agent-local\.service.*zfs-ready@state-agent-general\.service' "$seed_quadlet" &&
    grep -qE '^After=.*sops-decrypt\.service' "$seed_quadlet" &&
    grep -qxF 'Before=agent-local.service agent-general.service' "$seed_quadlet" &&
    grep -qxF 'Type=oneshot' "$seed_quadlet" &&
    grep -qxF 'RemainAfterExit=yes' "$seed_quadlet" &&
    grep -qxF 'Volume=/var/lib/agent/local:/var/lib/agent/local:rw' "$seed_quadlet" &&
    grep -qxF 'Volume=/var/lib/agent/general:/var/lib/agent/general:rw' "$seed_quadlet" &&
    grep -qxF 'Volume=/run/homelab/secrets:/run/homelab/secrets:ro' "$seed_quadlet" &&
    grep -qxF 'ReadOnly=true' "$seed_quadlet" &&
    # No User=: the seed chowns to 1000:1000.
    ! grep -q '^User=' "$seed_quadlet"
}

# Everything dropped, then exactly what a chown, a chmod after it and a write into
# someone else's directory need. Anything more is a capability the seed does not
# use; anything less fails the seed on a dataset it does not own.
@test "the seed quadlet keeps only the capabilities its chowns need" {
  assert_equal "$(grep '^DropCapability=' "$seed_quadlet")" 'DropCapability=ALL'
  assert_equal "$(grep '^AddCapability=' "$seed_quadlet" | sort | paste -sd' ')" \
    'AddCapability=CHOWN AddCapability=DAC_OVERRIDE AddCapability=FOWNER'
}

@test "the runtime image ships the seeder and the extension ships its quadlet" {
  grep -qF 'hosts/server/scripts/agent-config-seed.sh /usr/libexec/agent-config-seed' \
    images/agent-runtime/Containerfile &&
    ! grep -qF 'agent-config' hosts/server/Containerfile
  awk -F'\t' '!/^[[:space:]]*(#|$)/ { print $2 }' hosts/server/sysext/payload.tsv |
    grep -qxF -- '/usr/share/containers/systemd/agent-config.container'
}

# shellcheck disable=SC2016  # the matched text is the seed script's own source line
@test "the seed unit is idempotent and keeps the password owner-only" {
  grep -qF 'chmod 0600 "$config"' "$seed_script" &&
    grep -qF 'cp -n "$template" "$config"' "$seed_script"
}

@test "no unit mounts a sources view or the replica tree, and the seed creates neither" {
  # Both surfaces are deleted (design #1204, SDLC #1212): a feed is the only copy
  # of an API source, and a file source is read where it lives. Nothing mounts a
  # `sources/` view or a `replica/` store, and the seed -- which creates every
  # directory a unit mounts with `:z`, because a collector's root is read-only and
  # Podman refuses a missing host path -- creates neither directory either. This
  # is the tripwire: re-adding either one to a unit or to the seed fails here.
  run grep -rqE -- '/var/lib/agent/local/(sources|replica)' hosts/server/units/
  assert_failure
  run grep -qF '"$home/sources"' "$seed_script"
  assert_failure
  run grep -qF '"$home/replica"' "$seed_script"
  assert_failure
}

# A bind source podman has to create would land root-owned inside a dataset owned
# by uid 1000, so the seed unit creates the derived-index directory at the
# container's uid -- on the personal side only, where the collectors write.
# shellcheck disable=SC2016  # the matched text is the seed script's own source line
@test "the seed unit creates the personal index directory at the container uid" {
  grep -qF 'if [[ $state == local ]]; then' "$seed_script" &&
    grep -qF 'install -d -o 1000 -g 1000 -m 0750 "$home/index"' "$seed_script"
}

# The image is ours, so the runtime the Quadlets start is delivered by the image
# build rather than by a mount. The units carry no absolute program path (the
# image's entrypoint is the program), which is why the generic delivery loop
# below has nothing to check for them.
@test "the nanobot image ships the pinned runtime as its entrypoint" {
  grep -qF "nanobot-ai==0.4.2" images/nanobot/Containerfile &&
    grep -qxF 'ENTRYPOINT ["/opt/nanobot/bin/nanobot"]' images/nanobot/Containerfile
}

# The image split: `gh` is the machine user, `sdlc` is smores56, and git pushes
# with the machine user's credential. The wrappers read mounted files, so the
# gateway environment never holds either token.
@test "the nanobot image ships gh, the sdlc CLI and the identity wrappers" {
  grep -qxF '      gh \' images/nanobot/Containerfile &&
    test -f images/nanobot/sdlc/sdlc_issues.py &&
    grep -qF 'COPY images/nanobot/sdlc /opt/sdlc' images/nanobot/Containerfile &&
    grep -qF 'COPY images/nanobot/bin/gh /usr/local/bin/gh' images/nanobot/Containerfile &&
    grep -qF 'COPY images/nanobot/bin/sdlc /usr/local/bin/sdlc' images/nanobot/Containerfile &&
    grep -qF 'COPY images/nanobot/bin/agent-git-credential /usr/local/bin/agent-git-credential' images/nanobot/Containerfile &&
    grep -qF "credential.https://github.com.helper '!/usr/local/bin/agent-git-credential'" images/nanobot/Containerfile &&
    grep -qF "user.email 'smores56-agent@users.noreply.github.com'" images/nanobot/Containerfile
}

@test "the sdlc wrapper always selects the sdlc token" {
  grep -qF 'SDLC_GH_TOKEN_FILE:-/run/secrets/sdlc-github-token' images/nanobot/bin/sdlc &&
    grep -qF 'exec python3 /opt/sdlc/sdlc_issues.py "$@"' images/nanobot/bin/sdlc
}

@test "the gh wrapper keeps an existing token and otherwise reads the machine token" {
  grep -qF 'if [ -z "${GH_TOKEN:-}" ]; then' images/nanobot/bin/gh &&
    grep -qF 'GH_TOKEN_FILE:-/run/secrets/agent-machine-github-token' images/nanobot/bin/gh &&
    grep -qF 'exec /usr/bin/gh "$@"' images/nanobot/bin/gh
}

# nanobot discovers `$workspace/skills`; the seed copies the vendored tree once
# so an agent edit survives a reboot and a skill change is a deliberate re-copy.
@test "the seed copies the vendored skills into the general workspace" {
  test -d hosts/server/rootfs/usr/share/homelab/agent/skills/sdlc &&
    grep -qF 'if [[ $state == general ]]; then' "$seed_script" &&
    grep -qF 'if [[ -d $template_dir/skills ]]; then' "$seed_script" &&
    grep -qF 'cp -rn "$template_dir/skills/." "$home/workspace/skills/"' "$seed_script" &&
    grep -qF 'chown -R 1000:1000 "$home/workspace/skills"' "$seed_script"
}

@test "each agent unit runs the nanobot gateway against its dataset" {
  local q
  for q in "$agent_local" "$agent_general"; do
    grep -qxF 'Exec=--home /opt/data gateway --foreground' "$q" &&
      grep -qxF 'Environment=HOME=/opt/data' "$q" &&
      grep -q '^Volume=/var/lib/agent/' "$q" || return 1
  done
}

@test "each agent publishes its WebUI on the Serve route's port" {
  grep -qxF 'PublishPort=127.0.0.1:18008:8765' "$agent_local" &&
    grep -qxF 'PublishPort=127.0.0.1:18007:8765' "$agent_general"
}

# 12. Code delivery. A Quadlet hands `Exec=`/`Entrypoint=` a program that has to
#     exist inside the container's own filesystem. The agent-runtime image is ours
#     now (images/agent-runtime/Containerfile), so a path is delivered when that
#     image installs it, when a Volume= or Secret= puts it there, or when it is one
#     of the interpreters every image carries. agent-proxy once shipped
#     `Exec=/usr/libexec/agent-proxy` with neither a mount nor the program, and
#     python3 started against a path that was not there -- this is the assertion
#     that would have caught it.

volume_container_paths() { # quadlet
  sed -n 's|^Volume=[^:]*:\([^:]*\).*|\1|p' "$1"
}
secret_targets() { # quadlet
  sed -n 's/^Secret=.*target=\([^,]*\).*/\1/p' "$1"
}

covered_by_volume() { # quadlet path
  local container_path
  while IFS= read -r container_path; do
    if [[ -z $container_path ]]; then
      continue
    fi
    if [[ $2 == "$container_path" || $2 == "$container_path"/* ]]; then
      return 0
    fi
  done < <(volume_container_paths "$1")
  return 1
}

covered_by_secret() { # quadlet path
  local target
  while IFS= read -r target; do
    if [[ -n $target && $2 == "$target" ]]; then
      return 0
    fi
  done < <(secret_targets "$1")
  return 1
}

delivers() { # quadlet path
  local q=$1 path=$2 accounted=0 interpreter
  for interpreter in "${image_interpreters[@]}"; do
    if [[ $path == "$interpreter" ]]; then
      accounted=1
    fi
  done
  if ((!accounted)) && baked_by_runtime_image "$path"; then
    accounted=1
  fi
  if ((!accounted)) && covered_by_volume "$q" "$path"; then
    accounted=1
  fi
  if ((!accounted)) && covered_by_secret "$q" "$path"; then
    accounted=1
  fi
  if ((accounted)); then
    return 0
  fi
  printf '%s is neither in the runtime image nor in a Volume=/Secret= of %s\n' "$path" "$q" >&2
  return 1
}

for _q in "${app_quadlets[@]}"; do
  _seen=' '
  while IFS= read -r _line; do
    case $_line in
      Exec=* | Entrypoint=*) ;;
      *) continue ;;
    esac
    for _path in ${_line#*=}; do
      if [[ ! $_path =~ ^/[A-Za-z0-9._/-]+$ ]]; then
        continue
      fi
      case $_seen in
        *" $_path "*) continue ;;
      esac
      _seen="$_seen$_path "
      registered "$_q delivers $_path" delivers "$_q" "$_path"
    done
  done <"$_q"
done
unset _q _line _path _seen

# The collectors run the same package through a plain podman unit, where the
# environment is a podman argument rather than Quadlet's Environment=. The rule
# above covered only the Quadlet, so both collectors shipped a PYTHONPATH one
# directory too high and could not import data_plane at all — the image puts the
# package under /usr/lib/data-plane/python. Since SDLC #1021 the collectors' half of
# this is one definition in their template, which every stage then names.
@test "the collector units name the package root in PYTHONPATH" {
  local u
  for u in hosts/server/units/systemd/agent-collect@.service \
    hosts/server/units/systemd/agent-mail-stream.service; do
    if ! grep -qF -- '--env PYTHONPATH=/usr/lib/data-plane/python:/usr/lib/data-plane' "$u"; then
      printf '%s\n' "$(grep -F -- '--env PYTHONPATH=' "$u" || true)" >&2
      return 1
    fi
  done
}
