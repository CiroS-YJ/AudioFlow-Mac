#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
mode=${1:-build}
if [[ "$mode" != public && "$mode" != package ]]; then
    if profile=$(git config --local --get audioflow.profile); then
        exec python3 scripts/delivery.py "$mode" "$profile"
    elif [[ $# != 0 ]]; then
        echo "Missing local delivery profile" >&2
        exit 1
    fi
fi
if [[ "$mode" == package ]]; then
    # Internal staging only. Delivery is gated separately by signature and seal checks.
    [[ $# == 5 && "$3" == <-> && "$4" =~ ^[A-F0-9]{40}$ ]] || exit 64
    bundle=$2
    number=$3
    identity=$4
    out=$5
else
    bundle=local.AudioFlow.community
    number=1
    identity=${SIGN_IDENTITY:--}
    out="Candidates/community-$(git rev-parse --short=12 HEAD)"
fi
run=${run:-"$HOME/Library/Caches/AudioFlow"}
mkdir -p "$run/cache" "$run/tmp"
export CLANG_MODULE_CACHE_PATH="$run/cache"
test -z "$(git status --porcelain)"
commit=$(git rev-parse HEAD)
app="$out/AudioFlow.app"
target="$(uname -m)-apple-macosx14.4"
clang -target "$target" -std=c11 -O2 -Wall -Werror -c Fade.c -o "$run/tmp/Fade.o"
clang -target "$target" -std=c11 -O2 -Wall -Werror -c Meter.c -o "$run/tmp/Meter.o"
clang -target "$target" -std=c11 -Wall -Werror Tests/render.c "$run/tmp/Fade.o" "$run/tmp/Meter.o" -o "$run/tmp/render"
"$run/tmp/render"
clang -target "$target" -std=c11 -Wall -Werror Tests/segments.c "$run/tmp/Meter.o" -o "$run/tmp/segments"
"$run/tmp/segments"
swiftc -enable-bare-slash-regex "$run/tmp/Meter.o" -warnings-as-errors -target "$target" -import-objc-header Fade.h "$run/tmp/Fade.o" Control.swift Mirror.swift Output.swift Player.swift Music.swift Cloud.swift Route.swift Content.swift PlayerLocator.swift Adaptive.swift LoginItem.swift Processing.swift Tests/main.swift -o "$run/tmp/test"
"$run/tmp/test"
mkdir -p "${out:h}"
mkdir "$out"
cp BrowserTest.html "$out/"
mkdir -p "$app/Contents/MacOS"
swiftc -enable-bare-slash-regex "$run/tmp/Meter.o" -target "$target" -import-objc-header Fade.h "$run/tmp/Fade.o" -warnings-as-errors -O *.swift -o "$app/Contents/MacOS/AudioFlow"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleName</key><string>AudioFlow</string>
<key>CFBundleExecutable</key><string>AudioFlow</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>CFBundleVersion</key><string>$number</string>
<key>SourceCommit</key><string>$commit</string>
<key>LSMinimumSystemVersion</key><string>14.4</string>
<key>LSUIElement</key><true/>
<key>NSAudioCaptureUsageDescription</key><string>仅实时判断 iPhone 镜像有无声音，或处理自适应响度和网易云音乐渐变，不存储、不上传。</string>
<key>NSAppleEventsUsageDescription</key><string>读取音乐的曲目标识、音量和播放状态，在其他应用输出时渐隐暂停，并在结束后恢复。</string>
</dict></plist>
PLIST
codesign -s "$identity" --options runtime --entitlements AudioFlow.entitlements "$app"
codesign --verify --strict --deep "$app"
if [[ "$identity" != "-" ]]; then
    codesign -dv --verbose=4 "$app" 2>&1 | grep '^TeamIdentifier='
    codesign -d --extract-certificates="$run/tmp/sign" "$app"
    shasum "$run/tmp/sign0"
fi
echo "$app $commit"
