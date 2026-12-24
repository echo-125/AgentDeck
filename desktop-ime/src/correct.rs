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
