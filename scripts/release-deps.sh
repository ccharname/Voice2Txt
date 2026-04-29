#!/bin/bash
# Pack the local sherpa-onnx.xcframework and publish it as a GitHub Release
# asset. Run this only when you bump the dependency version in
# scripts/dependencies.lock — it talks to the public release listing.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHERPA_DIR="$REPO_ROOT/Voice2Txt/SherpaOnnx"
LOCKFILE="$REPO_ROOT/scripts/dependencies.lock"

if [ ! -d "$SHERPA_DIR/sherpa-onnx.xcframework" ]; then
    echo "error: $SHERPA_DIR/sherpa-onnx.xcframework not found" >&2
    echo "       build it first or run scripts/setup-deps.sh against an existing release." >&2
    exit 1
fi

# Read sherpa entry from lockfile.
LOCK_LINE=$(grep -E '^sherpa-onnx\.xcframework\|' "$LOCKFILE" || true)
if [ -z "$LOCK_LINE" ]; then
    echo "error: no sherpa-onnx.xcframework entry in $LOCKFILE" >&2
    exit 1
fi

IFS='|' read -r _ VERSION URL EXPECTED_SHA <<< "$LOCK_LINE"
TAG=$(echo "$URL" | sed -E 's#.*/download/([^/]+)/.*#\1#')
ASSET_NAME=$(basename "$URL")

ARCHIVE="/tmp/$ASSET_NAME"
echo "Packing sherpa-onnx.xcframework v$VERSION → $ARCHIVE"
# Skip macOS xattrs and our local install marker so the archive only contains
# the actual framework. macOS bsdtar isn't byte-deterministic across runs, so we
# compute the SHA from the just-packed archive and write it back to the lockfile
# — that's the SHA users will verify on download.
COPYFILE_DISABLE=1 tar \
    --exclude='.installed-version' \
    --exclude='.DS_Store' \
    --no-xattrs \
    -cjf "$ARCHIVE" -C "$SHERPA_DIR" sherpa-onnx.xcframework

ACTUAL_SHA=$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')
echo "  archive SHA256: $ACTUAL_SHA"

if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    echo "  lockfile had:   $EXPECTED_SHA"
    echo "  → updating $LOCKFILE with the freshly packed archive's hash."
    # Replace just the sherpa-onnx.xcframework line, keeping the rest intact.
    awk -v new="sherpa-onnx.xcframework|$VERSION|$URL|$ACTUAL_SHA" \
        'BEGIN{FS=OFS="|"} /^sherpa-onnx\.xcframework\|/{print new; next} {print}' \
        "$LOCKFILE" > "$LOCKFILE.tmp" && mv "$LOCKFILE.tmp" "$LOCKFILE"
    EXPECTED_SHA="$ACTUAL_SHA"
    # Refresh local marker so setup-deps.sh on this machine doesn't re-download.
    printf '%s' "$VERSION" > "$SHERPA_DIR/sherpa-onnx.xcframework/.installed-version"
fi

if gh release view "$TAG" >/dev/null 2>&1; then
    echo "Release $TAG already exists — uploading ${ASSET_NAME} (will overwrite if present)..."
    gh release upload "$TAG" "$ARCHIVE" --clobber
else
    echo "Creating release $TAG and uploading ${ASSET_NAME}..."
    gh release create "$TAG" "$ARCHIVE" \
        --target main \
        --title "Build dependencies $TAG" \
        --notes "Pinned build artifacts for Voice2Txt. Consumed by scripts/setup-deps.sh via scripts/dependencies.lock.

- sherpa-onnx.xcframework $VERSION (universal arm64+x86_64)
  SHA256: $EXPECTED_SHA"
fi

echo
echo "Done. Verify with: ./scripts/setup-deps.sh"
