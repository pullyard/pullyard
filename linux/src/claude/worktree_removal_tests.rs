use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use super::git_runner::{command_name, Git, GitResult};
use super::host_fs::HostFs;
use super::session_worktree::{create, SessionWorktree};
use super::worktree_paths::locate;
use super::worktree_removal::{remove, Removal, Removed};
use super::worktree_safety::*;
use super::worktree_sandbox::*;

fn make() -> (Sandbox, SessionWorktree) {
    let s = Sandbox::new();
    let wt = create(&Git::shared(), &s.clone_dir(), "Fix login").unwrap();
    (s, wt)
}

fn free() -> WorktreeUse {
    WorktreeUse::default()
}

fn look(path: &str) -> Report {
    inspect(&Git::shared(), path, &free()).unwrap()
}

fn take(report: &Report, changes: bool) -> Removed {
    remove(&Git::shared(), report, changes, &free())
}

fn write(path: String, text: &str) {
    std::fs::create_dir_all(Path::new(&path).parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

fn read(path: String) -> String {
    std::fs::read_to_string(path).unwrap()
}

fn exists(path: &str) -> bool {
    Path::new(path).exists()
}

#[test]
fn clean_worktree_goes_with_its_branch() {
    let (s, wt) = make();
    let report = look(&wt.path);
    assert_eq!((report.block, report.has_changes(), report.own_commits, report.deletes_branch()), (None, false, 0, true));
    let result = take(&report, false);
    assert!(result.removed() && result.branch_deleted, "{}", result.detail);
    assert!(!exists(&wt.path) && !has_branch(&s.clone_dir(), &wt.branch));
    assert_eq!(g(&s.clone_dir(), &["status", "--porcelain"]), "");
}

#[test]
fn own_commit_keeps_the_branch() {
    let (s, wt) = make();
    commit(&wt.path, "n.txt", "n", "mine");
    let report = look(&wt.path);
    assert_eq!((report.own_commits, report.deletes_branch()), (1, false));
    assert!(take(&report, false).removed());
    assert_eq!(g(&s.clone_dir(), &["rev-parse", &wt.branch]), report.head);
}

#[test]
fn commit_held_elsewhere_lets_the_branch_go() {
    let (s, wt) = make();
    commit(&wt.path, "n.txt", "n", "mine");
    g(&s.clone_dir(), &["branch", "keeper", &wt.branch]);
    let report = look(&wt.path);
    assert_eq!(report.own_commits, 0);
    assert!(take(&report, false).branch_deleted);
    assert_eq!(g(&s.clone_dir(), &["rev-parse", "keeper"]), report.head);
}

#[test]
fn pushed_commit_lets_the_branch_go_but_own_names_stay() {
    let (s, wt) = make();
    commit(&wt.path, "n.txt", "n", "mine");
    g(&wt.path, &["push", "--quiet", "origin", "HEAD:refs/heads/pushed"]);
    assert_eq!(look(&wt.path).own_commits, 0);
    g(&wt.path, &["checkout", "--quiet", "-b", "my-own-name"]);
    let report = look(&wt.path);
    assert!(!report.branch_is_ours);
    let result = take(&report, false);
    assert!(result.removed() && !result.branch_deleted);
    assert!(has_branch(&s.clone_dir(), "my-own-name"));
}

#[test]
fn changes_need_the_second_button() {
    for kind in ["new file", "edit", "staged", "deleted", "assume unchanged", "skip worktree"] {
        let (_s, wt) = make();
        let file = format!("{}/a.txt", wt.path);
        match kind {
            "new file" => write(format!("{}/n.txt", wt.path), "n"),
            "edit" => write(file, "changed"),
            "staged" => {
                write(file, "changed");
                g(&wt.path, &["add", "a.txt"]);
            }
            "deleted" => std::fs::remove_file(file).unwrap(),
            _ => {
                g(&wt.path, &["update-index", if kind == "skip worktree" { "--skip-worktree" } else { "--assume-unchanged" }, "a.txt"]);
                write(file, "hidden");
            }
        }
        let report = look(&wt.path);
        assert_eq!(report.changed, [if kind == "new file" { "n.txt" } else { "a.txt" }], "{kind}");
        assert!(report.marks_complete);
        assert_eq!(take(&report, false).outcome, Removal::Changed, "{kind}");
        assert!(exists(&wt.path));
        assert!(take(&report, true).removed(), "{kind}");
        assert!(!exists(&wt.path));
    }
}

#[test]
fn ignored_files_are_named_and_build_folders_summarised() {
    let (_s, wt) = make();
    write(format!("{}/.env", wt.path), "SECRET=1");
    write(format!("{}/node_modules/x/i.js", wt.path), "1");
    write(format!("{}/data/db", wt.path), "1");
    let report = look(&wt.path);
    assert!(!report.has_changes() && report.build_files);
    assert_eq!(report.ignored, [".env", "data/"]);
    write(format!("{}/data/db", wt.path), "longer now");
    assert_eq!(take(&report, false).outcome, Removal::Changed);
    assert!(take(&look(&wt.path), false).removed());
}

#[test]
fn file_made_after_the_check_is_kept() {
    for changed in [false, true] {
        let (_s, wt) = make();
        if changed {
            write(format!("{}/old.txt", wt.path), "o");
        }
        let report = look(&wt.path);
        write(format!("{}/late.txt", wt.path), "late");
        let result = take(&report, changed);
        assert_eq!(result.outcome, Removal::Changed);
        assert!(result.report.unwrap().changed.contains(&"late.txt".to_string()));
        assert_eq!(read(format!("{}/late.txt", wt.path)), "late");
    }
}

#[test]
fn git_refuses_a_file_made_in_the_last_moment() {
    let (s, wt) = make();
    g(&s.clone_dir(), &["config", "status.showUntrackedFiles", "no"]);
    let report = look(&wt.path);
    let late = format!("{}/late.txt", wt.path);
    let file = late.clone();
    let git = failing(move |a| {
        if a.contains(&"remove") {
            write(file.clone(), "late");
        }
        None
    });
    assert_eq!(remove(&git, &report, false, &free()).outcome, Removal::GitFailed);
    assert_eq!(read(late), "late");
    assert!(has_branch(&s.clone_dir(), &wt.branch));
}

#[test]
fn stash_is_named_and_kept_with_the_branch() {
    let (s, wt) = make();
    write(format!("{}/a.txt", wt.path), "stashed");
    g(&wt.path, &["stash", "push", "--quiet"]);
    let report = look(&wt.path);
    assert_eq!((report.stashes, report.deletes_branch()), (1, false));
    assert!(take(&report, false).removed());
    assert!(has_branch(&s.clone_dir(), &wt.branch));
    assert_eq!(g(&s.clone_dir(), &["stash", "list"]).lines().count(), 1);
}

#[test]
fn stash_subjects() {
    let list = "stash@{0}\tWIP on claude/x-1: abc base\nstash@{1}\tOn claude/x-1: note\nstash@{2}\tWIP on x-1: old git\nstash@{3}\tOn claude/x-12: other\nstash@{4}\tWIP on (no branch): z";
    assert_eq!([stashes_on("claude/x-1", list), stashes_on("claude/x-12", list), stashes_on("main", list)], [3, 1, 0]);
}

#[test]
fn detached_commit_gets_a_branch() {
    let (s, wt) = make();
    g(&wt.path, &["checkout", "--quiet", "--detach"]);
    commit(&wt.path, "n.txt", "n", "loose");
    let report = look(&wt.path);
    assert_eq!((report.branch.as_deref(), report.own_commits), (None, 1));
    let saved = report.saved_branch().unwrap();
    assert_eq!(saved, format!("pullyard/saved-{}-{}", wt.name, &report.head[..7]));
    let git = failing(|a| (a[0] == "branch").then(GitResult::timed_out));
    assert_eq!(remove(&git, &report, false, &free()).outcome, Removal::SaveFailed);
    assert!(exists(&wt.path));
    assert!(take(&report, false).removed());
    assert_eq!(g(&s.clone_dir(), &["rev-parse", &saved]), report.head);
    assert!(has_branch(&s.clone_dir(), &wt.branch));
}

#[test]
fn unfinished_rebase_counts_as_changed() {
    let (_s, wt) = make();
    commit(&wt.path, "a.txt", "mine", "mine");
    g(&wt.path, &["checkout", "--quiet", "-b", "other", "HEAD~1"]);
    commit(&wt.path, "a.txt", "theirs", "theirs");
    assert!(try_g(&wt.path, &["rebase", &wt.branch]).is_err());
    let report = look(&wt.path);
    assert_eq!(report.operation.as_deref(), Some("rebase"));
    assert_eq!(take(&report, false).outcome, Removal::Changed);
    assert!(exists(&wt.path));
}

#[test]
fn locked_open_used_and_submodule_worktrees_are_blocked() {
    let (s, wt) = make();
    g(&s.clone_dir(), &["worktree", "lock", "--reason", "on a disk", &wt.path]);
    let locked = look(&wt.path);
    assert_eq!((locked.block, locked.block_detail.as_str()), (Some(Block::Locked), "on a disk"));
    assert_eq!(take(&locked, true).outcome, Removal::Blocked);
    g(&s.clone_dir(), &["worktree", "unlock", &wt.path]);
    let clean = look(&wt.path);
    let path = wt.path.clone();
    let open = WorktreeUse { session_open: Box::new(move |p| Ok(p == path)), ..free() };
    let used = WorktreeUse { in_use: Some(Box::new(|_| Ok(true))), ..free() };
    for (used, block) in [(open, Block::OpenSession), (used, Block::InUse)] {
        assert_eq!(inspect(&Git::shared(), &wt.path, &used).unwrap().block, Some(block));
        assert_eq!(remove(&Git::shared(), &clean, false, &used).outcome, Removal::Blocked);
    }
    for broken in [
        WorktreeUse { session_open: Box::new(|_| Err("no answer".into())), ..free() },
        WorktreeUse { in_use: Some(Box::new(|_| Err("no answer".into()))), ..free() },
        WorktreeUse { is_project: Box::new(|_| Err("no answer".into())), ..free() },
    ] {
        assert!(inspect(&Git::shared(), &wt.path, &broken).is_err());
        assert_eq!(remove(&Git::shared(), &clean, true, &broken).outcome, Removal::CheckFailed);
    }
    g(&wt.path, &["submodule", "--quiet", "add", &s.origin(), "mod"]);
    g(&wt.path, &["commit", "--quiet", "-m", "mod"]);
    assert_eq!(look(&wt.path).block, Some(Block::Submodules));
    assert!(exists(&wt.path));
}

#[test]
fn only_our_folders_can_be_removed() {
    let (s, wt) = make();
    let clone = s.clone_dir();
    let hand = format!("{}/work/hand", s.root);
    g(&clone, &["worktree", "add", "--quiet", "-b", "hand", &hand]);
    let sibling = format!("{clone}-worktrees/mine");
    g(&clone, &["worktree", "add", "--quiet", "-b", "mine", &sibling]);
    let plain = format!("{clone}/.claude/worktrees/plain");
    std::fs::create_dir_all(&plain).unwrap();
    let link = format!("{clone}/.claude/worktrees/link");
    symlink(&wt.path, &link).unwrap();
    for path in [&clone, &hand, &sibling, &plain, &link] {
        assert_eq!(look(path).block, Some(Block::NotRemovable), "{path}");
        assert!(!is_removable(&Git::shared(), path, &free()));
    }
    let project = WorktreeUse { is_project: Box::new(|_| Ok(true)), ..free() };
    assert_eq!(inspect(&Git::shared(), &wt.path, &project).unwrap().block, Some(Block::NotRemovable));
    let all = removable(&Git::shared(), &clone, &free()).unwrap();
    assert_eq!(all.iter().map(|e| e.path.as_str()).collect::<Vec<_>>(), [wt.path.as_str()]);
}

#[test]
fn broken_and_missing_worktrees_are_left_alone() {
    let (s, wt) = make();
    let seen = look(&wt.path);
    let pointer = format!("{}/.git", wt.path);
    let text = read(pointer.clone());
    std::fs::remove_file(&pointer).unwrap();
    assert_eq!(look(&wt.path).block, Some(Block::NotRemovable));
    assert_eq!(take(&seen, true).outcome, Removal::Blocked);
    write(pointer.clone(), &format!("gitdir: {}/nowhere", s.root));
    assert!(inspect(&Git::shared(), &wt.path, &free()).is_err());
    assert_eq!(take(&seen, true).outcome, Removal::CheckFailed);
    assert!(exists(&format!("{}/a.txt", wt.path)));
    write(pointer, &text);
    std::fs::rename(&wt.path, format!("{}-moved", wt.path)).unwrap();
    assert!(inspect(&Git::shared(), &wt.path, &free()).is_err());
    assert!(has_branch(&s.clone_dir(), &wt.branch));
    assert!(removable(&Git::shared(), &s.clone_dir(), &free()).unwrap().is_empty());
}

#[test]
fn every_failed_check_deletes_nothing() {
    let (s, wt) = make();
    let seen = look(&wt.path);
    let calls: Arc<Mutex<Vec<String>>> = Arc::default();
    let log = calls.clone();
    let recorder = failing(move |a| {
        log.lock().unwrap().push(a.join(" "));
        None
    });
    inspect(&recorder, &wt.path, &free()).unwrap();
    let mut calls = calls.lock().unwrap().clone();
    calls.sort();
    calls.dedup();
    assert!(calls.len() >= 15, "{calls:?}");
    let failures = [GitResult::exited(128, "fatal: broken"), GitResult::timed_out(), GitResult::not_started("no git")];
    for call in calls {
        for failure in &failures {
            let (failure, target) = (failure.clone(), call.clone());
            let git = failing(move |a| (a.join(" ") == target).then(|| failure.clone()));
            assert!(inspect(&git, &wt.path, &free()).is_err(), "{call}");
            assert_eq!(remove(&git, &seen, true, &free()).outcome, Removal::CheckFailed, "{call}");
            assert!(exists(&format!("{}/a.txt", wt.path)), "{call}");
            assert!(has_branch(&s.clone_dir(), &wt.branch), "{call}");
        }
    }
}

#[test]
fn unclear_answers_delete_nothing() {
    let (_s, wt) = make();
    let seen = look(&wt.path);
    let unreadable = GitResult { unreadable: true, ..GitResult::success("", "") };
    for (command, answer) in [
        ("rev-list", GitResult::success("many\n", "")),
        ("rev-list", GitResult::success("", "")),
        ("symbolic-ref", GitResult::success("refs/tags/x\n", "")),
        ("symbolic-ref", GitResult::exited(1, "error: portal is not there")),
        ("status", GitResult::success("garbage\0", "")),
        ("status", GitResult::success("", "warning: could not open directory 'x/': Permission denied\n")),
        ("status", unreadable),
        ("ls-files", GitResult::success("Habc\0", "")),
        ("worktree", GitResult::success("", "")),
    ] {
        let git = failing(move |a| (command_name(a) == command).then(|| answer.clone()));
        assert!(inspect(&git, &wt.path, &free()).is_err(), "{command}");
        assert_eq!(remove(&git, &seen, true, &free()).outcome, Removal::CheckFailed, "{command}");
    }
    assert!(exists(&wt.path));
}

#[test]
fn branch_that_moved_or_is_used_elsewhere_stays() {
    let (s, wt) = make();
    let clone = s.clone_dir();
    let report = look(&wt.path);
    let tree = g(&clone, &["rev-parse", "HEAD^{tree}"]);
    let newer = g(&clone, &["commit-tree", &tree, "-p", "HEAD", "-m", "newer"]);
    let sha = newer.clone();
    let git = Git {
        hook: Some(Arc::new(move |dir, a| {
            if a.starts_with(&["update-ref", "-d"]) {
                assert!(Git::shared().run(dir, &["update-ref", a[2], &sha]).ok());
            }
            None
        })),
        ..Git::default()
    };
    let result = remove(&git, &report, false, &free());
    assert!(result.removed() && !result.branch_deleted);
    assert_eq!(g(&clone, &["rev-parse", &wt.branch]), newer);

    let second = create(&Git::shared(), &clone, "two").unwrap();
    let shared = look(&second.path);
    g(&clone, &["checkout", "--quiet", "--ignore-other-worktrees", &second.branch]);
    let kept = take(&shared, false);
    assert!(kept.removed() && !kept.branch_deleted);
    assert!(has_branch(&clone, &second.branch));
}

#[test]
fn links_to_the_outside_are_not_followed() {
    let (s, wt) = make();
    let outside = format!("{}/outside", s.root);
    write(format!("{outside}/keep.txt"), "keep");
    std::fs::create_dir_all(format!("{}/node_modules", wt.path)).unwrap();
    symlink(&outside, format!("{}/node_modules/out", wt.path)).unwrap();
    assert!(take(&look(&wt.path), false).removed());
    assert_eq!(read(format!("{outside}/keep.txt")), "keep");
}

#[test]
fn too_many_files_cannot_be_deleted_here() {
    let (_s, wt) = make();
    for i in 0..=FINGERPRINT_LIMIT {
        std::fs::write(format!("{}/f{i}", wt.path), "").unwrap();
    }
    let report = look(&wt.path);
    assert!(!report.marks_complete);
    assert_eq!(take(&report, true).outcome, Removal::Changed);
    assert!(exists(&wt.path));
}

fn assert_blocked_inside(wt: &SessionWorktree, seen: &Report, inner: &str) {
    let report = look(&wt.path);
    assert_eq!((report.block, report.block_detail.as_str()), (Some(Block::NestedRepository), inner));
    assert_eq!(take(seen, true).outcome, Removal::Blocked);
    assert_eq!(read(format!("{inner}/work.txt")), "only here");
}

#[test]
fn registered_worktree_inside_blocks_removal() {
    let (_s, wt) = make();
    let seen = look(&wt.path);
    let inner = format!("{}/.claude/worktrees/inner", wt.path);
    g(&wt.path, &["worktree", "add", "--quiet", "-b", "inner", &inner]);
    write(format!("{inner}/work.txt"), "only here");
    assert_blocked_inside(&wt, &seen, &inner);
    std::fs::rename(format!("{inner}/.git"), format!("{inner}/.git-away")).unwrap();
    assert_blocked_inside(&wt, &seen, &inner);
}

#[test]
fn repository_inside_blocks_removal() {
    for place in ["data/clone", "node_modules/pkg/clone", "sub", "plain"] {
        let (_s, wt) = make();
        let seen = look(&wt.path);
        let inner = format!("{}/{place}", wt.path);
        std::fs::create_dir_all(&inner).unwrap();
        g(&inner, &["init", "--quiet", "-b", "main"]);
        commit(&inner, "work.txt", "only here", "work");
        assert_blocked_inside(&wt, &seen, &inner);
    }
}

#[test]
fn git_file_inside_a_build_folder_blocks_removal() {
    let (s, wt) = make();
    let seen = look(&wt.path);
    let inner = format!("{}/node_modules/linked", wt.path);
    g(&s.origin(), &["worktree", "add", "--quiet", "-b", "linked", &inner]);
    write(format!("{inner}/work.txt"), "only here");
    assert_blocked_inside(&wt, &seen, &inner);
}

#[test]
fn session_in_an_inner_worktree_never_points_at_the_outer_one() {
    let (s, wt) = make();
    let inner = format!("{}/.claude/worktrees/inner", wt.path);
    g(&wt.path, &["worktree", "add", "--quiet", "-b", "inner", &inner]);
    let place = locate(&format!("{inner}/sub")).unwrap();
    assert_eq!((place.path.as_str(), place.name.as_str(), place.root), (inner.as_str(), "inner", s.clone_dir()));
    assert_eq!(look(&place.path).block, Some(Block::NotRemovable));
    assert!(exists(&wt.path));
}

#[test]
fn unfinished_scan_is_a_failed_check() {
    let (_s, wt) = make();
    let seen = look(&wt.path);
    let deep = format!("{}/node_modules/pkg", wt.path);
    for i in 0..30 {
        write(format!("{deep}/f{i}"), "");
    }
    let small = WorktreeUse { scan_limit: 20, ..free() };
    assert!(inspect(&Git { fs: HostFs { host: false }, ..Git::default() }, &wt.path, &small).is_err());
    assert_eq!(remove(&Git::shared(), &seen, true, &small).outcome, Removal::CheckFailed);
    assert_eq!(look(&wt.path).block, None);
    if unsafe { libc::geteuid() } == 0 {
        return;
    }
    std::fs::set_permissions(&deep, std::fs::Permissions::from_mode(0)).unwrap();
    let refused = inspect(&Git::shared(), &wt.path, &free()).is_err();
    let outcome = take(&seen, true).outcome;
    std::fs::set_permissions(&deep, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert!(refused);
    assert_eq!(outcome, Removal::CheckFailed);
    assert!(exists(&format!("{deep}/f0")));
}

#[test]
fn modules_in_the_git_folder_block_removal() {
    let (_s, wt) = make();
    let seen = look(&wt.path);
    let modules = format!("{}/modules", g(&wt.path, &["rev-parse", "--absolute-git-dir"]));
    std::fs::create_dir_all(&modules).unwrap();
    assert_eq!(look(&wt.path).block, None);
    std::fs::create_dir_all(format!("{modules}/lib")).unwrap();
    assert_eq!(look(&wt.path).block, Some(Block::Submodules));
    assert_eq!(take(&seen, true).outcome, Removal::Blocked);
    assert!(exists(&format!("{modules}/lib")));
}

#[test]
fn work_done_after_the_first_check_stops_the_removal() {
    for kind in ["ignored", "edit", "commit", "branch", "repository", "history"] {
        let (_s, wt) = make();
        write(format!("{}/a.txt", wt.path), "first");
        let seen = look(&wt.path);
        let path = wt.path.clone();
        let release = move |_: &str| match kind {
            "ignored" => write(format!("{path}/.env"), "late work"),
            "edit" => write(format!("{path}/a.txt"), "late work"),
            "commit" => {
                g(&path, &["commit", "--quiet", "--allow-empty", "-m", "late"]);
            }
            "branch" => {
                g(&path, &["checkout", "--quiet", "-b", "late"]);
            }
            "repository" => {
                g(&path, &["init", "--quiet", &format!("{path}/node_modules/late")]);
            }
            _ => {
                g(&path, &["commit", "--quiet", "--allow-empty", "-m", "late"]);
                g(&path, &["reset", "--quiet", "--soft", "HEAD~1"]);
            }
        };
        let used = WorktreeUse { release: Box::new(release), ..free() };
        let result = remove(&Git::shared(), &seen, true, &used);
        assert_eq!(result.outcome, if kind == "repository" { Removal::Blocked } else { Removal::Changed }, "{kind}");
        assert!(exists(&wt.path));
        match kind {
            "ignored" => assert_eq!(read(format!("{}/.env", wt.path)), "late work"),
            "edit" => assert_eq!(read(format!("{}/a.txt", wt.path)), "late work"),
            _ => {}
        }
    }
}

#[test]
fn commits_only_in_the_history_are_saved() {
    let (s, wt) = make();
    commit(&wt.path, "one.txt", "1", "one");
    commit(&wt.path, "two.txt", "2", "two");
    let two = g(&wt.path, &["rev-parse", "HEAD"]);
    g(&wt.path, &["reset", "--quiet", "--hard", "HEAD~2"]);
    commit(&wt.path, "three.txt", "3", "three");
    let three = g(&wt.path, &["rev-parse", "HEAD"]);
    g(&wt.path, &["tag", "kept"]);
    g(&wt.path, &["reset", "--quiet", "--hard", "HEAD~1"]);
    let report = look(&wt.path);
    let saved = report.saved_lost_branches().remove(0);
    assert_eq!((report.lost_commits.len(), report.lost_tips.clone()), (2, vec![two.clone()]));
    assert_eq!(saved, format!("pullyard/saved-{}", &two[..7]));
    assert!(!report.lost_commits.contains(&three) && !report.has_changes());
    let git = failing(|a| (a[0] == "branch").then(GitResult::timed_out));
    assert_eq!(remove(&git, &report, false, &free()).outcome, Removal::SaveFailed);
    assert!(exists(&wt.path));
    let result = take(&report, false);
    assert!(result.removed(), "{:?} {}", result.outcome, result.detail);
    assert_eq!(result.saved_lost, [saved.clone()]);
    assert_eq!(g(&s.clone_dir(), &["rev-parse", &saved]), two);
}

fn lose(path: &str, numbers: std::ops::Range<usize>) -> Vec<String> {
    numbers
        .map(|i| {
            g(path, &["commit", "--quiet", "--allow-empty", "-m", &format!("base {i}")]);
            g(path, &["commit", "--quiet", "--allow-empty", "-m", &format!("lost {i}")]);
            let sha = g(path, &["rev-parse", "HEAD"]);
            g(path, &["reset", "--quiet", "--hard", "HEAD~2"]);
            sha
        })
        .collect()
}

#[test]
fn every_separate_lost_commit_gets_its_own_branch() {
    let (s, wt) = make();
    let shas = lose(&wt.path, 0..3);
    let report = look(&wt.path);
    assert_eq!(report.lost_commits.len(), 6);
    assert_eq!(report.lost_tips, shas.iter().rev().cloned().collect::<Vec<_>>());
    let independent = g(&s.clone_dir(), &[&["merge-base", "--independent"][..], &report.lost_commits.iter().map(String::as_str).collect::<Vec<_>>()].concat());
    assert_eq!(independent.lines().collect::<std::collections::HashSet<_>>(), shas.iter().map(String::as_str).collect());
    let last = report.saved_lost_branches().pop().unwrap();
    let git = failing(move |a| (a[0] == "branch" && a.contains(&last.as_str())).then(GitResult::timed_out));
    assert_eq!(remove(&git, &report, false, &free()).outcome, Removal::SaveFailed);
    assert!(exists(&wt.path));
    let result = take(&look(&wt.path), false);
    assert!(result.removed(), "{:?} {}", result.outcome, result.detail);
    assert_eq!(result.saved_lost.len(), 1);
    for sha in &shas {
        assert_eq!(&g(&s.clone_dir(), &["rev-parse", &format!("pullyard/saved-{}", &sha[..7])]), sha);
    }
}

#[test]
fn too_many_lost_commits_block_removal() {
    let (_s, wt) = make();
    lose(&wt.path, 0..20);
    let seen = look(&wt.path);
    assert_eq!((seen.block, seen.lost_tips.len()), (None, 20));
    lose(&wt.path, 20..21);
    let report = look(&wt.path);
    assert_eq!((report.block, report.block_detail.as_str()), (Some(Block::LostCommits), "21"));
    assert_eq!(take(&seen, true).outcome, Removal::Blocked);
    assert!(exists(&wt.path));
}

#[test]
fn bare_repository_inside_blocks_removal() {
    for place in ["data/store.git", "node_modules/cache", "plain", "."] {
        let (s, wt) = make();
        let seen = look(&wt.path);
        let inner = if place == "." { wt.path.clone() } else { format!("{}/{place}", wt.path) };
        let source = format!("{}/source", s.root);
        g(&s.root, &["init", "--quiet", "--bare", &source]);
        std::fs::create_dir_all(&inner).unwrap();
        for part in ["HEAD", "objects", "refs"] {
            std::fs::rename(format!("{source}/{part}"), format!("{inner}/{part}")).unwrap();
        }
        let report = look(&wt.path);
        assert_eq!((report.block, report.block_detail.as_str()), (Some(Block::NestedRepository), inner.as_str()), "{place}");
        assert_eq!(take(&seen, true).outcome, Removal::Blocked);
        assert!(exists(&format!("{inner}/objects")));
    }
}

#[test]
fn any_failed_call_before_the_removal_deletes_nothing() {
    let (s, wt) = make();
    let clone = s.clone_dir();
    commit(&wt.path, "lost.txt", "1", "lost");
    g(&wt.path, &["reset", "--quiet", "--hard", "HEAD~1"]);
    g(&wt.path, &["checkout", "--quiet", "--detach"]);
    commit(&wt.path, "own.txt", "1", "own");
    write(format!("{}/new.txt", wt.path), "new");
    write(format!("{}/.env", wt.path), "SECRET=1");
    let seen = look(&wt.path);
    let saved = [seen.saved_branch().unwrap(), seen.saved_lost_branches().remove(0)];
    let failures = [GitResult::exited(128, "fatal: broken"), GitResult::timed_out(), GitResult::not_started("no git")];
    for target in 0.. {
        let calls = AtomicUsize::new(0);
        let broken: Arc<Mutex<String>> = Arc::default();
        let (log, failure) = (broken.clone(), failures[target % 3].clone());
        let git = failing(move |a| {
            (calls.fetch_add(1, Ordering::SeqCst) == target).then(|| {
                *log.lock().unwrap() = a.join(" ");
                failure.clone()
            })
        });
        let result = remove(&git, &seen, true, &free());
        let broken = broken.lock().unwrap().clone();
        assert!(!result.removed(), "{broken}");
        assert_eq!(read(format!("{}/new.txt", wt.path)), "new");
        assert_eq!(read(format!("{}/.env", wt.path)), "SECRET=1");
        assert!(has_branch(&clone, &wt.branch), "{broken}");
        assert_eq!(g(&wt.path, &["rev-parse", "HEAD"]), seen.head);
        for branch in &saved {
            if has_branch(&clone, branch) {
                g(&clone, &["branch", "-D", branch]);
            }
        }
        if broken.contains("worktree remove") {
            assert!(target >= 40, "{target}");
            break;
        }
    }
    assert!(take(&seen, true).removed());
    assert_eq!(g(&clone, &["rev-parse", &saved[0]]), seen.head);
    assert_eq!(g(&clone, &["rev-parse", &saved[1]]), seen.lost_tips[0]);
}

#[test]
fn submodule_checkout_can_have_and_remove_session_worktrees() {
    let s = Sandbox::new();
    let clone = s.clone_dir();
    g(&clone, &["submodule", "--quiet", "add", &s.origin(), "mod"]);
    let sub = format!("{clone}/mod");
    let wt = create(&Git::shared(), &sub, "inside").unwrap();
    assert_eq!(wt.path, format!("{sub}/.claude/worktrees/{}", wt.name));
    assert!(take(&look(&wt.path), false).removed());
    assert!(exists(&format!("{sub}/a.txt")));
}

#[cfg(target_os = "linux")]
#[test]
fn host_commands_give_the_same_report() {
    let (_s, wt) = make();
    write(format!("{}/new file.txt", wt.path), "new");
    write(format!("{}/.env", wt.path), "SECRET=1");
    write(format!("{}/data/проект/db", wt.path), "1");
    std::fs::remove_file(format!("{}/a.txt", wt.path)).unwrap();
    let git = Git { fs: HostFs { host: true }, ..Git::default() };
    let host = inspect(&git, &wt.path, &free()).unwrap();
    let native = look(&wt.path);
    assert_eq!(Report { marks: vec![], ..host.clone() }, Report { marks: vec![], ..native.clone() });
    assert_eq!(host.marks.len(), native.marks.len());
    assert_eq!(remove(&git, &host, false, &free()).outcome, Removal::Changed);
    assert!(remove(&git, &host, true, &free()).removed());
    assert!(!exists(&wt.path));
}
