#!/usr/bin/env bash
# Seed each agent deployment's state dataset from the image, before the agents
# start. Run by agent-config.service; never on its own.
#
# Per deployment (personal -> local, general -> general) this does three things:
#
#   1. copies the image's config template in *once* (`cp -n`), because the
#      runtime and the WebUI rewrite config.json and an operator edits the copy
#      in the dataset, so reconciling the template onto a live deployment at
#      every boot would silently revert both;
#   2. writes the WebUI password into that copy at every boot, from the
#      decrypted `agent-ui-<deployment>-password` secret. nanobot reads the
#      password from `channels.websocket.tokenIssueSecret` and offers no _FILE
#      variant, so the platform owns this one field even though the operator
#      owns the rest of the document;
#   3. creates the collector directories and the hledger projection seed on the
#      personal side.
#
# The password never appears in this script's argv, in an environment variable of
# a child process, or in a log line: it is passed to the renderer on file
# descriptor 3, which no process table shows, and the renderer writes the file
# directly.
set -euo pipefail

secrets_dir=${HOMELAB_SECRETS_DIR:-/run/homelab/secrets}
template_dir=${SMORTRESS_AGENT_TEMPLATE_DIR:-/usr/share/homelab/agent}
agent_root=${SMORTRESS_AGENT_ROOT:-/var/lib/agent}

die() {
  echo "agent-config-seed: $*" >&2
  exit 1
}

