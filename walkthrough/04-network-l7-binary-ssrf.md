# Lab 04: Default-Deny Network, Hot-Reload, L7 REST, Binary Binding, SSRF & `audit` Mode (Layer 4 — Dynamic)

[← Lab 03 — Landlock Filesystem (Layer 3)](./03-landlock-filesystem.md) | [Lab Index](../README.md) | [Next: Lab 05 — Middleware Redaction (Layer 5) →](./05-middleware-redaction.md)

---

Unlike `process`, `landlock`, and `filesystem_policy` (which lock at sandbox creation and must remain unchanged during a hot-reload), **`network_policies` are dynamic**: you can update them live via `openshell policy set` with **zero pod restart**!

---

## Step 4.1: Verify default-deny blocks outbound calls under baseline policy

Right now, `controls-demo` is running [../policies/01-static-baseline.yaml](../policies/01-static-baseline.yaml) (`network_policies: {}`). Try calling `mock-api`:

```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  curl -sS --max-time 5 http://mock-api.upstream.svc.cluster.local:8080/baseline
curl: (7) Failed to connect to mock-api.upstream.svc.cluster.local port 8080 after 13 ms: Could not connect to server
```
Connection fails immediately (not a timeout)—nothing leaves the sandbox without an explicit policy!

---

## Step 4.2: Hot-reload a dynamic network policy (ZERO pod restart!)

Inspect [../policies/02-network-l7-and-binary.yaml](../policies/02-network-l7-and-binary.yaml):

```yaml
network_policies:
  mock_api_readonly:
    name: mock-api-readonly
    endpoints:
      - host: mock-api.upstream.svc.cluster.local
        port: 8080
        protocol: rest
        enforcement: enforce
        access: read-only
        allowed_ips:
          - 10.43.0.0/16   # Required! OpenShell blocks private RFC1918 IPs by default (SSRF defense)
    binaries:
      - path: /usr/bin/curl  # ONLY curl! python3, wget, node, etc. are denied!
```

Apply it live to the running sandbox:

```bash
$ openshell -g k3d-lab policy set controls-demo \
  --policy policies/02-network-l7-and-binary.yaml --wait
✓ Policy version 2 submitted (hash: 38fe3832499b)
✓ Policy version 2 loaded (active version: 2)
```

---

## Step 4.3: Test `curl GET` → ALLOWED!

```bash
openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  curl -sS http://mock-api.upstream.svc.cluster.local:8080/items
```

**Expected output:** JSON echo from `mock-api` showing `"method": "GET"` and `"path": "/items"`.

---

## Step 4.4: Test `curl POST` → BLOCKED by L7 `read-only` rule!

Same host, same port, same binary (`curl`), different HTTP method:

```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  curl -sS -i -X POST -d '{"x":1}' http://mock-api.upstream.svc.cluster.local:8080/items
HTTP/1.1 403 Forbidden
...
{"error":"policy_denied","policy":"mock_api_readonly",...}
```
*(Blocked by OpenShell's L7 HTTP proxy because `access: read-only` only allows `GET`/`HEAD`/`OPTIONS`!)*

---

## Step 4.5: Test Binary-Aware Binding (`python3 GET` → BLOCKED on the exact same URL!)

Remember `curl GET` to `mock-api/items` just succeeded! Now try the **exact same `GET` request** using `python3` instead of `curl`:

```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  python3 -c "import urllib.request; print(urllib.request.urlopen('http://mock-api.upstream.svc.cluster.local:8080/items', timeout=5).read().decode())"
urllib.error.URLError: <urlopen error [Errno 13] Permission denied>
```

> **Why is this huge?** Standard Kubernetes `NetworkPolicy` or firewalls only filter by IP/port. OpenShell inspects the actual executable binary making the connection (`require_binary_identity=true`), even resolving symlinks (`/usr/local/bin/python3` → `/usr/local/bin/python3.12`)! A malicious script cannot piggyback on another tool's allowed endpoint.

---

## Step 4.6: Test SSRF Protection (K8s API Server & Cloud Metadata Blocked!)

**SSRF (Server-Side Request Forgery)** is when an attacker (e.g., via prompt injection) tricks an agent into hitting **internal infrastructure** from inside the cluster—such as the in-cluster Kubernetes API server (`kubernetes.default.svc.cluster.local:443`, reachable by default from normal pods) or a cloud instance metadata endpoint (`169.254.169.254`) to steal IAM credentials.

Try hitting both targets from inside `controls-demo`:

```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  curl -skS --max-time 5 https://kubernetes.default.svc.cluster.local:443/version
curl: (7) Failed to connect to kubernetes.default.svc.cluster.local port 443 after 3 ms: Could not connect to server

$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  curl -sS --max-time 5 http://169.254.169.254/latest/meta-data/
curl: (7) Failed to connect to 169.254.169.254 port 80 after 0 ms: Could not connect to server
```

OpenShell defends against SSRF in two layers: Policy DNS refuses unlisted domains (`policy_dns_ineligible`) while the Supervisor drops raw private/link-local IPs—**and** even for an allowlisted hostname, OpenShell blocks private RFC1918/link-local IPs by default (preventing DNS-rebinding SSRF unless you explicitly opt in with `allowed_ips`, as we did for `10.43.0.0/16` in Step 4.2).

---

## Step 4.7: Safe Policy Staging with `audit` Mode

What if you want to test a tight network policy on an autonomous agent *before* hard-blocking traffic? Switch `enforcement: enforce` to `enforcement: audit` as shown in [../policies/03-audit-mode.yaml](../policies/03-audit-mode.yaml), hot-reload it, and re-run the `curl POST` that was just blocked in Step 4.4:

```bash
$ openshell -g k3d-lab policy set controls-demo \
  --policy policies/03-audit-mode.yaml --wait
✓ Policy version 3 submitted (hash: d6885429ca97)
✓ Policy version 3 loaded (active version: 3)

$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  curl -sS -X POST -d '{"audit":"test"}' http://mock-api.upstream.svc.cluster.local:8080/audit-check
{
  "service": "mock-api",
  "method": "POST",
  "path": "/audit-check",
  ...
}
```

Now inspect the audit event OpenShell recorded for that request (via `openshell logs` for the summary line, or the Supervisor pod's `OCSF-JSON` stream for the full `reason=...` audit record):

```bash
$ openshell -g k3d-lab logs controls-demo --source sandbox -n 30 | grep audit-check
[...] [sandbox] [OCSF ] [ocsf] HTTP:POST [INFO] ALLOWED POST http://mock-api.upstream.svc.cluster.local:8080/audit-check [policy:mock_api_audit engine:l7]

$ kubectl logs -n sandboxes -l openshell.ai/boundary-role=supervisor --tail=30 | grep OCSF-JSON | grep audit-check
... OCSF-JSON {..., "message":"L7_REQUEST audit POST mock-api.upstream.svc.cluster.local:8080/audit-check reason=POST /audit-check not permitted by policy", "action":"Allowed", ...}
```
*(We'll explore the full OCSF audit trail, policy revision history, and live TUI in more depth in [Lab 07](./07-audit-logs-and-tui.md).)*

---

[← Lab 03 — Landlock Filesystem (Layer 3)](./03-landlock-filesystem.md) | [Lab Index](../README.md) | [Next: Lab 05 — Middleware Redaction (Layer 5) →](./05-middleware-redaction.md)
