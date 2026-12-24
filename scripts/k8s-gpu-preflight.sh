#!/usr/bin/env bash
# k8s-gpu-preflight.sh: read-only health check for NVIDIA GPUs on Kubernetes.
#
# Checks kubectl access, GPU nodes, nvidia.com/gpu allocatable vs requested,
# GPU taints, GPU Operator pod health, DCGM Exporter pods and endpoints, and
# pods that are stuck Pending or Terminating on GPU nodes.
#
# It only reads from the cluster (kubectl get). It never changes anything.
#
# Exit codes: 0 = PASS, 1 = WARN (nothing failed, some warnings),
#             2 = FAIL (at least one failure), 3 = usage error or missing tool.
#
# Part of the Kubernetes GPU Cluster & Inference Ops Kit by Minda Shewangizaw.

set -u
set -o pipefail

VERSION="1.0"
OPERATOR_NS="gpu-operator"
CONTEXT=""
SHOW_PODS=0

usage() {
  cat <<'EOF'
Usage: k8s-gpu-preflight.sh [options]

Read-only check of NVIDIA GPU resources on a Kubernetes cluster.

Options:
  -n, --operator-namespace NS   Namespace where the GPU Operator runs (default: gpu-operator)
  -c, --context NAME            kubeconfig context to use (default: current context)
      --show-pods               List every pod that requests GPUs
  -h, --help                    Show this help
  -V, --version                 Show version

Needs: kubectl, jq, and a kubeconfig that can list nodes and pods.

Exit codes: 0 = PASS, 1 = WARN, 2 = FAIL, 3 = usage error or missing tool
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -n|--operator-namespace)
      [ $# -ge 2 ] || { echo "Missing value for $1" >&2; exit 3; }
      OPERATOR_NS="$2"; shift 2 ;;
    -c|--context)
      [ $# -ge 2 ] || { echo "Missing value for $1" >&2; exit 3; }
      CONTEXT="$2"; shift 2 ;;
    --show-pods) SHOW_PODS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -V|--version) echo "k8s-gpu-preflight.sh $VERSION"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 3 ;;
  esac
done

for tool in kubectl jq; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Required tool not found: $tool" >&2
    exit 3
  fi
done

k() {
  if [ -n "$CONTEXT" ]; then
    kubectl --context "$CONTEXT" "$@"
  else
    kubectl "$@"
  fi
}

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$'\033[32m'; C_WARN=$'\033[33m'; C_FAIL=$'\033[31m'; C_INFO=$'\033[36m'; C_OFF=$'\033[0m'
else
  C_PASS=""; C_WARN=""; C_FAIL=""; C_INFO=""; C_OFF=""
fi

N_PASS=0; N_WARN=0; N_FAIL=0
report() {
  local status="$1" check="$2" msg="$3" color=""
  case "$status" in
    PASS) N_PASS=$((N_PASS + 1)); color="$C_PASS" ;;
    WARN) N_WARN=$((N_WARN + 1)); color="$C_WARN" ;;
    FAIL) N_FAIL=$((N_FAIL + 1)); color="$C_FAIL" ;;
    INFO) color="$C_INFO" ;;
  esac
  printf '%s[%-4s]%s %-18s %s\n' "$color" "$status" "$C_OFF" "$check" "$msg"
}

finish() {
  echo "--------------------------------------------------------------"
  local result rc color
  if [ "$N_FAIL" -gt 0 ]; then result="FAIL"; rc=2
  elif [ "$N_WARN" -gt 0 ]; then result="WARN"; rc=1
  else result="PASS"; rc=0
  fi
  color="$C_PASS"
  [ "$result" = "WARN" ] && color="$C_WARN"
  [ "$result" = "FAIL" ] && color="$C_FAIL"
  printf 'Result: %s%s%s (%d fail, %d warn, %d pass)\n' "$color" "$result" "$C_OFF" "$N_FAIL" "$N_WARN" "$N_PASS"
  exit "$rc"
}

CTX_LABEL="${CONTEXT:-$(kubectl config current-context 2>/dev/null || echo default)}"
echo "k8s-gpu-preflight v$VERSION, context: $CTX_LABEL, $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
echo "--------------------------------------------------------------"

# 1. Cluster connectivity
if ! k get --raw=/readyz >/dev/null 2>&1 && ! k get nodes >/dev/null 2>&1; then
  report FAIL kubectl "cannot reach the cluster. Check your kubeconfig and context."
  finish
