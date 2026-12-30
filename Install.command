#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
pkg='Xingyao14-Audio-R48-Offline-1.0.zip'
[[ -f "$pkg" ]] || { echo "请将 $pkg 放在脚本旁，或直接双击解压后的 Install.command。"; exit 1; }
echo '6aa8798d26d9c16bfa329009f4bbb5d109d6eb315bf3c38ad45b39920616a65b  Xingyao14-Audio-R48-Offline-1.0.zip' | /usr/bin/shasum -a 256 -c -
dir=$(/usr/bin/mktemp -d)
trap 'rm -rf "$dir"' EXIT
/usr/bin/unzip -q "$pkg" -d "$dir"
/bin/bash "$dir/Xingyao14-Audio-R48-Offline-1.0/Install.command" "$@"
