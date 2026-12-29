use crate::api::models::{PullRequestDetail, RepoRef};
use crate::fix_prompt;
use crate::util::{last_component, parent_path};

use super::git_filters;
use super::git_runner::{Git, Outcome};
use super::host_fs::{clean, Kind};
use super::session_worktree::{added_despite, common_dir, exclude, lock, main_root, ref_sha, top_level};
use super::worktree_paths::{find, load_list, Entry};
use super::worktree_safety::{ask, hidden, operation};

#[derive(Clone, Debug, Default, PartialEq)]
pub struct PrWorktree {
    pub path: String,
    pub branch: String,
    pub remote: String,
    pub own_remote: bool,
    pub head_oid: String,
    pub reused: bool,
    pub dirty: bool,
    pub local_commits: usize,
    pub warning: Option<String>,
}

pub fn new_path(main: &str, number: i64) -> String {
    format!("{}/.claude/worktrees/pr-{number}", clean(main))
}

pub fn legacy_path(main: &str, number: i64) -> String {
    let main = clean(main);
    format!("{}/{}-worktrees/pr-{number}", parent_path(&main).trim_end_matches('/'), last_component(&main))
}

pub fn branch(number: i64) -> String {
    format!("pullyard/pr-{number}")
}

pub fn pull_ref(number: i64) -> String {
    format!("refs/pullyard/pr/{number}")
}

pub fn fetch_ref(number: i64) -> String {
    format!("refs/pullyard/fetch/{number}")
}

pub fn remote(repo: &RepoRef, remotes: &str) -> Option<(String, bool)> {
    let target = repo.full().to_lowercase();
    let lines: Vec<(&str, &str)> = remotes.lines().filter_map(|l| l.split_once('\t')).collect();
    let leads_there = |url: &str| {
        let url = url.to_lowercase();
        let url = url.strip_suffix(".git").unwrap_or(&url);
        url.ends_with(&format!("/{target}")) || url.ends_with(&format!(":{target}"))
    };
    let (name, _) = lines.iter().find(|(_, rest)| rest.split(" (fetch)").next().is_some_and(|url| url != *rest && leads_there(url)))?;
    let pushes: Vec<&str> = lines.iter().filter(|(n, _)| n == name).filter_map(|(_, rest)| rest.strip_suffix(" (push)")).collect();
    Some((name.to_string(), !pushes.is_empty() && pushes.into_iter().all(leads_there)))
}

fn own(git: &Git, dir: &str, from: &str, head: &str, number: i64) -> Result<usize, String> {
    let known = pull_ref(number);
    let mut args = vec!["rev-list", "--count", from, "--not", head];
    if ref_sha(git, dir, &known)?.is_some() {
        args.push(&known);
    }
    args.push("--remotes");
    let answer = git.ask(dir, &args)?;
    answer.parse().map_err(|_| format!("git rev-list failed: unexpected answer {answer}"))
}

fn keep_commits(git: &Git, dir: &str, from: &str, sha: &str, head: &str, number: i64) -> Result<(), String> {
    if own(git, dir, from, head, number)? == 0 {
        return Ok(());
    }
    let saved = format!("{}-saved-{}", branch(number), &sha[..sha.len().min(7)]);
    super::worktree_removal::save(git, dir, &saved, sha).map_err(|e| format!("git branch failed: {e}"))
}

fn foreign(path: &str) -> String {
    format!("{path} already exists and is not a worktree of this repository.")
}

pub fn prepare(git: &Git, clone: &str, repo: &RepoRef, number: i64, expected: &str) -> Result<PrWorktree, String> {
    let git = &git.without_hooks()?;
    let common = common_dir(git, clone)?;
    let gate = lock(git, &common)?;
    let _held = gate.lock().unwrap_or_else(|e| e.into_inner());
    let list = load_list(git, clone)?;
    git_filters::check(git, clone, &list)?;
    let known = remote(repo, &git.ask(clone, &["remote", "-v"])?);
    let (remote, own_remote) = known.clone().unwrap_or_else(|| ("origin".into(), false));
    git.ask(clone, &["fetch", "--quiet", &remote, &format!("+refs/pull/{number}/head:{}", fetch_ref(number))])?;
    let head = git.ask(clone, &["rev-parse", "--verify", &format!("{}^{{commit}}", fetch_ref(number))])?;
    if known.is_none() && head != expected {
        return Err(format!("No remote of this clone leads to {}, and origin has another commit for pull request #{number}. Refresh the pull request or choose a clone of {}.", repo.full(), repo.full()));
    }
    let branch = branch(number);
    let root = main_root(git, clone, &list)?;
    let path = new_path(&root, number);
    for place in [path.clone(), legacy_path(&root, number)] {
        let kind = git.fs.kind(&place)?;
        let entry = find(git, &list, &place)?;
        if kind == Kind::Link && (entry.is_some() || place == path) {
            return Err(format!("{place} is a link. Remove it first."));
        }
        let Some(entry) = entry else {
            continue;
        };
        if kind != Kind::Missing {
            let kept = reuse(git, &list, place, branch, &head, number)?;
            return Ok(PrWorktree { remote, own_remote, ..kept });
        }
        if let Some(sha) = entry.head.as_deref().filter(|_| entry.detached) {
            keep_commits(git, clone, sha, sha, &head, number)?;
        }
        git.ask(clone, &["worktree", "remove", &entry.path])?;
    }
    if git.fs.exists(&path)? {
        return Err(foreign(&path));
    }
    let full = format!("refs/heads/{branch}");
    if let Some(tip) = ref_sha(git, clone, &full)? {
        keep_commits(git, clone, &full, &tip, &head, number)?;
    }
    exclude(git, &common);
    let add = git.run(clone, &["-c", "submodule.recurse=false", "worktree", "add", "--quiet", "-B", &branch, &path, &head]);
    let warning = added_despite(git, &add, clone, &path, &branch, &head).then(|| add.reason());
    if !add.ok() && warning.is_none() {
        return Err(format!("git worktree failed: {}", add.reason()));
    }
    git.ask(clone, &["update-ref", &pull_ref(number), &head])?;
    Ok(PrWorktree { path, branch, remote, own_remote, head_oid: head, warning, ..PrWorktree::default() })
}

