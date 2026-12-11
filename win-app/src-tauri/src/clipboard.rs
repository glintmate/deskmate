//! 剪贴板历史：后台每 0.6 秒看一次剪贴板，新的文字 / 图片加密后存到本机。
//!
//! - 加密：AES-256-GCM，密钥放系统凭据库（Windows 凭据管理器 / macOS 钥匙串）；读不到时退回本机密钥文件
//! - 隐私：Windows 上密码管理器标记为"不要记录"的内容（ExcludeClipboardContentFromMonitorProcessing 等）直接跳过
//! - 本 App 自己写剪贴板（粘贴历史、复制截图）时不再记录一遍

use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes256Gcm, Key, Nonce};
use base64::Engine;
use chrono::{DateTime, Utc};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::path::PathBuf;
use uuid::Uuid;

#[cfg_attr(not(windows), allow(dead_code))]
const KEY_SERVICE: &str = "com.soket.wodegongju.clipboard";
#[cfg_attr(not(windows), allow(dead_code))]
const KEY_ACCOUNT: &str = "history-key";
/// 单条文字最长保存多少字符（超长的截断，避免一次复制几十 MB 文本撑爆历史）。
const MAX_TEXT_CHARS: usize = 200_000;
/// 图片总共最多占多少空间（加密后的文件大小）。
const MAX_IMAGE_BYTES: u64 = 500 * 1024 * 1024;
/// 图片最大边长（更大的按比例缩小后再存）。
const MAX_IMAGE_SIDE: u32 = 4096;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ItemKind {
    Text,
    Image,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipItem {
    pub id: Uuid,
    pub kind: ItemKind,
    /// 文字内容；图片为空。
    #[serde(default)]
    pub text: String,
    /// 图片里识别出的文字（用来搜索）。
    #[serde(default)]
    pub ocr_text: Option<String>,
    #[serde(default)]
    pub width: u32,
    #[serde(default)]
    pub height: u32,
    pub hash: String,
    pub created_at: DateTime<Utc>,
    #[serde(default)]
    pub pinned: bool,
}

pub struct ClipboardStore {
    dir: PathBuf,
    cipher: Aes256Gcm,
    pub items: Vec<ClipItem>,
}

/// 读或创建加密密钥：先凭据库，不行再用本机文件（仅当前用户可读的应用数据目录）。
fn load_key(dir: &PathBuf) -> [u8; 32] {
    let decode = |s: &str| -> Option<[u8; 32]> {
        let v = base64::engine::general_purpose::STANDARD.decode(s.trim()).ok()?;
        v.try_into().ok()
    };
    let file = dir.join("key.bin");
    if let Some(k) = std::fs::read_to_string(&file).ok().and_then(|s| decode(&s)) {
        return k; // 之前已退回文件：保持一致，避免历史打不开
    }
    // 只在 Windows 用凭据管理器（不会弹窗）。macOS 上调试版每次重编签名都会变，钥匙串会弹窗卡住启动，
    // 而这个程序在 Mac 上只用于开发调试（正式 Mac 版是 Swift 写的），所以直接用文件。
    #[cfg(windows)]
    if let Ok(entry) = keyring::Entry::new(KEY_SERVICE, KEY_ACCOUNT) {
        if let Some(k) = entry.get_password().ok().and_then(|s| decode(&s)) {
            return k;
        }
        let mut fresh = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut fresh);
        if entry.set_password(&base64::engine::general_purpose::STANDARD.encode(fresh)).is_ok() {
            return fresh;
        }
    }
    let mut fresh = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut fresh);
    let _ = std::fs::create_dir_all(dir);
    let _ = std::fs::write(&file, base64::engine::general_purpose::STANDARD.encode(fresh));
    fresh
}

