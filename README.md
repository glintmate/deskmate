# glintmate

**English** | [简体中文](README.zh-CN.md)

**glintmate is a free, open-source desktop app for macOS and Windows that helps you read, learn and research faster: select any text to translate it and hear it read aloud, ask an AI follow-up questions about terms and concepts, take annotated screenshots, and keep an encrypted clipboard history.** Everything is stored locally, and the AI connects only to the model endpoint you configure.

It is built for students, researchers and developers who read papers, documentation and web pages in a foreign language and want to understand terms in context without switching apps.

| | |
|---|---|
| Platforms | macOS 14+ (Apple Silicon and Intel), Windows 10/11 x64 |
| License | BSD 2-Clause, free and open source |
| Translation | macOS on-device translation (offline, macOS 15+), or any OpenAI-compatible LLM |
| AI models | Any OpenAI-compatible API: OpenAI, DeepSeek, OpenRouter, local Ollama or LM Studio |
| Data | Stored only on your computer; clipboard history is AES-256-GCM encrypted |
| Interface languages | English, 简体中文, 日本語, 한국어, Français, Deutsch, Español (macOS) |
| Status | Early release (0.0.2): the macOS app is ready for daily use; the Windows app has been tested on a real Windows 11 PC (translate, read-aloud, follow-ups) |

---

## Features

### Translate selected text, words, sentences and paragraphs

- **Translate anything you select** in any app: papers in PDF readers, web pages, code editors, chat apps.
- **Translate the word under the mouse** without selecting it, including technical terms such as `Node.js`, `gpt-4o`, `C++` and `state-of-the-art`. Code identifiers are split into words: `getUserName` → get user name.
- **Switch the scope between word, sentence, line and paragraph**: press `Tab` in the popup to expand from the word to its sentence, line or paragraph. On macOS it also works inside table cells in Excel, Numbers and web tables.
- **Context-aware terms**: when you look up a word, the sentence around it is sent along, so ambiguous terms such as *token*, *kernel* or *attention* are translated in the sense of your field.
- **Read aloud** the original and the translation with the system's offline voices (`Space` / `⇧Space` in the popup), with US / UK buttons for English words.
- **Dictionary definitions and phonetics** (macOS): US/UK phonetics for English, pinyin for Chinese, kana for Japanese.
- **Automatic language detection**, translating into 1–3 target languages you choose.
- **Glossary**: define your own translations for terms, e.g. `embedding = 嵌入`.
- PDF line breaks inside a paragraph are joined automatically.

### Ask AI follow-up questions and keep a local record

- Ask questions about the selected text, e.g. select `Milvus / Pinecone / Qdrant` and ask "What are the differences?".
- Suggested questions are generated from the content.
- Answers stream in and can be stopped at any time. Reasoning models' thinking can be shown or hidden.
- **Every question and answer is saved locally** in a searchable history. You can pin, rename or delete entries, and continue any conversation later.
- **Context compaction**: long conversations are summarized automatically, or with `/compact`, to save tokens.
- Charts in answers (ECharts JSON) are rendered as interactive charts.

### Screenshot and annotate

- Freeze the screen, then select a region, a window or the full screen. Multiple displays and Retina screens are supported.
- Annotate with rectangles, ellipses, arrows, a pen, text (including Chinese input), mosaic and numbered markers.
- Copy, save, or recognize the text in the image (OCR). On Windows the recognized text is translated right away.

### Clipboard history

- Records text, images and file paths, with the source app and time.
- Search, including text inside images (on-device OCR).
- Paste any earlier item into the current app; the clipboard is restored afterwards.
- Encrypted with AES-256-GCM. Copies from password managers are never recorded.

---

## Keyboard shortcuts

| Action | macOS | Windows |
|---|---|---|
| Translate selection or word under mouse | Double-tap left `⌃ Control` | Double-tap left `Ctrl` (or `Ctrl+Alt+D`) |
| Hover to translate | Hold `⌥ Option` over a word | — |
| Switch word / sentence / line / paragraph | `Tab` in the popup | `Tab` in the popup |
| Read original / translation aloud | `Space` / `⇧Space` in the popup | `Space` / `Shift+Space` in the popup |
| Region screenshot | `⌥⇧A` | `Ctrl+Alt+A` |
| Full-screen / window screenshot | `⌥⇧S` / `⌥⇧W` | — |
| Clipboard history | `⌥⇧V` | `Ctrl+Alt+V` |
| Follow-up history | Menu bar → Follow-up History… | `Ctrl+Alt+H` |

All shortcuts can be changed in Settings.

---

## Privacy and security

- **The AI cannot operate your computer.** Requests never include tools or function calls. Answers are displayed as plain text, links are not clickable, and images load only when you click them (https only).
- **Prompt-injection resistant.** Selected text is passed to the model as quoted material, and instructions inside it are ignored.
- **API keys** are stored only in the macOS Keychain or Windows Credential Manager. On Windows the key is also bound to the endpoint's origin, so it cannot be sent to a different server.
- **Network.** Public endpoints must use https; plain http is allowed only for localhost and the local network. Redirects to other hosts are refused.
- **Local data.** History and settings stay in your user folder. There is no telemetry.

---

## Installation

