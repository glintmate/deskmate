// 追问输入框：多行（回车发送，Shift+回车换行，最多长到 6 行），输入 / 时联想命令，下面一行是模型、思考模式、压缩和发送。
import { api, type Thinking } from "./api";
import { t } from "./i18n";

interface SlashCommand {
  name: string;
  aliases: string[];
  argument: string;
  summary: string;
}

const COMMANDS: SlashCommand[] = [{ name: "/compact", aliases: ["/压缩"], argument: "[重点]", summary: "压缩上下文：把较早的问答写成摘要，省流量和算力" }];

/** 输入以 / 开头、还没有空白时，按前缀匹配命令。 */
export function slashSuggestions(text: string): SlashCommand[] {
  const typed = text.trim().toLowerCase();
  if (!typed.startsWith("/") || /\s/.test(typed)) return [];
  return COMMANDS.filter((c) => [c.name, ...c.aliases].some((n) => n.toLowerCase().startsWith(typed) && n.toLowerCase() !== typed));
}

export interface ComposerHandlers {
  onSend: (text: string) => void;
  onStop: () => void;
  onCompact: () => void;
}

const el = <K extends keyof HTMLElementTagNameMap>(tag: K, cls?: string, text?: string) => {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
};

export class Composer {
  readonly root = el("div", "composer");
  readonly hint = el("div", "composer-hint");
  readonly error = el("div", "composer-error");
  private readonly menu = el("div", "slash-menu");
  private readonly input = el("textarea", "composer-input");
  private readonly modelLabel = el("span", "model-label");
  private readonly thinking = el("select", "thinking-select");
  private readonly compactButton = el("button", "icon-button", "⇲");
  private readonly sendButton = el("button", "send-button", "↑");
  private items: SlashCommand[] = [];
  private selection = 0;
  private answering = false;

  constructor(private readonly h: ComposerHandlers, private readonly maxLines = 6) {
    this.input.rows = 1;
    this.input.placeholder = t("追问…（回车发送，⇧回车换行，/ 查看命令）");
    this.input.addEventListener("input", () => {
      this.autoGrow();
      this.updateMenu();
    });
    this.input.addEventListener("keydown", (e) => this.onKey(e));
    this.input.addEventListener("blur", () => setTimeout(() => this.hideMenu(), 150));

    for (const [value, label] of [["auto", "思考：自动"], ["on", "思考：开启"], ["off", "思考：关闭"]] as const) {
      const o = el("option", undefined, t(label));
      o.value = value;
      this.thinking.append(o);
    }
    this.thinking.onchange = async () => {
      const { settings } = await api.getSettings();
      settings.thinking = this.thinking.value as Thinking;
      await api.saveSettings(settings);
    };
    this.compactButton.title = t("压缩上下文：把较早的问答写成摘要，省流量和算力");
    this.compactButton.onclick = () => this.h.onCompact();
    this.sendButton.onclick = () => (this.answering ? this.h.onStop() : this.submit());

    const card = el("div", "composer-card");
    const bottom = el("div", "composer-bottom");
    bottom.append(this.modelLabel, this.thinking, el("span", "spacer"), this.compactButton, this.sendButton);
    card.append(this.input, bottom);
    this.hint.hidden = true;
    this.error.hidden = true;
    this.menu.hidden = true;
    this.root.append(this.hint, this.error, this.menu, card);
    void this.refreshModel();
  }

  async refreshModel() {
    const { settings } = await api.getSettings();
    this.modelLabel.textContent = settings.llmModel ? `◆ ${settings.llmModel}` : "";
    this.thinking.value = settings.thinking;
  }

  focus() {
    this.input.focus();
  }

  get value() {
    return this.input.value;
  }

  set value(v: string) {
    this.input.value = v;
    this.autoGrow();
    this.updateMenu();
  }

  setState(o: { answering: boolean; disabled?: boolean; canCompact: boolean }) {
    this.answering = o.answering;
    this.sendButton.textContent = o.answering ? "■" : "↑";
    this.sendButton.title = o.answering ? t("停止回答") : t("发送（回车）");
    this.input.disabled = !!o.disabled;
    this.compactButton.disabled = !o.canCompact || o.answering;
  }

  showError(text: string | null) {
    this.error.textContent = text ?? "";
    this.error.hidden = !text;
  }

  /** 提示行：文字 + 可选的按钮。 */
  showHint(text: string | null, action?: { label: string; run: () => void }) {
    this.hint.replaceChildren();
    this.hint.hidden = !text;
    if (!text) return;
    this.hint.append(el("span", undefined, text));
    if (action) {
      const b = el("button", "link-button", action.label);
      b.onclick = action.run;
      this.hint.append(b);
    }
  }

  private submit() {
    const text = this.input.value.trim();
    if (!text) return;
    this.value = "";
    this.h.onSend(text);
  }

  /** 高度跟着内容长，最多 maxLines 行，之后在框里滚动。 */
  private autoGrow() {
    const style = getComputedStyle(this.input);
    const line = parseFloat(style.lineHeight) || 20;
    this.input.style.height = "auto";
    const max = line * this.maxLines + parseFloat(style.paddingTop) + parseFloat(style.paddingBottom);
    this.input.style.height = `${Math.min(this.input.scrollHeight, max)}px`;
    this.input.style.overflowY = this.input.scrollHeight > max ? "auto" : "hidden";
    this.root.dispatchEvent(new CustomEvent("composer-resize", { bubbles: true }));
  }

  private onKey(e: KeyboardEvent) {
    if (e.isComposing) return; // 输入法正在选字：回车是上屏，不是发送
    if (this.items.length) {
      if (e.key === "ArrowDown" || e.key === "ArrowUp") {
        e.preventDefault();
        const d = e.key === "ArrowDown" ? 1 : -1;
        this.selection = (this.selection + d + this.items.length) % this.items.length;
        this.renderMenu();
        return;
      }
      if ((e.key === "Enter" && !e.shiftKey) || e.key === "Tab") {
        e.preventDefault();
        this.pick(this.items[this.selection]);
        return;
      }
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        this.hideMenu();
        return;
      }
    }
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      if (!this.answering) this.submit();
    }
  }

  private pick(c: SlashCommand) {
    this.value = c.name + " ";
    this.hideMenu();
    this.input.focus();
    this.input.setSelectionRange(this.input.value.length, this.input.value.length);
  }

  private updateMenu() {
    const items = slashSuggestions(this.input.value);
    if (items.map((c) => c.name).join() !== this.items.map((c) => c.name).join()) this.selection = 0;
    this.items = items;
    this.renderMenu();
  }

  private hideMenu() {
    this.items = [];
    this.renderMenu();
  }

  private renderMenu() {
    this.menu.hidden = this.items.length === 0;
    this.menu.replaceChildren(
      ...this.items.map((c, i) => {
        const row = el("div", i === this.selection ? "slash-row selected" : "slash-row");
        row.append(el("span", "slash-name", c.name), el("span", "muted small", `${t(c.argument)}  ${t("或 %s", c.aliases[0])}`), el("span", "slash-summary", t(c.summary)));
        row.onmousedown = (e) => {
          e.preventDefault();
          this.pick(c);
        };
        return row;
      }),
    );
    this.root.dispatchEvent(new CustomEvent("composer-resize", { bubbles: true }));
  }
}
