#!/bin/bash
# ctrl-s — fuzzy-find a window by title and focus it (jumps to its workspace).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

selection=$(
  aerospace list-windows --all --format '%{window-id} | %{app-name} | %{window-title}' \
    | choose_line
)
[[ -n "${selection}" ]] || exit 0

window_id=$(cut -d '|' -f 1 <<<"$selection" | tr -d '[:space:]')
[[ -n "$window_id" ]] || exit 0

aerospace focus --window-id "$window_id"
