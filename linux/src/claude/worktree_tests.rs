use std::os::unix::fs::symlink;
use std::path::Path;
use std::sync::{Arc, Mutex};

use super::super::git_runner::{command_name, GitResult};
use super::super::session_worktree::create;
use super::super::worktree_removal::remove;
use super::super::worktree_safety::{inspect, WorktreeUse};
use super::super::worktree_sandbox::{commit, failing, g, has_branch, script, Sandbox};
use super::*;
use crate::fix_prompt::FixOptions;

const BRANCH: &str = "pullyard/pr-7";

fn repo() -> RepoRef {
    RepoRef::new("o", "r")
}

fn with(git: &Git, s: &Sandbox) -> Result<PrWorktree, String> {
    prepare(git, &s.clone_dir(), &repo(), 7, "")
}

fn open(s: &Sandbox) -> PrWorktree {
    with(&Git::shared(), s).unwrap()
}

fn move_pull_request(s: &Sandbox, force: bool) -> String {
    let origin = s.origin();
    g(&origin, &["checkout", "--quiet", "feature"]);
    if force {
        g(&origin, &["reset", "--quiet", "--hard", "main"]);
    }
    commit(&origin, if force { "f.txt" } else { "c.txt" }, "c", "more");
    g(&origin, &["update-ref", "refs/pull/7/head", "feature"]);
    g(&origin, &["checkout", "--quiet", "main"]);
    g(&origin, &["rev-parse", "feature"])
}

fn exists(path: &str) -> bool {
    Path::new(path).exists()
}

#[test]
fn creates_worktree_at_pr_head_without_touching_clone() {
    let s = Sandbox::new();
    let clone = s.clone_dir();
    let wt = open(&s);
    assert_eq!(wt.path, format!("{clone}/.claude/worktrees/pr-7"));
    assert_eq!((wt.remote.as_str(), wt.reused, wt.dirty, wt.local_commits), ("origin", false, false, 0));
    assert!(exists(&format!("{}/b.txt", wt.path)));
    assert_eq!(wt.head_oid, g(&s.origin(), &["rev-parse", "feature"]));
    assert_eq!(g(&wt.path, &["branch", "--show-current"]), BRANCH);
    assert_eq!(g(&clone, &["branch", "--show-current"]), "main");
    assert_eq!(g(&clone, &["status", "--porcelain"]), "");
    assert_eq!(target(&Git::shared(), &clone, 7), (wt.path, true));
    assert_eq!(target(&Git::shared(), &clone, 8), (format!("{clone}/.claude/worktrees/pr-8"), false));
}

#[test]
fn reuse_updates_clean_worktree_and_keeps_dirty_one() {
    let s = Sandbox::new();
    open(&s);
    let head = move_pull_request(&s, false);
    let updated = open(&s);
    assert_eq!((updated.reused, updated.dirty, updated.head_oid), (true, false, head));
    std::fs::write(format!("{}/b.txt", updated.path), "local").unwrap();
    move_pull_request(&s, true);
    assert!(open(&s).dirty);
    assert_eq!(std::fs::read_to_string(format!("{}/b.txt", updated.path)).unwrap(), "local");
}

#[test]
fn missing_pull_ref_fails() {
    let s = Sandbox::new();
    assert!(prepare(&Git::shared(), &s.clone_dir(), &repo(), 99, "").is_err());
}

#[test]
fn unpushed_commit_survives_reopening() {
    let s = Sandbox::new();
    let wt = open(&s);
    commit(&wt.path, "mine.txt", "mine", "mine");
    let mine = g(&wt.path, &["rev-parse", "HEAD"]);
    let head = move_pull_request(&s, false);
    let again = open(&s);
    assert_eq!((again.head_oid.as_str(), again.local_commits, again.dirty), (mine.as_str(), 1, false));
    assert_eq!(g(&s.clone_dir(), &["rev-parse", BRANCH]), mine);
    g(&wt.path, &["push", "--quiet", "origin", "HEAD:refs/heads/kept"]);
    assert_eq!(open(&s).head_oid, head);
}

