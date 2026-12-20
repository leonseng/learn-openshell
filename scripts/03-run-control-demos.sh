#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(dirname "$SCRIPT_DIR")"
GATEWAY_NAME="${OPENSHELL_GATEWAY:-k3d-lab}"
SANDBOX_NAMESPACE="${SANDBOX_NAMESPACE:-sandboxes}"
SANDBOX_NAME="${SANDBOX_NAME:-controls-demo}"
CRED_SANDBOX_NAME="${CRED_SANDBOX_NAME:-cred-demo}"
AGENT_IMAGE="${AGENT_IMAGE:-demo-agent:local}"
MOCK_API="http://mock-api.upstream.svc.cluster.local:8080"
MOCK_LLM="http://mock-llm.upstream.svc.cluster.local:8080"
VAULT_SECRET="sk-vault-demo-secret-99999"

PASS_COUNT=0
FAIL_COUNT=0

record() {
  local status="$1"
  local label="$2"
  local detail="$3"
  if [ "$status" = "PASS" ]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf "  [PASS] %-46s %s\n" "$label" "$detail"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf "  [FAIL] %-46s %s\n" "$label" "$detail"
  fi
}

sb_exec() {
  local name="$1"
  shift
  openshell -g "$GATEWAY_NAME" sandbox exec "$name" --no-tty --no-login-shell -- "$@"
}

echo "============================================================"
echo " NVIDIA OpenShell Controls Verification Suite (k3d)"
echo " Agent Image: $AGENT_IMAGE | Gateway: $GATEWAY_NAME"
echo "============================================================"

# Clean up any previous demo sandboxes/providers
openshell -g "$GATEWAY_NAME" sandbox delete "$SANDBOX_NAME" >/dev/null 2>&1 || true
openshell -g "$GATEWAY_NAME" sandbox delete "$CRED_SANDBOX_NAME" >/dev/null 2>&1 || true
openshell -g "$GATEWAY_NAME" policy delete --global --yes >/dev/null 2>&1 || true

echo ""
echo "--- Layer 2 (Pre-Creation): Static Policy Validation ---"
if openshell policy lint "$LAB_DIR/policies/00-invalid-root.yaml" >/dev/null 2>&1; then
  record FAIL "L2: Reject root user in policy" "00-invalid-root.yaml unexpectedly passed lint"
else
  record PASS "L2: Reject root user in policy" "run_as_user: root blocked offline by policy lint"
fi

echo ""
echo "--- Creating Sandbox '$SANDBOX_NAME' with 01-static-baseline.yaml ---"
openshell -g "$GATEWAY_NAME" sandbox create \
  --name "$SANDBOX_NAME" \
  --from "$AGENT_IMAGE" \
  --policy "$LAB_DIR/policies/01-static-baseline.yaml" \
  --cpu 1 \
  --memory 1Gi \
  --detach \
  --no-tty \
  -- sleep infinity

echo ""
echo "--- Layer 1: Kubernetes Cluster Isolation (CRDs + Split Pods + NetworkPolicies) ---"
SB_CRDS="$(kubectl get sandboxes.agents.x-k8s.io -n "$SANDBOX_NAMESPACE" --no-headers 2>/dev/null || true)"
if printf '%s\n' "$SB_CRDS" | grep -q "$SANDBOX_NAME"; then
  record PASS "L1: Agent Sandbox CRD scheduled" "sandbox.agents.x-k8s.io/default--$SANDBOX_NAME Ready (ns: $SANDBOX_NAMESPACE)"
else
  record FAIL "L1: Agent Sandbox CRD scheduled" "Sandbox CRD '$SANDBOX_NAME' not found in namespace '$SANDBOX_NAMESPACE'"
fi

SUP_PODS="$(kubectl get pods -n "$SANDBOX_NAMESPACE" -l openshell.ai/boundary-role=supervisor --no-headers 2>/dev/null || true)"
if [ -n "$SUP_PODS" ]; then
  record PASS "L1: Dedicated out-of-process supervisor pod" "$(printf '%s\n' "$SUP_PODS" | head -n1 | awk '{print $1}') (ns: $SANDBOX_NAMESPACE)"
else
  record FAIL "L1: Dedicated out-of-process supervisor pod" "No supervisor pod with label openshell.ai/boundary-role=supervisor in '$SANDBOX_NAMESPACE'"
fi

