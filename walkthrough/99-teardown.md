# Teardown: Clean Up Gateway & `k3d` Cluster

[← Lab 07 — Audit Logs & TUI (Layer 7)](./07-audit-logs-and-tui.md) | [Lab Index](../README.md)

---

When you're done experimenting, remove the local `openshell` gateway registration and delete the `openshell-lab` `k3d` cluster cleanly.

## Option 1: Automated Script

Run [../scripts/99-teardown.sh](../scripts/99-teardown.sh):

```bash
./scripts/99-teardown.sh
```

## Option 2: Manual Commands

```bash
openshell gateway remove k3d-lab
k3d cluster delete openshell-lab
```

*(Optional: also remove the local agent image from Docker with `docker rmi demo-agent:local`.)*

---

[← Lab 07 — Audit Logs & TUI (Layer 7)](./07-audit-logs-and-tui.md) | [Lab Index](../README.md)
