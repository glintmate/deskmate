// 翻译弹窗：连按两次 Ctrl（或快捷键）→ 取到选中的文字或鼠标下的词 → 翻译（流式）→ 可以接着追问。
// 鼠标取词时 Tab 切换 词 / 句 / 行 / 段；翻译词时把所在的句子一起发给模型，帮它判断术语在这里的意思。
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { LogicalSize } from "@tauri-apps/api/dpi";
import { api, isCancelled, newSession, runLlm, type LlmReply, type SpeechSourceInfo } from "../api";
import { ChatController } from "../chat-controller";
import { Composer } from "../composer";
import { t } from "../i18n";
import { adviseError, contextFor, type Scope, type Span } from "../translate-help";
import { el } from "../ui";
import "./popup.css";

const win = getCurrentWindow();
const app = document.getElementById("app")!;

const head = el("div", "popup-head");
head.dataset.tauriDragRegion = "";
const langLabel = el("span", "muted small");
langLabel.dataset.tauriDragRegion = "";
const copyButton = el("button", "icon-button", "⧉");
copyButton.title = t("复制译文");
const historyButton = el("button", "icon-button", "🕘");
historyButton.title = t("追问历史");
const closeButton = el("button", "icon-button", "✕");
closeButton.title = t("关闭（Esc）");
const scopeBar = el("div", "scope-bar");
scopeBar.title = t("Tab 切换范围");
head.append(scopeBar, langLabel, el("span", "spacer"), copyButton, historyButton, closeButton);

const scroll = el("div", "popup-scroll");
const source = el("div", "popup-source");
const sourceSpeak = el("div", "popup-speak");
const manual = el("textarea", "popup-manual");
manual.rows = 2;
const manualHint = el("div", "popup-hint");
const translation = el("div", "popup-translation");
const translationSpeak = el("button", "icon-button", "🔊");
translationSpeak.title = t("朗读译文（⇧空格）");
translationSpeak.onclick = () => speakTranslation();
const translationRow = el("div", "popup-speak");
translationRow.append(translationSpeak);
const note = el("div", "popup-note");
const trimNote = el("div", "muted small");
const errorBox = el("div", "popup-error");
const chatHost = el("div", "popup-chat");
scroll.append(source, trimNote, sourceSpeak, manualHint, manual, translation, errorBox, translationRow, note, chatHost);

const composer = new Composer({ onSend: (q) => void ask(q), onStop: () => chat.stop(), onCompact: () => void chat.compact() }, 5);
composer.root.classList.add("popup-composer");
app.append(head, scroll, composer.root);

const chat = new ChatController(chatHost, scroll, composer, { showOriginal: false });

let current: { text: string; context?: string; reply: LlmReply | null; speech: SpeechSourceInfo | null } | null = null;
/** 鼠标取词得到的 词 / 句 / 行 / 段（选中文字、手动输入时为空），以及当前是哪一个。 */
let spans: Span[] = [];
let scopeIndex = 0;
/** 原文最多翻译这么多字（和 Rust 侧一致），超出时告诉用户。 */
const MAX_CHARS = 6000;
const SCOPE_NAMES: Record<Scope, string> = { word: "词", sentence: "句", line: "行", paragraph: "段" };

function renderScopes() {
  scopeBar.replaceChildren();
  if (spans.length < 2) return;
  spans.forEach((s, i) => {
    const b = el("button", i === scopeIndex ? "scope-chip active" : "scope-chip", t(SCOPE_NAMES[s.scope]));
    b.onclick = () => selectScope(i);
    scopeBar.append(b);
  });
}

function selectScope(i: number) {
  if (!spans.length) return;
  scopeIndex = (i + spans.length) % spans.length;
  renderScopes();
  const s = spans[scopeIndex];
  showTranslateState(s.text, contextFor(spans, s.scope));
}

