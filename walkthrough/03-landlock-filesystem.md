# Lab 03: Kernel-Enforced Filesystem Walls with Landlock LSM (Layer 3 — Static)

[← Lab 02 — Process & Syscalls (Layer 2)](./02-process-and-syscalls.md) | [Lab Index](../README.md) | [Next: Lab 04 — Network, L7, Binary & SSRF (Layer 4) →](./04-network-l7-binary-ssrf.md)

---

In **Layer 3**, OpenShell locks the agent inside a kernel-enforced filesystem cage using **Landlock LSM** (Linux 5.13+).

Normal non-root permissions (`uid=10001`) still let an agent read any world-readable (`r--r--r--`) file and write anywhere owned by its UID—while tools like AppArmor/SELinux require root setup on the host node. Landlock lets OpenShell's unprivileged launcher enforce a **one-way, static allowlist** directly inside the Linux kernel across the agent and every subprocess it spawns: even if an unlisted file has `chmod 777`, the kernel returns `Permission denied`, and the rules **cannot be loosened** while the sandbox is running.

In [../policies/01-static-baseline.yaml](../policies/01-static-baseline.yaml), we configured:
- `landlock: compatibility: hard_requirement`
- `read_write`: `/tmp`, `/sandbox` (plus `include_workdir: true`)
- `read_only`: `/usr`, `/lib`, `/bin`, `/sbin`, `/etc`, `/proc`, `/dev`
- Everything else (such as `/var`, `/opt`, `/home`, `/root`): **implicitly DENIED**.

---

## Step 3.1: Writing inside an allowed `read_write` path works

```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  sh -c 'echo "hello landlock" > /tmp/test.txt && cat /tmp/test.txt'
hello landlock
```

---

## Step 3.2: Writing inside a `read_only` path is blocked

```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  sh -c 'touch /etc/hacked'
touch: cannot touch '/etc/hacked': Permission denied
```
*(Exits with code `1`.)*

---

## Step 3.3: Reading world-readable unlisted paths (`/var`, `/opt`) is blocked!

Why not just test `ls /root`? Because `/root` is `drwx------` (`0700`) in Linux anyway, so a non-root user would get `Permission denied` even *without* Landlock!

Instead, check `/var` and `/opt`—both are **`drwxr-xr-x` (`0755`, world-readable by everyone)** under standard UNIX permissions, yet neither is listed in [../policies/01-static-baseline.yaml](../policies/01-static-baseline.yaml):

```bash
$ openshell -g k3d-lab sandbox exec controls-demo --no-tty --no-login-shell -- \
  sh -c 'ls -ld /var /opt; ls /var; ls /opt'
drwxr-xr-x 1 root root 4096 ... /var
drwxr-xr-x 2 root root 4096 ... /opt
ls: cannot open directory '/var': Permission denied
ls: cannot open directory '/opt': Permission denied
```
*(Even though `ls -ld` shows `/var` and `/opt` are `drwxr-xr-x`, Landlock blocks opening or reading anything inside them with `Permission denied`!)*

---

[← Lab 02 — Process & Syscalls (Layer 2)](./02-process-and-syscalls.md) | [Lab Index](../README.md) | [Next: Lab 04 — Network, L7, Binary & SSRF (Layer 4) →](./04-network-l7-binary-ssrf.md)
