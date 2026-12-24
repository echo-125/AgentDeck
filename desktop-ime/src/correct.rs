//! Deterministic post-ASR term correction.
//!
//! Rules are explicit rather than model-driven so that comparing two ASR
//! models stays reproducible: the same transcript always yields the same text.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TermRule {
    /// Literal text to find, matched case-insensitively on word boundaries.
    pub from: String,
    /// Replacement text, inserted verbatim.
    pub to: String,
}

impl TermRule {
    pub fn new(from: impl Into<String>, to: impl Into<String>) -> Self {
        TermRule {
            from: from.into(),
            to: to.into(),
        }
    }
}

/// The built-in list. Ordered: later rules see earlier replacements, and the
/// whole set is idempotent so re-running it changes nothing.
pub fn default_rules() -> Vec<TermRule> {
    [
        // Product names whisper reliably mis-cases or splits.
        ("cloud code", "Claude Code"),
        ("claude code", "Claude Code"),
        ("codex", "Codex"),
        ("dsh", "DSH"),
        ("deepseek", "DeepSeek"),
        ("whisper", "Whisper"),
        ("iphone 4s", "iPhone 4s"),
        ("iphone 4 s", "iPhone 4s"),
        ("ios 6.1.3", "iOS 6.1.3"),
        ("ios 6", "iOS 6"),
        ("agentdeck", "AgentDeck"),
        ("spring boot", "Spring Boot"),
        ("fastapi", "FastAPI"),
        ("objective-c", "Objective-C"),
        ("llama.cpp", "llama.cpp"),
        // Commands keep their lower-case spelling.
        ("cargo build", "cargo build"),
        ("cargo test", "cargo test"),
        ("cargo clippy", "cargo clippy"),
        ("git rebase", "git rebase"),
        ("git commit", "git commit"),
        ("git status", "git status"),
        ("go build", "go build"),
        ("npm install", "npm install"),
        ("docker compose", "docker compose"),
        ("make clean", "make clean"),
    ]
    .into_iter()
    .map(|(f, t)| TermRule::new(f, t))
    .collect()
}

fn is_word_char(c: char) -> bool {
    // Keep the original identifier-like boundary rule: only ASCII letters,
    // digits and `_` glue a term together. CJK text often has no spaces around
    // English technical terms, so those must still act as boundaries.
    c.is_ascii_alphanumeric() || c == '_'
}

/// Lowercase `s` character by character. Unlike `str::to_lowercase` on the
/// whole string this is independent of surrounding context, so every
/// lowercase character can be attributed to exactly one original `char`.
fn lowercase_chars(s: &str) -> Vec<char> {
    s.chars().flat_map(|c| c.to_lowercase()).collect()
}

/// Lowercase chars that are the same letter despite contextual final-form
/// variants (Greek final sigma `ς` vs `σ`).
fn same_lowercase(a: char, b: char) -> bool {
    a == b || (a == 'ς' && b == 'σ') || (a == 'σ' && b == 'ς')
}

/// Tries to match `needle_lower` at the char boundary `start` of `haystack`.
/// Returns the byte index just past the match in the *original* string.
///
/// A single original char may lowercase to several chars (for example `İ`),
/// and the needle may contain such chars too. We therefore consume whole
/// original chars and only accept a match at a boundary between original
/// chars; byte slices of the original string are only ever taken at those
/// boundaries.
fn match_at(haystack: &str, start: usize, needle_lower: &[char]) -> Option<usize> {
    let tail = haystack.get(start..)?;
    let mut matched = 0usize;
    for (offset, ch) in tail.char_indices() {
        for lc in ch.to_lowercase() {
            if matched >= needle_lower.len() || !same_lowercase(needle_lower[matched], lc) {
                return None;
            }
            matched += 1;
        }
        let end = start + offset + ch.len_utf8();
        if matched == needle_lower.len() {
            return Some(end);
        }
    }
    None
}

