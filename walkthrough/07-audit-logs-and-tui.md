# Lab 07: Policy History, OCSF Audit Trail & Interactive TUI (Layer 7 — Continuous)

[← Lab 06 — Credentials & Exfil Blocking (Layer 6)](./06-credentials-and-exfil.md) | [Lab Index](../README.md) | [Next: Teardown →](./99-teardown.md)

---

## Step 7.1: Inspect policy revision history

Every time you hot-reloaded a policy on `controls-demo`, OpenShell versioned and hashed it:

```bash
$ openshell -g k3d-lab policy list controls-demo
VERSION  HASH           STATUS       CREATED
4        bd8756c27fe4   Loaded       ...
3        d6885429ca97   Superseded   ...
2        38fe3832499b   Superseded   ...
1        0be20b42c9b0   Superseded   ...
```

---

## Step 7.2: Read the OCSF security audit trail from both sandboxes

Watch the exact decision pipeline OpenShell recorded in OCSF 1.8.0 format for every attack you ran across Labs 04–06:

```bash
# See binary-identity denial (python3.12), SSRF refusal (kubernetes.default.svc), and regex redaction:
openshell -g k3d-lab logs controls-demo --source sandbox -n 100 | grep OCSF

# See credential injection + HIGH-severity credential_endpoint_mismatch block:
openshell -g k3d-lab logs cred-demo --source sandbox -n 100 | grep OCSF
```

Look for these exact OCSF events in the output:
- **Binary block:** `NET:OPEN [MED] DENIED /usr/local/bin/python3.12(0) -> mock-api... [reason:transparent_tcp_policy_denied]`
- **SSRF block:** `NET:REFUSE [MED] DENIED kubernetes.default.svc.cluster.local [reason:policy_dns_ineligible]`
- **Regex redaction:** `FINDING:CREATE [MED] "openai regex match" [type:regex.openai count:1 middleware:redact_secrets]`
- **Credential exfil block:** `FINDING:BLOCKED [HIGH] "Provider credential used at an unauthorized endpoint" [type:openshell.provider_credential.endpoint_mismatch]`

---

## Step 7.3: Explore the Interactive Operator TUI (and Review Pending Rules)

Launch OpenShell's terminal dashboard to inspect live sandboxes, statuses, and policy events interactively (press `q` to quit):

```bash
openshell -g k3d-lab term
```

Notice `controls-demo` shows a **`pending rules`** badge — OpenShell automatically queues blocked/unlisted egress attempts (like your Lab 04 SSRF & binary-blocked calls) for **human-in-the-loop review**:

![OpenShell TUI showing pending rules badge on controls-demo](./images/tui-pending-rules.png)

1. Select **`controls-demo`** in the **Sandboxes** pane and press **`Enter`**.
2. Press **`r`** to focus the **Network Rules** panel and view the blocked host, port, and initiating binary.
3. Press **`Enter`** to inspect a rule, **`a`** to **approve** it live into the running sandbox policy (no restart needed), or **`x`** to **reject** it and keep it blocked. *(TUI approvals apply to the active session; update your policy YAML to persist them.)*

---

## Step 7.4 (Optional Bonus): Try a Gateway-Global Policy Lock

Want an organization-wide ceiling that overrides individual sandbox policies?

```bash
openshell -g k3d-lab policy set --global --policy policies/01-static-baseline.yaml --yes
openshell -g k3d-lab policy get --global

# Remove the global lock to restore per-sandbox control:
openshell -g k3d-lab policy delete --global --yes
```

---

## Automated Self-Check

Want to replay and verify all 21 checks across Layers 1–7 in one pass? Run [../scripts/03-run-control-demos.sh](../scripts/03-run-control-demos.sh):

```bash
$ ./scripts/03-run-control-demos.sh
...
 Summary: 21 PASSED, 0 FAILED
```

---

[← Lab 06 — Credentials & Exfil Blocking (Layer 6)](./06-credentials-and-exfil.md) | [Lab Index](../README.md) | [Next: Teardown →](./99-teardown.md)