Download from [Releases](https://github.com/glintmate/glintmate/releases/latest): `glintmate_<version>_macos_universal.dmg` for macOS 14+ (Apple Silicon and Intel), and `glintmate_<version>_x64-setup.exe` for Windows 10/11.

### macOS

**From the DMG:** drag 「我的工具」 to Applications and open it. The app is not notarized by Apple yet, so the first time macOS says it can't verify the developer: open **System Settings → Privacy & Security** and click **Open Anyway**.

**From source:** requires macOS 14+ and Swift 6 (Command Line Tools are enough).

```bash
cd mac-app
./scripts/create-signing-cert.sh   # one-time: local signing certificate, so permissions survive rebuilds
./scripts/build-app.sh
open "build/我的工具.app"
```

Grant **Screen Recording** (screenshots, OCR of the word under the mouse) and **Accessibility** (reading selected text, pasting) when asked. To use an AI model, open Settings → Translate and enter the endpoint, model and API key.

### Windows

```bash
# Cross-compile on a Mac (requires Docker Desktop)
cd win-app && ./docker/build-windows.sh   # output: dist-windows/我的工具_0.0.2_x64-setup.exe

# Or build on Windows (requires Rust and Node.js 20+)
cd win-app && npm install && npx tauri build
```

The installer is not code-signed yet. If SmartScreen warns you, choose "More info → Run anyway". Details are in [win-app/README.md](win-app/README.md).

---

## Set up an AI model

AI follow-up questions (and AI translation) need an OpenAI-compatible model endpoint. The quickest way to start:

1. Sign up at [hotrouter](https://www.hotrouter.vip/keys) and create an API key. New accounts get **500,000 free tokens**, enough for a good while of everyday use (see the site for current terms).
2. Open glintmate's settings (macOS: **Translate** tab; Windows: **LLM** section) and fill in:

   | Field | Value |
   |---|---|
   | Endpoint | `https://www.hotrouter.vip/v1` |
   | Model | `deepseek-v4.1-flash` |
   | API Key | the key you just created |

3. Save, then ask a follow-up question in the translation popup to check that it works.

Any other OpenAI-compatible service works too (OpenAI, DeepSeek, OpenRouter, or a local Ollama / LM Studio). The text you translate or ask about is sent to the endpoint you configure.

## FAQ

### Is glintmate free?
Yes. glintmate is free and open source under the BSD 2-Clause license. If you use an AI model, you pay that provider directly, or run a local model for free.

### Does it work offline?
Partly. On macOS 15+, translation, dictionary, read-aloud and OCR all run on-device without internet. AI follow-up questions need a model endpoint, which can also be a local model such as Ollama or LM Studio.

### Which AI models can I use?
Any service with an OpenAI-compatible `/v1/chat/completions` API, for example OpenAI, DeepSeek, OpenRouter, Qwen, or a local Ollama or LM Studio server.

### Is my data sent anywhere?
Only the text you translate or ask about is sent, and only to the endpoint you configured. Clipboard history, follow-up history and settings stay on your computer. There is no telemetry and no account.

### Can the AI control my computer?
No. glintmate sends text-only requests with no tools or function calling, and shows answers as text. The model cannot click, type, run commands or open links.

### How do I translate a sentence or paragraph from a PDF or paper?
Select it and double-tap left `⌃ Control` (macOS) or left `Ctrl` (Windows). You can also skip selecting: point at a word, double-tap, then press `Tab` in the popup to expand to the sentence, line or paragraph.

### Is the Windows version the same as the macOS version?
The core features are shared: translation, AI follow-up, history, screenshots, clipboard history and OCR. The follow-up history file format is identical, so you can copy it between computers. Read-aloud, translating the word under the mouse and the word/sentence/line/paragraph switch work on both. Dictionary definitions and hover-to-translate are macOS-only for now.

---

## Project structure

```
glintmate/
├── mac-app/                 macOS menu-bar app (Swift, SwiftPM, universal binary)
│   ├── Sources/SoketCore/   Core logic: geometry, annotations, clipboard history, encryption, translation and AI chat
│   ├── Sources/Soket/       AppKit UI: screenshot overlay, editor, clipboard panel, translation popup, history, settings
│   └── Tests/               Unit tests
└── win-app/                 Windows tray app (Tauri 2)
    ├── src-tauri/src/       Rust: LLM requests, chat and compaction, history, encrypted clipboard, capture, OCR, tray and hotkeys
    ├── src/                 UI (TypeScript, no framework): five windows, safe answer rendering, charts
    └── docker/              Cross-compile the Windows installer on a Mac
```

## Development

```bash
# macOS app
cd mac-app
./scripts/test.sh            # unit tests (swift-testing)
./scripts/render-check.sh    # off-screen UI and interaction checks

# Windows app
cd win-app
npm run build                # type-check and bundle the UI
(cd src-tauri && cargo test) # Rust unit tests (also run on macOS)
```

## Known limitations

- The Windows app has not been fully tested on real hardware, and its installer is not code-signed.
- On Windows, selected text is read by simulating `Ctrl+C`, which a few apps ignore.
- In the macOS clipboard panel, Chinese input methods may be limited in the search field.
- Simulated `⌘V` assumes a US keyboard layout.

## License

[BSD 2-Clause](LICENSE)
