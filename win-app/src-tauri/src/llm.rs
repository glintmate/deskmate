//! OpenAI 兼容接口：请求体、SSE 解析、错误提示、流式请求。对应 Mac 版 SoketCore/LLMTranslate.swift。
//!
//! 安全边界（模型只能说话，不能动电脑）：
//! - 请求体只有 model / stream / messages（外加可选的思考开关），从不带 tools / functions
//! - 消息角色只允许 system / user / assistant
//! - API Key 只在这里（Rust 侧）使用，网页界面拿不到

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Msg {
    pub role: String,
    pub content: String,
}

impl Msg {
    pub fn new(role: &str, content: impl Into<String>) -> Self {
        Self { role: role.into(), content: content.into() }
    }
}

/// 允许出现在请求里的消息角色。没有 tool / function：模型不能调用任何工具。
pub const ALLOWED_ROLES: [&str; 3] = ["system", "user", "assistant"];

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum Thinking {
    #[default]
    Auto,
    On,
    Off,
}

/// 明文 http 只允许发往本机或局域网（本机 Ollama / LM Studio、家里的推理服务器）。
/// 发往公网必须 https：否则 API Key 和用户选中的文字会在网上明文传输。
pub fn http_allowed(host: &str) -> bool {
    let h = host.trim_start_matches('[').trim_end_matches(']').to_ascii_lowercase();
    if h == "localhost" || h.ends_with(".localhost") || h.ends_with(".local") {
        return true;
    }
    match h.parse::<std::net::IpAddr>() {
        Ok(std::net::IpAddr::V4(ip)) => ip.is_loopback() || ip.is_private() || ip.is_link_local(),
        Ok(std::net::IpAddr::V6(ip)) => {
            ip.is_loopback() || (ip.segments()[0] & 0xfe00) == 0xfc00 || (ip.segments()[0] & 0xffc0) == 0xfe80
        }
        Err(_) => false,
    }
}

/// 地址的来源（scheme://host:port），API Key 绑定在它上面。
pub fn origin(base_url: &str) -> Option<String> {
    let url = reqwest::Url::parse(&endpoint(base_url)?).ok()?;
    Some(url.origin().ascii_serialization())
}

/// 用户填的地址 → chat/completions 完整地址。接受 `https://host/v1`、末尾带 `/`、或已经是完整地址。
pub fn endpoint(base_url: &str) -> Option<String> {
    let mut s = base_url.trim().to_string();
    if s.is_empty() {
        return None;
    }
    if !s.contains("://") {
        s = format!("https://{s}");
    }
    while s.ends_with('/') {
        s.pop();
    }
    if !s.ends_with("/chat/completions") {
        s.push_str("/chat/completions");
    }
    let url = reqwest::Url::parse(&s).ok()?;
    let host = url.host_str()?;
    if !url.username().is_empty() || url.password().is_some() {
        return None; // 地址里夹带账号密码：不接受
    }
    match url.scheme() {
        "https" => {}
        "http" if http_allowed(host) => {}
        _ => return None,
    }
    Some(s)
}

/// 模型列表地址：`{base}/models`。
pub fn models_endpoint(base_url: &str) -> Option<String> {
    let chat = endpoint(base_url)?;
    Some(format!("{}/models", chat.trim_end_matches("/chat/completions")))
}

/// 朗读地址：`{base}/audio/speech`（OpenAI 兼容的文字转语音接口）。
pub fn speech_endpoint(base_url: &str) -> Option<String> {
    let chat = endpoint(base_url)?;
    Some(format!("{}/audio/speech", chat.trim_end_matches("/chat/completions")))
}

/// 朗读请求体：只有模型、声音、要读的文字、格式（读单词时加语速）。
pub fn speech_body(model: &str, voice: &str, input: &str, speed: f64) -> Value {
    let mut body = json!({ "model": model, "voice": voice, "input": input, "response_format": "mp3" });
    if (speed - 1.0).abs() > f64::EPSILON {
        body["speed"] = json!(speed);
    }
    body
}

