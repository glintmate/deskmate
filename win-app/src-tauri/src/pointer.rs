//! 取选中的文字、鼠标下的文字（Windows 系统接口部分；按位置切词、句、段的逻辑在 lookup.rs）。
//!
//! 顺序和 Mac 版一样：先走辅助功能接口（UI Automation：拿到的是原文，又快又准，不用截屏），
//! 取不到（Chrome/Electron 没打开无障碍、图片、游戏……）再截鼠标附近一小块屏幕做文字识别。

// 只在 Windows 上用到（Mac 上编译只为跑测试）
#![cfg_attr(not(windows), allow(dead_code))]

use crate::lookup::Span;

/// 取到的文字和它周围的上下文（所在的句子加前后各一句），以及是从哪里取到的（"uia" / "ocr"）。
pub struct Pointed {
    pub spans: Vec<Span>,
    pub passage: Option<String>,
    pub source: &'static str,
}

/// 前台程序里有没有选中文字（用辅助功能接口问，不用发 Ctrl+C）。
#[derive(Debug)]
pub enum Selection {
    /// 选中的文字；程序能给出所在段落时，附带 Tab 可切换的范围（选中 / 句 / 段）和上下文。
    Text { text: String, spans: Vec<Span>, passage: Option<String> },
    /// 程序支持查询，确实没有选中。
    Empty,
    /// 程序不支持查询：只能发 Ctrl+C 试试。
    Unknown,
}

#[cfg(windows)]
mod imp {
    use super::{Pointed, Selection, Span};
    use crate::lookup::{self, OcrWord, Rect};
    use std::ffi::c_void;
    use windows::core::HSTRING;
    use windows::Data::Text::WordsSegmenter;
    use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
    use windows::Media::Ocr::OcrEngine;
    use windows::Storage::Streams::DataWriter;
    use windows::Win32::Foundation::POINT;
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
    use windows::Win32::System::Ole::{SafeArrayAccessData, SafeArrayDestroy, SafeArrayGetLBound, SafeArrayGetUBound, SafeArrayUnaccessData};
    use windows::Win32::UI::Accessibility::{
        CUIAutomation, IUIAutomation, IUIAutomationElement, IUIAutomationTextPattern, IUIAutomationTextRange, TextPatternRangeEndpoint_End,
        TextPatternRangeEndpoint_Start, TextUnit_Character, TextUnit_Line, TextUnit_Paragraph, UIA_TextPatternId,
    };
    use windows::Win32::UI::WindowsAndMessaging::{GetClassNameW, GetForegroundWindow};

