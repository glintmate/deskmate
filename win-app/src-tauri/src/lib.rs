//! 我的工具（Windows 版）：托盘程序。截图标注、剪贴板历史、划词翻译与追问。
//!
//! 网页界面（src/）只负责显示；API Key、网络请求、文件读写、模拟按键都在这里（Rust 侧）。
//! 模型只能写文字：请求里没有任何工具，回答只当文字显示。

mod chat;
mod diag;
mod clipboard;
mod history;
mod llm;
mod lookup;
mod pointer;
mod platform;
mod settings;
mod speech;
mod tap;

use chat::{ChatCompaction, ChatMessage, ChatSession, Level};
use clipboard::{ClipItem, ClipboardStore};
use history::HistoryStore;
use llm::{LlmError, Msg, StreamEvent, Thinking};
use serde::{Deserialize, Serialize};
use settings::Settings;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tauri::ipc::{Channel, Request, Response};
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::TrayIconBuilder;
use tauri::{AppHandle, Emitter, Manager, PhysicalPosition, RunEvent, State, WebviewUrl, WebviewWindowBuilder, WindowEvent};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, Shortcut, ShortcutState};
use uuid::Uuid;

pub struct AppState {
    settings_path: PathBuf,
    settings: Mutex<Settings>,
    history: Mutex<HistoryStore>,
    clipboard: Mutex<ClipboardStore>,
    tasks: Mutex<HashMap<String, tokio::task::AbortHandle>>,
    capture: Mutex<Option<platform::Shot>>,
    /// 翻译弹窗当前显示的原文：对同一段文字再触发一次翻译 = 关闭弹窗。
    popup_text: Mutex<Option<String>>,
    /// 等弹窗来取的内容。弹窗页面可能还没加载完（刚启动），所以不靠事件把内容推过去，
    /// 而是放在这里，由页面在收到通知或加载完时自己来取，一份内容只取一次。
    popup_pending: Mutex<Option<PopupOpen>>,
    /// 本 App 自己写剪贴板后的一小段时间里不记录（避免把自己的操作记进历史）。
    clipboard_quiet_until: Mutex<Instant>,
    shortcuts: Mutex<HashMap<u32, Action>>,
}

#[derive(Clone, Copy, Debug)]
enum Action {
    Translate,
    Capture,
    Clipboard,
    History,
}

impl AppState {
    fn settings(&self) -> Settings {
        self.settings.lock().unwrap().clone()
    }

    fn quiet_clipboard(&self) {
        *self.clipboard_quiet_until.lock().unwrap() = Instant::now() + Duration::from_millis(1500);
    }
}

// MARK: - 窗口

/// 打开（或调出已有的）某个窗口：没有就先建，然后显示、切到前台、拿到键盘。
fn show_window(app: &AppHandle, label: &str) -> tauri::Result<tauri::WebviewWindow> {
    let w = match app.get_webview_window(label) {
        Some(w) => w,
        None => build_window(app, label)?,
    };
    let _ = w.unminimize();
    w.show()?;
    // 先自己切到前台：tao 的 set_focus 被拒时会模拟按 Alt，那个 Alt 会落进用户正在用的程序
    #[cfg(windows)]
    if let Ok(h) = w.hwnd() {
        if !platform::bring_to_front(h.0 as *mut std::ffi::c_void) {
            diag::log(&format!("{label}: could not take foreground"));
        }
    }
    w.set_focus()?;
    Ok(w)
}

/// 建一个窗口（先不显示）。
fn build_window(app: &AppHandle, label: &str) -> tauri::Result<tauri::WebviewWindow> {
    let (file, title, w, h) = match label {
        "history" => ("history.html", "追问历史", 900.0, 600.0),
        "settings" => ("settings.html", "设置", 620.0, 640.0),
        "clipboard" => ("clipboard.html", "剪贴板历史", 460.0, 560.0),
        _ => ("popup.html", "翻译", 440.0, 260.0),
    };
    let mut b = WebviewWindowBuilder::new(app, label, WebviewUrl::App(file.into()))
        .title(title)
        .inner_size(w, h)
        .min_inner_size(320.0, 200.0)
        .visible(false)
        // 藏着建好时不要抢焦点：不然启动后前台是一个看不见的窗口，用户打的字、连按 Ctrl 都落空
        .focused(false);
    match label {
        "popup" => {
            b = b.decorations(false).always_on_top(true).skip_taskbar(true).resizable(false).shadow(true);
        }
        "clipboard" => {
            b = b.always_on_top(true).skip_taskbar(true).center();
        }
        _ => {
            b = b.center();
        }
    }
    let window = b.build()?;
    // 弹窗和剪贴板面板关掉时只是隐藏，下次打开更快；其它窗口直接关闭释放内存
    if label == "popup" || label == "clipboard" {
        let wc = window.clone();
        let name = label.to_string();
        window.on_window_event(move |e| match e {
            WindowEvent::CloseRequested { api, .. } => {
                api.prevent_close();
                let _ = wc.hide();
            }
            // 诊断：弹窗什么时候拿到 / 失去焦点（失去焦点会自动收起）
            WindowEvent::Focused(true) => diag::log(&format!("{name}: focus in")),
            WindowEvent::Focused(false) => diag::log(&format!("{name}: focus out (now {})", platform::foreground_class())),
            _ => {}
        });
    }
    Ok(window)
}

/// 翻译弹窗要显示的内容。
#[derive(Serialize, Clone, Default)]
#[serde(rename_all = "camelCase")]
struct PopupOpen {
    /// 要翻译的文字；None = 没取到。
    text: Option<String>,
    /// 鼠标取词时的 词 / 句 / 行 / 段（第一个就是 text），弹窗里按 Tab 切换。
    spans: Vec<lookup::Span>,
    /// 没取到文字的原因："noText" / "noOcr"（界面里换成提示语）。
    hint: Option<&'static str>,
    /// 周围的上下文（所在段落连同前后各一段）：翻译词时让模型按这一段的意思解释，追问时一起发过去。
    passage: Option<String>,
    /// 来自选中的文字（第一个范围在界面上叫"选中"而不是"词"）。
    selected: bool,
}