/// Case-insensitive whole-word replacement.
///
/// Implemented by hand instead of via a regex crate so the release binary stays
/// a single small executable with no extra dependency weight. All indexing is
/// done on `char` boundaries, and lowercase length changes do not degrade into
/// a case-sensitive or boundary-ignoring fallback.
fn replace_whole_word(haystack: &str, needle: &str, to: &str) -> String {
    if needle.is_empty() || haystack.is_empty() {
        return haystack.to_string();
    }
    let needle_lower = lowercase_chars(needle);
    if needle_lower.is_empty() {
        return haystack.to_string();
    }

    let mut out = String::with_capacity(haystack.len());
    let mut copied = 0usize;
    let mut i = 0usize;
    while i < haystack.len() {
        // `i` is always a char boundary here.
        let before_ok = haystack[..i]
            .chars()
            .next_back()
            .map_or(true, |c| !is_word_char(c));
        if before_ok {
            if let Some(end) = match_at(haystack, i, &needle_lower) {
                let after_ok = haystack[end..]
                    .chars()
                    .next()
                    .map_or(true, |c| !is_word_char(c));
                if after_ok {
                    out.push_str(&haystack[copied..i]);
                    out.push_str(to);
                    copied = end;
                    i = end;
                    continue;
                }
            }
        }
        // Advance by exactly one whole char.
        let step = haystack[i..].chars().next().map_or(1, |c| c.len_utf8());
        i += step;
    }
    out.push_str(&haystack[copied..]);
    out
}

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::SystemTime;

/// External rule entry parsed from `rules.txt`. Supports:
/// * `wrong => right` or `wrong:right`
/// * `target|alias1|alias2 ~~~ forbid1|forbid2` (CapsWriter-style context blacklist)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RichRule {
    pub aliases: Vec<String>,
    pub target: String,
    pub blacklist: Vec<String>,
}

/// Parses an external `rules.txt` file. Lines starting with `#` or blank lines
/// are skipped. Keeps syntax compatible with the GUI's `wrong => right` format
/// and adds optional `alias ~~~ forbid` context-blacklist entries.
pub fn parse_rich_rules(text: &str) -> Vec<RichRule> {
    let mut out = Vec::new();
    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some((lhs, rhs)) = line.split_once("~~~") {
            let parts: Vec<String> = lhs
                .split('|')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            let blacklist: Vec<String> = rhs
                .split('|')
                .map(|s| s.trim().to_lowercase())
                .filter(|s| !s.is_empty())
                .collect();
            if let Some(target) = parts.first().cloned() {
                out.push(RichRule {
                    aliases: parts.into_iter().skip(1).collect(),
                    target,
                    blacklist,
                });
            }
            continue;
        }
        let pair = line.split_once("=>").or_else(|| line.split_once(':'));
        let Some((from, to)) = pair else {
            continue;
        };
        let from = from.trim();
        if from.is_empty() {
            continue;
        }
        out.push(RichRule {
            aliases: vec![from.to_string()],
            target: to.trim().to_string(),
            blacklist: Vec::new(),
        });
    }
    out
}

/// Optional `pinyin.txt` loader (format: `<char> <pinyin>` per line). When a
/// user drops a compact mapping file next to the executable, fuzzy Chinese
/// homophone / near-sound correction lights up automatically with zero bloat.
pub fn parse_pinyin_table(text: &str) -> HashMap<char, String> {
    let mut map = HashMap::new();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let mut it = line.split_whitespace();
        let (Some(ch_s), Some(py)) = (it.next(), it.next()) else {
            continue;
        };
        let mut chars = ch_s.chars();
        if let (Some(ch), None) = (chars.next(), chars.next()) {
            map.insert(ch, normalize_pinyin_syllable(py));
        }
    }
    map
}

fn normalize_pinyin_syllable(s: &str) -> String {
    let mut out = s.trim().to_ascii_lowercase();
    while out.ends_with(|c: char| ('1'..='5').contains(&c)) {
        out.pop();
    }
    out
}

/// Splits a pinyin syllable into `(initial, final)` so near-sound pairs
/// (`z/zh`, `c/ch`, `s/sh`, `l/n`, `f/h`, `an/ang`, `en/eng`, `in/ing`) can
/// receive a reduced substitution cost of `0.5` instead of `1.0`.
fn split_pinyin(py: &str) -> (&str, &str) {
    for init in ["zh", "ch", "sh"] {
        if let Some(rest) = py.strip_prefix(init) {
            return (init, rest);
        }
    }
    for init in [
        "b", "p", "m", "f", "d", "t", "n", "l", "g", "k", "h", "j", "q", "x", "r", "z", "c", "s",
        "y", "w",
    ] {
        if let Some(rest) = py.strip_prefix(init) {
            return (init, rest);
        }
    }
    ("", py)
}

fn norm_fuzzy_initial(s: &str) -> &str {
    match s {
        "zh" => "z",
        "ch" => "c",
        "sh" => "s",
        "n" => "l",
        "f" => "h",
        other => other,
    }
}

