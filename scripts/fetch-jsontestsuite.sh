#!/usr/bin/env bash
set -euo pipefail

# Pinned revision of nst/JSONTestSuite for reproducible conformance testing.
PINNED_COMMIT="1ef36fa01286573e846ac449e8683f8833c5b26a"
REPO_URL="https://github.com/nst/JSONTestSuite.git"
DEST="${1:-.zig-cache/JSONTestSuite}"

if [[ -d "$DEST/.git" ]]; then
    CURRENT_COMMIT="$(git -C "$DEST" rev-parse HEAD 2>/dev/null || true)"
    if [[ "$CURRENT_COMMIT" != "$PINNED_COMMIT" ]]; then
        git -C "$DEST" fetch --depth 1 origin "$PINNED_COMMIT"
        git -C "$DEST" checkout --detach "$PINNED_COMMIT"
    fi
else
    rm -rf "$DEST"
    mkdir -p "$DEST"
    git -C "$DEST" init -q
    git -C "$DEST" remote add origin "$REPO_URL"
    git -C "$DEST" fetch --depth 1 origin "$PINNED_COMMIT"
    git -C "$DEST" checkout --detach -q FETCH_HEAD
fi

ACTUAL_COMMIT="$(git -C "$DEST" rev-parse HEAD)"
if [[ "$ACTUAL_COMMIT" != "$PINNED_COMMIT" ]]; then
    echo "error: expected commit $PINNED_COMMIT, got $ACTUAL_COMMIT" >&2
    exit 1
fi

COUNT="$(find "$DEST/test_parsing" -maxdepth 1 -type f -name '*.json' | wc -l)"
if [[ "$COUNT" -ne 318 ]]; then
    echo "error: expected 318 JSONTestSuite test_parsing files, found $COUNT" >&2
    exit 1
fi

echo "JSONTestSuite ready at $DEST/test_parsing ($ACTUAL_COMMIT, $COUNT files)"