impl PopupOpen {
    fn text(text: String) -> Self {
        Self { text: Some(text), selected: true, ..Default::default() }
    }
}

/// 在光标附近显示翻译弹窗，并把要翻译的文字交给它。
fn show_popup(app: &AppHandle, open: PopupOpen) {
    *app.state::<AppState>().popup_text.lock().unwrap() = open.text.clone();
    *app.state::<AppState>().popup_pending.lock().unwrap() = Some(open);
    let (cx, cy) = platform::cursor_position();
    let app2 = app.clone();
    let _ = app.run_on_main_thread(move || {
        let Ok(w) = show_window(&app2, "popup") else { return };
        // 放在光标右下方；靠近屏幕右边 / 下边时改到左边 / 上边，保证整个弹窗在这块屏幕里
        let (mut x, mut y) = (cx + 12, cy + 18);
        if let (Ok(Some(m)), Ok(size)) = (w.monitor_from_point(cx as f64, cy as f64), w.outer_size()) {
            let (mx, my) = (m.position().x, m.position().y);
            let (mw, mh) = (m.size().width as i32, m.size().height as i32);
            let (ww, wh) = (size.width as i32, size.height as i32);
            if x + ww > mx + mw {
                x = (cx - 12 - ww).max(mx);
            }
            if y + wh > my + mh {
                y = (cy - 18 - wh).max(my);
            }
        }
        let _ = w.set_position(PhysicalPosition::new(x, y));
        let _ = w.emit("popup://open", ());
    });
}

/// 触发翻译（连按两次 Ctrl 或快捷键）：
/// 1. 有选中的文字就翻译它——先问辅助功能接口，几十毫秒；程序不支持时才发 Ctrl+C（命令行窗口里不发，那里是"中断"）；
/// 2. 没有选中：取鼠标下的词（连同所在的句、行、段，弹窗里 Tab 切换）；
/// 3. 都没有：弹窗里说明怎么做，不弹一个空输入框让人去点。
/// 弹窗开着、对同一段文字再触发一次 = 关闭。
fn start_translate(app: &AppHandle) {
    let base_url = app.state::<AppState>().settings().llm_base_url;
    if !base_url.is_empty() {
        tauri::async_runtime::spawn(async move { llm::warm(&base_url).await });
    }
    let app = app.clone();
    std::thread::spawn(move || {
        let state = app.state::<AppState>();
        let popup = app.get_webview_window("popup");
        let was_open = popup.as_ref().is_some_and(|w| w.is_visible().unwrap_or(false));
        if let (true, Some(w)) = (was_open, &popup) {
            // 先藏起来：取词时不能取到弹窗自己，焦点也要回到原来的程序
            let _ = w.hide();
            std::thread::sleep(Duration::from_millis(80));
        }
        let open = grab_for_translate(&state);
        if was_open && open.text.is_some() && *state.popup_text.lock().unwrap() == open.text {
            if let Some(w) = &popup {
                let _ = w.emit("popup://close", ());
            }
            *state.popup_text.lock().unwrap() = None;
            return;
        }
        show_popup(&app, open);
    });
}

fn grab_for_translate(state: &AppState) -> PopupOpen {
    use pointer::Selection;
    let started = Instant::now();
    let probe = pointer::selection();
    let probe_name = match &probe {
        Selection::Text { .. } => "text",
        Selection::Empty => "empty",
        Selection::Unknown => "unknown",
    };
    let terminal = matches!(probe, Selection::Unknown) && pointer::foreground_is_terminal();
    let ms = |t: Instant| t.elapsed().as_millis();
    let passage_len = |p: &Option<String>| p.as_ref().map_or(0, |p| p.chars().count());
    // 辅助功能接口给出的选中：带着所在段落（Tab 扩大范围、上下文）
    if let Selection::Text { text, spans, passage } = &probe {
        if !text.trim().is_empty() {
            let scopes: Vec<String> = spans.iter().map(|s| format!("{:?}:{}", s.scope, s.text.chars().count())).collect();
            diag::log(&format!("translate: selection via uia [{}] passage {}, {} ms", scopes.join(" "), passage_len(passage), ms(started)));
            let spans = if spans.len() > 1 { spans.clone() } else { vec![] };
            return PopupOpen { text: Some(text.clone()), spans, passage: passage.clone(), hint: None, selected: true };
        }
    }
    let selected = match probe {
        Selection::Text { .. } | Selection::Empty => None,
        Selection::Unknown if terminal => None,
        Selection::Unknown => platform::grab_selection(|| state.quiet_clipboard()),
    };
    if let Some(t) = selected.filter(|t| !t.trim().is_empty()) {
        diag::log(&format!("translate: selection via {probe_name}, {} chars, {} ms", t.chars().count(), ms(started)));
        return PopupOpen::text(t);
    }
    let (x, y) = platform::cursor_position();
    let pointed = Instant::now();
    match pointer::spans_at(x, y) {
        Some(pointer::Pointed { spans, passage, source }) if !spans.is_empty() => {
            let scopes: Vec<String> = spans.iter().map(|s| format!("{:?}:{}", s.scope, s.text.chars().count())).collect();
            diag::log(&format!(
                "translate: no selection ({probe_name}{}), pointer via {source} [{}] passage {}, {} ms (pointer {} ms)",
                if terminal { ", terminal" } else { "" },
                scopes.join(" "),
                passage_len(&passage),
                ms(started),
                ms(pointed)
            ));
            PopupOpen { text: Some(spans[0].text.clone()), spans, passage, hint: None, selected: false }
        }
        _ => {
            let hint = if pointer::ocr_available() { "noText" } else { "noOcr" };
            diag::log(&format!("translate: nothing ({probe_name}), hint {hint}, {} ms", ms(started)));
            PopupOpen { hint: Some(hint), ..Default::default() }
        }
    }
}

