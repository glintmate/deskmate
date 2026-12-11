# 在 Linux 容器里交叉编译 Windows x64 安装包（MinGW 工具链，不需要下载微软 SDK）。
# 容器用本机架构（Apple 芯片上是 arm64，不用模拟），产物照样是 Windows x64。
FROM node:22-bookworm-slim AS node
FROM rust:1-trixie
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
 && ln -s /usr/local/lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx
# libayatana-appindicator3-dev：Tauri CLI 在 Linux 上打包时会用 pkg-config 检查它（即使目标是 Windows）
RUN apt-get update && apt-get install -y --no-install-recommends \
      gcc-mingw-w64-x86-64 g++-mingw-w64-x86-64 binutils-mingw-w64-x86-64 nsis \
      libayatana-appindicator3-dev pkg-config \
 && rm -rf /var/lib/apt/lists/*
RUN rustup target add x86_64-pc-windows-gnu
WORKDIR /build
