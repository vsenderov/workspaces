#!/bin/bash
# ctrl-d — workspace overview (app: truncated title) → jump to selected workspace.
# LC_ALL=C strips non-ASCII; Finder / Cyrillic titles used to break choose.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

selection=$(
  aerospace list-windows --all --format '%{workspace} | %{app-name} | %{window-title}' \
    | LC_ALL=C tr -cd '[:print:]\n' \
    | sort \
    | awk -F '|' '{
        gsub(/^[ \t]+|[ \t]+$/, "", $1)
        gsub(/^[ \t]+|[ \t]+$/, "", $2)
        gsub(/^[ \t]+|[ \t]+$/, "", $3)
        t = substr($3, 1, 8)
        entry = $2 ": " t
        if ($1 != prev) {
          if (prev != "") print prev " - " apps
          prev = $1
          apps = entry
        } else {
          apps = apps "| " entry
        }
      }
      END { if (prev != "") print prev " - " apps }' \
    | choose_line
)
[[ -n "${selection}" ]] || exit 0

workspace=$(cut -d' ' -f1 <<<"$selection")
[[ -n "$workspace" ]] || exit 0

aerospace workspace "$workspace"
