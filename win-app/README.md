# 我的工具 · Windows 版（Tauri）

Windows 10/11 64 位。功能：翻译 + 追问（含历史、/compact 压缩、图表）、截图标注、剪贴板历史（加密、图片文字识别）。
与 Mac 版（`../mac-app`，Swift）界面和数据格式一致：追问历史的 JSON 两边可以互相拷贝。

## 安全设计（和 Mac 版相同的约束）

- 模型**不能操作电脑**：请求里没有 tools/functions，角色只允许 system/user/assistant，回答只当文字显示（不用 innerHTML，链接不可点击，图片要点一下才加载且只认 https）。
- API Key 只存在 **Windows 凭据管理器**，只有 Rust 那一侧读取；网页界面拿不到 Key。
- 网页界面的 CSP：只能加载自身脚本，只能和 Rust 通信（`connect-src ipc:`），没有文件 / shell / http 插件。
- 剪贴板历史用 AES-256-GCM 加密存在本机；标记为"不进历史"的内容（密码管理器等）会跳过。

## 在 Windows 上直接构建（推荐）

需要：[Rust](https://rustup.rs)（默认 MSVC 工具链，安装时会提示装 Visual Studio Build Tools 的"使用 C++ 的桌面开发"）、[Node.js 20+](https://nodejs.org)。WebView2 在 Win10/11 上通常已自带。

```powershell
cd win-app
npm install
npx tauri build          # 产物：src-tauri\target\release\bundle\nsis\我的工具_0.0.1_x64-setup.exe
```

开发调试：`npx tauri dev`（改界面会热更新）。

## 在 Mac 上交叉编译（Docker，MinGW 工具链）

需要 Docker Desktop 在运行：

```bash
./docker/build-windows.sh   # 产物：dist-windows/我的工具_0.0.1_x64-setup.exe
```

- 容器用本机架构（Apple 芯片上是 arm64，不用模拟）；第一次约 5 分钟，之后改代码重编约 30 秒（依赖缓存在 Docker 卷 `wode-gongju-cargo`、`wode-gongju-target` 里）。
- 镜像基于 Debian trixie：Tauri 的安装包模板需要 NSIS 3.09+（bookworm 只有 3.08）。
- GNU 工具链下 `WebView2Loader.dll` 是动态链接的，安装包会把它装到程序旁边；所以要用安装包，不要单独拷 exe。
- 安装包没有代码签名，第一次运行 SmartScreen 会提示"未知发布者"：点"更多信息 → 仍要运行"。
- 清理：`docker rmi wode-gongju-win-builder && docker volume rm wode-gongju-cargo wode-gongju-target`

## 快捷键（设置里可改）

| 功能 | 默认 |
|---|---|
| 翻译（选中文字，没选中时翻译鼠标下的词） | 连按两次左 Ctrl，或 Ctrl+Alt+D |
| 截图 | Ctrl+Alt+A |
| 剪贴板历史 | Ctrl+Alt+V |
| 追问历史 | Ctrl+Alt+H |

翻译弹窗里：`空格` 朗读原文，`Shift+空格` 朗读译文，英文单词有美 / 英两个发音按钮（用 Windows 自带的离线语音；没有英式语音时到设置 →「添加系统语音…」添加「英语（英国）」）；鼠标取词时 `Tab` / `Shift+Tab` 切换 词 / 句 / 行 / 段；直接打字开始追问，Esc 关闭（对同一段文字再连按两次 Ctrl 也会关闭）。查词时会把所在的句子一起发给模型，多义术语按你所在的领域翻译。出错时弹窗里说明原因，并给出「打开设置」或「重试」。

截图里：鼠标悬停自动高亮窗口，单击选这个窗口，或拖动框选任意区域（右键回到选窗口）→ 工具栏标注；回车 / 双击复制，Ctrl+S 保存到"图片\我的工具"，🔤 识别文字并翻译（Windows 自带 OCR，需要装对应语言包），Esc 取消。

## 出问题时

每个窗口出错都会在底部显示红色错误框，截图发回来即可。数据目录：`%APPDATA%\com.soket.wodegongju\`（settings.json、chat-history.json、clipboard\）。

## 目录

- `src-tauri/src/`：`llm.rs` 请求与流式解析 · `chat.rs` 提示词、会话格式、压缩 · `history.rs` · `clipboard.rs` · `platform.rs`（取选中文字、截屏、OCR）· `lib.rs` 窗口、托盘、快捷键、命令
- `src/`：`pages/*` 五个窗口 · `chat-controller.ts` 追问逻辑 · `markdown.ts` 安全渲染 · `chart.ts` 图表