fn is_intact(git: &Git, path: &str) -> Result<bool, String> {
    Ok(git.fs.kind(&format!("{path}/.git"))? == Kind::File && git.fs.same(&top_level(git, path)?, path)?)
}

fn is_on(git: &Git, path: &str, branch: &str, head: &str) -> Result<bool, String> {
    let symbolic = git.run(path, &["symbolic-ref", "-q", "HEAD"]);
    if !matches!(symbolic.outcome, Outcome::Ok | Outcome::Exit(1)) {
        return Err(format!("git symbolic-ref failed: {}", symbolic.reason()));
    }
    Ok(symbolic.line() == format!("refs/heads/{branch}") && git.ask(path, &["rev-parse", "HEAD"])? == head)
}

fn local_commits(git: &Git, path: &str, branch: &str, head: &str, number: i64) -> Result<usize, String> {
    let here = own(git, path, "HEAD", head, number)?;
    let full = format!("refs/heads/{branch}");
    match ref_sha(git, path, &full)? {
        Some(_) => Ok(here.max(own(git, path, &full, head, number)?)),
        None => Ok(here),
    }
}

fn has_edits(git: &Git, path: &str) -> Result<bool, String> {
    let text = |e: super::worktree_safety::CheckFailed| e.error;
    let status = ask(git, path, "", &["-c", "status.showUntrackedFiles=all", "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none"]).map_err(text)?;
    Ok(!status.trim().is_empty() || !hidden(git, path).map_err(text)?.0.is_empty() || operation(git, path).map_err(text)?.is_some())
}

fn reuse(git: &Git, list: &[Entry], path: String, branch: String, head: &str, number: i64) -> Result<PrWorktree, String> {
    if !is_intact(git, &path)? {
        return Err(foreign(&path));
    }
    git_filters::check(git, &path, list)?;
    let own = local_commits(git, &path, &branch, head, number);
    let dirty = own.is_err() || has_edits(git, &path).unwrap_or(true);
    let local_commits = own.unwrap_or(0);
    if !dirty && local_commits == 0 && !is_on(git, &path, &branch, head)? {
        git.ask(&path, &["-c", "submodule.recurse=false", "checkout", "--quiet", "--no-overwrite-ignore", "-B", &branch, head])?;
    }
    let current = git.ask(&path, &["rev-parse", "HEAD"])?;
    if current == head {
        git.ask(&path, &["update-ref", &pull_ref(number), head])?;
    }
    Ok(PrWorktree { path, branch, head_oid: current, reused: true, dirty, local_commits, ..PrWorktree::default() })
}

pub fn target(git: &Git, clone: &str, number: i64) -> (String, bool) {
    let look = || -> Result<(String, bool), String> {
        let list = load_list(git, clone)?;
        let root = main_root(git, clone, &list)?;
        for place in [new_path(&root, number), legacy_path(&root, number)] {
            if git.fs.kind(&place)? == Kind::Dir && find(git, &list, &place)?.is_some() {
                return Ok((place, true));
            }
        }
        Ok((new_path(&root, number), false))
    };
    look().unwrap_or_else(|_| (new_path(clone, number), false))
}

pub fn adapt(prompt: &str, worktree: &PrWorktree, pr: &PullRequestDetail, repo: &RepoRef) -> String {
    let short: String = worktree.head_oid.chars().take(12).collect();
    let mut note = format!(
        "You are working in an isolated git worktree at {} on local branch {}, checked out at the pull request head {}. Do not run `gh pr checkout` and do not switch branches; my main checkout is not affected.",
        worktree.path, worktree.branch, short
    );
    if worktree.dirty {
        note.push_str(" The worktree already has uncommitted changes from an earlier session; keep them unless they conflict with this task.");
    }
    match worktree.local_commits {
        0 => {}
        1 => note.push_str(" The worktree has 1 local commit that is not on the pull request; do not reset or drop it."),
        n => note.push_str(&format!(" The worktree has {n} local commits that are not on the pull request; do not reset or drop them.")),
    }
    let before = fix_prompt::before_starting_step(pr.number);
    let step = fix_prompt::checkout_step(pr.number);
    let out = if prompt.contains(&before) {
        prompt.replace(&before, &format!("Before starting: {note}"))
    } else if prompt.contains(&step) {
        prompt.replace(&step, &note)
    } else {
        format!("{note}\n\n{prompt}")
    };
    let push = fix_prompt::ask_before_push(pr, repo).unwrap_or_else(|| {
        if !worktree.own_remote || !fix_prompt::plain_name(&worktree.remote) {
            "ask me before pushing: no remote of this clone is known to push to the repository of this pull request".into()
        } else if fix_prompt::plain_name(&pr.head_ref_name) {
            format!("`git push {} HEAD:{}`", worktree.remote, pr.head_ref_name)
        } else {
            "ask me before pushing: the branch name has unusual characters, so do not put it in a command".into()
        }
    });
    out.replace("(`git push`)", &format!("({push})"))
}

#[cfg(test)]
#[path = "worktree_tests.rs"]
mod tests;
