// 追问历史：左边会话列表（搜索、置顶、⋯ 菜单），右边会话详情，可以接着追问。
import { listen } from "@tauri-apps/api/event";
import { api, type ChatSession, type SessionRow } from "../api";
import { ChatController } from "../chat-controller";
import { Composer } from "../composer";
import { t } from "../i18n";
import { confirmDialog, el, popupMenu, promptDialog, type MenuEntry } from "../ui";
import "./history.css";

const app = document.getElementById("app")!;
document.title = t("追问历史");

// ── 左边 ──
const sidebar = el("aside", "sidebar");
const search = el("input", "search");
search.type = "search";
search.placeholder = t("搜索原文、问题或回答");
const list = el("div", "session-list");
sidebar.append(search, list);

// ── 右边 ──
const main = el("main", "detail");
const header = el("div", "detail-head");
const sidebarButton = el("button", "icon-button", "◧");
sidebarButton.title = `${t("显示或隐藏会话列表")} (Ctrl+Shift+S)`;
const titleBox = el("div", "title-box");
const titleText = el("div", "detail-title");
const metaText = el("div", "muted small");
titleBox.append(titleText, metaText);
const smaller = el("button", "icon-button small-a", "A");
smaller.title = "Ctrl+−";
const sizeLabel = el("span", "muted small");
const larger = el("button", "icon-button large-a", "A");
larger.title = "Ctrl+=";
const copyButton = el("button", "icon-button", "⧉");
copyButton.title = t("复制整段会话");
const deleteButton = el("button", "icon-button", "🗑");
deleteButton.title = t("删除…");
header.append(sidebarButton, titleBox, smaller, sizeLabel, larger, copyButton, deleteButton);

const scroller = el("div", "detail-scroll");
const conversation = el("div", "detail-conversation");
const empty = el("div", "empty muted");
scroller.append(conversation, empty);
const jumps = el("div", "jumps");
const jumpTop = el("button", "jump", "⤒");
jumpTop.title = t("回到顶部");
const jumpBottom = el("button", "jump", "⤓");
jumpBottom.title = t("跳到底部");
jumps.append(jumpTop, jumpBottom);

const composer = new Composer({ onSend: (q) => void chat.ask(q), onStop: () => chat.stop(), onCompact: () => void chat.compact() });
composer.root.classList.add("detail-composer");
const scrollWrap = el("div", "scroll-wrap");
scrollWrap.append(scroller, jumps);
main.append(header, scrollWrap, composer.root);
app.append(sidebar, main);

const chat = new ChatController(conversation, scroller, composer, { showOriginal: true, onChange: () => void reload() });

let rows: SessionRow[] = [];
let selectedId: string | null = null;
let fontSize = Number(localStorage.getItem("historyFontSize")) || 15;
sidebar.hidden = localStorage.getItem("historySidebarHidden") === "1";

function applyFont() {
  fontSize = Math.min(24, Math.max(12, fontSize));
  conversation.style.fontSize = `${fontSize}px`;
  sizeLabel.textContent = String(fontSize);
  localStorage.setItem("historyFontSize", String(fontSize));
}

