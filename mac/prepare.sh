#!/bin/sh
# Create a private candidate. Never overwrite a user's Hex config.
set -eu
umask 077
cd "$(dirname "$0")"
base=/tmp/agent-ephemeral/soundcore-bridge
mkdir -p "$base"
d=$(mktemp -d "$base/paragraphs.XXXXXXXX")
export TMPDIR="$d"
swiftc -parse-as-library -O -target "$(uname -m)-apple-macos26.0" Refine.swift -o "$d/soundcore-paragraphs"
cat paragraphs.js > "$d/hex.config.js"
sed 's/transform:tidy/timeout:6000, transform:withParagraphs/' ../hex/hex.config.js >> "$d/hex.config.js"
grep -q 'transform:withParagraphs' "$d/hex.config.js"
echo "$d"
