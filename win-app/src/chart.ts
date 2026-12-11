// 回答里的 ```echarts 代码块 → 图表。对应 Mac 版 ChartSpec.swift。
//
// 安全：模型给的 JSON 从不直接交给 ECharts。先解析成只含数据的 ChartSpec，再由这里重新组装 option，
// 所以模型写的 formatter、rich text、HTML tooltip 之类都不会生效（ECharts 的 tooltip 会把字符串当 HTML）。
import * as echarts from "echarts/core";
import { BarChart, LineChart, PieChart, RadarChart, ScatterChart } from "echarts/charts";
import { GridComponent, LegendComponent, TitleComponent, TooltipComponent } from "echarts/components";
import { CanvasRenderer } from "echarts/renderers";

echarts.use([BarChart, LineChart, PieChart, ScatterChart, RadarChart, GridComponent, LegendComponent, TitleComponent, TooltipComponent, CanvasRenderer]);

export type ChartKind = "bar" | "line" | "pie" | "scatter" | "radar";

export interface ChartPoint {
  series: string;
  category?: string;
  x?: number;
  y: number;
}

export interface ChartSpec {
  title?: string;
  kind: ChartKind;
  horizontal: boolean;
  categories: string[];
  points: ChartPoint[];
  logScale: boolean;
  valueMin?: number;
  valueMax?: number;
  radarMax: number[];
}

export const MAX_POINTS = 400;
const KINDS: ChartKind[] = ["bar", "line", "pie", "scatter", "radar"];

type Obj = Record<string, unknown>;
const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);

function num(v: unknown): number | undefined {
  if (typeof v === "number") return Number.isFinite(v) ? v : undefined;
  if (typeof v === "string" && v.trim() !== "") {
    const d = Number(v.trim());
    return Number.isFinite(d) ? d : undefined;
  }
  return undefined;
}

function label(v: unknown): string | undefined {
  if (typeof v === "string") return v;
  if (typeof v === "number") return String(v);
  if (isObj(v)) return label(v.value);
  return undefined;
}

/** 一个 ```json 代码块是不是 ECharts 配置。 */
export function looksLikeECharts(json: string): boolean {
  if (!json.includes('"series"')) return false;
  return ['"xAxis"', '"yAxis"', '"radar"', '"type": "pie"', '"type":"pie"', '"title"'].some((k) => json.includes(k));
}

export function seriesNames(spec: ChartSpec): string[] {
  const seen: string[] = [];
  for (const p of spec.points) if (!seen.includes(p.series)) seen.push(p.series);
  return seen;
}

