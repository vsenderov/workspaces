#!/usr/bin/env bash
# Builds the patched AeroSpace (branch dump-tree in ~/src/AeroSpace) the way upstream packages it, wraps it in
# a local Homebrew tap (vsenderov/local, cask aerospace-patched) and switches brew from the official cask to it.
#
#   ~/src/aerospace-cask-setup.sh                         build, package, write the cask, switch over
#   VERSION=0.22.0-Beta ~/src/aerospace-cask-setup.sh     after rebasing dump-tree onto the new upstream tag
#   ~/src/aerospace-cask-setup.sh --build-only            build, package and write the cask; do not touch brew installs
#   ~/src/aerospace-cask-setup.sh --skip-build            reuse the zip in ~/src/aerospace-dist, rewrite the cask, switch over
#   VERSION=0.22.0-Beta ~/src/aerospace-cask-setup.sh --publish
#        build, publish the zip as a release of github.com/vsenderov/AeroSpace, bump the cask in
#        github.com/vsenderov/homebrew-tap (publish-aerospace-release.sh, needs GH_TOKEN or gh), then install
#        or upgrade vsenderov/tap/aerospace-patched on this Mac instead of using the local tap.
#        Combine with --skip-build to publish a zip that is already built.
#
# Optional environment: VERSION (upstream version, default 0.21.3-Beta), BRANCH (default dump-tree),
# CODESIGN_IDENTITY (default "-" = ad-hoc; a stable certificate keeps the Accessibility grant across updates).
set -euo pipefail

VERSION="${VERSION:-0.21.3-Beta}"
BRANCH="${BRANCH:-dump-tree}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-"-"}"
SRC="$HOME/src/AeroSpace"
DIST="$HOME/src/aerospace-dist"
CASK_VERSION="${VERSION}-dumptree"
ROOT_NAME="AeroSpace-v${CASK_VERSION}"
ZIP="$DIST/${ROOT_NAME}.zip"
TAP="vsenderov/local"
CASK="aerospace-patched"
LOG="$DIST/build-${CASK_VERSION}.log"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export PATH="/opt/homebrew/bin:$PATH"
unset NUKE_PATH

step() { echo; echo "==> $*"; }
warn() { echo "WARNING: $*" >&2; }

build_only=0; skip_build=0; publish=0
while [ $# -gt 0 ]; do
    case "$1" in
        --build-only) build_only=1 ;;
        --skip-build) skip_build=1 ;;
        --publish) publish=1 ;;
        --version) VERSION="$2"; shift ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
    esac
    shift
done
CASK_VERSION="${VERSION}-dumptree"; ROOT_NAME="AeroSpace-v${CASK_VERSION}"; ZIP="$DIST/${ROOT_NAME}.zip"; LOG="$DIST/build-${CASK_VERSION}.log"

# ---------------------------------------------------------------------------------------------------------
toolchain() {
    step "1/5 Toolchain for docs and shell completion"
    command -v brew >/dev/null || { echo "Homebrew not found"; exit 1; }
    # man pages: asciidoctor (the site build also needs pygments via bundler, the man pages do not)
    command -v asciidoctor >/dev/null || { echo "installing asciidoctor"; brew install asciidoctor; }
    # completions: build-shell-completion.sh compiles complgen with cargo and syntax-checks with zsh, fish and bash
    command -v cargo >/dev/null || { echo "installing rust"; brew install rust; }
    command -v fish >/dev/null || { echo "installing fish"; brew install fish; }
    command -v zsh >/dev/null || warn "zsh missing, the completion syntax check will fail"
    # the repo's scripts want bash 5
    /opt/homebrew/bin/bash --version 2>/dev/null | head -1 | grep -q 'version 5' || { echo "installing bash"; brew install bash; }
    echo "asciidoctor $(asciidoctor --version | head -1 | awk '{print $2}'), $(cargo --version), $(fish --version)"
}

