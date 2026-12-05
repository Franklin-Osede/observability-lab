# SPEC-001 — Lab foundation

## Objective

Provide a safe, reproducible base on the existing local Multipass Kubernetes
cluster on which incident experiments can run: verified tooling, a safety guard
that confines every script to the lab, separate planes for the system under
test and the measuring tools, and a monitoring stack.

## Requirements

- **FR-001** A single command checks that the required local tools are present.
- **FR-002** The same command checks the lab cluster read-only: nodes Ready,
  architecture, capacity, cgroup version of the workload node.
- **FR-003** A safety guard refuses to act unless the target is the lab
  cluster (explicit context, private API server, no cloud nodes, exact node
  list). Every script that talks to the cluster calls it first and pins
  `--context` on every call.
- **FR-004** Node roles are configured, not hard-coded: one *workload* node for
  the service under test, one *platform* node for monitoring. Load is generated
  outside the workload node (from the host Mac by default).
- **FR-005** Prometheus and Grafana run on the platform node, installed from
  version-controlled configuration, with exemplar storage enabled.
- **FR-006** Node role labels use neutral names (`lab.io/pool: workload |
  platform`). Nothing visible on dashboards may reveal which node a fault will
  target (needed later for blind mode).

## Non-functional requirements

- Local execution only, no paid resources. ARM64 (Apple Silicon) compatible.
- Idempotent setup. Read-only checks never modify the cluster.
- Cluster-specific values live in `lab.env` (git-ignored), never in the repo.

## Out of scope

Creating or rebuilding the Multipass cluster, Loki, Tempo, Alertmanager rules,
any chaos framework or operator, cloud deployment.
