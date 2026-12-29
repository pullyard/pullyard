use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, LazyLock, Mutex};

use super::git_filters;
use super::git_runner::{Git, GitResult, Outcome};
use super::host_fs::{clean, Kind};
use super::worktree_paths::{find, is_worktree, load_list, locate, Entry};
use super::worktree_safety::pull_request_number;

pub const EXCLUDE_LINE: &str = "/.claude/worktrees/";

const CYRILLIC: [(char, &str); 33] = [
    ('а', "a"), ('б', "b"), ('в', "v"), ('г', "g"), ('д', "d"), ('е', "e"), ('ё', "e"), ('ж', "z"), ('з', "z"), ('и', "i"), ('й', "j"),
    ('к', "k"), ('л', "l"), ('м', "m"), ('н', "n"), ('о', "o"), ('п', "p"), ('р', "r"), ('с', "s"), ('т', "t"), ('у', "u"), ('ф', "f"),
    ('х', "h"), ('ц', "c"), ('ч', "c"), ('ш', "s"), ('щ', "s"), ('ъ', ""), ('ы', "y"), ('ь', ""), ('э', "e"), ('ю', "u"), ('я', "a"),
];
const LATIN: [(char, &str); 5] = [('ß', "ss"), ('æ', "ae"), ('ø', "o"), ('ł', "l"), ('đ', "d")];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionWorktree {
    pub path: String,
    pub work_folder: String,
    pub branch: String,
    pub name: String,
    pub warning: Option<String>,
}

fn is_mark(c: char) -> bool {
    matches!(c as u32, 0x300..=0x36F | 0x1AB0..=0x1AFF | 0x1DC0..=0x1DFF | 0x20D0..=0x20FF | 0xFE20..=0xFE2F)
}

pub fn slug(text: &str) -> String {
    use gtk::glib::{normalize, NormalizeMode};
    let mut latin = String::new();
    for c in normalize(text.replace('\0', " "), NormalizeMode::DefaultCompose).to_lowercase().chars() {
        if let Some((_, to)) = CYRILLIC.iter().chain(LATIN.iter()).find(|(from, _)| *from == c) {
            latin.push_str(to);
            continue;
        }
        for d in normalize(c.to_string(), NormalizeMode::Default).chars() {
            if d.is_ascii_lowercase() || d.is_ascii_digit() {
                latin.push(d);
            } else if !is_mark(d) {
                latin.push('-');
            }
        }
    }
    let mut out = latin.split('-').filter(|p| !p.is_empty()).take(5).collect::<Vec<_>>().join("-");
    out.truncate(40);
    let out = out.trim_matches('-');
    if out.is_empty() { "session".into() } else { out.to_string() }
}

fn hex() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..6].to_string()
}

static LOCKS: LazyLock<Mutex<HashMap<String, Arc<Mutex<()>>>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

pub fn lock(git: &Git, common: &str) -> Result<Arc<Mutex<()>>, String> {
    let key = git.fs.real(common)?;
    let mut all = LOCKS.lock().unwrap_or_else(|e| e.into_inner());
    Ok(all.entry(key).or_default().clone())
}

pub fn git_dir(git: &Git, dir: &str, which: &str) -> Result<String, String> {
    let r = git.run(dir, &["rev-parse", which]);
    if !r.ok() {
        return Err(format!("git rev-parse failed: {}", r.reason()));
    }
    let answer = r.line();
    if answer.is_empty() || answer.starts_with('-') || r.unreadable {
        return Err("git rev-parse failed: unclear answer".into());
    }
    Ok(clean(&Path::new(dir).join(answer).to_string_lossy()))
}

pub fn common_dir(git: &Git, dir: &str) -> Result<String, String> {
    git_dir(git, dir, "--git-common-dir")
}

pub fn top_level(git: &Git, dir: &str) -> Result<String, String> {
    git_dir(git, dir, "--show-toplevel")
}

fn is_no_repository(r: &GitResult) -> bool {
    matches!(r.outcome, Outcome::Exit(_)) && r.err.lines().any(|l| l.starts_with("fatal: not a git repository (or any"))
}

