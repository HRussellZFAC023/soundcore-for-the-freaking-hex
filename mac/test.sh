#!/bin/sh
set -eu
cd "$(dirname "$0")"
umask 077
base=/tmp/agent-ephemeral/soundcore-bridge
mkdir -p "$base"
dir=$(mktemp -d "$base/test.XXXXXXXX")
trap 'rm -f "$dir/tests"; rmdir "$dir" 2>/dev/null || true' EXIT
export TMPDIR="$dir"
clang -fobjc-arc -O2 -Wno-unused-parameter -framework AppKit -framework Foundation -framework AVFoundation -framework ApplicationServices -framework Carbon -framework CoreAudio -framework AudioToolbox -framework AudioUnit -framework CoreBluetooth -framework IOBluetooth -o "$dir/tests" bridge_tests.m
"$dir/tests"
