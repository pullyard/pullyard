use std::time::Duration;

use serde_json::{json, Value};

pub const NOTE: &str = "[The user sent this while you were working. It is high priority: read it now and apply it from your very next step. Keep going with the task unless it tells you to stop or change course.]";
pub const SETTLE_DELAY: Duration = Duration::from_millis(1500);
const CUT_NOTE: usize = 40;

pub fn wrap(text: &str) -> String {
    if text.is_empty() { NOTE.to_string() } else { format!("{NOTE}\n\n{text}") }
}

pub fn strip(text: &str) -> &str {
    let start = text.trim_start();
    if let Some(rest) = start.strip_prefix(NOTE) {
        return rest.trim_start_matches(['\r', '\n', ' ']);
    }
    let cut = start.trim_end_matches(['…', '.', ' ', '\r', '\n']);
    if cut.len() >= CUT_NOTE && NOTE.starts_with(cut) { "" } else { text }
}

pub fn is_command(text: &str) -> bool {
    text.trim_start().starts_with('/')
}

pub fn attached(line: &Value) -> Option<Value> {
    let flag = |v: &Value, key: &str| v.get(key).and_then(Value::as_bool).unwrap_or(false);
    let a = line.get("attachment")?;
    if line.get("type")? != "attachment" || flag(line, "isSidechain") || flag(line, "isMeta") {
        return None;
    }
    if a.get("type")? != "queued_command" || a.get("commandMode")? != "prompt" || flag(a, "isMeta") {
        return None;
    }
    if a.get("origin").filter(|o| !o.is_null()).is_some_and(|o| o.get("kind").and_then(Value::as_str) != Some("human")) {
        return None;
    }
    let mut out = json!({ "type": "user", "message": { "role": "user", "content": a.get("prompt")? } });
    for key in ["uuid", "timestamp", "sessionId", "cwd"] {
        if let Some(v) = line.get(key) {
            out[key] = v.clone();
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn note_is_added_and_removed() {
        assert_eq!(strip(&wrap("do it")), "do it");
        assert_eq!(strip(&wrap("")), "");
        assert_eq!(strip(&format!("\n{NOTE}\r\n\r\ntext")), "text");
        let middle = format!("see {NOTE}");
        assert_eq!(strip(&middle), middle);
        assert_eq!(strip(&format!("{}…", &NOTE[..60])), "");
        assert_eq!(strip("[The user"), "[The user");
        assert_eq!(strip("  plain "), "  plain ");
    }

    #[test]
    fn commands_are_recognised() {
        assert!(is_command(" /compact"));
        assert!(!is_command("fix a/b"));
    }

    #[test]
    fn reads_messages_queued_in_the_middle_of_a_turn() {
        let line = json!({ "type": "attachment", "uuid": "u", "attachment": { "type": "queued_command", "commandMode": "prompt", "prompt": wrap("hello"), "origin": { "kind": "human" } } });
        let user = attached(&line).unwrap();
        assert_eq!((user["type"].as_str(), user["uuid"].as_str(), user["message"]["content"].as_str()), (Some("user"), Some("u"), Some(wrap("hello").as_str())));
        let without = |change: &dyn Fn(&mut Value)| {
            let mut v = line.clone();
            change(&mut v);
            attached(&v)
        };
        assert!(without(&|v| v["attachment"]["origin"] = Value::Null).is_some());
        assert!(without(&|v| v["attachment"]["origin"]["kind"] = json!("task-notification")).is_none());
        assert!(without(&|v| v["attachment"]["commandMode"] = json!("task-notification")).is_none());
        assert!(without(&|v| v["attachment"]["isMeta"] = json!(true)).is_none());
        assert!(without(&|v| v["isSidechain"] = json!(true)).is_none());
        assert!(without(&|v| v["attachment"]["type"] = json!("todo")).is_none());
        assert!(attached(&json!({ "type": "user" })).is_none());
    }
}
