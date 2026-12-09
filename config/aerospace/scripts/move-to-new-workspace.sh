#!/bin/bash
# ctrl-shift-n — push focused window to a new workspace on this monitor, stay here.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
window_id=$(aerospace list-windows --focused --format '%{window-id}')
new_ws=$(next_workspace_name)
# Summon first so the new workspace is created on the focused monitor (not main).
aerospace summon-workspace "$new_ws"
aerospace move-node-to-workspace --window-id "$window_id" "$new_ws"
# Return to the original workspace without the window.
aerospace workspace-back-and-forth