// 一个会话的追问逻辑（翻译弹窗和追问历史共用）：提问、停止、/compact、自动压缩、保存、第一次回答后起标题。
import { api, compactCommand, isCancelled, runLlm, type ChatCompaction, type ChatMessage, type ChatSession } from "./api";
import { COMPACTION_KEY, renderConversation } from "./chat-view";
import type { Composer } from "./composer";
import { t } from "./i18n";

export class ChatController {
  session: ChatSession | null = null;
  private live: { answer: string; reasoning: string } | null = null;
  private cancel: (() => void) | null = null;
  private compacting = false;
  private expanded = new Set<number>();
  private stickToBottom = false;

  constructor(
    private readonly host: HTMLElement,
    private readonly scroller: HTMLElement,
    private readonly composer: Composer,
    private readonly opts: { showOriginal: boolean; onChange?: () => void },
  ) {}

  get busy() {
    return this.live !== null || this.compacting;
  }

  setSession(s: ChatSession | null) {
    if (this.session?.id !== s?.id) {
      this.stop();
      this.expanded.clear();
    }
    this.session = s;
    this.render();
  }

  /** 提问；`/compact [重点]` 是压缩命令。 */
  async ask(question: string) {
    const s = this.session;
    if (!s || this.busy) return;
    const focus = compactCommand(question);
    if (focus !== null) return this.compact(focus || undefined);

    s.messages.push({ role: "user", text: question.slice(0, 2000) });
    this.live = { answer: "", reasoning: "" };
    this.stickToBottom = true;
    this.composer.showError(null);
    this.render();

    // 对话超过自动压缩线：先压缩较早的内容（失败就照常提问）
    const earlier = s.messages.slice(0, -1);
    const ctx = await api.chatContext(earlier, s.compaction);
    if (ctx.level === "auto") {
      this.compacting = true;
      this.render();
      const c = await this.requestCompaction(s, earlier).catch(() => null);
      this.compacting = false;
      if (c) s.compaction = c;
      if (!this.live) return; // 压缩期间被停止了
    }

    const job = runLlm({ type: "ask", selection: s.selection, context: s.context, translation: s.translation, history: s.messages, compaction: s.compaction }, (e) => {
      if (!this.live) return;
      if (e.kind === "text") this.live.answer += e.value;
      else if (e.kind === "reasoning") this.live.reasoning += e.value;
      this.render();
    });
    this.cancel = job.cancel;
    try {
      const reply = await job.done;
      this.finish({ role: "assistant", text: reply.answer, reasoning: reply.reasoning || undefined }, reply.model);
      if (reply.thinkingIgnored) this.composer.showError(t("这个模型不支持切换思考模式，已按默认方式回答"));
      void this.makeTitle(s);
    } catch (e) {
      if (isCancelled(e)) return;
      this.live = null;
      this.cancel = null;
      // 失败的问题留在输入框里，方便重试
      const q = s.messages.pop();
      if (q) this.composer.value = q.text;
      this.composer.showError(t("回答失败：%s", String(e)));
      this.render();
    }
  }

  private finish(m: ChatMessage, model?: string) {
    const s = this.session;
    this.live = null;
    this.cancel = null;
    if (!s) return;
    s.messages.push(m);
    if (model) s.model = model;
    void api.historySave(s);
    this.render();
    this.opts.onChange?.();
  }

  /** 停止：保留已经生成的部分。 */
  stop() {
    if (!this.live) return;
    const partial = this.live;
    this.cancel?.();
    if (partial.answer || partial.reasoning) {
      this.finish({ role: "assistant", text: partial.answer + " …", reasoning: partial.reasoning || undefined });
    } else {
      this.live = null;
      this.cancel = null;
      this.session?.messages.pop();
      this.render();
    }
  }

  private async requestCompaction(s: ChatSession, history: ChatMessage[], focus?: string): Promise<ChatCompaction | null> {
    const reply = await runLlm({ type: "compact", selection: s.selection, history, previous: s.compaction, focus }, () => {}).done;
    return reply.compaction ?? null;
  }

  /** 手动压缩（按钮、/compact、提示里的链接）。 */
  async compact(focus?: string) {
    const s = this.session;
    if (!s || this.busy) return;
    const ctx = await api.chatContext(s.messages, s.compaction);
    if (ctx.compactable < 2) {
      this.composer.showError(t("对话还很短，暂时不需要压缩"));
      return;
    }
    this.compacting = true;
    this.composer.showError(null);
    this.render();
    try {
      const c = await this.requestCompaction(s, s.messages, focus);
      if (c) {
        s.compaction = c;
        this.expanded.add(COMPACTION_KEY); // 刚压完展开摘要给用户看一眼
        void api.historySave(s);
      }
    } catch (e) {
      this.composer.showError(t("压缩失败：%s", String(e)));
    }
    this.compacting = false;
    this.render();
  }

  /** 第一次回答后请模型起一个标题；只做一次。 */
  private async makeTitle(s: ChatSession) {
    if (s.topic !== undefined) return;
    const q = s.messages.find((m) => m.role === "user")?.text;
    const a = s.messages.find((m) => m.role === "assistant")?.text;
    if (!q || !a) return;
    s.topic = ""; // 标记已在生成
    try {
      const reply = await runLlm({ type: "title", selection: s.selection, question: q, answer: a }, () => {}).done;
      s.topic = reply.answer;
      await api.historySetTopic(s.id, reply.answer);
      this.opts.onChange?.();
    } catch {
      /* 保留本地摘要标题 */
    }
  }

  render() {
    const s = this.session;
    if (!s) {
      this.host.replaceChildren();
      return;
    }
    const atBottom = this.scroller.scrollHeight - this.scroller.scrollTop - this.scroller.clientHeight < 40;
    const messages = this.live ? [...s.messages, { role: "assistant" as const, text: this.live.answer, reasoning: this.live.reasoning || undefined }] : s.messages;
    this.host.replaceChildren(
      renderConversation(
        { ...s, messages },
        {
          showOriginal: this.opts.showOriginal,
          liveIndex: this.live ? messages.length - 1 : undefined,
          expanded: this.expanded,
          onToggle: (k) => {
            if (this.expanded.has(k)) this.expanded.delete(k);
            else this.expanded.add(k);
            this.render();
          },
        },
      ),
    );
    if (this.stickToBottom || (this.live && atBottom)) {
      this.scroller.scrollTop = this.scroller.scrollHeight;
      this.stickToBottom = false;
    }
    void this.updateComposer();
  }

  private async updateComposer() {
    const s = this.session;
    if (!s) return;
    const ctx = await api.chatContext(s.messages, s.compaction);
    this.composer.setState({ answering: this.live !== null, disabled: this.compacting, canCompact: ctx.compactable >= 2 && !this.busy });
    if (this.compacting) this.composer.showHint(t("正在压缩上下文…"));
    else if (!this.busy && ctx.level !== "fine") {
      this.composer.showHint(t("对话较长（约 %s tokens），压缩可以省流量和算力", ctx.tokens) + " · ", { label: t("压缩上下文"), run: () => void this.compact() });
    } else this.composer.showHint(null);
  }
}
