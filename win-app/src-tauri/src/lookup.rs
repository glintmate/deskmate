//! 取鼠标下的文字：词 → 所在的句子 → 所在的行 → 所在的段落（和 Mac 版一样，弹窗里按 Tab 切换）。
//!
//! 这里只有纯逻辑（不调系统接口，Mac 上也能跑测试）：
//! - 在一段上下文里按位置取词、句、段（辅助功能接口 UI Automation 给的是文字 + 光标位置）；
//! - 把文字识别（OCR）的结果按位置拼成行、段落，再找出鼠标下的词和句子。
//!
//! 位置一律按字符（`char`）算，不按字节。

// 取词只在 Windows 上调用（Mac 上编译只为跑测试）
#![cfg_attr(not(windows), allow(dead_code))]

use serde::Serialize;

#[derive(Serialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Scope {
    Word,
    Sentence,
    Line,
    Paragraph,
}

/// 一个范围取到的文字。
#[derive(Serialize, Clone, Debug, PartialEq, Eq)]
pub struct Span {
    pub scope: Scope,
    pub text: String,
}

/// 按 词 → 句 → 行 → 段 排好，去掉空的和与前一级相同的（Tab 切过去内容没变化没有意义）。
pub fn ordered(mut spans: Vec<Span>) -> Vec<Span> {
    let rank = |s: Scope| [Scope::Word, Scope::Sentence, Scope::Line, Scope::Paragraph].iter().position(|x| *x == s);
    spans.sort_by_key(|s| rank(s.scope));
    let mut out: Vec<Span> = vec![];
    for s in spans {
        let text = s.text.trim().to_string();
        if text.is_empty() || out.iter().any(|o| o.text == text) {
            continue;
        }
        out.push(Span { scope: s.scope, text });
    }
    out
}

pub fn is_cjk(c: char) -> bool {
    matches!(c as u32,
        0x3040..=0x30FF | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF |
        0xAC00..=0xD7AF | 0x1100..=0x11FF | 0x3130..=0x318F | 0x20000..=0x2FFFF)
}

/// 字母文字的"词内"字符：字母、数字，以及术语里常见的连接符（Node.js、C++、user_name、don't）。
fn is_term_char(c: char) -> bool {
    (c.is_alphabetic() && !is_cjk(c)) || c.is_numeric() || "-_.+#'’".contains(c)
}

/// 中文分词：给一段连续的中日韩文字和光标在里面的位置，返回词的范围。Windows 上用系统分词器。
pub type CjkWord<'a> = &'a dyn Fn(&str, usize) -> Option<(usize, usize)>;

/// `i` 处的词（范围）。落在空白或标点上返回 None。
pub fn term_at(chars: &[char], i: usize, cjk_word: CjkWord) -> Option<(usize, usize)> {
    let c = *chars.get(i)?;
    if is_cjk(c) {
        // 只取光标所在的那段连续中文（前后最多 20 个字）来分词
        let mut lo = i;
        while lo > 0 && i - lo < 20 && is_cjk(chars[lo - 1]) {
            lo -= 1;
        }
        let mut hi = i + 1;
        while hi < chars.len() && hi - i < 20 && is_cjk(chars[hi]) {
            hi += 1;
        }
        let run: String = chars[lo..hi].iter().collect();
        return Some(match cjk_word(&run, i - lo) {
            Some((s, e)) if s <= i - lo && i - lo < e && lo + e <= hi => (lo + s, lo + e),
            _ => (i, i + 1),
        });
    }
    if !(is_term_char(c) && (c.is_alphanumeric() || "+#".contains(c))) {
        return None;
    }
    let mut lo = i;
    while lo > 0 && is_term_char(chars[lo - 1]) {
        lo -= 1;
    }
    let mut hi = i + 1;
    while hi < chars.len() && is_term_char(chars[hi]) {
        hi += 1;
    }
    // 去掉首尾不属于词的连接符：句号、引号、横线；C++、C# 结尾的符号保留
    while lo < hi && "-_.'’+#".contains(chars[lo]) {
        lo += 1;
    }
    while hi > lo && "-_.'’".contains(chars[hi - 1]) {
        hi -= 1;
    }
    let core = chars[lo..hi].iter().position(|c| "+#".contains(*c)).map_or(hi, |p| lo + p);
    if core != hi && !((1..=2).contains(&(core - lo)) && chars[lo..core].iter().all(|c| c.is_alphabetic())) {
        hi = core;
    }
    (hi > lo && (lo..hi).contains(&i)).then_some((lo, hi))
}