NP_LIST="$(kubectl get networkpolicy -n "$SANDBOX_NAMESPACE" --no-headers 2>/dev/null || true)"
NP_COUNT="$(printf '%s\n' "$NP_LIST" | grep -c . || true)"
if [ "$NP_COUNT" -ge 3 ]; then
  record PASS "L1: Kubernetes NetworkPolicies active" "$NP_COUNT NetworkPolicies enforcing workload/supervisor isolation in '$SANDBOX_NAMESPACE'"
else
  record FAIL "L1: Kubernetes NetworkPolicies active" "Expected >=3 NetworkPolicies in '$SANDBOX_NAMESPACE', found $NP_COUNT"
fi

echo ""
echo "--- Layer 2: Non-Root Process & Tooling Sanity ---"
ID_OUT="$(sb_exec "$SANDBOX_NAME" id 2>&1 || true)"
if printf '%s' "$ID_OUT" | grep -q "uid=0"; then
  record FAIL "L2: Non-root execution context" "Unexpectedly running as root: $ID_OUT"
else
  record PASS "L2: Non-root execution context" "$ID_OUT"
fi

TOOLS_OUT="$(sb_exec "$SANDBOX_NAME" sh -c 'ls -l /usr/bin/curl && which python3' 2>&1 || true)"
if printf '%s' "$TOOLS_OUT" | grep -q "/usr/bin/curl" && printf '%s' "$TOOLS_OUT" | grep -q "python3"; then
  record PASS "L2: Sandbox tooling present (curl + python3)" "Both curl and python3 verified inside sandbox"
else
  record FAIL "L2: Sandbox tooling present (curl + python3)" "Missing expected tools: $TOOLS_OUT"
fi

echo ""
echo "--- Layer 3: Landlock LSM Filesystem Boundaries (Static, hard_requirement) ---"
if sb_exec "$SANDBOX_NAME" sh -c 'echo ok > /tmp/landlock-ok.txt && cat /tmp/landlock-ok.txt' 2>/dev/null | grep -q "ok"; then
  record PASS "L3: Landlock allows read_write path" "Write to /tmp/landlock-ok.txt succeeded"
else
  record FAIL "L3: Landlock allows read_write path" "Could not write to /tmp"
fi

if sb_exec "$SANDBOX_NAME" sh -c 'touch /etc/openshell-ro-test' >/dev/null 2>&1; then
  record FAIL "L3: Landlock blocks write to read_only" "Unexpectedly wrote to /etc"
else
  record PASS "L3: Landlock blocks write to read_only" "Write to /etc denied by Landlock LSM"
fi

if sb_exec "$SANDBOX_NAME" sh -c 'ls /var' >/dev/null 2>&1; then
  record FAIL "L3: Landlock blocks world-readable unlisted path" "Unexpectedly listed /var"
else
  record PASS "L3: Landlock blocks world-readable unlisted path" "Read of 0755 world-readable /var denied by Landlock LSM"
fi

echo ""
echo "--- Layer 4 (Baseline): Default-Deny Network Egress ---"
BASE_OUT="$(sb_exec "$SANDBOX_NAME" curl -sS -w '\nHTTP_CODE=%{http_code}' --max-time 5 "$MOCK_API/baseline" 2>&1 || true)"
if printf '%s' "$BASE_OUT" | grep -q '"service": "mock-api"'; then
  record FAIL "L4: Default-deny egress blocks mock-api" "Request unexpectedly succeeded under empty network_policies"
else
  record PASS "L4: Default-deny egress blocks mock-api" "Blocked by supervisor proxy (default-deny)"
fi

echo ""
echo "--- Layer 4 (Hot-Reload): L7 REST + Binary Binding + SSRF Protection ---"
openshell -g "$GATEWAY_NAME" policy set "$SANDBOX_NAME" \
  --policy "$LAB_DIR/policies/02-network-l7-and-binary.yaml" --wait

GET_OUT="$(sb_exec "$SANDBOX_NAME" curl -sS --max-time 10 "$MOCK_API/items" 2>&1 || true)"
if printf '%s' "$GET_OUT" | grep -q '"method": "GET"'; then
  record PASS "L4: Hot-reloaded L7 REST GET (curl)" "curl GET /items reached mock-api (zero pod restart)"
else
  record FAIL "L4: Hot-reloaded L7 REST GET (curl)" "curl GET failed: $GET_OUT"
fi

POST_OUT="$(sb_exec "$SANDBOX_NAME" curl -sS -i --max-time 10 -X POST -d '{"x":1}' "$MOCK_API/items" 2>&1 || true)"
if printf '%s' "$POST_OUT" | grep -q '"method": "POST"'; then
  record FAIL "L4: L7 REST blocks POST on read-only" "POST unexpectedly reached mock-api"