#[test]
fn commit_on_the_pull_branch_survives_while_another_branch_is_checked_out() {
    let s = Sandbox::new();
    let wt = open(&s);
    commit(&wt.path, "mine.txt", "mine", "mine");
    let mine = g(&wt.path, &["rev-parse", "HEAD"]);
    g(&wt.path, &["checkout", "--quiet", "-b", "side", &wt.head_oid]);
    move_pull_request(&s, false);
    assert_eq!(open(&s).local_commits, 1);
    assert_eq!(g(&s.clone_dir(), &["rev-parse", BRANCH]), mine);
    assert_eq!(g(&wt.path, &["branch", "--show-current"]), "side");
}

#[test]
fn force_pushed_pull_request_moves_a_clean_worktree() {
    let s = Sandbox::new();
    open(&s);
    let head = move_pull_request(&s, true);
    let again = open(&s);
    assert_eq!((again.head_oid.as_str(), again.local_commits, again.reused), (head.as_str(), 0, true));
    assert_eq!(g(&s.clone_dir(), &["rev-parse", &pull_ref(7)]), head);
}

#[test]
fn failed_check_leaves_the_worktree_as_it_is() {
    let s = Sandbox::new();
    let wt = open(&s);
    move_pull_request(&s, false);
    for command in ["rev-list", "status", "ls-files"] {
        for failure in [GitResult::timed_out(), GitResult::exited(1, "x"), GitResult::not_started("x")] {
            let git = failing(move |a| (command_name(a) == command).then(|| failure.clone()));
            let again = with(&git, &s).unwrap();
            assert_eq!((again.head_oid, again.dirty), (wt.head_oid.clone(), true), "{command}");
        }
    }
    assert_eq!(g(&wt.path, &["rev-parse", "HEAD"]), wt.head_oid);
}

#[test]
fn hidden_edits_and_ignored_files_are_not_overwritten() {
    let s = Sandbox::new();
    let wt = open(&s);
    let file = |name: &str| format!("{}/{name}", wt.path);
    g(&wt.path, &["update-index", "--assume-unchanged", "b.txt"]);
    std::fs::write(file("b.txt"), "hidden").unwrap();
    move_pull_request(&s, false);
    assert!(open(&s).dirty);
    assert_eq!(std::fs::read_to_string(file("b.txt")).unwrap(), "hidden");
    g(&wt.path, &["update-index", "--no-assume-unchanged", "b.txt"]);
    g(&wt.path, &["checkout", "--quiet", "--", "b.txt"]);
    std::fs::write(file(".env"), "SECRET=1").unwrap();
    g(&s.origin(), &["checkout", "--quiet", "feature"]);
    commit(&s.origin(), ".env", "theirs", "env");
    g(&s.origin(), &["update-ref", "refs/pull/7/head", "feature"]);
    assert!(with(&Git::shared(), &s).is_err());
    assert_eq!(std::fs::read_to_string(file(".env")).unwrap(), "SECRET=1");
}

#[test]
fn leftover_branch_with_a_commit_is_saved_first() {
    let s = Sandbox::new();
    let clone = s.clone_dir();
    g(&clone, &["checkout", "--quiet", "-b", BRANCH]);
    commit(&clone, "mine.txt", "mine", "mine");
    let mine = g(&clone, &["rev-parse", "HEAD"]);
    g(&clone, &["checkout", "--quiet", "main"]);
    assert_eq!(open(&s).head_oid, g(&s.origin(), &["rev-parse", "feature"]));
    assert_eq!(g(&clone, &["rev-parse", &format!("{BRANCH}-saved-{}", &mine[..7])]), mine);
}

#[test]
fn missing_folder_clears_only_its_own_entry() {
    let s = Sandbox::new();
    let clone = s.clone_dir();
    let wt = open(&s);
    let other = create(&Git::shared(), &clone, "other").unwrap();
    g(&wt.path, &["checkout", "--quiet", "--detach"]);
    commit(&wt.path, "loose.txt", "x", "loose");
    let loose = g(&wt.path, &["rev-parse", "HEAD"]);
    std::fs::remove_dir_all(&wt.path).unwrap();
    let away = format!("{}-away", other.path);
    std::fs::rename(&other.path, &away).unwrap();
    assert!(!open(&s).reused);
    assert_eq!(g(&clone, &["rev-parse", &format!("{BRANCH}-saved-{}", &loose[..7])]), loose);
    std::fs::rename(&away, &other.path).unwrap();
    assert_eq!(g(&other.path, &["branch", "--show-current"]), other.branch);
    assert_eq!(g(&other.path, &["status", "--porcelain"]), "");
}

