#!/usr/bin/env bash
# Publishes a patched AeroSpace zip (built by aerospace-cask-setup.sh) as a release of the fork
# vsenderov/AeroSpace and points the cask in vsenderov/homebrew-tap at it.
#
#   VERSION=0.22.0-Beta ./publish-aerospace-release.sh     (VERSION is the upstream version, default 0.21.3-Beta)
#
# Token: GH_TOKEN, GITHUB_TOKEN or VSENDEROV_GH_TOKEN from the environment, otherwise `gh auth token`.
# It needs push access to the fork and to the tap. The token is only sent in headers, never written anywhere.
# Optional: ZIP (default ~/src/aerospace-dist/AeroSpace-v<VERSION>-dumptree.zip), SRC (default ~/src/AeroSpace),
# COMMIT (default: HEAD of SRC), REPLACE_ASSET=1 to replace an existing asset whose sha256 differs.
# Nothing is force-pushed: the fork only receives a new tag, the tap a normal commit.
set -euo pipefail

VERSION="${VERSION:-0.21.3-Beta}"
CASK_VERSION="${VERSION}-dumptree"
TAG="v${CASK_VERSION}"
ROOT_NAME="AeroSpace-v${CASK_VERSION}"
ZIP="${ZIP:-$HOME/src/aerospace-dist/${ROOT_NAME}.zip}"
SRC="${SRC:-$HOME/src/AeroSpace}"
FORK="vsenderov/AeroSpace"
TAP_REPO="vsenderov/homebrew-tap"
CASK="aerospace-patched"
AUTHOR_NAME="Viktor Senderov"
AUTHOR_EMAIL="vsenderov@gmail.com"