/// 去掉首尾空白；全是空白返回 None。
fn trimmed(chars: &[char], (mut lo, mut hi): (usize, usize)) -> Option<(usize, usize)> {
    while lo < hi && chars[lo].is_whitespace() {
        lo += 1;
    }
    while hi > lo && chars[hi - 1].is_whitespace() {
        hi -= 1;
    }
    (hi > lo).then_some((lo, hi))
}

/// 句号后面这个词是缩写（e.g.、Mr.、J. K.），不算句子结束。
fn is_abbreviation(chars: &[char], dot: usize) -> bool {
    let mut lo = dot;
    while lo > 0 && (chars[lo - 1].is_alphabetic() || chars[lo - 1] == '.') {
        lo -= 1;
    }
    let word: String = chars[lo..dot].iter().collect::<String>().to_lowercase();
    if word.chars().count() == 1 && chars[lo].is_uppercase() {
        return true; // 人名缩写 J. K.
    }
    ["e.g", "i.e", "mr", "mrs", "ms", "dr", "vs", "etc", "fig", "no", "st", "jr", "sr", "inc", "ltd", "approx"].contains(&word.as_str())
}

/// `i` 处是不是句子结尾（返回句子结束的位置，包括后面跟着的引号、括号）。
fn sentence_end(chars: &[char], i: usize) -> Option<usize> {
    let c = chars[i];
    let closers = |mut j: usize| {
        while j < chars.len() && "\"'”’)）」』】".contains(chars[j]) {
            j += 1;
        }
        j
    };
    match c {
        '。' | '！' | '？' | '!' | '?' | '…' => Some(closers(i + 1)),
        '.' => {
            let after = closers(i + 1);
            // 3.14、Node.js、www.a.com：句号后面紧跟字母数字的不是句末
            if after < chars.len() && !chars[after].is_whitespace() {
                return None;
            }
            (!is_abbreviation(chars, i)).then_some(after)
        }
        _ => None,
    }
}

/// `offset` 所在的句子。
pub fn sentence_range(chars: &[char], offset: usize) -> Option<(usize, usize)> {
    if offset >= chars.len() {
        return None;
    }
    let mut start = 0;
    let mut i = 0;
    while i < chars.len() {
        // 换行也是句子边界（标题、列表项后面常常没有句号）
        let end = if chars[i] == '\n' || chars[i] == '\r' { Some(i + 1) } else { sentence_end(chars, i) };
        if let Some(end) = end {
            if offset < end {
                return trimmed(chars, (start, end));
            }
            start = end;
            i = end;
            continue;
        }
        i += 1;
    }
    trimmed(chars, (start, chars.len()))
}

/// `offset` 所在的一行（两个换行之间）。
pub fn line_range(chars: &[char], offset: usize) -> Option<(usize, usize)> {
    if offset >= chars.len() {
        return None;
    }
    let lo = chars[..offset].iter().rposition(|c| *c == '\n' || *c == '\r').map_or(0, |p| p + 1);
    let hi = chars[offset..].iter().position(|c| *c == '\n' || *c == '\r').map_or(chars.len(), |p| offset + p);
    trimmed(chars, (lo, hi))
}

fn text(chars: &[char], (lo, hi): (usize, usize)) -> String {
    chars[lo..hi].iter().collect()
}

