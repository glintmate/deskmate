// 截图：先把当前显示器拍下来铺满全屏 → 点击选窗口或拖动选区 → 标注（矩形、椭圆、箭头、画笔、文字、马赛克、序号）
// → 复制（回车）/ 保存 / 识别文字并翻译。Esc 取消。
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { api } from "../api";
import { t } from "../i18n";
import { el } from "../ui";
import "./capture.css";

type Tool = "rect" | "ellipse" | "arrow" | "pen" | "text" | "mosaic" | "number";
type Pt = { x: number; y: number };
type Shape =
  | { tool: "rect" | "ellipse" | "arrow"; color: string; width: number; a: Pt; b: Pt }
  | { tool: "pen" | "mosaic"; color: string; width: number; points: Pt[] }
  | { tool: "text"; color: string; size: number; at: Pt; text: string }
  | { tool: "number"; color: string; size: number; at: Pt; n: number };

const win = getCurrentWindow();
const canvas = el("canvas", "capture-canvas");
const ctx = canvas.getContext("2d")!;
const hint = el("div", "capture-hint");
const sizeTag = el("div", "size-tag");
const toolbar = el("div", "toolbar");
document.getElementById("app")!.append(canvas, hint, sizeTag, toolbar);

let shot: ImageBitmap;
/** 正在截图（窗口显示着）。截完窗口只是藏起来，下次再用。 */
let active = false;
/** 图片像素 / 界面像素。 */
let k = 1;
type Rect = { x: number; y: number; w: number; h: number };
let region: Rect | null = null;
let selecting: Pt | null = null;
/** 截图时屏幕上的窗口（从最上层到最下层）；还没选区时，鼠标下的窗口高亮，点一下就选它（和 Mac 版一样）。 */
let windowRects: Rect[] = [];
let hover: Rect | null = null;
let lastPointer: Pt | null = null;
let tool: Tool = "rect";
let color = "#ef4444";
let stroke = 1; // 0 细 1 中 2 粗
const shapes: Shape[] = [];
const HINT = t("点击选择窗口，或拖动选择区域 · Esc 取消");
let drawing: Shape | null = null;
let nextNumber = 1;
let mosaicSource: HTMLCanvasElement | null = null;

const WIDTHS = [2, 4, 6];
const FONT_SIZES = [16, 22, 32];
const MOSAIC = [14, 26, 42];
const COLORS = ["#ef4444", "#f59e0b", "#22c55e", "#3b82f6", "#ffffff", "#111111"];

function toImage(e: MouseEvent): Pt {
  return { x: e.clientX * k, y: e.clientY * k };
}

/** 鼠标下最上层的窗口；桌面空白处就是整个屏幕。 */
function windowAt(p: Pt): Rect {
  return (
    windowRects.find((r) => p.x >= r.x && p.y >= r.y && p.x < r.x + r.w && p.y < r.y + r.h) ??
    { x: 0, y: 0, w: shot.width, h: shot.height }
  );
}

const sameRect = (a: Rect | null, b: Rect | null) => a === b || (!!a && !!b && a.x === b.x && a.y === b.y && a.w === b.w && a.h === b.h);

function updateHover(p: Pt) {
  lastPointer = p;
  if (region || selecting) return;
  const next = windowAt(p);
  if (!sameRect(next, hover)) {
    hover = next;
    redraw();
  }
}

/** 马赛克用的低分辨率版本（整张图缩小再放大）。 */
function mosaicCanvas(block: number): HTMLCanvasElement {
  const small = document.createElement("canvas");
  small.width = Math.max(1, Math.round(shot.width / block));
  small.height = Math.max(1, Math.round(shot.height / block));
  small.getContext("2d")!.drawImage(shot, 0, 0, small.width, small.height);
  const big = document.createElement("canvas");
  big.width = shot.width;
  big.height = shot.height;
  const g = big.getContext("2d")!;
  g.imageSmoothingEnabled = false;
  g.drawImage(small, 0, 0, big.width, big.height);
  return big;
}

