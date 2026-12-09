#!/bin/bash
# ctrl-shift-s — fuzzy-find a window and pull it onto the current workspace.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

selection=$(
  aerospace list-windows --all --format '%{window-id} | %{app-name} | %{window-title}' \
    | choose_line
)
[[ -n "${selection}" ]] || exit 0

window_id=$(cut -d '|' -f 1 <<<"$selection" | tr -d '[:space:]')
[[ -n "$window_id" ]] || exit 0

current=$(aerospace list-workspaces --focused)
aerospace move-node-to-workspace --window-id "$window_id" "$current"
aerospace focus --window-id "$window_id"
