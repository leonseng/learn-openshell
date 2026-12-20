#!/usr/bin/env bash
set -euo pipefail

CLUSTER_NAME="openshell-lab"
GATEWAY_NAME="k3d-lab"

echo "============================================================"
echo " Tearing down NVIDIA OpenShell k3d Lab"
echo "============================================================"

if command -v openshell >/dev/null 2>&1; then
  echo "1. Removing OpenShell gateway registration '$GATEWAY_NAME' (if present)..."
  openshell gateway remove "$GATEWAY_NAME" 2>/dev/null || true
fi

echo "2. Deleting k3d cluster '$CLUSTER_NAME'..."
if k3d cluster list "$CLUSTER_NAME" >/dev/null 2>&1; then
  k3d cluster delete "$CLUSTER_NAME"
else
  echo "   Cluster '$CLUSTER_NAME' not found (already deleted)."
fi

echo "Teardown complete."
