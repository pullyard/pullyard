use std::sync::LazyLock;

use regex::Regex;
use serde_json::Value;

use super::host_fs::{clean, holds, HostFs};

pub const WINDOW: usize = 80;
const KEYS: [&str; 4] = ["file_path", "notebook_path", "path", "cwd"];

static CD: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?:^|[\s;&|(])cd\s+("[^"]+"|'[^']+'|[^\s;&|)]+)"#).unwrap());

fn resolve(folder: &str, path: &str) -> String {
    let path = path.strip_prefix("~/").map(|rest| format!("{}/{rest}", crate::host::home())).unwrap_or_else(|| path.to_string());
    if path.starts_with('/') { clean(&path) } else { clean(&format!("{folder}/{path}")) }
}

pub fn paths(input: &Value, folder: &str) -> Vec<String> {
    let mut out: Vec<String> = KEYS.iter().filter_map(|k| input.get(k)?.as_str()).filter(|p| !p.is_empty()).map(|p| resolve(folder, p)).collect();
    let mut at = folder.to_string();
    for m in CD.captures_iter(input.get("command").and_then(|c| c.as_str()).unwrap_or("")) {
        at = resolve(&at, m[1].trim_matches(['"', '\'']));
        out.push(at.clone());
    }
    out
}

pub fn works_in(fs: HostFs, inputs: &[Value], folder: &str, worktree: &str) -> Result<bool, String> {
    let root = fs.real(worktree)?;
    let mut found: Vec<String> = vec![folder.to_string()];
    for input in inputs {
        if input.get("command").and_then(|c| c.as_str()).is_some_and(|c| c.contains(worktree) || c.contains(&root)) {
            return Ok(true);
        }
        found.extend(paths(input, folder));
    }
    found.sort();
    found.dedup();
    if found.iter().any(|p| holds(&root, p)) {
        return Ok(true);
    }
    Ok(fs.real_all(&found)?.iter().any(|p| holds(&root, p)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn works(input: Value) -> bool {
        works_in(HostFs { host: false }, &[json!({ "command": "ls" }), input], "/nowhere/r", "/nowhere/r/.claude/worktrees/x").unwrap()
    }

    #[test]
    fn reads_file_and_cd_paths() {
        assert!(works(json!({ "file_path": "/nowhere/r/.claude/worktrees/x/a.txt" })));
        assert!(works(json!({ "command": "cd .claude/worktrees/x && ls" })));
        assert!(works(json!({ "command": "cd .claude; cd 'worktrees/x/sub'" })));
        assert!(works(json!({ "command": "git -C /nowhere/r/.claude/worktrees/x status" })));
        assert!(works(json!({ "path": ".claude/worktrees/x" })));
        assert!(!works(json!({ "file_path": "/nowhere/r/.claude/worktrees/xy/a.txt" })));
        assert!(!works(json!({ "command": "cd src && make" })));
    }

    #[test]
    fn start_folder_counts() {
        let fs = HostFs { host: false };
        assert_eq!(works_in(fs, &[], "/nowhere/w/sub", "/nowhere/w"), Ok(true));
        assert_eq!(works_in(fs, &[], "/nowhere/w2", "/nowhere/w"), Ok(false));
    }
}
