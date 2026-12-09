#!/bin/bash
# ctrl-shift-d — pick a workspace from overview and move the focused window there.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

selection=$(
  aerospace list-windows --all --format '%{workspace} | %{app-name}' \
    | sort \
    | awk -F '|' '{
        gsub(/^[ \t]+|[ \t]+$/, "", $1)
        gsub(/^[ \t]+|[ \t]+$/, "", $2)
        if ($1 != prev) {
          if (prev != "") print prev " - " apps
          prev = $1
          apps = $2
        } else {
          apps = apps ", " $2
        }
      }
      END { if (prev != "") print prev " - " apps }' \
    | choose_line
)
[[ -n "${selection}" ]] || exit 0

workspace=$(cut -d' ' -f1 <<<"$selection")
[[ -n "$workspace" ]] || exit 0

aerospace move-node-to-workspace "$workspace"
