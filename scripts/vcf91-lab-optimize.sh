#!/bin/bash
# =============================================================================
# VCF 9.1 Lab Optimization Script
# =============================================================================
# Description : Reduces VCF 9.1 management cluster resource consumption
#               for lab/testing use only.
# Author      : AliWareIT
# WARNING     : NOT FOR PRODUCTION USE
# =============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# CONFIGURATION — adjust these values for your environment
# ------------------------------------------------------------------------------
CLUSTER_NAME="vcfmgtsr01a"
NAMESPACE="vmsp-platform"
WORKER_REPLICAS=3          # desired number of workers
WORKER_CPUS=8              # vCPU per worker
WORKER_MEMORY=16384        # RAM per worker in MiB (16GB)
WORKER_DISK=100            # Disk in GB

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
NC='\033[0m' # No Color

# ------------------------------------------------------------------------------
# HELPER FUNCTIONS
# ------------------------------------------------------------------------------
log()    { echo -e "${BLUE}[INFO]${NC}  $1"; }
ok()     { echo -e "${GREEN}[OK]${NC}    $1"; }
warn()   { echo -e "${YELLOW}[WARN]${NC}  $1"; }
error()  { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }
section(){ echo -e "\n${BLUE}======================================================${NC}"; \
           echo -e "${BLUE} $1${NC}"; \
           echo -e "${BLUE}======================================================${NC}"; }

confirm() {
  read -r -p "$(echo -e "${YELLOW}[?]${NC} $1 [y/N] ")" response
  [[ "$response" =~ ^[Yy]$ ]] || { warn "Skipped."; return 1; }
}

wait_for_deployment() {
  local name=$1
  local ns=$2
  local timeout=${3:-300}
  log "Waiting for deployment $name to be ready..."
  kubectl rollout status deployment "$name" -n "$ns" --timeout="${timeout}s" && \
    ok "Deployment $name is ready." || \
    warn "Deployment $name did not become ready in time."
}

# ------------------------------------------------------------------------------
# PRE-FLIGHT CHECKS
# ------------------------------------------------------------------------------
section "PRE-FLIGHT CHECKS"

log "Checking kubectl is available..."
command -v kubectl &>/dev/null || error "kubectl not found in PATH"
ok "kubectl found"

log "Checking cluster connectivity..."
kubectl get nodes &>/dev/null || error "Cannot connect to cluster. Check kubeconfig."
ok "Cluster reachable"

log "Checking cluster name..."
kubectl get cluster "$CLUSTER_NAME" -n "$NAMESPACE" &>/dev/null || \
  error "Cluster $CLUSTER_NAME not found in namespace $NAMESPACE"
ok "Cluster $CLUSTER_NAME found"

log "Checking MachineDeployment..."
MD_NAME=$(kubectl get machinedeployment -n "$NAMESPACE" \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) || \
  error "No MachineDeployment found in $NAMESPACE"
ok "MachineDeployment found: $MD_NAME"

echo ""
warn "WARNING: This script is for LAB USE ONLY."
warn "         Do NOT run this on a production VCF environment."
echo ""
confirm "Do you want to proceed with lab optimization?" || exit 0

# ------------------------------------------------------------------------------
# PHASE 1 — SUSPEND HELMRELEASES (prevent reconciliation)
# ------------------------------------------------------------------------------
section "PHASE 1 — Suspending HelmReleases"

log "Suspending vmsp-cluster HelmRelease..."
kubectl patch helmrelease "vmsp-cluster-${CLUSTER_NAME}" \
  -n "$NAMESPACE" \
  --type=merge \
  -p '{"spec":{"suspend":true}}' && \
  ok "vmsp-cluster-${CLUSTER_NAME} suspended" || \
  warn "Could not suspend vmsp-cluster HelmRelease (may not exist yet)"

log "Suspending cluster-autoscaler HelmRelease..."
kubectl patch helmrelease cluster-autoscaler \
  -n "$NAMESPACE" \
  --type=merge \
  -p '{"spec":{"suspend":true}}' && \
  ok "cluster-autoscaler HelmRelease suspended" || \
  warn "Could not suspend cluster-autoscaler HelmRelease"

# ------------------------------------------------------------------------------
# PHASE 2 — DISABLE AUTOSCALER
# ------------------------------------------------------------------------------
section "PHASE 2 — Disabling Autoscaler"

log "Scaling down cluster-autoscaler deployment..."
kubectl scale deployment cluster-autoscaler-clusterapi-cluster-autoscaler \
  -n "$NAMESPACE" --replicas=0 && \
  ok "Autoscaler scaled to 0" || \
  warn "Could not scale autoscaler (may not be running)"

# ------------------------------------------------------------------------------
# PHASE 3 — PATCH PACKAGEDEPLOYMENT
# ------------------------------------------------------------------------------
section "PHASE 3 — Patching PackageDeployment"

