# Workspaces

A tiny native overview panel for [AeroSpace](https://github.com/nikitabobko/AeroSpace) workspaces,
replacing the text pickers on ctrl+d / ctrl+shift+d. One card per non-empty workspace, in numeric
order, with monitor, a "current" marker, app icons and full window titles (Unicode-safe: data is read
as JSON from the `aerospace` CLI). No dependencies, one `main.swift`, AeroSpace stays in charge.

- `Workspaces go` jumps to the picked workspace (`aerospace workspace N`).
- `Workspaces send` moves the focused window there and stays put (`aerospace move-node-to-workspace --window-id ID N`).
- `Workspaces --dump` prints the parsed model; `--snapshot out.png [send] [type=17]` renders the panel to a PNG.

## Keys

| Key | Action |
| --- | --- |
| 0–9 | workspace number (multi-digit: 1 then 7 = 17); prefix matches are tinted, the best match selected |
| letters | filter by app name or window title (case-insensitive, several words all must match) |
| ↵ / click | go (or send). A typed number with no match goes to / sends to that new workspace |
| ← → ↑ ↓ | move the selection |
| ⌫ / ⌥⌫ | delete a character / clear the active field; Tab switches field |
| esc, ⌘W, losing focus | cancel and quit |

## Build

    ./build.sh        # swiftc -O, ad-hoc signed, installs ~/Applications/Workspaces.app

## aerospace.toml

    ctrl-d = 'exec-and-forget ~/Applications/Workspaces.app/Contents/MacOS/Workspaces go'
    ctrl-shift-d = 'exec-and-forget ~/Applications/Workspaces.app/Contents/MacOS/Workspaces send'

    [[on-window-detected]]
        if.app-id = 'com.vsenderov.workspaces'
        run = 'layout floating'
        check-further-callbacks = false

The binary is launched directly (not via `open`) so the panel appears instantly. A new launch replaces
an open panel. The old `jump-workspace.sh` / `send-to-workspace.sh` scripts still work as a fallback.
