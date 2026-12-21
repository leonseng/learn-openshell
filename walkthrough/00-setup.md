# Setup: Architecture & Lab Environment

[← Overview & Lab Index](../README.md) | [Layer 1: Split-Pod Boundary →](./01-split-pod-boundary.md)

---

## Architecture: Control Plane vs. Data Plane

Before standing up the cluster, here is **who does what** inside `k3d`:

```mermaid
flowchart TB
    CLI["openshell CLI"]

    subgraph ControlPlane["Cluster Control Plane"]
        GW["OpenShell Gateway
(ns: openshell)"]
        ASC["Agent Sandbox Controller
(ns: agent-sandbox-system)"]
    end

    subgraph DataPlane["Per-Agent Pair (ns: sandboxes)"]
        WL["Untrusted Workload Pod"]
        SUP["Trusted Supervisor Pod"]
    end

    subgraph Upstream["Mock Targets (ns: upstream)"]
        API["HTTP Echo Server"]
        LLM["OpenAI Stub"]
    end

    CLI -->|"gRPC :8080"| GW
    GW -->|"Sandbox CRD"| ASC
    ASC -->|"Reconciles"| WL
    GW -->|"Policies & Vault"| SUP
    WL ==>|"TCP :5500 mTLS"| SUP
    SUP -->|"Allowed + Redacted"| API
    SUP -->|"Secret Injected"| LLM
```

