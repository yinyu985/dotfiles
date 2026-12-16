#!/bin/zsh
set -eu
dir="$HOME/Library/Application Support/Redmi27U/hdmi"
mkdir -p "$dir"
tmp=$(mktemp "$dir/.bridge.XXXXXX")
trap 'rm -f "$tmp"' EXIT
xcrun swiftc -warnings-as-errors -O "${0:A:h}/bridge.swift" -o "$tmp"
chmod 700 "$tmp"
mv -f "$tmp" "$dir/bridge"
