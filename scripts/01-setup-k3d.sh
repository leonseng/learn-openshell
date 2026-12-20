#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(dirname "$SCRIPT_DIR")"
CLUSTER_NAME="openshell-lab"
CA_CERT_PATH="${CA_CERT_PATH:-$LAB_DIR/.tmp/corp-ca-bundle.pem}"

echo "============================================================"
echo " Creating local k3d cluster '$CLUSTER_NAME'"
echo "============================================================"

echo ""
if k3d cluster list "$CLUSTER_NAME" >/dev/null 2>&1; then
  echo "Cluster '$CLUSTER_NAME' already exists; ensuring kubeconfig context..."
  k3d kubeconfig merge "$CLUSTER_NAME" --kubeconfig-switch-context >/dev/null
else
  K3D_ARGS=(cluster create --config "$LAB_DIR/cluster/k3d-config.yaml")
  if [ -f "$CA_CERT_PATH" ]; then
    echo "Mounting corporate CA bundle into k3d nodes: $CA_CERT_PATH"
    K3D_ARGS+=(--volume "${CA_CERT_PATH}:/etc/ssl/certs/corporate-ca.crt")
  fi
  k3d "${K3D_ARGS[@]}"
fi

echo ""
echo "Waiting for k3d nodes to be Ready..."
kubectl wait --for=condition=Ready nodes --all --timeout=120s
kubectl get nodes

echo ""
echo "k3d cluster '$CLUSTER_NAME' is ready!"