# Runs in a subshell with errexit (see build_app). Same steps as build-release.sh, minus what a local build does
# not need: site docs, the universal binary and the maintainer's signing certificate.
build_steps() {
    cd "$SRC"
    ./generate.sh --build-version "$VERSION" --codesign-identity "$CODESIGN_IDENTITY" --generate-git-hash
    swift build -c release --product aerospace
    local cli; cli="$(swift build -c release --product aerospace --show-bin-path)/aerospace"
    ( cd xcode && xcodebuild clean build -scheme AeroSpace -destination "generic/platform=macOS" \
        -configuration Release -derivedDataPath .xcode-build \
        ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY="$CODESIGN_IDENTITY" )
    cp -R xcode/.xcode-build/Build/Products/Release/AeroSpace.app "$DIST/stage/$ROOT_NAME/"
    cp "$cli" "$DIST/stage/$ROOT_NAME/bin/aerospace"
    codesign --force -s "$CODESIGN_IDENTITY" "$DIST/stage/$ROOT_NAME/bin/aerospace"
    codesign --force --deep -s "$CODESIGN_IDENTITY" "$DIST/stage/$ROOT_NAME/AeroSpace.app"
}

build_app() {
    step "2a/5 Release app and CLI (log: $LOG)"
    cd "$SRC"
    [ "$(git rev-parse --abbrev-ref HEAD)" = "$BRANCH" ] || { echo "$SRC is not on branch $BRANCH"; exit 1; }
    git diff --quiet HEAD || { echo "$SRC has uncommitted changes to tracked files; commit or stash them first"; exit 1; }
    if git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null; then
        git merge-base --is-ancestor "v$VERSION" HEAD || warn "branch $BRANCH is not based on tag v$VERSION"
    else
        warn "no tag v$VERSION in $SRC (git fetch --tags?). Continuing."
    fi
    trap 'git -C "$SRC" checkout . >/dev/null 2>&1 || true' EXIT   # generate.sh rewrites tracked files; undo like build-release.sh
    mkdir -p "$DIST"
    rm -rf "$DIST/stage" && mkdir -p "$DIST/stage/$ROOT_NAME/bin"
    set +e
    ( set -e; build_steps ) >"$LOG" 2>&1
    local rc=$?
    set -e
    [ "$rc" = 0 ] || { echo "Build failed, last lines of $LOG:"; tail -25 "$LOG"; exit 1; }
    codesign -v "$DIST/stage/$ROOT_NAME/AeroSpace.app" && codesign -v "$DIST/stage/$ROOT_NAME/bin/aerospace"
    "$DIST/stage/$ROOT_NAME/bin/aerospace" dump-tree --help >/dev/null 2>&1 || "$DIST/stage/$ROOT_NAME/bin/aerospace" dump-tree --help 2>&1 | grep -q dump-tree \
        || { echo "built CLI lacks dump-tree"; exit 1; }
    echo "built $(git rev-parse --short HEAD) as AeroSpace $VERSION"
}

