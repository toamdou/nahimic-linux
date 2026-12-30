#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
curl --proto '=https' --proto-redir '=https' --retry 2 -fsSL 'https://github.com/toamdou/nahimic-linux/releases/download/1.0/Xingyao14-Audio-1.0.zip' -o "$dir/package.zip"
echo '592762a2cf6ee324661ec12b4121d87448f0a322db4f3528b1760f87c5a55ee5  package.zip' | (cd "$dir" && shasum -a 256 -c -)
unzip -q "$dir/package.zip" -d "$dir"
bash "$dir/Xingyao14-Audio-1.0/Install.command" "$@"