impl ClipboardStore {
    pub fn open(dir: PathBuf) -> Self {
        let key = load_key(&dir);
        let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(&key));
        let mut s = Self { dir, cipher, items: vec![] };
        s.items = s.read_index();
        s
    }

    fn encrypt(&self, plain: &[u8]) -> Vec<u8> {
        let mut nonce = [0u8; 12];
        rand::thread_rng().fill_bytes(&mut nonce);
        let mut out = vec![1u8]; // 格式版本
        out.extend_from_slice(&nonce);
        out.extend(self.cipher.encrypt(Nonce::from_slice(&nonce), plain).unwrap_or_default());
        out
    }

    fn decrypt(&self, data: &[u8]) -> Option<Vec<u8>> {
        if data.len() < 13 || data[0] != 1 {
            return None;
        }
        self.cipher.decrypt(Nonce::from_slice(&data[1..13]), &data[13..]).ok()
    }

    fn index_path(&self) -> PathBuf {
        self.dir.join("index.bin")
    }

    fn image_path(&self, id: Uuid) -> PathBuf {
        self.dir.join("images").join(format!("{id}.bin"))
    }

    fn read_index(&self) -> Vec<ClipItem> {
        std::fs::read(self.index_path())
            .ok()
            .and_then(|d| self.decrypt(&d))
            .and_then(|p| serde_json::from_slice(&p).ok())
            .unwrap_or_default()
    }

    fn save_index(&self) {
        let _ = std::fs::create_dir_all(&self.dir);
        if let Ok(json) = serde_json::to_vec(&self.items) {
            let tmp = self.index_path().with_extension("tmp");
            if std::fs::write(&tmp, self.encrypt(&json)).is_ok() {
                let _ = std::fs::rename(&tmp, self.index_path());
            }
        }
    }

    /// 新复制的文字。和最近一条相同时只把它移到最前。
    pub fn add_text(&mut self, text: &str) -> bool {
        let text: String = text.chars().take(MAX_TEXT_CHARS).collect();
        if text.trim().is_empty() {
            return false;
        }
        let hash = hex(&Sha256::digest(text.as_bytes()));
        if self.bump(&hash) {
            return true;
        }
        self.items.insert(0, ClipItem {
            id: Uuid::new_v4(),
            kind: ItemKind::Text,
            text,
            ocr_text: None,
            width: 0,
            height: 0,
            hash,
            created_at: Utc::now(),
            pinned: false,
        });
        self.save_index();
        true
    }

    /// 新复制的图片（RGBA）。返回新条目的 id（重复的返回 None）。
    pub fn add_image(&mut self, width: u32, height: u32, rgba: &[u8]) -> Option<Uuid> {
        let hash = hex(&Sha256::digest(rgba));
        if self.bump(&hash) {
            return None;
        }
        let png = encode_png(width, height, rgba)?;
        let id = Uuid::new_v4();
        let path = self.image_path(id);
        let _ = std::fs::create_dir_all(path.parent()?);
        std::fs::write(&path, self.encrypt(&png)).ok()?;
        self.items.insert(0, ClipItem {
            id,
            kind: ItemKind::Image,
            text: String::new(),
            ocr_text: None,
            width,
            height,
            hash,
            created_at: Utc::now(),
            pinned: false,
        });
        self.save_index();
        Some(id)
    }

    fn bump(&mut self, hash: &str) -> bool {
        let Some(i) = self.items.iter().position(|it| it.hash == hash) else { return false };
        let mut item = self.items.remove(i);
        item.created_at = Utc::now();
        self.items.insert(0, item);
        self.save_index();
        true
    }

    pub fn set_ocr(&mut self, id: Uuid, text: String) {
        if let Some(it) = self.items.iter_mut().find(|it| it.id == id) {
            it.ocr_text = Some(text);
            self.save_index();
        }
    }

    pub fn image_png(&self, id: Uuid) -> Option<Vec<u8>> {
        self.decrypt(&std::fs::read(self.image_path(id)).ok()?)
    }

    pub fn set_pinned(&mut self, id: Uuid, pinned: bool) {
        if let Some(it) = self.items.iter_mut().find(|it| it.id == id) {
            it.pinned = pinned;
            self.save_index();
        }
    }

    pub fn delete(&mut self, id: Uuid) {
        self.items.retain(|it| it.id != id);
        let _ = std::fs::remove_file(self.image_path(id));
        self.save_index();
    }

    pub fn clear(&mut self) {
        self.items.retain(|it| it.pinned);
        let keep: Vec<Uuid> = self.items.iter().map(|it| it.id).collect();
        if let Ok(rd) = std::fs::read_dir(self.dir.join("images")) {
            for e in rd.flatten() {
                let name = e.file_name().to_string_lossy().trim_end_matches(".bin").to_string();
                if !keep.iter().any(|id| id.to_string() == name) {
                    let _ = std::fs::remove_file(e.path());
                }
            }
        }
        self.save_index();
    }

    /// 按保留天数、条数上限、图片总空间清理（置顶的不删；从最旧的开始删）。
    pub fn prune(&mut self, retention_days: u32, max_items: usize) {
        self.prune_by_age_and_count(retention_days, max_items);
        // 图片总空间上限：从最旧的、没置顶的图片开始删
        let mut total: u64 = self
            .items
            .iter()
            .filter(|it| it.kind == ItemKind::Image)
            .filter_map(|it| std::fs::metadata(self.image_path(it.id)).ok().map(|m| m.len()))
            .sum();
        let mut removed = vec![];
        for it in self.items.iter().rev() {
            if total <= MAX_IMAGE_BYTES {
                break;
            }
            if it.kind == ItemKind::Image && !it.pinned {
                total = total.saturating_sub(std::fs::metadata(self.image_path(it.id)).map(|m| m.len()).unwrap_or(0));
                removed.push(it.id);
            }
        }
        if !removed.is_empty() {
            for id in &removed {
                let _ = std::fs::remove_file(self.image_path(*id));
            }
            self.items.retain(|it| !removed.contains(&it.id));
            self.save_index();
        }
    }

    fn prune_by_age_and_count(&mut self, retention_days: u32, max_items: usize) {
        let cutoff = Utc::now() - chrono::Duration::days(retention_days as i64);
        let mut removed = vec![];
        let mut kept = 0usize;
        self.items.retain(|it| {
            let too_old = retention_days > 0 && it.created_at < cutoff;
            let keep = it.pinned || (!too_old && kept < max_items);
            if keep && !it.pinned {
                kept += 1;
            }
            if !keep {
                removed.push(it.id);
            }
            keep
        });
        for id in &removed {
            let _ = std::fs::remove_file(self.image_path(*id));
        }
        if !removed.is_empty() {
            self.save_index();
        }
    }

    /// 搜索：文字、图片识别出的文字；置顶的在前。
    pub fn search(&self, query: &str) -> Vec<ClipItem> {
        let q = query.trim().to_lowercase();
        let found: Vec<&ClipItem> = self
            .items
            .iter()
            .filter(|it| {
                q.is_empty()
                    || it.text.to_lowercase().contains(&q)
                    || it.ocr_text.as_deref().is_some_and(|t| t.to_lowercase().contains(&q))
            })
            .collect();
        found.iter().filter(|it| it.pinned).chain(found.iter().filter(|it| !it.pinned)).map(|it| (*it).clone()).collect()
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn encode_png(width: u32, height: u32, rgba: &[u8]) -> Option<Vec<u8>> {
    let img = image::RgbaImage::from_raw(width, height, rgba.to_vec())?;
    let img = if width.max(height) > MAX_IMAGE_SIDE {
        let scale = MAX_IMAGE_SIDE as f32 / width.max(height) as f32;
        image::imageops::resize(
            &img,
            (width as f32 * scale) as u32,
            (height as f32 * scale) as u32,
            image::imageops::FilterType::Triangle,
        )
    } else {
        img
    };
    let mut out = std::io::Cursor::new(Vec::new());
    img.write_to(&mut out, image::ImageFormat::Png).ok()?;
    Some(out.into_inner())
}

/// 这些程序复制的内容一律不记录（即使它们没有设置"不要记录"标记）。比较的是 exe 文件名（小写）。
#[cfg_attr(not(windows), allow(dead_code))]
const PASSWORD_MANAGERS: [&str; 12] = [
    "keepass.exe", "keepassxc.exe", "1password.exe", "bitwarden.exe", "dashlane.exe", "lastpass.exe",
    "enpass.exe", "roboform.exe", "nordpass.exe", "keeper.exe", "proton pass.exe", "passwordsafe.exe",
];

/// 剪贴板当前内容来自哪个程序（exe 文件名，小写）。
#[cfg(windows)]
fn clipboard_owner_exe() -> Option<String> {
    use windows::core::PWSTR;
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::DataExchange::GetClipboardOwner;
    use windows::Win32::System::Threading::{OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION};
    use windows::Win32::UI::WindowsAndMessaging::GetWindowThreadProcessId;
    unsafe {
        let hwnd = GetClipboardOwner().ok()?;
        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        if pid == 0 {
            return None;
        }
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut buf = [0u16; 1024];
        let mut len = buf.len() as u32;
        let ok = QueryFullProcessImageNameW(process, PROCESS_NAME_WIN32, PWSTR(buf.as_mut_ptr()), &mut len).is_ok();
        let _ = CloseHandle(process);
        if !ok {
            return None;
        }
        let path = String::from_utf16_lossy(&buf[..len as usize]);
        path.rsplit(['\\', '/']).next().map(|n| n.to_lowercase())
    }
}

/// 当前剪贴板内容是否不该记录：来源程序标记了"不要记录"，或者来源是密码管理器。只在 Windows 上判断。
#[cfg(windows)]
pub fn excluded_from_history() -> bool {
    if clipboard_owner_exe().is_some_and(|exe| PASSWORD_MANAGERS.contains(&exe.as_str())) {
        return true;
    }
    use windows::core::w;
    use windows::Win32::System::DataExchange::{IsClipboardFormatAvailable, RegisterClipboardFormatW};
    unsafe {
        for name in [
            w!("ExcludeClipboardContentFromMonitorProcessing"),
            w!("CanIncludeInClipboardHistory"),
            w!("Clipboard Viewer Ignore"),
        ] {
            let fmt = RegisterClipboardFormatW(name);
            if fmt != 0 && IsClipboardFormatAvailable(fmt).is_ok() {
                return true;
            }
        }
    }
    false
}

#[cfg(not(windows))]
pub fn excluded_from_history() -> bool {
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encrypted_roundtrip_dedup_prune() {
        let dir = std::env::temp_dir().join(format!("clip-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        // 测试里不碰系统凭据库：先放好文件密钥
        std::fs::write(dir.join("key.bin"), base64::engine::general_purpose::STANDARD.encode([7u8; 32])).unwrap();
        let mut s = ClipboardStore::open(dir.clone());
        assert!(s.add_text("secret 密码"));
        assert!(s.add_text("second"));
        assert!(s.add_text("secret 密码")); // 重复：移到最前，不新增
        assert_eq!(s.items.len(), 2);
        assert_eq!(s.items[0].text, "secret 密码");
        let raw = std::fs::read(dir.join("index.bin")).unwrap();
        assert!(!String::from_utf8_lossy(&raw).contains("secret")); // 磁盘上是密文
        let id = s.add_image(2, 2, &[255u8; 16]).unwrap();
        assert!(s.image_png(id).unwrap().starts_with(b"\x89PNG"));
        let reopened = ClipboardStore::open(dir.clone());
        assert_eq!(reopened.items.len(), 3);
        assert_eq!(reopened.search("SECOND").len(), 1);
        let mut s = reopened;
        s.set_pinned(s.items[2].id, true);
        s.prune(30, 1);
        assert_eq!(s.items.len(), 2); // 1 条普通 + 1 条置顶
        let _ = std::fs::remove_dir_all(dir);
    }
}
