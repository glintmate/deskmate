//! 和系统打交道的部分：截屏、光标位置、模拟复制 / 粘贴、文字识别。

use enigo::{Direction, Enigo, Key, Keyboard, Mouse, Settings};
use std::time::Duration;

/// 光标位置（物理像素）。
pub fn cursor_position() -> (i32, i32) {
    Enigo::new(&Settings::default()).ok().and_then(|e| e.location().ok()).unwrap_or((0, 0))
}

/// 一块显示器的截图。
pub struct Shot {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    /// 原始像素（RGBA，每像素 4 字节）。不压成 PNG：编码一张 2K/4K 截图要几百毫秒，直接给界面画最快。
    pub rgba: Vec<u8>,
    /// 这块显示器上的窗口（x, y, 宽, 高；相对显示器左上角的物理像素，和截图像素一致），从最上层到最下层。
    pub windows: Vec<[i32; 4]>,
    /// 截图时光标的位置（同样相对显示器）。
    pub cursor: [i32; 2],
}

/// 一个窗口在屏幕上的位置（物理像素）。
pub struct RawWindow {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub minimized: bool,
}

/// 把屏幕上的窗口换算成"这块显示器里的矩形"：去掉最小化的，裁到显示器范围内，太小的（不到 8 像素）不要。
/// 保持原来的前后顺序（第一个在最上层），截图时鼠标下面第一个包含它的就是要选的窗口。
pub fn windows_on_monitor(raw: &[RawWindow], mx: i32, my: i32, mw: u32, mh: u32) -> Vec<[i32; 4]> {
    let (mw, mh) = (mw as i32, mh as i32);
    raw.iter()
        .filter(|w| !w.minimized)
        .filter_map(|w| {
            let left = (w.x - mx).max(0);
            let top = (w.y - my).max(0);
            let right = (w.x - mx + w.width as i32).min(mw);
            let bottom = (w.y - my + w.height as i32).min(mh);
            (right - left >= 8 && bottom - top >= 8).then_some([left, top, right - left, bottom - top])
        })
        .collect()
}

/// 屏幕上所有可见窗口，从最上层到最下层（xcap 按 EnumWindows 的顺序枚举，已跳过隐藏、最小化到"云"里的和桌面背景）。
fn screen_windows() -> Vec<RawWindow> {
    let Ok(all) = xcap::Window::all() else { return vec![] };
    all.iter()
        .filter_map(|w| {
            Some(RawWindow {
                x: w.x().ok()?,
                y: w.y().ok()?,
                width: w.width().ok()?,
                height: w.height().ok()?,
                minimized: w.is_minimized().unwrap_or(false),
            })
        })
        .collect()
}

/// 截下光标所在的那块显示器。
pub fn capture_monitor_at_cursor() -> Result<Shot, String> {
    let (cx, cy) = cursor_position();
    let monitors = xcap::Monitor::all().map_err(|e| e.to_string())?;
    let monitor = xcap::Monitor::from_point(cx, cy)
        .ok()
        .or_else(|| monitors.into_iter().next())
        .ok_or("没有找到显示器")?;
    let image = monitor.capture_image().map_err(|e| format!("截屏失败：{e}"))?;
    let (w, h) = (image.width(), image.height());
    let x = monitor.x().map_err(|e| e.to_string())?;
    let y = monitor.y().map_err(|e| e.to_string())?;
    Ok(Shot {
        x,
        y,
        width: w,
        height: h,
        rgba: image.into_raw(),
        windows: windows_on_monitor(&screen_windows(), x, y, w, h),
        cursor: [cx - x, cy - y],
    })
}

