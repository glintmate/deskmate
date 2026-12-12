// 和 Rust 侧的接口。网页界面拿不到 API Key，也不直接联网：所有请求都经过这里的命令。
import { Channel, invoke } from "@tauri-apps/api/core";

export type Role = "user" | "assistant";

export interface ChatMessage {
  role: Role;
  text: string;
  reasoning?: string;
}

export interface ChatCompaction {
  summary: string;
  coveredCount: number;
  tokensBefore: number;
  createdAt: string;
}

export interface ChatSession {
  id: string;
  createdAt: string;
  updatedAt: string;
  selection: string;
  translation: string | null;
  /** 取词时周围的句子 / 段落，追问时一起发给模型 */
  context?: string;
  sourceLanguage: string;
  targetLanguage: string;
  model: string;
  messages: ChatMessage[];
  topic?: string;
  pinned?: boolean;
  compaction?: ChatCompaction;
}

export interface SessionRow {
  id: string;
  title: string;
  selection: string;
  updatedAt: string;
  questionCount: number;
  pinned: boolean;
}

export type Thinking = "auto" | "on" | "off";

export interface Settings {
  llmBaseUrl: string;
  llmModel: string;
  targets: string[];
  glossary: string;
  thinking: Thinking;
  saveChatHistory: boolean;
  chatFontSize: number;
  clipboardEnabled: boolean;
  clipboardRetentionDays: number;
  clipboardMaxItems: number;
  clipboardOcr: boolean;
  hotkeyTranslate: string;
  /** 连按两次哪个 Ctrl 翻译："leftCtrl" / "rightCtrl" / "off"。 */
  translateTap: string;
  hotkeyCapture: string;
  hotkeyClipboard: string;
  hotkeyHistory: string;
  speechAccent: string;
  speechAutoSpeak: boolean;
  /** 用大模型服务的朗读接口读（勾选并填了朗读模型才用；3 秒没出声改用系统语音） */
  speechUseModel: boolean;
  speechModel: string;
  speechVoice: string;
  /** 弹窗里还要不要提示"可以用模型朗读" */
  speechModelHint: boolean;
  uiLanguage: string;
}

/** 弹窗打开时的朗读信息：原文语言、是不是单词、英文单词可选的口音（系统里有语音的）。 */
export interface SpeechSourceInfo {
  language: string;
  isWord: boolean;
  accents: string[];
  /** 系统里有这种语言的语音（没有时会用别的语言的声音硬读） */
  hasVoice: boolean;
}

export interface ClipItem {
  id: string;
  kind: "text" | "image";
  text: string;
  ocrText?: string | null;
  width: number;
  height: number;
  createdAt: string;
  pinned: boolean;
}

export type StreamEvent =
  | { kind: "text"; value: string }
  | { kind: "reasoning"; value: string }
  | { kind: "finish"; value: string }
  | { kind: "done" }
  | { kind: "error"; value: string };

export interface LlmReply {
  answer: string;
  reasoning: string;
  thinkingIgnored: boolean;
  source?: string;
  target?: string;
  note?: string;
  compaction?: ChatCompaction;
  model: string;
}

export type LlmTask =
  | { type: "translate"; text: string; context?: string }
  | { type: "ask"; selection: string; context?: string; translation: string | null; history: ChatMessage[]; compaction?: ChatCompaction }
  | { type: "title"; selection: string; question: string; answer: string }
  | { type: "compact"; selection: string; history: ChatMessage[]; previous?: ChatCompaction; focus?: string };

export interface ContextInfo {
  level: "fine" | "suggest" | "auto";
  tokens: number;
  compactable: number;
}

/** 一次可停止的大模型请求。 */
export function runLlm(task: LlmTask, onEvent: (e: StreamEvent) => void): { done: Promise<LlmReply>; cancel: () => void } {
  const requestId = crypto.randomUUID();
  const channel = new Channel<StreamEvent>();
  channel.onmessage = onEvent;
  const done = invoke<LlmReply>("llm_run", { requestId, task, onEvent: channel });
  return { done, cancel: () => void invoke("llm_cancel", { requestId }) };
}

export const isCancelled = (e: unknown) => e === "cancelled";