/// 在一段上下文里取 词 / 句 / 段（辅助功能接口用）。上下文太长时只看光标前后各 1500 个字。
/// `line` 是系统给的"视觉行"（包括自动折行），没有时按换行切。
pub fn spans_in_context(context: &str, offset: usize, line: Option<String>, cjk_word: CjkWord) -> Option<Vec<Span>> {
    let all: Vec<char> = context.chars().collect();
    let lo = offset.saturating_sub(1500);
    let hi = (offset + 1500).min(all.len());
    let chars = &all[lo..hi];
    let offset = offset - lo;
    let word = term_at(chars, offset, cjk_word)?;
    let mut spans = vec![Span { scope: Scope::Word, text: text(chars, word) }];
    // 段落：换行之间（文本框里的一段）
    if let Some(p) = line_range(chars, offset) {
        spans.push(Span { scope: Scope::Paragraph, text: text(chars, p) });
    }
    if let Some(s) = sentence_range(chars, offset) {
        spans.push(Span { scope: Scope::Sentence, text: text(chars, s) });
    }
    let line = line.map(|l| l.trim().to_string()).filter(|l| !l.is_empty() && l.chars().count() <= 3000);
    if let Some(l) = line.or_else(|| line_range(chars, offset).map(|r| text(chars, r))) {
        spans.push(Span { scope: Scope::Line, text: l });
    }
    Some(ordered(spans))
}

/// 上下文最多多少字：三句话通常远小于这个数；超了（极长的句子）就不带前后句。
pub const PASSAGE_MAX: usize = 1500;

/// 上下文 = 目标所在的句子（选中跨了几句就是这几句），加上前一句和后一句。
/// `text` 是目标前后的原文（可以跨段：当前句在段首时，前一句在上一段末尾），`lo..hi` 是目标的字符范围。
/// 没有前后句时就是所在的句子本身（界面会判断它比目标大才带上）。
pub fn sentence_window(text: &str, lo: usize, hi: usize) -> Option<String> {
    let chars: Vec<char> = text.chars().collect();
    if lo >= hi || hi > chars.len() {
        return None;
    }
    let (start, _) = sentence_range(&chars, lo)?;
    let (_, end) = sentence_range(&chars, hi - 1)?;
    // 前一句：跳过当前句前面的空白，取那里的句子
    let before = chars[..start].iter().rposition(|c| !c.is_whitespace());
    let prev_start = before.and_then(|i| sentence_range(&chars, i)).map_or(start, |r| r.0);
    // 后一句：跳过当前句后面的空白
    let after = chars[end..].iter().position(|c| !c.is_whitespace()).map(|i| end + i);
    let next_end = after.and_then(|i| sentence_range(&chars, i)).map_or(end, |r| r.1);
    let window: String = chars[prev_start..next_end].iter().collect();
    if window.chars().count() <= PASSAGE_MAX {
        return Some(window);
    }
    let cur: String = chars[start..end].iter().collect();
    (cur.chars().count() <= PASSAGE_MAX).then_some(cur)
}

/// 选中文字时也能按 Tab 扩大范围：选中的 → 所在的句 → 所在的段（只列比前一个大的）。
/// `offset` 是选中内容在段落里的起点（字符位置）。
pub fn spans_for_selection(selection: &str, paragraph: &str, offset: usize) -> Vec<Span> {
    let sel = selection.trim();
    let mut spans = vec![Span { scope: Scope::Word, text: sel.to_string() }];
    let chars: Vec<char> = paragraph.chars().collect();
    let sel_len = selection.chars().count();
    if offset + sel_len > chars.len() || chars[offset..offset + sel_len].iter().collect::<String>() != selection {
        return spans; // 位置对不上（程序给的段落和选中内容不一致）：只翻译选中的
    }
    // 句子要把整个选中内容包进去：从选中开头所在句的起点，到选中结尾所在句的终点
    let start = sentence_range(&chars, offset).map(|r| r.0);
    let end = sentence_range(&chars, (offset + sel_len).saturating_sub(1)).map(|r| r.1);
    if let (Some(lo), Some(hi)) = (start, end) {
        let s = text(&chars, (lo, hi)).trim().to_string();
        if s.chars().count() > sel.chars().count() {
            spans.push(Span { scope: Scope::Sentence, text: s });
        }
    }
    let para = paragraph.trim();
    if para.chars().count() > spans.last().map_or(0, |s| s.text.chars().count()) {
        spans.push(Span { scope: Scope::Paragraph, text: para.to_string() });
    }
    spans
}