fi
SERVER_VER=$(k version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion // empty' 2>/dev/null)
report PASS kubectl "connected to the cluster${SERVER_VER:+ (server $SERVER_VER)}"

# 2. Nodes
if ! NODES_JSON=$(k get nodes -o json 2>/dev/null); then
  report FAIL nodes "cannot list nodes (RBAC?)"
  finish
fi
TOTAL_NODES=$(jq '.items | length' <<<"$NODES_JSON")

# GPU nodes: any node with an allocatable resource starting with nvidia.com/
GPU_NODES_JSON=$(jq '[.items[] | select(([.status.allocatable // {} | to_entries[] | select(.key | startswith("nvidia.com/")) | (.value | tonumber? // 0)] | add // 0) > 0)]' <<<"$NODES_JSON")
GPU_NODE_COUNT=$(jq 'length' <<<"$GPU_NODES_JSON")
if [ "$GPU_NODE_COUNT" -eq 0 ]; then
  report FAIL gpu_nodes "no node advertises nvidia.com/* resources ($TOTAL_NODES nodes checked). Is the GPU Operator or device plugin running?"
else
  report PASS gpu_nodes "$GPU_NODE_COUNT of $TOTAL_NODES node(s) advertise NVIDIA GPU resources"
fi

# 3. Node readiness and cordons
if [ "$GPU_NODE_COUNT" -gt 0 ]; then
  NOT_READY=$(jq -r '[.[] | select(([.status.conditions[]? | select(.type == "Ready") | .status] | first) != "True") | .metadata.name] | join(", ")' <<<"$GPU_NODES_JSON")
  UNSCHED=$(jq -r '[.[] | select(.spec.unschedulable == true) | .metadata.name] | join(", ")' <<<"$GPU_NODES_JSON")
  if [ -n "$NOT_READY" ]; then
    report FAIL node_ready "GPU node(s) not Ready: $NOT_READY"
  else
    report PASS node_ready "all GPU nodes are Ready"
  fi
  if [ -n "$UNSCHED" ]; then
    report WARN cordoned "GPU node(s) cordoned (unschedulable): $UNSCHED"
  else
    report PASS cordoned "no GPU nodes are cordoned"
  fi
fi

# 4. Allocatable vs requested GPUs
if ! PODS_JSON=$(k get pods -A -o json 2>/dev/null); then
  report FAIL pods "cannot list pods in all namespaces (RBAC?)"
  PODS_JSON='{"items":[]}'
fi

GPU_REQ_JSON=$(jq '
  def gpu_of(c): [ (c.resources.limits // {}), (c.resources.requests // {}) ]
    | map(to_entries | map(select(.key | startswith("nvidia.com/"))) | map(.value | tonumber? // 0) | add // 0) | max;
  def pod_gpus(p):
    (([p.spec.containers[]? | gpu_of(.)] | add) // 0)
    + (([p.spec.initContainers[]? | gpu_of(.)] | max) // 0);
  [ .items[]
    | select(.status.phase != "Succeeded" and .status.phase != "Failed")
    | {ns: .metadata.namespace, name: .metadata.name, node: (.spec.nodeName // ""),
       phase: .status.phase, gpus: pod_gpus(.),
       deleting: (.metadata.deletionTimestamp != null)}
    | select(.gpus > 0) ]' <<<"$PODS_JSON")

ALLOC=$(jq '[.[] | .status.allocatable["nvidia.com/gpu"] // "0" | tonumber] | add // 0' <<<"$GPU_NODES_JSON")
MIG_ALLOC=$(jq '[.[] | .status.allocatable // {} | to_entries[] | select(.key | startswith("nvidia.com/mig-")) | (.value | tonumber? // 0)] | add // 0' <<<"$GPU_NODES_JSON")
REQUESTED=$(jq '[.[] | select(.node != "") | .gpus] | add // 0' <<<"$GPU_REQ_JSON")
PENDING_GPU=$(jq '[.[] | select(.node == "" and .phase == "Pending")] | length' <<<"$GPU_REQ_JSON")

if [ "$GPU_NODE_COUNT" -gt 0 ]; then
  if [ "$ALLOC" -gt 0 ]; then
    FREE=$((ALLOC - REQUESTED))
    if [ "$REQUESTED" -gt "$ALLOC" ]; then
      report WARN gpu_capacity "pods request $REQUESTED nvidia.com/gpu but only $ALLOC are allocatable (time-slicing or MIG changes can cause this)"
    elif [ "$FREE" -eq 0 ]; then
      report WARN gpu_capacity "$REQUESTED of $ALLOC nvidia.com/gpu requested, 0 free"
    else
      report PASS gpu_capacity "$REQUESTED of $ALLOC nvidia.com/gpu requested, $FREE free"
    fi
  fi
  if [ "$MIG_ALLOC" -gt 0 ]; then
    report INFO mig "nodes advertise $MIG_ALLOC MIG device(s) (nvidia.com/mig-*)"
  fi
  if [ "$ALLOC" -eq 0 ] && [ "$MIG_ALLOC" -eq 0 ]; then
    report WARN gpu_capacity "GPU nodes found, but nvidia.com/gpu allocatable is 0"
  fi
  jq -r '.[] | "       \(.metadata.name): nvidia.com/gpu allocatable=\(.status.allocatable["nvidia.com/gpu"] // "0")"' <<<"$GPU_NODES_JSON"
fi

if [ "$PENDING_GPU" -gt 0 ]; then
  report WARN pending_gpu "$PENDING_GPU GPU pod(s) Pending and not scheduled yet"
  jq -r '.[] | select(.node == "" and .phase == "Pending") | "       \(.ns)/\(.name) wants \(.gpus) GPU(s)"' <<<"$GPU_REQ_JSON"
else
  report PASS pending_gpu "no GPU pods are waiting to be scheduled"
fi

if [ "$SHOW_PODS" -eq 1 ]; then
  jq -r '.[] | "       \(.ns)/\(.name) node=\(if .node == "" then "-" else .node end) gpus=\(.gpus) phase=\(.phase)"' <<<"$GPU_REQ_JSON"
fi

# 5. Taints on GPU nodes
if [ "$GPU_NODE_COUNT" -gt 0 ]; then
  UNTAINTED=$(jq -r '[.[] | select([.spec.taints[]? | select(.effect == "NoSchedule" or .effect == "NoExecute")] | length == 0) | .metadata.name] | join(", ")' <<<"$GPU_NODES_JSON")
  if [ -n "$UNTAINTED" ]; then
    report WARN gpu_taints "GPU node(s) without a NoSchedule taint: $UNTAINTED (CPU-only pods can land there)"
  else
    report PASS gpu_taints "all GPU nodes have a NoSchedule or NoExecute taint"
  fi
fi

# 6. GPU Operator pods
OP_PODS='{"items":[]}'
if k get namespace "$OPERATOR_NS" >/dev/null 2>&1; then
  OP_PODS=$(k get pods -n "$OPERATOR_NS" -o json 2>/dev/null || echo '{"items":[]}')
  OP_TOTAL=$(jq '.items | length' <<<"$OP_PODS")
  OP_BAD=$(jq -r '[.items[]
      | select(.status.phase != "Succeeded")
      | ([.status.containerStatuses[]?.state.waiting.reason] | map(select(. != null)) | unique) as $reasons
      | select(.status.phase != "Running" or ([.status.containerStatuses[]? | .ready] | all) == false)
      | "\(.metadata.name) (\(.status.phase)\(if ($reasons | length) > 0 then ", " + ($reasons | join("/")) else "" end))"]
    | join(", ")' <<<"$OP_PODS")
  OP_RESTARTS=$(jq '[.items[] | .status.containerStatuses[]?.restartCount] | add // 0' <<<"$OP_PODS")
  if [ "$OP_TOTAL" -eq 0 ]; then
    report WARN gpu_operator "namespace $OPERATOR_NS exists but has no pods"
  elif [ -n "$OP_BAD" ]; then
    report FAIL gpu_operator "unhealthy pod(s) in $OPERATOR_NS: $OP_BAD"
  elif [ "$OP_RESTARTS" -gt 10 ]; then
    report WARN gpu_operator "$OP_TOTAL pod(s) running in $OPERATOR_NS, but $OP_RESTARTS container restarts in total"
  else
    report PASS gpu_operator "$OP_TOTAL pod(s) running and ready in $OPERATOR_NS"
  fi
else
  report WARN gpu_operator "namespace $OPERATOR_NS not found. If you installed the operator elsewhere, pass -n <namespace>."
fi

# 7. DCGM Exporter pods and endpoints
DCGM_PODS=$(jq '[.items[] | select(.metadata.name | test("dcgm-exporter"))]' <<<"$OP_PODS")
DCGM_COUNT=$(jq 'length' <<<"$DCGM_PODS")
if [ "$DCGM_COUNT" -eq 0 ]; then
  DCGM_PODS=$(k get pods -A -o json 2>/dev/null | jq '[.items[] | select(.metadata.name | test("dcgm-exporter"))]')
  DCGM_COUNT=$(jq 'length' <<<"$DCGM_PODS")
fi
if [ "$DCGM_COUNT" -eq 0 ]; then
  report WARN dcgm_exporter "no DCGM Exporter pods found (GPU metrics will be missing)"
else
  DCGM_BAD=$(jq '[.[] | select(.status.phase != "Running" or ([.status.containerStatuses[]?.ready] | all) == false)] | length' <<<"$DCGM_PODS")
  if [ "$DCGM_BAD" -gt 0 ]; then
    report FAIL dcgm_exporter "$DCGM_BAD of $DCGM_COUNT DCGM Exporter pod(s) not ready"
  else
    report PASS dcgm_exporter "$DCGM_COUNT DCGM Exporter pod(s) running"
  fi
  EP=$(k get endpoints -A -o json 2>/dev/null | jq '[.items[] | select(.metadata.name | test("dcgm-exporter")) | .subsets[]?.addresses[]?] | length' 2>/dev/null || echo 0)
  if [ "${EP:-0}" -gt 0 ]; then
    report PASS dcgm_endpoints "$EP DCGM Exporter endpoint address(es) ready for scraping"
  else
    report WARN dcgm_endpoints "no ready DCGM Exporter service endpoints found"
  fi
fi

# 8. GPU pods stuck Terminating
STUCK=$(jq -r '[.[] | select(.deleting) | "\(.ns)/\(.name)"] | join(", ")' <<<"$GPU_REQ_JSON")
if [ -n "$STUCK" ]; then
  report WARN terminating "GPU pod(s) stuck Terminating: $STUCK"
else
  report PASS terminating "no GPU pods are stuck Terminating"
fi

finish