fn same_fuzzy_initial(a: &str, b: &str) -> bool {
    norm_fuzzy_initial(a) == norm_fuzzy_initial(b)
}

fn norm_fuzzy_final(s: &str) -> &str {
    match s {
        "ang" => "an",
        "eng" => "en",
        "ing" => "in",
        "iang" => "ian",
        "uang" => "uan",
        other => other,
    }
}

fn same_fuzzy_final(a: &str, b: &str) -> bool {
    norm_fuzzy_final(a) == norm_fuzzy_final(b)
}

/// Substitution cost in half-points: 0 = exact, 1 = near-sound (0.5), 2 = miss (1.0).
fn syllable_cost_half(a: &str, b: &str) -> usize {
    if a == b {
        return 0;
    }
    let (ia, fa) = split_pinyin(a);
    let (ib, fb) = split_pinyin(b);
    if same_fuzzy_initial(ia, ib) && same_fuzzy_final(fa, fb) {
        1
    } else {
        2
    }
}

/// Fuzzy similarity (`0.0..=1.0`) between two equal-length Chinese pinyin spans
/// using CapsWriter's 0.5 near-sound weighting.
pub fn pinyin_similarity(a: &[String], b: &[String]) -> f32 {
    if a.is_empty() || b.is_empty() || a.len() != b.len() {
        return 0.0;
    }
    let max_half = a.len() * 2;
    let cost_half: usize = a
        .iter()
        .zip(b.iter())
        .map(|(x, y)| syllable_cost_half(x, y))
        .sum();
    1.0 - (cost_half as f32 / max_half as f32)
}

fn is_cjk_han(c: char) -> bool {
    matches!(c, '\u{4E00}'..='\u{9FFF}' | '\u{3400}'..='\u{4DBF}')
}

/// Counts semantic units for short-utterance punctuation stripping:
/// each CJK ideograph = 1, each ASCII alphanumeric word/number = 1.
pub fn count_semantic_units(text: &str) -> usize {
    let mut units = 0usize;
    let mut in_ascii = false;
    for ch in text.chars() {
        if is_cjk_han(ch) {
            if in_ascii {
                in_ascii = false;
            }
            units += 1;
        } else if ch.is_ascii_alphanumeric() {
            if !in_ascii {
                units += 1;
                in_ascii = true;
            }
        } else {
            in_ascii = false;
        }
    }
    units
}

/// Strips trailing sentence punctuation when the transcript has at most `thresh`
/// semantic units (keeping question/exclamation marks intact unless configured).
pub fn strip_trailing_punc(text: &str, thresh: usize) -> String {
    let trimmed = text.trim();
    if thresh == 0 || trimmed.is_empty() {
        return trimmed.to_string();
    }
    if count_semantic_units(trimmed) > thresh {
        return trimmed.to_string();
    }
    trimmed
        .trim_end_matches(['。', '，', '、', '.', ',', ';', '；'])
        .trim()
        .to_string()
}

fn context_blocked(haystack_lower: &str, match_start: usize, match_end: usize, blacklist: &[String]) -> bool {
    if blacklist.is_empty() {
        return false;
    }
    let before = &haystack_lower[..match_start];
    let after = &haystack_lower[match_end..];
    let left_ctx: String = before.chars().rev().take(12).collect::<Vec<_>>().into_iter().rev().collect();
    let right_ctx: String = after.chars().take(12).collect();
    blacklist
        .iter()
        .any(|b| left_ctx.contains(b.as_str()) || right_ctx.contains(b.as_str()))
}

