// 翻译弹窗：连按两次 Ctrl（或快捷键）→ 取到选中的文字或鼠标下的词 → 翻译（流式）→ 可以接着追问。
// 鼠标取词时 Tab 切换 词 / 句 / 行 / 段；翻译词时把所在的句子一起发给模型，帮它判断术语在这里的意思。
import { invoke } from "@tauri-apps/api/core";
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
// 这次翻译带了上下文：显示一个小标记，悬停看带了哪些文字（让人知道解释是按这一段来的）
const contextTag = el("span", "context-tag", t("含上下文"));
contextTag.hidden = true;
head.append(scopeBar, langLabel, contextTag, el("span", "spacer"), copyButton, historyButton, closeButton);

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
// 朗读相关的一行提示：缺系统语音 / 可以用模型朗读 / 模型朗读太慢已改用系统语音（一次只显示一条）
const speechHint = el("div", "popup-speech-hint");
scroll.append(source, trimNote, sourceSpeak, speechHint, manualHint, manual, translation, errorBox, translationRow, note, chatHost);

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
    const name = i === 0 && selected ? "选中" : SCOPE_NAMES[s.scope];
    const b = el("button", i === scopeIndex ? "scope-chip active" : "scope-chip", t(name));
    b.onclick = () => selectScope(i);
    scopeBar.append(b);
  });
}

