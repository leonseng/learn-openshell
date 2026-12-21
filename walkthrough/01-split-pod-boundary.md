# Layer 1: Split-Pod Sandbox Boundary & Kubernetes Isolation

[← Setup: Architecture & Lab Environment](./00-setup.md) | [Lab Index](../README.md) | [Layer 2: Process & Syscalls →](./02-process-and-syscalls.md)

---

In **Layer 1**, OpenShell isolates each AI agent inside a dedicated Kubernetes `Sandbox` workload pod paired 1-to-1 with an out-of-process **Supervisor pod**, pinned together by cryptographic `Secret`s and Kubernetes `NetworkPolicy` rules.

---

## Step 1.1: Launch your first locked-down sandbox

We launch `controls-demo` using our simulated agent image (`--from demo-agent:local`) and a baseline policy file ([01-static-baseline.yaml](../policies/01-static-baseline.yaml) — we'll unpack the policy YAML itself starting in [Layer 2](./02-process-and-syscalls.md)):

```bash
openshell -g k3d-lab sandbox delete controls-demo 2>/dev/null || true

openshell -g k3d-lab sandbox create \
  --name controls-demo \
  --from demo-agent:local \
  --policy policies/01-static-baseline.yaml \
  --cpu 1 \
  --memory 1Gi \
  --detach \
  --no-tty \
  -- sleep infinity
```

---

## Step 1.2: Peek inside `k3d` — The Split-Pod Boundary (Workload + Supervisor)

Run `kubectl` to inspect what OpenShell created inside the dedicated `sandboxes` namespace (keeping the Gateway control plane cleanly isolated in `openshell`):

```bash
$ kubectl get sandboxes.agents.x-k8s.io,pods,networkpolicy -n sandboxes
NAME                                             READY   REASON
sandbox.agents.x-k8s.io/default--controls-demo   True    DependenciesReady

NAME                                                     READY   STATUS
pod/default--controls-demo                               1/1     Running   <-- UNTRUSTED workload pod
pod/os-supervisor-<uuid>                                 1/1     Running   <-- TRUSTED supervisor pod!

NAME                                             POD-SELECTOR
networkpolicy.../openshell-sandbox-ssh           openshell.ai/managed-by=openshell
networkpolicy.../openshell-sandbox-supervisors   openshell.ai/boundary-role=supervisor
networkpolicy.../openshell-sandbox-workloads     openshell.ai/boundary-role=workload
networkpolicy.../os-control-<uuid>               openshell.ai/boundary-pair=<uuid>
```

### How the Split-Pod Boundary Works
OpenShell isolates the untrusted agent and the policy engine into **two separate Pods**:

```mermaid
flowchart LR
    WL["Untrusted Workload Pod (agent)"]
    SUP["Trusted Supervisor Pod (supervisor)"]
    OUT["Upstream / Internet"]

    WL ==>|"TCP :5500 mTLS (os-control)"| SUP
    SUP -->|"Allowed egress"| OUT
    WL -.-x|"Direct egress blocked"| OUT
```

| Untrusted Workload Pod (`default--controls-demo`) | Trusted Supervisor Pod (`os-supervisor-<uuid>`) |
|---|---|
| Runs `agent` container (`uid=10001`, Landlock, Seccomp) | Runs `supervisor` proxy (OPA, L7, binary rules) |
| Holds **zero** real API keys | Runs `openshell/regex` middleware & injects real Vault secrets |
| `openshell-sandbox-workloads` blocks all direct egress; `os-control-<uuid>` punches one `TCP :5500` pinhole to its paired Supervisor | `openshell-sandbox-supervisors` grants real outbound network egress **only** to the Supervisor |

#### How Workload Traffic Is Directed to the Supervisor
Instead of relying on `HTTP_PROXY` environment variables (which apps can ignore or unset), the injected `openshell-sandbox` runtime transparently intercepts DNS lookups and outbound network connections at the Linux kernel boundary (`seccomp`) and funnels them through the `:5500` tunnel to the Supervisor—while Kubernetes `NetworkPolicy` blocks any direct traffic that tries to go around it.

For the full mechanics under the hood, see the official docs:
- [NVIDIA OpenShell — Architecture](https://docs.nvidia.com/openshell/about/architecture)
- [NVIDIA OpenShell — Network Rules](https://docs.nvidia.com/openshell/how-it-works/policies/network-rules)

---

## Step 1.3: Under the Hood — Inspect What `openshell sandbox create` Wired Up

If you applied a plain `kind: Sandbox` YAML via `kubectl apply`, `agent-sandbox-controller` would spin up an ordinary container **with zero OpenShell protections**. Instead, calling the OpenShell Gateway API (`openshell sandbox create` CLI, or the `openshell` Python/gRPC SDK in production backends) performs an atomic multi-resource transaction. Run each command below and match the highlighted fields in your output:

### 1. Runtime Injection & Pod Hardening (`Sandbox` YAML)
Look for these highlighted sections in the YAML output:
```bash
$ kubectl get sandbox.agents.x-k8s.io/default--controls-demo -n sandboxes -o yaml
metadata:
  annotations:
    # Your original command ("sleep infinity") is saved here while OpenShell wraps the entrypoint:
    openshell.ai/sandbox-runtime-main-process-spec: '{"version":1,"command":["sleep","infinity"],...}'
spec:
  podTemplate:
    metadata:
      labels:
        openshell.ai/boundary-pair: <uuid>       # <-- Links this workload pod 1-to-1 to its Supervisor
        openshell.ai/boundary-role: workload
    spec:
      automountServiceAccountToken: false        # <-- No K8s ServiceAccount token mounted!
      dnsPolicy: None
      dnsConfig:
        nameservers: [ "127.0.0.53" ]            # <-- Forces DNS through OpenShell's local Policy DNS stub
      initContainers:
      - name: openshell-sandbox-bootstrap        # <-- Copies /openshell-sandbox into RAM & consumes bootstrap Secret
        image: ghcr.io/nvidia/openshell/sandbox:0.1.9
        volumeMounts:
        - mountPath: /.openshell/bootstrap-input
          name: openshell-sandbox-bootstrap      # <-- Bootstrap Secret mounted ONLY in this initContainer!
          readOnly: true
        - mountPath: /.openshell/runtime
          name: openshell-runtime
      containers:
      - name: agent
        image: demo-agent:local                  # <-- Your unmodified agent image
        command:                                 # <-- Entrypoint wrapped to enforce Landlock, Seccomp & env
        - /.openshell/runtime/openshell-sandbox  #     placeholders BEFORE starting "sleep infinity"
        - --bootstrap
        - /.openshell/state/bootstrap/boundary.json
        securityContext:
          allowPrivilegeEscalation: false
          capabilities: { drop: [ "ALL" ] }      # <-- All Linux capabilities dropped
          runAsNonRoot: true
          runAsUser: 10001
        # Bootstrap Secret is NOT mounted here — the running agent can't read it
      volumes:
      - name: openshell-runtime
        emptyDir: { medium: Memory }             # <-- Injected runtime lives in RAM-backed tmpfs
      - name: openshell-sandbox-bootstrap
        secret:
          secretName: os-sandbox-<uuid>-<hash>   # <-- Workload mTLS bootstrap Secret (inspected in #2 below)
```

### 2. Paired Cryptographic Secrets (`mTLS` Tunnel + HTTPS Inspection CA)
Look at the `Data` keys on the two per-sandbox `Secret`s sharing the same `openshell.ai/sandbox-id=<uuid>` label:
```bash
$ kubectl describe secrets -n sandboxes -l openshell.ai/managed-by=openshell
Name:         os-sandbox-<uuid>-<hash>
Labels:       openshell.ai/component=sandbox-bootstrap
              openshell.ai/sandbox-id=<uuid>
Data
====
boundary.json:  1689 bytes   <-- Tunnel target (:5500) & expected Supervisor identity
tls.crt:        562 bytes    <-- Single-use mTLS client certificate for the workload pod
tls.key:        168 bytes    <-- Single-use mTLS private key (consumed by initContainer)


Name:         os-supervisor-<uuid>-<hash>
Labels:       openshell.ai/component=supervisor-bootstrap
              openshell.ai/sandbox-id=<uuid>
Data
====
auth.json:                2116 bytes  <-- Pins this Supervisor to accept ONLY that workload's tls.crt
proxy-ca.crt:             644 bytes   <-- Per-sandbox CA trusted inside workload pod for outbound https://
proxy-ca.key:             241 bytes   <-- Held ONLY by Supervisor so it can terminate TLS, enforce L7
runtime-descriptor.json:  1854 bytes      paths, redact leaked tokens, & inject real vault API keys!
```
- **Why `tls.crt` / `tls.key` + `auth.json` matter:** Encrypts `:5500` tunnel traffic and cryptographically pins the Workload pod to its exact 1-to-1 Supervisor pod—even if cluster `NetworkPolicy` were misconfigured, Sandbox A could never connect to Sandbox B's Supervisor or borrow its credentials.
- **Why `proxy-ca.crt` / `proxy-ca.key` matter:** Lets the Supervisor inspect L7 paths, scrub secrets, and inject real vault credentials inside outbound **`https://`** requests without the untrusted agent ever holding `proxy-ca.key` or real API keys.

### 3. Per-Pair `NetworkPolicy` Pinhole (`TCP :5500`)
Look at `spec.egress` and `spec.ingress` pinned to the exact same `boundary-pair: <uuid>`:
```bash
$ kubectl get networkpolicy -n sandboxes -l openshell.ai/component=sandbox-control-egress -o yaml
metadata:
  name: os-control-<uuid>                        # <-- One per sandbox pair (matches Step 1.2)
spec:
  podSelector:
    matchLabels:
      openshell.ai/boundary-pair: <uuid>
  egress:
  - ports:
    - port: 5500
      protocol: TCP
    to:
    - podSelector:
        matchLabels:
          openshell.ai/boundary-pair: <uuid>     # <-- Workload can ONLY reach its own Supervisor on :5500
          openshell.ai/boundary-role: supervisor
  ingress:
  - from:
    - podSelector:
        matchLabels:
          openshell.ai/boundary-pair: <uuid>     # <-- Supervisor ONLY accepts :5500 from its own Workload
          openshell.ai/boundary-role: workload
    ports:
    - port: 5500
      protocol: TCP
```

---

[← Setup: Architecture & Lab Environment](./00-setup.md) | [Lab Index](../README.md) | [Layer 2: Process & Syscalls →](./02-process-and-syscalls.md)
