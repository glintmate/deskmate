//! 双击 Ctrl 触发翻译（和 Mac 版的"双击左 Control"一样）。
//!
//! 系统快捷键接口（RegisterHotKey）只认"修饰键 + 普通键"，单独连按两下 Ctrl 只能自己装低级键盘钩子判断。
//! 规则：按下到松开要短（点按，不是按住），两次点按间隔要短，中间按了别的键、点了鼠标都作废，
//! 这样 Ctrl+C、Ctrl+点击之类的正常操作不会误触发。

// 只在 Windows 上用到（Mac 上编译只为跑测试）
#![cfg_attr(not(windows), allow(dead_code))]

/// 用哪个 Ctrl（设置里的取值）。
pub fn key_code(setting: &str) -> u32 {
    match setting {
        "leftCtrl" => 0xA2,  // VK_LCONTROL
        "rightCtrl" => 0xA3, // VK_RCONTROL
        _ => 0,
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Input {
    Down(u32),
    Up(u32),
    /// 其他按键或鼠标按下。
    Interrupt,
}

/// 双击检测（纯状态机，时间单位毫秒）。
#[derive(Default)]
pub struct Detector {
    down_at: Option<u32>,
    first_up_at: Option<u32>,
}

const MAX_PRESS: u32 = 300;
const MAX_GAP: u32 = 350;

impl Detector {
    /// 返回 true 表示刚完成一次双击。
    pub fn handle(&mut self, input: Input) -> bool {
        match input {
            Input::Interrupt => {
                *self = Self::default();
                false
            }
            Input::Down(t) => {
                // 按住不放时系统会重复发"按下"：只认第一次
                if self.down_at.is_some() {
                    return false;
                }
                if self.first_up_at.is_some_and(|up| t.wrapping_sub(up) > MAX_GAP) {
                    self.first_up_at = None;
                }
                self.down_at = Some(t);
                false
            }
            Input::Up(t) => {
                let Some(down) = self.down_at.take() else { return false };
                if t.wrapping_sub(down) > MAX_PRESS {
                    *self = Self::default();
                    return false;
                }
                if self.first_up_at.take().is_some() {
                    return true;
                }
                self.first_up_at = Some(t);
                false
            }
        }
    }
}

#[cfg(windows)]
mod imp {
    use super::{Detector, Input};
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::{Mutex, OnceLock};
    use windows::Win32::Foundation::{HINSTANCE, LPARAM, LRESULT, WPARAM};
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, GetMessageW, SetWindowsHookExW, KBDLLHOOKSTRUCT, MSG, WH_KEYBOARD_LL, WH_MOUSE_LL,
        WM_KEYDOWN, WM_KEYUP, WM_LBUTTONDOWN, WM_MBUTTONDOWN, WM_RBUTTONDOWN, WM_SYSKEYDOWN, WM_SYSKEYUP,
    };

    static TARGET: AtomicU32 = AtomicU32::new(0);
    static DETECTOR: Mutex<Detector> = Mutex::new(Detector { down_at: None, first_up_at: None });
    static ON_TAP: OnceLock<Box<dyn Fn() + Send + Sync>> = OnceLock::new();

    /// 改用哪个键（0 = 关闭）。
    pub fn set_key(vk: u32) {
        TARGET.store(vk, Ordering::Relaxed);
        if let Ok(mut d) = DETECTOR.lock() {
            d.handle(Input::Interrupt);
        }
    }

    fn feed(input: Input) {
        let fired = DETECTOR.lock().map(|mut d| d.handle(input)).unwrap_or(false);
        if fired {
            if let Some(cb) = ON_TAP.get() {
                cb();
            }
        }
    }

    unsafe extern "system" fn keyboard(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
        if code >= 0 {
            let k = unsafe { &*(lparam.0 as *const KBDLLHOOKSTRUCT) };
            let target = TARGET.load(Ordering::Relaxed);
            // 我们自己模拟的按键（取选中文字时发的 Ctrl+C，带 enigo 的标记）不算。
            // 其它程序模拟的按键要算：用 RustDesk、ToDesk、向日葵等远程控制时，按键都是这样送进来的。
            let ours = k.dwExtraInfo == enigo::EVENT_MARKER as usize;
            if target != 0 && !ours {
                let msg = wparam.0 as u32;
                let down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
                let up = msg == WM_KEYUP || msg == WM_SYSKEYUP;
                if k.vkCode == target {
                    if down {
                        feed(Input::Down(k.time));
                    } else if up {
                        feed(Input::Up(k.time));
                    }
                } else if down {
                    // 诊断：连按到一半被别的键打断（只在半途时记，平时打字不写日志）
                    if DETECTOR.lock().is_ok_and(|d| d.down_at.is_some() || d.first_up_at.is_some()) {
                        crate::diag::log(&format!("tap: interrupted by key {:#x}", k.vkCode));
                    }
                    feed(Input::Interrupt);
                }
            }
        }
        unsafe { CallNextHookEx(None, code, wparam, lparam) }
    }

    /// 我们自己的窗口在前台时，低级键盘钩子收不到按键（实测：弹窗拿着焦点时连按 Ctrl、Tab 都不进钩子），
    /// 所以弹窗页面把收到的按键转过来，喂给同一个检测器。时间用系统开机毫秒数，和钩子里的 k.time 同一个钟。
    pub fn feed_from_page(code: &str, down: bool) {
        let target = TARGET.load(Ordering::Relaxed);
        if target == 0 {
            return;
        }
        let vk = match code {
            "ControlLeft" => 0xA2,
            "ControlRight" => 0xA3,
            _ => 0,
        };
        let t = unsafe { windows::Win32::System::SystemInformation::GetTickCount() };
        if vk == target {
            feed(if down { Input::Down(t) } else { Input::Up(t) });
        } else if down {
            feed(Input::Interrupt);
        }
    }

    unsafe extern "system" fn mouse(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
        if code >= 0 && TARGET.load(Ordering::Relaxed) != 0 {
            let msg = wparam.0 as u32;
            if msg == WM_LBUTTONDOWN || msg == WM_RBUTTONDOWN || msg == WM_MBUTTONDOWN {
                if DETECTOR.lock().is_ok_and(|d| d.down_at.is_some() || d.first_up_at.is_some()) {
                    crate::diag::log("tap: interrupted by mouse button");
                }
                feed(Input::Interrupt);
            }
        }
        unsafe { CallNextHookEx(None, code, wparam, lparam) }
    }

    /// 装上键盘、鼠标钩子（单独的线程，带消息循环；钩子函数只做几次比较，不会拖慢输入）。
    pub fn start(vk: u32, on_tap: impl Fn() + Send + Sync + 'static) {
        set_key(vk);
        if ON_TAP.set(Box::new(on_tap)).is_err() {
            return;
        }
        std::thread::spawn(|| unsafe {
            let module = GetModuleHandleW(None).ok().map(|m| HINSTANCE(m.0));
            if let Err(e) = SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard), module, 0) {
                eprintln!("键盘钩子安装失败：{e}");
                return;
            }
            let _ = SetWindowsHookExW(WH_MOUSE_LL, Some(mouse), module, 0);
            let mut msg = MSG::default();
            while GetMessageW(&mut msg, None, 0, 0).as_bool() {}
        });
    }
}

