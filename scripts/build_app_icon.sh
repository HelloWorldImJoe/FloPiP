#!/bin/bash
set -euo pipefail

source_dir="$1"
resources_dir="$2"
work_dir="$3"
minimum_macos="$4"

# Use the existing high-resolution .icns as the single source for all Finder icon sizes.
catalog="$work_dir/Assets.xcassets"
app_icon="$catalog/AppIcon.appiconset"
mkdir -p "$resources_dir" "$app_icon" "$work_dir/compiled"
/usr/bin/iconutil -c iconset -o "$work_dir/AppIcon.iconset" "$source_dir/AppIcon.icns"
printf '%s\n' '{"info":{"author":"xcode","version":1}}' > "$catalog/Contents.json"
{
    printf '{"images":[\n'
    separator=""
    for size in 16 32 128 256 512; do
        for scale in 1 2; do
            dimensions="${size}x${size}"
            suffix=""
            if [[ "$scale" == 2 ]]; then suffix="@2x"; fi
            filename="icon_${dimensions}${suffix}.png"
            cp "$work_dir/AppIcon.iconset/$filename" "$app_icon/$filename"
            printf '%s{"filename":"%s","idiom":"mac","scale":"%sx","size":"%s"}' \
                "$separator" "$filename" "$scale" "$dimensions"
            separator=$',\n'
        done
    done
    printf '\n],"info":{"author":"xcode","version":1}}\n'
} > "$app_icon/Contents.json"

xcrun actool --compile "$work_dir/compiled" --platform macosx \
    --minimum-deployment-target "$minimum_macos" --app-icon AppIcon \
    --output-partial-info-plist "$work_dir/asset-info.plist" "$catalog"

# A valid build must have the named catalog icon and the standalone legacy fallback.
test -s "$work_dir/compiled/Assets.car"
test "$(/usr/bin/plutil -extract CFBundleIconName raw "$work_dir/asset-info.plist")" = AppIcon
cp "$work_dir/compiled/Assets.car" "$source_dir/AppIcon.icns" "$source_dir/AppIcon.png" "$resources_dir/"
