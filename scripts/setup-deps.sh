#!/bin/bash
# Install pinned build dependencies for Voice2Txt.
# Reads scripts/dependencies.lock; for each entry, downloads the artifact (if
# missing or hash-mismatched) and extracts it into the right place.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCKFILE="$REPO_ROOT/scripts/dependencies.lock"
SHERPA_DEST="$REPO_ROOT/Voice2Txt/SherpaOnnx"

if [ ! -f "$LOCKFILE" ]; then
    echo "error: lockfile not found at $LOCKFILE" >&2
    exit 1
fi

verify_sha256() {
    local file="$1"
    local expected="$2"
    local actual
    actual="$(shasum -a 256 "$file" | awk '{print $1}')"
    [ "$actual" = "$expected" ]
}

install_sherpa_xcframework() {
    local version="$1" url="$2" sha="$3"
    local target="$SHERPA_DEST/sherpa-onnx.xcframework"
    local marker="$target/.installed-version"

    if [ -d "$target" ] && [ -f "$marker" ] && [ "$(cat "$marker")" = "$version" ]; then
        echo "sherpa-onnx.xcframework already at version $version (skipping)"
        return 0
    fi

    local tmp
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT

    local archive="$tmp/sherpa-onnx.xcframework.tar.bz2"
    echo "Downloading sherpa-onnx.xcframework $version (~34MB)…"
    echo "  $url"
    curl -fL --progress-bar -o "$archive" "$url"

    echo "Verifying SHA256…"
    if ! verify_sha256 "$archive" "$sha"; then
        echo "error: SHA256 mismatch — expected $sha" >&2
        echo "       got      $(shasum -a 256 "$archive" | awk '{print $1}')" >&2
        exit 1
    fi

    echo "Extracting into $SHERPA_DEST…"
    rm -rf "$target"
    mkdir -p "$SHERPA_DEST"
    tar xjf "$archive" -C "$SHERPA_DEST"
    printf '%s' "$version" > "$marker"
    echo "sherpa-onnx.xcframework installed at version $version."
}

# Iterate the lockfile.
while IFS='|' read -r name version url sha; do
    case "$name" in
        ''|\#*) continue ;;
    esac
    case "$name" in
        sherpa-onnx.xcframework) install_sherpa_xcframework "$version" "$url" "$sha" ;;
        *) echo "warning: unknown dependency '$name' in lockfile, skipping" >&2 ;;
    esac
done < "$LOCKFILE"

echo
echo "All build dependencies installed."
echo "Next:"
echo "  ./scripts/setup-models.sh   # download ASR models if you plan to use sherpa engine"
echo "  xcodebuild -scheme Voice2Txt -configuration Release -skipPackagePluginValidation build"
