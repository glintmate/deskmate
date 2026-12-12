// 设置：大模型（地址、模型、Key）、翻译、追问、剪贴板、快捷键。
import { api, type Settings, type Thinking } from "../api";
import { setUiLanguage, t } from "../i18n";
import { confirmDialog, el } from "../ui";
import "./settings.css";

const app = document.getElementById("app")!;
document.title = t("设置");

const LANGS: [string, string][] = [
  ["zh-Hans", "简体中文"], ["zh-Hant", "繁體中文"], ["en", "English"], ["ja", "日本語"], ["ko", "한국어"],
  ["fr", "Français"], ["de", "Deutsch"], ["es", "Español"], ["ru", "Русский"],
];
const PRESETS: [string, string][] = [
  ["OpenAI", "https://api.openai.com/v1"], ["DeepSeek", "https://api.deepseek.com/v1"],
  ["OpenRouter", "https://openrouter.ai/api/v1"], ["Ollama（本机）", "http://localhost:11434/v1"],
  ["LM Studio（本机）", "http://localhost:1234/v1"],
];

function section(title: string) {
  const s = el("section");
  s.append(el("h2", undefined, title));
  app.append(s);
  return s;
}

function field(parent: HTMLElement, label: string, control: HTMLElement, hint?: string) {
  const row = el("label", "field");
  row.append(el("span", "field-label", label), control);
  if (hint) row.append(el("span", "muted small", hint));
  parent.append(row);
  return control;
}

/** 快捷键录制框：按下组合键即记录，Backspace 清空。 */
function hotkeyInput(value: string): HTMLInputElement {
  const input = el("input", "hotkey");
  input.value = value;
  input.readOnly = true;
  input.onkeydown = (e) => {
    e.preventDefault();
    if (e.key === "Backspace" || e.key === "Delete") {
      input.value = "";
      return;
    }
    const mods = [e.ctrlKey && "Ctrl", e.altKey && "Alt", e.shiftKey && "Shift", e.metaKey && "Super"].filter(Boolean) as string[];
    let key = "";
    if (/^Key[A-Z]$/.test(e.code)) key = e.code.slice(3);
    else if (/^Digit\d$/.test(e.code)) key = e.code.slice(5);
    else if (/^F\d{1,2}$/.test(e.code)) key = e.code;
    else if (["Space", "Backquote", "Slash", "Period", "Comma", "Semicolon"].includes(e.code)) key = e.code;
    if (key && mods.length && !(mods.length === 1 && mods[0] === "Shift")) input.value = [...mods, key].join("+");
  };
  return input;
}