    fn automation() -> Option<IUIAutomation> {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).ok()
        }
    }

    fn is_password(el: &IUIAutomationElement) -> bool {
        unsafe { el.CurrentIsPassword().map(|b| b.as_bool()).unwrap_or(false) }
    }

    pub fn selection() -> Selection {
        unsafe {
            let Some(a) = automation() else { return Selection::Unknown };
            let Ok(el) = a.GetFocusedElement() else { return Selection::Unknown };
            if is_password(&el) {
                return Selection::Empty;
            }
            let Ok(pattern) = el.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId) else { return Selection::Unknown };
            let Ok(ranges) = pattern.GetSelection() else { return Selection::Unknown };
            let mut out = String::new();
            for i in 0..ranges.Length().unwrap_or(0) {
                if let Ok(t) = ranges.GetElement(i).and_then(|r| r.GetText(20_000)) {
                    out.push_str(&t.to_string());
                }
            }
            if out.trim().is_empty() {
                return Selection::Empty;
            }
            // 只选了一段之内的文字时，顺便取所在的段落：Tab 可以扩大到句、段，翻译和追问也带上上下文
            let (mut spans, mut passage) = (vec![Span { scope: lookup::Scope::Word, text: out.trim().to_string() }], None);
            if ranges.Length().unwrap_or(0) == 1 && out.chars().count() <= 3000 {
                if let Ok(r) = ranges.GetElement(0) {
                    if let Some((para, offset)) = paragraph_of(&r) {
                        spans = lookup::spans_for_selection(&out, &para, offset);
                        passage = context_around(&r);
                    }
                }
            }
            Selection::Text { text: out, spans, passage }
        }
    }

    /// 前台是不是命令行窗口：那里 Ctrl+C 是"中断程序"，不能拿来复制。
    pub fn foreground_is_terminal() -> bool {
        let mut buf = [0u16; 128];
        let n = unsafe { GetClassNameW(GetForegroundWindow(), &mut buf) }.max(0) as usize;
        let class = String::from_utf16_lossy(&buf[..n]);
        ["ConsoleWindowClass", "CASCADIA_HOSTING_WINDOW_CLASS", "mintty", "VirtualConsoleClass", "PuTTY"].contains(&class.as_str())
    }

    /// 中文 / 日文 / 韩文分词（系统自带的分词器）。位置按字符算。
    pub fn cjk_word(run: &str, i: usize) -> Option<(usize, usize)> {
        let lang = if run.chars().any(|c| ('\u{3040}'..='\u{30FF}').contains(&c)) {
            "ja"
        } else if run.chars().any(|c| ('\u{AC00}'..='\u{D7AF}').contains(&c)) {
            "ko"
        } else {
            "zh-Hans"
        };
        let seg = WordsSegmenter::CreateWithLanguage(&HSTRING::from(lang)).ok()?;
        let pos: u32 = run.chars().take(i).map(|c| c.len_utf16() as u32).sum();
        let token = seg.GetTokenAt(&HSTRING::from(run), pos).ok()?;
        let s = token.SourceTextSegment().ok()?;
        // 系统按 UTF-16 计位置，换回字符位置
        let to_char = |u: u32| {
            let mut acc = 0;
            for (ci, c) in run.chars().enumerate() {
                if acc >= u {
                    return ci;
                }
                acc += c.len_utf16() as u32;
            }
            run.chars().count()
        };
        Some((to_char(s.StartPosition), to_char(s.StartPosition + s.Length)))
    }

    /// 一段文字在屏幕上的矩形（左、上、宽、高）。
    unsafe fn rects(range: &IUIAutomationTextRange) -> Vec<[f64; 4]> {
        let Ok(sa) = (unsafe { range.GetBoundingRectangles() }) else { return vec![] };
        if sa.is_null() {
            return vec![];
        }
        let mut out = vec![];
        unsafe {
            if let (Ok(lo), Ok(hi)) = (SafeArrayGetLBound(sa, 1), SafeArrayGetUBound(sa, 1)) {
                let n = (hi - lo + 1).max(0) as usize;
                let mut p: *mut c_void = std::ptr::null_mut();
                if n >= 4 && SafeArrayAccessData(sa, &mut p).is_ok() && !p.is_null() {
                    let v = std::slice::from_raw_parts(p as *const f64, n);
                    out = v.chunks_exact(4).map(|c| [c[0], c[1], c[2], c[3]]).collect();
                    let _ = SafeArrayUnaccessData(sa);
                }
            }
            let _ = SafeArrayDestroy(sa);
        }
        out
    }

    /// 一段文字所在的段落，以及它在段落里的起点（字符位置）。
    unsafe fn paragraph_of(range: &IUIAutomationTextRange) -> Option<(String, usize)> {
        unsafe {
            const MAX: i32 = 20_000;
            let para = range.Clone().ok()?;
            para.ExpandToEnclosingUnit(TextUnit_Paragraph).ok()?;
            let text = para.GetText(MAX).ok()?.to_string();
            let before = para.Clone().ok()?;
            before.MoveEndpointByRange(TextPatternRangeEndpoint_End, range, TextPatternRangeEndpoint_Start).ok()?;
            let before = before.GetText(MAX).ok()?.to_string();
            if text.encode_utf16().count() >= MAX as usize || before.encode_utf16().count() >= MAX as usize {
                return None;
            }
            Some((text, before.chars().count()))
        }
    }

    /// 上下文：目标所在的句子加上前一句、后一句（见 lookup::sentence_window）。
    /// 前后段落只是取句子的原料：当前句在段首时，前一句在上一段末尾。
    unsafe fn context_around(target: &IUIAutomationTextRange) -> Option<String> {
        unsafe {
            let (cur_text, offset) = paragraph_of(target)?;
            let len = target.GetText(20_000).ok().map_or(0, |t| t.to_string().chars().count()).max(1);
            let cur = target.Clone().ok()?;
            cur.ExpandToEnclosingUnit(TextUnit_Paragraph).ok()?;
            let neighbour = |dir: i32| -> Option<String> {
                let r = cur.Clone().ok()?;
                for _ in 0..3 {
                    if r.Move(TextUnit_Paragraph, dir).ok()? == 0 {
                        return None; // 到头了
                    }
                    r.ExpandToEnclosingUnit(TextUnit_Paragraph).ok()?;
                    let t = r.GetText(4000).ok()?.to_string();
                    if !t.trim().is_empty() {
                        return Some(t);
                    }
                }
                None
            };
            let prev = neighbour(-1).map(|p| format!("{}\n", p.trim_end())).unwrap_or_default();
            let next = neighbour(1).map(|n| format!("\n{}", n.trim_start())).unwrap_or_default();
            let raw = format!("{prev}{cur_text}{next}");
            let lo = prev.chars().count() + offset;
            lookup::sentence_window(&raw, lo, lo + len)
        }
    }

    /// 鼠标下的控件或它往上几层里，支持"取文字"的那个。
    unsafe fn text_pattern(a: &IUIAutomation, el: &IUIAutomationElement) -> Option<IUIAutomationTextPattern> {
        unsafe {
            let walker = a.ControlViewWalker().ok()?;
            let mut cur = el.clone();
            for _ in 0..4 {
                if let Ok(p) = cur.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId) {
                    return Some(p);
                }
                cur = walker.GetParentElement(&cur).ok()?;
            }
            None
        }
    }

    fn via_automation(x: i32, y: i32) -> Option<(Vec<Span>, Option<String>)> {
        unsafe {
            let a = automation()?;
            let pt = POINT { x, y };
            let el = a.ElementFromPoint(pt).ok()?;
            if is_password(&el) {
                return None;
            }
            let pattern = text_pattern(&a, &el)?;
            let at = pattern.RangeFromPoint(pt).ok()?;
            let ch = at.Clone().ok()?;
            ch.ExpandToEnclosingUnit(TextUnit_Character).ok()?;
            // 鼠标停在行尾空白处时，系统会给最近的字：离得太远就不算
            let boxes = rects(&ch);
            let near = |b: &[f64; 4]| {
                let (x, y) = (x as f64, y as f64);
                x >= b[0] - 6.0 && x <= b[0] + b[2] + 6.0 && y >= b[1] - 4.0 && y <= b[1] + b[3] + 4.0
            };
            if !boxes.is_empty() && !boxes.iter().any(near) {
                return None;
            }
            // 上下文：所在段落；鼠标在段落里的位置 = 段落开头到这个字之前的长度
            let para = at.Clone().ok()?;
            para.ExpandToEnclosingUnit(TextUnit_Paragraph).ok()?;
            const MAX: i32 = 20_000;
            let context = para.GetText(MAX).ok()?.to_string();
            let before = para.Clone().ok()?;
            before.MoveEndpointByRange(TextPatternRangeEndpoint_End, &ch, TextPatternRangeEndpoint_Start).ok()?;
            let before = before.GetText(MAX).ok()?.to_string();
            let offset = before.chars().count();
            if before.encode_utf16().count() >= MAX as usize || offset >= context.chars().count() {
                return None;
            }
            // 行：系统给的"视觉行"（包括自动折行）
            let line = at.Clone().ok().and_then(|l| {
                l.ExpandToEnclosingUnit(TextUnit_Line).ok()?;
                Some(l.GetText(3000).ok()?.to_string())
            });
            let spans = lookup::spans_in_context(&context, offset, line, &cjk_word)?;
            Some((spans, context_around(&ch)))
        }
    }

    /// 截鼠标附近一块屏幕（够宽才能取到整行、整句），交给系统文字识别。
    fn via_ocr(cx: i32, cy: i32) -> Option<Vec<Span>> {
        let monitor = xcap::Monitor::from_point(cx, cy).ok()?;
        let (mx, my) = (monitor.x().ok()?, monitor.y().ok()?);
        let (mw, mh) = (monitor.width().ok()? as i32, monitor.height().ok()? as i32);
        let scale = monitor.scale_factor().unwrap_or(1.0);
        let (w, h) = (((1200.0 * scale) as i32).min(mw), ((180.0 * scale) as i32).min(mh));
        let left = (cx - mx - w / 2).clamp(0, mw - w);
        let top = (cy - my - h / 2).clamp(0, mh - h);
        let shot = monitor.capture_region(left as u32, top as u32, w as u32, h as u32).ok()?;
        // 小字号放大一些再识别更准（不超过识别引擎允许的最大尺寸）
        let max = OcrEngine::MaxImageDimension().unwrap_or(2600) as f32;
        let f = (max / w.max(h) as f32).clamp(1.0, 2.0);
        let image = if f > 1.01 {
            let (nw, nh) = ((w as f32 * f) as u32, (h as f32 * f) as u32);
            image::imageops::resize(&shot, nw, nh, image::imageops::FilterType::Triangle)
        } else {
            shot
        };
        let lines = recognize(&image, f).ok()?;
        lookup::spans_from_ocr(&lines, (cx - mx - left) as f32, (cy - my - top) as f32, &cjk_word)
    }

    /// 文字识别：每行的词和位置（换算回截图前的像素）。
    fn recognize(image: &image::RgbaImage, f: f32) -> windows::core::Result<Vec<Vec<OcrWord>>> {
        let mut bgra = image.as_raw().clone();
        for px in bgra.chunks_exact_mut(4) {
            px.swap(0, 2);
        }
        let writer = DataWriter::new()?;
        writer.WriteBytes(&bgra)?;
        let buffer = writer.DetachBuffer()?;
        let bitmap = SoftwareBitmap::CreateCopyFromBuffer(&buffer, BitmapPixelFormat::Bgra8, image.width() as i32, image.height() as i32)?;
        let engine = OcrEngine::TryCreateFromUserProfileLanguages()?;
        let result = engine.RecognizeAsync(&bitmap)?.get()?;
        let mut lines = vec![];
        for line in result.Lines()? {
            let mut words = vec![];
            for word in line.Words()? {
                let r = word.BoundingRect()?;
                words.push(OcrWord { text: word.Text()?.to_string(), rect: Rect { x: r.X / f, y: r.Y / f, w: r.Width / f, h: r.Height / f } });
            }
            lines.push(words);
        }
        Ok(lines)
    }

    /// 鼠标下的文字（文字识别时没有段落结构，上下文就用识别到的最大范围，由界面决定）。
    pub fn spans_at(x: i32, y: i32) -> Option<Pointed> {
        via_automation(x, y)
            .map(|(spans, passage)| Pointed { spans, passage, source: "uia" })
            .or_else(|| via_ocr(x, y).map(|spans| Pointed { spans, passage: None, source: "ocr" }))
    }

    /// 系统里有没有可用的文字识别语言（没有时提示用户去装语言包）。
    pub fn ocr_available() -> bool {
        OcrEngine::TryCreateFromUserProfileLanguages().is_ok()
    }
}

#[cfg(not(windows))]
mod imp {
    use super::{Pointed, Selection};
    pub fn selection() -> Selection {
        Selection::Unknown
    }
    pub fn foreground_is_terminal() -> bool {
        false
    }
    pub fn spans_at(_x: i32, _y: i32) -> Option<Pointed> {
        None
    }
    pub fn ocr_available() -> bool {
        true
    }
}

pub use imp::{foreground_is_terminal, ocr_available, selection, spans_at};
