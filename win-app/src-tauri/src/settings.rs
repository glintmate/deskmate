//! 设置：普通设置存成 JSON；API Key 只放系统凭据库（Windows 凭据管理器 / macOS 钥匙串），不落盘、不进网页界面。
//!
//! API Key 绑定在保存它时的接口来源（scheme://host:port）上：只有发往同一来源的请求才会带上它。
//! 这样即使网页界面被攻破、把接口地址改成别人的服务器，Key 也不会被发出去——换地址必须重新填 Key。

use crate::llm::Thinking;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

const KEY_SERVICE: &str = "com.soket.wodegongju.llm";
const KEY_ACCOUNT: &str = "api-key";

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    pub llm_base_url: String,
    pub llm_model: String,
    /// 翻译目标语言，第一种也是追问回答的语言。
    pub targets: Vec<String>,
    pub glossary: String,
    pub thinking: Thinking,
    pub save_chat_history: bool,
    pub chat_font_size: f64,
    pub clipboard_enabled: bool,
    /// 剪贴板历史保留天数（0 = 不按时间删）。
    pub clipboard_retention_days: u32,
    pub clipboard_max_items: usize,
    pub clipboard_ocr: bool,
    pub hotkey_translate: String,
    /// 连按两次哪个 Ctrl 翻译："leftCtrl" / "rightCtrl" / "off"。
    pub translate_tap: String,
    pub hotkey_capture: String,
    pub hotkey_clipboard: String,
    pub hotkey_history: String,
    /// 英文默认用哪种口音朗读："en-US" 或 "en-GB"。
    pub speech_accent: String,
    /// 查到单词时自动朗读一次。
    pub speech_auto_speak: bool,
    /// 用大模型服务的朗读接口读（音质好，要联网、按量计费）；只有勾选并填了朗读模型才用，3 秒没出声就改用系统语音。
    pub speech_use_model: bool,
    /// 朗读模型（OpenAI 兼容 /audio/speech），如 tts-1、gpt-4o-mini-tts。
    pub speech_model: String,
    /// 朗读声音，如 alloy。
    pub speech_voice: String,
    /// 弹窗里还要不要提示"可以用模型朗读"。
    pub speech_model_hint: bool,
    /// 界面语言："auto" / "zh" / "en"
    pub ui_language: String,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            llm_base_url: String::new(),
            llm_model: String::new(),
            targets: vec!["zh-Hans".into(), "en".into()],
            glossary: String::new(),
            thinking: Thinking::Auto,
            save_chat_history: true,
            chat_font_size: 15.0,
            clipboard_enabled: true,
            clipboard_retention_days: 30,
            clipboard_max_items: 500,
            clipboard_ocr: true,
            hotkey_translate: "Ctrl+Alt+D".into(),
            translate_tap: "leftCtrl".into(),
            hotkey_capture: "Ctrl+Alt+A".into(),
            hotkey_clipboard: "Ctrl+Alt+V".into(),
            hotkey_history: "Ctrl+Alt+H".into(),
            speech_accent: "en-US".into(),
            speech_auto_speak: false,
            speech_use_model: false,
            speech_model: String::new(),
            speech_voice: "alloy".into(),
            speech_model_hint: true,
            ui_language: "auto".into(),
        }
    }
}

/// 允许的翻译目标语言（和界面上的选项一致）。
const LANGUAGES: [&str; 9] = ["zh-Hans", "zh-Hant", "en", "ja", "ko", "fr", "de", "es", "ru"];

impl Settings {
    pub fn load(path: &PathBuf) -> Self {
        let s: Settings = std::fs::read(path).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default();
        s.sanitized()
    }

    /// 校验网页界面传来的设置：不信任界面，取值一律收进合理范围。
    pub fn sanitized(mut self) -> Self {
        let d = Settings::default();
        self.llm_base_url = self.llm_base_url.trim().chars().take(500).collect();
        self.llm_model = self.llm_model.trim().chars().take(200).collect();
        self.targets.retain(|t| LANGUAGES.contains(&t.as_str()));
        self.targets.dedup();
        self.targets.truncate(3);
        if self.targets.is_empty() {
            self.targets = d.targets.clone();
        }
        self.glossary = self.glossary.chars().take(20_000).collect();
        self.chat_font_size = if self.chat_font_size.is_finite() { self.chat_font_size.clamp(11.0, 28.0) } else { d.chat_font_size };
        self.clipboard_retention_days = self.clipboard_retention_days.min(3650);
        self.clipboard_max_items = self.clipboard_max_items.clamp(20, 5000);
        for hk in [&mut self.hotkey_translate, &mut self.hotkey_capture, &mut self.hotkey_clipboard, &mut self.hotkey_history] {
            *hk = hk.trim().chars().take(40).collect();
        }
        if !["en-US", "en-GB"].contains(&self.speech_accent.as_str()) {
            self.speech_accent = d.speech_accent.clone();
        }
        if !["leftCtrl", "rightCtrl", "off"].contains(&self.translate_tap.as_str()) {
            self.translate_tap = d.translate_tap.clone();
        }
        if !["auto", "zh", "en"].contains(&self.ui_language.as_str()) {
            self.ui_language = d.ui_language;
        }
        self
    }

    pub fn save(&self, path: &PathBuf) -> Result<(), String> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        let data = serde_json::to_vec_pretty(self).map_err(|e| e.to_string())?;
        // 先写临时文件再改名：写到一半断电也不会把设置写坏
        let tmp = path.with_extension("json.tmp");
        std::fs::write(&tmp, data).map_err(|e| e.to_string())?;
        std::fs::rename(&tmp, path).map_err(|e| e.to_string())
    }
}

fn entry() -> Result<keyring::Entry, String> {
    keyring::Entry::new(KEY_SERVICE, KEY_ACCOUNT).map_err(|e| e.to_string())
}

#[derive(Serialize, Deserialize)]
struct StoredKey {
    origin: String,
    key: String,
}

fn stored_key() -> Option<StoredKey> {
    let raw = entry().ok()?.get_password().ok()?;
    serde_json::from_str::<StoredKey>(&raw).ok().filter(|k| !k.key.is_empty())
}

/// 发往 `base_url` 的请求可以带的 API Key：只有来源和保存时一致才给。
pub fn api_key_for(base_url: &str) -> Option<String> {
    let k = stored_key()?;
    (crate::llm::origin(base_url)? == k.origin).then_some(k.key)
}

/// 设置或清除 API Key（None / 空字符串 = 删除）。Key 绑定到 `base_url` 的来源上。
pub fn set_api_key(key: Option<&str>, base_url: &str) -> Result<(), String> {
    let e = entry()?;
    match key.map(str::trim).filter(|k| !k.is_empty()) {
        Some(k) => {
            if k.len() > 1000 || k.chars().any(|c| c.is_control()) {
                return Err("API Key 格式不正确".into());
            }
            let origin = crate::llm::origin(base_url).ok_or("请先填写正确的接口地址（公网地址需要 https）")?;
            let data = serde_json::to_string(&StoredKey { origin, key: k.to_string() }).map_err(|e| e.to_string())?;
            e.set_password(&data).map_err(|e| e.to_string())
        }
        None => match e.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(err) => Err(err.to_string()),
        },
    }
}
