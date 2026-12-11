// 把模型回答画成界面元素。对应 Mac 版 ChatRenderer.swift。
//
// 安全：只用 textContent / createElement 拼界面，模型输出从不经过 innerHTML；
// 链接一律当普通文字显示（不可点击）；图片只认 https，并且要用户点一下才加载（不带 Referer）。
import { looksLikeECharts, mountChart, parseChart, type ChartSpec } from "./chart";
import { t } from "./i18n";

const el = <K extends keyof HTMLElementTagNameMap>(tag: K, cls?: string, text?: string) => {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
};

/** 行内：**粗体**、`代码`。其余原样显示。 */
function inline(line: string, parent: HTMLElement) {
  const re = /(\*\*[^*]+\*\*|`[^`]+`)/g;
  let last = 0;
  for (const m of line.matchAll(re)) {
    if (m.index! > last) parent.append(line.slice(last, m.index));
    const tok = m[0];
    if (tok.startsWith("**")) parent.append(el("strong", undefined, tok.slice(2, -2)));
    else parent.append(el("code", "inline", tok.slice(1, -1)));
    last = m.index! + tok.length;
  }
  if (last < line.length) parent.append(line.slice(last));
}

/** 整行只有一张图片：`![说明](https://...)`。 */
export function parseImageLine(line: string): { alt: string; url: string } | null {
  const m = line.trim().match(/^!\[([^\]]*)\]\((\S+?)(?:\s+"[^"]*")?\)$/);
  if (!m) return null;
  try {
    const u = new URL(m[2]);
    if (u.protocol !== "https:" || !u.host) return null;
    return { alt: m[1], url: u.toString() };
  } catch {
    return null;
  }
}

function imageLine(alt: string, url: string): HTMLElement {
  const box = el("div", "img-line");
  const btn = el("button", "link-button", `🖼 ${t("加载图片")}${alt ? "：" + alt : ""}`);
  btn.title = url;
  btn.onclick = () => {
    const img = el("img", "answer-img");
    img.referrerPolicy = "no-referrer";
    img.alt = alt;
    img.src = url;
    img.onerror = () => {
      box.replaceChildren(el("span", "muted", t("图片加载失败")));
    };
    box.replaceChildren(img);
  };
  box.append(btn);
  return box;
}

/** 图表卡片：小图 + 「放大查看」（弹出大图，可悬停看数值、点图例显示 / 隐藏）。 */
function chartCard(spec: ChartSpec): HTMLElement {
  const card = el("div", "chart-card");
  const host = el("div", "chart-host");
  card.append(host);
  const open = el("button", "link-button small", `⤢ ${t("放大查看（可悬停看数值）")}`);
  open.onclick = () => openChartViewer(spec);
  card.append(open);
  // 挂到页面上之后再画（需要知道宽度）
  requestAnimationFrame(() => {
    if (host.isConnected) mountChart(host, spec);
  });
  return card;
}

export function openChartViewer(spec: ChartSpec) {
  const overlay = el("div", "chart-overlay");
  const panel = el("div", "chart-panel");
  const head = el("div", "chart-panel-head");
  head.append(el("span", "muted", t("悬停查看数值 · 点击图例显示/隐藏")));
  const close = el("button", "icon-button", "✕");
  close.title = t("关闭（Esc）");
  head.append(close);
  const host = el("div", "chart-host large");
  panel.append(head, host);
  overlay.append(panel);
  document.body.append(overlay);
  const dispose = mountChart(host, spec, true);
  const done = () => {
    dispose();
    overlay.remove();
    document.removeEventListener("keydown", onKey, true);
  };
  const onKey = (e: KeyboardEvent) => {
    if (e.key === "Escape") {
      e.stopPropagation();
      done();
    }
  };
  document.addEventListener("keydown", onKey, true);
  close.onclick = done;
  overlay.onclick = (e) => {
    if (e.target === overlay) done();
  };
}

/** 渲染一段回答。 */
export function renderMarkdown(text: string): HTMLElement {
  const root = el("div", "md");
  const parts = text.split("```");
  parts.forEach((part, i) => {
    if (i % 2 === 1) {
      const lines = part.split("\n");
      let language = "";
      if (lines.length && !lines[0].includes(" ") && lines[0].length < 20) language = lines.shift()!.toLowerCase().trim();
      const code = lines.join("\n").replace(/^\n+|\n+$/g, "");
      const closed = i < parts.length - 1;
      const isChart = language === "echarts" || language === "chart" || ((language === "json" || language === "") && looksLikeECharts(code));
      if (isChart) {
        if (!closed) {
          root.append(el("div", "muted", t("正在生成图表…")));
          return;
        }
        const spec = parseChart(code);
        if (spec) {
          root.append(chartCard(spec));
          return;
        }
      }
      const pre = el("pre", "code-block");
      pre.append(el("code", undefined, code));
      root.append(pre);
      return;
    }
    let previousBlank = false;
    for (const raw of part.split("\n")) {
      const blank = raw.trim() === "";
      if (blank) {
        if (!previousBlank && root.childNodes.length) root.append(el("div", "gap"));
        previousBlank = true;
        continue;
      }
      previousBlank = false;
      const image = parseImageLine(raw);
      if (image) {
        root.append(imageLine(image.alt, image.url));
        continue;
      }
      let line = raw;
      let cls = "line";
      const heading = line.match(/^#{1,6}\s+/);
      if (heading) {
        line = line.slice(heading[0].length);
        cls = "line heading";
      } else {
        const bullet = line.match(/^(\s*)[-*+]\s+/);
        if (bullet) {
          line = bullet[1] + "• " + line.slice(bullet[0].length);
          cls = "line bullet";
        }
      }
      const div = el("div", cls);
      inline(line, div);
      root.append(div);
    }
  });
  return root;
}