/** 没取到文字：说明原因和怎么做；手动输入框作为备选。 */
function showHint(hint: string | null) {
  spans = [];
  renderScopes();
  showTranslateState(null);
  manualHint.textContent =
    hint === "noOcr"
      ? t("鼠标下的文字要用系统文字识别读取，但系统里还没有可用的识别语言：在 Windows 设置 → 时间和语言 → 语言和区域 里添加语言（勾选「光学字符识别」）。也可以先选中文字再翻译，或在下面输入：")
      : t("鼠标下没有找到文字。把鼠标指向要查的词（或先选中一段文字），再连按两次 Ctrl；也可以在下面输入，回车翻译：");
}
let cancelTranslate: (() => void) | null = null;

/** 窗口高度跟着内容走（最高 640）。 */
const fit = () => {
  const h = Math.min(640, Math.max(120, head.offsetHeight + scroll.scrollHeight + composer.root.offsetHeight + 18));
  void win.setSize(new LogicalSize(440, h));
};
new ResizeObserver(fit).observe(app);
app.addEventListener("composer-resize", fit);

// ── 朗读（和 Mac 一致：空格读原文，⇧空格读译文；英文单词有美 / 英两个发音按钮） ──

function speakSource(accent?: string) {
  if (!current) return;
  const info = current.speech;
  void api.speak(current.text, { language: current.reply?.source ?? info?.language, accent, slow: info?.isWord ?? false });
}

function speakTranslation() {
  const r = current?.reply;
  if (r?.answer) void api.speak(r.answer, { language: r.target });
}

function renderSourceSpeak(info: SpeechSourceInfo | null) {
  sourceSpeak.replaceChildren();
  if (!info) return;
  if (info.accents.length) {
    for (const accent of info.accents) {
      const name = accent === "en-GB" ? t("英") : t("美");
      const b = el("button", "speak-chip", `${name} 🔊`);
      b.title = t("%s式发音", name);
      b.onclick = () => speakSource(accent);
      sourceSpeak.append(b);
    }
  } else {
    const b = el("button", "icon-button", "🔊");
    b.title = t("朗读原文（空格）");
    b.onclick = () => speakSource();
    sourceSpeak.append(b);
  }
}

function showTranslateState(text: string | null, context?: string) {
  cancelTranslate?.();
  errorBox.replaceChildren();
  trimNote.textContent = text && [...text].length > MAX_CHARS ? t("原文太长，只翻译前 %s 字", MAX_CHARS) : "";
  void api.stopSpeaking();
  renderSourceSpeak(null);
  translationRow.hidden = true;
  chat.setSession(null);
  composer.showError(null);
  note.textContent = "";
  translation.textContent = "";
  composer.root.hidden = true;
  current = text ? { text, context, reply: null, speech: null } : null;
  source.hidden = !text;
  manual.hidden = manualHint.hidden = !!text;
  source.textContent = text ?? "";
  langLabel.textContent = "";
  if (!text) {
    manual.value = "";
    manual.focus();
    return;
  }
  // 上次停在追问框里的光标拿出来，空格才是朗读
  (document.activeElement as HTMLElement | null)?.blur();
  void api.speakAuto(text);
  void api.speechSourceInfo(text).then((info) => {
    if (current?.text !== text) return;
    current.speech = info;
    renderSourceSpeak(info);
  });
  translation.textContent = t("翻译中…");
  translation.classList.add("muted");
  let streamed = "";
  const job = runLlm({ type: "translate", text, context }, (e) => {
    if (e.kind !== "text") return;
    streamed += e.value;
    translation.classList.remove("muted");
    translation.textContent = streamed.split(/\n---\s*\n/)[0];
  });
  cancelTranslate = job.cancel;
  job.done
    .then((reply) => {
      if (current?.text !== text) return;
      current.reply = reply;
      translation.textContent = reply.answer;
      translation.classList.remove("muted");
      note.textContent = reply.note ?? "";
      langLabel.textContent = `${reply.source} → ${reply.target}`;
      translationRow.hidden = !reply.answer;
      composer.root.hidden = false;
      void composer.refreshModel();
      // 不自动进追问框：空格留给朗读；Tab 或直接打字进入追问框
    })
    .catch((e) => {
      if (isCancelled(e) || current?.text !== text) return;
      showError(String(e), () => showTranslateState(text, context));
    });
}