log "Current PackageDeployment worker config:"
kubectl get packagedeployment vmsp-platform -n "$NAMESPACE" -o yaml | \
  grep -A5 "worker:" || true

log "Patching PackageDeployment minReplicas to ${WORKER_REPLICAS}..."
# Use a Python inline patch since jq/yq may not be available
kubectl get packagedeployment vmsp-platform -n "$NAMESPACE" -o json | \
  python3 -c "
import json, sys
obj = json.load(sys.stdin)
# Navigate to worker config and patch
values = obj['spec']['values']
if 'cluster' in values and 'worker' in values['cluster']:
    values['cluster']['worker']['minReplicas'] = ${WORKER_REPLICAS}
    values['cluster']['worker']['size'] = 'medium'
    print(json.dumps(obj))
else:
    print(json.dumps(obj))
" | kubectl apply -f - && \
  ok "PackageDeployment patched" || \
  warn "Could not patch PackageDeployment automatically — patch manually"

# ------------------------------------------------------------------------------
# PHASE 4 — PATCH CLUSTER TOPOLOGY (CPU/RAM/Replicas)
# ------------------------------------------------------------------------------
section "PHASE 4 — Patching Cluster Topology"

log "Checking for autoscaler annotations on cluster object..."
HAS_ANNOTATIONS=$(kubectl get cluster "$CLUSTER_NAME" -n "$NAMESPACE" -o json | \
  python3 -c "
import json, sys
obj = json.load(sys.stdin)
try:
  md = obj['spec']['topology']['workers']['machineDeployments'][0]
  annotations = md.get('metadata', {}).get('annotations', {})
  has_min = 'cluster.x-k8s.io/cluster-api-autoscaler-node-group-min-size' in annotations
  has_max = 'cluster.x-k8s.io/cluster-api-autoscaler-node-group-max-size' in annotations
  print('true' if has_min or has_max else 'false')
except:
  print('false')
" 2>/dev/null)

if [ "$HAS_ANNOTATIONS" = "true" ]; then
  log "Removing autoscaler annotations from cluster topology..."
  kubectl patch cluster "$CLUSTER_NAME" -n "$NAMESPACE" \
    --type=json \
    -p '[
      {"op":"remove","path":"/spec/topology/workers/machineDeployments/0/metadata/annotations/cluster.x-k8s.io~1cluster-api-autoscaler-node-group-max-size"},
      {"op":"remove","path":"/spec/topology/workers/machineDeployments/0/metadata/annotations/cluster.x-k8s.io~1cluster-api-autoscaler-node-group-min-size"}
    ]' && ok "Autoscaler annotations removed" || warn "Could not remove annotations"
fi

log "Patching cluster topology with new CPU/RAM/replicas..."
kubectl patch cluster "$CLUSTER_NAME" -n "$NAMESPACE" \
  --type=json \
  -p "[
    {\"op\":\"add\",\"path\":\"/spec/topology/workers/machineDeployments/0/replicas\",\"value\":${WORKER_REPLICAS}},
    {\"op\":\"replace\",\"path\":\"/spec/topology/workers/machineDeployments/0/variables/overrides/0/value\",\"value\":${WORKER_CPUS}},
    {\"op\":\"replace\",\"path\":\"/spec/topology/workers/machineDeployments/0/variables/overrides/1/value\",\"value\":${WORKER_MEMORY}}
  ]" && ok "Cluster topology patched" || {
    warn "JSON patch failed — trying merge patch..."
    kubectl patch cluster "$CLUSTER_NAME" -n "$NAMESPACE" \
      --type=merge \
      -p "{
        \"spec\": {
          \"topology\": {
            \"workers\": {
              \"machineDeployments\": [{
                \"class\": \"vsphere-9.1.1865-worker\",
                \"metadata\": {\"annotations\": {}},
                \"name\": \"default\",
                \"replicas\": ${WORKER_REPLICAS},
                \"variables\": {
                  \"overrides\": [
                    {\"name\": \"numCPUs\", \"value\": ${WORKER_CPUS}},
                    {\"name\": \"memoryMiB\", \"value\": ${WORKER_MEMORY}},
                    {\"name\": \"diskGiB\", \"value\": ${WORKER_DISK}}
                  ]
                }
              }]
            }
          }
        }
      }" && ok "Cluster topology patched via merge" || \
      error "Could not patch cluster topology"
  }

# ------------------------------------------------------------------------------
# PHASE 5 — SCALE MACHINEDEPLOYMENT
# ------------------------------------------------------------------------------
section "PHASE 5 — Scaling MachineDeployment to ${WORKER_REPLICAS} workers"

