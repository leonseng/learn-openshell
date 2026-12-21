# NVIDIA OpenShell Controls Lab on k3d

A self-contained, local hands-on lab on **[Docker](https://www.docker.com/) + [k3d](https://k3d.io/)** to explore **[NVIDIA OpenShell](https://docs.nvidia.com/openshell/)**'s security controls.

> [!NOTE]
> **Tested Version:** Written and tested against **NVIDIA OpenShell `0.1.12`**. OpenShell is evolving quickly—newer releases may introduce additional features or change policy/CLI behavior.

## What Problem Does OpenShell Solve?

If you give an AI coding agent a shell and real API keys, a single prompt injection can make it read host/container secrets, abuse container privileges, hit internal Kubernetes services (SSRF), or exfiltrate `$OPENAI_API_KEY` to an external webhook.

**OpenShell's core idea:** Move **all security outside the AI agent**. The agent runs inside a locked-down pod with **no direct internet access and no real secrets**. Every outbound request is forced through a **separate, trusted Supervisor pod** that enforces policy rules, redacts leaked secrets, injects real vault credentials only for approved destinations, and logs everything in [OCSF](https://docs.nvidia.com/openshell/dev/observability/ocsf-events) format.

## Step-by-Step Walkthrough

For hands-on learning, this lab walks through OpenShell's core controls across **7 layers**. OpenShell also supports broader production capabilities beyond this local k3d showcase—such as Gateway mTLS/OIDC auth, multi-workspace isolation, Kata/MicroVM runtimes, WebSocket/GraphQL/gRPC L7 inspection, inference routing, and external custom middleware services.

> Run all commands from the repository root (`cd <path-to-repo>`).

| Layer | What You Do |
| :--- | :--- |
| **[Setup: Architecture & Environment](./walkthrough/00-setup.md)** | Control vs. Data Plane overview + deploy k3d, `agent-sandbox`, OpenShell Gateway & mocks |
| **[Layer 1: Cluster & Split-Pod](./walkthrough/01-split-pod-boundary.md)** | Launch sandbox, inspect Split-Pod boundary, `Sandbox` YAML, `mTLS`/`proxy-ca` Secrets & `:5500` `NetworkPolicy` |
| **[Layer 2: Process & Syscall](./walkthrough/02-process-and-syscalls.md)** | Offline `root` policy rejection, non-root `uid=10001`, zero Linux capabilities, `NoNewPrivs` & Seccomp BPF (`unshare`, raw socket, `ptrace` blocked) |
| **[Layer 3: Filesystem](./walkthrough/03-landlock-filesystem.md)** | Kernel-enforced filesystem walls with Landlock LSM (`read_write`, `read_only`, world-readable `/var` & `/opt` denial) |
| **[Layer 4: Network & L7](./walkthrough/04-network-l7-binary-ssrf.md)** | Default-deny egress, hot-reload, L7 REST methods, Binary binding (`curl` vs `python3`), SSRF & `audit` mode staging |
| **[Layer 5: Middleware](./walkthrough/05-middleware-redaction.md)** | In-flight secret redaction middleware (`openshell/regex`, `on_error: fail_closed`) |
| **[Layer 6: Credentials & Vault](./walkthrough/06-credentials-and-exfil.md)** | Zero-secret credential sequestration, out-of-band secret injection & `credential_endpoint_mismatch` blocking |
| **[Layer 7: Governance & Audit](./walkthrough/07-audit-logs-and-tui.md)** | Policy revision history, OCSF 1.8.0 audit trail, `openshell term` TUI & pending rules, global policy locks |
| **[Teardown: Cleanup](./walkthrough/99-teardown.md)** | Remove `k3d-lab` gateway registration and delete the `openshell-lab` cluster |

## Automated All-in-One Quickstart

Prefer to verify all 21 checks across Setup and Layers 1–7 automatically (~60 seconds)?

```bash
# 1. Verify Docker Linux kernel (Landlock LSM), k3d, kubectl, helm, openshell CLI
./scripts/00-preflight.sh

# 2. Create k3d cluster (exposes port 8080 via LoadBalancer; auto-mounts corporate CA if present)
./scripts/01-setup-k3d.sh

# 3. Install Agent Sandbox CRDs, deploy OpenShell Gateway via Helm, build demo-agent & deploy mocks
./scripts/02-setup-openshell.sh

# 4. Run automated verification across all showcased control layers
./scripts/03-run-control-demos.sh

# 5. Clean teardown
./scripts/99-teardown.sh
```