/** 翻译出错：一句话说明 + 怎么解决 + 一个按钮（打开设置 / 重试）。 */
function showError(message: string, retry: () => void) {
  const a = adviseError(message);
  translation.textContent = "";
  translation.classList.remove("muted");
  const button = el("button", "button primary", a.action === "settings" ? t("打开设置") : t("重试"));
  button.onclick = () => (a.action === "settings" ? void api.openWindow("settings") : retry());
  const detail = el("div", "muted small", a.detail ?? "");
  detail.hidden = !a.detail;
  errorBox.replaceChildren(el("div", "popup-error-title", t(a.title)), el("div", "small", t(a.fix)), detail, button);
}

async function ask(question: string) {
  if (!current) return;
  if (!chat.session) {
    const r = current.reply;
    chat.setSession(newSession(current.text, r?.answer ?? null, r?.source ?? "", r?.target ?? "", r?.model ?? ""));
  }
  await chat.ask(question);
}

manual.onkeydown = (e) => {
  if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
    e.preventDefault();
    const text = manual.value.trim();
    if (text) {
      spans = [];
      renderScopes();
      showTranslateState(text);
    }
  }
};

copyButton.onclick = () => void navigator.clipboard.writeText(translation.textContent ?? "");
historyButton.onclick = () => {
  if (chat.session && chat.session.messages.length) void api.openHistorySession(chat.session.id);
  else void api.openWindow("history");
};
closeButton.onclick = () => void hide();

async function hide() {
  chat.stop();
  void api.stopSpeaking();
  cancelTranslate?.();
  await win.hide();
}

document.addEventListener("keydown", (e) => {
  if (e.key === "Escape" && !e.defaultPrevented) {
    if (composer.value) composer.value = "";
    else void hide();
    return;
  }
  const target = e.target as HTMLElement | null;
  const typing = !!target?.closest("input, textarea, select, [contenteditable]");
  if (typing || e.isComposing || e.ctrlKey || e.altKey || e.metaKey || !current) return;
  if (e.code === "Space") {
    e.preventDefault();
    if (e.shiftKey) speakTranslation();
    else speakSource();
    return;
  }
  // Tab：鼠标取词时切换 词 / 句 / 行 / 段（⇧Tab 反向）
  if (e.key === "Tab" && spans.length > 1) {
    e.preventDefault();
    selectScope(scopeIndex + (e.shiftKey ? -1 : 1));
    return;
  }
  // Tab 或直接打字：进入追问框（这个按键会落到追问框里）
  if (!composer.root.hidden && (e.key === "Tab" || e.key.length === 1)) {
    if (e.key === "Tab") e.preventDefault();
    composer.focus();
  }
});

// 按钮不抢键盘焦点，免得空格变成"再点一次按钮"
document.addEventListener("mousedown", (e) => {
  if ((e.target as HTMLElement | null)?.closest("button")) e.preventDefault();
});

// 点到别的程序时收起；正在打字或已经有追问时保留
void win.onFocusChanged(({ payload: focused }) => {
  if (!focused && !composer.value && !(chat.session && chat.session.messages.length) && !chat.busy) void hide();
});

void listen<{ text: string | null; spans: Span[]; hint: string | null }>("popup://open", (e) => {
  const { text, hint } = e.payload;
  spans = e.payload.spans ?? [];
  scopeIndex = 0;
  renderScopes();
  if (!text) showHint(hint);
  else showTranslateState(text, spans.length ? contextFor(spans, spans[0].scope) : undefined);
  void win.setFocus();
});

// 对同一段文字再触发一次翻译 = 关闭
void listen("popup://close", () => void hide());
