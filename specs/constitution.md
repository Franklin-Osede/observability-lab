# Project Constitution

These principles bind every human and agent contribution. A change that violates
one is rejected even if all tests pass. Amending this file requires an explicit
decision by the project owner, recorded in the commit message.

**I. Reproducibility First.** Every incident must be reproducible from a script
and fully resettable to its baseline.

**II. Evidence Over Assumptions.** No recovery or performance claim without
measured evidence stored in `evidence/`.

**III. Minimal Infrastructure.** A new component is introduced only when an
incident requires it, never because it would make the architecture "more complete".

**IV. Human Diagnosis.** Automation must not diagnose or remediate incidents
during training. Scripts inject, measure, verify and reset; humans investigate
and fix.

**V. Experimental Integrity.** Offered load, duration and environment are
controlled. One independent variable changes per experiment. Load generation and
monitoring run apart from the component being broken whenever practical.

**VI. Safety by Design.** Fault injection may only target authorized lab
infrastructure. Every mutating script must pass the lab guard first.

**VII. Observability as Code.** Dashboards, metrics, alerts and configuration
are version controlled.

**VIII. Honest Engineering.** Measured results, assumptions and planned
capabilities are labelled as such. Thresholds marked *to be calibrated* are not
acceptance criteria until a real run has fixed them.