### The 4 Core Pieces
1. **`openshell` CLI:** Talks to the Gateway over gRPC (`http://127.0.0.1:8080`, exposed directly via `k3d`'s LoadBalancer). `openshell gateway add/select` works like `kubectl config use-context`.
2. **OpenShell Gateway (`pod/openshell-0` — Control Plane & Vault):** Stores versioned YAML policies and encrypted provider secrets, orchestrates Kubernetes resources (`Sandbox` CRDs, Supervisor pods, `NetworkPolicy`s), serves live policy hot-reloads, and brokers `sandbox exec` / TUI sessions. *(Agent outbound traffic does **not** route through the Gateway—it routes through each agent's Supervisor pod.)*
3. **`agent-sandbox-controller` (Upstream K8s Operator):** Kubernetes SIG Apps controller (`sandboxes.agents.x-k8s.io`) that reconciles each `Sandbox` custom resource into a stateful, single-tenant agent workload Pod.
4. **Workload Pod + Supervisor Pod (Per-Agent Data Plane):** Every `openshell sandbox create` spawns **two separate Pods**:
   - **Workload Pod (`pod/default--<name>`):** Runs your plain agent container image ([Dockerfile.agent](../cluster/Dockerfile.agent) → `demo-agent:local`, zero OpenShell SDK needed inside) under non-root UID, Seccomp, and Landlock LSM, with **zero real API keys** and **zero direct egress**.
   - **Supervisor Pod (`pod/os-supervisor-<uuid>`):** Dedicated security proxy paired 1-to-1 over `mTLS` (`TCP :5500`). Enforces DNS/IP/L7/binary policies, runs in-flight redaction middleware, injects real vault credentials for approved hosts, and emits OCSF audit logs.

### Local Lab Components & CLI Roles

- **[`docker`](https://www.docker.com/) + [`k3d`](https://k3d.io/)**: Runs the local 2-node `k3s` cluster (`openshell-lab`, `kube-router` NetworkPolicy enabled, Traefik disabled) and maps host port `8080` directly to the Gateway LoadBalancer.
- **[`kubectl`](https://kubernetes.io/docs/reference/kubectl/) + [`helm`](https://helm.sh/)**: Deploys cluster infrastructure ([`agent-sandbox`](https://github.com/kubernetes-sigs/agent-sandbox) CRDs, OpenShell Helm chart, and self-contained `upstream` mock services: `mock-api` HTTP echo server + `mock-llm` OpenAI stub paired with [mock-llm-profile.yaml](../profiles/mock-llm-profile.yaml)) and lets you inspect Pods & `NetworkPolicy` objects.
- **[`openshell` CLI](https://docs.nvidia.com/openshell/)**: Day-to-day tool for launching sandboxes, hot-reloading policies, managing vault providers, and viewing OCSF logs.

---

## Step 0.1: Run the Preflight Check

Run [00-preflight.sh](../scripts/00-preflight.sh) to verify your required CLI tools (`docker`, `k3d`, `kubectl`, `helm`, `openshell`), confirm your Docker Linux kernel has **Landlock LSM** enabled, check that host port `8080` is free, and lint all policy files offline:

```bash
$ ./scripts/00-preflight.sh
...
Preflight passed!
```
*(Need the `openshell` CLI? Install it from the [NVIDIA OpenShell docs](https://docs.nvidia.com/openshell/) — no local background gateway service is required since our gateway runs inside `k3d`.)*

---

## Step 0.2: Create the `k3d` cluster (exposing port `8080` directly)

Run [01-setup-k3d.sh](../scripts/01-setup-k3d.sh) to stand up the 2-node cluster defined in [k3d-config.yaml](../cluster/k3d-config.yaml) (`1` server + `1` agent, Traefik disabled, k3s's built-in **`kube-router` NetworkPolicy controller** enabled, and host port `8080` mapped directly to `k3d`'s LoadBalancer so no `kubectl port-forward` is needed):

> [!TIP]
> **Behind a corporate TLS-inspecting proxy?** Place your CA bundle at `.tmp/corp-ca-bundle.pem` (or export `CA_CERT_PATH=/path/to/ca.pem`) **before** running `01-setup-k3d.sh`. The script mounts it into the `k3d` nodes automatically so `ghcr.io` / `docker.io` image pulls and `openshell-certgen` don't fail with `x509: certificate signed by unknown authority` in Step 0.4.

```bash
$ ./scripts/01-setup-k3d.sh
...
k3d cluster 'openshell-lab' is ready!
```

---

## Step 0.3: Install Kubernetes `agent-sandbox` CRDs & Controller

OpenShell's Kubernetes driver schedules agent workloads using the upstream **`Sandbox`** Custom Resource Definition (`sandboxes.agents.x-k8s.io`).

> **Quick Primer — What does `agent-sandbox-controller` ([`kubernetes-sigs/agent-sandbox`](https://github.com/kubernetes-sigs/agent-sandbox)) do beyond creating a bare Pod?**
> - **Upstream Kubernetes, not NVIDIA-proprietary:** `agent-sandbox` is an open-source **Kubernetes SIG Apps** subproject for AI agent workloads—which is why we install it as cluster infrastructure *before* OpenShell.
> - **First-class Stop / Start without losing state (`operatingMode: Running` ↔ `Suspended`):** A bare `Pod` has no pause/stop lifecycle—deleting it loses its spec and requires manual storage re-wiring. `agent-sandbox-controller` terminates the Pod to free CPU/RAM when suspended while retaining the `Sandbox` spec and PVC, then brings it straight back on `openshell sandbox start`.
> - **Bundled per-sandbox storage & stable identity:** Automatically provisions and reattaches each sandbox's dedicated `/sandbox` PVC (`volumeClaimTemplates`), manages its network identity, and handles cleanup (`shutdownPolicy`) and crash retention (`failedPodPolicy: Retain`).
> - **Agent-fleet lifecycle primitives:** In larger clusters, supports pre-warmed sandbox pools (`SandboxWarmPool`) and templates (`SandboxTemplate`/`SandboxClaim`) via optional extensions, plus TTL expiration (`shutdownTime`) and pluggable `RuntimeClass` isolation (e.g., gVisor / Kata).
> - **Clean separation for OpenShell:** OpenShell delegates Kubernetes workload lifecycle to this controller and focuses strictly on security (paired **Supervisor pod**, policies, middleware, and vault credentials—inspected live in [Layer 1](./01-split-pod-boundary.md)).

Install the `Sandbox` CRD and controller:

```bash
$ kubectl apply -f https://github.com/kubernetes-sigs/agent-sandbox/releases/latest/download/sandbox.yaml
$ kubectl get crd | grep agents.x-k8s.io
sandboxes.agents.x-k8s.io   ...

$ kubectl wait --for=condition=Available deployment --all -n agent-sandbox-system --timeout=120s
deployment.apps/agent-sandbox-controller condition met
```

---

## Step 0.4: Deploy NVIDIA OpenShell Gateway via Helm

Inspect [openshell-values.yaml](../cluster/openshell-values.yaml):
- `server.sandboxNamespace: sandboxes`: Separates untrusted agent sandboxes + supervisors into a dedicated `sandboxes` namespace while keeping the Gateway control plane isolated in `openshell` (the chart creates namespaced RBAC, `ServiceAccount`, and cross-namespace `NetworkPolicy` in `sandboxes`).
- `service.type: LoadBalancer` + `service.port: 8080`: Exposes the Gateway through `k3d`'s `8080:8080@loadbalancer` mapping.
- `server.disableTls: true` + `server.auth.allowUnauthenticatedUsers: true`: Local plaintext dev mode (explicitly supported by the chart for local `k3d`).
- `networkPolicy.enabled: true`: Creates cluster `NetworkPolicy` isolation rules automatically.
- `server.ocsfLog.enabled: true`: Writes gateway-native OCSF 1.8.0 security audit records.

Create the `sandboxes` namespace and deploy the Helm chart:
```bash
kubectl create namespace sandboxes --dry-run=client -o yaml | kubectl apply -f -

helm upgrade --install openshell oci://ghcr.io/nvidia/openshell/helm-chart \
  --namespace openshell \
  --create-namespace \
  --values cluster/openshell-values.yaml \
  --wait \
  --timeout 5m
```

Verify the Gateway in `openshell` and the sandbox prerequisites (`ServiceAccount` + `NetworkPolicy`) in `sandboxes`:
```bash
$ kubectl get statefulset,pods,svc -n openshell
NAME                         READY   AGE
statefulset.apps/openshell   1/1     ...

NAME              READY   STATUS    RESTARTS   AGE
pod/openshell-0   1/1     Running   0          ...

NAME                     TYPE           CLUSTER-IP    EXTERNAL-IP                 PORT(S)
service/openshell        LoadBalancer   10.43.x.x     192.168.x.x,192.168.x.x     8080:.../TCP,9090:.../TCP

$ kubectl get serviceaccount,networkpolicy -n sandboxes
NAME                               SECRETS   AGE
serviceaccount/openshell-sandbox   0         ...

NAME                                                    POD-SELECTOR
networkpolicy.networking.k8s.io/openshell-sandbox-ssh   openshell.ai/managed-by=openshell
```

---

## Step 0.5: Build `demo-agent:local` & Deploy Mock Targets (`mock-api` & `mock-llm`)

Next, prepare the two lab fixtures our sandboxes will use:
- **`demo-agent:local`** ([Dockerfile.agent](../cluster/Dockerfile.agent)) — A plain `python:3.12-slim` + `curl` image with **zero OpenShell SDK inside** (OpenShell wraps your untrusted agent image from the outside; baking in both `curl` and `python3` lets [Layer 4](./04-network-l7-binary-ssrf.md) test binary-aware network rules).
- **`mock-api` & `mock-llm`** ([mock-services.yaml](../cluster/mock-services.yaml), namespace `upstream`) — Two lightweight Python HTTP servers: an HTTP echo server (`mock-api.upstream.svc.cluster.local:8080`) and an OpenAI-compatible stub (`mock-llm.upstream.svc.cluster.local:8080`) that verifies vault-injected credentials.

```bash
# Build & import the simulated agent image matching your k3d node architecture (~2s sandbox boots):
NODE_ARCH=$(kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}')
docker build --platform "linux/${NODE_ARCH}" -t demo-agent:local -f cluster/Dockerfile.agent cluster
k3d image import demo-agent:local -c openshell-lab

# Deploy self-contained mock targets:
kubectl apply -f cluster/mock-services.yaml
kubectl rollout status deployment/mock-api -n upstream --timeout=120s
kubectl rollout status deployment/mock-llm -n upstream --timeout=120s
kubectl get pods,svc -n upstream
```

---

## Step 0.6: Connect the `openshell` CLI directly to `http://127.0.0.1:8080`

Save a CLI connection profile (`k3d-lab`) pointing to your in-cluster OpenShell Gateway (works just like `kubectl config use-context`):

```bash
$ openshell gateway add http://127.0.0.1:8080 --local --name k3d-lab
$ openshell gateway select k3d-lab
$ openshell status
Server Status

  Gateway: k3d-lab
  Server: http://127.0.0.1:8080
  Status: Connected
  Authentication: Not required (gateway)
  Version: 0.1.9
```

Enable global OCSF JSON telemetry so every policy decision emits structured audit logs:
```bash
openshell settings set --global --key ocsf_json_enabled --value true --yes
```

---

[← Overview & Lab Index](../README.md) | [Layer 1: Split-Pod Boundary →](./01-split-pod-boundary.md)
