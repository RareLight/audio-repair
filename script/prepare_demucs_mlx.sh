#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
revision=781a74d927401f2f7ee807343cd7300ff8938d1d
build="$root/build/demucs-integration"
source="$build/upstream"
target="$root/models/demucs-mlx-v1"
if [[ -e "$target" ]]; then
    "$target/demucs-mlx-swift" verify-assets --cache "$target/weights"
    exit
fi

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    for xcode in /Applications/Xcode.app /Applications/Xcode-beta.app; do
        if DEVELOPER_DIR="$xcode/Contents/Developer" xcrun metal --version >/dev/null 2>&1; then
            export DEVELOPER_DIR="$xcode/Contents/Developer"
            break
        fi
    done
fi
if ! xcrun metal --version >/dev/null 2>&1; then
    echo 'Select an Xcode installation with the Metal Toolchain using DEVELOPER_DIR.' >&2
    exit 1
fi

mkdir -p "$build" "$root/models"
lock="$build/.prepare.lock"
if ! mkdir "$lock"; then
    echo 'Another Demucs preparation is using this checkout.' >&2
    exit 1
fi
stage=""
trap 'if [[ -n "$stage" && -d "$stage" ]]; then rm -rf -- "$stage"; fi; rmdir "$lock"' EXIT
if [[ -e "$target" ]]; then
    "$target/demucs-mlx-swift" verify-assets --cache "$target/weights"
    exit
fi
if [[ ! -d "$source/.git" ]]; then
    git init -q "$source"
    git -C "$source" fetch --depth 1 https://github.com/ssmall256/demucs-mlx-swift.git "$revision"
    git -C "$source" checkout --detach FETCH_HEAD
fi
if [[ "$(git -C "$source" rev-parse HEAD)" != "$revision" ]]; then
    echo "Expected the pinned Demucs source at $source" >&2
    exit 1
fi

(
    cd "$source"
    xcodebuild -scheme demucs-mlx-swift -configuration Release \
        -destination 'platform=macOS,arch=arm64,variant=macos' \
        -derivedDataPath "$build/xcode" -clonedSourcePackagesDirPath "$build/packages" \
        -onlyUsePackageVersionsFromResolvedFile MTL_IGNORE_WARNINGS=YES build
)

stage="$(mktemp -d "$root/models/.demucs-mlx.XXXXXX")"
products="$build/xcode/Build/Products/Release"
cp "$products/demucs-mlx-swift" "$source/LICENSE" "$stage/"
cp -R "$products/mlx-swift_Cmlx.bundle" "$stage/"
mkdir "$stage/weights"
hub=https://huggingface.co/ssmall256/demucs-mlx/resolve/main
curl -q --fail --location --retry 2 "$hub/htdemucs_config.json" -o "$stage/weights/htdemucs_config.json"
if [[ -n "${DEMUCS_PREPARED_WEIGHTS:-}" ]]; then
    cp "$DEMUCS_PREPARED_WEIGHTS" "$stage/weights/htdemucs.safetensors"
else
    curl -q --fail --location --retry 2 "$hub/htdemucs.safetensors" -o "$stage/weights/htdemucs.safetensors"
fi
"$stage/demucs-mlx-swift" verify-assets --cache "$stage/weights"
if [[ -e "$target" ]]; then
    echo "Another preparation created $target. Verify its assets before use." >&2
    exit 1
fi
mv "$stage" "$target"
echo "Prepared Demucs in $target"
