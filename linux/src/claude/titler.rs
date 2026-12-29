use std::time::Duration;

use crate::host::HostCmd;

use super::git_runner::{helper_folder, run_bounded, Ran};
use super::{accounts, endpoint};

const SYSTEM_PROMPT: &str = "You name chat sessions. Reply with only a title for the user's request: 2 to 5 words, always in English (translate the request if it is in another language), sentence case, no quotes, no trailing punctuation.";
const LIMIT: Duration = Duration::from_secs(20);

fn capital(s: &str) -> String {
    let mut chars = s.chars();
    chars.next().map(|c| c.to_uppercase().chain(chars).collect()).unwrap_or_default()
}

fn trimmed(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() || "\"'`«»“”*#.".contains(c))
}

pub fn clean(text: &str) -> Option<String> {
    let mut line = trimmed(text.trim().lines().next()?);
    if line.get(..6).is_some_and(|p| p.eq_ignore_ascii_case("title:")) {
        line = trimmed(&line[6..]);
    }
    let length = line.chars().count();
    (length > 0 && length <= 60).then(|| capital(line))
}

pub fn fallback(text: &str) -> String {
    let words: Vec<&str> = text.split_whitespace().take(6).collect();
    let cut: String = words.join(" ").chars().take(48).collect();
    let cut = cut.trim_end_matches(|c: char| c.is_whitespace() || c.is_ascii_punctuation() || "…—–«»“”‘’".contains(c));
    if cut.is_empty() { "New session".into() } else { capital(cut) }
}

pub fn command(bin: Option<String>, config_dir: Option<&str>) -> Option<HostCmd> {
    let bin = bin?;
    if endpoint::endpoint(config_dir).is_some_and(|(_, e)| e.kind == endpoint::Kind::Custom) {
        return None;
    }
    let folder = helper_folder().ok()?;
    let args = ["-p", "--model", "haiku", "--output-format", "text", "--no-session-persistence", "--tools", "", "--setting-sources", "user", "--strict-mcp-config", "--disable-slash-commands", "--system-prompt", SYSTEM_PROMPT];
    Some(accounts::command(&bin, config_dir).args(args).cwd(&folder))
}

pub fn title(command: Option<HostCmd>, message: &str) -> String {
    let short: String = message.chars().take(2000).collect();
    let answer = command.filter(|_| !short.trim().is_empty()).and_then(|c| match run_bounded(&c, Some(short.into_bytes()), LIMIT) {
        Ran::Done { code: 0, out, .. } => clean(&String::from_utf8_lossy(&out)),
        _ => None,
    });
    answer.unwrap_or_else(|| fallback(message))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cleans_titles() {
        assert_eq!(clean("\"Fix the build.\"").as_deref(), Some("Fix the build"));
        assert_eq!(clean("Title: refactor sidebar").as_deref(), Some("Refactor sidebar"));
        assert_eq!(clean("**Jira video crash**\nmore").as_deref(), Some("Jira video crash"));
        assert_eq!(clean("  "), None);
        assert_eq!(clean(&"a".repeat(61)), None);
        assert!(clean(&"я".repeat(60)).is_some());
    }

    #[test]
    fn runs_in_a_private_empty_folder_with_user_settings_only() {
        use std::os::unix::fs::PermissionsExt;
        let cmd = command(Some("agent".into()), None).unwrap();
        let folder = cmd.cwd.clone().unwrap();
        assert!(std::path::Path::new(&folder).starts_with(crate::settings::data_dir()));
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 0);
        assert_eq!(std::fs::metadata(&folder).unwrap().permissions().mode() & 0o777, 0o700);
        assert!(cmd.args.windows(2).any(|a| a == ["--setting-sources", "user"]));
    }

    #[test]
    fn falls_back_to_the_first_words() {
        assert_eq!(fallback("second test"), "Second test");
        assert_eq!(fallback("почему падает апп когда открываю видео в jira"), "Почему падает апп когда открываю видео");
        assert_eq!(fallback(" ... "), "New session");
        assert!(fallback(&"a".repeat(100)).len() <= 48);
    }

    #[test]
    fn uses_the_answer_only_when_it_is_good() {
        let sh = |script: &str| Some(HostCmd::new("sh").args(["-c", script]));
        assert_eq!(title(sh("cat >/dev/null; echo 'fix login.'"), "please repair"), "Fix login");
        assert_eq!(title(sh("cat >/dev/null; echo half; exit 1"), "please repair"), "Please repair");
        assert_eq!(title(None, "please repair"), "Please repair");
        assert_eq!(title(sh("cat"), &"b ".repeat(20)), "B b b b b b b b b b b b b b b b b b b b");
    }
}
