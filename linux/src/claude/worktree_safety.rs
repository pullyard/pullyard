use std::collections::HashSet;

use super::git_filters;
use super::git_runner::{Git, Outcome};
use super::host_fs::{clean, holds, Kind, Mark};
use super::session_worktree::{common_dir, git_dir, ref_sha, top_level};
use super::worktree::{branch as pull_branch, new_path, legacy_path, pull_ref};
use super::worktree_paths::{find, parse_list, Entry};

pub const FINGERPRINT_LIMIT: usize = 2000;
const SAVED_LIMIT: usize = 20;
const SCAN_LIMIT: usize = 1_000_000;
const SHA_BATCH: usize = 200;
const BUILD_FOLDERS: [&str; 11] = ["node_modules", "target", "bin", "obj", "build", "dist", ".venv", ".gradle", "__pycache__", ".dart_tool", ".next"];
const OPERATIONS: [(&str, &str); 6] =
    [("rebase-merge", "rebase"), ("rebase-apply", "rebase"), ("MERGE_HEAD", "merge"), ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"), ("BISECT_LOG", "bisect")];
const INCOMPLETE: [&str; 6] = ["error:", "fatal:", "could not open", "cannot open", "unable to", "permission denied"];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Block {
    NotRemovable,
    OpenSession,
    InUse,
    Locked,
    Submodules,
    NestedRepository,
    LostCommits,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CheckFailed {
    pub what: String,
    pub error: String,
}

pub type Checked<T> = Result<T, CheckFailed>;

fn failed(what: &str, error: impl Into<String>) -> CheckFailed {
    CheckFailed { what: what.to_string(), error: error.into() }
}

type Question = Box<dyn Fn(&str) -> Result<bool, String> + Send + Sync>;

pub struct WorktreeUse {
    pub session_open: Question,
    pub is_project: Question,
    pub in_use: Option<Question>,
    pub release: Box<dyn Fn(&str) + Send + Sync>,
    pub scan_limit: usize,
}

impl Default for WorktreeUse {
    fn default() -> Self {
        WorktreeUse { session_open: Box::new(|_| Ok(false)), is_project: Box::new(|_| Ok(false)), in_use: None, release: Box::new(|_| {}), scan_limit: SCAN_LIMIT }
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Report {
    pub main: String,
    pub common: String,
    pub path: String,
    pub block: Option<Block>,
    pub block_detail: String,
    pub changed: Vec<String>,
    pub operation: Option<String>,
    pub ignored: Vec<String>,
    pub build_files: bool,
    pub branch: Option<String>,
    pub head: String,
    pub own_commits: usize,
    pub stashes: usize,
    pub pull_request: Option<i64>,
    pub branch_is_ours: bool,
    pub lost_commits: Vec<String>,
    pub lost_tips: Vec<String>,
    pub marks: Vec<Mark>,
    pub marks_complete: bool,
}

fn short(sha: &str) -> &str {
    &sha[..sha.len().min(7)]
}

impl Report {
    pub fn name(&self) -> String {
        crate::util::last_component(&self.path)
    }

    pub fn has_changes(&self) -> bool {
        !self.changed.is_empty() || self.operation.is_some()
    }

    pub fn deletes_branch(&self) -> bool {
        self.branch.is_some() && self.branch_is_ours && self.own_commits == 0 && self.stashes == 0
    }

    pub fn saved_branch(&self) -> Option<String> {
        (self.branch.is_none() && self.own_commits > 0).then(|| format!("pullyard/saved-{}-{}", self.name(), short(&self.head)))
    }

    pub fn saved_lost_branches(&self) -> Vec<String> {
        self.lost_tips.iter().map(|sha| format!("pullyard/saved-{}", short(sha))).collect()
    }

    fn blocked(self, block: Block, detail: &str) -> Report {
        Report { block: Some(block), block_detail: detail.to_string(), ..self }
    }
}

pub fn ask(git: &Git, dir: &str, what: &str, args: &[&str]) -> Checked<String> {
    let r = git.run(dir, args);
    if !r.ok() {
        return Err(failed(what, r.reason()));
    }
    if r.unreadable {
        return Err(failed(what, "a file name could not be read"));
    }
    let err = r.err.to_lowercase();
    if INCOMPLETE.iter().any(|m| err.contains(m)) {
        return Err(failed(what, r.err.trim()));
    }
    Ok(r.out)
}

pub fn parse_status(raw: &str) -> Result<Vec<String>, String> {
    let mut files = vec![];
    let mut parts = raw.split('\0');
    while let Some(entry) = parts.next() {
        if entry.is_empty() {
            continue;
        }
        let b = entry.as_bytes();
        if b.len() < 4 || b[2] != b' ' || !b[0].is_ascii() || !b[1].is_ascii() {
            return Err("unexpected status line".into());
        }
        if matches!(b[0], b'R' | b'C') || matches!(b[1], b'R' | b'C') {
            parts.next();
        }
        if !entry.starts_with("!!") {
            files.push(entry[3..].to_string());
        }
    }
    Ok(files)
}

pub fn parse_ignored(raw: &str) -> Vec<String> {
    raw.split('\0').filter_map(|e| e.strip_prefix("!! ")).map(str::to_string).collect()
}

fn parse_hidden(raw: &str, exists: impl Fn(&str) -> Result<bool, String>) -> Result<Vec<String>, String> {
    let mut files: Vec<String> = vec![];
    for entry in raw.split('\0').filter(|e| !e.is_empty()) {
        let b = entry.as_bytes();
        if b.len() < 3 || b[1] != b' ' || !b[0].is_ascii_alphabetic() && b[0] != b'?' {
            return Err("unexpected file line".into());
        }
        let file = &entry[2..];
        if (b[0].is_ascii_lowercase() || b[0] == b'S' && exists(file)?) && !files.iter().any(|f| f == file) {
            files.push(file.to_string());
        }
    }
    Ok(files)
}

pub fn is_build_folder(ignored: &str) -> bool {
    ignored.strip_suffix('/').is_some_and(|f| BUILD_FOLDERS.contains(&f.rsplit('/').next().unwrap_or(f)))
}

pub fn stashes_on(branch: &str, list: &str) -> usize {
    let last = branch.rsplit('/').next().unwrap_or(branch);
    let on = |subject: &str| [branch, last].iter().any(|n| subject.starts_with(&format!("WIP on {n}:")) || subject.starts_with(&format!("On {n}:")));
    list.lines().filter_map(|l| l.split_once('\t')).filter(|(_, subject)| on(subject)).count()
}

pub fn operation(git: &Git, path: &str) -> Checked<Option<String>> {
    let what = "for an unfinished operation";
    for (marker, name) in OPERATIONS {
        let answer = ask(git, path, what, &["rev-parse", "--git-path", marker])?;
        let answer = answer.trim_end_matches(['\r', '\n']);
        if answer.is_empty() {
            return Err(failed(what, "empty answer"));
        }
        let full = if answer.starts_with('/') { answer.to_string() } else { format!("{path}/{answer}") };
        if git.fs.exists(&full).map_err(|e| failed(what, e))? {
            return Ok(Some(name.to_string()));
        }
    }
    Ok(None)
}

pub fn hidden(git: &Git, path: &str) -> Checked<(Vec<String>, String)> {
    let what = "for hidden changes";
    let raw = ask(git, path, what, &["ls-files", "-v", "-z"])?;
    let files = parse_hidden(&raw, |f| git.fs.exists(&format!("{path}/{f}"))).map_err(|e| failed(what, e))?;
    Ok((files, raw))
}

pub fn own(git: &Git, dir: &str, branch: Option<&str>, number: Option<i64>) -> Checked<usize> {
    let what = "for commits that exist only here";
    let from = branch.map(|b| format!("refs/heads/{b}")).unwrap_or_else(|| "HEAD".into());
    let skip = branch.map(|b| format!("--exclude={}", glob_escaped(b)));
    let known = known_pull(git, dir, number, what)?;
    let mut args = vec!["rev-list", "--count", from.as_str(), "--not"];
    args.extend(skip.as_deref());
    args.extend(["--branches", "--remotes"]);
    args.extend(known.as_deref());
    let answer = ask(git, dir, what, &args)?;
    answer.trim().parse().map_err(|_| failed(what, format!("unexpected answer {}", answer.trim())))
}

fn glob_escaped(branch: &str) -> String {
    branch.chars().flat_map(|c| if "*?[\\".contains(c) { vec!['\\', c] } else { vec![c] }).collect()
}

fn known_pull(git: &Git, dir: &str, number: Option<i64>, what: &str) -> Checked<Option<String>> {
    let Some(name) = number.map(pull_ref) else {
        return Ok(None);
    };
    Ok(ref_sha(git, dir, &name).map_err(|e| failed(what, e))?.map(|_| name))
}

fn is_sha(s: &str) -> bool {
    s.len() >= 40 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn shas(raw: &str, what: &str) -> Checked<Vec<String>> {
    raw.lines().map(|l| if is_sha(l) { Ok(l.to_string()) } else { Err(failed(what, format!("unexpected answer {l}"))) }).collect()
}

fn lost(git: &Git, dir: &str, number: Option<i64>) -> Checked<(Vec<String>, Vec<String>)> {
    let what = "for commits that are only in the history of this worktree";
    let tips = shas(&ask(git, dir, what, &["rev-list", "--walk-reflogs", "HEAD"])?, what)?;
    let pull = known_pull(git, dir, number, what)?;
    let mut seen = HashSet::new();
    let unique: Vec<&str> = tips.iter().map(String::as_str).filter(|t| seen.insert(*t)).collect();
    let (mut found, mut parents): (HashSet<String>, HashSet<String>) = Default::default();
    for batch in unique.chunks(SHA_BATCH) {
        let mut args = vec!["rev-list", "--parents"];
        args.extend(batch);
        args.extend(["--not", "HEAD", "--branches", "--remotes", "--tags"]);
        args.extend(pull.as_deref());
        for line in ask(git, dir, what, &args)?.lines() {
            let mut commits = shas(&line.replace(' ', "\n"), what)?.into_iter();
            found.extend(commits.next());
            parents.extend(commits);
        }
    }
    let heads: Vec<String> = unique.iter().filter(|t| found.contains(**t) && !parents.contains(**t)).map(|t| t.to_string()).collect();
    let mut all: Vec<String> = found.into_iter().collect();
    all.sort();
    if heads.len() != all.iter().filter(|c| !parents.contains(*c)).count() || all.is_empty() != heads.is_empty() {
        return Err(failed(what, "unexpected answer"));
    }
    Ok((all, heads))
}

pub fn pull_request_number(main: &str, path: &str) -> Option<i64> {
    let name = crate::util::last_component(path);
    let n = name.strip_prefix("pr-")?.parse::<i64>().ok().filter(|n| *n > 0 && name == format!("pr-{n}"))?;
    (path == new_path(main, n) || path == legacy_path(main, n)).then_some(n)
}

fn main_of(git: &Git, path: &str, list: &[Entry]) -> Checked<Option<String>> {
    let what = "the worktree";
    let bad = |e: String| failed(what, e);
    let Some(first) = list.first() else {
        return Err(failed(what, "no worktrees listed"));
    };
    let parent = crate::util::parent_path(path);
    let main = if let Some(root) = parent.strip_suffix("/.claude/worktrees") {
        root.to_string()
    } else if let Some(root) = parent.strip_suffix("-worktrees") {
        if pull_request_number(root, path).is_none() {
            return Ok(None);
        }
        root.to_string()
    } else {
        return Ok(None);
    };
    if main.is_empty() || !git.fs.exists(&format!("{main}/.git")).map_err(bad)? {
        return Ok(None);
    }
    let top = top_level(git, &main).map_err(bad)?;
    let common = common_dir(git, &main).map_err(bad)?;
    let own = git_dir(git, &main, "--git-dir").map_err(bad)?;
    if !git.fs.same(&top, &main).map_err(bad)? || !git.fs.same(&common, &common_dir(git, path).map_err(bad)?).map_err(bad)? {
        return Ok(None);
    }
    Ok((first.bare || git.fs.same(&own, &common).map_err(bad)?).then_some(main))
}

fn removable_from(git: &Git, path: &str, list: &[Entry], used: &WorktreeUse) -> Checked<Option<String>> {
    let what = "the worktree";
    let bad = |e: String| failed(what, e);
    if git.fs.kind(path).map_err(bad)? != Kind::Dir {
        return Ok(None);
    }
    let Some(entry) = find(git, list, path).map_err(bad)? else {
        return Ok(None);
    };
    if entry.path == list[0].path || entry.bare || (used.is_project)(path).map_err(bad)? {
        return Ok(None);
    }
    if git.fs.kind(&format!("{path}/.git")).map_err(bad)? != Kind::File {
        return Ok(None);
    }
    let top = top_level(git, path).map_err(bad)?;
    if !git.fs.same(&top, path).map_err(bad)? {
        return Ok(None);
    }
    let own = git_dir(git, path, "--git-dir").map_err(bad)?;
    let common = common_dir(git, path).map_err(bad)?;
    if git.fs.same(&own, &common).map_err(bad)? {
        return Ok(None);
    }
    main_of(git, path, list)
}

fn worktrees(git: &Git, dir: &str) -> Checked<Vec<Entry>> {
    let what = "the worktree";
    let list = parse_list(&ask(git, dir, what, &["worktree", "list", "--porcelain"])?);
    if list.is_empty() { Err(failed(what, "no worktrees listed")) } else { Ok(list) }
}

pub fn removable(git: &Git, folder: &str, used: &WorktreeUse) -> Checked<Vec<Entry>> {
    let list = worktrees(git, folder)?;
    Ok(list.iter().skip(1).filter(|e| matches!(removable_from(git, &e.path, &list, used), Ok(Some(_)))).cloned().collect())
}

pub fn is_removable(git: &Git, path: &str, used: &WorktreeUse) -> bool {
    let path = clean(path);
    worktrees(git, &path).and_then(|list| removable_from(git, &path, &list, used)).is_ok_and(|main| main.is_some())
}

pub fn inspect(git: &Git, worktree: &str, used: &WorktreeUse) -> Checked<Report> {
    let what = "the worktree";
    let bad = |e: String| failed(what, e);
    let git = &git.without_hooks().map_err(bad)?;
    let path = &clean(worktree);
    if !git.fs.exists(path).map_err(bad)? {
        return Err(failed(what, format!("{path} does not exist")));
    }
    let list = worktrees(git, path)?;
    let mut report = Report { path: path.clone(), marks_complete: true, ..Report::default() };
    report.common = common_dir(git, path).map_err(bad)?;
    let Some(main) = removable_from(git, path, &list, used)? else {
        return Ok(report.blocked(Block::NotRemovable, ""));
    };
    report.main = main;
    if (used.session_open)(path).map_err(|e| failed("for open sessions", e))? {
        return Ok(report.blocked(Block::OpenSession, ""));
    }
    let busy = match &used.in_use {
        Some(f) => f(path),
        None => git.fs.program_inside(path),
    };
    if busy.map_err(|e| failed("for programs that use it", e))? {
        return Ok(report.blocked(Block::InUse, path));
    }
    if let Some(reason) = find(git, &list, path).map_err(bad)?.and_then(|e| e.locked.clone()) {
        return Ok(report.blocked(Block::Locked, &reason));
    }
    let real = git.fs.real(path).map_err(bad)?;
    for entry in &list {
        let other = git.fs.real(&entry.path).map_err(bad)?;
        if other != real && holds(&real, &other) {
            return Ok(report.blocked(Block::NestedRepository, &entry.path));
        }
    }

    report.pull_request = pull_request_number(&report.main, path);
    if report.pull_request.is_some() {
        git_filters::check(git, path, &list).map_err(|e| failed("the git filters", e))?;
    }

    let status_args = ["-c", "status.showUntrackedFiles=all", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"];
    let ignored_args = [&status_args[..], &["--ignored=matching"]].concat();
    let status = ask(git, path, "for changed files", &status_args)?;
    let with_ignored = ask(git, path, "for ignored files", &ignored_args)?;
    let mut changed = parse_status(&status).map_err(|e| failed("for changed files", e))?;
    parse_status(&with_ignored).map_err(|e| failed("for ignored files", e))?;
    let (hidden, tags) = hidden(git, path)?;
    changed.extend(hidden.into_iter().filter(|f| !changed.contains(f)).collect::<Vec<_>>());
    let (build, ignored): (Vec<String>, Vec<String>) = parse_ignored(&with_ignored).into_iter().partition(|f| is_build_folder(f));
    report.operation = operation(git, path)?;

    let modules = "for submodules";
    for line in ask(git, path, modules, &["ls-files", "-s", "-z"])?.split('\0').filter(|l| l.starts_with("160000 ")) {
        let (_, folder) = line.split_once('\t').ok_or_else(|| failed(modules, "unexpected file line"))?;
        if git.fs.has_entries(&format!("{path}/{folder}")).map_err(|e| failed(modules, e))? {
            return Ok(report.blocked(Block::Submodules, ""));
        }
    }
    let own_dir = git_dir(git, path, "--git-dir").map_err(|e| failed(modules, e))?;
    if git.fs.has_entries(&format!("{own_dir}/modules")).map_err(|e| failed(modules, e))? {
        return Ok(report.blocked(Block::Submodules, ""));
    }
    if let Some(inner) = git.fs.nested_repository(path, used.scan_limit).map_err(|e| failed("for other repositories inside", e))? {
        return Ok(report.blocked(Block::NestedRepository, &inner));
    }

    let branch_check = "the branch";
    let symbolic = git.run(path, &["symbolic-ref", "-q", "HEAD"]);
    report.branch = match symbolic.outcome {
        Outcome::Ok => match symbolic.line().strip_prefix("refs/heads/").filter(|b| !b.is_empty() && !symbolic.unreadable) {
            Some(b) => Some(b.to_string()),
            None => return Err(failed(branch_check, format!("unexpected answer {}", symbolic.line()))),
        },
        Outcome::Exit(1) if symbolic.err.trim().is_empty() => None,
        _ => return Err(failed(branch_check, symbolic.reason())),
    };
    report.head = ask(git, path, branch_check, &["rev-parse", "--verify", "HEAD^{commit}"])?.trim().to_string();
    if !is_sha(&report.head) {
        return Err(failed(branch_check, format!("unexpected answer {}", report.head)));
    }
    report.own_commits = own(git, path, report.branch.as_deref(), report.pull_request)?;
    if let Some(b) = &report.branch {
        report.stashes = stashes_on(b, &ask(git, path, "stashes", &["stash", "list", "--format=%gd%x09%gs"])?);
        report.branch_is_ours = b.starts_with("claude/") || report.pull_request.is_some_and(|n| *b == pull_branch(n));
    }
    (report.lost_commits, report.lost_tips) = lost(git, path, report.pull_request)?;
    if report.lost_tips.len() > SAVED_LIMIT {
        let count = report.lost_tips.len().to_string();
        return Ok(report.blocked(Block::LostCommits, &count));
    }

    let named: Vec<String> = changed.iter().chain(ignored.iter()).cloned().collect();
    let (files, complete) = git.fs.marks(path, &named, FINGERPRINT_LIMIT).map_err(|e| failed("for changed files", e))?;
    let raw = [status, with_ignored, tags, report.head.clone()].map(|text| Mark { path: String::new(), text });
    report.marks = raw.into_iter().chain(files).collect();
    report.marks_complete = complete;
    report.changed = changed;
    report.ignored = ignored;
    report.build_files = !build.is_empty();
    Ok(report)
}
