#!/usr/bin/env bash
set -euo pipefail

echo "============================================================"
echo " NVIDIA OpenShell k3d Lab — Preflight Check"
echo "============================================================"

fail=0

check_cmd() {
  local cmd="$1"
  local hint="${2:-}"
  if command -v "$cmd" >/dev/null 2>&1; then
    printf "  [OK]   %-12s %s\n" "$cmd" "$(command -v "$cmd")"
  else
    printf "  [MISS] %-12s %s\n" "$cmd" "$hint"
    fail=1
  fi
}

echo ""
echo "1. Checking required CLI tools..."
check_cmd docker "Install Docker Engine / container runtime"
check_cmd k3d "Install k3d (https://k3d.io)"
check_cmd kubectl "Install kubectl (https://kubernetes.io/docs/tasks/tools/)"
check_cmd helm "Install Helm (https://helm.sh)"
check_cmd openshell "Install OpenShell CLI (https://docs.nvidia.com/openshell/)"

echo ""
echo "2. Checking Docker daemon & Linux kernel..."
if docker info >/dev/null 2>&1; then
  docker info --format '  [OK]   Docker {{.ServerVersion}} | Kernel={{.KernelVersion}} | Arch={{.Architecture}}'
else
  echo "  [FAIL] Cannot reach Docker daemon. Start Docker first."
  fail=1
fi

echo ""
echo "3. Checking Linux kernel Landlock LSM availability..."
lsm="$(docker run --rm --privileged alpine:3.21 sh -c \
  'mount -t securityfs securityfs /sys/kernel/security 2>/dev/null || true; cat /sys/kernel/security/lsm 2>/dev/null || true' 2>/dev/null || true)"
if echo "$lsm" | grep -q "landlock"; then
  echo "  [OK]   Active LSMs: $lsm (Landlock hard_requirement supported)"
else
  echo "  [WARN] Could not confirm landlock in /sys/kernel/security/lsm (got: '${lsm:-<empty>}')"
  echo "         If sandbox creation fails, switch landlock.compatibility to best_effort."
fi

echo ""
echo "4. Checking host port 8080 availability..."
if lsof -nP -iTCP:8080 -sTCP:LISTEN >/dev/null 2>&1; then
  echo "  [WARN] Host port 8080 is already listening:"
  lsof -nP -iTCP:8080 -sTCP:LISTEN
  echo "         (Ignore if openshell-lab k3d loadbalancer is already running.)"
else
  echo "  [OK]   Host port 8080 is free."
fi

echo ""
echo "5. Offline policy lint check..."
if command -v openshell >/dev/null 2>&1; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  LAB_DIR="$(dirname "$SCRIPT_DIR")"
  if openshell policy lint "$LAB_DIR/policies/00-invalid-root.yaml" >/dev/null 2>&1; then
    echo "  [FAIL] 00-invalid-root.yaml unexpectedly passed lint!"
    fail=1
  else
    echo "  [OK]   00-invalid-root.yaml correctly rejected by offline linter."
  fi
  for f in "$LAB_DIR"/policies/0[1-5]-*.yaml; do
    if openshell policy lint "$f" >/dev/null 2>&1; then
      echo "  [OK]   $(basename "$f") passed offline lint."
    else
      echo "  [FAIL] $(basename "$f") failed offline lint:"
      openshell policy lint "$f" || true
      fail=1
    fi
  done
fi

echo ""
if [ "$fail" -ne 0 ]; then
  echo "Preflight finished with errors. Resolve missing items above before continuing."
  exit 1
fi
echo "Preflight passed!"
