#!/bin/sh
# 确认构建所需子模块已检出
set -e
ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
if [ ! -f "$ROOT/proxy_core/meow/meow-rs/Cargo.toml" ]; then
  echo "error: meow-rs 未检出。请运行: git submodule update --init --recursive" >&2
  exit 1
fi
echo "submodules ok"