async function main() {
  const { settings: s, hasKey } = await api.getSettings();

  // ── 大模型 ──
  const llm = section(t("大模型"));
  const preset = el("select");
  preset.append(el("option", undefined, "—"));
  for (const [name, url] of PRESETS) {
    const o = el("option", undefined, name);
    o.value = url;
    preset.append(o);
  }
  const baseUrl = el("input");
  baseUrl.value = s.llmBaseUrl;
  baseUrl.placeholder = "https://api.deepseek.com/v1";
  preset.onchange = () => preset.value !== "—" && (baseUrl.value = preset.value);
  const urlRow = el("div", "inline");
  urlRow.append(baseUrl, preset);
  field(llm, t("接口地址"), urlRow);

  const model = el("input");
  model.value = s.llmModel;
  model.setAttribute("list", "models");
  const datalist = el("datalist");
  datalist.id = "models";
  const fetchModels = el("button", "button", t("获取模型列表"));
  const modelRow = el("div", "inline");
  modelRow.append(model, fetchModels, datalist);
  const modelHint = el("span", "muted small");
  field(llm, t("模型"), modelRow).after(modelHint);
  fetchModels.onclick = async () => {
    modelHint.textContent = "…";
    try {
      // 刚填的 Key 先存起来（绑定到当前填写的地址），才能用它拉列表
      if (key.value.trim()) {
        await api.setApiKey(key.value.trim(), baseUrl.value);
        key.value = "";
        key.placeholder = t("已保存，留空不修改");
        clearKey.hidden = false;
      }
      const ids = await api.listModels(baseUrl.value);
      datalist.replaceChildren(...ids.map((id) => Object.assign(el("option"), { value: id })));
      modelHint.textContent = `${ids.length}`;
    } catch (e) {
      modelHint.textContent = String(e);
    }
  };

  const key = el("input");
  key.type = "password";
  key.autocomplete = "off";
  key.placeholder = hasKey ? t("已保存，留空不修改") : "sk-…";
  const clearKey = el("button", "button", t("清除 Key"));
  clearKey.hidden = !hasKey;
  clearKey.onclick = async () => {
    await api.setApiKey(null, baseUrl.value);
    clearKey.hidden = true;
    key.placeholder = "sk-…";
  };
  const keyRow = el("div", "inline");
  keyRow.append(key, clearKey);
  field(llm, t("API Key（保存在 Windows 凭据管理器）"), keyRow);
  llm.append(el("p", "muted small", t("安全说明：模型只能回答文字，没有任何操作电脑的能力；API Key 只存在系统凭据库里。")));
  llm.append(el("p", "muted small", t("API Key 只会发往保存它时的接口地址；换了地址需要重新填写。公网地址必须是 https。")));

  // ── 翻译 ──
  const tr = section(t("翻译"));
  const targets = el("div", "checks");
  for (const [code, name] of LANGS) {
    const lab = el("label", "check");
    const cb = el("input");
    cb.type = "checkbox";
    cb.value = code;
    cb.checked = s.targets.includes(code);
    lab.append(cb, name);
    targets.append(lab);
  }
  field(tr, t("翻译目标语言（第一种也是追问的回答语言）"), targets);
  const glossary = el("textarea");
  glossary.rows = 4;
  glossary.value = s.glossary;
  glossary.placeholder = "RAG = 检索增强生成";
  field(tr, t("术语表（每行：术语 = 译法）"), glossary);

  const accent = el("select");
  for (const [v, l] of [["en-US", t("美式")], ["en-GB", t("英式")]]) {
    const o = el("option", undefined, l);
    o.value = v;
    accent.append(o);
  }
  accent.value = s.speechAccent;
  const addVoices = el("button", "button", t("添加系统语音…"));
  addVoices.onclick = () => void api.openSpeechSettings();
  const accentRow = el("div", "inline");
  accentRow.append(accent, addVoices);
  field(tr, t("英语发音"), accentRow, t("用 Windows 自带的离线语音朗读。没有英式语音时，可以在系统设置里添加「英语（英国）」语音。"));
  const autoSpeak = el("input");
  autoSpeak.type = "checkbox";
  autoSpeak.checked = s.speechAutoSpeak;
  field(tr, t("查单词时自动朗读"), autoSpeak);

  // 模型朗读：音质接近 Mac，但要联网、按量计费；只有勾选并填了模型才用，3 秒没出声自动改用系统语音
  const useModelVoice = el("input");
  useModelVoice.type = "checkbox";
  useModelVoice.checked = s.speechUseModel;
  field(tr, t("用模型朗读（音质更好）"), useModelVoice, t("用上面大模型服务的朗读接口（OpenAI 兼容 /audio/speech），要联网、按量计费。3 秒没出声会自动改用系统语音。"));
  const voiceModel = el("input");
  voiceModel.value = s.speechModel;
  voiceModel.placeholder = "tts-1 / gpt-4o-mini-tts";
  field(tr, t("朗读模型"), voiceModel);
  const voiceName = el("input");
  voiceName.value = s.speechVoice;
  voiceName.placeholder = "alloy";
  const preview = el("button", "button", t("试听"));
  const previewNote = el("span", "muted small");
  preview.onclick = async (e) => {
    e.preventDefault();
    if (!voiceModel.value.trim()) {
      previewNote.textContent = t("先填朗读模型");
      return;
    }
    previewNote.textContent = t("合成中…");
    try {
      const ms = await api.previewModelSpeech(voiceModel.value.trim(), voiceName.value.trim());
      previewNote.textContent = t("可以用，%s 秒出声", (ms / 1000).toFixed(1));
    } catch (err) {
      previewNote.textContent = String(err);
    }
  };
  const voiceRow = el("div", "inline");
  voiceRow.append(voiceName, preview, previewNote);
  field(tr, t("朗读声音"), voiceRow);

  // ── 追问 ──
  const chat = section(t("追问"));
  const save = el("input");
  save.type = "checkbox";
  save.checked = s.saveChatHistory;
  field(chat, t("保存追问历史"), save);
  const thinking = el("select");
  for (const [v, l] of [["auto", "自动"], ["on", "开启"], ["off", "关闭"]]) {
    const o = el("option", undefined, t(l));
    o.value = v;
    thinking.append(o);
  }
  thinking.value = s.thinking;
  field(chat, t("思考模式"), thinking);
  const clearHistory = el("button", "button", t("清空追问历史…"));
  clearHistory.onclick = async () => {
    if (await confirmDialog({ title: t("清空追问历史…"), message: t("清空全部追问历史？删除后无法恢复。"), confirm: t("清空"), danger: true })) {
      await api.historyClear();
    }
  };
  chat.append(clearHistory);

  // ── 剪贴板 ──
  const cbSec = section(t("剪贴板历史"));
  const cbOn = el("input");
  cbOn.type = "checkbox";
  cbOn.checked = s.clipboardEnabled;
  field(cbSec, t("记录剪贴板历史"), cbOn);
  const days = el("input");
  days.type = "number";
  days.min = "0";
  days.value = String(s.clipboardRetentionDays);
  field(cbSec, t("保留天数（0 = 不按时间删）"), days);
  const maxItems = el("input");
  maxItems.type = "number";
  maxItems.min = "20";
  maxItems.value = String(s.clipboardMaxItems);
  field(cbSec, t("最多条数"), maxItems);
  const ocr = el("input");
  ocr.type = "checkbox";
  ocr.checked = s.clipboardOcr;
  field(cbSec, t("识别图片里的文字（用于搜索）"), ocr);

  // ── 快捷键 ──
  const hk = section(t("快捷键"));
  const tap = el("select");
  for (const [v, l] of [["leftCtrl", t("连按两次左 Ctrl")], ["rightCtrl", t("连按两次右 Ctrl")], ["off", t("关闭")]]) {
    const o = el("option", undefined, l);
    o.value = v;
    tap.append(o);
  }
  tap.value = s.translateTap;
  field(hk, t("翻译"), tap, t("有选中的文字就翻译它，否则翻译鼠标下的词；弹窗里按 Tab 切换 词 / 句 / 行 / 段。"));
  const hTranslate = field(hk, t("翻译（快捷键）"), hotkeyInput(s.hotkeyTranslate)) as HTMLInputElement;
  const hCapture = field(hk, t("截图"), hotkeyInput(s.hotkeyCapture)) as HTMLInputElement;
  const hClipboard = field(hk, t("剪贴板历史"), hotkeyInput(s.hotkeyClipboard)) as HTMLInputElement;
  const hHistory = field(hk, t("追问历史"), hotkeyInput(s.hotkeyHistory)) as HTMLInputElement;

  const ui = el("select");
  for (const [v, l] of [["auto", t("跟随系统")], ["zh", "中文"], ["en", "English"]]) {
    const o = el("option", undefined, l);
    o.value = v;
    ui.append(o);
  }
  ui.value = s.uiLanguage;
  field(hk, t("界面语言"), ui);

  // ── 保存 ──
  const bar = el("div", "save-bar");
  const status = el("span", "muted small");
  const saveButton = el("button", "button primary", t("保存"));
  bar.append(status, saveButton);
  app.append(bar);
  saveButton.onclick = async () => {
    const next: Settings = {
      ...s,
      llmBaseUrl: baseUrl.value.trim(),
      llmModel: model.value.trim(),
      targets: [...targets.querySelectorAll<HTMLInputElement>("input:checked")].map((c) => c.value),
      glossary: glossary.value,
      saveChatHistory: save.checked,
      thinking: thinking.value as Thinking,
      clipboardEnabled: cbOn.checked,
      clipboardRetentionDays: Math.max(0, Number(days.value) || 0),
      clipboardMaxItems: Math.max(20, Number(maxItems.value) || 500),
      clipboardOcr: ocr.checked,
      hotkeyTranslate: hTranslate.value,
      translateTap: tap.value,
      hotkeyCapture: hCapture.value,
      hotkeyClipboard: hClipboard.value,
      hotkeyHistory: hHistory.value,
      speechAccent: accent.value,
      speechAutoSpeak: autoSpeak.checked,
      speechUseModel: useModelVoice.checked,
      speechModel: voiceModel.value.trim(),
      speechVoice: voiceName.value.trim() || "alloy",
      speechModelHint: s.speechModelHint && !useModelVoice.checked,
      uiLanguage: ui.value,
    };
    if (!next.targets.length) next.targets = ["zh-Hans"];
    try {
      if (key.value.trim()) {
        await api.setApiKey(key.value.trim(), next.llmBaseUrl);
        key.value = "";
        key.placeholder = t("已保存，留空不修改");
        clearKey.hidden = false;
      }
      const failed = await api.saveSettings(next);
      Object.assign(s, next);
      setUiLanguage(next.uiLanguage);
      status.textContent = failed.length ? t("这些快捷键被占用，没有生效：%s", failed.join("、")) : t("已保存");
    } catch (e) {
      status.textContent = String(e);
    }
  };
}

void main();
