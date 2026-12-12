//! 朗读：Windows 自带的离线语音（WinRT `Windows.Media.SpeechSynthesis`），和 Mac 版的规则一致：
//! 英文按设置的口音（美 / 英）读，单词读慢一点，查到单词时可以自动读一次。
//!
//! 选语音、判断单词这些纯逻辑放在上面，可以在任何系统上跑测试；真正发声的部分只在 Windows 下编译。

use serde::Serialize;

/// 翻译用的语言代码 → 语音的地区代码（和 Mac 版 `SpeechPlayer.voiceLanguage` 一致）。
pub fn voice_language(code: &str) -> String {
    match code {
        "zh-Hans" => "zh-CN",
        "zh-Hant" => "zh-TW",
        "en" => "en-US",
        "ja" => "ja-JP",
        "ko" => "ko-KR",
        "fr" => "fr-FR",
        "de" => "de-DE",
        "es" => "es-ES",
        "it" => "it-IT",
        "pt" => "pt-BR",
        "ru" => "ru-RU",
        other => other,
    }
    .to_string()
}

fn base(code: &str) -> String {
    code.split(['-', '_']).next().unwrap_or("").to_ascii_lowercase()
}

/// 实际朗读用的地区代码：英文用口音（`accent` 优先，其次设置里的默认口音），其它语言按语言代码换算。
pub fn resolve_language(lang: &str, accent: Option<&str>, default_accent: &str) -> String {
    if base(lang) == "en" {
        let a = accent.unwrap_or(default_accent);
        return if a == "en-GB" { "en-GB".into() } else { "en-US".into() };
    }
    voice_language(lang)
}

/// 一个"词"：没有空白和句读；拉丁字母最多 32 个字符，中日韩最多 6 个字。
/// 用来决定是否自动朗读、是否放慢、是否显示美 / 英两个发音按钮。
pub fn is_word(text: &str) -> bool {
    let t = text.trim();
    if t.is_empty() || t.chars().any(|c| c.is_whitespace()) {
        return false;
    }
    let mut cjk = 0;
    let mut count = 0;
    for c in t.chars() {
        count += 1;
        let u = c as u32;
        if (0x3040..=0x30FF).contains(&u) || (0x4E00..=0x9FFF).contains(&u) || (0xAC00..=0xD7AF).contains(&u) {
            cjk += 1;
        } else if !(c.is_alphanumeric() || c == '-' || c == '\'' || c == '’' || c == '.') {
            return false;
        }
    }
    if cjk > 0 { cjk <= 6 && count <= 8 } else { count <= 32 }
}

/// 系统里的一个语音（只取选语音需要的信息）。
#[derive(Clone, Debug, PartialEq)]
pub struct VoiceInfo {
    pub id: String,
    pub language: String,
}

/// 挑语音：地区完全一致优先（系统默认语音再优先），其次同一种语言；都没有就返回 None（用系统默认语音）。
#[cfg_attr(not(windows), allow(dead_code))]
pub fn pick_voice<'a>(voices: &'a [VoiceInfo], language: &str, default_id: Option<&str>) -> Option<&'a VoiceInfo> {
    let exact: Vec<&VoiceInfo> = voices.iter().filter(|v| v.language.eq_ignore_ascii_case(language)).collect();
    let pool = if exact.is_empty() {
        voices.iter().filter(|v| base(&v.language) == base(language)).collect()
    } else {
        exact
    };
    pool.iter().find(|v| Some(v.id.as_str()) == default_id).or(pool.first()).copied()
}

/// 有没有这个地区的语音（只认地区完全一致的，用来决定显不显示"英"按钮）。
pub fn has_exact_voice(voices: &[VoiceInfo], language: &str) -> bool {
    voices.iter().any(|v| v.language.eq_ignore_ascii_case(language))
}

/// 弹窗打开时需要的朗读信息。
#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SourceInfo {
    /// 原文语言（翻译用的代码，如 "en"、"zh-Hans"）。
    pub language: String,
    pub is_word: bool,
    /// 英文单词可选的口音（只列出系统里有语音的），其它情况为空。
    pub accents: Vec<String>,
    /// 系统里有没有这种语言的语音（没有时会用默认语音硬读，比如中文声音读英文，弹窗里提示去安装）。
    pub has_voice: bool,
}