build_man() {
    step "2b/5 Man pages (same recipe as build-docs.sh, including aerospace-dump-tree.1)"
    cd "$SRC"
    local work="$DIST/work/man"
    rm -rf "$work" && mkdir -p "$work"
    cp -r ./docs/*.adoc ./docs/assets ./docs/util ./docs/config-examples ./docs/docinfo-footer.html "$work"
    ( cd "$work" && asciidoctor -b manpage aerospace*.adoc \
        && sed -E -i '' 's|\.~|\.\\[ti]|g; s|/~|/\\[ti]|g' aerospace-test.1 ) >>"$LOG" 2>&1 \
        || { echo "man page build failed, see $LOG"; tail -15 "$LOG"; exit 1; }
    mkdir -p "$DIST/stage/$ROOT_NAME/manpage"
    cp "$work"/*.1 "$DIST/stage/$ROOT_NAME/manpage/"
    [ -f "$DIST/stage/$ROOT_NAME/manpage/aerospace-dump-tree.1" ] || { echo "aerospace-dump-tree.1 missing"; exit 1; }
    echo "$(ls "$DIST/stage/$ROOT_NAME/manpage" | wc -l | tr -d ' ') man pages"
}

build_completions() {
    step "2c/5 Shell completions (compiles complgen the first time, a few minutes)"
    cd "$SRC"
    if ./build-shell-completion.sh >>"$LOG" 2>&1; then
        mkdir -p "$DIST/stage/$ROOT_NAME/shell-completion"
        cp -R .shell-completion/. "$DIST/stage/$ROOT_NAME/shell-completion/"
        grep -q dump-tree "$DIST/stage/$ROOT_NAME/shell-completion/zsh/_aerospace" && echo "completions include dump-tree" \
            || warn "completions do not mention dump-tree"
    else
        warn "completion build failed (see $LOG); the package will have no completions"
        tail -8 "$LOG" >&2
    fi
}

package() {
    step "2d/5 Package $ZIP"
    cd "$SRC"
    cp -R legal "$DIST/stage/$ROOT_NAME/legal"
    rm -f "$ZIP"
    ( cd "$DIST/stage" && zip -r -y -q "$ZIP" "$ROOT_NAME" )
    echo "$(du -h "$ZIP" | awk '{print $1}')  sha256 $(shasum -a 256 "$ZIP" | awk '{print $1}')"
}

# ---------------------------------------------------------------------------------------------------------
write_cask() {
    local dir="$1" zip="$2" listing="$3"   # listing: a directory laid out like the zip root (to see which files exist)
    local sha; sha="$(shasum -a 256 "$zip" | awk '{print $1}')"
    mkdir -p "$dir/Casks"
    {
        cat <<RUBY
cask "$CASK" do # GENERATED by aerospace-cask-setup.sh, do not edit: rerun the script
  version "$CASK_VERSION"
  sha256 "$sha"

  url "file://$zip"
  name "AeroSpace (patched)"
  desc "AeroSpace i3-like tiling window manager, with the dump-tree command"
  homepage "https://github.com/nikitabobko/AeroSpace"
  conflicts_with cask: "nikitabobko/tap/aerospace"

  depends_on macos: :ventura # macOS 13

  postflight_steps do
    run "/usr/bin/xattr", args: ["-d", "com.apple.quarantine", "{{staged_path}}/AeroSpace-v#{version}/bin/aerospace"], must_succeed: false
    run "/usr/bin/xattr", args: ["-d", "com.apple.quarantine", "{{appdir}}/AeroSpace.app"], must_succeed: false
  end

  app "AeroSpace-v#{version}/AeroSpace.app"
  binary "AeroSpace-v#{version}/bin/aerospace"
RUBY
        if [ -f "$listing/shell-completion/zsh/_aerospace" ]; then cat <<'RUBY'

  binary "AeroSpace-v#{version}/shell-completion/zsh/_aerospace",
         target: "#{HOMEBREW_PREFIX}/share/zsh/site-functions/_aerospace"
  binary "AeroSpace-v#{version}/shell-completion/bash/aerospace",
         target: "#{HOMEBREW_PREFIX}/etc/bash_completion.d/aerospace"
  binary "AeroSpace-v#{version}/shell-completion/fish/aerospace.fish",
         target: "#{HOMEBREW_PREFIX}/share/fish/vendor_completions.d/aerospace.fish"
RUBY
        fi
        echo
        for m in "$listing"/manpage/*.1; do echo "  manpage \"AeroSpace-v#{version}/manpage/$(basename "$m")\""; done
        cat <<'RUBY'

  caveats <<~EOS
    This is AeroSpace built from a local branch (upstream plus the dump-tree command), ad-hoc signed.
    macOS treats every new build as a new app: after install or update, switch AeroSpace on again in
    System Settings > Privacy & Security > Accessibility (remove the old entry first if it is stuck).
  EOS
end
RUBY
    } > "$dir/Casks/$CASK.rb"
}

switch_over() {
    step "3/5 Local tap $TAP and cask $CASK"
    if ! brew tap | grep -qx "$TAP"; then
        if brew tap-new --help 2>&1 | grep -q -- '--no-git'; then brew tap-new --no-git "$TAP"; else brew tap-new "$TAP"; fi
    else
        echo "tap $TAP exists"
    fi
    local tapdir; tapdir="$(brew --repository "$TAP")"
    write_cask "$tapdir" "$ZIP" "$DIST/stage/$ROOT_NAME"
    echo "wrote $tapdir/Casks/$CASK.rb"
    # Homebrew 7 only loads casks from non-official taps that are trusted.
    if brew trust --help >/dev/null 2>&1; then brew trust --tap "$TAP" || warn "brew trust --tap $TAP failed"; fi
    if [ "$build_only" = 1 ]; then echo "--build-only: stopping before the switch."; return; fi

    step "4/5 Switch brew from the official cask to $CASK"
    trap 'echo; echo "FAILED. To go back to the official build: brew install --cask nikitabobko/tap/aerospace (if brew refuses: brew trust --tap nikitabobko/tap)"' ERR
    echo "quitting AeroSpace"
    osascript -e 'tell application "AeroSpace" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do pgrep -x AeroSpace >/dev/null || break; sleep 0.5; done
    if pgrep -x AeroSpace >/dev/null; then pkill -x AeroSpace || true; sleep 1; fi
    if brew list --cask 2>/dev/null | grep -qx aerospace; then
        echo "uninstalling the official cask (removes /Applications/AeroSpace.app and its links)"
        brew uninstall --cask nikitabobko/tap/aerospace
    fi
    if brew list --cask 2>/dev/null | grep -qx "$CASK"; then
        echo "uninstalling the previous $CASK so the new build is installed"
        brew uninstall --cask "$TAP/$CASK"
    fi
    # a link left by install-patched-aerospace.sh would block brew's own link
    if [ -L /opt/homebrew/bin/aerospace ]; then
        case "$(readlink /opt/homebrew/bin/aerospace)" in
            */Caskroom/*) ;;
            *) rm -f /opt/homebrew/bin/aerospace ;;
        esac
    fi
    [ -L /opt/homebrew/bin/aerospace ] && [ ! -e /opt/homebrew/bin/aerospace ] && rm -f /opt/homebrew/bin/aerospace   # dangling
    rm -rf /tmp/aerospace-cask-brew-cache   # brew refuses to re-fetch a changed file:// zip from an old cache
    HOMEBREW_CACHE=/tmp/aerospace-cask-brew-cache brew install --cask "$TAP/$CASK"
    rm -rf /tmp/aerospace-cask-brew-cache
    brew untap nikitabobko/tap >/dev/null 2>&1 && echo "untapped nikitabobko/tap" || echo "(nikitabobko/tap left tapped)"
    tccutil reset Accessibility bobko.aerospace >/dev/null 2>&1 || true
    open -a /Applications/AeroSpace.app
    echo
    echo ">>> macOS asks for Accessibility access for AeroSpace: System Settings > Privacy & Security > Accessibility > switch it on."
    echo ">>> If the app quits meanwhile: open -a AeroSpace"
    echo "Waiting up to 3 minutes for AeroSpace ..."
    for _ in $(seq 1 90); do aerospace list-workspaces --focused >/dev/null 2>&1 && break; sleep 2; done
    trap - ERR

    step "5/5 Check"
    aerospace --version || true
    aerospace dump-tree --help 2>&1 | head -2 || true
    man -w aerospace-dump-tree || warn "man cannot find aerospace-dump-tree"
    brew list --cask | grep -i aerospace || true
    cat <<EOF2

Update recipe (the dump-tree patch is one commit on top of an upstream tag):
  cd ~/src/AeroSpace && git fetch upstream --tags && git checkout dump-tree && git rebase v0.22.0-Beta   (resolve conflicts, rebuild is automatic)
  VERSION=0.22.0-Beta ~/src/aerospace-cask-setup.sh
The script rebuilds, rewrites the cask with the new version and sha256, uninstalls the old patched cask and installs the new one.
Accessibility has to be granted again after every update (ad-hoc signature).

Rollback to the official build:
  brew uninstall --cask $TAP/$CASK
  brew install --cask nikitabobko/tap/aerospace      (if brew refuses: brew trust --tap nikitabobko/tap)
  (the old pre-patch app is also kept in ~/src/aerospace-backup-0.21.3, untouched)
EOF2
}

install_from_github_tap() {
    step "4/5 Install or upgrade vsenderov/tap/$CASK"
    trap 'echo; echo "FAILED. To go back to the official build: brew install --cask nikitabobko/tap/aerospace (if brew refuses: brew trust --tap nikitabobko/tap)"' ERR
    brew tap | grep -qx vsenderov/tap || brew tap vsenderov/tap
    git -C "$(brew --repository vsenderov/tap)" pull -q --ff-only || warn "could not refresh the vsenderov/tap checkout"
    if brew trust --help >/dev/null 2>&1; then brew trust --tap vsenderov/tap || warn "brew trust --tap vsenderov/tap failed"; fi
    osascript -e 'tell application "AeroSpace" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do pgrep -x AeroSpace >/dev/null || break; sleep 0.5; done
    if pgrep -x AeroSpace >/dev/null; then pkill -x AeroSpace || true; sleep 1; fi
    if brew list --cask 2>/dev/null | grep -qx aerospace; then brew uninstall --cask nikitabobko/tap/aerospace; fi
    local installed_from=""
    if brew list --cask 2>/dev/null | grep -qx "$CASK"; then
        installed_from="$(brew info --cask --json=v2 "$CASK" 2>/dev/null | python3 -c "import sys,json; print(json.load(sys.stdin)['casks'][0].get('tap',''))" 2>/dev/null || true)"
    fi
    if [ -n "$installed_from" ] && [ "$installed_from" != "vsenderov/tap" ]; then
        echo "removing $CASK from $installed_from"
        brew uninstall --cask "$installed_from/$CASK"
        installed_from=""
    fi
    if [ -z "$installed_from" ]; then brew install --cask "vsenderov/tap/$CASK"
    else brew upgrade --cask "vsenderov/tap/$CASK" || echo "(already the newest version)"; fi
    tccutil reset Accessibility bobko.aerospace >/dev/null 2>&1 || true
    open -a /Applications/AeroSpace.app
    echo ">>> Switch AeroSpace on again in System Settings > Privacy & Security > Accessibility."
    for _ in $(seq 1 90); do aerospace list-workspaces --focused >/dev/null 2>&1 && break; sleep 2; done
    trap - ERR
    step "5/5 Check"
    aerospace --version || true
    aerospace dump-tree --help 2>&1 | head -2 || true
    man -w aerospace-dump-tree || warn "man cannot find aerospace-dump-tree"
    brew list --cask | grep -i aerospace || true
}

main() {
    echo "AeroSpace $VERSION + dump-tree  ->  cask $TAP/$CASK $CASK_VERSION"
    if [ "$skip_build" = 0 ]; then
        toolchain
        step "2/5 Build and package"
        mkdir -p "$DIST"; : > "$LOG"
        build_app; build_man; build_completions; package
    else
        [ -f "$ZIP" ] || { echo "no $ZIP, run without --skip-build"; exit 1; }
        rm -rf "$DIST/stage" && mkdir -p "$DIST/stage" && ( cd "$DIST/stage" && unzip -q "$ZIP" )
        echo "reusing $ZIP"
    fi
    if [ "$publish" = 1 ]; then
        step "3/5 Publish the release and bump the cask in vsenderov/homebrew-tap"
        local pub; pub="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/publish-aerospace-release.sh"
        [ -x "$pub" ] || pub="$HOME/src/workspaces/patched-aerospace/publish-aerospace-release.sh"
        [ -x "$pub" ] || { echo "publish-aerospace-release.sh not found next to this script or in ~/src/workspaces/patched-aerospace"; exit 1; }
        VERSION="$VERSION" ZIP="$ZIP" SRC="$SRC" "$pub"
        [ "$build_only" = 1 ] || install_from_github_tap
    else
        switch_over
    fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main; fi