/// 用大模型服务的朗读接口把文字合成成 mp3。
pub async fn speech(base_url: &str, api_key: Option<&str>, model: &str, voice: &str, input: &str, speed: f64) -> Result<Vec<u8>, String> {
    let url = speech_endpoint(base_url).ok_or("接口地址不正确")?;
    let mut req = client().post(url).json(&speech_body(model, voice, input, speed));
    if let Some(key) = api_key.filter(|k| !k.is_empty()) {
        req = req.bearer_auth(key);
    }
    let resp = req.send().await.map_err(|e| format!("网络错误：{e}"))?;
    let status = resp.status().as_u16();
    if let Some(m) = redirect_error(status) {
        return Err(m);
    }
    if status >= 400 {
        let body = read_capped(resp, 64 * 1024).await;
        return Err(describe_status(status, error_detail(&body).as_deref()));
    }
    let is_audio = resp.headers().get("content-type").and_then(|v| v.to_str().ok()).is_some_and(|t| t.starts_with("audio/") || t.starts_with("application/octet-stream"));
    if !is_audio {
        return Err("服务没有返回音频：这个模型可能不支持朗读".into());
    }
    let mut out = Vec::new();
    let mut s = resp.bytes_stream();
    while let Some(chunk) = s.next().await {
        out.extend_from_slice(&chunk.map_err(|e| format!("网络错误：{e}"))?);
        if out.len() > MAX_AUDIO_BYTES {
            return Err("音频太大，已停止接收".into());
        }
    }
    if out.is_empty() {
        return Err("服务返回了空的音频".into());
    }
    Ok(out)
}

const MAX_AUDIO_BYTES: usize = 16 * 1024 * 1024;

/// 解析模型列表：`{"data":[{"id":...}]}`，也兼容 `{"models":[{"name"|"id":...}]}`。去重排序。
pub fn parse_models(body: &Value) -> Vec<String> {
    let items = body.get("data").or_else(|| body.get("models")).and_then(Value::as_array);
    let mut ids: Vec<String> = items
        .map(|a| {
            a.iter()
                .filter_map(|m| m.get("id").or_else(|| m.get("name")).and_then(Value::as_str))
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_default();
    ids.sort_by_key(|s| s.to_lowercase());
    ids.dedup();
    ids
}

/// 流式请求体：只有 model、stream、messages，外加可选的思考开关，从不带 tools / functions。
pub fn request_body(model: &str, messages: &[Msg], thinking: Thinking) -> Value {
    let safe: Vec<Value> = messages
        .iter()
        .filter(|m| ALLOWED_ROLES.contains(&m.role.as_str()))
        .map(|m| json!({ "role": m.role, "content": m.content }))
        .collect();
    let mut body = json!({ "model": model, "stream": true, "messages": safe });
    if thinking != Thinking::Auto {
        let on = thinking == Thinking::On;
        body["thinking"] = json!({ "type": if on { "enabled" } else { "disabled" } });
        body["enable_thinking"] = json!(on);
    }
    body
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "kind", content = "value", rename_all = "lowercase")]
pub enum StreamEvent {
    Text(String),
    /// 推理模型的思考内容，只用来显示，不会再发回给模型。
    Reasoning(String),
    Finish(String),
    Done,
    Error(String),
}

/// 解析一行 SSE（`data: {...}` / `data: [DONE]`）。
pub fn parse_sse_line(line: &str) -> Option<StreamEvent> {
    let payload = line.strip_prefix("data:")?.trim();
    if payload == "[DONE]" {
        return Some(StreamEvent::Done);
    }
    let obj: Value = serde_json::from_str(payload).ok()?;
    if let Some(err) = obj.get("error") {
        let msg = err.get("message").and_then(Value::as_str).unwrap_or("未知错误");
        return Some(StreamEvent::Error(msg.to_string()));
    }
    let choice = obj.get("choices")?.as_array()?.first()?;
    if let Some(delta) = choice.get("delta") {
        if let Some(t) = delta.get("content").and_then(Value::as_str).filter(|t| !t.is_empty()) {
            return Some(StreamEvent::Text(t.to_string()));
        }
        for key in ["reasoning_content", "reasoning"] {
            if let Some(t) = delta.get(key).and_then(Value::as_str).filter(|t| !t.is_empty()) {
                return Some(StreamEvent::Reasoning(t.to_string()));
            }
        }
    }
    choice.get("finish_reason").and_then(Value::as_str).map(|r| StreamEvent::Finish(r.to_string()))
}

/// 从错误响应体里取出说明。
pub fn error_detail(body: &str) -> Option<String> {
    match serde_json::from_str::<Value>(body) {
        Ok(obj) => obj
            .pointer("/error/message")
            .or_else(|| obj.get("error"))
            .or_else(|| obj.get("message"))
            .and_then(Value::as_str)
            .map(str::to_string),
        Err(_) => {
            let t: String = body.chars().take(300).collect::<String>().trim().to_string();
            (!t.is_empty()).then_some(t)
        }
    }
}

pub fn describe_status(status: u16, detail: Option<&str>) -> String {
    let base = match status {
        401 => "API Key 无效或缺失".to_string(),
        402 => "账户余额不足或付款有问题".to_string(),
        403 => "没有权限使用这个模型".to_string(),
        404 => "接口地址或模型名不对".to_string(),
        413 => "文字太长，超出请求大小限制".to_string(),
        429 => "请求太频繁或已达到用量上限".to_string(),
        500..=599 => format!("服务出错（{status}）"),
        _ => format!("请求失败（{status}）"),
    };
    match detail.filter(|d| !d.is_empty()) {
        Some(d) => format!("{base}：{}", d.chars().take(200).collect::<String>()),
        None => base,
    }
}

#[derive(Debug)]
pub enum LlmError {
    /// 400 / 422：可能是服务不认识思考开关，去掉重试一次。
    BadRequest(String),
    Other(String),
}

impl std::fmt::Display for LlmError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            LlmError::BadRequest(m) | LlmError::Other(m) => f.write_str(m),
        }
    }
}