/// 等用户松开 Ctrl / Alt / Shift / Win（快捷键刚按下时还按着，直接发 Ctrl+C 会变成别的组合键）。
#[cfg(windows)]
pub fn wait_modifiers_released() {
    use windows::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_CONTROL, VK_LWIN, VK_MENU, VK_RWIN, VK_SHIFT};
    for _ in 0..50 {
        let held = [VK_CONTROL, VK_MENU, VK_SHIFT, VK_LWIN, VK_RWIN]
            .iter()
            .any(|k| unsafe { GetAsyncKeyState(k.0 as i32) } as u16 & 0x8000 != 0);
        if !held {
            return;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[cfg(not(windows))]
pub fn wait_modifiers_released() {
    std::thread::sleep(Duration::from_millis(250));
}

fn chord(key: char) -> Result<(), String> {
    let mut e = Enigo::new(&Settings::default()).map_err(|e| e.to_string())?;
    let modifier = if cfg!(target_os = "macos") { Key::Meta } else { Key::Control };
    e.key(modifier, Direction::Press).map_err(|e| e.to_string())?;
    let r = e.key(Key::Unicode(key), Direction::Click);
    e.key(modifier, Direction::Release).map_err(|e| e.to_string())?;
    r.map_err(|e| e.to_string())
}

/// 在前台程序里按一次"复制"。
pub fn send_copy() -> Result<(), String> {
    chord('c')
}

/// 在前台程序里按一次"粘贴"。
pub fn send_paste() -> Result<(), String> {
    chord('v')
}

/// 取前台程序里选中的文字：发一次复制，读剪贴板，再把剪贴板原来的内容放回去（文字或图片）。
/// 返回 None 表示没有选中文字（剪贴板没变）。
/// 注意：剪贴板里原来是文件列表等其它格式时无法完整还原（arboard 只支持文字和图片）。
pub fn grab_selection(on_own_write: impl Fn()) -> Option<String> {
    enum Saved {
        Text(String),
        Image(arboard::ImageData<'static>),
        Nothing,
    }
    let mut cb = arboard::Clipboard::new().ok()?;
    let saved = match cb.get_text() {
        Ok(t) => Saved::Text(t),
        Err(_) => match cb.get_image() {
            Ok(img) => Saved::Image(img.to_owned_img()),
            Err(_) => Saved::Nothing,
        },
    };
    on_own_write();
    // 先清空，才能判断这次复制有没有成功
    let _ = cb.clear();
    wait_modifiers_released();
    let copied = send_copy().is_ok();
    let mut got = None;
    if copied {
        for _ in 0..12 {
            std::thread::sleep(Duration::from_millis(30));
            if let Ok(t) = cb.get_text() {
                if !t.trim().is_empty() {
                    got = Some(t);
                    break;
                }
            }
        }
    }
    on_own_write();
    // 无论成功与否都把原来的内容放回去
    let _ = match saved {
        Saved::Text(t) => cb.set_text(t),
        Saved::Image(img) => cb.set_image(img),
        Saved::Nothing => cb.clear(),
    };
    got.map(|t| t.trim().to_string())
}

/// 识别图片里的文字（Windows 自带的离线文字识别，按用户的系统语言）。
#[cfg(windows)]
pub fn ocr_png(png: &[u8]) -> Result<String, String> {
    use windows::Graphics::Imaging::BitmapDecoder;
    use windows::Media::Ocr::OcrEngine;
    use windows::Storage::Streams::{DataWriter, InMemoryRandomAccessStream};
    let run = || -> windows::core::Result<String> {
        let stream = InMemoryRandomAccessStream::new()?;
        let writer = DataWriter::CreateDataWriter(&stream)?;
        writer.WriteBytes(png)?;
        writer.StoreAsync()?.get()?;
        writer.FlushAsync()?.get()?;
        writer.DetachStream()?;
        stream.Seek(0)?;
        let decoder = BitmapDecoder::CreateAsync(&stream)?.get()?;
        let bitmap = decoder.GetSoftwareBitmapAsync()?.get()?;
        let engine = OcrEngine::TryCreateFromUserProfileLanguages()?;
        let result = engine.RecognizeAsync(&bitmap)?.get()?;
        // 按行拼接（中日文行内不加空格）
        let mut lines = vec![];
        for line in result.Lines()? {
            lines.push(line.Text()?.to_string());
        }
        Ok(lines.join("\n"))
    };
    run().map_err(|e| format!("文字识别失败：{e}"))
}

#[cfg(not(windows))]
pub fn ocr_png(_png: &[u8]) -> Result<String, String> {
    Err("文字识别只在 Windows 版里提供".into())
}

/// 关掉窗口出现 / 消失时的系统动画（Windows 11 会让新窗口从下往上淡入），截图遮罩要"按下快捷键就定格"。
#[cfg(windows)]
pub fn disable_window_animation(hwnd: *mut std::ffi::c_void) {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::Graphics::Dwm::{DwmSetWindowAttribute, DWMWA_TRANSITIONS_FORCEDISABLED};
    let off: i32 = 1; // Win32 的 BOOL：TRUE
    unsafe {
        let _ = DwmSetWindowAttribute(
            HWND(hwnd),
            DWMWA_TRANSITIONS_FORCEDISABLED,
            &off as *const i32 as *const std::ffi::c_void,
            std::mem::size_of::<i32>() as u32,
        );
    }
}

/// 把自己的窗口切到最前并拿到键盘。
/// 直接 SetForegroundWindow 会被系统的"前台锁"拒绝（按键是钩子收到的，不算我们的输入）；
/// tao 被拒后会模拟按一下 Alt 来"借"前台权限，那个 Alt 会落进用户正在用的程序里
/// （记事本、Office 会亮出菜单快捷键，再按字母就误触菜单）。这里改用 AttachThreadInput：
/// 暂时和前台程序共享输入状态，再切前台，不往别人的程序里送任何按键。
#[cfg(windows)]
pub fn bring_to_front(hwnd: *mut std::ffi::c_void) -> bool {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::System::Threading::{AttachThreadInput, GetCurrentThreadId};
    use windows::Win32::UI::WindowsAndMessaging::{BringWindowToTop, GetForegroundWindow, GetWindowThreadProcessId, SetForegroundWindow};
    unsafe {
        let ours = HWND(hwnd);
        let front = GetForegroundWindow();
        if front == ours {
            return true;
        }
        let me = GetCurrentThreadId();
        let theirs = GetWindowThreadProcessId(front, None);
        let attached = theirs != 0 && theirs != me && AttachThreadInput(me, theirs, true).as_bool();
        let _ = BringWindowToTop(ours);
        let _ = SetForegroundWindow(ours);
        if attached {
            let _ = AttachThreadInput(me, theirs, false);
        }
        GetForegroundWindow() == ours
    }
}

/// 当前前台窗口的类名（诊断用：谁把焦点拿走了）。
#[cfg(windows)]
pub fn foreground_class() -> String {
    use windows::Win32::UI::WindowsAndMessaging::{GetClassNameW, GetForegroundWindow};
    let mut buf = [0u16; 128];
    let n = unsafe { GetClassNameW(GetForegroundWindow(), &mut buf) };
    String::from_utf16_lossy(&buf[..n.max(0) as usize])
}

#[cfg(not(windows))]
pub fn foreground_class() -> String {
    String::new()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn w(x: i32, y: i32, width: u32, height: u32) -> RawWindow {
        RawWindow { x, y, width, height, minimized: false }
    }

    #[test]
    fn windows_relative_to_monitor() {
        // 第二块显示器在 (1920, 0)，大小 1920×1080
        let raw = [
            w(2000, 100, 800, 600),                              // 完全在里面
            w(1800, -20, 400, 300),                              // 跨两块屏：裁掉左边和上边
            w(100, 100, 500, 500),                               // 在第一块屏上：不要
            w(3830, 500, 100, 100),                              // 只露出 10 像素宽
            w(3835, 500, 100, 100),                              // 只露出 5 像素：太小
            RawWindow { minimized: true, ..w(2000, 100, 800, 600) }, // 最小化的不要
        ];
        assert_eq!(
            windows_on_monitor(&raw, 1920, 0, 1920, 1080),
            vec![[80, 100, 800, 600], [0, 0, 280, 280], [1910, 500, 10, 100]]
        );
    }
}