fn apply_fuzzy_pinyin(
    text: &str,
    rule: &RichRule,
    pinyin: &HashMap<char, String>,
) -> String {
    if pinyin.is_empty() {
        return text.to_string();
    }
    let target_chars: Vec<char> = rule.target.chars().collect();
    if target_chars.len() < 2 || !target_chars.iter().all(|&c| is_cjk_han(c)) {
        return text.to_string();
    }
    let Some(target_py): Option<Vec<String>> = target_chars
        .iter()
        .map(|c| pinyin.get(c).cloned())
        .collect()
    else {
        return text.to_string();
    };

    let chars: Vec<(usize, char)> = text.char_indices().collect();
    let n = target_py.len();
    if chars.len() < n {
        return text.to_string();
    }

    let mut replacements: Vec<(f32, usize, usize)> = Vec::new();
    for i in 0..=(chars.len() - n) {
        let slice = &chars[i..i + n];
        if !slice.iter().all(|&(_, c)| is_cjk_han(c)) {
            continue;
        }
        let Some(cand_py): Option<Vec<String>> = slice
            .iter()
            .map(|&(_, c)| pinyin.get(&c).cloned())
            .collect()
        else {
            continue;
        };
        let score = pinyin_similarity(&cand_py, &target_py);
        if (0.75..1.0).contains(&score) {
            let start = slice[0].0;
            let last = slice[n - 1];
            let end = last.0 + last.1.len_utf8();
            if !context_blocked(&text.to_lowercase(), start, end, &rule.blacklist) {
                replacements.push((score, start, end));
            }
        }
    }
    if replacements.is_empty() {
        return text.to_string();
    }
    // Greedy non-overlapping selection by highest score, then replace back-to-front.
    replacements.sort_by(|a, b| b.0.total_cmp(&a.0).then_with(|| (b.2 - b.1).cmp(&(a.2 - a.1))));
    let mut chosen: Vec<(usize, usize)> = Vec::new();
    for (_, start, end) in replacements {
        if chosen.iter().any(|&(s, e)| start < e && end > s) {
            continue;
        }
        chosen.push((start, end));
    }
    chosen.sort_by_key(|a| std::cmp::Reverse(a.0));
    let mut out = text.to_string();
    for (start, end) in chosen {
        out.replace_range(start..end, &rule.target);
    }
    out
}

/// Applies rich rules (aliases, optional `~~~` blacklist window, and optional
/// pinyin near-sound matching when `pinyin.txt` is present).
pub fn apply_rich_rules(
    text: &str,
    rules: &[RichRule],
    pinyin: &HashMap<char, String>,
) -> String {
    let mut out = text.to_string();
    for rule in rules {
        if rule.target.is_empty() {
            continue;
        }
        for alias in &rule.aliases {
            if alias.is_empty() {
                continue;
            }
            if !rule.blacklist.is_empty() {
                let lower = out.to_lowercase();
                if let Some(pos) = lower.find(&alias.to_lowercase()) {
                    if context_blocked(&lower, pos, pos + alias.len(), &rule.blacklist) {
                        continue;
                    }
                }
            }
            out = replace_whole_word(&out, alias, &rule.target);
        }
        out = apply_fuzzy_pinyin(&out, rule, pinyin);
    }
    out.trim().to_string()
}

struct CachedFiles {
    rules_path: PathBuf,
    rules_mtime: Option<SystemTime>,
    rules: Vec<RichRule>,
    pinyin_path: PathBuf,
    pinyin_mtime: Option<SystemTime>,
    pinyin: HashMap<char, String>,
}

/// `(path, mtime)`-keyed hot-reload cache for external `rules.txt` and optional
/// `pinyin.txt` (inspired by `whisper-local`'s `MapCache`).
pub fn correct_with_external_files(
    text: &str,
    base_rules: &[TermRule],
    rules_path: &Path,
    pinyin_path: &Path,
) -> String {
    static CACHE: OnceLock<Mutex<Option<CachedFiles>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(None));
    let rules_mtime = std::fs::metadata(rules_path).and_then(|m| m.modified()).ok();
    let pinyin_mtime = std::fs::metadata(pinyin_path).and_then(|m| m.modified()).ok();

    let (rich_rules, pinyin_map) = {
        let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        let needs_reload = match guard.as_ref() {
            Some(c) => {
                c.rules_path != rules_path
                    || c.rules_mtime != rules_mtime
                    || c.pinyin_path != pinyin_path
                    || c.pinyin_mtime != pinyin_mtime
            }
            None => true,
        };
        if needs_reload {
            let rules = if rules_mtime.is_some() {
                std::fs::read_to_string(rules_path)
                    .map(|s| parse_rich_rules(&s))
                    .unwrap_or_default()
            } else {
                Vec::new()
            };
            let pinyin = if pinyin_mtime.is_some() {
                std::fs::read_to_string(pinyin_path)
                    .map(|s| parse_pinyin_table(&s))
                    .unwrap_or_default()
            } else {
                HashMap::new()
            };
            *guard = Some(CachedFiles {
                rules_path: rules_path.to_path_buf(),
                rules_mtime,
                rules,
                pinyin_path: pinyin_path.to_path_buf(),
                pinyin_mtime,
                pinyin,
            });
        }
        let c = guard.as_ref().expect("cache just populated");
        (c.rules.clone(), c.pinyin.clone())
    };

    let after_base = correct(text, base_rules);
    if rich_rules.is_empty() {
        return after_base;
    }
    apply_rich_rules(&after_base, &rich_rules, &pinyin_map)
}

