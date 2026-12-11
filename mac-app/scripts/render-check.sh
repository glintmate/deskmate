#!/usr/bin/env bash
# 离屏检查渲染方向 / Retina 像素换算 / 编辑交互状态机。不会弹出窗口。
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=".build/render-check"
rm -rf "$OUT" && mkdir -p "$OUT"
swiftc -swift-version 5 -parse-as-library -emit-module -emit-library -static -module-name SoketCore \
  -emit-module-path "$OUT/SoketCore.swiftmodule" \
  $(find Sources/SoketCore -name '*.swift') -o "$OUT/libSoketCore.a"
swiftc -swift-version 5 -I "$OUT" -L "$OUT" -lSoketCore \
  $(find Sources/Soket -name '*.swift' ! -name main.swift) scripts/render-check/main.swift \
  -o "$OUT/render-check"
"$OUT/render-check"