# render_platform_fields CONFIG SECRET_FILE STATE < password
# Reconcile the fields the platform owns in a deployment's config.json: the
# WebUI password, the TinyFish MCP entry, the SSRF whitelist that lets the agent
# reach the proxy by container name, and the disabled built-in web tools (the
# MCP server is the search and fetch path on both sides). Everything else is the
# operator's. Atomic replace, so a crash cannot leave a half-written
# config that the next boot would treat as operator-owned.
render_platform_fields() {
  python3 - "$1" "$3" 3<"$2" <<'PY'
import json
import os
import sys
import tempfile

path = sys.argv[1]
state = sys.argv[2]
secret = os.read(3, 1 << 20).decode("utf-8").rstrip("\n")
if not secret:
    raise SystemExit("agent-config-seed: the WebUI password is empty")

with open(path, encoding="utf-8") as handle:
    config = json.load(handle)

websocket = config.setdefault("channels", {}).setdefault("websocket", {})
websocket["tokenIssueSecret"] = secret

# The proxy is attached to both bridges; each deployment resolves it on its own,
# and nanobot's SSRF guard refuses the private address unless the bridge range is
# named. The whole Podman bridge pool is named because the allocator hands out
# the /24s, and pinning one while the others stay dynamic is an ordering bug: a
# bridge can take the pinned /24 before its owner creates its network.
SUBNET = "10.89.0.0/16"
tools = config.setdefault("tools", {})
# The built-in web tools are one switch in nanobot 0.4.2; the MCP server is the
# search and fetch path on both deployments.
tools["web"] = {"enable": False}
tools.setdefault("mcp_servers", {})["tinyfish"] = {
    "type": "streamableHttp",
    "url": "http://tinyfish-proxy:18009/mcp",
    "enabled_tools": ["search", "fetch_content"],
    "tool_timeout": 60,
}
# The media sidecar is the personal deployment's alone: it holds the Immich key
# and the mail password, and the general deployment must never reach it. The
# list is the sidecar's enabled-tools list, reviewed in the Quadlet.
if state == "local":
    tools.setdefault("mcp_servers", {})["agent-media"] = {
        "type": "streamableHttp",
        "url": "http://agent-media:18010/mcp",
        "enabled_tools": [
            "immich_album_list", "immich_album_create", "immich_album_rename",
            "immich_album_delete", "immich_album_add_asset",
            "immich_album_remove_asset", "immich_asset_search",
            "mail_folder_list", "mail_folder_create", "mail_folder_rename",
            "mail_folder_delete",
            "sieve_script_list", "sieve_script_get", "sieve_script_put",
            "calendar_list", "calendar_create", "calendar_rename",
            "calendar_delete", "calendar_event_list", "calendar_event_create",
            "calendar_event_update", "calendar_event_delete",
        ],
        "tool_timeout": 60,
    }
whitelist = tools.get("ssrf_whitelist")
if not isinstance(whitelist, list):
    whitelist = []
tools["ssrf_whitelist"] = sorted(set(whitelist) | {SUBNET})

directory = os.path.dirname(path)
fd, scratch = tempfile.mkstemp(dir=directory, prefix=".config.", text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(config, handle, indent=2)
        handle.write("\n")
    os.replace(scratch, path)
except BaseException:
    os.unlink(scratch)
    raise
PY
}

for spec in personal:local general:general; do
  deployment=${spec%%:*}
  state=${spec##*:}
  home=$agent_root/$state
  config=$home/config.json
  template=$template_dir/$state-config.json
  ui_password=$secrets_dir/agent-ui-$deployment-password.yaml

  # A missing dataset means zfs-ready@state-agent-<deployment> did not run, and the
  # copy would land on the root filesystem: an agent that starts against an empty
  # home that looks configured.
  [[ -d $home ]] || die "$home is missing; zfs-ready@state-agent-$state.service did not run"
  [[ -s $template ]] || die "the image has no config template for $state"
  [[ -s $ui_password ]] || die "$ui_password is missing; sops-decrypt did not produce it"

  cp -n "$template" "$config"
  # The previous runtime kept its gateway key and UI password in these two files.
  # Neither is read any more, and leaving credentials in a restorable dataset is
  # the leak this cutover closes.
  rm -f "$home/.env" "$home/webui.env"
  render_platform_fields "$config" "$ui_password" "$state"
  # The password lives in this file, so only its owner reads it. The agent owns
  # the dataset and therefore the config: in this runtime the WebUI and the
  # agent are one process, so a secret the agent cannot read would be an
  # isolation the process boundary does not provide.
  chown 1000:1000 "$config"
  chmod 0600 "$config"
  echo "agent-config-seed: $state config seeded (WebUI password refreshed)"

  # The source watcher's feed (SDLC #995): the one file the agent reads to learn
  # that a tree changed. Created here because the watcher unit runs with
  # ProtectSystem=strict and a directory Podman or systemd has to create would
  # land root-owned inside a dataset owned by uid 1000 at 0750.
  #
  # `sources/` is not created: nothing publishes a view into it any more -- the
  # mail stream (SDLC #1209) and the finance, browsing and calendar collectors write
  # their feeds under /var/lib/agent/feeds -- and the watcher no longer watches
  # it. A feed's own `state.json` is its change channel (design #1204,
  # docs/agent-data-plane.md).
  install -d -o 1000 -g 1000 -m 0750 "$home/watch"
  # The update checker writes under `$HOME/.nanobot` rather than the selected
  # instance root, and creates only the leaf: without the parents it fails the
  # whole invocation on a fresh dataset.
  install -d -o 1000 -g 1000 -m 0750 "$home/.nanobot" "$home/.nanobot/updates"

  # nanobot discovers skills under `$workspace/skills`, and the workspace is
  # /opt/data/workspace. The phase skills are the general deployment's: the
  # personal side has no GitHub identity and its local model is sized for the
  # data plane. Seed the vendored copy once (`cp -n`) so an agent edit survives
  # a reboot; a platform change to a skill is a re-copy commit, not a silent
  # overwrite of the live agent's copy.
  # The source arrives with the bootc image. A host whose image predates it
  # starts the agent without skills instead of failing the seed; the next boot
  # after the image update copies them.
  if [[ $state == general ]]; then
    if [[ -d $template_dir/skills ]]; then
      install -d -o 1000 -g 1000 -m 0750 "$home/workspace" "$home/workspace/skills"
      cp -rn "$template_dir/skills/." "$home/workspace/skills/"
      chown -R 1000:1000 "$home/workspace/skills"
    fi
  fi

  # The collectors' quarantine and the derived index exist only on the personal
  # side: every raw collector is personal, and the general deployment has no
  # source to collect or index.
  if [[ $state == local ]]; then
    install -d -o 1000 -g 1000 -m 0750 "$home/quarantine"
    install -d -o 1000 -g 1000 -m 0750 "$home/index" "$home/index/hledger"
    # The projection's account mapping belongs to the operator, so it is seeded
    # once and never rewritten: `cp -n` leaves an edited copy alone at every boot,
    # and `{}` means every account renders as `assets:unknown:<id>` until someone
    # maps it. The unit always has a file to read, which is the point.
    cp -n "$template_dir/hledger-accounts.json" "$home/index/hledger/accounts.json"
    chown 1000:1000 "$home/index/hledger/accounts.json"
    # The Sync reader's session and the document it stages beside it. 0700
    # because a copy of the session is a copy of the account's login; the
    # document is replaced on every pass and shares the directory so one mount
    # carries both (agent-collect@sync.service.d/10-collect.conf).
    install -d -o 1000 -g 1000 -m 0700 "$home/quarantine/firefox-sync"
  fi

  echo "agent-config-seed: $state is seeded (config, watch, quarantine, index)"
done