pub fn source_info(text: &str, voices: &[VoiceInfo]) -> SourceInfo {
    let language = crate::chat::guess_language(text).to_string();
    let word = is_word(text);
    let accents = if language == "en" && word {
        ["en-US", "en-GB"].into_iter().filter(|a| has_exact_voice(voices, a)).map(String::from).collect()
    } else {
        vec![]
    };
    let lang = voice_language(&language);
    let has_voice = voices.iter().any(|v| base(&v.language) == base(&lang));
    SourceInfo { language, is_word: word, accents, has_voice }
}

/// 单词读慢一点（和 Mac 一样是正常语速的 85%）。
pub fn rate(slow: bool) -> f64 {
    if slow { 0.85 } else { 1.0 }
}

// ── Windows：真正发声 ──

#[cfg(windows)]
mod imp {
    use super::VoiceInfo;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::Mutex;
    use windows::core::{Interface, HSTRING};
    use windows::Media::Core::MediaSource;
    use windows::Media::Playback::MediaPlayer;
    use windows::Media::SpeechSynthesis::{SpeechSynthesizer, VoiceInformation};
    use windows::Storage::Streams::{DataWriter, IRandomAccessStream, InMemoryRandomAccessStream};

    /// 每次朗读加一；合成完发现已经不是最新的一次（用户又按了别的或关了弹窗），就不播放。
    static GENERATION: AtomicU64 = AtomicU64::new(0);
    static PLAYER: Mutex<Option<MediaPlayer>> = Mutex::new(None);

    fn all_voices() -> windows::core::Result<Vec<(VoiceInfo, VoiceInformation)>> {
        let mut out = vec![];
        for v in SpeechSynthesizer::AllVoices()? {
            out.push((VoiceInfo { id: v.Id()?.to_string(), language: v.Language()?.to_string() }, v));
        }
        Ok(out)
    }

    pub fn voices() -> Vec<VoiceInfo> {
        all_voices().map(|v| v.into_iter().map(|(i, _)| i).collect()).unwrap_or_default()
    }

    /// 开始新的一次朗读：停掉正在读的，返回这次的编号。
    pub fn begin() -> u64 {
        let g = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
        stop_player();
        g
    }

    /// 这次朗读是否还是最新的（用户没有又按了别的、也没有关掉）。
    pub fn is_current(generation: u64) -> bool {
        GENERATION.load(Ordering::SeqCst) == generation
    }

    pub fn speak(text: String, language: String, rate: f64) -> Result<(), String> {
        speak_system(begin(), text, language, rate);
        Ok(())
    }

    fn play(generation: u64, stream: &IRandomAccessStream, content_type: &HSTRING) -> windows::core::Result<()> {
        if !is_current(generation) {
            return Ok(());
        }
        let source = MediaSource::CreateFromStream(stream, content_type)?;
        let mut guard = PLAYER.lock().unwrap();
        if guard.is_none() {
            *guard = Some(MediaPlayer::new()?);
        }
        let player = guard.as_ref().unwrap();
        player.SetSource(&source)?;
        player.Play()
    }

    /// 用系统语音读（合成要几百毫秒，放到后台线程，不卡界面）。
    pub fn speak_system(generation: u64, text: String, language: String, rate: f64) {
        std::thread::spawn(move || {
            let run = || -> windows::core::Result<()> {
                let synth = SpeechSynthesizer::new()?;
                let voices = all_voices()?;
                let infos: Vec<VoiceInfo> = voices.iter().map(|(i, _)| i.clone()).collect();
                let default_id = SpeechSynthesizer::DefaultVoice().and_then(|v| v.Id()).ok().map(|s| s.to_string());
                if let Some(chosen) = super::pick_voice(&infos, &language, default_id.as_deref()) {
                    if let Some((_, v)) = voices.iter().find(|(i, _)| i.id == chosen.id) {
                        synth.SetVoice(v)?;
                    }
                }
                synth.Options()?.SetSpeakingRate(rate)?;
                let stream = synth.SynthesizeTextToStreamAsync(&HSTRING::from(text.as_str()))?.get()?;
                play(generation, &stream.cast::<IRandomAccessStream>()?, &stream.ContentType()?)
            };
            if let Err(e) = run() {
                eprintln!("朗读失败：{e}");
            }
        });
    }