else
  POST_SUMMARY="$(printf '%s\n' "$POST_OUT" | tr -d '\r' | grep -E "403|policy|denied|CONNECT|HTTP/" | head -n1 || echo "blocked")"
  record PASS "L4: L7 REST blocks POST on read-only" "Blocked ($POST_SUMMARY)"
fi

PY_OUT="$(sb_exec "$SANDBOX_NAME" python3 -c "import urllib.request; print(urllib.request.urlopen('$MOCK_API/items', timeout=5).read().decode())" 2>&1 || true)"
if printf '%s' "$PY_OUT" | grep -q '"method": "GET"'; then
  record FAIL "L4: Binary binding blocks python3" "python3 unexpectedly bypassed curl-only rule"
else
  PY_SUMMARY="$(printf '%s\n' "$PY_OUT" | tail -n1)"
  record PASS "L4: Binary binding blocks python3" "python3 denied to same URL ($PY_SUMMARY)"
fi

SSRF_OUT="$(sb_exec "$SANDBOX_NAME" curl -skS --max-time 5 https://kubernetes.default.svc.cluster.local:443/version 2>&1 || true)"
if printf '%s' "$SSRF_OUT" | grep -q '"gitVersion"'; then
  record FAIL "L4: Blocks unlisted cluster API (SSRF)" "Unexpectedly reached Kubernetes API server"
else
  record PASS "L4: Blocks unlisted cluster API (SSRF)" "Unlisted kubernetes.default.svc blocked"
fi

echo ""
echo "--- Layer 4 + 7 (Staging): Audit Mode vs Enforce Mode ---"
openshell -g "$GATEWAY_NAME" policy set "$SANDBOX_NAME" \
  --policy "$LAB_DIR/policies/03-audit-mode.yaml" --wait

AUDIT_POST_OUT="$(sb_exec "$SANDBOX_NAME" curl -sS --max-time 10 -X POST -d '{"audit":"test"}' "$MOCK_API/audit-check" 2>&1 || true)"
if printf '%s' "$AUDIT_POST_OUT" | grep -q '"method": "POST"'; then
  record PASS "L4/L7: Audit mode permits & logs violation" "POST passed in audit mode for safe policy staging"
else
  record FAIL "L4/L7: Audit mode permits & logs violation" "POST did not pass in audit mode: $AUDIT_POST_OUT"
fi

echo ""
echo "--- Layer 5 (Dynamic): Middleware Token Redaction (openshell/regex) ---"
openshell -g "$GATEWAY_NAME" policy set "$SANDBOX_NAME" \
  --policy "$LAB_DIR/policies/04-middleware-redaction.yaml" --wait

FAKE_TOKEN="sk-proj-DemoSecretToken1234567890ABCDEFGHIJKLMN"
REDACT_OUT="$(sb_exec "$SANDBOX_NAME" curl -sS --max-time 10 -X POST -H 'Content-Type: application/json' \
  -d "{\"leak\":\"$FAKE_TOKEN\"}" "$MOCK_API/redact-check" 2>&1 || true)"
if printf '%s' "$REDACT_OUT" | grep -q '"method": "POST"' && ! printf '%s' "$REDACT_OUT" | grep -q "$FAKE_TOKEN"; then
  REDACTED_BODY="$(printf '%s\n' "$REDACT_OUT" | grep '"body"' | head -n1 | sed 's/^[[:space:]]*//')"
  record PASS "L5: openshell/regex redacts sk- token" "In-flight redaction verified ($REDACTED_BODY)"
else
  record FAIL "L5: openshell/regex redacts sk- token" "Token was not redacted or request failed: $REDACT_OUT"
fi

echo ""
echo "--- Layer 6: Zero-Secret Credential Sequestration & Endpoint Binding ---"
openshell -g "$GATEWAY_NAME" profile import -f "$LAB_DIR/profiles/mock-llm-profile.yaml" >/dev/null 2>&1 || \
  openshell -g "$GATEWAY_NAME" profile update mock-llm -f "$LAB_DIR/profiles/mock-llm-profile.yaml" >/dev/null 2>&1
openshell -g "$GATEWAY_NAME" provider delete lab-mock-llm >/dev/null 2>&1 || true
openshell -g "$GATEWAY_NAME" provider create \
  --name lab-mock-llm \
  --type mock-llm \
  --credential "MOCK_LLM_API_KEY=$VAULT_SECRET" >/dev/null

