#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

configuration=release
output=dist
name="XREAL Control"
if [[ "${1:-}" == --preview ]]; then
  configuration=debug
  output=.build/preview
  name="XREAL Preview"
elif [[ $# -ne 0 ]]; then
  echo "Usage: Scripts/package.sh [--preview]" >&2
  exit 2
fi

swift build -c "$configuration"
bin_dir="$(swift build -c "$configuration" --show-bin-path)"
app="$output/$name.app"
contents="$app/Contents"
iconset=.build/AppIcon.iconset
mkdir -p "$contents/MacOS" "$contents/Resources" "$iconset"
swiftc -O -parse-as-library Sources/XrealControl/Device/Controls.swift Sources/XrealControl/Views/GlassesArtwork.swift Scripts/Icon.swift -o .build/MakeIcon
.build/MakeIcon "$iconset"
iconutil -c icns "$iconset" -o "$contents/Resources/AppIcon.icns"
install -m 755 "$bin_dir/XrealControl" "$contents/MacOS/XrealControl"
cp Resources/Info.plist "$contents/Info.plist"
cp LICENSE "$contents/Resources/LICENSE"
if [[ "$configuration" == debug ]]; then
  plutil -replace CFBundleIdentifier -string local.xreal.preview "$contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "$name" "$contents/Info.plist"
  plutil -replace CFBundleName -string "$name" "$contents/Info.plist"
fi
plutil -lint "$contents/Info.plist"
codesign --force --sign "${SIGN_IDENTITY:--}" --options runtime --timestamp=none "$app"
codesign --verify --strict --verbose=2 "$app"
if [[ "$configuration" == release ]]; then
  install -m 755 "$bin_dir/xreal" "$output/xreal"
  codesign --force --sign "${SIGN_IDENTITY:--}" --identifier local.xreal.control.cli --options runtime --timestamp=none "$output/xreal"
  codesign --verify --strict "$output/xreal"
  # Only the two distributable products go into the archive.
  archive_dir="$(mktemp -d .build/package.XXXXXX)"
  ditto "$app" "$archive_dir/$name.app"
  ditto "$output/xreal" "$archive_dir/xreal"
  ditto -c -k --sequesterRsrc "$archive_dir" "$output/XREAL-Control.zip"
  echo "Built $output/xreal and $output/XREAL-Control.zip"
fi
echo "Built $app"