export function parseChart(json: string): ChartSpec | null {
  let root: unknown;
  try {
    root = JSON.parse(json.trim());
  } catch {
    return null;
  }
  if (!isObj(root)) return null;
  const titleRaw = root.title;
  const title = isObj(titleRaw)
    ? label(titleRaw.text)
    : Array.isArray(titleRaw) && isObj(titleRaw[0])
      ? label(titleRaw[0].text)
      : typeof titleRaw === "string" ? titleRaw : undefined;

  const seriesList: Obj[] = Array.isArray(root.series) ? root.series.filter(isObj) : isObj(root.series) ? [root.series] : [];
  const first = seriesList[0];
  if (!first) return null;
  const kind = String(first.type ?? "bar").toLowerCase() as ChartKind;
  if (!KINDS.includes(kind)) return null;

  const axis = (key: string): Obj | undefined => {
    const a = root as Obj;
    if (isObj(a[key])) return a[key] as Obj;
    const arr = a[key];
    return Array.isArray(arr) && isObj(arr[0]) ? arr[0] : undefined;
  };
  if (kind === "radar") return parseRadar(root, seriesList, title);

  const xAxis = axis("xAxis"), yAxis = axis("yAxis");
  const horizontal = kind === "bar" && (yAxis?.type === "category" || (yAxis?.data !== undefined && xAxis?.data === undefined));
  const catAxis = horizontal ? yAxis : xAxis;
  const categories: string[] = Array.isArray(catAxis?.data) ? (catAxis!.data as unknown[]).map(label).filter((s): s is string => s !== undefined) : [];
  const valueAxis = horizontal ? xAxis : yAxis;

  const points: ChartPoint[] = [];
  seriesList.forEach((s, i) => {
    const type = String(s.type ?? kind).toLowerCase();
    if (!(type === kind || (kind !== "pie" && type !== "pie" && KINDS.includes(type as ChartKind)))) return;
    const name = typeof s.name === "string" ? s.name : seriesList.length > 1 ? `Series ${i + 1}` : title ?? "";
    if (!Array.isArray(s.data)) return;
    for (const [j, item] of (s.data as unknown[]).entries()) {
      if (points.length >= MAX_POINTS) break;
      if (kind === "pie") {
        if (!isObj(item)) continue;
        const v = num(item.value);
        if (v === undefined) continue;
        const cat = label(item.name ?? "") || String(j + 1);
        if (!categories.includes(cat)) categories.push(cat);
        points.push({ series: name, category: cat, y: v });
      } else if (kind === "scatter") {
        if (!Array.isArray(item) || item.length < 2) continue;
        const x = num(item[0]), y = num(item[1]);
        if (x === undefined || y === undefined) continue;
        points.push({ series: name, x, y });
      } else {
        let value: number | undefined;
        let cat: string | undefined = j < categories.length ? categories[j] : undefined;
        if (num(item) !== undefined) value = num(item);
        else if (isObj(item)) {
          value = num(item.value);
          cat = label(item.name) ?? cat;
        } else if (Array.isArray(item) && item.length >= 2) {
          cat = label(item[0]);
          value = num(item[1]);
        }
        if (value === undefined) continue;
        const category = cat ?? String(j + 1);
        if (!categories.includes(category)) categories.push(category);
        points.push({ series: name, category, y: value });
      }
    }
  });
  if (points.length === 0) return null;
  const spec: ChartSpec = { title: title || undefined, kind, horizontal, categories, points, logScale: false, radarMax: [] };
  if (kind === "bar" || kind === "line") {
    spec.logScale = valueAxis?.type === "log" && points.every((p) => p.y > 0);
    spec.valueMin = num(valueAxis?.min);
    spec.valueMax = num(valueAxis?.max);
  }
  return spec;
}

function parseRadar(root: Obj, series: Obj[], title?: string): ChartSpec | null {
  const radar = isObj(root.radar) ? root.radar : Array.isArray(root.radar) && isObj(root.radar[0]) ? root.radar[0] : undefined;
  const indicators = Array.isArray(radar?.indicator) ? (radar!.indicator as unknown[]).filter(isObj) : [];
  if (indicators.length < 3) return null;
  const names = indicators.map((ind, i) => label(ind.name) ?? label(ind.text) ?? String(i + 1));
  const maxes = indicators.map((ind) => num(ind.max) ?? 0);
  const points: ChartPoint[] = [];
  for (const s of series) {
    if (String(s.type ?? "").toLowerCase() !== "radar" || !Array.isArray(s.data)) continue;
    for (const [j, item] of (s.data as unknown[]).entries()) {
      const values = isObj(item) && Array.isArray(item.value) ? item.value : Array.isArray(item) ? item : null;
      if (!values) continue;
      const name = isObj(item) && typeof item.name === "string" ? item.name : String(j + 1);
      values.slice(0, names.length).forEach((v, k) => {
        const y = num(v);
        if (y === undefined) return;
        points.push({ series: name, category: names[k], y });
        maxes[k] = Math.max(maxes[k], y);
      });
      if (points.length >= MAX_POINTS) break;
    }
  }
  if (points.length === 0) return null;
  return { title: title || undefined, kind: "radar", horizontal: false, categories: names, points, logScale: false, radarMax: maxes.map((m) => (m > 0 ? m : 1)) };
}

