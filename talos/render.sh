#!/usr/bin/env bash
# Render Talos machine configs for the cluster.
#
# Usage: render.sh <secrets.yaml> <hardware.yaml> <outdir> [node...]
#
# Reads the Talos version from talos/versions.yaml, the schematic version pin
# from talos/schematic.yaml, and the per-node disk identifiers and Gatus push
# tokens from the hardware file. Writes mode-600 rendered files into a mode-700 outdir outside
# the git repository and validates each node config with
# `talosctl validate --mode metal --strict`. Never contacts a cluster.
set -euo pipefail
umask 077

die() { printf 'render.sh: error: %s\n' "$*" >&2; exit 1; }
usage() { printf 'usage: %s <secrets.yaml> <hardware.yaml> <outdir> [node...]\n' "${0##*/}" >&2; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
PATCH_DIR="$SCRIPT_DIR/patches"
NODE_DIR="$SCRIPT_DIR/nodes"
VERSIONS_FILE="$SCRIPT_DIR/versions.yaml"
SCHEMATIC_FILE="$SCRIPT_DIR/schematic.yaml"

ALL_NODES=(controlplane1 controlplane2 controlplane3 worker1 worker2 worker3)
CP_NODES=(controlplane1 controlplane2 controlplane3)

# Live Kubernetes apiserver version; not Renovate-tracked because the kubelet
# must never be newer than the running apiservers and the repo's 1.37.4 is not
# rolled out yet.
LIVE_K8S_VERSION="${LIVE_K8S_VERSION:-v1.37.3}"

# Content-derived Factory schematic ID and SHA-256 of talos/schematic.yaml;
# update both together when the schematic changes.
SCHEMATIC_ID="0627075520d24e6a0ab6d09638e369e22374406e3f4ac8b9992d1aa3b1b2cc65"
SCHEMATIC_SHA256="77ef3553e3b0378b1fec760de44958df76232db519aeb613ec1fabdcdbe9ac87"

# Nodes that receive the Layer2VIPConfig; set VIP_NODES when re-rendering after
# the VIP handover.
VIP_NODES="${VIP_NODES:-controlplane3}"

TALOSCTL="${TALOSCTL:-talosctl}"
PYTHON=/usr/bin/python3

[[ $# -ge 3 ]] || { usage; die "missing arguments"; }
SECRETS="$1"
HARDWARE_FILE="$2"
OUTDIR="$3"
shift 3
if (( $# == 0 )); then
  NODES=("${ALL_NODES[@]}")
else
  NODES=("$@")
fi

for node in "${NODES[@]}"; do
  case " ${ALL_NODES[*]} " in
    *" $node "*) ;;
    *) die "unknown node: $node (known nodes: ${ALL_NODES[*]})" ;;
  esac
done
for node in $VIP_NODES; do
  case " ${ALL_NODES[*]} " in
    *" $node "*) ;;
    *) die "unknown node in VIP_NODES: $node" ;;
  esac
done

[[ -f "$SCHEMATIC_FILE" ]] || die "missing schematic file: $SCHEMATIC_FILE"
schematic_sha256="$(sha256sum -- "$SCHEMATIC_FILE" | awk '{print $1}')"
[[ "$schematic_sha256" == "$SCHEMATIC_SHA256" ]] ||
  die "talos/schematic.yaml sha256 $schematic_sha256 does not match pinned schematic ID $SCHEMATIC_ID (expected $SCHEMATIC_SHA256)"

command -v "$TALOSCTL" >/dev/null 2>&1 ||
  die "talosctl not found: $TALOSCTL (set TALOSCTL=/path/to/talosctl)"

TALOS_VERSION="$("$PYTHON" - "$VERSIONS_FILE" <<'PY'
import sys
import yaml

with open(sys.argv[1], encoding="utf-8") as fh:
    data = yaml.safe_load(fh) or {}
version = data.get("talos_version")
if not isinstance(version, str) or not version:
    sys.exit(f"{sys.argv[1]}: missing talos_version")
print(version)
PY
)" || die "could not read talos_version from $VERSIONS_FILE"

