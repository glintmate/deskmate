//! 诊断日志：记下每次取词翻译走了哪条路、取到哪些范围、花了多久，方便排查"为什么没取到 / 为什么慢"。
//! 不记原文内容，只记长度。文件在数据目录的 diag.log，超过 1 MB 从头写。

use std::io::Write;
use std::path::PathBuf;
use std::sync::OnceLock;

static PATH: OnceLock<PathBuf> = OnceLock::new();
const MAX_BYTES: u64 = 1024 * 1024;

pub fn init(path: PathBuf) {
    let _ = PATH.set(path);
}

pub fn log(line: &str) {
    let Some(path) = PATH.get() else { return };
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let too_big = std::fs::metadata(path).map(|m| m.len() > MAX_BYTES).unwrap_or(false);
    let file = std::fs::OpenOptions::new().create(true).write(true).append(!too_big).truncate(too_big).open(path);
    if let Ok(mut f) = file {
        let _ = writeln!(f, "{} {line}", chrono::Local::now().format("%Y-%m-%d %H:%M:%S%.3f"));
    }
}