const PALETTE = ["#3b82f6", "#22c55e", "#f59e0b", "#a855f7", "#ef4444", "#14b8a6", "#ec4899", "#eab308", "#6366f1", "#a16207"];

/** 由 ChartSpec 重新组装 ECharts option（不含任何来自模型的格式化字符串）。 */
export function toOption(spec: ChartSpec, large: boolean): Obj {
  const names = seriesNames(spec);
  const text = (s: string) => s; // ECharts 画在 canvas 上，文字不会被当成 HTML
  const base: Obj = {
    color: PALETTE,
    animation: large,
    title: spec.title ? { text: text(spec.title), left: "center", textStyle: { fontSize: large ? 15 : 13 } } : undefined,
    // tooltip 用 ECharts 自带的格式（自动转义），不用任何自定义 formatter
    tooltip: { trigger: spec.kind === "pie" || spec.kind === "scatter" || spec.kind === "radar" ? "item" : "axis", confine: true, renderMode: "richText" },
    legend: names.length > 1 || spec.kind === "pie" ? { bottom: 0, type: "scroll" } : undefined,
  };
  const valueAxis: Obj = {
    type: spec.logScale ? "log" : "value",
    min: spec.valueMin,
    max: spec.valueMax,
  };
  switch (spec.kind) {
    case "pie":
      return {
        ...base,
        series: [{
          type: "pie",
          radius: ["45%", "70%"],
          data: spec.points.map((p) => ({ name: p.category ?? "", value: p.y })),
          label: { show: large },
        }],
      };
    case "scatter":
      return {
        ...base,
        grid: { containLabel: true, left: 12, right: 16, top: spec.title ? 40 : 16, bottom: names.length > 1 ? 36 : 12 },
        xAxis: { type: "value", scale: true },
        yAxis: { type: "value", scale: true },
        series: names.map((n) => ({ type: "scatter", name: n, data: spec.points.filter((p) => p.series === n).map((p) => [p.x ?? 0, p.y]) })),
      };
    case "radar":
      return {
        ...base,
        radar: { indicator: spec.categories.map((c, i) => ({ name: c, max: spec.radarMax[i] ?? 1 })), radius: large ? "65%" : "58%" },
        series: [{
          type: "radar",
          data: names.map((n) => ({ name: n, value: spec.categories.map((c) => spec.points.find((p) => p.series === n && p.category === c)?.y ?? 0) })),
          areaStyle: { opacity: 0.12 },
        }],
      };
    default: {
      const catAxis = { type: "category", data: spec.categories, axisLabel: { interval: 0, hideOverlap: true } };
      const series = names.map((n) => ({
        type: spec.kind,
        name: n,
        data: spec.categories.map((c) => spec.points.find((p) => p.series === n && p.category === c)?.y ?? null),
        emphasis: { focus: "series" },
      }));
      return {
        ...base,
        grid: { containLabel: true, left: 12, right: 16, top: spec.title ? 40 : 16, bottom: names.length > 1 ? 36 : 12 },
        xAxis: spec.horizontal ? valueAxis : catAxis,
        yAxis: spec.horizontal ? { ...catAxis, inverse: true } : valueAxis,
        series,
      };
    }
  }
}

/** 在一个容器里画图。返回清理函数。 */
export function mountChart(el: HTMLElement, spec: ChartSpec, large = false): () => void {
  const dark = matchMedia("(prefers-color-scheme: dark)").matches;
  const chart = echarts.init(el, dark ? "dark" : undefined, { renderer: "canvas" });
  chart.setOption({ backgroundColor: "transparent", ...toOption(spec, large) });
  const ro = new ResizeObserver(() => chart.resize());
  ro.observe(el);
  return () => {
    ro.disconnect();
    chart.dispose();
  };
}
