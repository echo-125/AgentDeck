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
        TermRule { from: from.into(), to: to.into() }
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

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

/// Case-insensitive whole-word replacement.
///
/// Implemented by hand instead of via a regex crate so the release binary stays
/// a single small executable with no extra dependency weight.
fn replace_whole_word(haystack: &str, needle: &str, to: &str) -> String {
    if needle.is_empty() {
        return haystack.to_string();
    }
    let hay = haystack.as_bytes();
    let ndl = needle.as_bytes();
    let lower_hay = haystack.to_lowercase();
    let lower = lower_hay.as_bytes();
    // `to_lowercase` can change byte length for non-ASCII; only run the byte
    // scan when it did not, and fall back to a plain contains-check otherwise.
    if lower.len() != hay.len() {
        return haystack.replace(needle, to);
    }

    let mut out = String::with_capacity(haystack.len());
    let mut i = 0usize;
    let mut copied = 0usize;
    while i + ndl.len() <= lower.len() {
        if &lower[i..i + ndl.len()] == ndl {
            let before_ok = i == 0 || !is_word_byte(hay[i - 1]);
            let after = i + ndl.len();
            let after_ok = after >= hay.len() || !is_word_byte(hay[after]);
            if before_ok && after_ok {
                out.push_str(&haystack[copied..i]);
                out.push_str(to);
                copied = after;
                i = after;
                continue;
            }
        }
        i += 1;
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
        assert_eq!(correct("帮我用 cloud code 跑一下", &rules()), "帮我用 Claude Code 跑一下");
    }

    #[test]
    fn correction_is_case_insensitive() {
        assert_eq!(correct("CLOUD CODE and Claude Code", &rules()), "Claude Code and Claude Code");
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
        assert_eq!(correct("运行 Cargo Build 然后 Git Commit", &rules()), "运行 cargo build 然后 git commit");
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
        let parsed = parse_rules("# comment\n\ncloud code => Claude Code\n broken line \n=> nothing\n");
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
}