/// Applies every rule in order, then trims.
pub fn correct(text: &str, rules: &[TermRule]) -> String {
    let mut out = text.to_string();
    for rule in rules {
        if rule.from.trim().is_empty() {
            continue;
        }
        out = replace_whole_word(&out, &rule.from, &rule.to);
    }
    out.trim().to_string()
}

/// Rules parsed from the GUI's multi-line editor: `wrong => right` per line.
/// Lines starting with `#` and blank lines are ignored, so the same text can be
/// stored in `config.toml` and edited in place.
pub fn parse_rules(text: &str) -> Vec<TermRule> {
    let mut out = Vec::new();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((from, to)) = line.split_once("=>") else {
            continue;
        };
        let from = from.trim();
        if from.is_empty() {
            continue;
        }
        out.push(TermRule::new(from, to.trim()));
    }
    out
}

pub fn format_rules(rules: &[TermRule]) -> String {
    rules
        .iter()
        .map(|r| format!("{} => {}", r.from, r.to))
        // A Win32 multi-line EDIT only starts a new line on CRLF; with bare LF
        // every rule runs together on one line, which is what the GUI showed.
        .collect::<Vec<_>>()
        .join("\r\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rules() -> Vec<TermRule> {
        default_rules()
    }

    #[test]
    fn misheard_product_name_is_fixed() {
        assert_eq!(
            correct("帮我用 cloud code 跑一下", &rules()),
            "帮我用 Claude Code 跑一下"
        );
    }

    #[test]
    fn correction_is_case_insensitive() {
        assert_eq!(
            correct("CLOUD CODE and Claude Code", &rules()),
            "Claude Code and Claude Code"
        );
    }

    #[test]
    fn correction_is_idempotent() {
        let once = correct("cloud code 和 dsh", &rules());
        assert_eq!(correct(&once, &rules()), once);
    }

    #[test]
    fn word_boundaries_are_respected() {
        // "codex" inside a longer identifier must not be rewritten.
        assert_eq!(correct("codexer", &rules()), "codexer");
        assert_eq!(correct("a_codex_b", &rules()), "a_codex_b");
    }

    #[test]
    fn commands_keep_their_lower_case_spelling() {
        assert_eq!(
            correct("运行 Cargo Build 然后 Git Commit", &rules()),
            "运行 cargo build 然后 git commit"
        );
    }

    #[test]
    fn surrounding_whitespace_is_trimmed() {
        assert_eq!(correct("  codex  ", &rules()), "Codex");
    }

    #[test]
    fn empty_rules_leave_text_alone() {
        assert_eq!(correct("  hello  ", &[]), "hello");
    }

    #[test]
    fn rules_parse_from_the_editor_format() {
        let parsed =
            parse_rules("# comment\n\ncloud code => Claude Code\n broken line \n=> nothing\n");
        assert_eq!(parsed, vec![TermRule::new("cloud code", "Claude Code")]);
    }

    #[test]
    fn rich_rules_support_blacklist_and_fuzzy_pinyin() {
        let rules = parse_rich_rules(
            "# comment\n麦当劳|买当劳 ~~~ 股票|基金\nfoo:bar\n",
        );
        assert_eq!(rules.len(), 2);
        let py = parse_pinyin_table("麦 mai4\n买 mai3\n当 dang1\n劳 lao2\n");
        assert_eq!(
            apply_rich_rules("我想去买当劳吃饭", &rules, &py),
            "我想去麦当劳吃饭"
        );
        // Blacklist window blocks replacement when context matches.
        assert_eq!(
            apply_rich_rules("看看麦当劳股票和买当劳基金", &rules, &py),
            "看看麦当劳股票和买当劳基金"
        );
        assert_eq!(apply_rich_rules("say foo", &rules, &py), "say bar");
    }

    #[test]
    fn pinyin_near_sound_pairs_cost_half() {
        // Two near-sound syllables: (0.5 + 0.5) / 2.0 = 0.5 cost -> 0.5 similarity.
        let a = vec!["shan".into(), "in".into()];
        let b = vec!["san".into(), "ing".into()];
        let score = pinyin_similarity(&a, &b);
        assert!((score - 0.5).abs() < 0.01, "score={score}");
        // One exact + one near-sound syllable -> 0.75 similarity.
        let c = vec!["mai".into(), "dang".into()];
        let d = vec!["mai".into(), "dan".into()];
        assert!((pinyin_similarity(&c, &d) - 0.75).abs() < 0.01);
    }

    #[test]
    fn semantic_unit_counter_and_trailing_punc_stripping() {
        assert_eq!(count_semantic_units("你好世界"), 4);
        assert_eq!(count_semantic_units("用 Claude Code 写"), 4);
        assert_eq!(strip_trailing_punc("好的。", 8), "好的");
        assert_eq!(strip_trailing_punc("这是一句非常非常非常长的中文句子。", 8), "这是一句非常非常非常长的中文句子。");
        assert_eq!(strip_trailing_punc("真的吗？", 8), "真的吗？");
    }

    #[test]
    fn rules_round_trip_through_the_editor_format() {
        let original = vec![TermRule::new("a", "b"), TermRule::new("c d", "e")];
        let text = format_rules(&original);
        assert_eq!(parse_rules(&text), original);
    }

    #[test]
    fn the_editor_format_uses_crlf_so_a_win32_edit_shows_one_rule_per_line() {
        let rules = vec![TermRule::new("a", "b"), TermRule::new("c", "d")];
        let text = format_rules(&rules);
        assert_eq!(
            text.split("\r\n").count(),
            2,
            "a Win32 multi-line EDIT only breaks lines on CRLF"
        );
        assert_eq!(parse_rules(&text).len(), 2);
    }

    #[test]
    fn lf_only_input_from_a_hand_edit_still_parses() {
        // A user editing config.toml by hand writes LF; that must still work.
        let rules = parse_rules("a => b\nc => d\n");
        assert_eq!(rules.len(), 2);
    }

    #[test]
    fn non_ascii_text_is_not_mangled() {
        let out = correct("请说 codex 的中文名", &rules());
        assert!(out.contains("Codex"));
        assert!(out.contains("请说"));
    }

    #[test]
    fn uppercase_rule_spelling_is_matched_case_insensitively() {
        let custom = vec![TermRule::new("CLOUD CODE", "Claude Code")];
        assert_eq!(
            correct("帮我用 cloud code 跑一下", &custom),
            "帮我用 Claude Code 跑一下"
        );
        assert_eq!(
            correct("帮我用 Cloud Code 跑一下", &custom),
            "帮我用 Claude Code 跑一下"
        );
        assert_eq!(correct("CLOUD CODE", &custom), "Claude Code");
    }

    #[test]
    fn unicode_neighbours_and_uppercase_terms_are_safe() {
        // Non-ASCII neighbours are not ASCII word chars, so the term boundary
        // applies; byte slicing must stay on char boundaries.
        assert_eq!(correct("用CODEX写代码", &rules()), "用Codex写代码");
        assert_eq!(correct("“codex”", &rules()), "“Codex”");
        assert_eq!(correct("é codex ü", &rules()), "é Codex ü");
        assert_eq!(correct("İSTANBUL 的 codex", &rules()), "İSTANBUL 的 Codex");
    }

    #[test]
    fn lowercase_length_expansion_in_needle_and_haystack_is_safe() {
        // 'İ'.to_lowercase() is "i" + U+0307 (two chars, three UTF-8 bytes).
        // The match must map the expanded lowercase stream back to the original
        // char boundaries instead of slicing the original at lowercase offsets.
        let custom = vec![TermRule::new("İSTANBUL", "X")];
        assert_eq!(correct("i\u{307}stanbul and more", &custom), "X and more");
        assert_eq!(correct("İSTANBUL", &custom), "X");
        assert_eq!(correct("İSTANBULX", &custom), "İSTANBULX");
        assert_eq!(correct("xİSTANBUL", &custom), "xİSTANBUL");

        // A length-changing character in the haystack before a normal term
        // must not shift the scan off a char boundary.
        assert_eq!(
            correct("İİİ cloud code 完了", &rules()),
            "İİİ Claude Code 完了"
        );
    }

    #[test]
    fn replacement_can_grow_or_shrink_without_panicking() {
        let grow = vec![TermRule::new("ios", "iOS 操作系统")];
        assert_eq!(correct("ios 和 ios", &grow), "iOS 操作系统 和 iOS 操作系统");
        let shrink = vec![TermRule::new("Claude Code", "CC")];
        assert_eq!(correct("Claude Code 好用", &shrink), "CC 好用");
    }

    #[test]
    fn greek_final_sigma_matches_case_insensitively() {
        let custom = vec![TermRule::new("ος", "X")];
        assert_eq!(correct("ΟΣ", &custom), "X");
        assert_eq!(correct("οσ", &custom), "X");
    }
}
