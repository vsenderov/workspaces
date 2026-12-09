# Workspaces

A small native macOS panel for [AeroSpace](https://github.com/nikitabobko/AeroSpace) workspaces,
plus my complete AeroSpace configuration.
Install the patched AeroSpace with Homebrew, run `./install.sh`, and the whole setup is back on a new Mac.

The panel replaces text pickers for jumping between workspaces.
It shows one card per non-empty workspace, in numeric order, with the monitor, a marker for the current workspace, app icons and the full window titles.
Titles survive intact, including Cyrillic, because the data is read as JSON from the `aerospace` command line tool.
It is one Swift file (`main.swift`) with no dependencies, and AeroSpace stays in charge of all window management.

## What is in this repository

| Path | What it is |
| --- | --- |
| `main.swift`, `build.sh` | The Workspaces app: source, and a script that builds, signs and installs it |
| `tests/replay_sim.py` | Simulation that checks the rename planner against a model of AeroSpace's tree commands |
| `config/aerospace/aerospace.toml` | My AeroSpace configuration |
| `config/aerospace/scripts/` | Shell scripts that the configuration calls (pickers, new workspace, empty monitor click) |
| `config/karabiner/karabiner.json` | Optional keyboard remapping (swaps the left Cmd and Option keys) |
| `patched-aerospace/aerospace-cask-setup.sh` | Builds my patched AeroSpace from source; installs it through a local tap, or publishes it with `--publish` |
| `patched-aerospace/publish-aerospace-release.sh` | Uploads a built zip as a release of my fork and bumps the cask in my Homebrew tap |
| `install.sh` | Puts the configuration in place and builds the app |

## Commands

- `Workspaces go` opens the panel and jumps to the picked workspace (`aerospace workspace N`).
- `Workspaces send` opens the panel and moves the focused window to the picked workspace.
  Focus stays where it is (`aerospace move-node-to-workspace --window-id ID N`).
- `Workspaces rename` renames the current workspace.
  AeroSpace cannot rename a workspace in place, because the name is its identity.
  So the windows move to the new name, which is created on the same monitor, and the old workspace disappears once it is empty.
  With the patched AeroSpace (see below) the layout is replayed:
  the exact tree with nested containers, horizontal or vertical, tiles or accordion, the sizes, the focus order and AeroSpace fullscreen.
  Native macOS fullscreen windows and windows of hidden apps cannot be rebuilt and are only moved across.
  With stock AeroSpace the rename falls back to a plain move of the windows.
  The field starts with the current name selected.
  Enter applies and Esc cancels.
  Input is trimmed, and empty or unchanged input does nothing.
  An existing name (in any letter case), `next`, `prev`, `focused` or a name that starts with `-` is refused with an inline message, never merged.
- `Workspaces replay OLD NEW [--monitor NAME] [--focus ID] [--ids 1,2,3] [--dry-run]` is the headless helper that rename starts in the background.
  The panel has to exit at once, because a synchronous `aerospace` call while it is alive stalls AeroSpace for about 1.6 seconds.
  `--dry-run` prints the commands without running them.
  The offline test hooks are `replay --plan dump.json NEW` and `replay --plan-sizes old.json cur.json`.
- `Workspaces --dump` prints the parsed workspace model.
- `Workspaces --snapshot out.png [send|rename] [type=17] [enter] [fake=name]` renders the panel to a PNG.
- `--rename-to NAME`, `--go-to NAME` and `--send-to NAME` run the same code as Enter, for testing.

Every `aerospace` call is logged with its arguments, exit code, timing and stderr to `~/Library/Logs/Workspaces.log`.
Workspaces are sorted numbers first (numerically), then names (alphabetically).

### Panel keys

| Key | Action |
| --- | --- |
| 0 to 9 | Workspace number; several digits make a longer number (1 then 7 is 17). Prefix matches are tinted and the best match is selected |
| letters | Filter by app name or window title, case-insensitive; several words must all match |
| Enter or click | Go (or send). A typed number with no match goes to, or sends to, that new workspace |
| arrow keys | Move the selection |
| Backspace, Option+Backspace | Delete a character, or clear the active field. Tab switches field |
| Esc, Cmd+W, losing focus | Cancel and quit |

## Requirements

- macOS 13 or newer, and the Xcode command line tools (`xcode-select --install`) to build the app.
- [AeroSpace](https://github.com/nikitabobko/AeroSpace) 0.21.3-Beta or newer.
  For the layout-preserving rename you need the patched build with the `dump-tree` command (next section).
- [choose-gui](https://github.com/chipsenkbeil/choose) for the fuzzy window pickers on `ctrl-s` and `ctrl-shift-s`.
- [cliclick](https://github.com/BlueM/cliclick) for `click-empty-monitor.sh`.
- Optional: [Karabiner-Elements](https://karabiner-elements.pqrs.org) for `config/karabiner/karabiner.json`.

`install.sh` installs choose-gui and cliclick with Homebrew if they are missing.

## Patched AeroSpace (dump-tree)

AeroSpace has no way to read back the layout of a workspace, so a rename cannot rebuild it.
My patch adds one read-only command, `aerospace dump-tree`,
which prints a workspace tree: nesting, orientation, layout, sizes, focus order and fullscreen state.
Workspaces replays that dump under the new name.
The patch is a single commit on top of an upstream release tag,
on the `dump-tree` branch of my fork: <https://github.com/vsenderov/AeroSpace/tree/dump-tree>.
It also adds a man page, `aerospace-dump-tree(1)`.

### Install on a new Mac

The patched build is published as a release of the fork
and installed from my Homebrew tap, <https://github.com/vsenderov/homebrew-tap>:

```sh
brew tap vsenderov/tap
brew trust --tap vsenderov/tap        # Homebrew 7 only loads casks from third-party taps you trust
brew uninstall --cask nikitabobko/tap/aerospace 2>/dev/null   # the official cask conflicts with it
brew install --cask vsenderov/tap/aerospace-patched
```

Then switch AeroSpace on in System Settings, Privacy & Security, Accessibility.
The build is ad-hoc signed and Apple silicon only,
and macOS treats every ad-hoc signed build as a new app,
so the switch is needed again after each update.
Continue with [Install](#install) below.

Updating the installed build is `brew update && brew upgrade --cask vsenderov/tap/aerospace-patched`.

### Build a new version (when upstream releases)

The checkout lives in `~/src/AeroSpace`, with my fork as `origin`
and the official repository as the remote named `upstream`:

```sh
mkdir -p ~/src && cd ~/src
git clone https://github.com/vsenderov/AeroSpace.git
cd AeroSpace
git remote add upstream https://github.com/nikitabobko/AeroSpace.git
git fetch upstream --tags
git checkout dump-tree
```

An older checkout that was cloned from the official repository is fixed with
`git -C ~/src/AeroSpace remote rename origin upstream`
and `git -C ~/src/AeroSpace remote add origin https://github.com/vsenderov/AeroSpace.git`.

To move the patch to a new upstream release, rebase and publish:

```sh
cd ~/src/AeroSpace
git fetch upstream --tags
git checkout dump-tree
git rebase v0.22.0-Beta                 # resolve conflicts if there are any
VERSION=0.22.0-Beta ~/src/workspaces/patched-aerospace/aerospace-cask-setup.sh --publish
```

The script needs full Xcode and Homebrew.
It builds the app, the command line tool, the man pages and the shell completions,
packages them like an upstream release (`AeroSpace-v<version>-dumptree.zip`),
and with `--publish` runs `publish-aerospace-release.sh`:
it pushes the tag `v<version>-dumptree` to the fork,
creates the release with the zip,
and commits the new version and sha256 to the cask in the tap.
It needs a GitHub token with push access to both repositories,
in `GH_TOKEN` or through `gh auth login`.
Then it upgrades the cask on this Mac.
The rebased `dump-tree` branch itself is not pushed, because that would need a force push;
the release tag marks the patched commit.

Without `--publish` the script keeps everything on the machine:
it writes a local tap (`vsenderov/local`) whose cask points at the zip on disk.
That is useful for trying a build before publishing it.

### Roll back to the official build

```sh
brew uninstall --cask vsenderov/tap/aerospace-patched
brew install --cask nikitabobko/tap/aerospace
```

Without the patch everything else works, and the rename falls back to a plain move of the windows.

## Install

```sh
git clone https://github.com/vsenderov/workspaces.git
cd workspaces
./install.sh
```

`install.sh` does the following:

1. Checks that AeroSpace is installed and whether it has `dump-tree`.
2. Installs choose-gui and cliclick with Homebrew if they are missing (`--no-brew` skips this).
3. Links `config/aerospace/aerospace.toml` and `config/aerospace/scripts` into `~/.config/aerospace` (`--copy` copies them instead).
   Anything that is already there is renamed to `NAME.bak-YYYYmmdd-HHMMSS`, and so is a stray `~/.aerospace.toml`, because AeroSpace refuses to start with two configurations.
4. Optionally installs the Karabiner configuration (`--karabiner`).
5. Builds `Workspaces.app` with `build.sh` and installs it to `~/Applications` (`--no-app` skips this).
6. Reloads the AeroSpace configuration if AeroSpace is running.

Then grant AeroSpace the Accessibility permission, if you have not done so.
The app is ad-hoc signed and not notarized.

To build only the app, run `./build.sh`.
It compiles `main.swift` with `swiftc -O`, signs it ad hoc and installs it to `~/Applications/Workspaces.app` (bundle id `com.vsenderov.workspaces`).

The configuration refers to the app by its full path, `~/Applications/Workspaces.app/Contents/MacOS/Workspaces`.
The binary is started directly, not through `open`, so that the panel appears instantly.
A new launch replaces a panel that is still open.

## Key bindings

These are derived from `config/aerospace/aerospace.toml`.
The panel itself is bound to `ctrl-d`, `ctrl-shift-d` and `ctrl-shift-r`.

### Main mode

| Key | Action |
| --- | --- |
| `ctrl-shift-e` | Pause or resume AeroSpace (`enable toggle`); the emergency switch |
| `ctrl-h` | Focus left, crossing monitor edges |
| `ctrl-j` | Focus down, crossing monitor edges |
| `ctrl-k` | Focus up, crossing monitor edges |
| `ctrl-l` | Focus right, crossing monitor edges |
| `ctrl-left` | Focus left, crossing monitor edges |
| `ctrl-down` | Focus down, crossing monitor edges |
| `ctrl-up` | Focus up, crossing monitor edges |
| `ctrl-right` | Focus right, crossing monitor edges |
| `ctrl-shift-h` | Move the window left, crossing monitor edges |
| `ctrl-shift-j` | Move the window down, crossing monitor edges |
| `ctrl-shift-k` | Move the window up, crossing monitor edges |
| `ctrl-shift-l` | Move the window right, crossing monitor edges |
| `ctrl-shift-left` | Join the window with its left neighbour |
| `ctrl-shift-down` | Join with the neighbour below |
| `ctrl-shift-up` | Join with the neighbour above |
| `ctrl-shift-right` | Join with the right neighbour |
| `ctrl-shift-r` | **Rename the current workspace** (Workspaces `rename`, keeps the layout) |
| `ctrl-f` | Toggle floating and tiling for the window |
| `ctrl-slash` | Toggle tiles orientation (horizontal or vertical) |
| `ctrl-enter` | Toggle accordion orientation (horizontal or vertical) |
| `ctrl-minus` | Shrink the window (`resize smart -50`) |
| `ctrl-equal` | Grow the window (`resize smart +50`) |
| `ctrl-tab` | Workspace back and forth |
| `ctrl-shift-tab` | Move the current workspace to the next monitor |
| `ctrl-shift-sectionSign` | Move the current workspace to the previous monitor |
| `alt-tab` | Previous workspace, wrapping around |
| `alt-shift-tab` | Next workspace, wrapping around |
| `ctrl-shift-semicolon` | Enter service mode |
| `ctrl-s` | Fuzzy-find a window by title and focus it (`focus-window.sh`, needs choose-gui) |
| `ctrl-shift-s` | Fuzzy-find a window and pull it onto this workspace (`pull-window.sh`, needs choose-gui) |
| `ctrl-d` | **Workspace panel: jump** to a workspace (Workspaces `go`) |
| `ctrl-shift-d` | **Workspace panel: send** the focused window to a workspace, and stay (Workspaces `send`) |
| `ctrl-n` | New empty workspace on the focused monitor (`new-workspace.sh`) |
| `ctrl-shift-n` | Move the focused window to a new workspace and stay here (`move-to-new-workspace.sh`) |

### Service mode

Enter it with `ctrl-shift-semicolon`.

| Key | Action |
| --- | --- |
| `esc` | Reload the config and return to main mode |
| `r` | Flatten the workspace tree, back to main |
| `f` | Toggle floating and tiling, back to main |
| `backspace` | Close all windows but the current one, back to main |
| `ctrl-shift-h` | Join with left, back to main |
| `ctrl-shift-j` | Join with down, back to main |
| `ctrl-shift-k` | Join with up, back to main |
| `ctrl-shift-l` | Join with right, back to main |

### Events and window rules

- When the focused monitor changes, the mouse moves to the centre of that monitor.
  If the newly focused workspace is empty, `click-empty-monitor.sh` clicks the desktop under the mouse, so that keyboard focus moves to that screen.
- These windows open floating, with no workspace pinning:
  the Workspaces panel, the Keeper password manager, Notes, Finder, and the Zotero dialogs Quick Format, Citation, Preferences and Settings.
- Workspaces float freely across monitors.
  There is no workspace-to-monitor assignment; `ctrl-n` uses `summon-workspace` so that a new workspace appears on the focused monitor.

## Scripts

All scripts live in `config/aerospace/scripts/` and share `lib.sh` (a PATH that includes Homebrew, a function for the lowest unused workspace number, and the `choose` wrapper).

| Script | Used by | Purpose |
| --- | --- | --- |
| `focus-window.sh` | `ctrl-s` | Fuzzy-find a window by title and focus it |
| `pull-window.sh` | `ctrl-shift-s` | Fuzzy-find a window and pull it onto the current workspace |
| `new-workspace.sh` | `ctrl-n` | New empty workspace on the focused monitor |
| `move-to-new-workspace.sh` | `ctrl-shift-n` | Send the focused window to a new workspace and stay |
| `click-empty-monitor.sh` | monitor change event | Click the desktop on an empty monitor to give it keyboard focus |
| `jump-workspace.sh`, `send-to-workspace.sh` | not bound | Text-picker versions of `ctrl-d` and `ctrl-shift-d`, kept as a fallback |

## Other settings

- Mission Control shows tiny windows unless windows are grouped by app: `defaults write com.apple.dock expose-group-apps -bool true && killall Dock`.
- The Karabiner file swaps the left Cmd and Option keys on two external keyboards, and maps Option+L to lock the screen.
  It contains the USB vendor and product ids of those keyboards, so adjust it before using it on other hardware.

## Tests

`python3 tests/replay_sim.py /path/to/Workspaces [iterations] [seed]` feeds the plans that the Swift planner prints for random trees into a model of AeroSpace's tree commands, and checks that the rebuilt tree equals the original.
It needs a built `Workspaces` binary, so it runs on macOS.
The rest of the app is checked by running it against a live AeroSpace.

## License

MIT, see [LICENSE](LICENSE).
