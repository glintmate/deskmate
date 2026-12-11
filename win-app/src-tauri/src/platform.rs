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
    pub scale: f32,
    pub png: Vec<u8>,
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
    let mut png = std::io::Cursor::new(Vec::new());
    image.write_to(&mut png, image::ImageFormat::Png).map_err(|e| e.to_string())?;
    Ok(Shot {
        x: monitor.x().map_err(|e| e.to_string())?,
        y: monitor.y().map_err(|e| e.to_string())?,
        width: w,
        height: h,
        scale: monitor.scale_factor().map_err(|e| e.to_string())?,
        png: png.into_inner(),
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