client_version="$("$TALOSCTL" version --client 2>/dev/null |
  awk '/^[[:space:]]*Tag:/ { print $2; exit }')"
[[ -n "$client_version" ]] ||
  die "could not determine talosctl client version from $TALOSCTL"
[[ "$client_version" == "$TALOS_VERSION" ]] ||
  die "talosctl client $client_version does not match talos_version $TALOS_VERSION from $VERSIONS_FILE (set TALOSCTL to the matching binary)"

# Rendered configs contain keys: refuse an outdir inside the git repository.
REPO_REAL="$(realpath -m -- "$REPO_ROOT")"
OUT_REAL="$(realpath -m -- "$OUTDIR")"
if [[ "$OUT_REAL" == "$REPO_REAL" || "$OUT_REAL" == "$REPO_REAL"/* ]]; then
  die "refusing outdir inside the git repository: $OUTDIR (resolved: $OUT_REAL)"
fi

mkdir -p -- "$OUTDIR"
chmod 700 -- "$OUTDIR"
TMP=""
cleanup() { [[ -n "$TMP" && -d "$TMP" ]] && rm -rf -- "$TMP"; }
trap cleanup EXIT
TMP="$(mktemp -d "$OUTDIR/.render.XXXXXX")"
chmod 700 -- "$TMP"
mkdir -p "$TMP/nodes" "$TMP/generated" "$TMP/validated"
chmod 700 "$TMP/nodes" "$TMP/generated" "$TMP/validated"

# Substitute the install-disk selector and the Gatus push token from the hardware
# file into the node patches; fail on missing node entries or values.
"$PYTHON" - "$HARDWARE_FILE" "$NODE_DIR" "$TMP/nodes" "$PATCH_DIR/heartbeat.yaml" "${NODES[@]}" <<'PY'
import json
import os
import re
import sys
import yaml

hw_path = sys.argv[1]
node_dir = sys.argv[2]
out_dir = sys.argv[3]
heartbeat_file = sys.argv[4]
nodes = sys.argv[5:]

with open(heartbeat_file, encoding="utf-8") as fh:
    heartbeat = fh.read()
for placeholder in ("__GATUS_NODE__", "__GATUS_PUSH_TOKEN__"):
    if heartbeat.count(placeholder) != 1:
        sys.exit(f"{heartbeat_file}: expected exactly one {placeholder} placeholder")

with open(hw_path, encoding="utf-8") as fh:
    data = yaml.safe_load(fh) or {}
root = data.get("nodes") if isinstance(data, dict) else None
if not isinstance(root, dict):
    sys.exit(f"{hw_path}: missing top-level 'nodes' mapping")

for node in nodes:
    entry = root.get(node)
    if not isinstance(entry, dict):
        sys.exit(f"{hw_path}: missing node {node!r} under nodes")
    disk = entry.get("installDisk")
    if not isinstance(disk, dict):
        sys.exit(f"{hw_path}: node {node} has no installDisk mapping")
    values = {}
    for field in ("serial", "wwid", "byId"):
        value = disk.get(field)
        if not isinstance(value, str) or not value.strip():
            sys.exit(f"{hw_path}: node {node} is missing installDisk.{field}")
        values[field] = value
    selector = (
        f'disk.serial == {json.dumps(values["serial"])} || '
        f'disk.wwid == {json.dumps(values["wwid"])} || '
        f'{json.dumps(values["byId"])} in disk.symlinks'
    )
    node_file = os.path.join(node_dir, f"{node}.yaml")
    with open(node_file, encoding="utf-8") as fh:
        text = fh.read()
    token = "'__INSTALL_DISK_MATCH__'"
    count = text.count(token)
    if count != 1:
        sys.exit(f"{node_file}: expected exactly one {token} placeholder, found {count}")
    text = text.replace(token, "'" + selector + "'")
    out_path = os.path.join(out_dir, f"{node}.yaml")
    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write(text)
    os.chmod(out_path, 0o600)

    push_token = entry.get("gatusPushToken")
    if not isinstance(push_token, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", push_token):
        sys.exit(f"{hw_path}: node {node} has no valid gatusPushToken")
    # Gatus names the nodes controlplane-1, worker-1, ...
    text = heartbeat.replace("__GATUS_NODE__", re.sub(r"(\d+)$", r"-\1", node))
    text = text.replace("__GATUS_PUSH_TOKEN__", push_token)
    out_path = os.path.join(out_dir, f"{node}-heartbeat.yaml")
    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write(text)
    os.chmod(out_path, 0o600)
PY

K8S_VERSION="${LIVE_K8S_VERSION#v}"
INSTALLER_IMAGE="factory.talos.dev/metal-installer-secureboot/$SCHEMATIC_ID:$TALOS_VERSION"

"$TALOSCTL" gen config kubernetes https://192.168.1.210:6443 \
  --with-secrets "$SECRETS" \
  --kubernetes-version "$K8S_VERSION" \
  --install-image "$INSTALLER_IMAGE" \
  --install-disk /dev/sda \
  --with-docs=false \
  --with-examples=false \
  --output-types controlplane,worker \
  --output-dir "$TMP/generated" \
  --force >/dev/null

chmod 600 "$TMP/generated/controlplane.yaml" "$TMP/generated/worker.yaml"

is_cp() {
  local node="$1" cp
  for cp in "${CP_NODES[@]}"; do
    [[ "$cp" == "$node" ]] && return 0
  done
  return 1
}

is_vip() {
  local node="$1" vip
  for vip in $VIP_NODES; do
    [[ "$vip" == "$node" ]] && return 0
  done
  return 1
}

for node in "${NODES[@]}"; do
  if is_cp "$node"; then
    role=controlplane
  else
    role=worker
  fi
  patches=("$PATCH_DIR/common.yaml")
  if is_cp "$node"; then
    patches+=(
      "$PATCH_DIR/controlplane.yaml"
      "$PATCH_DIR/kube-proxy.yaml"
      "$PATCH_DIR/pinniped-anon.yaml"
      "$PATCH_DIR/tuppr-api-access.yaml"
    )
  fi
  patches+=(
    "$PATCH_DIR/resolver.yaml"
    "$PATCH_DIR/timesync.yaml"
    "$PATCH_DIR/discovery-off.yaml"
  )
  if is_vip "$node"; then
    patches+=("$PATCH_DIR/vip.yaml")
  fi
  patches+=("$TMP/nodes/$node.yaml" "$TMP/nodes/$node-heartbeat.yaml")
  if [[ "$node" == worker1 ]]; then
    patches+=("$PATCH_DIR/worker1-nic.yaml")
  fi

  cur="$TMP/generated/$role.yaml"
  i=0
  for patch in "${patches[@]}"; do
    next="$TMP/step-$node-$i.yaml"
    "$TALOSCTL" machineconfig patch "$cur" --patch "@$patch" -o "$next" ||
      die "machineconfig patch failed for $node: $patch"
    chmod 600 "$next"
    cur="$next"
    i=$((i + 1))
  done

  out="$TMP/validated/$node.yaml"
  cp -- "$cur" "$out"
  chmod 600 "$out"
  if ! "$TALOSCTL" validate --config "$out" --mode metal --strict; then
    die "talosctl validate --mode metal --strict failed for $node"
  fi
done

for node in "${NODES[@]}"; do
  install -m 600 -- "$TMP/validated/$node.yaml" "$OUTDIR/$node.yaml" ||
    die "could not install $OUTDIR/$node.yaml"
  printf 'rendered %s\n' "$OUTDIR/$node.yaml"
done

printf 'talos=%s kubernetes=%s schematic=%s installer=%s\n' \
  "$TALOS_VERSION" "$LIVE_K8S_VERSION" "$SCHEMATIC_ID" "$INSTALLER_IMAGE"
