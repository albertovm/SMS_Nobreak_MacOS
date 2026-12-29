#!/bin/zsh
set -euo pipefail

SMS_ROOT="$(cd -- "$(dirname -- "$0")" && pwd)"
SMS_BUILD="${TMPDIR:-/tmp}/smsnobreak-release-build"
SMS_OUT="$SMS_ROOT/dist"
BUILD_VERSION="$(date "+%Y%m%d.%H%M")"
mkdir -p "$SMS_BUILD" "$SMS_OUT"

build_variant() {
  local suffix="$1"
  local minimum="$2"
  local bundle_id="$3"
  local display_name="$4"
  local below13="$5"
  local binary="$SMS_BUILD/SMSNobreak-$suffix"
  local app="$SMS_BUILD/SMS Nobreak macOS $suffix.app"
  local arm="$SMS_BUILD/SMSNobreak-$suffix-arm64"
  local intel="$SMS_BUILD/SMSNobreak-$suffix-x86_64"
  local common=(-parse-as-library -module-cache-path "$SMS_BUILD/module-cache" \
    -framework AppKit -framework Foundation -framework UserNotifications \
    -framework WebKit -framework SwiftUI)

  if [[ "$below13" == "yes" ]]; then
    xcrun swiftc "${common[@]}" -target arm64-apple-macos"$minimum" -D MACOS_BELOW_13 \
      -o "$arm" "$SMS_ROOT/src/SMSNobreakApp.swift"
    xcrun swiftc "${common[@]}" -target x86_64-apple-macos"$minimum" -D MACOS_BELOW_13 \
      -o "$intel" "$SMS_ROOT/src/SMSNobreakApp.swift"
  else
    xcrun swiftc "${common[@]}" -target arm64-apple-macos"$minimum" \
      -o "$arm" "$SMS_ROOT/src/SMSNobreakApp.swift"
    xcrun swiftc "${common[@]}" -target x86_64-apple-macos"$minimum" \
      -o "$intel" "$SMS_ROOT/src/SMSNobreakApp.swift"
  fi
  lipo -create "$arm" "$intel" -output "$binary"
  xcrun swiftc -module-cache-path "$SMS_BUILD/module-cache" -target arm64-apple-macos"$minimum" -framework Security -o "$binary-key-arm" "$SMS_ROOT/src/SMSKeychain.swift"
  xcrun swiftc -module-cache-path "$SMS_BUILD/module-cache" -target x86_64-apple-macos"$minimum" -framework Security -o "$binary-key-intel" "$SMS_ROOT/src/SMSKeychain.swift"

  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$SMS_ROOT/Resources/Info.plist" "$app/Contents/Info.plist"
  cp "$binary" "$app/Contents/MacOS/SMSNobreak"
  sed "s/@@BUILD_VERSION@@/$BUILD_VERSION/g" "$SMS_ROOT/src/mac-dashboard.html" > "$app/Contents/Resources/mac-dashboard.html"
  cp "$SMS_ROOT/Resources/askpass.sh" "$app/Contents/Resources/askpass.sh"
  lipo -create "$binary-key-arm" "$binary-key-intel" -output "$app/Contents/Resources/sms-keychain"
  chmod 755 "$app/Contents/Resources/sms-keychain"
  codesign --force --sign - "$app/Contents/Resources/sms-keychain"
  cp "$SMS_ROOT/Resources/SMSNobreak.icns" "$app/Contents/Resources/SMSNobreak.icns"
  cp "$SMS_ROOT/Resources/SMSNobreak-menubar.png" "$app/Contents/Resources/SMSNobreak-menubar.png"
  cp "$SMS_ROOT/Resources/SMSNobreak-logo.png" "$app/Contents/Resources/SMSNobreak-logo.png"
  cp -R "$SMS_ROOT/Resources/SMSNobreak.iconset" "$app/Contents/Resources/SMSNobreak.iconset"

  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle_id" "$app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $display_name" "$app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $minimum.0" "$app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleShortVersionString 1.2.0' "$app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_VERSION" "$app/Contents/Info.plist"
  if [[ "$below13" == "yes" ]]; then
    /usr/libexec/PlistBuddy -c 'Add :LSUIElement bool true' "$app/Contents/Info.plist"
  fi
  chmod 755 "$app/Contents/Resources/askpass.sh"
  xattr -cr "$app"
  codesign --force --deep --sign - "$app"
  codesign --verify --deep --strict "$app"
  ditto -c -k --sequesterRsrc --keepParent "$app" "$SMS_OUT/SMSNobreak-macOS${suffix}-universal.zip"
}

build_variant 12 12 com.alberto.smsnobreak.macos12 "SMS Nobreak macOS 12" yes
build_variant 13plus 13 com.alberto.smsnobreak "SMS Nobreak macOS 13+" no

echo "Builds prontos em $SMS_OUT"