fn start_capture(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || {
        // 等快捷键松开、托盘菜单收起，免得拍进截图里
        std::thread::sleep(Duration::from_millis(150));
        let shot = match platform::capture_monitor_at_cursor() {
            Ok(s) => s,
            Err(e) => {
                eprintln!("{e}");
                return;
            }
        };
        let (x, y, w, h) = (shot.x, shot.y, shot.width, shot.height);
        *app.state::<AppState>().capture.lock().unwrap() = Some(shot);
        let app2 = app.clone();
        let _ = app.run_on_main_thread(move || {
            // 遮罩窗口启动时就建好、一直藏着（见 build_capture_window）；这里只摆到截下的那块显示器上，
            // 让它画上截图再显示。用物理像素摆位置，多块缩放比例不同的显示器也不会错位。
            let win = match app2.get_webview_window("capture") {
                Some(w) => w,
                None => match build_capture_window(&app2) {
                    Ok(w) => w,
                    Err(e) => return eprintln!("截图窗口创建失败：{e}"),
                },
            };
            let _ = win.set_position(PhysicalPosition::new(x, y));
            let _ = win.set_size(tauri::PhysicalSize::new(w, h));
            let _ = app2.emit_to("capture", "capture://start", ());
        });
    });
}

/// 截图遮罩窗口：程序启动时就建好并藏起来。每次截图都新建一个 WebView 要等零点几秒，
/// 而且 Windows 会给新窗口播放"从下面升起"的动画，看起来像弹出了一个新窗口，而不是画面定格。
/// 窗口透明：万一显示的瞬间还是上一帧（已清空），看到的也是桌面本身，不会闪黑。
fn build_capture_window(app: &AppHandle) -> tauri::Result<tauri::WebviewWindow> {
    let win = WebviewWindowBuilder::new(app, "capture", WebviewUrl::App("capture.html".into()))
        .title("截图")
        .decorations(false)
        .transparent(true)
        .always_on_top(true)
        .skip_taskbar(true)
        .resizable(false)
        .shadow(false)
        .visible(false)
        .focused(false)
        .build()?;
    #[cfg(windows)]
    if let Ok(hwnd) = win.hwnd() {
        platform::disable_window_animation(hwnd.0 as *mut std::ffi::c_void);
    }
    Ok(win)
}

fn run_action(app: &AppHandle, action: Action) {
    match action {
        Action::Translate => start_translate(app),
        Action::Capture => start_capture(app),
        Action::Clipboard => {
            let _ = show_window(app, "clipboard").map(|w| w.emit("clipboard://open", ()));
        }
        Action::History => {
            let _ = show_window(app, "history");
        }
    }
}

/// 按设置注册全局快捷键。返回注册失败的（比如被别的程序占用）。
fn register_shortcuts(app: &AppHandle) -> Vec<String> {
    let s = app.state::<AppState>().settings();
    let gs = app.global_shortcut();
    let _ = gs.unregister_all();
    let mut map = HashMap::new();
    let mut failed = vec![];
    for (combo, action) in [
        (&s.hotkey_translate, Action::Translate),
        (&s.hotkey_capture, Action::Capture),
        (&s.hotkey_clipboard, Action::Clipboard),
        (&s.hotkey_history, Action::History),
    ] {
        if combo.trim().is_empty() {
            continue;
        }
        match combo.parse::<Shortcut>() {
            Ok(sc) if gs.register(sc).is_ok() => {
                map.insert(sc.id(), action);
            }
            _ => failed.push(combo.clone()),
        }
    }
    *app.state::<AppState>().shortcuts.lock().unwrap() = map;
    failed
}

// MARK: - 设置

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SettingsView {
    settings: Settings,
    has_key: bool,
}

/// has_key：当前接口地址有可用的 Key（换了地址就是 false，需要重新填）。
#[tauri::command]
fn get_settings(state: State<AppState>) -> SettingsView {
    let s = state.settings();
    let has_key = settings::api_key_for(&s.llm_base_url).is_some();
    SettingsView { settings: s, has_key }
}

#[tauri::command]
fn save_settings(app: AppHandle, state: State<AppState>, settings: Settings) -> Result<Vec<String>, String> {
    let settings = settings.sanitized();
    if !settings.llm_base_url.is_empty() && llm::endpoint(&settings.llm_base_url).is_none() {
        return Err("接口地址不正确：公网地址需要 https，http 只允许本机或局域网".into());
    }
    settings.save(&state.settings_path)?;
    tap::set_key(tap::key_code(&settings.translate_tap));
    *state.settings.lock().unwrap() = settings;
    let failed = register_shortcuts(&app);
    let _ = app.emit("settings://changed", ());
    Ok(failed)
}

#[tauri::command]
fn set_api_key(key: Option<String>, base_url: String) -> Result<(), String> {
    settings::set_api_key(key.as_deref(), &base_url)
}

/// 拉模型列表。Key 只在地址来源和保存 Key 时一致才带上。
#[tauri::command]
async fn list_models(state: State<'_, AppState>, base_url: Option<String>) -> Result<Vec<String>, String> {
    let base = base_url.unwrap_or_else(|| state.settings().llm_base_url);
    llm::models(&base, settings::api_key_for(&base).as_deref()).await
}

