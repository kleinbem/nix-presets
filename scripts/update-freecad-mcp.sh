#!/usr/bin/env bash
# Bump the pinned freecad-mcp (neka-nat/freecad-mcp) in pkgs/freecad-mcp.nix to
# the latest tag. `nix-prefetch-url --unpack` on GitHub's tarball gives the same
# hash fetchFromGitHub expects, so no fake-hash build is needed.
# Usage: ./scripts/update-freecad-mcp.sh   (needs curl, jq, nix)
set -euo pipefail

cd "$(dirname "$0")/.."
PKG="pkgs/freecad-mcp.nix"
REPO_SLUG="neka-nat/freecad-mcp"

log() { echo -e "\033[0;32m[INFO]\033[0m  $*" >&2; }
err() {
  echo -e "\033[0;31m[ERROR]\033[0m $*" >&2
  exit 1
}

# ── 1. Latest tag ─────────────────────────────────────────────────────────
TAGS_JSON=$(curl -fsSL "https://api.github.com/repos/${REPO_SLUG}/tags")
LATEST_TAG=$(jq -r '.[0].name' <<<"$TAGS_JSON")
LATEST_REV=$(jq -r '.[0].commit.sha' <<<"$TAGS_JSON")
[[ -n $LATEST_TAG && $LATEST_TAG != "null" ]] || err "Could not fetch latest tag"
LATEST="${LATEST_TAG#v}"
[[ $LATEST =~ ^[0-9]+(\.[0-9]+)*$ ]] || err "Unexpected tag format: $LATEST"
[[ $LATEST_REV =~ ^[a-f0-9]{40}$ ]] || err "Unexpected commit SHA: $LATEST_REV"

CURRENT=$(grep -oP 'version = "\K[^"]+' "$PKG" | head -1)
if [[ $CURRENT == "$LATEST" ]]; then
  log "freecad-mcp already at $LATEST — nothing to do."
  exit 0
fi
log "Updating $CURRENT → $LATEST ($LATEST_REV)"

# ── 2. Prefetch the new source hash ──────────────────────────────────────────
log "Fetching source hash..."
NEW_HASH=$(nix-prefetch-url --unpack \
  "https://github.com/${REPO_SLUG}/archive/${LATEST_REV}.tar.gz" 2>/dev/null | tail -1)
[[ -n $NEW_HASH ]] || err "Could not get source hash"
NEW_HASH=$(nix hash convert --hash-algo sha256 --to sri "$NEW_HASH")
log "Source hash: $NEW_HASH"

# ── 3. Patch rev, hash, and version ──────────────────────────────────────────
CURRENT_REV=$(grep -oP 'rev = "\K[a-f0-9]{40}' "$PKG" | head -1)
CURRENT_HASH=$(grep -oP 'hash = "\K[^"]+' "$PKG" | head -1)

ORIG_PKG=$(mktemp)
VERIFIED=0
PATCHED_SHA=""
cp "$PKG" "$ORIG_PKG"
cleanup() {
  if [[ $VERIFIED -eq 0 && -f $ORIG_PKG ]]; then
    if [[ -z $PATCHED_SHA ]] || [[ $(sha256sum "$PKG" | awk '{print $1}') == "$PATCHED_SHA" ]]; then
      cp "$ORIG_PKG" "$PKG"
    else
      log "Skipping rollback of $PKG: file was modified externally during verification."
    fi
  fi
  rm -f "$ORIG_PKG"
}
trap cleanup EXIT

sed -i "s/rev = \"${CURRENT_REV}\"/rev = \"${LATEST_REV}\"/" "$PKG"
sed -i "s|hash = \"${CURRENT_HASH}\"|hash = \"${NEW_HASH}\"|" "$PKG"
sed -i "s/version = \"${CURRENT}\"/version = \"${LATEST}\"/" "$PKG"
PATCHED_SHA=$(sha256sum "$PKG" | awk '{print $1}')

# ── 4. Verify ────────────────────────────────────────────────────────────────
# Build the flake's package (same file and pinned nixpkgs as CI), so the check
# sees new deps or metadata as well as a bad hash.
log "Verifying build..."
nix build --no-link -L .#freecad-mcp
VERIFIED=1

log "Done. freecad-mcp $LATEST ($LATEST_REV) ready."
