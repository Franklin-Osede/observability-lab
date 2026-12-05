#!/usr/bin/env bash
# Run the lab safety guard on its own. Read-only. Exit 0 = safe to proceed.
set -euo pipefail
# shellcheck source=scripts/lib/guard.sh
source "$(dirname "$0")/lib/guard.sh"
lab_guard
