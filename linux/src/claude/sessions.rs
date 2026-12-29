use std::collections::{HashMap, HashSet};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};
use std::time::SystemTime;

use chrono::{DateTime, Utc};
use serde_json::Value;

use super::ClaudeMode;

#[derive(Clone, Debug, PartialEq)]
pub struct SessionInfo {
    pub id: String,
    pub file: PathBuf,
    pub cwd: String,
    pub title: String,
    pub branch: Option<String>,
    pub modified: DateTime<Utc>,
    pub pr_url: Option<String>,
    pub pr_number: Option<i64>,
    pub model: Option<String>,
    pub lines_added: Option<i64>,
    pub lines_removed: Option<i64>,
    pub parent_id: Option<String>,
    pub desktop_id: Option<String>,
    pub archived: bool,
    pub profile_id: Option<String>,
}

impl SessionInfo {
    pub fn worktree_name(&self) -> Option<String> {
        super::worktree_paths::locate(&self.cwd).map(|p| p.name)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Project {
    pub id: String,
    pub path: String,
    pub sessions: Vec<SessionInfo>,
}

impl Project {
    pub fn name(&self) -> String {
        crate::util::last_component(&self.path)
    }

    pub fn exists(&self) -> bool {
        Path::new(&self.path).exists()
    }

    pub fn last_activity(&self) -> DateTime<Utc> {
        self.sessions.first().map(|s| s.modified).unwrap_or(DateTime::<Utc>::MIN_UTC)
    }
}

static CACHE: LazyLock<Mutex<HashMap<String, (SystemTime, Option<SessionInfo>)>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

pub fn project_root(cwd: &str) -> String {
    super::worktree_paths::locate(cwd).map(|p| p.root).unwrap_or_else(|| cwd.to_string())
}

pub fn missing_folders(projects: &[Project], exists: impl Fn(&str) -> bool) -> HashSet<String> {
    let folders: HashSet<&str> = projects.iter().flat_map(|p| &p.sessions).map(|s| s.cwd.as_str()).collect();
    folders.into_iter().filter(|f| !exists(f)).map(str::to_string).collect()
}

const MODES: [&str; 6] = ["plan", "dontAsk", "default", "acceptEdits", "auto", "bypassPermissions"];

pub fn last_mode(file: &Path) -> Option<String> {
    let mut lines = BufReader::new(std::fs::File::open(file).ok()?);
    let mut line = vec![];
    let mut mode = None;
    while lines.read_until(b'\n', &mut line).ok()? > 0 {
        if String::from_utf8_lossy(&line).contains("\"permissionMode\"") {
            let entry = serde_json::from_slice::<Value>(&line).unwrap_or(Value::Null);
            let aside = entry.get("isSidechain").and_then(Value::as_bool) == Some(true);
            if let Some(key) = entry.get("permissionMode").and_then(Value::as_str).filter(|_| !aside) {
                mode = Some(if key == "manual" { "default" } else { key }.to_string());
            }
        }
        line.clear();
    }
    mode
}

pub fn stricter_mode(own: &str, preferred: &str) -> String {
    let place = |mode: &str| MODES.iter().position(|m| *m == mode);
    match (place(own), place(preferred)) {
        (Some(a), Some(b)) if a < b => own.to_string(),
        _ => preferred.to_string(),
    }
}

pub fn mode_to_send_into(last: Option<&str>, preferred: &str) -> String {
    stricter_mode(last.filter(|m| MODES.contains(m)).unwrap_or(ClaudeMode::Standard.key()), preferred)
}

pub fn load_accounts(roots: Vec<(String, PathBuf)>) -> Vec<Project> {
    let desktop = super::desktop::load();
    let loaded = roots.into_iter().map(|(id, root)| (id, load_with(root, &desktop))).collect();
    merge_accounts(loaded)
}

pub fn merge_accounts(loaded: Vec<(String, Vec<Project>)>) -> Vec<Project> {
    let mut by_path: HashMap<String, Vec<SessionInfo>> = HashMap::new();
    let mut ids: std::collections::HashSet<String> = std::collections::HashSet::new();
    let mut order: Vec<String> = vec![];
    for (profile, projects) in loaded {
        for project in projects {
            for mut s in project.sessions {
                if !ids.insert(s.id.clone()) {
                    continue;
                }
                s.profile_id = Some(profile.clone());
                if !by_path.contains_key(&project.path) {
                    order.push(project.path.clone());
                }
                by_path.entry(project.path.clone()).or_default().push(s);
            }
        }
    }
    let mut projects: Vec<Project> = order
        .into_iter()
        .filter_map(|path| {
            let mut sessions = by_path.remove(&path)?;
            sessions.sort_by(|a, b| b.modified.cmp(&a.modified));
            Some(Project { id: path.clone(), path, sessions })
        })
        .collect();
    projects.sort_by_key(|p| std::cmp::Reverse(p.last_activity()));
    projects
}

pub fn load_with(root: PathBuf, desktop: &HashMap<String, super::desktop::Link>) -> Vec<Project> {
    let Ok(dirs) = std::fs::read_dir(&root) else { return vec![] };
    let mut by_project: HashMap<String, Vec<SessionInfo>> = HashMap::new();
    let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
    for dir in dirs.flatten() {
        let Ok(files) = std::fs::read_dir(dir.path()) else { continue };
        for f in files.flatten() {
            let p = f.path();
            if p.extension().map(|e| e == "jsonl").unwrap_or(false) {
                seen.insert(p.to_string_lossy().to_string());
                if let Some(mut info) = parse(&p) {
                    if let Some(link) = desktop.get(&info.id) {
                        info.parent_id = link.parent.clone();
                        info.desktop_id = link.local.clone();
                        info.archived = link.archived;
                        if let Some(t) = link.title.as_ref().filter(|t| !t.is_empty()) {
                            info.title = t.clone();
                        }
                    }
                    by_project.entry(project_root(&info.cwd)).or_default().push(info);
                }
            }
        }
    }
    let prefix = root.to_string_lossy().to_string();
    if let Ok(mut cache) = CACHE.lock() {
        cache.retain(|k, _| !k.starts_with(&prefix) || seen.contains(k));
    }
    let mut projects: Vec<Project> = by_project
        .into_iter()
        .map(|(path, mut sessions)| {
            sessions.sort_by(|a, b| b.modified.cmp(&a.modified));
            Project { id: path.clone(), path, sessions }
        })
        .collect();
    projects.sort_by_key(|p| std::cmp::Reverse(p.last_activity()));
    projects
}

pub fn parse(file: &Path) -> Option<SessionInfo> {
    let mtime = std::fs::metadata(file).and_then(|m| m.modified()).unwrap_or(SystemTime::UNIX_EPOCH);
    let key = file.to_string_lossy().to_string();
    if let Ok(cache) = CACHE.lock() {
        if let Some((t, info)) = cache.get(&key) {
            if *t == mtime {
                return info.clone();
            }
        }
    }
    let info = parse_uncached(file, mtime);
    if let Ok(mut cache) = CACHE.lock() {
        cache.insert(key, (mtime, info.clone()));
    }
    info
}

fn lines(data: &[u8], drop_first: bool, drop_last: bool) -> Vec<Value> {
    let mut parts: Vec<&[u8]> = data.split(|b| *b == b'\n').filter(|p| !p.is_empty()).collect();
    if drop_first && !parts.is_empty() {
        parts.remove(0);
    }
    if drop_last && !parts.is_empty() {
        parts.pop();
    }
    parts.into_iter().filter_map(|p| serde_json::from_slice::<Value>(p).ok()).filter(|v| v.is_object()).collect()
}

fn text_of(message: Option<&Value>) -> Option<String> {
    let m = message?;
    if let Some(s) = m.get("content").and_then(|c| c.as_str()) {
        return Some(s.to_string());
    }
    m.get("content")?.as_array()?.iter().find_map(|b| if b.get("type").and_then(|t| t.as_str()) == Some("text") { b.get("text").and_then(|t| t.as_str()).map(|s| s.to_string()) } else { None })
}

pub fn clean_prompt(raw: &str) -> Option<String> {
    let mut s = super::send_now::strip(raw.trim()).trim().to_string();
    if s.starts_with("<command-name>") || s.starts_with("<local-command") || s.starts_with("<task-notification>") || s.starts_with("Caveat:") || s.starts_with("[Request interrupted") {
        return None;
    }
    if s.starts_with('<') {
        let re = regex::Regex::new("<[^>]+>").ok()?;
        s = re.replace_all(&s, " ").trim().to_string();
    }
    let ws = regex::Regex::new(r"\s+").ok()?;
    s = ws.replace_all(&s, " ").to_string();
    if s.is_empty() {
        None
    } else {
        Some(s.chars().take(160).collect())
    }
}

fn parse_uncached(file: &Path, mtime: SystemTime) -> Option<SessionInfo> {
    let mut f = std::fs::File::open(file).ok()?;
    let size = f.metadata().ok()?.len();
    let head_size = size.min(96 * 1024);
    let mut head = vec![0u8; head_size as usize];
    f.read_exact(&mut head).ok()?;
    let tail_size = size.min(160 * 1024);
    let mut tail = vec![];
    if size > head_size {
        f.seek(SeekFrom::Start(size - tail_size)).ok()?;
        tail = vec![0u8; tail_size as usize];
        f.read_exact(&mut tail).ok()?;
    }
    let mut cwd: Option<String> = None;
    let mut branch: Option<String> = None;
    let mut first_prompt: Option<String> = None;
    for obj in lines(&head, false, size > head_size) {
        if cwd.is_none() {
            cwd = obj.get("cwd").and_then(|c| c.as_str()).map(|s| s.to_string());
        }
        if branch.is_none() {
            if let Some(b) = obj.get("gitBranch").and_then(|b| b.as_str()) {
                if !b.is_empty() && b != "HEAD" {
                    branch = Some(b.to_string());
                }
            }
        }
        if first_prompt.is_none()
            && obj.get("type").and_then(|t| t.as_str()) == Some("user")
            && obj.get("isMeta").and_then(|v| v.as_bool()) != Some(true)
            && obj.get("isSidechain").and_then(|v| v.as_bool()) != Some(true)
        {
            if let Some(t) = text_of(obj.get("message")) {
                first_prompt = clean_prompt(&t);
            }
        }
        if cwd.is_some() && branch.is_some() && first_prompt.is_some() {
            break;
        }
    }
    let cwd = cwd?;
    if first_prompt.is_none() && size <= 2048 {
        return None;
    }
    let mut title: Option<String> = None;
    let mut last_prompt: Option<String> = None;
    let mut pr_url = None;
    let mut pr_number = None;
    let mut model = None;
    let mut added = None;
    let mut removed = None;
    let tail_objects = if tail.is_empty() { lines(&head, false, false) } else { lines(&tail, true, false) };
    for obj in tail_objects {
        match obj.get("type").and_then(|t| t.as_str()) {
            Some("custom-title") => {
                if let Some(t) = obj.get("customTitle").and_then(|t| t.as_str()) {
                    title = Some(t.to_string());
                }
            }
            Some("last-prompt") => {
                if let Some(t) = obj.get("lastPrompt").and_then(|t| t.as_str()) {
                    last_prompt = Some(t.to_string());
                }
            }
            Some("pr-link") => {
                if let Some(u) = obj.get("prUrl").and_then(|t| t.as_str()) {
                    pr_url = Some(u.to_string());
                }
                if let Some(n) = obj.get("prNumber").and_then(|t| t.as_i64()) {
                    pr_number = Some(n);
                }
            }
            Some("assistant") => {
                if let Some(m) = obj.get("message").and_then(|m| m.get("model")).and_then(|m| m.as_str()) {
                    if !m.starts_with('<') {
                        model = Some(m.to_string());
                    }
                }
                if let Some(b) = obj.get("gitBranch").and_then(|b| b.as_str()) {
                    if !b.is_empty() && b != "HEAD" {
                        branch = Some(b.to_string());
                    }
                }
            }
            Some("cost-state") => {
                if let Some(a) = obj.get("totalLinesAdded").and_then(|v| v.as_i64()) {
                    added = Some(a);
                }
                if let Some(r) = obj.get("totalLinesRemoved").and_then(|v| v.as_i64()) {
                    removed = Some(r);
                }
            }
            _ => {}
        }
    }
    let display = match title.filter(|t| !t.is_empty()) {
        Some(t) => t,
        None => first_prompt.or_else(|| last_prompt.as_deref().and_then(clean_prompt)).unwrap_or_else(|| "Untitled".into()),
    };
    let modified: DateTime<Utc> = mtime.into();
    Some(SessionInfo {
        id: file.file_stem()?.to_string_lossy().to_string(),
        file: file.to_path_buf(),
        cwd,
        title: display,
        branch,
        modified,
        pr_url,
        pr_number,
        model,
        lines_added: added,
        lines_removed: removed,
        parent_id: None,
        desktop_id: None,
        archived: false,
        profile_id: None,
    })
}

#[derive(Clone, Debug, PartialEq)]
pub struct TreeNode {
    pub session: SessionInfo,
    pub children: Vec<SessionInfo>,
}

pub fn build_tree(sessions: Vec<SessionInfo>) -> Vec<TreeNode> {
    let ids: std::collections::HashSet<String> = sessions.iter().map(|s| s.id.clone()).collect();
    let mut children: HashMap<String, Vec<SessionInfo>> = HashMap::new();
    let mut roots: Vec<SessionInfo> = vec![];
    for s in sessions {
        match s.parent_id.clone().filter(|p| *p != s.id && ids.contains(p)) {
            Some(p) => children.entry(p).or_default().push(s),
            None => roots.push(s),
        }
    }
    let mut nodes: Vec<TreeNode> = roots
        .into_iter()
        .map(|s| {
            let mut c = children.remove(&s.id).unwrap_or_default();
            c.sort_by(|a, b| b.modified.cmp(&a.modified));
            TreeNode { session: s, children: c }
        })
        .collect();
    let latest = |n: &TreeNode| n.children.first().map(|c| c.modified.max(n.session.modified)).unwrap_or(n.session.modified);
    nodes.sort_by_key(|n| std::cmp::Reverse(latest(n)));
    nodes
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_session_file() {
        let dir = std::env::temp_dir().join(format!("sy-test-{}", uuid::Uuid::new_v4()));
        let proj = dir.join("p");
        std::fs::create_dir_all(&proj).unwrap();
        let file = proj.join("abc.jsonl");
        std::fs::write(
            &file,
            "{\"type\":\"user\",\"cwd\":\"/home/x/repo\",\"gitBranch\":\"feat-a\",\"message\":{\"content\":\"Fix the bug please\"}}\n{\"type\":\"assistant\",\"message\":{\"model\":\"claude-x\"}}\n{\"type\":\"pr-link\",\"prUrl\":\"https://github.com/a/b/pull/3\",\"prNumber\":3}\n",
        )
        .unwrap();
        let all = load_with(dir.clone(), &HashMap::new());
        assert_eq!(all.len(), 1);
        let s = &all[0].sessions[0];
        assert_eq!(s.title, "Fix the bug please");
        assert_eq!(s.branch.as_deref(), Some("feat-a"));
        assert_eq!(s.pr_number, Some(3));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn clean_prompt_skips_task_notifications() {
        assert_eq!(clean_prompt("<task-notification><status>completed</status></task-notification>"), None);
        assert_eq!(clean_prompt("  Fix   it  ").as_deref(), Some("Fix it"));
    }

    fn info(id: &str, parent: Option<&str>, secs: i64) -> SessionInfo {
        SessionInfo {
            id: id.into(),
            file: PathBuf::from(format!("/tmp/{id}.jsonl")),
            cwd: "/tmp".into(),
            title: id.into(),
            branch: None,
            modified: DateTime::<Utc>::from_timestamp(secs, 0).unwrap(),
            pr_url: None,
            pr_number: None,
            model: None,
            lines_added: None,
            lines_removed: None,
            parent_id: parent.map(|p| p.to_string()),
            desktop_id: None,
            archived: false,
            profile_id: None,
        }
    }

    #[test]
    fn reads_the_last_mode_of_a_past_session() {
        let file = std::env::temp_dir().join(format!("sy-mode-{}.jsonl", uuid::Uuid::new_v4()));
        assert_eq!(last_mode(&file), None);
        for (text, mode) in [
            ("{\"type\":\"user\"}\n", None),
            ("{\"permissionMode\":\"auto\"}\n{\"permissionMode\":\"plan\"}\n{\"message\":{\"permissionMode\":\"auto\"}}\n{\"permissionMode\":\n", Some("plan")),
            ("{\"permissionMode\":\"plan\"}\n{\"permissionMode\":\"acceptEdits\"}", Some("acceptEdits")),
            ("{\"permissionMode\":\"plan\"}\n{\"isSidechain\":true,\"permissionMode\":\"auto\"}\n", Some("plan")),
            ("{\"permissionMode\":\"auto\"}\n{\"permissionMode\":\"manual\"}\n", Some("default")),
            ("{\"permissionMode\":\"bypassPermissions\"}\n", Some("bypassPermissions")),
        ] {
            std::fs::write(&file, text).unwrap();
            assert_eq!(last_mode(&file).as_deref(), mode, "{text}");
        }
        let _ = std::fs::remove_file(file);
    }

    #[test]
    fn the_stricter_mode_wins() {
        for (i, own) in MODES.iter().enumerate() {
            for (j, preferred) in MODES.iter().enumerate() {
                assert_eq!(stricter_mode(own, preferred), MODES[i.min(j)]);
            }
        }
        assert_eq!(stricter_mode("new", "auto"), "auto");
    }

    #[test]
    fn text_for_a_session_with_an_unknown_mode_is_never_sent_looser_than_ask() {
        assert_eq!(mode_to_send_into(Some("plan"), "auto"), "plan");
        assert_eq!(mode_to_send_into(Some("auto"), "plan"), "plan");
        assert_eq!(mode_to_send_into(Some("auto"), "auto"), "auto");
        for last in [None, Some("new")] {
            for (preferred, mode) in [("auto", "default"), ("acceptEdits", "default"), ("default", "default"), ("plan", "plan")] {
                assert_eq!(mode_to_send_into(last, preferred), mode);
            }
        }
    }

    #[test]
    fn folders_that_are_gone_are_found_once() {
        let at = |id: &str, cwd: &str| SessionInfo { cwd: cwd.into(), ..info(id, None, 1) };
        let projects = vec![Project { id: "/p".into(), path: "/p".into(), sessions: vec![at("a", "/p"), at("b", "/p/gone"), at("c", "/p/gone")] }];
        let asked = std::cell::Cell::new(0);
        let missing = missing_folders(&projects, |f| {
            asked.set(asked.get() + 1);
            f == "/p"
        });
        assert_eq!((missing, asked.get()), (HashSet::from(["/p/gone".to_string()]), 2));
    }

    #[test]
    fn merges_history_from_every_account() {
        let a = vec![Project { id: "/p".into(), path: "/p".into(), sessions: vec![info("s1", None, 10), info("s2", None, 30)] }];
        let b = vec![
            Project { id: "/p".into(), path: "/p".into(), sessions: vec![info("s3", None, 20), info("s1", None, 10)] },
            Project { id: "/q".into(), path: "/q".into(), sessions: vec![info("s4", None, 5)] },
        ];
        let merged = merge_accounts(vec![("default".into(), a), ("work".into(), b)]);
        assert_eq!(merged.len(), 2);
        assert_eq!(merged[0].path, "/p");
        let ids: Vec<(&str, &str)> = merged[0].sessions.iter().map(|s| (s.id.as_str(), s.profile_id.as_deref().unwrap())).collect();
        assert_eq!(ids, vec![("s2", "default"), ("s3", "work"), ("s1", "default")]);
        assert_eq!(merged[1].sessions[0].profile_id.as_deref(), Some("work"));
    }

    #[test]
    fn builds_session_tree() {
        let tree = build_tree(vec![info("a", None, 10), info("b", None, 20), info("c", Some("a"), 30), info("d", Some("a"), 25), info("e", Some("gone"), 5), info("f", Some("f"), 1)]);
        let ids: Vec<&str> = tree.iter().map(|n| n.session.id.as_str()).collect();
        assert_eq!(ids, vec!["a", "b", "e", "f"]);
        let kids: Vec<&str> = tree[0].children.iter().map(|c| c.id.as_str()).collect();
        assert_eq!(kids, vec!["c", "d"]);
    }

    #[test]
    fn merges_desktop_metadata() {
        let dir = std::env::temp_dir().join(format!("sy-test-{}", uuid::Uuid::new_v4()));
        let proj = dir.join("p");
        std::fs::create_dir_all(&proj).unwrap();
        std::fs::write(proj.join("kid.jsonl"), "{\"type\":\"user\",\"cwd\":\"/home/x/repo\",\"message\":{\"content\":\"Child task\"}}\n").unwrap();
        let mut desktop = HashMap::new();
        desktop.insert("kid".to_string(), super::super::desktop::Link { local: Some("local_kid".into()), parent: Some("mom".into()), title: Some("Renamed".into()), archived: true });
        let all = load_with(dir.clone(), &desktop);
        let s = &all[0].sessions[0];
        assert_eq!(s.title, "Renamed");
        assert_eq!(s.parent_id.as_deref(), Some("mom"));
        assert_eq!(s.desktop_id.as_deref(), Some("local_kid"));
        assert!(s.archived);
        let _ = std::fs::remove_dir_all(dir);
    }
}