#[test]
fn legacy_folder_is_reused_and_can_be_removed() {
    let s = Sandbox::new();
    let clone = s.clone_dir();
    let legacy = legacy_path(&clone, 7);
    assert_eq!(legacy, format!("{}/work/r-worktrees/pr-7", s.root));
    g(&clone, &["fetch", "--quiet", "origin", "pull/7/head"]);
    g(&clone, &["worktree", "add", "--quiet", "-B", BRANCH, &legacy, "FETCH_HEAD"]);
    assert_eq!(target(&Git::shared(), &clone, 7), (legacy.clone(), true));
    let wt = open(&s);
    assert_eq!((wt.path.as_str(), wt.reused), (legacy.as_str(), true));
    assert!(!exists(&new_path(&clone, 7)));
    let used = WorktreeUse::default();
    let report = inspect(&Git::shared(), &legacy, &used).unwrap();
    assert_eq!((report.block, report.pull_request, report.own_commits), (None, Some(7), 0));
    assert!(remove(&Git::shared(), &report, false, &used).branch_deleted);
    for name in [pull_ref(7), fetch_ref(7)] {
        assert_eq!(ref_sha(&Git::shared(), &clone, &name), Ok(None));
    }
}

#[test]
fn removing_keeps_unpushed_pull_request_commits() {
    let s = Sandbox::new();
    let clone = s.clone_dir();
    let wt = open(&s);
    commit(&wt.path, "mine.txt", "mine", "mine");
    let mine = g(&wt.path, &["rev-parse", "HEAD"]);
    let used = WorktreeUse::default();
    let report = inspect(&Git::shared(), &wt.path, &used).unwrap();
    assert_eq!(report.own_commits, 1);
    assert!(remove(&Git::shared(), &report, false, &used).removed());
    assert_eq!(g(&clone, &["rev-parse", BRANCH]), mine);
    open(&s);
    assert_eq!(g(&clone, &["rev-parse", &format!("{BRANCH}-saved-{}", &mine[..7])]), mine);
}

#[test]
fn foreign_and_broken_folders_stop_the_start() {
    let s = Sandbox::new();
    let path = new_path(&s.clone_dir(), 7);
    std::fs::create_dir_all(&path).unwrap();
    std::fs::write(format!("{path}/x"), "x").unwrap();
    assert_eq!(with(&Git::shared(), &s), Err(format!("{path} already exists and is not a worktree of this repository.")));
    std::fs::remove_dir_all(&path).unwrap();
    open(&s);
    std::fs::remove_file(format!("{path}/.git")).unwrap();
    move_pull_request(&s, false);
    assert!(with(&Git::shared(), &s).is_err());
    assert_eq!(g(&s.clone_dir(), &["branch", "--show-current"]), "main");
}

#[test]
fn two_pull_requests_at_once_do_not_mix() {
    let s = Sandbox::new();
    let origin = s.origin();
    g(&origin, &["checkout", "--quiet", "-b", "second", "main"]);
    commit(&origin, "second.txt", "2", "second");
    g(&origin, &["update-ref", "refs/pull/8/head", "second"]);
    g(&origin, &["checkout", "--quiet", "main"]);
    let clone = s.clone_dir();
    let other = std::thread::spawn(move || prepare(&Git::shared(), &clone, &repo(), 8, "").unwrap());
    assert_eq!(open(&s).head_oid, g(&origin, &["rev-parse", "feature"]));
    assert_eq!(other.join().unwrap().head_oid, g(&origin, &["rev-parse", "second"]));
}

#[test]
fn another_fetch_does_not_change_the_pull_request_head() {
    let s = Sandbox::new();
    let git = Git {
        hook: Some(Arc::new(|dir, a| {
            (command_name(a) == "fetch").then(|| {
                let own = Git::shared().run(dir, a);
                assert!(Git::shared().run(dir, &["fetch", "--quiet", "origin", "main"]).ok());
                own
            })
        })),
        ..Git::default()
    };
    let wt = with(&git, &s).unwrap();
    assert_eq!(wt.head_oid, g(&s.origin(), &["rev-parse", "feature"]));
    assert_eq!(wt.head_oid, g(&wt.path, &["rev-parse", "HEAD"]));
    assert_eq!(wt.head_oid, g(&s.clone_dir(), &["rev-parse", &fetch_ref(7)]));
}

