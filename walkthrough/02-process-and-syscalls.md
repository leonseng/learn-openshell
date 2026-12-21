# Lab 02: Non-Root Process, Capabilities & Seccomp Controls (Layer 2 — Static)

[← Lab 01 — Split-Pod Boundary (Layer 1)](./01-split-pod-boundary.md) | [Lab Index](../README.md) | [Next: Lab 03 — Landlock Filesystem (Layer 3) →](./03-landlock-filesystem.md)

---

In **Layer 2**, OpenShell locks down process identity, Linux capabilities, privilege escalation, and system calls **statically** when the sandbox starts—and rejects unsafe policies before they ever reach a cluster.

> **How OpenShell divides its controls:**
> - **Always-Enforced Baselines:** Hardcoded by OpenShell on *every* sandbox with no YAML knob to disable them (e.g., Split-Pod `mTLS`, no `root`, all capabilities dropped, `NoNewPrivs`, Seccomp, default-deny egress).
> - **Static Policy YAML:** Configurable in YAML (`process`, `landlock`, `filesystem_policy`), locked into the kernel at sandbox creation.
> - **Dynamic Policy YAML:** Configurable in YAML (`network_policies`, `network_middlewares`) and **hot-reloadable live** with zero pod restart (starting in [Lab 04](./04-network-l7-binary-ssrf.md)).

---

## Step 2.1: Watch OpenShell reject a `root` policy offline

OpenShell **never** allows an agent to execute as `root` (UID `0`). Try linting [../policies/00-invalid-root.yaml](../policies/00-invalid-root.yaml):

```bash
$ openshell policy lint policies/00-invalid-root.yaml
Error:   × policy is invalid:
  │ - run_as_user must be 'sandbox' or a numeric UID/GID in range [1, 4294967294], got 'root'
  │ - run_as_group must be 'sandbox' or a numeric UID/GID in range [1, 4294967294], got 'root'

$ openshell policy lint policies/01-static-baseline.yaml
Policy is valid (offline): policies/01-static-baseline.yaml
```

---

## Step 2.2: Control Test — Run `demo-agent:local` *without* OpenShell

Launch the **exact same `demo-agent:local` image** as an ordinary Kubernetes Pod (`--rm` deletes it when finished) to inspect its default process state **and** try three real Linux kernel attack primitives:
1. **User-namespace breakout (`unshare -Ur id`):** Maps a process to `uid=0(root)` in a new user namespace (classic container-escape vector).
2. **Raw ICMP socket (`CAP_NET_RAW`):** Packet crafting / spoofing allowed in default Kubernetes pods.
3. **Process tracing (`ptrace`):** Memory inspection / code injection (normally allowed even for non-root users in Linux).

```bash
$ kubectl run plain-agent --rm -i --restart=Never \
  --image=demo-agent:local --image-pull-policy=Never -- \
  sh -c 'id; grep -E "NoNewPrivs|CapEff|CapBnd|Seccomp" /proc/self/status; unshare -Ur id'
uid=0(root) gid=0(root) groups=0(root)
CapEff:	00000000a80425fb
CapBnd:	00000000a80425fb
NoNewPrivs:	0
Seccomp:	0
Seccomp_filters:	0
uid=0(root) gid=0(root) groups=0(root)      # <-- unshare -Ur id succeeded!
pod "plain-agent" deleted from default namespace
```

```bash
$ kubectl run plain-agent --rm -i --restart=Never \
  --image=demo-agent:local --image-pull-policy=Never -- \
  python3 -u -c 'import ctypes, socket; print("ptrace:", ctypes.CDLL("libc.so.6").ptrace(0,0,0,0)); socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP); print("raw socket: OK")'
ptrace: 0                                   # <-- 0 = ptrace succeeded!
raw socket: OK                              # <-- CAP_NET_RAW allowed!
pod "plain-agent" deleted from default namespace
```

**Reading the output (mapped to their Kubernetes `securityContext` equivalents — OpenShell enforces all of these automatically):**
- **`uid=0(root)`** → `runAsNonRoot`: running as root inside the container.
- **`CapEff` / `CapBnd` (`a80425fb` → `0`)** → `capabilities.drop: ["ALL"]`: Linux capabilities grant specific kernel powers — crafting raw network packets, binding privileged ports, overriding file permissions, etc. Non-zero means some are enabled; `0000000000000000` means none. OpenShell drops all of them.
- **`NoNewPrivs: 0`** → `allowPrivilegeEscalation: false`: `0` allows a process to gain extra privileges; `1` locks it down.
- **`Seccomp: 0`** → `seccompProfile`: `0` means unfiltered kernel syscalls; `2` means dangerous syscalls are blocked (`Seccomp_filters` shows how many filter layers are active).

---

## Step 2.3: Run the exact same tests *inside* OpenShell

Now run the **identical two commands** inside `controls-demo` (same `demo-agent:local` image, zero Dockerfile changes):

```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  sh -c 'id; grep -E "NoNewPrivs|CapEff|CapBnd|Seccomp" /proc/self/status; unshare -Ur id'
uid=10001 gid=10001 groups=10001
CapEff:	0000000000000000
CapBnd:	0000000000000000
NoNewPrivs:	1
Seccomp:	2
Seccomp_filters:	6
unshare: unshare failed: Operation not permitted
```

```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  python3 -u -c 'import ctypes, socket; print("ptrace:", ctypes.CDLL("libc.so.6").ptrace(0,0,0,0)); socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP); print("raw socket: OK")'
ptrace: -1                                  # <-- -1 = blocked by Seccomp!
...
OSError: [Errno 93] Protocol not supported  # <-- raw socket blocked!
```

Compare against Step 2.2:
- **`uid=10001` (vs. `uid=0(root)`):** Forced non-root execution despite the image's default root user.
- **`CapEff` & `CapBnd` = `0` (vs. `a80425fb`) & `NoNewPrivs: 1`:** Every capability is dropped from both active permissions and the hard ceiling, and privilege escalation is locked.
- **`Seccomp: 2` (`6` filters) & all 3 attacks blocked:** The kernel rejects `unshare`, raw sockets, and `ptrace` outright.

*(Notice in [../policies/01-static-baseline.yaml](../policies/01-static-baseline.yaml) that the `process:` block only chooses **which** non-root UID/GID to run as (`sandbox` → `10001`). Dropping all Linux capabilities (`CapBnd: 0`), setting `NoNewPrivs: 1`, and enforcing Seccomp are **always-enforced baselines** with no YAML opt-out.)*

> [!NOTE]
> **Why `openshell sandbox exec` instead of `kubectl exec`?**
> In Linux, OpenShell's runtime controls (extra Seccomp filters, filesystem walls, and tunnel steering) attach to **PID 1's process tree**, not the whole container namespace. `openshell sandbox exec` runs as a child of PID 1 (`Seccomp_filters: 6`), whereas `kubectl exec` injects a sibling process outside PID 1:
>
> ```bash
> $ kubectl exec -n sandboxes default--controls-demo -c agent -- grep Seccomp /proc/self/status
> Seccomp:	2
> Seccomp_filters:	1   <-- Only K8s RuntimeDefault (missing OpenShell's 5 filters!)
> ```
>
> Always use `openshell sandbox exec` in these labs—and in production, restrict `pods/exec` RBAC on the `sandboxes` namespace to cluster admins only.

---

[← Lab 01 — Split-Pod Boundary (Layer 1)](./01-split-pod-boundary.md) | [Lab Index](../README.md) | [Next: Lab 03 — Landlock Filesystem (Layer 3) →](./03-landlock-filesystem.md)
