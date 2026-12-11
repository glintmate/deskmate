// 翻译弹窗：快捷键取到选中的文字 → 翻译（流式）→ 可以接着追问。
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { LogicalSize } from "@tauri-apps/api/dpi";
import { api, isCancelled, newSession, runLlm, type LlmReply, type SpeechSourceInfo } from "../api";
import { ChatController } from "../chat-controller";
import { Composer } from "../composer";
import { t } from "../i18n";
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
head.append(langLabel, el("span", "spacer"), copyButton, historyButton, closeButton);

const scroll = el("div", "popup-scroll");
const source = el("div", "popup-source");
const sourceSpeak = el("div", "popup-speak");
const manual = el("textarea", "popup-manual");
manual.rows = 2;
const manualHint = el("div", "muted small", t("没有选中文字。在这里输入要翻译的内容，回车翻译："));
const translation = el("div", "popup-translation");
const translationSpeak = el("button", "icon-button", "🔊");
translationSpeak.title = t("朗读译文（⇧空格）");
translationSpeak.onclick = () => speakTranslation();
const translationRow = el("div", "popup-speak");
translationRow.append(translationSpeak);
const note = el("div", "popup-note");
const chatHost = el("div", "popup-chat");
scroll.append(source, sourceSpeak, manualHint, manual, translation, translationRow, note, chatHost);

const composer = new Composer({ onSend: (q) => void ask(q), onStop: () => chat.stop(), onCompact: () => void chat.compact() }, 5);
composer.root.classList.add("popup-composer");
app.append(head, scroll, composer.root);

const chat = new ChatController(chatHost, scroll, composer, { showOriginal: false });

let current: { text: string; reply: LlmReply | null; speech: SpeechSourceInfo | null } | null = null;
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

function showTranslateState(text: string | null) {
  cancelTranslate?.();
  void api.stopSpeaking();
  renderSourceSpeak(null);
  translationRow.hidden = true;
  chat.setSession(null);
  composer.showError(null);
  note.textContent = "";
  translation.textContent = "";
  composer.root.hidden = true;
  current = text ? { text, reply: null, speech: null } : null;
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
  const job = runLlm({ type: "translate", text }, (e) => {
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
      if (isCancelled(e)) return;
      translation.classList.remove("muted");
      translation.textContent = t("翻译失败：%s", String(e));
    });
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
    if (text) showTranslateState(text);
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

void listen<string | null>("popup://open", (e) => {
  showTranslateState(e.payload);
  void win.setFocus();
});
