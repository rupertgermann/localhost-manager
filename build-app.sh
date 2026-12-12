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
bundle="build/Localhost Manager.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
binaries=()
for arch in "${arches[@]}"; do
    args=("${options[@]}")
    if [[ -n "$arch" ]]; then args+=(--arch "$arch"); fi
    swift build "${args[@]}"
    bin=$(swift build "${args[@]}" --show-bin-path)
    binaries+=("$bin/LokalhostManager")
done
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
echo "$PWD/$bundle"
