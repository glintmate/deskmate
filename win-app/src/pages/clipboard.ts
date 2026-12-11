// 剪贴板历史面板：快捷键打开；↑↓ 选择，回车粘贴到原来的程序，Shift+回车只复制，Delete 删除。
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { api, type ClipItem } from "../api";
import { t } from "../i18n";
import { confirmDialog, el, popupMenu } from "../ui";
import "./clipboard.css";

const win = getCurrentWindow();
const app = document.getElementById("app")!;
document.title = t("剪贴板历史");

const search = el("input", "search");
search.type = "search";
search.placeholder = t("搜索剪贴板（也能搜图片里的文字）");
const list = el("div", "clip-list");
const foot = el("div", "clip-foot");
const clear = el("button", "link-button small", t("清空（保留置顶）"));
foot.append(el("span", "muted small", t("回车粘贴 · ⇧回车只复制 · Delete 删除")), el("span", "spacer"), clear);
app.append(search, list, foot);

let items: ClipItem[] = [];
let index = 0;
const thumbs = new Map<string, string>();

async function thumb(id: string, img: HTMLImageElement) {
  let url = thumbs.get(id);
  if (!url) {
    const buf = await api.clipboardImage(id);
    url = URL.createObjectURL(new Blob([buf], { type: "image/png" }));
    thumbs.set(id, url);
  }
  img.src = url;
}

const fmt = new Intl.DateTimeFormat(undefined, { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" });

function render() {
  list.replaceChildren(
    ...items.map((it, i) => {
      const row = el("div", i === index ? "clip-row selected" : "clip-row");
      const body = el("div", "clip-body");
      if (it.kind === "image") {
        const img = el("img", "clip-thumb");
        void thumb(it.id, img);
        body.append(img, el("div", "muted small", `${t("图片")} ${it.width}×${it.height}${it.ocrText ? " · " + it.ocrText.slice(0, 40) : ""}`));
      } else {
        body.append(el("div", "clip-text", it.text.slice(0, 400)));
      }
      body.append(el("div", "clip-meta", (it.pinned ? "📌 " : "") + fmt.format(new Date(it.createdAt))));
      row.append(body);
      row.onclick = () => {
        index = i;
        void paste(false);
      };
      row.oncontextmenu = (e) => {
        e.preventDefault();
        index = i;
        render();
        popupMenu(e.clientX, e.clientY, [
          { label: t("复制"), run: () => void paste(true) },
          { label: t("翻译"), run: () => void api.translateText(it.text || it.ocrText || ""), disabled: !(it.text || it.ocrText) },
          { label: it.pinned ? t("取消置顶") : t("置顶"), run: () => void api.clipboardSetPinned(it.id, !it.pinned).then(load) },
          "separator",
          { label: t("删除"), danger: true, run: () => void remove(it) },
        ]);
      };
      return row;
    }),
  );
  if (!items.length) list.append(el("div", "empty muted", t("还没有记录。复制的文字和图片会出现在这里。")));
  list.children[index]?.scrollIntoView({ block: "nearest" });
}

async function load() {
  items = await api.clipboardList(search.value);
  index = Math.min(index, Math.max(0, items.length - 1));
  render();
}

async function paste(copyOnly: boolean) {
  const it = items[index];
  if (!it) return;
  if (copyOnly) await api.clipboardCopy(it.id);
  else await api.clipboardPaste(it.id);
  if (copyOnly) await win.hide();
}

async function remove(it: ClipItem) {
  await api.clipboardDelete(it.id);
  thumbs.delete(it.id);
  await load();
}

clear.onclick = async () => {
  if (await confirmDialog({ title: t("清空"), message: t("清空剪贴板历史？置顶的会保留，其余的彻底删除。"), confirm: t("清空"), danger: true })) {
    await api.clipboardClear();
    await load();
  }
};

search.oninput = () => {
  index = 0;
  void load();
};

document.addEventListener("keydown", (e) => {
  if (e.isComposing) return;
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    e.preventDefault();
    index = Math.max(0, Math.min(items.length - 1, index + (e.key === "ArrowDown" ? 1 : -1)));
    render();
  } else if (e.key === "Enter") {
    e.preventDefault();
    void paste(e.shiftKey);
  } else if (e.key === "Delete" && items[index]) {
    e.preventDefault();
    void remove(items[index]);
  } else if (e.key === "Escape" && !e.defaultPrevented) {
    void win.hide();
  }
});

void win.onFocusChanged(({ payload }) => {
  if (!payload && !document.querySelector(".dialog-backdrop")) void win.hide();
});
void listen("clipboard://changed", () => void load());
void listen("clipboard://open", () => {
  search.value = "";
  index = 0;
  void load();
  search.focus();
});
void load();
search.focus();
