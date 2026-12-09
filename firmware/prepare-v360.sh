#!/usr/bin/env bash
set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd)
assets=$(mkdir -p "${1:?build directory}" && cd -- "$1" && pwd)
release=https://github.com/kissqy/Microduck-kissqy/releases/download/console-studio-v360
console=kissqyduck-Console-Studio-V360
source=Microduck-R3-0.23.2-HD1910
firmware=Microduck-Robotd-FT6-R17.tar.gz

cd "$assets"
fetch() {
    local name=$1 digest=$2
    if ! echo "$digest  $name" | sha256sum -c - >/dev/null 2>&1; then
        curl --fail --location --retry 4 "$release/$name" -o "$name.part"
        echo "$digest  $name.part" | sha256sum -c -
        mv -- "$name.part" "$name"
    fi
}
fetch "$source.tar.gz" eec1a96d8505efb0282f5971a92b0487233d87832cf4f7e06f222fd9bc95dc17
fetch "$console.zip" 00a5b0ead5e24fa0067edb5c11bb7d0abb0ebdcfd30258ff85babe13e93a6788
test ! -e "$source" || { echo "源码目录已存在，请使用新的构建目录。" >&2; exit 1; }
unzip -p "$console.zip" "$console/updates/$firmware" > "$firmware"
echo "71b7541c349f08a58909fff04244f1c692225c38932ff19a3b863f5bb866fa47  $firmware" | sha256sum -c -
tar -xf "$source.tar.gz"
python3 "$source/restore_source.py" "$firmware"
python3 "$here/apply-source.py" "$source"
