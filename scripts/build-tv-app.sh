#!/bin/zsh
# Packages the TV app with this Mac's address in it.
set -e
cd "${0:A:h}/.."
[[ -x node_modules/.bin/ares-package ]] || npm ci
ip=${MAC_IP:-$(ipconfig getifaddr en0)}
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
cp tv/appinfo.json tv/icon.png "$work/"
sed "s/__MAC_IP__/$ip/" tv/index.html > "$work/index.html"
rm -rf dist; mkdir dist
node_modules/.bin/ares-package -n "$work" -o dist
mv dist/*.ipk dist/a.ipk
echo "Built dist/a.ipk for the Mac at $ip"