export const api = {
  getSettings: () => invoke<{ settings: Settings; hasKey: boolean }>("get_settings"),
  saveSettings: (settings: Settings) => invoke<string[]>("save_settings", { settings }),
  /** Key 绑定到 baseUrl 的来源：只有发往同一来源的请求才会带上它。 */
  setApiKey: (key: string | null, baseUrl: string) => invoke<void>("set_api_key", { key, baseUrl }),
  listModels: (baseUrl?: string) => invoke<string[]>("list_models", { baseUrl }),
  chatContext: (history: ChatMessage[], compaction?: ChatCompaction) =>
    invoke<ContextInfo>("chat_context", { history, compaction: compaction ?? null }),

  historyList: (query: string) => invoke<SessionRow[]>("history_list", { query }),
  historyGet: (id: string) => invoke<ChatSession | null>("history_get", { id }),
  historySave: (session: ChatSession) => invoke<void>("history_save", { session }),
  historySetTopic: (id: string, topic: string) => invoke<void>("history_set_topic", { id, topic }),
  historySetPinned: (id: string, pinned: boolean) => invoke<void>("history_set_pinned", { id, pinned }),
  historySetCompaction: (id: string, compaction: ChatCompaction | null) =>
    invoke<void>("history_set_compaction", { id, compaction }),
  historyDelete: (id: string) => invoke<void>("history_delete", { id }),
  historyClear: () => invoke<void>("history_clear"),

  clipboardList: (query: string) => invoke<ClipItem[]>("clipboard_list", { query }),
  clipboardImage: (id: string) => invoke<ArrayBuffer>("clipboard_image", { id }),
  clipboardPaste: (id: string) => invoke<void>("clipboard_paste", { id }),
  clipboardCopy: (id: string) => invoke<void>("clipboard_copy", { id }),
  clipboardSetPinned: (id: string, pinned: boolean) => invoke<void>("clipboard_set_pinned", { id, pinned }),
  clipboardDelete: (id: string) => invoke<void>("clipboard_delete", { id }),
  clipboardClear: () => invoke<void>("clipboard_clear"),

  /** 截图原始像素（RGBA），宽高见 captureLayout。 */
  captureImage: () => invoke<ArrayBuffer>("capture_image"),
  captureFinish: (png: Uint8Array, action: "copy" | "save" | "ocr") =>
    invoke<string | null>("capture_finish", png, { headers: { "x-action": action } }),
  captureCancel: () => invoke<void>("capture_cancel"),
  /** 截图时屏幕上的窗口（x, y, 宽, 高，截图像素，从最上层到最下层）和光标位置。 */
  captureLayout: () =>
    invoke<{ width: number; height: number; windows: [number, number, number, number][]; cursor: [number, number] }>("capture_layout"),

  openWindow: (name: "history" | "settings" | "clipboard") => invoke<void>("open_window", { name }),
  translateText: (text: string) => invoke<void>("translate_text", { text }),
  openHistorySession: (id: string) => invoke<void>("open_history_session", { id }),

  speak: (text: string, opts: { language?: string; accent?: string; slow?: boolean } = {}) =>
    invoke<void>("speech_speak", { text, language: opts.language ?? null, accent: opts.accent ?? null, slow: opts.slow ?? false }),
  speakAuto: (text: string) => invoke<void>("speech_auto", { text }),
  stopSpeaking: () => invoke<void>("speech_stop"),
  speechSourceInfo: (text: string) => invoke<SpeechSourceInfo>("speech_source_info", { text }),
  openSpeechSettings: () => invoke<void>("speech_open_settings"),
  /** 用表单里的朗读模型 / 声音试读一句，返回出声用了多少毫秒 */
  previewModelSpeech: (model: string, voice: string) => invoke<number>("speech_preview", { model, voice }),
};

/** 新会话。 */
export function newSession(selection: string, translation: string | null, source: string, target: string, model: string, context?: string): ChatSession {
  const now = new Date().toISOString().replace(/\.\d{3}Z$/, "Z");
  return {
    id: crypto.randomUUID(),
    createdAt: now,
    updatedAt: now,
    selection,
    translation,
    ...(context ? { context } : {}),
    sourceLanguage: source,
    targetLanguage: target,
    model,
    messages: [],
  };
}

/** `/compact [重点]` 或 `/压缩 [重点]`：是命令返回重点（可能为空），否则 null。 */
export function compactCommand(question: string): string | null {
  const t = question.trim();
  for (const prefix of ["/compact", "/压缩"]) {
    if (t.toLowerCase().startsWith(prefix)) {
      const rest = t.slice(prefix.length);
      if (rest === "" || /^\s/.test(rest)) return rest.trim();
    }
  }
  return null;
}