step() { echo; echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-${VSENDEROV_GH_TOKEN:-}}}"
[ -n "$TOKEN" ] || TOKEN="$(gh auth token 2>/dev/null || true)"
[ -n "$TOKEN" ] || die "no GitHub token: set GH_TOKEN or log in with gh"
GIT_AUTH="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')"
api() { curl -fsS -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" "$@"; }
api_status() { curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" "$@"; }
jget() { python3 -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
sha_of() { if command -v shasum >/dev/null; then shasum -a 256 "$1" | awk '{print $1}'; else sha256sum "$1" | awk '{print $1}'; fi; }
gitauth() { git -c "http.https://github.com/.extraheader=$GIT_AUTH" "$@"; }

step "Zip"
[ -f "$ZIP" ] || die "$ZIP not found (build it with aerospace-cask-setup.sh)"
SHA="$(sha_of "$ZIP")"
LISTING="$(unzip -Z1 "$ZIP")"
grep -qx "$ROOT_NAME/AeroSpace.app/Contents/MacOS/AeroSpace" <<<"$LISTING" || die "zip root is not $ROOT_NAME/"
grep -qx "$ROOT_NAME/bin/aerospace" <<<"$LISTING" || die "zip has no bin/aerospace"
HAS_COMPLETIONS=0; grep -qx "$ROOT_NAME/shell-completion/zsh/_aerospace" <<<"$LISTING" && HAS_COMPLETIONS=1
echo "$ZIP"; echo "sha256 $SHA, completions: $HAS_COMPLETIONS, man pages: $(grep -c "^$ROOT_NAME/manpage/.*\.1$" <<<"$LISTING" || true)"

step "Tag $TAG on $FORK"
if [ "$(api_status "https://api.github.com/repos/$FORK/git/ref/tags/$TAG")" = 200 ]; then
    echo "tag exists"
else
    COMMIT="${COMMIT:-$(git -C "$SRC" rev-parse HEAD)}"
    git -C "$SRC" cat-file -e "$COMMIT^{commit}" 2>/dev/null || die "commit $COMMIT not in $SRC"
    gitauth -C "$SRC" push "https://github.com/$FORK.git" "$COMMIT:refs/tags/$TAG"
    echo "pushed tag $TAG -> $COMMIT"
fi

step "Release $TAG"
NOTES="$(cat <<NOTES
AeroSpace ${VERSION} with one extra commit: the read-only command \`aerospace dump-tree\`.

\`aerospace dump-tree [--workspace <name>]\` prints the exact layout tree of a workspace as JSON:
nested containers with their orientation and layout, sizes (pixels and per mille), focus order,
floating, macOS fullscreen and hidden-app windows. It changes nothing.
[Workspaces](https://github.com/vsenderov/workspaces) uses it to rename a workspace without losing its layout.
The man page is \`aerospace-dump-tree(1)\`.

- Built locally from the \`dump-tree\` branch, Apple silicon (arm64) only.
- Ad-hoc signed, not notarized.
- macOS treats every ad-hoc signed build as a new app, so after installing or updating,
  switch AeroSpace on again in System Settings > Privacy & Security > Accessibility.

Install with Homebrew: \`brew install --cask vsenderov/tap/aerospace-patched\` (see https://github.com/vsenderov/homebrew-tap).

zip sha256: \`${SHA}\`
NOTES
)"
if [ "$(api_status "https://api.github.com/repos/$FORK/releases/tags/$TAG")" = 200 ]; then
    REL="$(api "https://api.github.com/repos/$FORK/releases/tags/$TAG")"
else
    # Releases list drafts too; reuse a draft with this tag if there is one.
    REL="$(api "https://api.github.com/repos/$FORK/releases?per_page=100" | python3 -c "
import sys,json
for r in json.load(sys.stdin):
    if r['tag_name']==sys.argv[1]: print(json.dumps(r)); break" "$TAG")"
    if [ -z "$REL" ]; then
        REL="$(python3 -c "import json,sys; print(json.dumps({'tag_name':sys.argv[1],'name':'AeroSpace '+sys.argv[2]+' + dump-tree','body':sys.argv[3],'draft':True}))" "$TAG" "$VERSION" "$NOTES" \
            | api -X POST "https://api.github.com/repos/$FORK/releases" -d @-)"
        echo "created draft release"
    fi
fi
REL_ID="$(jget "d['id']" <<<"$REL")"

ASSET_NAME="${ROOT_NAME}.zip"
ASSET="$(jget "next((json.dumps(a) for a in d['assets'] if a['name']=='$ASSET_NAME'), '')" <<<"$REL")"
if [ -n "$ASSET" ]; then
    DIGEST="$(jget "d.get('digest') or ''" <<<"$ASSET")"
    if [ "$DIGEST" = "sha256:$SHA" ]; then
        echo "asset already uploaded with the same sha256"
        ASSET=keep
    elif [ "${REPLACE_ASSET:-0}" = 1 ]; then
        api -X DELETE "https://api.github.com/repos/$FORK/releases/assets/$(jget "d['id']" <<<"$ASSET")"
        echo "deleted the old asset"; ASSET=""
    else
        die "release already has $ASSET_NAME with another sha256 (${DIGEST:-unknown}); rerun with REPLACE_ASSET=1"
    fi
fi
if [ "$ASSET" != keep ]; then
    curl -fsS -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/zip" \
        --data-binary "@$ZIP" "https://uploads.github.com/repos/$FORK/releases/$REL_ID/assets?name=$ASSET_NAME" >/dev/null
    echo "uploaded $ASSET_NAME"
fi
python3 -c "import json,sys; print(json.dumps({'draft':False,'body':sys.argv[1]}))" "$NOTES" \
    | api -X PATCH "https://api.github.com/repos/$FORK/releases/$REL_ID" -d @- >/dev/null
URL="https://github.com/$FORK/releases/download/$TAG/$ASSET_NAME"
GOT="$(curl -fsSL "$URL" | { if command -v shasum >/dev/null; then shasum -a 256; else sha256sum; fi; } | awk '{print $1}')"
[ "$GOT" = "$SHA" ] || die "downloaded asset sha256 $GOT differs from $SHA"
echo "published: https://github.com/$FORK/releases/tag/$TAG"

step "Cask in $TAP_REPO"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
gitauth clone -q "https://github.com/$TAP_REPO.git" "$WORK/tap"
mkdir -p "$WORK/tap/Casks"
{
    cat <<RUBY
cask "$CASK" do
  version "$CASK_VERSION"
  sha256 "$SHA"

  url "https://github.com/$FORK/releases/download/v#{version}/AeroSpace-v#{version}.zip"
  name "AeroSpace (patched)"
  desc "AeroSpace i3-like tiling window manager, with the dump-tree command"
  homepage "https://github.com/$FORK"

  conflicts_with cask: "nikitabobko/tap/aerospace"
  depends_on arch: :arm64
  depends_on macos: :ventura # macOS 13

  postflight_steps do
    run "/usr/bin/xattr", args: ["-d", "com.apple.quarantine", "{{staged_path}}/AeroSpace-v#{version}/bin/aerospace"], must_succeed: false
    run "/usr/bin/xattr", args: ["-d", "com.apple.quarantine", "{{appdir}}/AeroSpace.app"], must_succeed: false
  end

  app "AeroSpace-v#{version}/AeroSpace.app"
  binary "AeroSpace-v#{version}/bin/aerospace"
RUBY
    if [ "$HAS_COMPLETIONS" = 1 ]; then cat <<'RUBY'

  binary "AeroSpace-v#{version}/shell-completion/zsh/_aerospace",
         target: "#{HOMEBREW_PREFIX}/share/zsh/site-functions/_aerospace"
  binary "AeroSpace-v#{version}/shell-completion/bash/aerospace",
         target: "#{HOMEBREW_PREFIX}/etc/bash_completion.d/aerospace"
  binary "AeroSpace-v#{version}/shell-completion/fish/aerospace.fish",
         target: "#{HOMEBREW_PREFIX}/share/fish/vendor_completions.d/aerospace.fish"
RUBY
    fi
    cat <<'RUBY'

  Dir["#{staged_path}/AeroSpace-v#{version}/manpage/*"].each { |man| manpage man }

  caveats <<~EOS
    This is AeroSpace built from the dump-tree branch of https://github.com/vsenderov/AeroSpace
    (upstream release plus the read-only `aerospace dump-tree` command), ad-hoc signed, Apple silicon only.
    macOS treats every new build as a new app: after install or update, switch AeroSpace on again in
    System Settings > Privacy & Security > Accessibility (remove the old entry first if it is stuck).
  EOS
end
RUBY
} > "$WORK/tap/Casks/$CASK.rb"
cd "$WORK/tap"
if git diff --quiet && [ -z "$(git status --porcelain)" ]; then
    echo "cask already up to date"
else
    git add "Casks/$CASK.rb"
    git -c user.name="$AUTHOR_NAME" -c user.email="$AUTHOR_EMAIL" commit -q -m "aerospace-patched $CASK_VERSION"
    gitauth pull -q --rebase
    gitauth push -q origin HEAD
    echo "pushed $CASK $CASK_VERSION"
fi
echo
echo "Done. Update a Mac with: brew update && brew upgrade --cask vsenderov/tap/aerospace-patched"
