#!/bin/bash
# Shared helpers for AeroSpace scripts.

# GUI apps (AeroSpace) don't inherit shell PATH — brew binaries live here.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# Lowest unused positive workspace number (fills gaps left by closed workspaces).
next_workspace_name() {
  local used n=1
  used=$(aerospace list-workspaces --all --format '%{workspace}' 2>/dev/null \
    | grep -E '^[0-9]+$' || true)
  while grep -qx "$n" <<<"$used"; do
    n=$((n + 1))
  done
  printf '%s\n' "$n"
}

# Pipe lines into choose. Prints selection, or nothing if cancelled.
# Usage: selection=$(some_command | choose_line) || true
choose_line() {
  choose || true
}