/// 一次回答（正文 + 思考）最多收多少字节：防止异常服务无限输出把内存撑满。
pub const MAX_REPLY_BYTES: usize = 4 * 1024 * 1024;
/// 错误说明、模型列表最多读多少字节。
const MAX_BODY_BYTES: usize = 4 * 1024 * 1024;

/// 全程共用一个客户端：连接池里的连接可以复用，第二次起不用再握手（经代理时一次握手就要几百毫秒）。
fn client() -> reqwest::Client {
    static CLIENT: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
    CLIENT.get_or_init(build_client).clone()
}

/// 预热：用户刚连按 Ctrl、页面还在取词时，先和接口建好连接，真正的请求发出时直接复用。
/// 只发一个不带任何内容的 HEAD 请求，不带密钥，结果不管。
pub async fn warm(base_url: &str) {
    let Some(origin) = origin(base_url) else { return };
    let _ = client().head(origin).timeout(std::time::Duration::from_secs(5)).send().await;
}

fn build_client() -> reqwest::Client {
    reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(15))
        // 两次收到数据之间最多等 2 分钟（本机模型首字可能较慢）
        .read_timeout(std::time::Duration::from_secs(120))
        // 只跟随同一来源内的跳转：跳到别的主机时，307/308 会把请求体（用户选中的文字）原样再发一遍
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            let same = attempt.previous().first().is_some_and(|first| first.origin() == attempt.url().origin());
            if same && attempt.previous().len() < 3 { attempt.follow() } else { attempt.stop() }
        }))
        .build()
        .expect("http client")
}

