#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if (( $# > 0 )) && [[ "$1" != --with-app || $# -lt 2 ]]; then
    echo "用法: bash scripts/build-app.sh [--with-app 命令 [参数...]]" >&2
    exit 2
fi
bash scripts/swift.sh build -c release --product Nc2Shell
binary_dir="$(bash scripts/swift.sh build -c release --show-bin-path)"
exec python3 -B scripts/app_bundle.py "$binary_dir" "$@"
