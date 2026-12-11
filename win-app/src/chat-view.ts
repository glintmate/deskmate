// 会话的显示（翻译弹窗和追问历史共用）：原文卡片、靠右的问题气泡、回答、思考过程、压缩分隔线。
import type { ChatCompaction, ChatMessage } from "./api";
import { t } from "./i18n";
import { renderMarkdown } from "./markdown";

export const COMPACTION_KEY = -1;

export interface ConversationInput {
  selection?: string;
  translation?: string | null;
  sourceLanguage?: string;
  targetLanguage?: string;
  messages: ChatMessage[];
  compaction?: ChatCompaction;
}

export interface ConversationOptions {
  /** 正在生成的那条回答的序号。 */
  liveIndex?: number;
  /** 展开了思考过程的消息序号（以及 COMPACTION_KEY）。 */
  expanded: Set<number>;
  onToggle: (key: number) => void;
  showOriginal: boolean;
}

const el = <K extends keyof HTMLElementTagNameMap>(tag: K, cls?: string, text?: string) => {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
};

const LANG_SHORT: Record<string, string> = { "zh-Hans": "简中", "zh-Hant": "繁中", en: "英", ja: "日", ko: "韩", fr: "法", de: "德", es: "西" };

function toggle(label: string, expanded: boolean, onClick: () => void): HTMLElement {
  const b = el("button", "toggle", `${expanded ? "▾" : "▸"} ${label}`);
  b.onclick = onClick;
  return b;
}

export function compactionDivider(c: ChatCompaction, expanded: boolean, onToggle: () => void): HTMLElement {
  const box = el("div", "compaction");
  const tokensAfter = Math.max(1, Math.round(c.summary.length / 2));
  const line = el("div", "compaction-line");
  line.append(toggle(t("已压缩以上 %s 条消息 · 约 %s → %s tokens", c.coveredCount, c.tokensBefore, tokensAfter), expanded, onToggle));
  box.append(line);
  if (expanded) {
    const body = el("div", "compaction-body");
    body.append(el("div", "muted small", t("发给模型的摘要（代替以上消息）：")), renderMarkdown(c.summary));
    box.append(body);
  }
  return box;
}

export function renderConversation(s: ConversationInput, o: ConversationOptions): HTMLElement {
  const root = el("div", "conversation");
  if (o.showOriginal && s.selection) {
    const card = el("div", "original-card");
    const from = LANG_SHORT[s.sourceLanguage ?? ""] ?? s.sourceLanguage ?? "";
    const to = LANG_SHORT[s.targetLanguage ?? ""] ?? s.targetLanguage ?? "";
    card.append(el("div", "muted small", `${t("原文")}${from ? ` · ${from} → ${to}` : ""}`));
    card.append(el("div", "original-text", s.selection));
    if (s.translation) card.append(el("div", "translation-text", s.translation));
    root.append(card);
  }
  s.messages.forEach((m, i) => {
    const c = s.compaction;
    if (c && c.coveredCount === i && i > 0) {
      root.append(compactionDivider(c, o.expanded.has(COMPACTION_KEY), () => o.onToggle(COMPACTION_KEY)));
    }
    if (m.role === "user") {
      const row = el("div", "bubble-row");
      row.append(el("div", "bubble", m.text));
      root.append(row);
      return;
    }
    const answer = el("div", "answer");
    const live = i === o.liveIndex;
    if (m.reasoning) {
      const liveThinking = live && !m.text;
      const expanded = o.expanded.has(i) || liveThinking;
      const label = liveThinking ? t("思考中…") : t("思考过程（%s 字）", m.reasoning.length);
      answer.append(toggle(label, expanded, () => o.onToggle(i)));
      if (expanded) answer.append(el("div", "reasoning", m.reasoning.trim()));
    }
    if (!m.text && live && !m.reasoning) answer.append(el("div", "muted", "…"));
    if (m.text) answer.append(renderMarkdown(m.text.trim()));
    root.append(answer);
  });
  return root;
}