/// 读响应体，最多 `limit` 字节（多出的丢弃）。
async fn read_capped(resp: reqwest::Response, limit: usize) -> String {
    let mut out = Vec::new();
    let mut s = resp.bytes_stream();
    while let Some(Ok(chunk)) = s.next().await {
        let room = limit.saturating_sub(out.len());
        out.extend_from_slice(&chunk[..chunk.len().min(room)]);
        if out.len() >= limit {
            break;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// 跳转被拦下时（3xx）给出明确说明。
fn redirect_error(status: u16) -> Option<String> {
    (300..400).contains(&status).then(|| format!("接口返回了跳转（{status}），为安全起见不跟随到其它地址；请填写最终地址"))
}

/// 发一次流式请求，每收到一段就回调。返回完整的 (回答, 思考)。
pub async fn stream(
    base_url: &str,
    api_key: Option<&str>,
    model: &str,
    messages: &[Msg],
    thinking: Thinking,
    mut on_event: impl FnMut(&StreamEvent),
) -> Result<(String, String), LlmError> {
    let url = endpoint(base_url).ok_or_else(|| LlmError::Other("接口地址不正确".into()))?;
    let mut req = client().post(url).json(&request_body(model, messages, thinking));
    if let Some(key) = api_key.filter(|k| !k.is_empty()) {
        req = req.bearer_auth(key);
    }
    let resp = req.send().await.map_err(|e| LlmError::Other(format!("网络错误：{e}")))?;
    let status = resp.status().as_u16();
    if let Some(m) = redirect_error(status) {
        return Err(LlmError::Other(m));
    }
    if status >= 400 {
        let body = read_capped(resp, 64 * 1024).await;
        let msg = describe_status(status, error_detail(&body).as_deref());
        return Err(if status == 400 || status == 422 { LlmError::BadRequest(msg) } else { LlmError::Other(msg) });
    }
    let mut answer = String::new();
    let mut reasoning = String::new();
    // 按字节缓冲、整行再解码：一个汉字（3 字节）可能被拆在两个网络分片里，逐片解码会变成乱码
    let mut buffer: Vec<u8> = Vec::new();
    let mut received = 0usize;
    let mut bytes = resp.bytes_stream();
    while let Some(chunk) = bytes.next().await {
        let chunk = chunk.map_err(|e| LlmError::Other(format!("网络错误：{e}")))?;
        received += chunk.len();
        if received > MAX_REPLY_BYTES {
            return Err(LlmError::Other("回答太长，已停止接收".into()));
        }
        buffer.extend_from_slice(&chunk);
        while let Some(pos) = buffer.iter().position(|&b| b == b'\n') {
            let raw: Vec<u8> = buffer.drain(..=pos).collect();
            let line = String::from_utf8_lossy(&raw);
            let Some(ev) = parse_sse_line(line.trim_end()) else { continue };
            match &ev {
                StreamEvent::Text(t) => answer.push_str(t),
                StreamEvent::Reasoning(t) => reasoning.push_str(t),
                StreamEvent::Error(m) => return Err(LlmError::Other(m.clone())),
                StreamEvent::Done => return Ok((answer, reasoning)),
                StreamEvent::Finish(_) => {}
            }
            on_event(&ev);
        }
    }
    Ok((answer, reasoning))
}

/// 拉模型列表。
pub async fn models(base_url: &str, api_key: Option<&str>) -> Result<Vec<String>, String> {
    let url = models_endpoint(base_url).ok_or("接口地址不正确")?;
    let mut req = client().get(url);
    if let Some(key) = api_key.filter(|k| !k.is_empty()) {
        req = req.bearer_auth(key);
    }
    let resp = req.send().await.map_err(|e| format!("网络错误：{e}"))?;
    let status = resp.status().as_u16();
    if let Some(m) = redirect_error(status) {
        return Err(m);
    }
    let body = read_capped(resp, MAX_BODY_BYTES).await;
    if status >= 400 {
        return Err(describe_status(status, error_detail(&body).as_deref()));
    }
    let v: Value = serde_json::from_str(&body).map_err(|_| "返回的不是模型列表".to_string())?;
    Ok(parse_models(&v))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn speech_request() {
        assert_eq!(speech_endpoint("https://api.example.com/v1").as_deref(), Some("https://api.example.com/v1/audio/speech"));
        assert_eq!(speech_endpoint("http://evil.example.com/v1"), None);
        let b = speech_body("tts-1", "alloy", "kernel", 1.0);
        assert!(b.get("speed").is_none());
        assert!(b.get("tools").is_none());
        assert_eq!(speech_body("tts-1", "alloy", "kernel", 0.85)["speed"], 0.85);
    }

    #[test]
    fn endpoints() {
        assert_eq!(endpoint("https://api.x.com/v1/").as_deref(), Some("https://api.x.com/v1/chat/completions"));
        assert_eq!(endpoint("api.x.com/v1").as_deref(), Some("https://api.x.com/v1/chat/completions"));
        assert_eq!(endpoint("http://localhost:11434/v1").as_deref(), Some("http://localhost:11434/v1/chat/completions"));
        assert_eq!(endpoint("ftp://x"), None);
        assert_eq!(endpoint("  "), None);
        assert_eq!(models_endpoint("https://a.b/v1").as_deref(), Some("https://a.b/v1/models"));
    }

    #[test]
    fn plain_http_only_to_local_hosts() {
        for ok in ["http://localhost:1234/v1", "http://127.0.0.1:11434/v1", "http://192.168.1.20:8000/v1",
                   "http://10.0.0.5/v1", "http://[::1]:8080/v1", "http://gpu-box.local:8000/v1"] {
            assert!(endpoint(ok).is_some(), "{ok}");
        }
        for bad in ["http://api.openai.com/v1", "http://8.8.8.8/v1", "http://evil.example/v1",
                    "https://user:pw@api.x.com/v1", "javascript:alert(1)", "file:///etc/passwd"] {
            assert!(endpoint(bad).is_none(), "{bad}");
        }
    }

    #[test]
    fn key_origin() {
        assert_eq!(origin("api.deepseek.com/v1").as_deref(), Some("https://api.deepseek.com"));
        assert_eq!(origin("https://api.deepseek.com/v1/chat/completions").as_deref(), Some("https://api.deepseek.com"));
        assert_eq!(origin("http://localhost:11434/v1").as_deref(), Some("http://localhost:11434"));
        assert_ne!(origin("https://api.deepseek.com/v1"), origin("https://api.deepseek.com.evil.io/v1"));
    }

    #[test]
    fn body_has_no_tools_and_filters_roles() {
        let msgs = vec![Msg::new("system", "s"), Msg::new("tool", "t"), Msg::new("user", "u")];
        let body = request_body("m", &msgs, Thinking::Auto);
        let text = body.to_string();
        assert!(!text.contains("tools") && !text.contains("\"tool\""));
        assert_eq!(body["messages"].as_array().unwrap().len(), 2);
        assert!(body.get("thinking").is_none());
        let on = request_body("m", &msgs, Thinking::Off);
        assert_eq!(on["thinking"]["type"], "disabled");
        assert_eq!(on["enable_thinking"], false);
    }

    #[test]
    fn sse() {
        assert_eq!(parse_sse_line("data: [DONE]"), Some(StreamEvent::Done));
        assert_eq!(
            parse_sse_line(r#"data: {"choices":[{"delta":{"content":"你好"}}]}"#),
            Some(StreamEvent::Text("你好".into()))
        );
        assert_eq!(
            parse_sse_line(r#"data: {"choices":[{"delta":{"reasoning_content":"想"}}]}"#),
            Some(StreamEvent::Reasoning("想".into()))
        );
        assert_eq!(
            parse_sse_line(r#"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#),
            Some(StreamEvent::Finish("stop".into()))
        );
        assert_eq!(parse_sse_line(r#"data: {"error":{"message":"bad"}}"#), Some(StreamEvent::Error("bad".into())));
        assert_eq!(parse_sse_line(": keep-alive"), None);
    }

    #[test]
    fn errors_and_models() {
        assert_eq!(error_detail(r#"{"error":{"message":"no key"}}"#).as_deref(), Some("no key"));
        assert_eq!(describe_status(401, Some("no key")), "API Key 无效或缺失：no key");
        let v: Value = serde_json::from_str(r#"{"data":[{"id":"b"},{"id":"a"},{"id":"a"}]}"#).unwrap();
        assert_eq!(parse_models(&v), vec!["a", "b"]);
    }
}