function drawShape(g: CanvasRenderingContext2D, s: Shape) {
  g.save();
  g.strokeStyle = g.fillStyle = s.color;
  g.lineCap = g.lineJoin = "round";
  switch (s.tool) {
    case "rect":
      g.lineWidth = s.width * k;
      g.strokeRect(Math.min(s.a.x, s.b.x), Math.min(s.a.y, s.b.y), Math.abs(s.b.x - s.a.x), Math.abs(s.b.y - s.a.y));
      break;
    case "ellipse":
      g.lineWidth = s.width * k;
      g.beginPath();
      g.ellipse((s.a.x + s.b.x) / 2, (s.a.y + s.b.y) / 2, Math.abs(s.b.x - s.a.x) / 2, Math.abs(s.b.y - s.a.y) / 2, 0, 0, Math.PI * 2);
      g.stroke();
      break;
    case "arrow": {
      g.lineWidth = s.width * k;
      const ang = Math.atan2(s.b.y - s.a.y, s.b.x - s.a.x);
      const head = (8 + s.width * 3) * k;
      g.beginPath();
      g.moveTo(s.a.x, s.a.y);
      g.lineTo(s.b.x - Math.cos(ang) * head * 0.6, s.b.y - Math.sin(ang) * head * 0.6);
      g.stroke();
      g.beginPath();
      g.moveTo(s.b.x, s.b.y);
      g.lineTo(s.b.x - head * Math.cos(ang - 0.45), s.b.y - head * Math.sin(ang - 0.45));
      g.lineTo(s.b.x - head * Math.cos(ang + 0.45), s.b.y - head * Math.sin(ang + 0.45));
      g.closePath();
      g.fill();
      break;
    }
    case "pen":
      g.lineWidth = s.width * k;
      g.beginPath();
      s.points.forEach((p, i) => (i ? g.lineTo(p.x, p.y) : g.moveTo(p.x, p.y)));
      g.stroke();
      break;
    case "mosaic": {
      // 用低分辨率图沿着笔画"刷"出来
      const src = mosaicSource ?? (mosaicSource = mosaicCanvas(MOSAIC[1]));
      g.beginPath();
      s.points.forEach((p, i) => (i ? g.lineTo(p.x, p.y) : g.moveTo(p.x, p.y)));
      g.lineWidth = s.width * k;
      g.globalCompositeOperation = "source-over";
      g.save();
      g.strokeStyle = g.createPattern(src, "no-repeat")!;
      g.stroke();
      g.restore();
      break;
    }
    case "text":
      g.font = `600 ${s.size * k}px ${getComputedStyle(document.body).fontFamily}`;
      g.textBaseline = "top";
      s.text.split("\n").forEach((line, i) => g.fillText(line, s.at.x, s.at.y + i * s.size * k * 1.25));
      break;
    case "number": {
      const r = (s.size / 2) * k;
      g.beginPath();
      g.arc(s.at.x, s.at.y, r, 0, Math.PI * 2);
      g.fill();
      g.fillStyle = s.color === "#ffffff" ? "#111" : "#fff";
      g.font = `700 ${r * 1.1}px sans-serif`;
      g.textAlign = "center";
      g.textBaseline = "middle";
      g.fillText(String(s.n), s.at.x, s.at.y + r * 0.05);
      break;
    }
  }
  g.restore();
}

function redraw() {
  ctx.clearRect(0, 0, canvas.width, canvas.height);
  ctx.drawImage(shot, 0, 0);
  ctx.fillStyle = "rgba(0,0,0,0.4)";
  // 已经选好（或正在拖）的区域优先；还在挑的时候画鼠标下的窗口（按下还没拖动时也保持高亮，不闪）
  const r = region ?? hover;
  if (!r) {
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    sizeTag.hidden = true;
    return;
  }
  sizeTag.hidden = false;
  // 选区外变暗
  ctx.fillRect(0, 0, canvas.width, r.y);
  ctx.fillRect(0, r.y + r.h, canvas.width, canvas.height - r.y - r.h);
  ctx.fillRect(0, r.y, r.x, r.h);
  ctx.fillRect(r.x + r.w, r.y, canvas.width - r.x - r.w, r.h);
  if (region) {
    ctx.save();
    ctx.beginPath();
    ctx.rect(r.x, r.y, r.w, r.h);
    ctx.clip();
    for (const s of shapes) drawShape(ctx, s);
    if (drawing) drawShape(ctx, drawing);
    ctx.restore();
  }
  ctx.strokeStyle = "#3b82f6";
  ctx.lineWidth = 1.5 * k;
  ctx.strokeRect(r.x, r.y, r.w, r.h);
  sizeTag.textContent = `${Math.round(r.w)} × ${Math.round(r.h)}`;
  sizeTag.style.left = `${r.x / k}px`;
  sizeTag.style.top = `${Math.max(0, r.y / k - 24)}px`;
}