#[test]
fn link_in_place_of_a_worktree_is_refused() {
    for dangling in [false, true] {
        let s = Sandbox::new();
        let clone = s.clone_dir();
        let wt = create(&Git::shared(), &clone, "other").unwrap();
        let nowhere = format!("{}/nowhere", s.root);
        symlink(if dangling { &nowhere } else { &wt.path }, new_path(&clone, 7)).unwrap();
        assert!(!target(&Git::shared(), &clone, 7).1);
        assert!(with(&Git::shared(), &s).unwrap_err().contains("is a link"));
        assert_eq!(g(&wt.path, &["branch", "--show-current"]), wt.branch);
        assert!(!exists(&nowhere));
    }
}

#[test]
fn pull_request_worktrees_run_no_hooks() {
    for from_the_pull_request in [false, true] {
        let s = Sandbox::new();
        let (clone, origin) = (s.clone_dir(), s.origin());
        let marker = format!("{}/ran", s.root);
        let names = ["post-checkout", "post-index-change", "reference-transaction"];
        let body = format!("echo x >> '{marker}'");
        if from_the_pull_request {
            g(&origin, &["checkout", "--quiet", "feature"]);
            for name in names {
                script(&format!("{origin}/.hooks/{name}"), &body);
            }
            g(&origin, &["add", ".hooks"]);
            g(&origin, &["commit", "--quiet", "-m", "hooks"]);
            g(&origin, &["update-ref", "refs/pull/7/head", "feature"]);
            g(&origin, &["checkout", "--quiet", "main"]);
            g(&clone, &["config", "core.hooksPath", ".hooks"]);
        } else {
            for name in names {
                script(&format!("{clone}/.git/hooks/{name}"), &body);
            }
        }
        let wt = open(&s);
        move_pull_request(&s, false);
        assert_ne!(open(&s).head_oid, wt.head_oid);
        assert!(exists(&format!("{}/c.txt", wt.path)));
        let used = WorktreeUse::default();
        let report = inspect(&Git::shared(), &wt.path, &used).unwrap();
        assert!(remove(&Git::shared(), &report, false, &used).removed());
        assert!(!exists(&marker));
        if !from_the_pull_request {
            create(&Git::shared(), &clone, "own code").unwrap();
            assert!(exists(&marker));
        }
    }
}

#[test]
fn reopening_at_the_same_head_checks_nothing_out() {
    let s = Sandbox::new();
    let wt = open(&s);
    let commands: Arc<Mutex<Vec<String>>> = Arc::default();
    let log = commands.clone();
    let recorder = failing(move |a| {
        log.lock().unwrap().push(command_name(a).to_string());
        None
    });
    assert_eq!(with(&recorder, &s).unwrap().head_oid, wt.head_oid);
    assert!(!commands.lock().unwrap().iter().any(|c| c == "checkout"));
    g(&wt.path, &["checkout", "--quiet", "--detach"]);
    open(&s);
    assert_eq!(g(&wt.path, &["branch", "--show-current"]), BRANCH);
}

#[test]
fn failed_add_continues_only_at_the_right_commit() {
    for right in [true, false] {
        let s = Sandbox::new();
        let git = Git {
            hook: Some(Arc::new(move |dir, a| {
                a[2..].starts_with(&["worktree", "add"]).then(|| {
                    let mut args = a.to_vec();
                    if !right {
                        *args.last_mut().unwrap() = "HEAD";
                    }
                    assert!(Git::shared().run(dir, &args).ok());
                    GitResult::exited(1, "hook failed")
                })
            })),
            ..Git::default()
        };
        let result = with(&git, &s);
        assert_eq!(result.ok().and_then(|w| w.warning).as_deref(), right.then_some("hook failed"));
        assert!(exists(&new_path(&s.clone_dir(), 7)));
        assert!(has_branch(&s.clone_dir(), BRANCH));
    }
}

#[test]
fn remote_matching() {
    let remotes = |push: &str| format!("fork\tgit@github.com:me/r.git (fetch)\nfork\tgit@github.com:o/r.git (push)\nupstream\thttps://github.com/O/R.git (fetch) [blob:none]\n{push}");
    assert_eq!(remote(&repo(), &remotes("upstream\tgit@github.com:o/r (push)\n")), Some(("upstream".into(), true)));
    assert_eq!(remote(&repo(), &remotes("upstream\tgit@github.com:o/r (push)\nupstream\tgit@github.com:me/r (push)\n")), Some(("upstream".into(), false)));
    assert_eq!(remote(&repo(), &remotes("")), Some(("upstream".into(), false)));
    assert_eq!(remote(&RepoRef::new("x", "y"), &remotes("")), None);
}

