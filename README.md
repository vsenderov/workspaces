# Workspaces

A tiny native overview panel for [AeroSpace](https://github.com/nikitabobko/AeroSpace) workspaces,
replacing the text pickers on ctrl+d / ctrl+shift+d. One card per non-empty workspace, in numeric
order, with monitor, a "current" marker, app icons and full window titles (Unicode-safe: data is read
as JSON from the `aerospace` CLI). No dependencies, one `main.swift`, AeroSpace stays in charge.

- `Workspaces go` jumps to the picked workspace (`aerospace workspace N`).
- `Workspaces send` moves the focused window there and stays put (`aerospace move-node-to-workspace --window-id ID N`).
- `Workspaces rename` renames the current workspace. AeroSpace cannot rename in place, so the windows move
  to the new name, which is created on the same monitor. With the patched AeroSpace (`aerospace dump-tree`)
  the layout is replayed: the exact tree (nested containers, h/v, tiles or accordion), the sizes, the
  focus order and AeroSpace fullscreen are rebuilt; native macOS fullscreen and hidden-app windows can only
  be moved across. With stock AeroSpace it falls back to a plain move of the windows. The old workspace
  disappears once empty. The field starts with the current name selected; Enter applies, Esc cancels. Input
  is trimmed; empty or unchanged input does nothing; an existing name (any case) or `next`/`prev`/`focused`
  or a leading `-` is refused with an inline message, never merged.
- `Workspaces replay OLD NEW [--monitor NAME] [--focus ID] [--ids 1,2,3] [--dry-run]` is the headless helper
  that rename starts detached (the panel must exit at once: synchronous aerospace calls while it lives stall
  AeroSpace for ~1.6 s). `--dry-run` prints the commands without running them. Offline test hooks:
  `replay --plan dump.json NEW`, `replay --plan-sizes old.json cur.json`; `tests/replay_sim.py` checks the
  planner against a model of AeroSpace's tree commands on random trees.
- `Workspaces --dump` prints the parsed model; `--snapshot out.png [send|rename] [type=17] [enter] [fake=name]`
  renders the panel to a PNG (`enter` only shows the rename validation, `fake=` adds a test workspace).

Every aerospace call is logged with its exit code and stderr to `~/Library/Logs/Workspaces.log`.
Test hooks running the same code as Enter: `--rename-to NAME`, `--go-to NAME`, `--send-to NAME`.

Workspaces are sorted numbers first (numerically), then names (alphabetically). Search also matches names.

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
    ctrl-shift-r = 'exec-and-forget ~/Applications/Workspaces.app/Contents/MacOS/Workspaces rename'

    [[on-window-detected]]
        if.app-id = 'com.vsenderov.workspaces'
        run = 'layout floating'
        check-further-callbacks = false

The binary is launched directly (not via `open`) so the panel appears instantly. A new launch replaces
an open panel. The old `jump-workspace.sh` / `send-to-workspace.sh` scripts still work as a fallback.
