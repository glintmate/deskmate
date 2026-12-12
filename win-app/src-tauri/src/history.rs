//! 追问历史：一个 JSON 文件，在当前用户的应用数据目录里。最新的在前。对应 Mac 版 ChatHistoryStore。

use crate::chat::{ChatCompaction, ChatSession};
use chrono::Utc;
use std::path::PathBuf;
use uuid::Uuid;

pub const MAX_SESSIONS: usize = 500;

pub struct HistoryStore {
    path: PathBuf,
    pub sessions: Vec<ChatSession>,
}

impl HistoryStore {
    pub fn open(path: PathBuf) -> Self {
        let mut s = Self { path, sessions: vec![] };
        s.load();
        s
    }

    pub fn load(&mut self) {
        self.sessions = std::fs::read(&self.path)
            .ok()
            .and_then(|d| serde_json::from_slice::<Vec<ChatSession>>(&d).ok())
            .unwrap_or_default();
        self.sessions.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    }

    /// 新增或更新（按 id），更新时间设为现在并移到最前；超出上限删最旧的、没置顶的。
    pub fn upsert(&mut self, mut session: ChatSession) {
        session.updated_at = Utc::now();
        self.sessions.retain(|s| s.id != session.id);
        self.sessions.insert(0, session);
        while self.sessions.len() > MAX_SESSIONS {
            match self.sessions.iter().rposition(|s| !s.is_pinned()) {
                Some(i) => {
                    self.sessions.remove(i);
                }
                None => break,
            }
        }
        self.save();
    }

    fn modify(&mut self, id: Uuid, change: impl FnOnce(&mut ChatSession)) {
        if let Some(s) = self.sessions.iter_mut().find(|s| s.id == id) {
            change(s);
            self.save();
        }
    }

    pub fn set_topic(&mut self, id: Uuid, topic: String) {
        self.modify(id, |s| s.topic = Some(topic));
    }

    pub fn set_pinned(&mut self, id: Uuid, pinned: bool) {
        self.modify(id, |s| s.pinned = pinned.then_some(true));
    }

    pub fn set_compaction(&mut self, id: Uuid, c: Option<ChatCompaction>) {
        self.modify(id, |s| s.compaction = c);
    }

    pub fn delete(&mut self, id: Uuid) {
        self.sessions.retain(|s| s.id != id);
        self.save();
    }

    pub fn clear(&mut self) {
        self.sessions.clear();
        let _ = std::fs::remove_file(&self.path);
    }

    /// 搜索结果：置顶的在前，其余按更新时间从新到旧。
    pub fn search(&self, query: &str) -> Vec<&ChatSession> {
        let found: Vec<&ChatSession> = self.sessions.iter().filter(|s| s.matches(query)).collect();
        found.iter().filter(|s| s.is_pinned()).chain(found.iter().filter(|s| !s.is_pinned())).copied().collect()
    }

    pub fn get(&self, id: Uuid) -> Option<&ChatSession> {
        self.sessions.iter().find(|s| s.id == id)
    }

    fn save(&self) {
        if let Some(dir) = self.path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        if let Ok(data) = serde_json::to_vec(&self.sessions) {
            // 先写临时文件再改名：写到一半断电也不会把历史写坏
            let tmp = self.path.with_extension("json.tmp");
            if std::fs::write(&tmp, data).is_ok() {
                let _ = std::fs::rename(&tmp, &self.path);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::chat::ChatMessage;

    fn session(sel: &str) -> ChatSession {
        let now = Utc::now();
        ChatSession {
            id: Uuid::new_v4(),
            created_at: now,
            updated_at: now,
            selection: sel.into(),
            translation: None,
            context: None,
            source_language: "en".into(),
            target_language: "zh-Hans".into(),
            model: "m".into(),
            messages: vec![ChatMessage::user("q")],
            topic: None,
            pinned: None,
            compaction: None,
        }
    }

    #[test]
    fn pinned_first_and_persisted() {
        let dir = std::env::temp_dir().join(format!("hist-{}", Uuid::new_v4()));
        let path = dir.join("history.json");
        let mut store = HistoryStore::open(path.clone());
        let a = session("a");
        let b = session("b");
        store.upsert(a.clone());
        store.upsert(b.clone());
        store.set_pinned(a.id, true);
        let ids: Vec<Uuid> = store.search("").iter().map(|s| s.id).collect();
        assert_eq!(ids, vec![a.id, b.id]);
        let reopened = HistoryStore::open(path);
        assert!(reopened.get(a.id).unwrap().is_pinned());
        let _ = std::fs::remove_dir_all(dir);
    }
}