#[test]
fn unknown_remote_is_used_only_at_the_expected_commit() {
    let s = Sandbox::new();
    let (clone, git) = (s.clone_dir(), Git::shared());
    let head = g(&s.origin(), &["rev-parse", "feature"]);
    let other = RepoRef::new("someone", "else");
    for failure in [GitResult::timed_out(), GitResult::exited(1, "x"), GitResult::not_started("x")] {
        let broken = failing(move |a| (a[0] == "remote").then(|| failure.clone()));
        assert!(prepare(&broken, &clone, &repo(), 7, &head).unwrap_err().starts_with("git remote failed"));
    }
    for expected in ["", &head[..12], &g(&s.origin(), &["rev-parse", "main"])] {
        assert!(prepare(&git, &clone, &other, 7, expected).unwrap_err().contains("someone/else"));
    }
    assert!(!exists(&new_path(&clone, 7)));
    let wt = prepare(&git, &clone, &other, 7, &head).unwrap();
    assert!(!wt.own_remote && open(&s).own_remote);
    let pr = pull("feature", Some("someone/else"));
    let options = FixOptions { include_general: false, commit: true, push: true, reply_and_resolve: false };
    let prompt = adapt(&fix_prompt::build(&pr, &other, &[], &[], &options), &wt, &pr, &other);
    assert!(prompt.contains("ask me before pushing") && !prompt.contains("git push"), "{prompt}");
    g(&clone, &["remote", "set-url", "--push", "origin", "https://example.com/me/fork"]);
    assert!(!open(&s).own_remote);
}

#[test]
fn submodule_work_survives_reopening() {
    let s = Sandbox::new();
    let (clone, origin) = (s.clone_dir(), s.origin());
    let library = format!("{}/library", s.root);
    std::fs::create_dir_all(&library).unwrap();
    g(&library, &["init", "--quiet", "-b", "main"]);
    commit(&library, "l.txt", "1", "one");
    g(&origin, &["checkout", "--quiet", "feature"]);
    g(&origin, &["submodule", "--quiet", "add", &library, "mod"]);
    g(&origin, &["config", "-f", ".gitmodules", "submodule.mod.ignore", "all"]);
    commit(&origin, ".gitmodules", &std::fs::read_to_string(format!("{origin}/.gitmodules")).unwrap(), "module");
    g(&origin, &["update-ref", "refs/pull/7/head", "feature"]);
    g(&origin, &["checkout", "--quiet", "main"]);
    let wt = open(&s);
    let sub = format!("{}/mod", wt.path);
    g(&wt.path, &["submodule", "--quiet", "update", "--init"]);
    g(&clone, &["config", "submodule.recurse", "true"]);
    move_pull_request(&s, false);
    assert!(!open(&s).dirty);
    std::fs::write(format!("{sub}/l.txt"), "edited").unwrap();
    move_pull_request(&s, true);
    assert!(open(&s).dirty);
    assert_eq!(std::fs::read_to_string(format!("{sub}/l.txt")).unwrap(), "edited");
    g(&sub, &["checkout", "--quiet", "--", "l.txt"]);
    commit(&sub, "l.txt", "2", "own");
    let own = g(&sub, &["rev-parse", "HEAD"]);
    assert!(open(&s).dirty);
    assert_eq!(g(&sub, &["rev-parse", "HEAD"]), own);
}

#[test]
fn own_checkouts_never_enter_submodules() {
    let s = Sandbox::new();
    let commands: Arc<Mutex<Vec<String>>> = Arc::default();
    let log = commands.clone();
    let recorder = failing(move |a| {
        log.lock().unwrap().push(a.join(" "));
        None
    });
    with(&recorder, &s).unwrap();
    move_pull_request(&s, false);
    with(&recorder, &s).unwrap();
    let commands = commands.lock().unwrap();
    let writes: Vec<&String> = commands.iter().filter(|c| c.contains("worktree add") || c.contains("checkout ")).collect();
    assert!(writes.len() == 2 && writes.iter().all(|c| c.starts_with("-c submodule.recurse=false ")), "{writes:?}");
}