const fmt = new Intl.DateTimeFormat(undefined, { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" });

function rowMenu(r: SessionRow): MenuEntry[] {
  return [
    { label: r.pinned ? t("取消置顶") : t("置顶"), run: () => void api.historySetPinned(r.id, !r.pinned) },
    { label: t("重命名…"), run: () => void rename(r) },
    { label: t("复制整段会话"), run: () => void copySession(r.id) },
    { label: t("压缩上下文"), run: () => void select(r.id).then(() => chat.compact()) },
    "separator",
    { label: t("删除…"), danger: true, run: () => void remove(r) },
  ];
}

function renderList() {
  list.replaceChildren(
    ...rows.map((r) => {
      const row = el("div", r.id === selectedId ? "session-row selected" : "session-row");
      const text = el("div", "row-text");
      text.append(
        el("div", "row-title", (r.pinned ? "📌 " : "") + r.title),
        el("div", "row-selection", r.selection),
        el("div", "row-meta", `${fmt.format(new Date(r.updatedAt))} · ${t("%s 问", r.questionCount)}`),
      );
      const more = el("button", "row-more", "⋯");
      more.title = t("更多操作");
      more.onclick = (e) => {
        e.stopPropagation();
        const b = more.getBoundingClientRect();
        more.classList.add("open");
        popupMenu(b.left, b.bottom + 4, rowMenu(r), () => more.classList.remove("open"));
      };
      row.append(text, more);
      row.onclick = () => void select(r.id);
      row.oncontextmenu = (e) => {
        e.preventDefault();
        popupMenu(e.clientX, e.clientY, rowMenu(r));
      };
      return row;
    }),
  );
}

async function reload() {
  rows = await api.historyList(search.value);
  if (selectedId && !rows.some((r) => r.id === selectedId)) selectedId = null;
  if (!selectedId && rows.length && !search.value) selectedId = rows[0].id;
  renderList();
  // 别处改了当前会话（比如弹窗里继续问了）：没在回答时刷新详情
  if (selectedId && !chat.busy) {
    const s = await api.historyGet(selectedId);
    if (s && JSON.stringify(s.messages) !== JSON.stringify(chat.session?.messages)) showSession(s);
    else if (s && chat.session) chat.session.topic = s.topic;
  }
  updateHeader();
}

function showSession(s: ChatSession | null) {
  chat.setSession(s);
  empty.hidden = !!s;
  composer.root.hidden = !s;
  if (!s) empty.textContent = rows.length || search.value ? t("没有匹配的会话") : t("还没有追问记录。在翻译弹窗里提问后会保存在这里。");
  updateHeader();
  updateJumps();
}

function updateHeader() {
  const s = chat.session;
  const row = rows.find((r) => r.id === s?.id);
  titleText.textContent = row?.title ?? (s ? "" : t("追问历史"));
  metaText.textContent = s ? `${fmt.format(new Date(s.updatedAt))} · ${t("%s 问", s.messages.filter((m) => m.role === "user").length)} · ${s.model}` : "";
  copyButton.disabled = deleteButton.disabled = !s;
}

async function select(id: string) {
  if (chat.busy && chat.session?.id !== id) chat.stop();
  selectedId = id;
  renderList();
  showSession(await api.historyGet(id));
  scroller.scrollTop = 0;
}

async function rename(r: SessionRow) {
  const name = await promptDialog(t("重命名会话"), r.title);
  if (name) await api.historySetTopic(r.id, name);
}

async function copySession(id: string) {
  const s = await api.historyGet(id);
  if (!s) return;
  const lines = [s.selection, ...(s.translation ? [s.translation] : []), ...s.messages.map((m) => (m.role === "user" ? `Q: ${m.text}` : m.text))];
  await navigator.clipboard.writeText(lines.join("\n\n"));
}

/** 删除前确认：彻底删除，无法恢复。 */
async function remove(r: { id: string; title: string }) {
  const ok = await confirmDialog({ title: t("删除这条会话？"), message: t("「%s」将被彻底删除，无法恢复。", r.title), confirm: t("删除"), danger: true });
  if (!ok) return;
  if (chat.session?.id === r.id) chat.stop();
  if (selectedId === r.id) selectedId = null;
  await api.historyDelete(r.id);
}

function toggleSidebar() {
  sidebar.hidden = !sidebar.hidden;
  localStorage.setItem("historySidebarHidden", sidebar.hidden ? "1" : "0");
}

/** 内容超过两屏时右下角出现置顶 / 置底。 */
function updateJumps() {
  const long = scroller.scrollHeight > scroller.clientHeight * 2;
  jumpTop.hidden = !long || scroller.scrollTop < 60;
  jumpBottom.hidden = !long || scroller.scrollTop > scroller.scrollHeight - scroller.clientHeight - 60;
}

search.oninput = () => void reload();
sidebarButton.onclick = toggleSidebar;
smaller.onclick = () => { fontSize -= 1; applyFont(); };
larger.onclick = () => { fontSize += 1; applyFont(); };
copyButton.onclick = () => chat.session && void copySession(chat.session.id);
deleteButton.onclick = () => {
  const r = rows.find((x) => x.id === chat.session?.id);
  if (r) void remove(r);
};
scroller.onscroll = updateJumps;
new ResizeObserver(updateJumps).observe(conversation);
jumpTop.onclick = () => scroller.scrollTo({ top: 0, behavior: "smooth" });
jumpBottom.onclick = () => scroller.scrollTo({ top: scroller.scrollHeight, behavior: "smooth" });

document.addEventListener("keydown", (e) => {
  const typing = e.target instanceof HTMLInputElement || e.target instanceof HTMLTextAreaElement;
  if (e.ctrlKey && e.shiftKey && e.key.toLowerCase() === "s") {
    e.preventDefault();
    toggleSidebar();
  } else if (e.ctrlKey && (e.key === "-" || e.key === "=" || e.key === "+" || e.key === "0")) {
    e.preventDefault();
    fontSize = e.key === "0" ? 15 : fontSize + (e.key === "-" ? -1 : 1);
    applyFont();
  } else if (e.ctrlKey && e.key === ",") {
    e.preventDefault();
    void api.openWindow("settings");
  } else if (e.key === "Delete" && !typing && chat.session) {
    deleteButton.click();
  } else if (e.key === "Escape" && typing && chat.busy) {
    chat.stop();
  }
});

void listen("history://changed", () => void reload());
void listen<string>("history://select", (e) => void select(e.payload));
void listen("settings://changed", () => void composer.refreshModel());

applyFont();
void reload().then(() => showSession(chat.session ?? null)).then(async () => {
  if (selectedId) showSession(await api.historyGet(selectedId));
});