function selectScope(i: number) {
  if (!spans.length) return;
  scopeIndex = (i + spans.length) % spans.length;
  renderScopes();
  const s = spans[scopeIndex];
  showTranslateState(s.text, contextFor(spans, s.scope, passage));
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
let lastHeight = 0;
const fit = () => {
  // 窗口里除滚动区以外的部分（标题行、追问框、内边距、间距）= 窗口高 − 滚动区高；
  // 滚动区要的高度 = 显示出来的每一块的高度 + 块之间的间距（scrollHeight 在内容变少时不会变小，不能用）
  const shown = Array.from(scroll.children).filter((c) => getComputedStyle(c).display !== "none");
  const gap = parseFloat(getComputedStyle(scroll).rowGap) || 0;
  const content = shown.reduce((sum, c) => sum + c.getBoundingClientRect().height, 0) + gap * Math.max(0, shown.length - 1);
  const h = Math.ceil(Math.min(640, Math.max(120, window.innerHeight - scroll.clientHeight + content)));
  if (h === lastHeight) return;
  lastHeight = h;
  void win.setSize(new LogicalSize(440, h));
};
// #app 撑满窗口（100vh），内容变多它自己不会变；所以盯住滚动区里的每一块内容：
// 译文流式写进来、出错提示、追问记录展开，都会让窗口跟着长高
const fitObserver = new ResizeObserver(fit);
for (const part of [app, head, composer.root, ...Array.from(scroll.children)]) fitObserver.observe(part);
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

const VOICE_LANG: Record<string, string> = { en: "英语", "zh-Hans": "中文", "zh-Hant": "中文", ja: "日语", ko: "韩语", fr: "法语", de: "德语", es: "西班牙语", ru: "俄语" };

function hintLink(label: string, onclick: () => void) {
  const b = el("button", "link-button", label);
  b.onclick = onclick;
  return b;
}

async function setSpeechSettings(change: Partial<import("../api").Settings>) {
  const { settings } = await api.getSettings();
  await api.saveSettings({ ...settings, ...change });
}

/** 弹窗打开时：缺这种语言的系统语音就提示安装；否则没开模型朗读时提示一次可以开。 */
async function renderSpeechHint(info: SpeechSourceInfo) {
  speechHint.replaceChildren();
  const { settings: s } = await api.getSettings();
  const modelReady = !!s.llmBaseUrl && !!s.speechModel.trim();
  const enableModel = hintLink(t("用模型朗读"), () => {
    if (modelReady) void setSpeechSettings({ speechUseModel: true, speechModelHint: false }).then(() => speechHint.replaceChildren());
    else void api.openWindow("settings");
  });
  if (s.speechUseModel && modelReady) return;
  if (!info.hasVoice) {
    const name = t(VOICE_LANG[info.language] ?? info.language);
    speechHint.append(
      el("span", undefined, t("系统没装%s语音，现在是别的声音在读。", name)),
      hintLink(t("安装语音"), () => void api.openSpeechSettings()),
    );
    if (s.llmBaseUrl) speechHint.append(el("span", undefined, t("或")), enableModel);
    return;
  }
  if (s.speechModelHint && s.llmBaseUrl) {
    speechHint.append(
      el("span", undefined, t("想要更自然的声音？")),
      enableModel,
      hintLink(t("不再提示"), () => void setSpeechSettings({ speechModelHint: false }).then(() => speechHint.replaceChildren())),
    );
  }
}

// 模型朗读没在 3 秒内出声（或出错）：后台已经改用系统语音读了，这里说明原因，给个开关直接改回系统语音
void listen<string>("speech://fallback", ({ payload }) => {
  if (!current) return;
  speechHint.replaceChildren();
  const why = payload === "slow" ? t("模型朗读 3 秒没出声") : t("模型朗读出错：%s", payload.slice(0, 60));
  const lab = el("label", "check");
  const cb = el("input");
  cb.type = "checkbox";
  cb.checked = true;
  cb.onchange = () => void setSpeechSettings({ speechUseModel: cb.checked });
  lab.append(cb, t("用模型朗读"));
  speechHint.append(el("span", undefined, `${why}，${t("已改用系统语音。")}`), lab);
});

function renderSourceSpeak(info: SpeechSourceInfo | null) {
  sourceSpeak.replaceChildren();
  speechHint.replaceChildren();
  if (!info) return;
  void renderSpeechHint(info);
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
  contextTag.hidden = !context;
  contextTag.title = context ? `${t("按这段上下文理解：")}\n${context.slice(0, 600)}${context.length > 600 ? "…" : ""}` : "";
  scroll.scrollTop = 0;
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
  // 同一段文字、同样的上下文翻过就直接用（Tab 切回"词"、再指一次同一个词时不用再等模型）
  const key = `${text}\u0000${context ?? ""}`;
  const cached = translateCache.get(key);
  if (cached) {
    showReply(text, cached);
    return;
  }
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
      if (reply.answer) {
        translateCache.set(key, reply);
        if (translateCache.size > 50) translateCache.delete(translateCache.keys().next().value!);
      }
      showReply(text, reply);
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

const translateCache = new Map<string, LlmReply>();

function showReply(text: string, reply: LlmReply) {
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
}

async function ask(question: string) {
  if (!current) return;
  if (!chat.session) {
    const r = current.reply;
    // 追问给最宽的上下文：周围的一两段（没有就取到的最大范围：段 / 行），问题常常要靠前后文才能答准
    const widest = spans.length ? spans[spans.length - 1].text : undefined;
    const wide = passage && passage.includes(current.text.trim()) ? passage : widest;
    const context = wide && wide.trim() !== current.text.trim() ? wide : current.context;
    chat.setSession(newSession(current.text, r?.answer ?? null, r?.source ?? "", r?.target ?? "", r?.model ?? "", context));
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

// 弹窗拿着焦点时，系统的键盘钩子收不到按键：把按键转给后台的双击检测，
// 这样指向下一个词再连按 Ctrl 照样能取词（规则和阈值都在后台那一份里）
document.addEventListener("keydown", (e) => { if (!e.repeat) void invoke("popup_key", { code: e.code, down: true }); }, true);
document.addEventListener("keyup", (e) => void invoke("popup_key", { code: e.code, down: false }), true);
document.addEventListener("pointerdown", () => void invoke("popup_key", { code: "mouse", down: true }), true);

// 按钮不抢键盘焦点，免得空格变成"再点一次按钮"
document.addEventListener("mousedown", (e) => {
  if ((e.target as HTMLElement | null)?.closest("button")) e.preventDefault();
});

// 点到别的程序时收起；正在打字或已经有追问时保留
// 刚拿到焦点的一小会儿内又失去焦点，多半是原来的程序把前台抢了回去（不是用户点走的）：切回来，不收起
let openedAt = 0;
let refocusCount = 0; // 上限防止和别的窗口来回抢
void win.onFocusChanged(({ payload: focused }) => {
  if (focused) {
    openedAt = Date.now();
    return;
  }
  if (Date.now() - openedAt < 600 && refocusCount < 3) {
    refocusCount++;
    void invoke("popup_refocus");
    return;
  }
  if (!composer.value && !(chat.session && chat.session.messages.length) && !chat.busy) void hide();
});

type PopupOpen = { text: string | null; spans: Span[]; hint: string | null; passage: string | null; selected: boolean };

/** 取词 / 选中时周围的上下文（所在段落连同前后各一段），没取到为 null。 */
let passage: string | null = null;
let selected = false;

/** 取走后台放着的内容并显示。收到通知时取；页面刚加载完也取一次（第一次触发时页面可能还没加载完）。 */
async function takeOpen() {
  const open = await invoke<PopupOpen | null>("popup_take");
  if (open) showOpen(open);
}
void listen("popup://open", () => void takeOpen());
void takeOpen();

function showOpen(open: PopupOpen) {
  refocusCount = 0;
  const { text, hint } = open;
  spans = open.spans ?? [];
  passage = open.passage ?? null;
  selected = open.selected;
  scopeIndex = 0;
  renderScopes();
  if (!text) showHint(hint);
  else showTranslateState(text, contextFor(spans.length ? spans : [{ scope: "word", text }], spans[0]?.scope ?? "word", passage));
  void win.setFocus();
}

// 对同一段文字再触发一次翻译 = 关闭
void listen("popup://close", () => void hide());