log "Scaling MachineDeployment ${MD_NAME} to ${WORKER_REPLICAS}..."
kubectl scale machinedeployment "$MD_NAME" \
  -n "$NAMESPACE" --replicas="${WORKER_REPLICAS}" && \
  ok "MachineDeployment scaled to ${WORKER_REPLICAS}" || \
  error "Could not scale MachineDeployment"

log "Watching MachineDeployment (30s)..."
timeout 30 kubectl get machinedeployment "$MD_NAME" -n "$NAMESPACE" -w || true

# ------------------------------------------------------------------------------
# PHASE 6 — REDUCE HA CONTROLLER REPLICAS
# ------------------------------------------------------------------------------
section "PHASE 6 — Reducing HA Controller Replicas to 1"

HA_DEPLOYMENTS=(
  "capi-controller-manager"
  "capi-kubeadm-bootstrap-controller-manager"
  "capi-kubeadm-control-plane-controller-manager"
  "capi-ipam-in-cluster-controller-manager"
  "capv-controller-manager"
  "ndc-controller-manager"
  "vmsp-identity"
)

for deploy in "${HA_DEPLOYMENTS[@]}"; do
  if kubectl get deployment "$deploy" -n "$NAMESPACE" &>/dev/null; then
    kubectl scale deployment "$deploy" -n "$NAMESPACE" --replicas=1 && \
      ok "Scaled $deploy → 1" || \
      warn "Could not scale $deploy"
  else
    warn "Deployment $deploy not found, skipping"
  fi
done

# ------------------------------------------------------------------------------
# PHASE 7 — PATCH CONFIGMAPS
# ------------------------------------------------------------------------------
section "PHASE 7 — Patching Management ConfigMaps"

for cm in vmsp-cluster-type-management-small \
          vmsp-cluster-type-management-medium \
          vmsp-cluster-type-management-large; do
  if kubectl get configmap "$cm" -n "$NAMESPACE" &>/dev/null; then
    kubectl patch configmap "$cm" -n "$NAMESPACE" \
      --type=merge \
      -p "{\"data\":{\"cluster.worker.minReplicas\":\"${WORKER_REPLICAS}\"}}" && \
      ok "Patched $cm" || warn "Could not patch $cm"
  else
    warn "ConfigMap $cm not found, skipping"
  fi
done

# ------------------------------------------------------------------------------
# PHASE 8 — FINAL VERIFICATION
# ------------------------------------------------------------------------------
section "PHASE 8 — Final Verification"

log "Waiting 30s for changes to settle..."
sleep 30

log "Node status:"
kubectl get nodes -o wide

echo ""
log "MachineDeployment status:"
kubectl get machinedeployment -n "$NAMESPACE"

echo ""
log "Resource usage:"
kubectl top nodes 2>/dev/null || warn "Metrics server not ready yet"

echo ""
log "Checking for unhealthy pods..."
UNHEALTHY=$(kubectl get pods -A | grep -iE "pending|outofcpu|error|crashloop" || true)
if [ -z "$UNHEALTHY" ]; then
  ok "All pods healthy — no Pending/Error/CrashLoop found"
else
  warn "Some pods are unhealthy:"
  echo "$UNHEALTHY"
fi

echo ""
log "Verifying autoscaler is disabled..."
AUTOSCALER=$(kubectl get pods -n "$NAMESPACE" | grep autoscaler || true)
if [ -z "$AUTOSCALER" ]; then
  ok "Autoscaler is not running"
else
  warn "Autoscaler pod still present:"
  echo "$AUTOSCALER"
fi

echo ""
log "Verifying HelmReleases suspended:"
kubectl get helmrelease -n "$NAMESPACE" | \
  grep -iE "cluster|autoscaler" || true

# ------------------------------------------------------------------------------
# SUMMARY
# ------------------------------------------------------------------------------
section "OPTIMIZATION COMPLETE"

echo -e "${GREEN}"
echo "  Workers      : ${WORKER_REPLICAS} (fixed, no autoscaling)"
echo "  vCPU/worker  : ${WORKER_CPUS}"
echo "  RAM/worker   : $((WORKER_MEMORY / 1024))GB"
echo "  Total vCPU   : $((WORKER_REPLICAS * WORKER_CPUS))"
echo "  Total RAM    : $((WORKER_REPLICAS * WORKER_MEMORY / 1024))GB"
echo "  Autoscaler   : Disabled"
echo "  HA replicas  : Reduced to 1"
echo -e "${NC}"
warn "Remember: unsuspend HelmReleases before any VCF upgrade:"
echo "  kubectl patch helmrelease vmsp-cluster-${CLUSTER_NAME} -n ${NAMESPACE} --type=merge -p '{\"spec\":{\"suspend\":false}}'"
echo "  kubectl patch helmrelease cluster-autoscaler -n ${NAMESPACE} --type=merge -p '{\"spec\":{\"suspend\":false}}'"
echo ""
ok "Done! Check logs above for any warnings that need manual attention."
