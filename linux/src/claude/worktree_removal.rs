use super::git_runner::Git;
use super::session_worktree::{lock, ref_sha};
use super::worktree::{fetch_ref, pull_ref};
use super::worktree_paths::{find, load_list};
use super::worktree_safety::{ask, inspect, own, stashes_on, Report, WorktreeUse};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Removal {
    Removed,
    Blocked,
    CheckFailed,
    Changed,
    SaveFailed,
    GitFailed,
    FilesLeft,
}

#[derive(Clone, Debug)]
pub struct Removed {
    pub outcome: Removal,
    pub detail: String,
    pub report: Option<Report>,
    pub saved_branch: Option<String>,
    pub saved_lost_branch: Option<String>,
    pub branch_deleted: bool,
}

impl Removed {
    fn new(outcome: Removal, detail: impl Into<String>, report: Option<Report>) -> Self {
        Removed { outcome, detail: detail.into(), report, saved_branch: None, saved_lost_branch: None, branch_deleted: false }
    }

    pub fn removed(&self) -> bool {
        self.outcome == Removal::Removed
    }
}

pub fn save(git: &Git, dir: &str, branch: &str, sha: &str) -> Result<(), String> {
    if ref_sha(git, dir, &format!("refs/heads/{branch}"))?.as_deref() == Some(sha) {
        return Ok(());
    }
    let r = git.run(dir, &["branch", "--no-track", branch, sha]);
    if r.ok() { Ok(()) } else { Err(r.reason()) }
}

fn same_state(a: &Report, b: &Report) -> bool {
    a.marks == b.marks && a.head == b.head && a.branch == b.branch && a.operation == b.operation
}

fn delete_branch(git: &Git, report: &Report) -> bool {
    let Some(branch) = &report.branch else {
        return false;
    };
    let unused = load_list(git, &report.main).is_ok_and(|l| l.iter().all(|e| e.branch.as_ref() != Some(branch)));
    if !unused || own(git, &report.main, Some(branch), report.pull_request) != Ok(0) {
        return false;
    }
    if !ask(git, &report.main, "stashes", &["stash", "list", "--format=%gd%x09%gs"]).is_ok_and(|l| stashes_on(branch, &l) == 0) {
        return false;
    }
    if !git.run(&report.main, &["update-ref", "-d", &format!("refs/heads/{branch}"), &report.head]).ok() {
        return false;
    }
    if let Some(n) = report.pull_request {
        git.run(&report.main, &["update-ref", "-d", &pull_ref(n)]);
        git.run(&report.main, &["update-ref", "-d", &fetch_ref(n)]);
    }
    true
}

pub fn remove(git: &Git, seen: &Report, delete_changes: bool, used: &WorktreeUse) -> Removed {
    let failure = |e: String| Removed::new(Removal::CheckFailed, e, None);
    let git = &match git.without_hooks() {
        Ok(git) => git,
        Err(e) => return failure(format!("the worktree: {e}")),
    };
    let gate = match lock(git, &seen.common) {
        Ok(gate) => gate,
        Err(e) => return failure(format!("the worktree: {e}")),
    };
    let _held = gate.lock().unwrap_or_else(|e| e.into_inner());
    let now = match inspect(git, &seen.path, used) {
        Ok(now) => now,
        Err(e) => return failure(format!("{}: {}", e.what, e.error)),
    };
    if now.block.is_some() {
        return Removed::new(Removal::Blocked, now.block_detail.clone(), Some(now));
    }
    let unlike_seen = !same_state(&now, seen) || now.own_commits != seen.own_commits || now.lost_commits != seen.lost_commits;
    if unlike_seen || now.has_changes() && !(delete_changes && now.marks_complete) {
        return Removed::new(Removal::Changed, "", Some(now));
    }

    let mut result = Removed::new(Removal::Removed, "", Some(now.clone()));
    if let Some(branch) = now.saved_branch() {
        if let Err(e) = save(git, &now.main, &branch, &now.head) {
            return Removed { outcome: Removal::SaveFailed, detail: e, ..result };
        }
        result.saved_branch = Some(branch);
    }
    if let (Some(branch), Some(sha)) = (now.saved_lost_branch(), &now.newest_lost) {
        if let Err(e) = save(git, &now.main, &branch, sha) {
            return Removed { outcome: Removal::SaveFailed, detail: e, ..result };
        }
        result.saved_lost_branch = Some(branch);
    }
    (used.release)(&now.path);

    let last = match inspect(git, &now.path, used) {
        Ok(last) => last,
        Err(e) => return Removed { outcome: Removal::CheckFailed, detail: format!("{}: {}", e.what, e.error), ..result },
    };
    if last.block.is_some() {
        return Removed { outcome: Removal::Blocked, detail: last.block_detail.clone(), report: Some(last), ..result };
    }
    if !same_state(&last, &now) || last.lost_commits.iter().any(|c| !now.lost_commits.contains(c)) {
        return Removed { outcome: Removal::Changed, report: Some(last), ..result };
    }

    let mut args = vec!["-c", "status.showUntrackedFiles=all", "worktree", "remove"];
    if now.has_changes() {
        args.push("--force");
    }
    args.push(&now.path);
    let r = git.run(&now.main, &args);
    if !r.ok() {
        let unregistered = load_list(git, &now.main).is_ok_and(|l| matches!(find(git, &l, &now.path), Ok(None)));
        if unregistered && git.fs.exists(&now.path).unwrap_or(true) {
            return Removed { outcome: Removal::FilesLeft, detail: now.path.clone(), ..result };
        }
        return Removed { outcome: Removal::GitFailed, detail: r.reason(), ..result };
    }
    result.branch_deleted = now.deletes_branch() && delete_branch(git, &now);
    result
}