function buildToolbar() {
  toolbar.replaceChildren();
  const tools: [Tool, string, string][] = [
    ["rect", "▭", "矩形"], ["ellipse", "◯", "椭圆"], ["arrow", "↗", "箭头"], ["pen", "✎", "画笔"],
    ["text", "T", "文字"], ["mosaic", "▦", "马赛克"], ["number", "①", "序号"],
  ];
  for (const [id, icon, tip] of tools) {
    const b = el("button", id === tool ? "tb active" : "tb", icon);
    b.title = t(tip);
    b.onclick = () => {
      tool = id;
      buildToolbar();
    };
    toolbar.append(b);
  }
  toolbar.append(el("span", "tb-sep"));
  for (const c of COLORS) {
    const b = el("button", c === color ? "swatch active" : "swatch");
    b.style.background = c;
    b.onclick = () => {
      color = c;
      buildToolbar();
    };
    toolbar.append(b);
  }
  for (let i = 0; i < 3; i++) {
    const b = el("button", i === stroke ? "tb active" : "tb");
    b.append(Object.assign(el("span", "dot"), { style: `width:${4 + i * 3}px;height:${4 + i * 3}px` }));
    b.onclick = () => {
      stroke = i;
      buildToolbar();
    };
    toolbar.append(b);
  }
  toolbar.append(el("span", "tb-sep"));
  const actions: [string, string, () => void][] = [
    ["↶", t("撤销") + " (Ctrl+Z)", undo],
    ["🔤", t("识别文字并翻译"), () => void finish("ocr")],
    ["💾", t("保存到图片文件夹"), () => void finish("save")],
    ["✕", t("取消"), cancel],
    ["✓", t("复制（回车）"), () => void finish("copy")],
  ];
  for (const [icon, tip, run] of actions) {
    const b = el("button", icon === "✓" ? "tb done" : "tb", icon);
    b.title = tip;
    b.onclick = run;
    toolbar.append(b);
  }
  placeToolbar();
}

function placeToolbar() {
  if (!region) {
    toolbar.hidden = true;
    return;
  }
  toolbar.hidden = false;
  const r = region;
  const tbw = toolbar.offsetWidth, tbh = toolbar.offsetHeight;
  let left = (r.x + r.w) / k - tbw;
  let top = (r.y + r.h) / k + 8;
  if (top + tbh > innerHeight) top = r.y / k - tbh - 8;
  if (top < 0) top = (r.y + r.h) / k - tbh - 8;
  left = Math.max(4, Math.min(left, innerWidth - tbw - 4));
  toolbar.style.left = `${left}px`;
  toolbar.style.top = `${top}px`;
}

function undo() {
  const s = shapes.pop();
  if (s?.tool === "number") nextNumber = Math.max(1, nextNumber - 1);
  redraw();
}

/** 这个窗口一直留着反复用：每次截完都回到初始状态，并清空画面（窗口是透明的，下次显示时不会闪出上一张）。 */
function reset() {
  active = false;
  region = null;
  selecting = null;
  hover = null;
  drawing = null;
  shapes.length = 0;
  nextNumber = 1;
  mosaicSource = null;
  windowRects = [];
  lastPointer = null;
  toolbar.hidden = true;
  sizeTag.hidden = true;
  hint.hidden = false;
  hint.textContent = HINT;
  document.querySelectorAll(".text-input").forEach((n) => n.remove());
  ctx.clearRect(0, 0, canvas.width, canvas.height);
}

async function cancel() {
  reset();
  await api.captureCancel();
}

/** 选区 + 标注 → PNG 交给 Rust（复制 / 保存 / 识别）。 */
async function finish(action: "copy" | "save" | "ocr") {
  if (!region) return;
  const r = region;
  const out = document.createElement("canvas");
  out.width = Math.max(1, Math.round(r.w));
  out.height = Math.max(1, Math.round(r.h));
  const g = out.getContext("2d")!;
  g.translate(-r.x, -r.y);
  g.drawImage(shot, 0, 0);
  for (const s of shapes) drawShape(g, s);
  const blob = await new Promise<Blob | null>((res) => out.toBlob(res, "image/png"));
  if (!blob) return;
  reset();
  try {
    await api.captureFinish(new Uint8Array(await blob.arrayBuffer()), action);
  } catch (e) {
    hint.hidden = false;
    hint.textContent = String(e);
  }
}

function startText(at: Pt) {
  const input = el("textarea", "text-input");
  input.style.left = `${at.x / k}px`;
  input.style.top = `${at.y / k}px`;
  input.style.color = color;
  input.style.fontSize = `${FONT_SIZES[stroke]}px`;
  document.body.append(input);
  setTimeout(() => input.focus());
  const commit = () => {
    if (input.value.trim()) shapes.push({ tool: "text", color, size: FONT_SIZES[stroke], at, text: input.value });
    input.remove();
    redraw();
  };
  input.onblur = commit;
  input.onkeydown = (e) => {
    e.stopPropagation();
    if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      input.blur();
    } else if (e.key === "Escape") {
      input.value = "";
      input.blur();
    }
  };
}