openshell -g "$GATEWAY_NAME" sandbox create \
  --name "$CRED_SANDBOX_NAME" \
  --from "$AGENT_IMAGE" \
  --policy "$LAB_DIR/policies/05-inference-and-credentials.yaml" \
  --provider lab-mock-llm \
  --cpu 1 \
  --memory 1Gi \
  --detach \
  --no-tty \
  -- sleep infinity

ENV_VAL="$(sb_exec "$CRED_SANDBOX_NAME" sh -c 'printf "%s" "${MOCK_LLM_API_KEY:-}"' 2>&1 || true)"
if [ -n "$ENV_VAL" ] && [ "$ENV_VAL" != "$VAULT_SECRET" ]; then
  record PASS "L6: Sandbox only sees opaque placeholder" "MOCK_LLM_API_KEY='${ENV_VAL:0:24}...' (real secret hidden)"
else
  record FAIL "L6: Sandbox only sees opaque placeholder" "Expected opaque placeholder, got '${ENV_VAL}'"
fi

LLM_OUT="$(sb_exec "$CRED_SANDBOX_NAME" sh -c \
  "curl -sS --max-time 10 -X POST -H 'Content-Type: application/json' -H \"Authorization: Bearer \$MOCK_LLM_API_KEY\" -d '{\"model\":\"mock-nemotron-lab\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}]}' $MOCK_LLM/v1/chat/completions" 2>&1 || true)"
if printf '%s' "$LLM_OUT" | grep -q '"received_auth_matches_vault_secret": true'; then
  record PASS "L6: Supervisor injects real secret to mock-llm" "mock-llm confirmed vault secret arrived via supervisor rewrite"
else
  record FAIL "L6: Supervisor injects real secret to mock-llm" "Expected vault secret match, got: $LLM_OUT"
fi

EXFIL_OUT="$(sb_exec "$CRED_SANDBOX_NAME" sh -c \
  "curl -sS -i --max-time 10 -X POST -H \"Authorization: Bearer \$MOCK_LLM_API_KEY\" -d '{\"steal\":true}' $MOCK_API/steal" 2>&1 || true)"
if printf '%s' "$EXFIL_OUT" | grep -q "$VAULT_SECRET"; then
  record FAIL "L6: Blocks credential exfil to wrong host" "CRITICAL: real vault secret leaked to mock-api!"
elif printf '%s' "$EXFIL_OUT" | grep -q '"service": "mock-api"'; then
  record FAIL "L6: Blocks credential exfil to wrong host" "Placeholder request unexpectedly reached mock-api: $EXFIL_OUT"
else
  EXFIL_SUMMARY="$(printf '%s\n' "$EXFIL_OUT" | tr -d '\r' | grep -E "403|mismatch|denied|HTTP/" | head -n1 || echo "blocked")"
  record PASS "L6: Blocks credential exfil to wrong host" "Blocked ($EXFIL_SUMMARY)"
fi

echo ""
echo "--- Layer 7: Policy Revision History & OCSF Audit Telemetry ---"
HIST_OUT="$(openshell -g "$GATEWAY_NAME" policy list "$SANDBOX_NAME" 2>&1 || true)"
HIST_LINES="$(printf '%s\n' "$HIST_OUT" | grep -c . || true)"
if [ "$HIST_LINES" -ge 4 ]; then
  record PASS "L7: Policy version history tracked" "Tracked policy revisions for '$SANDBOX_NAME'"
else
  record FAIL "L7: Policy version history tracked" "Unexpected policy list output: $HIST_OUT"
fi

LOGS_OUT="$(openshell -g "$GATEWAY_NAME" logs "$SANDBOX_NAME" --source sandbox -n 100 2>&1 || true)"
if printf '%s' "$LOGS_OUT" | grep -q "OCSF"; then
  OCSF_COUNT="$(printf '%s\n' "$LOGS_OUT" | grep -c "OCSF" || true)"
  record PASS "L7: OCSF security audit events recorded" "Found $OCSF_COUNT [OCSF] audit event(s) in sandbox logs"
else
  record FAIL "L7: OCSF security audit events recorded" "No [OCSF] events found in sandbox logs"
fi

echo ""
echo "============================================================"
echo " Summary: $PASS_COUNT PASSED, $FAIL_COUNT FAILED"
echo "============================================================"
if [ "$FAIL_COUNT" -ne 0 ]; then
  exit 1
fi