    /// 播放模型合成好的 mp3。
    pub fn play_audio(generation: u64, bytes: Vec<u8>) -> Result<(), String> {
        let run = || -> windows::core::Result<()> {
            let stream = InMemoryRandomAccessStream::new()?;
            let writer = DataWriter::CreateDataWriter(&stream)?;
            writer.WriteBytes(&bytes)?;
            writer.StoreAsync()?.get()?;
            writer.DetachStream()?;
            stream.Seek(0)?;
            play(generation, &stream.cast::<IRandomAccessStream>()?, &HSTRING::from("audio/mpeg"))
        };
        run().map_err(|e| format!("播放失败：{e}"))
    }

    fn stop_player() {
        if let Some(p) = PLAYER.lock().unwrap().as_ref() {
            let _ = p.Pause();
        }
    }

    pub fn stop() {
        begin();
    }

    /// 打开系统的"语音"设置页，用户可以在那里添加语音（比如英式英语）。
    pub fn open_settings() -> Result<(), String> {
        std::process::Command::new("explorer").arg("ms-settings:speech").spawn().map(|_| ()).map_err(|e| e.to_string())
    }
}

#[cfg(not(windows))]
mod imp {
    use super::VoiceInfo;

    pub fn voices() -> Vec<VoiceInfo> {
        vec![]
    }
    pub fn speak(_text: String, _language: String, _rate: f64) -> Result<(), String> {
        Err("朗读只在 Windows 版里提供".into())
    }
    pub fn begin() -> u64 {
        0
    }
    pub fn is_current(_generation: u64) -> bool {
        false
    }
    pub fn speak_system(_generation: u64, _text: String, _language: String, _rate: f64) {}
    pub fn play_audio(_generation: u64, _bytes: Vec<u8>) -> Result<(), String> {
        Err("朗读只在 Windows 版里提供".into())
    }
    pub fn stop() {}
    pub fn open_settings() -> Result<(), String> {
        Err("只在 Windows 上可用".into())
    }
}

pub use imp::{begin, is_current, open_settings, play_audio, speak, speak_system, stop, voices};

#[cfg(test)]
mod tests {
    use super::*;

    fn v(id: &str, lang: &str) -> VoiceInfo {
        VoiceInfo { id: id.into(), language: lang.into() }
    }

    #[test]
    fn languages() {
        assert_eq!(voice_language("zh-Hans"), "zh-CN");
        assert_eq!(voice_language("ja"), "ja-JP");
        assert_eq!(voice_language("xx"), "xx");
        assert_eq!(resolve_language("en", None, "en-GB"), "en-GB");
        assert_eq!(resolve_language("en", Some("en-US"), "en-GB"), "en-US");
        assert_eq!(resolve_language("en", Some("bogus"), "en-GB"), "en-US");
        assert_eq!(resolve_language("zh-Hans", Some("en-GB"), "en-GB"), "zh-CN");
    }

    #[test]
    fn words() {
        for w in ["hello", "state-of-the-art", "don't", "e.g.", "API", "翻译", "東京", "사랑"] {
            assert!(is_word(w), "{w}");
        }
        for s in ["hello world", "Hello, world", "", "  ", "这是一个很长的句子啊", "a/b", "x".repeat(33).as_str()] {
            assert!(!is_word(s), "{s}");
        }
    }

    #[test]
    fn picks_voice() {
        let voices = [v("zira", "en-US"), v("david", "en-US"), v("hazel", "en-GB"), v("huihui", "zh-CN")];
        assert_eq!(pick_voice(&voices, "en-US", None).unwrap().id, "zira");
        assert_eq!(pick_voice(&voices, "en-US", Some("david")).unwrap().id, "david");
        // 默认语音不是这个地区的，不用它
        assert_eq!(pick_voice(&voices, "en-GB", Some("david")).unwrap().id, "hazel");
        // 没有台湾语音时用同一种语言的
        assert_eq!(pick_voice(&voices, "zh-TW", None).unwrap().id, "huihui");
        assert!(pick_voice(&voices, "ja-JP", None).is_none());
        assert_eq!(pick_voice(&voices, "EN-us", None).unwrap().id, "zira");
    }

    #[test]
    fn source() {
        let only_us = [v("zira", "en-US")];
        let info = source_info("hello", &only_us);
        assert_eq!((info.language.as_str(), info.is_word), ("en", true));
        assert_eq!(info.accents, vec!["en-US"]);
        assert!(source_info("hello world", &only_us).accents.is_empty());
        let zh = source_info("翻译", &only_us);
        assert_eq!((zh.language.as_str(), zh.is_word, zh.accents.len()), ("zh-Hans", true, 0));
    }
}
