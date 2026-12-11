#!/usr/bin/env bash
# 用法（在 win-app 目录）：./docker/build-windows.sh
# 产物：dist-windows/我的工具_<版本>_x64-setup.exe
set -euo pipefail
cd "$(dirname "$0")/.."
docker build -t wode-gongju-win-builder docker
mkdir -p dist-windows
docker run --rm \
  -v "$PWD":/host:ro \
  -v wode-gongju-cargo:/usr/local/cargo/registry \
  -v wode-gongju-target:/build/src-tauri/target \
  -v "$PWD/dist-windows":/out \
  wode-gongju-win-builder bash -c '
    set -e
    mkdir -p /build && cd /build
    tar -C /host --exclude=node_modules --exclude=src-tauri/target --exclude=dist-windows --exclude=dist -cf - . | tar -xf -
    npm ci --no-audit --no-fund
    npm run build
    npx tauri build --target x86_64-pc-windows-gnu --bundles nsis
    cp src-tauri/target/x86_64-pc-windows-gnu/release/bundle/nsis/*.exe /out/
  '
ls -la dist-windows