// MARK: - 大模型

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
enum LlmTask {
    #[serde(rename_all = "camelCase")]
    /// `context`：取词时所在的句子 / 段落，只帮模型判断意思，不翻译。
    Translate { text: String, #[serde(default)] context: Option<String> },
    #[serde(rename_all = "camelCase")]
    Ask { selection: String, #[serde(default)] context: Option<String>, translation: Option<String>, history: Vec<ChatMessage>, compaction: Option<ChatCompaction> },
    #[serde(rename_all = "camelCase")]
    Title { selection: String, question: String, answer: String },
    #[serde(rename_all = "camelCase")]
    Compact { selection: String, history: Vec<ChatMessage>, previous: Option<ChatCompaction>, focus: Option<String> },
}

#[derive(Serialize, Default)]
#[serde(rename_all = "camelCase")]
struct LlmReply {
    answer: String,
    reasoning: String,
    /// 服务不认识思考开关，已去掉开关重试。
    thinking_ignored: bool,
    source: Option<String>,
    target: Option<String>,
    note: Option<String>,
    compaction: Option<ChatCompaction>,
    model: String,
}

async fn run_task(task: LlmTask, s: Settings, channel: Channel<StreamEvent>) -> Result<LlmReply, String> {
    if s.llm_base_url.trim().is_empty() || s.llm_model.trim().is_empty() {
        return Err("还没有设置大模型：请在设置里填写接口地址和模型".into());
    }
    let key = settings::api_key_for(&s.llm_base_url);
    let answer_language = s.targets.first().cloned().unwrap_or_else(|| "zh-Hans".into());
    let mut reply = LlmReply { model: s.llm_model.clone(), ..Default::default() };
    let (messages, thinking, stream_to_ui): (Vec<Msg>, Thinking, bool) = match &task {
        LlmTask::Translate { text, context } => {
            let source = chat::guess_language(text).to_string();
            let target = chat::pick_target(&source, &s.targets);
            let m = chat::translate_messages(text, &source, &target, &s.glossary, context.as_deref());
            reply.source = Some(source);
            reply.target = Some(target);
            (m, Thinking::Off, true)
        }
        LlmTask::Ask { selection, context, translation, history, compaction } => (
            chat::chat_messages(&answer_language, selection, context.as_deref(), translation.as_deref(), history, compaction.as_ref()),
            s.thinking,
            true,
        ),
        LlmTask::Title { selection, question, answer } => {
            (chat::title_messages(&answer_language, selection, question, answer), Thinking::Off, false)
        }
        LlmTask::Compact { selection, history, previous, focus } => {
            let Some((m, covered, before)) =
                chat::compact_request(&answer_language, selection, history, previous.as_ref(), focus.as_deref())
            else {
                return Err("对话还很短，暂时不需要压缩".into());
            };
            reply.compaction = Some(ChatCompaction {
                summary: String::new(),
                covered_count: covered,
                tokens_before: before,
                created_at: chrono::Utc::now(),
            });
            (m, Thinking::Off, false)
        }
    };
    // 诊断：第一个字多久到（区分"连接 / 排队慢"和"生成慢"）
    let started = Instant::now();
    let first_text: Mutex<Option<u128>> = Mutex::new(None);
    let send = |ev: &StreamEvent| {
        if matches!(ev, StreamEvent::Text(_)) {
            first_text.lock().unwrap().get_or_insert_with(|| started.elapsed().as_millis());
        }
        if stream_to_ui {
            let _ = channel.send(ev.clone());
        }
    };
    let result = match llm::stream(&s.llm_base_url, key.as_deref(), &s.llm_model, &messages, thinking, send).await {
        Err(LlmError::BadRequest(_)) if thinking != Thinking::Auto => {
            // 服务不认识思考开关：去掉开关再试一次
            reply.thinking_ignored = true;
            llm::stream(&s.llm_base_url, key.as_deref(), &s.llm_model, &messages, Thinking::Auto, send).await
        }
        r => r,
    };
    if let Some(ms) = *first_text.lock().unwrap() {
        diag::log(&format!("llm first text after {ms} ms"));
    }
    let (answer, reasoning) = result.map_err(|e| e.to_string())?;
    match task {
        LlmTask::Translate { .. } => {
            let (tr, note) = chat::split_note(&answer);
            reply.answer = tr;
            reply.note = note;
        }
        LlmTask::Title { .. } => reply.answer = chat::title_clean(&answer).ok_or("标题为空")?,
        LlmTask::Compact { .. } => {
            let summary = chat::compact_clean(&answer).ok_or("模型没有返回摘要")?;
            if let Some(c) = reply.compaction.as_mut() {
                c.summary = summary.clone();
            }
            reply.answer = summary;
        }
        LlmTask::Ask { .. } => reply.answer = answer,
    }
    reply.reasoning = reasoning;
    Ok(reply)
}

/// 发起一次大模型请求，流式片段通过 channel 推给界面。可以用 llm_cancel 停止。
#[tauri::command]
async fn llm_run(
    state: State<'_, AppState>,
    request_id: String,
    task: LlmTask,
    on_event: Channel<StreamEvent>,
) -> Result<LlmReply, String> {
    let s = state.settings();
    let kind = match &task {
        LlmTask::Translate { context, .. } => if context.is_some() { "translate+context" } else { "translate" },
        LlmTask::Ask { .. } => "ask",
        LlmTask::Title { .. } => "title",
        LlmTask::Compact { .. } => "compact",
    };
    let started = Instant::now();
    let handle = tokio::spawn(run_task(task, s, on_event));
    state.tasks.lock().unwrap().insert(request_id.clone(), handle.abort_handle());
    let out = handle.await;
    state.tasks.lock().unwrap().remove(&request_id);
    // 诊断日志：只记类型、耗时和错误说明的开头，不记原文和回答
    match &out {
        Ok(Ok(_)) => diag::log(&format!("llm {kind}: ok, {} ms", started.elapsed().as_millis())),
        Ok(Err(e)) => diag::log(&format!("llm {kind}: error after {} ms: {}", started.elapsed().as_millis(), e.chars().take(80).collect::<String>())),
        Err(_) => {}
    }
    match out {
        Ok(r) => r,
        Err(e) if e.is_cancelled() => Err("cancelled".into()),
        Err(e) => Err(e.to_string()),
    }
}

/// 弹窗取走要显示的内容（没有新内容时为 None）。
#[tauri::command]
fn popup_take(state: State<AppState>) -> Option<PopupOpen> {
    state.popup_pending.lock().unwrap().take()
}

/// 弹窗刚弹出就被别的窗口抢回焦点时，再切回来一次（不用 tao 的 set_focus，它被拒时会模拟按 Alt）。
#[tauri::command]
fn popup_refocus(app: AppHandle) {
    let Some(w) = app.get_webview_window("popup") else { return };
    #[cfg(windows)]
    if let Ok(h) = w.hwnd() {
        let ok = platform::bring_to_front(h.0 as *mut std::ffi::c_void);
        diag::log(&format!("popup: refocus {}", if ok { "ok" } else { "refused" }));
    }
    #[cfg(not(windows))]
    let _ = w.set_focus();
}

/// 弹窗拿着焦点时的按键（钩子收不到），转给双击检测。code 是网页的 KeyboardEvent.code；"mouse" 表示点了鼠标。
#[tauri::command]
fn popup_key(code: String, down: bool) {
    tap::feed_from_page(&code, down);
}

#[tauri::command]
fn llm_cancel(state: State<AppState>, request_id: String) {
    if let Some(h) = state.tasks.lock().unwrap().remove(&request_id) {
        h.abort();
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ContextInfo {
    level: Level,
    tokens: usize,
    compactable: usize,
}

#[tauri::command]
fn chat_context(history: Vec<ChatMessage>, compaction: Option<ChatCompaction>) -> ContextInfo {
    ContextInfo {
        level: chat::level(&history, compaction.as_ref()),
        tokens: chat::conversation_tokens(&history, compaction.as_ref()),
        compactable: chat::compactable_count(&history, compaction.as_ref()),
    }
}

// MARK: - 追问历史

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SessionRow {
    id: Uuid,
    title: String,
    selection: String,
    updated_at: chrono::DateTime<chrono::Utc>,
    question_count: usize,
    pinned: bool,
}

#[tauri::command]
fn history_list(state: State<AppState>, query: String) -> Vec<SessionRow> {
    state
        .history
        .lock()
        .unwrap()
        .search(&query)
        .into_iter()
        .map(|s| SessionRow {
            id: s.id,
            title: s.title(),
            selection: s.selection.replace('\n', " ").chars().take(120).collect(),
            updated_at: s.updated_at,
            question_count: s.messages.iter().filter(|m| m.role == chat::Role::User).count(),
            pinned: s.is_pinned(),
        })
        .collect()
}

#[tauri::command]
fn history_get(state: State<AppState>, id: Uuid) -> Option<ChatSession> {
    state.history.lock().unwrap().get(id).cloned()
}

fn history_changed(app: &AppHandle) {
    let _ = app.emit("history://changed", ());
}

#[tauri::command]
fn history_save(app: AppHandle, state: State<AppState>, session: ChatSession) {
    if !state.settings().save_chat_history {
        return;
    }
    state.history.lock().unwrap().upsert(session);
    history_changed(&app);
}

#[tauri::command]
fn history_set_topic(app: AppHandle, state: State<AppState>, id: Uuid, topic: String) {
    state.history.lock().unwrap().set_topic(id, topic.chars().take(60).collect());
    history_changed(&app);
}

#[tauri::command]
fn history_set_pinned(app: AppHandle, state: State<AppState>, id: Uuid, pinned: bool) {
    state.history.lock().unwrap().set_pinned(id, pinned);
    history_changed(&app);
}

#[tauri::command]
fn history_set_compaction(app: AppHandle, state: State<AppState>, id: Uuid, compaction: Option<ChatCompaction>) {
    state.history.lock().unwrap().set_compaction(id, compaction);
    history_changed(&app);
}

/// 彻底删除（界面上先二次确认）。
#[tauri::command]
fn history_delete(app: AppHandle, state: State<AppState>, id: Uuid) {
    state.history.lock().unwrap().delete(id);
    history_changed(&app);
}

#[tauri::command]
fn history_clear(app: AppHandle, state: State<AppState>) {
    state.history.lock().unwrap().clear();
    history_changed(&app);
}

// MARK: - 剪贴板历史

#[tauri::command]
fn clipboard_list(state: State<AppState>, query: String) -> Vec<ClipItem> {
    state.clipboard.lock().unwrap().search(&query)
}

#[tauri::command]
fn clipboard_image(state: State<AppState>, id: Uuid) -> Result<Response, String> {
    state.clipboard.lock().unwrap().image_png(id).map(Response::new).ok_or_else(|| "图片不存在".into())
}

fn write_item_to_clipboard(state: &AppState, id: Uuid) -> Result<(), String> {
    let store = state.clipboard.lock().unwrap();
    let item = store.items.iter().find(|it| it.id == id).cloned().ok_or("条目不存在")?;
    let mut cb = arboard::Clipboard::new().map_err(|e| e.to_string())?;
    state.quiet_clipboard();
    match item.kind {
        clipboard::ItemKind::Text => cb.set_text(item.text).map_err(|e| e.to_string()),
        clipboard::ItemKind::Image => {
            let png = store.image_png(id).ok_or("图片不存在")?;
            let img = image::load_from_memory(&png).map_err(|e| e.to_string())?.to_rgba8();
            let (w, h) = img.dimensions();
            cb.set_image(arboard::ImageData { width: w as usize, height: h as usize, bytes: img.into_raw().into() })
                .map_err(|e| e.to_string())
        }
    }
}

/// 粘贴到之前的程序：写剪贴板 → 隐藏面板（焦点回到原来的程序）→ 模拟一次粘贴。
#[tauri::command]
fn clipboard_paste(app: AppHandle, state: State<AppState>, id: Uuid) -> Result<(), String> {
    write_item_to_clipboard(&state, id)?;
    if let Some(w) = app.get_webview_window("clipboard") {
        let _ = w.hide();
    }
    std::thread::spawn(|| {
        std::thread::sleep(Duration::from_millis(120));
        platform::wait_modifiers_released();
        let _ = platform::send_paste();
    });
    Ok(())
}

/// 朗读。`language` 为空时按文字猜；英文用 `accent`（为空时用设置里的口音）。
#[tauri::command]
fn speech_speak(app: AppHandle, state: State<AppState>, text: String, language: Option<String>, accent: Option<String>, slow: bool) -> Result<(), String> {
    let text: String = text.trim().chars().take(5000).collect();
    if text.is_empty() {
        return Ok(());
    }
    let lang = language.filter(|l| !l.is_empty()).unwrap_or_else(|| chat::guess_language(&text).to_string());
    let voice_lang = speech::resolve_language(&lang, accent.as_deref(), &state.settings().speech_accent);
    say(&app, &state.settings(), text, voice_lang, speech::rate(slow));
    Ok(())
}

/// 查到单词时自动朗读（设置里打开了才读）。
#[tauri::command]
fn speech_auto(app: AppHandle, state: State<AppState>, text: String) -> Result<(), String> {
    let s = state.settings();
    if !s.speech_auto_speak || !speech::is_word(&text) {
        return Ok(());
    }
    let lang = chat::guess_language(&text);
    say(&app, &s, text.trim().to_string(), speech::resolve_language(lang, None, &s.speech_accent), speech::rate(true));
    Ok(())
}

/// 模型朗读多久没拿到声音就改用系统语音。
const MODEL_SPEECH_TIMEOUT: Duration = Duration::from_secs(3);

/// 朗读：勾选了模型朗读且配好了就先用模型，3 秒内没拿到声音或出错就改用系统语音，
/// 并告诉界面原因（弹窗里给一个开关，可以直接改回系统语音）。
fn say(app: &AppHandle, s: &Settings, text: String, voice_lang: String, rate: f64) {
    let model = s.speech_model.trim().to_string();
    if !s.speech_use_model || model.is_empty() || s.llm_base_url.is_empty() {
        speech::speak(text, voice_lang, rate).ok();
        return;
    }
    let generation = speech::begin();
    let (base, voice) = (s.llm_base_url.clone(), s.speech_voice.trim().to_string());
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        let started = Instant::now();
        let key = settings::api_key_for(&base);
        let voice = if voice.is_empty() { "alloy".to_string() } else { voice };
        let result = tokio::time::timeout(MODEL_SPEECH_TIMEOUT, llm::speech(&base, key.as_deref(), &model, &voice, &text, rate)).await;
        if !speech::is_current(generation) {
            return; // 用户已经在读别的 / 关掉了
        }
        let failure = match result {
            Ok(Ok(bytes)) => match speech::play_audio(generation, bytes) {
                Ok(()) => None,
                Err(e) => Some(e),
            },
            Ok(Err(e)) => Some(e),
            Err(_) => Some("slow".to_string()),
        };
        let ms = started.elapsed().as_millis();
        match failure {
            None => diag::log(&format!("speech model: ok, {ms} ms")),
            Some(reason) => {
                diag::log(&format!("speech model: fallback after {ms} ms: {}", reason.chars().take(80).collect::<String>()));
                speech::speak_system(generation, text, voice_lang, rate);
                let _ = app.emit("speech://fallback", reason);
            }
        }
    });
}

/// 设置页"试听"：用表单里的朗读模型 / 声音读一句，返回从发请求到能播放用了多少毫秒。
#[tauri::command]
async fn speech_preview(state: State<'_, AppState>, model: String, voice: String) -> Result<u64, String> {
    let s = state.settings();
    if s.llm_base_url.is_empty() {
        return Err("先在上面填好大模型的接口地址".into());
    }
    let key = settings::api_key_for(&s.llm_base_url);
    let voice = if voice.trim().is_empty() { "alloy".to_string() } else { voice };
    let started = Instant::now();
    let text = "你好，这是朗读测试。Hello, this is a voice test.";
    let bytes = tokio::time::timeout(Duration::from_secs(15), llm::speech(&s.llm_base_url, key.as_deref(), model.trim(), voice.trim(), text, 1.0))
        .await
        .map_err(|_| "15 秒没有返回声音".to_string())??;
    let ms = started.elapsed().as_millis() as u64;
    speech::play_audio(speech::begin(), bytes)?;
    Ok(ms)
}

#[tauri::command]
fn speech_stop() {
    speech::stop();
}

#[tauri::command]
fn speech_source_info(text: String) -> speech::SourceInfo {
    speech::source_info(&text, &speech::voices())
}

#[tauri::command]
fn speech_open_settings() -> Result<(), String> {
    speech::open_settings()
}

#[tauri::command]
fn clipboard_copy(state: State<AppState>, id: Uuid) -> Result<(), String> {
    write_item_to_clipboard(&state, id)
}

#[tauri::command]
fn clipboard_set_pinned(state: State<AppState>, id: Uuid, pinned: bool) {
    state.clipboard.lock().unwrap().set_pinned(id, pinned);
}

#[tauri::command]
fn clipboard_delete(state: State<AppState>, id: Uuid) {
    state.clipboard.lock().unwrap().delete(id);
}

#[tauri::command]
fn clipboard_clear(state: State<AppState>) {
    state.clipboard.lock().unwrap().clear();
}

/// 后台看剪贴板。Windows 用系统的变更序号，没变就不读内容（很省）。
fn watch_clipboard(app: AppHandle) {
    std::thread::spawn(move || {
        let state = app.state::<AppState>();
        let Ok(mut cb) = arboard::Clipboard::new() else { return };
        let mut last_token: Option<u32> = None;
        let mut last_text = cb.get_text().ok();
        let mut last_prune = Instant::now() - Duration::from_secs(3600);
        loop {
            std::thread::sleep(Duration::from_millis(600));
            let s = state.settings();
            if last_prune.elapsed() > Duration::from_secs(600) {
                state.clipboard.lock().unwrap().prune(s.clipboard_retention_days, s.clipboard_max_items);
                last_prune = Instant::now();
            }
            let token = change_token();
            if token.is_some() && token == last_token {
                continue;
            }
            last_token = token;
            let quiet = Instant::now() < *state.clipboard_quiet_until.lock().unwrap();
            if !s.clipboard_enabled || quiet || clipboard::excluded_from_history() {
                last_text = cb.get_text().ok();
                continue;
            }
            if let Ok(text) = cb.get_text() {
                if last_text.as_deref() != Some(text.as_str()) {
                    last_text = Some(text.clone());
                    if state.clipboard.lock().unwrap().add_text(&text) {
                        let _ = app.emit("clipboard://changed", ());
                    }
                }
                continue;
            }
            last_text = None;
            // 没有文字时才看图片（只在系统告诉我们剪贴板变了时读，避免反复解码大图）
            if token.is_none() {
                continue;
            }
            if let Ok(img) = cb.get_image() {
                let id = state.clipboard.lock().unwrap().add_image(img.width as u32, img.height as u32, &img.bytes);
                if let Some(id) = id {
                    let _ = app.emit("clipboard://changed", ());
                    if s.clipboard_ocr {
                        ocr_clipboard_image(app.clone(), id);
                    }
                }
            }
        }
    });
}

fn ocr_clipboard_image(app: AppHandle, id: Uuid) {
    std::thread::spawn(move || {
        let state = app.state::<AppState>();
        let png = state.clipboard.lock().unwrap().image_png(id);
        if let Some(text) = png.and_then(|p| platform::ocr_png(&p).ok()).filter(|t| !t.trim().is_empty()) {
            state.clipboard.lock().unwrap().set_ocr(id, text);
            let _ = app.emit("clipboard://changed", ());
        }
    });
}

#[cfg(windows)]
fn change_token() -> Option<u32> {
    Some(unsafe { windows::Win32::System::DataExchange::GetClipboardSequenceNumber() })
}

#[cfg(not(windows))]
fn change_token() -> Option<u32> {
    None
}

// MARK: - 截图

#[tauri::command]
fn capture_image(state: State<AppState>) -> Result<Response, String> {
    state.capture.lock().unwrap().as_ref().map(|s| Response::new(s.rgba.clone())).ok_or_else(|| "没有截图".into())
}

/// 截图完成：请求体是标注好的 PNG；头 `x-action` 是 copy / save / ocr。
/// 截图时的窗口位置和光标位置（相对截下的那块显示器），用来像 Mac 版一样"按窗口选"。
#[derive(Serialize)]
struct CaptureLayout {
    width: u32,
    height: u32,
    windows: Vec<[i32; 4]>,
    cursor: [i32; 2],
}

#[tauri::command]
fn capture_layout(state: State<AppState>) -> Result<CaptureLayout, String> {
    let guard = state.capture.lock().unwrap();
    let shot = guard.as_ref().ok_or("没有截图")?;
    Ok(CaptureLayout { width: shot.width, height: shot.height, windows: shot.windows.clone(), cursor: shot.cursor })
}

#[tauri::command]
fn capture_finish(app: AppHandle, state: State<AppState>, request: Request) -> Result<Option<String>, String> {
    let tauri::ipc::InvokeBody::Raw(png) = request.body() else { return Err("没有图片".into()) };
    let action = request.headers().get("x-action").and_then(|v| v.to_str().ok()).unwrap_or("copy").to_string();
    *state.capture.lock().unwrap() = None;
    if let Some(w) = app.get_webview_window("capture") {
        let _ = w.hide();
    }
    match action.as_str() {
        "save" => {
            let dir = dirs::picture_dir().unwrap_or_else(std::env::temp_dir).join("我的工具");
            std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
            let path = dir.join(format!("截图 {}.png", chrono::Local::now().format("%Y-%m-%d %H.%M.%S")));
            std::fs::write(&path, png).map_err(|e| e.to_string())?;
            copy_png(png)?;
            Ok(Some(path.to_string_lossy().to_string()))
        }
        "ocr" => {
            let text = platform::ocr_png(png)?;
            if text.trim().is_empty() {
                return Err("没有识别到文字".into());
            }
            show_popup(&app, PopupOpen::text(text.clone()));
            Ok(Some(text))
        }
        _ => {
            copy_png(png)?;
            Ok(None)
        }
    }
}

fn copy_png(png: &[u8]) -> Result<(), String> {
    let img = image::load_from_memory(png).map_err(|e| e.to_string())?.to_rgba8();
    let (w, h) = img.dimensions();
    arboard::Clipboard::new()
        .and_then(|mut cb| cb.set_image(arboard::ImageData { width: w as usize, height: h as usize, bytes: img.into_raw().into() }))
        .map_err(|e| format!("复制失败：{e}"))
}

#[tauri::command]
fn capture_cancel(app: AppHandle, state: State<AppState>) {
    *state.capture.lock().unwrap() = None;
    if let Some(w) = app.get_webview_window("capture") {
        let _ = w.hide();
    }
}

// MARK: - 其它

#[tauri::command]
fn open_window(app: AppHandle, name: String) -> Result<(), String> {
    match name.as_str() {
        "history" | "settings" | "clipboard" => show_window(&app, &name).map(|_| ()).map_err(|e| e.to_string()),
        _ => Err("未知窗口".into()),
    }
}

/// 翻译一段给定的文字（比如剪贴板历史里的某条）。
#[tauri::command]
fn translate_text(app: AppHandle, text: String) {
    show_popup(&app, PopupOpen::text(text));
}

/// 在追问历史里打开某个会话（翻译弹窗里点"历史"）。
#[tauri::command]
fn open_history_session(app: AppHandle, id: Uuid) -> Result<(), String> {
    let w = show_window(&app, "history").map_err(|e| e.to_string())?;
    let _ = w.emit("history://select", id);
    Ok(())
}

fn build_tray(app: &AppHandle) -> tauri::Result<()> {
    let s = app.state::<AppState>().settings();
    let item = |id: &str, text: &str, accel: &str| {
        MenuItem::with_id(app, id, text, true, (!accel.is_empty()).then_some(accel))
    };
    let menu = Menu::with_items(
        app,
        &[
            &item("translate", "翻译选中文字", &s.hotkey_translate)?,
            &item("capture", "截图", &s.hotkey_capture)?,
            &item("clipboard", "剪贴板历史", &s.hotkey_clipboard)?,
            &item("history", "追问历史", &s.hotkey_history)?,
            &PredefinedMenuItem::separator(app)?,
            &item("settings", "设置…", "")?,
            &PredefinedMenuItem::separator(app)?,
            &item("quit", "退出我的工具", "")?,
        ],
    )?;
    TrayIconBuilder::with_id("main")
        .icon(app.default_window_icon().cloned().expect("icon"))
        .tooltip("我的工具")
        .menu(&menu)
        .on_menu_event(|app, e| match e.id().as_ref() {
            "translate" => run_action(app, Action::Translate),
            "capture" => run_action(app, Action::Capture),
            "clipboard" => run_action(app, Action::Clipboard),
            "history" => run_action(app, Action::History),
            "settings" => {
                let _ = show_window(app, "settings");
            }
            "quit" => app.exit(0),
            _ => {}
        })
        .build(app)?;
    Ok(())
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        // 只允许一个实例：再次启动时打开设置窗口
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            let _ = show_window(app, "settings");
        }))
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(|app, shortcut, event| {
                    if event.state() != ShortcutState::Pressed {
                        return;
                    }
                    let action = app.state::<AppState>().shortcuts.lock().unwrap().get(&shortcut.id()).copied();
                    if let Some(action) = action {
                        run_action(app, action);
                    }
                })
                .build(),
        )
        .setup(|app| {
            let data = app.path().app_data_dir()?;
            diag::init(data.join("diag.log"));
            diag::log(&format!("start {}", env!("CARGO_PKG_VERSION")));
            let settings_path = data.join("settings.json");
            let settings = Settings::load(&settings_path);
            app.manage(AppState {
                settings_path,
                settings: Mutex::new(settings),
                history: Mutex::new(HistoryStore::open(data.join("chat-history.json"))),
                clipboard: Mutex::new(ClipboardStore::open(data.join("clipboard"))),
                tasks: Mutex::new(HashMap::new()),
                capture: Mutex::new(None),
                popup_text: Mutex::new(None),
                popup_pending: Mutex::new(None),
                clipboard_quiet_until: Mutex::new(Instant::now()),
                shortcuts: Mutex::new(HashMap::new()),
            });
            let failed = register_shortcuts(app.handle());
            if !failed.is_empty() {
                eprintln!("这些快捷键注册失败（可能被占用）：{failed:?}");
            }
            build_tray(app.handle())?;
            watch_clipboard(app.handle().clone());
            // 连按两次 Ctrl 翻译（键盘钩子在自己的线程里；触发后和快捷键走同一条路）
            let handle = app.handle().clone();
            let tap_key = tap::key_code(&app.state::<AppState>().settings().translate_tap);
            tap::start(tap_key, move || run_action(&handle, Action::Translate));
            if let Err(e) = build_capture_window(app.handle()) {
                eprintln!("截图窗口创建失败：{e}");
            }
            // 翻译弹窗也先建好：第一次连按 Ctrl 时不用等页面加载
            if let Err(e) = build_window(app.handle(), "popup") {
                eprintln!("翻译弹窗创建失败：{e}");
            }
            // 第一次运行（还没设置大模型）：打开设置
            if app.state::<AppState>().settings().llm_base_url.is_empty() {
                let _ = show_window(app.handle(), "settings");
            }
            // 开发用：--open history|settings|clipboard 启动后直接打开某个窗口
            #[cfg(debug_assertions)]
            {
                let args: Vec<String> = std::env::args().collect();
                if let Some(i) = args.iter().position(|a| a == "--open") {
                    if let Some(label) = args.get(i + 1) {
                        let _ = show_window(app.handle(), label);
                    }
                }
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            popup_take,
            popup_refocus,
            popup_key,
            get_settings,
            save_settings,
            set_api_key,
            list_models,
            llm_run,
            llm_cancel,
            chat_context,
            history_list,
            history_get,
            history_save,
            history_set_topic,
            history_set_pinned,
            history_set_compaction,
            history_delete,
            history_clear,
            clipboard_list,
            clipboard_image,
            clipboard_paste,
            clipboard_copy,
            clipboard_set_pinned,
            clipboard_delete,
            clipboard_clear,
            capture_image,
            capture_layout,
            capture_finish,
            capture_cancel,
            open_window,
            translate_text,
            open_history_session,
            speech_speak,
            speech_auto,
            speech_stop,
            speech_preview,
            speech_source_info,
            speech_open_settings,
        ])
        .build(tauri::generate_context!())
        .expect("启动失败")
        .run(|_app, event| {
            // 托盘程序：所有窗口都关了也不退出
            if let RunEvent::ExitRequested { api, code, .. } = event {
                if code.is_none() {
                    api.prevent_exit();
                }
            }
        });
}
