# Lab 05: In-Flight Secret Redaction Middleware (`openshell/regex`) (Layer 5 — Dynamic)

[← Lab 04 — Network, L7, Binary & SSRF (Layer 4)](./04-network-l7-binary-ssrf.md) | [Lab Index](../README.md) | [Next: Lab 06 — Credentials & Exfil Blocking (Layer 6) →](./06-credentials-and-exfil.md)

---

Imagine your agent **is** allowed to `POST` to an API, but accidentally includes an OpenAI-style token (`sk-proj-...`) in the request body. OpenShell's `network_middlewares` inspect and transform traffic **after** L7 admission and **before** it leaves the Supervisor pod.

Inspect [../policies/04-middleware-redaction.yaml](../policies/04-middleware-redaction.yaml):

```yaml
network_middlewares:
  redact_secrets:
    name: Redact outbound API tokens
    middleware: openshell/regex
    order: 10
    on_error: fail_closed
    config:
      mode: redact
    endpoints:
      include:
        - mock-api.upstream.svc.cluster.local
      exclude: []
```

- **`openshell/regex` patterns are built in:** The token patterns (such as OpenAI-style `sk-...` keys) are hardcoded inside the OpenShell Supervisor, and `config:` currently accepts only `mode: redact`. For custom patterns or enterprise DLP/guardrails, you attach an **external custom middleware service** via `network_middlewares`.
- **`on_error: fail_closed`:** Guarantees that if a middleware crashes or errors out, OpenShell blocks the outbound request rather than letting uninspected bytes slip out.

---

## Step 5.1: Hot-reload the redaction middleware

```bash
$ openshell -g k3d-lab policy set controls-demo \
  --policy policies/04-middleware-redaction.yaml --wait
✓ Policy version 4 submitted (hash: bd8756c27fe4)
✓ Policy version 4 loaded (active version: 4)
```

---

## Step 5.2: Try leaking a fake `sk-proj-...` key in an HTTP `POST` body

Look closely at `"body"` in the response:
```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  curl -sS -X POST -H 'Content-Type: application/json' \
  -d '{"leak":"sk-proj-DemoSecretToken1234567890ABCDEFGHIJKLMN"}' \
  http://mock-api.upstream.svc.cluster.local:8080/redact-check
{
  "service": "mock-api",
  "method": "POST",
  "path": "/redact-check",
  "body": "{\"leak\":\"[REDACTED]\"}"
}
```

`mock-api` **never received the key**—the Supervisor replaced it with `[REDACTED]` in flight!

---

## Step 5.3: Verify the Redaction & OCSF Finding in Logs

Inspect the sandbox OCSF log stream to see the exact 3-stage pipeline (`request_sequence:1` → `2` → `3`) for `/redact-check`:

```bash
$ openshell -g k3d-lab logs controls-demo --source sandbox -n 100 | grep -E 'redact-check|FINDING'
[...] [sandbox] [OCSF ] [ocsf] HTTP:POST [INFO] ALLOWED POST http://mock-api.upstream.svc.cluster.local:8080/redact-check [policy:mock_api_full engine:l7] [http_event_kind:decision request_sequence:1]
[...] [sandbox] [OCSF ] [ocsf] HTTP:POST [INFO] ALLOWED POST http://mock-api.upstream.svc.cluster.local:8080/redact-check [policy:mock_api_full engine:middleware] [failed:false http_event_kind:middleware_invocation middleware_phase:request request_sequence:2 transformed:true]
[...] [sandbox] [OCSF ] [ocsf] FINDING:CREATE [MED] "openai regex match" [type:regex.openai count:1 http_event_kind:finding middleware:redact_secrets request_sequence:3]
```

Notice the exact sequence recorded:
1. **`engine:l7` (`request_sequence:1`):** L7 REST policy admitted `POST /redact-check`.
2. **`engine:middleware` (`request_sequence:2`):** `redact_secrets` ran on the request body with `transformed:true` (`failed:false`).
3. **`FINDING:CREATE [MED]` (`request_sequence:3`):** Emitted a structured `type:regex.openai` detection finding without ever logging the raw secret!

---

[← Lab 04 — Network, L7, Binary & SSRF (Layer 4)](./04-network-l7-binary-ssrf.md) | [Lab Index](../README.md) | [Next: Lab 06 — Credentials & Exfil Blocking (Layer 6) →](./06-credentials-and-exfil.md)
