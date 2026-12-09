#!/bin/bash
# on-focused-monitor-changed — if the newly focused workspace has no windows,
# macOS keeps the previous app key (so ctrl-s/choose pops up on the old screen).
# Click the desktop under the mouse (already centered on the new monitor) to
# hand keyboard focus to this screen.
source "$(dirname "$0")/lib.sh"

count=$(aerospace list-windows --workspace focused --count 2>/dev/null || echo 1)
[[ "$count" == "0" ]] || exit 0

# Wait (max ~3s) until modifiers are released — ctrl+click would be a right-click.
osascript -l JavaScript -e '
ObjC.import("AppKit");
for (var i = 0; i < 150; i++) {
  if (($.NSEvent.modifierFlags & 0x1E0000) === 0) break; // shift|ctrl|alt|cmd
  delay(0.02);
}' >/dev/null 2>&1

cliclick c:.
exit 0
