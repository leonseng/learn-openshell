#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(dirname "$SCRIPT_DIR")"
CLUSTER_NAME="openshell-lab"
SANDBOX_NAMESPACE="sandboxes"
GATEWAY_NAME="k3d-lab"
GATEWAY_URL="http://127.0.0.1:8080"
AGENT_SANDBOX_MANIFEST="https://github.com/kubernetes-sigs/agent-sandbox/releases/latest/download/sandbox.yaml"
OPENSHELL_CHART="oci://ghcr.io/nvidia/openshell/helm-chart"

echo "============================================================"
echo " Installing Agent Sandbox CRDs, NVIDIA OpenShell & Mock Targets"
echo "============================================================"

if ! kubectl cluster-info >/dev/null 2>&1; then
  echo "[ERROR] Cannot reach Kubernetes cluster. Run ./scripts/01-setup-k3d.sh first."
  exit 1
fi

echo ""
echo "1. Installing kubernetes-sigs/agent-sandbox CRDs and controller..."
kubectl apply -f "$AGENT_SANDBOX_MANIFEST"
echo "   Verifying Agent Sandbox CRDs..."
kubectl get crd | grep -E "agents\.x-k8s\.io"
echo "   Waiting for agent-sandbox controller rollout..."
kubectl wait --for=condition=Available deployment --all -n agent-sandbox-system --timeout=120s 2>/dev/null || \
  kubectl get pods -A | grep -i sandbox || true

echo ""
echo "2. Creating dedicated sandbox namespace '$SANDBOX_NAMESPACE' & installing OpenShell Gateway via Helm..."
kubectl create namespace "$SANDBOX_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install openshell "$OPENSHELL_CHART" \
  --namespace openshell \
  --create-namespace \
  --values "$LAB_DIR/cluster/openshell-values.yaml" \
  --wait \
  --timeout 5m

echo "   Inspecting OpenShell Gateway (namespace 'openshell') and sandbox prerequisites (namespace '$SANDBOX_NAMESPACE')..."
kubectl get statefulset,pods,svc -n openshell
kubectl get serviceaccount,networkpolicy -n "$SANDBOX_NAMESPACE"

echo ""
echo "3. Building & importing local demo agent image (curl + python3)..."
NODE_ARCH="$(kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}')"
docker build --platform "linux/${NODE_ARCH}" -t demo-agent:local \
  -f "$LAB_DIR/cluster/Dockerfile.agent" "$LAB_DIR/cluster"
k3d image import demo-agent:local -c "$CLUSTER_NAME"

echo ""
echo "4. Deploying self-contained in-cluster mock services (upstream)..."
kubectl apply -f "$LAB_DIR/cluster/mock-services.yaml"
kubectl rollout status deployment/mock-api -n upstream --timeout=120s
kubectl rollout status deployment/mock-llm -n upstream --timeout=120s
kubectl get pods,svc -n upstream

echo ""
echo "5. Registering k3d OpenShell Gateway ($GATEWAY_URL) with openshell CLI..."
if command -v openshell >/dev/null 2>&1; then
  openshell gateway remove "$GATEWAY_NAME" 2>/dev/null || true
  openshell gateway add "$GATEWAY_URL" --local --name "$GATEWAY_NAME"
  openshell gateway select "$GATEWAY_NAME"
  echo ""
  echo "   Verifying CLI <-> Gateway connectivity..."
  openshell status
  echo ""
  echo "   Enabling gateway-global OCSF JSON logging..."
  openshell settings set --global --key ocsf_json_enabled --value true --yes 2>/dev/null || \
    openshell settings set --global --key ocsf_json_enabled --value true || true
else
  echo "   [WARN] 'openshell' CLI not found on PATH."
  echo "          Install it from https://docs.nvidia.com/openshell/, then run:"
  echo "          openshell gateway add $GATEWAY_URL --local --name $GATEWAY_NAME"
  echo "          openshell gateway select $GATEWAY_NAME"
fi

echo ""
echo "Setup complete! Gateway is exposed directly at $GATEWAY_URL via k3d LoadBalancer."