const inside = (p: Pt) => !!region && p.x >= region.x && p.y >= region.y && p.x <= region.x + region.w && p.y <= region.y + region.h;

canvas.onmousedown = (e) => {
  if (e.button !== 0) return;
  const p = toImage(e);
  if (!region || (!inside(p) && shapes.length === 0)) {
    // 还没选区，或者在选区外重新拖（没有标注时）：重新选
    region = null;
    selecting = p;
    toolbar.hidden = true;
    hint.hidden = true;
    redraw();
    return;
  }
  if (!inside(p)) return;
  const width = tool === "mosaic" ? MOSAIC[stroke] : WIDTHS[stroke];
  if (tool === "text") return startText(p);
  if (tool === "number") {
    shapes.push({ tool: "number", color, size: [22, 28, 36][stroke], at: p, n: nextNumber++ });
    return redraw();
  }
  drawing = tool === "pen" || tool === "mosaic" ? { tool, color, width, points: [p] } : { tool, color, width, a: p, b: p };
};

canvas.onmousemove = (e) => {
  const p = toImage(e);
  updateHover(p);
  if (selecting) {
    // 移动不到 4 像素算"点击"，还没开始拖
    if (Math.abs(p.x - selecting.x) < 4 && Math.abs(p.y - selecting.y) < 4 && !region) return;
    region = { x: Math.min(selecting.x, p.x), y: Math.min(selecting.y, p.y), w: Math.abs(p.x - selecting.x), h: Math.abs(p.y - selecting.y) };
    redraw();
    return;
  }
  const d = drawing;
  if (!d) return;
  if ("points" in d) d.points.push(p);
  else if ("b" in d) d.b = p;
  redraw();
};

window.onmouseup = () => {
  if (selecting) {
    const start = selecting;
    selecting = null;
    // 没拖动（或拖得太小）：选中鼠标下的窗口
    if (!region || region.w < 4 || region.h < 4) region = windowAt(start);
    hover = null;
    buildToolbar();
    redraw();
    return;
  }
  if (drawing) {
    shapes.push(drawing);
    drawing = null;
    redraw();
  }
};

canvas.ondblclick = () => region && void finish("copy");
canvas.oncontextmenu = (e) => {
  e.preventDefault();
  // 右键：有选区就取消选区，没有就退出
  if (region && shapes.length === 0) {
    region = null;
    toolbar.hidden = true;
    hint.hidden = false;
    hover = lastPointer ? windowAt(lastPointer) : null;
    redraw();
  } else if (!region) void cancel();
};

document.addEventListener("keydown", (e) => {
  if (e.key === "Escape") void cancel();
  else if (e.key === "Enter" && region) void finish("copy");
  else if (e.ctrlKey && e.key.toLowerCase() === "z") undo();
  else if (e.ctrlKey && e.key.toLowerCase() === "c" && region) void finish("copy");
  else if (e.ctrlKey && e.key.toLowerCase() === "s" && region) {
    e.preventDefault();
    void finish("save");
  }
});

// 截图快捷键 → Rust 拍好当前显示器、把这个（藏着的）窗口摆过去 → 发 capture://start → 这里画上截图再显示。
let generation = 0;
async function start() {
  const my = ++generation;
  let layout;
  try {
    layout = await api.captureLayout();
  } catch {
    return; // 还没有截图（比如程序刚启动）
  }
  const buf = await api.captureImage();
  const bitmap = await createImageBitmap(new ImageData(new Uint8ClampedArray(buf), layout.width, layout.height));
  if (my !== generation) return; // 又按了一次快捷键，以新的为准
  reset();
  shot = bitmap;
  canvas.width = shot.width;
  canvas.height = shot.height;
  k = shot.width / innerWidth;
  windowRects = layout.windows.map(([x, y, w, h]) => ({ x, y, w, h }));
  // 一打开就高亮光标下的窗口，不用先动鼠标
  lastPointer = { x: layout.cursor[0], y: layout.cursor[1] };
  hover = windowAt(lastPointer);
  redraw();
  active = true;
  await win.show();
  await win.setFocus();
}

// 窗口挪到别的显示器后尺寸会变：重新算"图片像素 / 界面像素"，选区标签和工具栏跟着摆
window.onresize = () => {
  if (!active) return;
  k = canvas.width / innerWidth;
  redraw();
  if (region) placeToolbar();
};

reset();
void listen("capture://start", () => void start());
void start(); // 窗口是截图时才临时建的（启动时没建成）：事件可能比监听早到，自己取一次