/// 把多行拼成一段：中日文之间不加空格，其余加一个空格；英文行尾连字符断开的词（gen- / eration）接回去。
/// 同时给出每行在结果里的起点（字符位置；空行为 None）。
pub fn join_lines(lines: &[String]) -> (String, Vec<Option<usize>>) {
    let mut out: Vec<char> = vec![];
    let mut starts = vec![];
    for line in lines {
        let t: Vec<char> = line.trim().chars().collect();
        let Some(&first) = t.first() else {
            starts.push(None);
            continue;
        };
        if let Some(&last) = out.last() {
            if !(is_cjk(last) && is_cjk(first)) {
                let n = out.len();
                if last == '-' && n >= 2 && out[n - 2].is_alphabetic() && first.is_lowercase() {
                    out.pop();
                } else {
                    out.push(' ');
                }
            }
        }
        starts.push(Some(out.len()));
        out.extend(t);
    }
    (out.into_iter().collect(), starts)
}

// ── 文字识别（OCR）结果 ──

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

impl Rect {
    fn right(&self) -> f32 {
        self.x + self.w
    }
    fn bottom(&self) -> f32 {
        self.y + self.h
    }
    fn union(&self, o: &Rect) -> Rect {
        let (x, y) = (self.x.min(o.x), self.y.min(o.y));
        Rect { x, y, w: self.right().max(o.right()) - x, h: self.bottom().max(o.bottom()) - y }
    }
}

/// 识别出的一个词（Windows 的文字识别按词给出位置；中文常常一个字一个"词"）。
pub struct OcrWord {
    pub text: String,
    pub rect: Rect,
}

/// 一行识别结果拼好的文字，以及每个词在里面的范围。
struct OcrLine {
    chars: Vec<char>,
    words: Vec<(usize, usize, Rect)>,
    rect: Rect,
}

fn assemble(words: &[OcrWord]) -> Option<OcrLine> {
    let mut chars: Vec<char> = vec![];
    let mut out = vec![];
    let mut rect: Option<Rect> = None;
    for w in words {
        let t: Vec<char> = w.text.trim().chars().collect();
        let Some(&first) = t.first() else { continue };
        if let Some(&last) = chars.last() {
            if !(is_cjk(last) && is_cjk(first)) {
                chars.push(' ');
            }
        }
        let start = chars.len();
        chars.extend(t);
        out.push((start, chars.len(), w.rect));
        rect = Some(rect.map_or(w.rect, |r| r.union(&w.rect)));
    }
    Some(OcrLine { chars, words: out, rect: rect? })
}

