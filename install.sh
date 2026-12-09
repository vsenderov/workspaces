#!/usr/bin/env bash
# Installs the Workspaces panel and the AeroSpace configuration from this repository.
#
#   ./install.sh                  link the config into ~/.config/aerospace, build and install Workspaces.app
#   ./install.sh --copy           copy the config instead of linking it
#   ./install.sh --no-brew        do not install the helper tools (choose-gui, cliclick) with Homebrew
#   ./install.sh --no-app         do not build Workspaces.app
#   ./install.sh --karabiner      also install config/karabiner/karabiner.json (swaps the left Cmd and Option keys)
#   ./install.sh --help
#
# Existing files are never overwritten: they are renamed to NAME.bak-YYYYmmdd-HHMMSS first.
# AeroSpace itself is not installed here, see the README (patched AeroSpace).
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dest="$HOME/.config/aerospace"
stamp="$(date +%Y%m%d-%H%M%S)"
mode=link brew_tools=1 build_app=1 karabiner=0

for arg in "$@"; do
    case "$arg" in
        --copy) mode=copy ;;
        --no-brew) brew_tools=0 ;;
        --no-app) build_app=0 ;;
        --karabiner) karabiner=1 ;;
        -h|--help) sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

step() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

backup() {   # move an existing file, directory or link out of the way
    local path="$1"
    if [ -e "$path" ] || [ -L "$path" ]; then
        mv "$path" "$path.bak-$stamp"
        echo "backed up $path -> $path.bak-$stamp"
    fi
}

place() {    # place SRC DST: link or copy, backing up whatever is at DST
    local src="$1" dst="$2"
    if [ "$mode" = link ] && [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then echo "already linked: $dst"; return; fi
    backup "$dst"
    mkdir -p "$(dirname "$dst")"
    if [ "$mode" = link ]; then ln -s "$src" "$dst"; else cp -R "$src" "$dst"; fi
    echo "$mode: $dst"
}

if [ "$brew_tools" = 1 ] || [ "$build_app" = 1 ]; then
    [ "$(uname)" = Darwin ] || { echo "Building and Homebrew steps need macOS. Use --no-app --no-brew to only place the config." >&2; exit 1; }
fi

step "AeroSpace"
if [ -x /opt/homebrew/bin/aerospace ] || [ -x /usr/local/bin/aerospace ] || command -v aerospace >/dev/null 2>&1; then
    aerospace --version 2>/dev/null | head -1 || true
    if aerospace dump-tree --help >/dev/null 2>&1; then
        echo "dump-tree is available: rename keeps the layout"
    else
        warn "this AeroSpace has no dump-tree command: rename falls back to a plain move of the windows (see the README, patched AeroSpace)"
    fi
else
    warn "aerospace not found. Install the patched AeroSpace first (see the README); continuing with the config."
fi

if [ "$brew_tools" = 1 ]; then
    step "Helper tools"
    command -v brew >/dev/null || { echo "Homebrew is required: https://brew.sh" >&2; exit 1; }
    # choose-gui: fuzzy pickers (ctrl-s, ctrl-shift-s); cliclick: click-empty-monitor.sh
    for formula in choose-gui cliclick; do
        if brew list --formula "$formula" >/dev/null 2>&1; then echo "$formula present"; else brew install "$formula"; fi
    done
fi

step "AeroSpace configuration -> $dest"
mkdir -p "$dest"
if [ -e "$HOME/.aerospace.toml" ]; then
    warn "$HOME/.aerospace.toml exists and AeroSpace refuses to start with two configs"
    backup "$HOME/.aerospace.toml"
fi
chmod +x "$repo"/config/aerospace/scripts/*.sh
place "$repo/config/aerospace/aerospace.toml" "$dest/aerospace.toml"
place "$repo/config/aerospace/scripts" "$dest/scripts"

if [ "$karabiner" = 1 ]; then
    step "Karabiner-Elements"
    place "$repo/config/karabiner/karabiner.json" "$HOME/.config/karabiner/karabiner.json"
fi

if [ "$build_app" = 1 ]; then
    step "Workspaces.app"
    command -v swiftc >/dev/null || { echo "swiftc not found: run xcode-select --install" >&2; exit 1; }
    "$repo/build.sh"
fi

step "Reload"
if command -v aerospace >/dev/null 2>&1 && aerospace reload-config >/dev/null 2>&1; then
    echo "AeroSpace reloaded the configuration"
else
    echo "AeroSpace is not running (or not allowed yet): start it and grant Accessibility access, then run: aerospace reload-config"
fi
cat <<'MSG'

Done. Remaining manual steps:
  - System Settings > Privacy & Security > Accessibility: switch AeroSpace on.
  - Optional Mission Control fix (tiny windows): defaults write com.apple.dock expose-group-apps -bool true && killall Dock
  - Try it: ctrl+d opens the workspace panel, ctrl+shift+r renames the current workspace.
MSG
