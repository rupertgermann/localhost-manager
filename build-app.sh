#!/bin/bash
set -eu
cd "$(dirname "$0")"

# SwiftPM's multi-arch Xcode build cannot resolve SwiftTerm's build-tool plugin.
# Build each requested architecture with native SwiftPM and combine the executables.
arches=()
options=(-c release)
while (($#)); do
    case "$1" in
        --arch) arches+=("${2:?Missing architecture after --arch}"); shift 2 ;;
        *) options+=("$1"); shift ;;
    esac
done
if ((${#arches[@]} == 0)); then arches=(""); fi
binaries=()
for arch in "${arches[@]}"; do
    args=("${options[@]}")
    if [[ -n "$arch" ]]; then args+=(--arch "$arch"); fi
    swift build "${args[@]}"
    bin=$(swift build "${args[@]}" --show-bin-path)
    binaries+=("$bin/LokalhostManager")
done

mkdir -p build
staging=$(mktemp -d build/.app.XXXXXXXX)
trap 'rm -rf "$staging"' EXIT
name="Localhost Manager.app"
bundle="$staging/$name"
destination="build/$name"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
if ((${#binaries[@]} == 1)); then
    cp -X "${binaries[0]}" "$bundle/Contents/MacOS/LokalhostManager"
else
    xcrun lipo -create "${binaries[@]}" -output "$bundle/Contents/MacOS/LokalhostManager"
fi
cp -fX Resources/AppIcon.icns Resources/SwiftTerm-LICENSE LICENSE "$bundle/Contents/Resources/"
ditto --norsrc "$bin/SwiftTerm_SwiftTerm.bundle" "$bundle/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
ditto --norsrc "$bin/LokalhostManager_LokalhostManager.bundle" "$bundle/Contents/Resources/LokalhostManager_LokalhostManager.bundle"
cp -X Info.plist "$bundle/Contents/"
# Remove the debug map's absolute paths before signing the distributable.
xcrun strip -S "$bundle/Contents/MacOS/LokalhostManager"
if xcrun strings -a "$bundle/Contents/MacOS/LokalhostManager" | grep -Eq '/Users/|/home/|/private/tmp/|/var/folders/'; then
    echo "Build-machine paths remain in the executable." >&2
    exit 1
fi
codesign --force --options runtime --sign - "$bundle"
codesign --verify --strict "$bundle"
touch "$bundle"

# Swap on the same volume so even a failed replacement leaves the old app intact.
# After a successful swap the exit trap removes the old app from staging.
mode=install
if [[ -e "$destination" || -L "$destination" ]]; then
    if [[ -L "$destination" || ! -f "$destination/Contents/Info.plist" || ! -x "$destination/Contents/MacOS/LokalhostManager" ]]; then
        echo "Refusing to replace an unexpected file or directory at $destination." >&2
        exit 1
    fi
    mode=swap
fi
swift - "$bundle" "$destination" "$mode" <<'SWIFT'
import Darwin
let args = CommandLine.arguments
let flag = args[3] == "swap" ? RENAME_SWAP : RENAME_EXCL
guard renamex_np(args[1], args[2], UInt32(flag)) == 0 else {
    perror("Installing verified app")
    exit(1)
}
SWIFT
echo "$PWD/$destination"