#[cfg(not(windows))]
mod imp {
    pub fn set_key(_vk: u32) {}
    pub fn start(_vk: u32, _on_tap: impl Fn() + Send + Sync + 'static) {}
    pub fn feed_from_page(_code: &str, _down: bool) {}
}

pub use imp::{feed_from_page, set_key, start};

#[cfg(test)]
mod tests {
    use super::*;

    fn run(inputs: &[Input]) -> Vec<bool> {
        let mut d = Detector::default();
        inputs.iter().map(|i| d.handle(*i)).collect()
    }

    #[test]
    fn double_tap() {
        use Input::*;
        // 正常双击
        assert_eq!(run(&[Down(0), Up(80), Down(200), Up(260)]), [false, false, false, true]);
        // 按住不放的重复"按下"不影响
        assert_eq!(run(&[Down(0), Down(30), Up(80), Down(200), Down(230), Up(260)]).last(), Some(&true));
        // 第一次按太久：不算
        assert_eq!(run(&[Down(0), Up(500), Down(600), Up(650)]).last(), Some(&false));
        // 两次间隔太长：不算，但第二次可以作为新的第一次
        assert_eq!(run(&[Down(0), Up(50), Down(1000), Up(1050), Down(1100), Up(1150)]), [false, false, false, false, false, true]);
        // 中间按了别的键（Ctrl+C）：作废
        assert_eq!(run(&[Down(0), Up(80), Interrupt, Down(200), Up(260)]).last(), Some(&false));
        // 三连按只触发一次
        assert_eq!(run(&[Down(0), Up(50), Down(100), Up(150), Down(200), Up(250)]), [false, false, false, true, false, false]);
    }
}