fn pull(branch: &str, source: Option<&str>) -> PullRequestDetail {
    serde_json::from_value(serde_json::json!({
        "id": "PR_1", "number": 7, "title": "T", "url": "u", "state": "OPEN", "isDraft": false, "merged": false, "mergeable": "MERGEABLE",
        "body": "", "bodyHTML": "", "createdAt": "2026-01-01T00:00:00Z", "headRefName": branch, "baseRefName": "main", "headRefOid": "abc",
        "headRepository": source.map(|s| serde_json::json!({ "nameWithOwner": s })), "additions": 1, "deletions": 1, "changedFiles": 1, "viewerCanUpdate": true, "viewerDidAuthor": false
    }))
    .unwrap()
}

fn sample(local_commits: usize) -> PrWorktree {
    PrWorktree { path: "/r/.claude/worktrees/pr-7".into(), branch: BRANCH.into(), remote: "origin".into(), own_remote: true, head_oid: "abcdef1234567890".into(), local_commits, ..PrWorktree::default() }
}

fn prompts(pr: &PullRequestDetail) -> (Vec<String>, Vec<String>) {
    let options = FixOptions { include_general: true, commit: true, push: true, reply_and_resolve: false };
    let found = fix_prompt::FoundFixPrompt { text: "Do it".into(), author: "a".into(), date: None, url: None };
    let plain = vec![
        fix_prompt::build(pr, &repo(), &[], &[], &options),
        fix_prompt::wrap(&found, pr, &repo(), &options),
        crate::ci_fix::build(&crate::ci_fix::PrInfo::new(pr, &repo()), &[], &options, "n0nce"),
    ];
    let adapted = plain.iter().map(|p| adapt(p, &sample(0), pr, &repo())).collect();
    (plain, adapted)
}

#[test]
fn prompt_adaptation() {
    let pr = pull("feature", Some("o/r"));
    let (_, adapted) = prompts(&pr);
    for prompt in &adapted {
        assert!(prompt.contains("isolated git worktree at /r/.claude/worktrees/pr-7 on local branch pullyard/pr-7, checked out at the pull request head abcdef123456."));
        assert!(prompt.contains("`git push origin HEAD:feature`"));
        assert!(!prompt.contains("gh pr checkout 7"));
    }
    assert!(adapted[1].starts_with("Before starting: You are working in an isolated git worktree"));
    assert!(adapt("Custom prompt", &sample(0), &pr, &repo()).starts_with("You are working in an isolated git worktree"));
    assert!(adapt("x", &sample(1), &pr, &repo()).contains("has 1 local commit that is not on the pull request; do not reset or drop it."));
    assert!(adapt("x", &sample(3), &pr, &repo()).contains("has 3 local commits that are not on the pull request; do not reset or drop them."));
}

#[test]
fn fork_or_missing_source_asks_before_pushing() {
    for source in [None, Some(""), Some("someone/r")] {
        let (plain, adapted) = prompts(&pull("feature", source));
        for prompt in plain.iter().chain(&adapted) {
            assert!(prompt.contains("ask me before pushing"), "{prompt}");
            assert!(!prompt.contains("git push"), "{prompt}");
        }
    }
}

#[test]
fn only_plain_branch_names_reach_a_command() {
    for (branch, plain) in [
        ("feature/a_1.2-b", true),
        ("-f", false),
        ("--delete", false),
        ("x`id`", false),
        ("x$(id)", false),
        ("x;id", false),
        ("+main", false),
        ("a:b", false),
        ("x\n", false),
        ("ветка", false),
        ("", false),
    ] {
        assert_eq!(fix_prompt::plain_name(branch), plain, "{branch}");
        let pr = pull(branch, Some("O/R"));
        for prompt in prompts(&pr).1 {
            assert_eq!(prompt.contains(&format!("`git push origin HEAD:{branch}`")), plain);
            assert_eq!(prompt.contains("ask me before pushing"), !plain);
            assert_eq!(prompt.contains("git push"), plain);
        }
        let fix = fix_prompt::build(&pr, &repo(), &[], &[], &FixOptions::default());
        assert_eq!(fix.contains(&format!("Branch: {branch} → main")), plain);
    }
}