pub fn can_create(git: &Git, folder: &str) -> Result<bool, String> {
    if is_worktree(folder) || !matches!(git.fs.kind(folder)?, Kind::Dir | Kind::Link) {
        return Ok(false);
    }
    let r = git.run(folder, &["rev-parse", "--is-inside-work-tree"]);
    if is_no_repository(&r) {
        return Ok(false);
    }
    match (r.ok(), r.line()) {
        (true, "true") => git.fs.same(&git_dir(git, folder, "--git-dir")?, &common_dir(git, folder)?),
        (true, "false") => Ok(false),
        (true, _) => Err("git rev-parse failed: unclear answer".into()),
        _ => Err(format!("git rev-parse failed: {}", r.reason())),
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Readiness {
    Unknown,
    Plain,
    Repository { changed: Result<bool, String> },
    Failed(String),
}

impl Readiness {
    pub fn note(&self, name: &str) -> Option<String> {
        match self {
            Readiness::Repository { changed: Ok(true) } => Some(format!("Uncommitted changes in {name} are not in the new worktree.")),
            Readiness::Repository { changed: Err(e) } => Some(format!("Couldn’t check {name} for uncommitted changes: {e}. They would not be in the new worktree.")),
            Readiness::Failed(e) => Some(format!("Couldn’t check whether {name} can have a worktree: {e}. Send again to retry, or turn Worktree off to work in {name}.")),
            _ => None,
        }
    }

    pub fn needs_check(&self) -> bool {
        matches!(self, Readiness::Unknown | Readiness::Failed(_))
    }
}

pub fn readiness(git: &Git, folder: &str) -> Readiness {
    match can_create(git, folder) {
        Ok(true) => Readiness::Repository { changed: changed(git, folder) },
        Ok(false) => Readiness::Plain,
        Err(e) => Readiness::Failed(e),
    }
}

pub fn changed(git: &Git, folder: &str) -> Result<bool, String> {
    if locate(folder).is_some_and(|p| pull_request_number(&p.root, &p.path).is_some()) {
        git_filters::check(git, folder, &load_list(git, folder)?)?;
    }
    let r = git.run(folder, &["-c", "status.showUntrackedFiles=all", "status", "--porcelain", "--ignore-submodules=none"]);
    if r.ok() {
        Ok(!r.out.trim().is_empty())
    } else {
        Err(format!("git status failed: {}", r.reason()))
    }
}

pub fn exclude(git: &Git, common: &str) {
    let info = format!("{common}/info");
    let file = format!("{info}/exclude");
    let Ok(bytes) = git.fs.read(&file) else {
        return;
    };
    let bytes = bytes.unwrap_or_default();
    if bytes.split(|b| *b == b'\n').any(|l| l.trim_ascii() == EXCLUDE_LINE.as_bytes()) {
        return;
    }
    let newline = if bytes.windows(2).any(|w| w == b"\r\n") { "\r\n" } else { "\n" };
    let lead = if bytes.is_empty() || bytes.ends_with(b"\n") { "" } else { newline };
    let _ = git.fs.append(&info, &file, format!("{lead}{EXCLUDE_LINE}{newline}").as_bytes());
}

pub fn opened_root(git: &Git, folder: &str, top: &str) -> String {
    let top = clean(top);
    let r = git.run(folder, &["rev-parse", "--show-prefix"]);
    if !r.ok() {
        return top;
    }
    let mut root = clean(folder);
    for _ in r.line().split('/').filter(|p| !p.is_empty()) {
        root = crate::util::parent_path(&root);
    }
    if git.fs.same(&root, &top).unwrap_or(false) { root } else { top }
}

pub fn main_root(git: &Git, folder: &str, list: &[Entry]) -> Result<String, String> {
    let first = &list[0];
    if !first.bare && git.fs.exists(&format!("{}/.git", first.path))? {
        return Ok(opened_root(git, folder, &first.path));
    }
    let top = top_level(git, folder)?;
    Ok(opened_root(git, folder, &top))
}

pub fn ref_sha(git: &Git, dir: &str, name: &str) -> Result<Option<String>, String> {
    let r = git.run(dir, &["for-each-ref", "--format=%(refname) %(objectname)", name]);
    if !r.ok() {
        return Err(format!("git for-each-ref failed: {}", r.reason()));
    }
    Ok(r.out.lines().filter_map(|l| l.split_once(' ')).find(|(n, _)| *n == name).map(|(_, sha)| sha.to_string()))
}

pub fn added_despite(git: &Git, add: &GitResult, folder: &str, path: &str, branch: &str, head: &str) -> bool {
    if !matches!(add.outcome, Outcome::Exit(_)) {
        return false;
    }
    let Ok(list) = load_list(git, folder) else {
        return false;
    };
    matches!(find(git, &list, path), Ok(Some(e)) if e.locked.is_none() && !e.prunable && e.branch.as_deref() == Some(branch) && e.head.as_deref() == Some(head))
}

pub fn create(git: &Git, folder: &str, title: &str) -> Result<SessionWorktree, String> {
    let folder = clean(folder);
    let top = git.run(&folder, &["rev-parse", "--show-toplevel"]);
    if is_no_repository(&top) || top.ok() && top.line().is_empty() {
        return Err(format!("{folder} is not a git repository"));
    }
    if !top.ok() {
        return Err(format!("git rev-parse failed: {}", top.reason()));
    }
    let common = common_dir(git, &folder)?;
    let root = opened_root(git, &folder, top.line());
    let home = main_root(git, &folder, &load_list(git, &folder)?)?;
    let gate = lock(git, &common)?;
    let _held = gate.lock().unwrap_or_else(|e| e.into_inner());
    exclude(git, &common);
    let head = git.run(&folder, &["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]);
    if matches!(head.outcome, Outcome::Timeout | Outcome::NotStarted) {
        return Err(format!("git rev-parse failed: {}", head.reason()));
    }
    if !head.ok() {
        return Err("The repository has no commits yet".into());
    }
    let mut free = None;
    for _ in 0..5 {
        let name = format!("{}-{}", slug(title), hex());
        let path = format!("{home}/.claude/worktrees/{name}");
        let branch = format!("claude/{name}");
        if !git.fs.exists(&path)? && ref_sha(git, &folder, &format!("refs/heads/{branch}"))?.is_none() {
            free = Some((name, path, branch));
            break;
        }
    }
    let Some((name, path, branch)) = free else {
        return Err("git worktree add failed".into());
    };
    let add = git.run(&folder, &["worktree", "add", "--no-track", "-b", &branch, &path, "HEAD"]);
    let mut warning = None;
    if !add.ok() {
        if added_despite(git, &add, &folder, &path, &branch, head.line()) {
            warning = Some(add.reason());
        } else {
            let mut message = match add.outcome {
                Outcome::Exit(_) if add.err.trim().is_empty() => "git worktree add failed".to_string(),
                Outcome::Exit(_) => add.err.trim().to_string(),
                _ => format!("git worktree add failed: {}", add.reason()),
            };
            if load_list(git, &folder).is_ok_and(|l| matches!(find(git, &l, &path), Ok(Some(_)))) {
                message.push_str(&format!("\nThe folder {path} is registered as a worktree and was left in place."));
            }
            return Err(message);
        }
    }
    let mut work_folder = path.clone();
    if let Some(below) = folder.strip_prefix(&format!("{root}/")) {
        let same = format!("{path}/{below}");
        if git.fs.kind(&same).is_ok_and(|k| k == Kind::Dir) {
            work_folder = same;
        }
    }
    Ok(SessionWorktree { path, work_folder, branch, name, warning })
}

#[cfg(test)]
mod tests {
    use super::super::worktree_safety::{removable, WorktreeUse};
    use super::super::worktree_sandbox::{failing, g, script, Sandbox};
    use super::*;

    fn text(path: &str) -> String {
        std::fs::read_to_string(path).unwrap()
    }

    #[test]
    fn slugs() {
        for (from, to) in [
            ("Second test", "second-test"),
            ("Fix login crash on iOS 18!", "fix-login-crash-on-ios"),
            ("one two three four five six seven eight", "one-two-three-four-five"),
            ("!!! ???", "session"),
            ("", "session"),
            ("Падение приложения", "padenie-prilozenia"),
            ("Crème brûlée", "creme-brulee"),
            ("Straße Łódź", "strasse-lodz"),
            ("修正 bug 🙂", "bug"),
        ] {
            assert_eq!(slug(from), to);
        }
        assert_eq!(slug(&"x".repeat(200)).len(), 40);
        assert!(!slug(&format!("{} yy", "x".repeat(39))).ends_with('-'));
    }

    #[test]
    fn creates_a_worktree_and_leaves_the_checkout_alone() {
        let s = Sandbox::new();
        let git = Git::shared();
        let clone = s.clone_dir();
        std::fs::write(format!("{clone}/a.txt"), "changed").unwrap();
        let before = g(&clone, &["status", "--porcelain"]);
        assert_eq!(can_create(&git, &clone), Ok(true));
        assert_eq!(changed(&git, &clone), Ok(true));
        let wt = create(&git, &clone, "Fix login").unwrap();
        assert_eq!(wt.path, format!("{clone}/.claude/worktrees/{}", wt.name));
        let hex = wt.name.strip_prefix("fix-login-").unwrap();
        assert!(hex.len() == 6 && hex.chars().all(|c| c.is_ascii_hexdigit()));
        assert_eq!(wt.branch, format!("claude/{}", wt.name));
        assert_eq!(wt.work_folder, wt.path);
        assert_eq!(wt.warning, None);
        assert_eq!(g(&wt.path, &["branch", "--show-current"]), wt.branch);
        assert_eq!(g(&clone, &["for-each-ref", "--format=%(upstream)", &format!("refs/heads/{}", wt.branch)]), "");
        assert_eq!(g(&clone, &["branch", "--show-current"]), "main");
        assert_eq!(g(&clone, &["status", "--porcelain"]), before);
        assert_eq!(text(&format!("{}/a.txt", wt.path)), "a");
        create(&git, &clone, "Fix login").unwrap();
        assert_eq!(text(&format!("{clone}/.git/info/exclude")).lines().filter(|l| *l == EXCLUDE_LINE).count(), 1);
        assert_eq!(can_create(&git, &wt.path), Ok(false));
        assert_eq!(locate(&wt.path).unwrap().root, clone);
    }

    #[test]
    fn exclude_keeps_the_file_and_its_line_endings() {
        let s = Sandbox::new();
        let git = Git::shared();
        let common = format!("{}/.git", s.clone_dir());
        let file = format!("{common}/info/exclude");
        std::fs::write(&file, "one\r\ntwo").unwrap();
        exclude(&git, &common);
        exclude(&git, &common);
        assert_eq!(text(&file), "one\r\ntwo\r\n/.claude/worktrees/\r\n");
        std::fs::remove_dir_all(format!("{common}/info")).unwrap();
        exclude(&git, &common);
        assert_eq!(text(&file), "/.claude/worktrees/\n");
    }

    #[test]
    fn starts_in_the_same_subfolder() {
        let s = Sandbox::new();
        let git = Git::shared();
        let clone = s.clone_dir();
        let wt = create(&git, &format!("{clone}/sub"), "x").unwrap();
        assert_eq!(wt.path, format!("{clone}/.claude/worktrees/{}", wt.name));
        assert_eq!(wt.work_folder, format!("{}/sub", wt.path));
        std::fs::create_dir_all(format!("{clone}/local")).unwrap();
        let other = create(&git, &format!("{clone}/local"), "x").unwrap();
        assert_eq!(other.work_folder, other.path);
    }

    #[test]
    fn handles_odd_paths_and_links() {
        let s = Sandbox::new();
        let git = Git::shared();
        let odd = format!("{}/work/it's проект 1", s.root);
        g(&s.root, &["clone", "--quiet", &s.origin(), &odd]);
        let link = format!("{}/shortcut", s.root);
        std::os::unix::fs::symlink(&odd, &link).unwrap();
        let wt = create(&git, &odd, "Падение").unwrap();
        assert!(wt.path.starts_with(&odd));
        assert_eq!(text(&format!("{}/a.txt", wt.path)), "a");
        assert!(create(&git, &link, "x").unwrap().path.starts_with(&link));
        assert_eq!(removable(&git, &odd, &WorktreeUse::default()).unwrap().len(), 2);
    }

    #[test]
    fn refuses_folders_without_commits_or_repositories() {
        let s = Sandbox::empty();
        let git = Git::shared();
        assert_eq!(can_create(&git, &s.root), Ok(false));
        assert_eq!(can_create(&git, &format!("{}/missing", s.root)), Ok(false));
        assert_eq!(create(&git, &s.root, "x"), Err(format!("{} is not a git repository", s.root)));
        let empty = format!("{}/empty", s.root);
        std::fs::create_dir_all(&empty).unwrap();
        g(&empty, &["init", "--quiet"]);
        assert_eq!(create(&git, &empty, "x"), Err("The repository has no commits yet".into()));
    }

    #[test]
    fn failed_check_is_not_a_plain_folder() {
        let s = Sandbox::new();
        let clone = s.clone_dir();
        let git = Git::shared();
        assert_eq!(readiness(&git, &clone), Readiness::Repository { changed: Ok(false) });
        assert_eq!(readiness(&git, &s.root), Readiness::Plain);
        for command in ["--is-inside-work-tree", "--git-dir", "--git-common-dir"] {
            for failure in [GitResult::timed_out(), GitResult::not_started("no git"), GitResult::exited(1, "Portal call failed"), GitResult::exited(128, "fatal: detected dubious ownership"), GitResult::success("", "")] {
                let broken = failing(move |a| a.contains(&command).then(|| failure.clone()));
                let found = readiness(&broken, &clone);
                assert!(matches!(found, Readiness::Failed(_)) && found.needs_check(), "{command}");
                assert!(found.note("r").unwrap().contains("Couldn’t check"));
            }
        }
        let no_status = failing(|a| a.contains(&"status").then(GitResult::timed_out));
        let found = readiness(&no_status, &clone);
        assert_eq!(found, Readiness::Repository { changed: Err("git status failed: timed out".into()) });
        assert!(found.note("r").unwrap().contains("timed out"));
        std::fs::remove_dir_all(format!("{clone}/.git")).unwrap();
        std::fs::write(format!("{clone}/.git"), "gitdir: /nowhere").unwrap();
        assert!(matches!(readiness(&git, &clone), Readiness::Failed(_)));
        assert!(create(&git, &clone, "x").unwrap_err().starts_with("git rev-parse failed"));
    }

    #[test]
    fn failed_add_is_reported_and_deletes_nothing() {
        let s = Sandbox::new();
        let clone = s.clone_dir();
        let is_add = |a: &[&str]| a.starts_with(&["worktree", "add"]);
        let full = failing(move |a| is_add(a).then(|| GitResult::exited(128, "fatal: disk full\n")));
        assert_eq!(create(&full, &clone, "x"), Err("fatal: disk full".into()));
        let silent = failing(move |a| is_add(a).then(|| GitResult::exited(1, "")));
        assert_eq!(create(&silent, &clone, "x"), Err("git worktree add failed".into()));
        let late = Git {
            hook: Some(Arc::new(move |dir, a| {
                is_add(a).then(|| {
                    assert!(Git::shared().run(dir, a).ok());
                    GitResult::timed_out()
                })
            })),
            ..Git::default()
        };
        let error = create(&late, &clone, "late").unwrap_err();
        assert!(error.contains("timed out") && error.contains("left in place"), "{error}");
        assert_eq!(removable(&Git::shared(), &clone, &WorktreeUse::default()).unwrap().len(), 1);
    }

    #[test]
    fn failing_post_checkout_hook_is_only_a_warning() {
        let s = Sandbox::new();
        let clone = s.clone_dir();
        script(&format!("{clone}/.git/hooks/post-checkout"), "echo 'npm is missing' >&2\nexit 1");
        let wt = create(&Git::shared(), &clone, "x").unwrap();
        assert!(wt.warning.unwrap().contains("npm is missing"));
        assert_eq!(g(&wt.path, &["branch", "--show-current"]), wt.branch);
        assert_eq!(g(&wt.path, &["status", "--porcelain"]), "");
    }
}
