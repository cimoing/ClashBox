#!/bin/sh
# 确认构建所需子模块已检出
set -e
ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
if [ ! -f "$ROOT/xb_components/oh-package.json5" ]; then
  echo "error: xb_components 未检出。请运行: git submodule update --init --recursive" >&2
  exit 1
fi
if [ ! -f "$ROOT/proxy_core/src/flclash/gvisor-ohos/go.mod" ]; then
  echo "error: gvisor-ohos 未检出。请运行: git submodule update --init --recursive" >&2
  exit 1
fi
echo "submodules ok"