/// 从识别结果里取鼠标（`cx`, `cy`，和识别坐标同一套像素）下的 词 / 句 / 行 / 段。
pub fn spans_from_ocr(lines: &[Vec<OcrWord>], cx: f32, cy: f32, cjk_word: CjkWord) -> Option<Vec<Span>> {
    let lines: Vec<OcrLine> = lines.iter().filter_map(|l| assemble(l)).collect();
    // 鼠标所在的行（上下留一点余量）
    let li = lines.iter().position(|l| {
        let pad = l.rect.h * 0.2;
        cy >= l.rect.y - pad && cy <= l.rect.bottom() + pad && cx >= l.rect.x - l.rect.h && cx <= l.rect.right() + l.rect.h
    })?;
    let line = &lines[li];
    // 鼠标落在哪个词上；不在任何词上时，只接受离得很近的（否则是在空白处）
    let tolerance = (line.rect.h * 0.25).max(3.0);
    let (ws, we, r) = line
        .words
        .iter()
        .map(|w| (w, if cx < w.2.x { w.2.x - cx } else if cx > w.2.right() { cx - w.2.right() } else { 0.0 }))
        .filter(|(_, d)| *d <= tolerance)
        .min_by(|a, b| a.1.total_cmp(&b.1))
        .map(|(w, _)| *w)?;
    // 一个"词"里有几个字时，按鼠标在框里的横向比例估计是第几个字
    let n = we - ws;
    let k = if r.w > 0.0 { (((cx - r.x) / r.w * n as f32) as isize).clamp(0, n as isize - 1) as usize } else { 0 };
    let hit = ws + k;
    let word = term_at(&line.chars, hit, cjk_word)?;
    let mut spans = vec![
        Span { scope: Scope::Word, text: text(&line.chars, word) },
        Span { scope: Scope::Line, text: line.chars.iter().collect() },
    ];

    // 段落：同一栏（和当前行水平方向有足够重叠）、上下紧挨着（空隙小于一个行高）的行
    let mut column: Vec<usize> = (0..lines.len())
        .filter(|&j| {
            let b = &lines[j].rect;
            let overlap = b.right().min(line.rect.right()) - b.x.max(line.rect.x);
            overlap > 0.3 * b.w.min(line.rect.w)
        })
        .collect();
    column.sort_by(|a, b| lines[*a].rect.y.total_cmp(&lines[*b].rect.y));
    let idx = column.iter().position(|&j| j == li)?;
    let (mut lo, mut hi) = (idx, idx);
    let gap = line.rect.h;
    while lo > 0 && lines[column[lo]].rect.y - lines[column[lo - 1]].rect.bottom() < gap {
        lo -= 1;
    }
    while hi + 1 < column.len() && lines[column[hi + 1]].rect.y - lines[column[hi]].rect.bottom() < gap {
        hi += 1;
    }
    let block: Vec<String> = column[lo..=hi].iter().map(|&j| lines[j].chars.iter().collect()).collect();
    let (joined, starts) = join_lines(&block);
    spans.push(Span { scope: Scope::Paragraph, text: joined.clone() });
    // 句子在段落里找
    let first_non_space = line.chars.iter().position(|c| !c.is_whitespace()).unwrap_or(0);
    if let Some(start) = starts[idx - lo] {
        let joined_chars: Vec<char> = joined.chars().collect();
        let offset = (start + hit.saturating_sub(first_non_space)).min(joined_chars.len().saturating_sub(1));
        if let Some(s) = sentence_range(&joined_chars, offset) {
            spans.push(Span { scope: Scope::Sentence, text: text(&joined_chars, s) });
        }
    }
    Some(ordered(spans))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn no_cjk(_: &str, _: usize) -> Option<(usize, usize)> {
        None
    }
    /// 测试用的"分词器"：两个字一个词。
    fn pairs(_: &str, i: usize) -> Option<(usize, usize)> {
        Some((i / 2 * 2, i / 2 * 2 + 2))
    }

    fn term(s: &str, i: usize) -> Option<String> {
        let c: Vec<char> = s.chars().collect();
        term_at(&c, i, &no_cjk).map(|r| text(&c, r))
    }

    #[test]
    fn terms() {
        assert_eq!(term("Use Node.js today.", 6).as_deref(), Some("Node.js"));
        assert_eq!(term("written in C++ and C#.", 12).as_deref(), Some("C++"));
        assert_eq!(term("written in C++ and C#.", 19).as_deref(), Some("C#"));
        assert_eq!(term("the end.", 5).as_deref(), Some("end"));
        assert_eq!(term("call get_user_name()", 10).as_deref(), Some("get_user_name"));
        assert_eq!(term("a  b", 1), None); // 空白
        assert_eq!(term("(RAG)", 0), None); // 括号
        assert_eq!(term("(RAG)", 2).as_deref(), Some("RAG"));
        let c: Vec<char> = "用户界面".chars().collect();
        assert_eq!(term_at(&c, 3, &pairs).map(|r| text(&c, r)).as_deref(), Some("界面"));
        assert_eq!(term_at(&c, 3, &no_cjk).map(|r| text(&c, r)).as_deref(), Some("面"));
    }

    fn sentence(s: &str, i: usize) -> Option<String> {
        let c: Vec<char> = s.chars().collect();
        sentence_range(&c, i).map(|r| text(&c, r))
    }

    #[test]
    fn sentences() {
        let s = "First one. Second e.g. this, version 3.14 of Node.js! Third?";
        assert_eq!(sentence(s, 2).as_deref(), Some("First one."));
        assert_eq!(sentence(s, 15).as_deref(), Some("Second e.g. this, version 3.14 of Node.js!"));
        assert_eq!(sentence(s, s.len() - 2).as_deref(), Some("Third?"));
        assert_eq!(sentence("他说：“好。”然后走了。", 9).as_deref(), Some("然后走了。"));
        assert_eq!(sentence("他说：“好。”然后走了。", 1).as_deref(), Some("他说：“好。”"));
        assert_eq!(sentence("Dr. Smith arrived. Then", 1).as_deref(), Some("Dr. Smith arrived."));
    }

    #[test]
    fn context() {
        let ctx = "Title\nThe quick brown fox jumps. It was\nfast.\n\nNext";
        let off = ctx.find("brown").unwrap();
        let spans = spans_in_context(ctx, off, None, &no_cjk).unwrap();
        let get = |s: Scope| spans.iter().find(|x| x.scope == s).map(|x| x.text.as_str());
        assert_eq!(get(Scope::Word), Some("brown"));
        assert_eq!(get(Scope::Sentence), Some("The quick brown fox jumps."));
        // 段落按换行切，和行一样时只留一个（不重复列出）
        assert_eq!(get(Scope::Line), Some("The quick brown fox jumps. It was"));
        assert_eq!(get(Scope::Paragraph), None);
        assert_eq!(spans.len(), 3);
        // 系统给了视觉行时用它
        let spans = spans_in_context(ctx, off, Some("quick brown fox".into()), &no_cjk).unwrap();
        assert_eq!(spans.iter().find(|x| x.scope == Scope::Line).unwrap().text, "quick brown fox");
    }

    #[test]
    fn joins() {
        let lines: Vec<String> = ["This is gen-", "eration two", "", "中文", "继续"].iter().map(|s| s.to_string()).collect();
        let (t, starts) = join_lines(&lines);
        assert_eq!(t, "This is generation two 中文继续");
        assert_eq!(starts, vec![Some(0), Some(11), None, Some(23), Some(25)]);
    }

    fn w(text: &str, x: f32, y: f32, width: f32) -> OcrWord {
        OcrWord { text: text.into(), rect: Rect { x, y, w: width, h: 20.0 } }
    }

    #[test]
    fn ocr() {
        // 两段：第一段两行，隔一大段空白后是第二段；右边另有一栏
        let lines = vec![
            vec![w("The", 10.0, 10.0, 30.0), w("quick", 45.0, 10.0, 50.0), w("brown.", 100.0, 10.0, 60.0), w("Fox", 165.0, 10.0, 30.0)],
            vec![w("jumps", 10.0, 34.0, 50.0), w("high.", 65.0, 34.0, 50.0)],
            vec![w("Other", 10.0, 100.0, 50.0), w("para", 65.0, 100.0, 40.0)],
            vec![w("Side", 600.0, 34.0, 40.0)],
        ];
        let spans = spans_from_ocr(&lines, 70.0, 20.0, &no_cjk).unwrap();
        let get = |s: Scope| spans.iter().find(|x| x.scope == s).map(|x| x.text.as_str());
        assert_eq!(get(Scope::Word), Some("quick"));
        assert_eq!(get(Scope::Sentence), Some("The quick brown."));
        assert_eq!(get(Scope::Line), Some("The quick brown. Fox"));
        assert_eq!(get(Scope::Paragraph), Some("The quick brown. Fox jumps high."));
        // 第二行的词，句子跨行
        let spans = spans_from_ocr(&lines, 20.0, 44.0, &no_cjk).unwrap();
        assert_eq!(spans[0].text, "jumps");
        assert_eq!(spans.iter().find(|x| x.scope == Scope::Sentence).unwrap().text, "Fox jumps high.");
        // 空白处、远离文字：不取
        assert!(spans_from_ocr(&lines, 400.0, 20.0, &no_cjk).is_none());
        assert!(spans_from_ocr(&lines, 70.0, 70.0, &no_cjk).is_none());
        // 中文一个字一个"词"：拼起来不加空格，再交给分词
        let zh = vec![vec![w("用", 10.0, 10.0, 20.0), w("户", 30.0, 10.0, 20.0), w("界", 50.0, 10.0, 20.0), w("面", 70.0, 10.0, 20.0)]];
        let spans = spans_from_ocr(&zh, 75.0, 20.0, &pairs).unwrap();
        assert_eq!(spans[0].text, "界面");
        // 没有句号：句、行、段都是"用户界面"，只列一次（排在前面的"句"）
        assert_eq!(spans.len(), 2);
        assert_eq!(spans[1], Span { scope: Scope::Sentence, text: "用户界面".into() });
    }

    #[test]
    fn sentence_window_takes_one_sentence_each_side() {
        let t = "One. Two has kernel here. Three. Four.";
        let k = t.find("kernel").unwrap();
        assert_eq!(sentence_window(t, k, k + 6).as_deref(), Some("One. Two has kernel here. Three."));
        // 第一句：没有前一句
        assert_eq!(sentence_window(t, 0, 3).as_deref(), Some("One. Two has kernel here."));
        // 跨段：当前句在段首，前一句在上一段末尾
        let t = "Para one ends here.\n\nKernel starts this one. Next.";
        assert_eq!(sentence_window(t, 21, 27).as_deref(), Some("Para one ends here.\n\nKernel starts this one. Next."));
        // 选中跨两句：两句都算当前，再各加一句
        let t = "A. B c. D e. F.";
        assert_eq!(sentence_window(t, 3, 10).as_deref(), Some("A. B c. D e. F."));
        // 中文
        let t = "第一句。用户界面的响应速度直接影响体验。第三句。第四句。";
        let k = t.chars().position(|c| c == '用').unwrap();
        assert_eq!(sentence_window(t, k, k + 4).as_deref(), Some("第一句。用户界面的响应速度直接影响体验。第三句。"));
        // 极长：只留当前句
        let long = format!("{}. Kernel. {}.", "x".repeat(2000), "y".repeat(10));
        let k = long.find("Kernel").unwrap();
        assert_eq!(sentence_window(&long, k, k + 6).as_deref(), Some("Kernel."));
    }

    #[test]
    fn selection_spans() {
        let para = "Transformers rely on self-attention. Each attention head learns a relation. The end.";
        let off = para.find("attention head").unwrap();
        let spans = spans_for_selection("attention head", para, off);
        assert_eq!(spans[0].text, "attention head");
        assert_eq!(spans[1], Span { scope: Scope::Sentence, text: "Each attention head learns a relation.".into() });
        assert_eq!(spans[2].scope, Scope::Paragraph);
        // 选中的就是整段：只有一个
        assert_eq!(spans_for_selection(para, para, 0).len(), 1);
        // 位置对不上：只翻选中的
        assert_eq!(spans_for_selection("attention head", para, 0).len(), 1);
        // 中文
        let zh = "用户界面的响应速度直接影响体验。第二句。";
        let spans = spans_for_selection("用户界面", zh, 0);
        assert_eq!(spans[1].text, "用户界面的响应速度直接影响体验。");
    }
}
