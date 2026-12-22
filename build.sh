#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
run=${run:-"$HOME/Library/Caches/AudioFlow"}
mkdir -p "$run/cache" "$run/tmp"
export CLANG_MODULE_CACHE_PATH="$run/cache"
test -z "$(git status --porcelain)"
commit=$(git rev-parse HEAD)
out="Candidates/${commit:0:12}"
app="$out/AudioFlow.app"
swiftc -warnings-as-errors Control.swift Output.swift Player.swift Music.swift Cloud.swift Tests/main.swift -o "$run/tmp/test"
"$run/tmp/test"
mkdir -p Candidates
mkdir "$out"
cp BrowserTest.html "$out/"
mkdir -p "$app/Contents/MacOS"
swiftc -target "$(uname -m)-apple-macosx14.4" -warnings-as-errors -O *.swift -o "$app/Contents/MacOS/AudioFlow"
# Isolated local feasibility build, no upgrade channel.
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.AudioFlow.trial.p$(uuidgen)</string>
<key>CFBundleName</key><string>AudioFlow</string>
<key>CFBundleExecutable</key><string>AudioFlow</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>CFBundleVersion</key><string>3</string>
<key>SourceCommit</key><string>$commit</string>
<key>LSMinimumSystemVersion</key><string>14.4</string>
<key>LSUIElement</key><true/>
<key>NSAppleEventsUsageDescription</key><string>读取音乐的曲目标识、音量和播放状态，在其他应用输出时渐隐暂停，并在结束后恢复。</string>
</dict></plist>
PLIST
identity=${SIGN_IDENTITY:--}
codesign -s "$identity" --options runtime --entitlements AudioFlow.entitlements "$app"
codesign --verify --strict --deep "$app"
if [[ "$identity" != "-" ]]; then
    codesign -dv --verbose=4 "$app" 2>&1 | grep '^TeamIdentifier='
    codesign -d --extract-certificates="$run/tmp/sign" "$app"
    shasum "$run/tmp/sign0"
fi
echo "$app $commit"
