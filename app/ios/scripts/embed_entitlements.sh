#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$ROOT/build/ios/iphoneos/Runner.app"
EXTENSION="$APP/PlugIns/ArmanTunnel.appex"

for framework in Flutter App; do
  codesign --force --sign - "$APP/Frameworks/$framework.framework"
done

codesign --force --sign - \
  --entitlements "$ROOT/ios/ArmanTunnel/ArmanTunnel.entitlements" \
  "$EXTENSION"

codesign --force --sign - \
  --entitlements "$ROOT/ios/Runner/Runner.entitlements" \
  "$APP"

codesign --display --entitlements - "$APP"
