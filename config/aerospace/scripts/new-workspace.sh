#!/bin/bash
# ctrl-n — create a new empty workspace on the focused monitor (no other-monitor bump).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

aerospace summon-workspace "$(next_workspace_name)"
