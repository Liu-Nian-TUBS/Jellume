#!/usr/bin/env bash
set -euo pipefail

output=${1:?Expected output directory}
if [[ -d build/tvos/iphoneos/Runner.app ]]; then
  app=build/tvos/iphoneos/Runner.app
elif [[ -d build/tvos/Release-appletvos/Runner.app ]]; then
  app=build/tvos/Release-appletvos/Runner.app
else
  app=$(find build/tvos -maxdepth 3 -name Runner.app -type d | head -n 1)
fi

if [[ -z "${app:-}" || ! -d "$app" ]]; then
  echo "Unable to locate built tvOS Runner.app under build/tvos" >&2
  find build/tvos -maxdepth 3 >&2 || true
  exit 1
fi

echo "Packaging tvOS app from: $app"
name="Jellume-tvos-unsigned.ipa"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$output" "$scratch/Payload"
ditto --norsrc "$app" "$scratch/Payload/Runner.app"
ditto -c -k --norsrc --keepParent "$scratch/Payload" "$output/$name"
(cd "$output" && unzip -tq "$name" && shasum -a 256 "$name" > "$name.sha256")
ls -lh "$output"
