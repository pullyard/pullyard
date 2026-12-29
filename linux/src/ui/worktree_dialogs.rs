use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::mpsc;
use std::time::Duration;

use adw::prelude::*;
use gtk::{gio, glib};

use super::dialogs::Sheet;
use super::menu::Menu;
use super::widgets::*;
use crate::claude::agent_activity;
use crate::claude::git_runner::Git;
use crate::claude::host_fs::HostFs;
use crate::claude::session_worktree;
use crate::claude::sessions::SessionInfo;
use crate::claude::workspace::WsEvent;
use crate::claude::worktree_paths::{locate, Entry};
use crate::claude::worktree_removal::{self, Removal, Removed};
use crate::claude::worktree_safety::{self, Block, Report, WorktreeUse};
use crate::{app, rt, settings, util};

pub const ONLY_OURS: &str = "PullYard removes only worktrees under .claude/worktrees.";
const REMOVE_MENU: &str = "Remove Worktree…";

fn on_main<T: Send + 'static>(ask: impl FnOnce() -> T + Send + 'static) -> Result<T, String> {
    let (tx, rx) = mpsc::channel();
    glib::MainContext::default().invoke(move || {
        let _ = tx.send(ask());
    });
    rx.recv_timeout(Duration::from_secs(10)).map_err(|_| "the window did not answer".to_string())
}

pub fn current_use() -> WorktreeUse {
    let projects: Vec<String> = settings::read(|s| s.local_repo_paths.values().cloned().collect());
    WorktreeUse {
        session_open: Box::new(|path| {
            let fs = HostFs::default();
            for (folder, inputs) in on_main(|| app::get().claude.open_work())? {
                if agent_activity::works_in(fs, &inputs, &folder, path)? {
                    return Ok(true);
                }
            }
            Ok(false)
        }),
        is_project: Box::new(move |path| {
            let real = HostFs::default().real(path)?;
            Ok(HostFs::default().real_all(&projects)?.contains(&real))
        }),
        release: Box::new(|path| {
            let path = path.to_string();
            let _ = on_main(move || app::get().claude.release_git(&path));
        }),
        ..WorktreeUse::default()
    }
}

fn names(all: &[String], shown: usize) -> String {
    let text = all.iter().take(shown).cloned().collect::<Vec<_>>().join(", ");
    if all.len() > shown { format!("{text} and {} more", all.len() - shown) } else { text }
}

pub fn lines(r: &Report) -> Vec<String> {
    let mut out = vec![];
    match r.changed.len() {
        0 => {}
        1 => out.push(format!("1 changed file is not committed: {}", r.changed[0])),
        n => out.push(format!("{n} changed files are not committed: {}", names(&r.changed, 5))),
    }
    if r.has_changes() && !r.marks_complete {
        out.push("There are too many files to delete them safely here. Commit, move or delete them first.".into());
    }
    if let Some(name) = &r.operation {
        out.push(format!("A {name} is not finished."));
    }
    if !r.ignored.is_empty() {
        out.push(format!("Ignored files will be deleted too: {}", names(&r.ignored, 3)));
    }
    if r.build_files {
        out.push("Build files will be deleted too.".into());
    }
    match (&r.branch, r.saved_branch()) {
        (Some(b), _) => out.push(match r.own_commits {
            0 if r.deletes_branch() => format!("The branch {b} is deleted; its commits are in other branches or on the remote."),
            0 => format!("The branch {b} stays."),
            1 => format!("The branch {b} has 1 commit that is nowhere else. The branch stays."),
            n => format!("The branch {b} has {n} commits that are nowhere else. The branch stays."),
        }),
        (None, Some(saved)) if r.own_commits == 1 => out.push(format!("1 commit is on no branch. It is saved as {saved}.")),
        (None, Some(saved)) => out.push(format!("{} commits are on no branch. They are saved as {saved}.", r.own_commits)),
        _ => {}
    }
    let saved = r.saved_lost_branches();
    match (r.lost_commits.len(), saved.len()) {
        (_, 0) => {}
        (1, _) => out.push(format!("1 earlier commit from this worktree is on no branch. It is saved as {}.", saved[0])),
        (n, 1) => out.push(format!("{n} earlier commits from this worktree are on no branch. They are saved as {}.", saved[0])),
        (n, m) => out.push(format!("{n} earlier commits from this worktree are on no branch. They are saved on {m} branches: {}.", names(&saved, 3))),
    }
    match r.stashes {
        0 => {}
        1 => out.push("1 stash made on this branch stays in the repository.".into()),
        n => out.push(format!("{n} stashes made on this branch stay in the repository.")),
    }
    out.push("The session stays in the list and can be read, but not continued.".into());
    out.push("Your main checkout is not touched.".into());
    out
}

pub fn hook_text(problem: &str) -> String {
    format!("The worktree is ready, but the repository’s post-checkout hook failed: {problem}")
}

pub fn block_text(r: &Report) -> String {
    match r.block {
        Some(Block::OpenSession) => "An open session works in this worktree. Close it first.".into(),
        Some(Block::InUse) => format!("Another program is using {}.", r.path),
        Some(Block::Locked) if r.block_detail.is_empty() => "The worktree is locked.".into(),
        Some(Block::Locked) => format!("The worktree is locked: {}", r.block_detail),
        Some(Block::Submodules) => "This worktree has submodules. Remove it with git after checking them.".into(),
        Some(Block::NestedRepository) => format!("Another repository or worktree is inside: {}. Move or remove it first.", r.block_detail),
        Some(Block::LostCommits) => format!("This worktree has {} separate earlier commits that are on no branch, too many to save here. Put the ones you need on branches first, or remove the worktree with git.", r.block_detail),
        _ => ONLY_OURS.into(),
    }
}

fn check_failed(detail: &str) -> String {
    format!("Couldn’t check {detail}. Nothing was deleted.")
}

pub fn failure_text(r: &Removed, path: &str) -> String {
    let text = match r.outcome {
        Removal::CheckFailed => check_failed(&r.detail),
        Removal::Changed => format!("Files in {path} changed in the meantime. Nothing was deleted."),
        Removal::SaveFailed => format!("The commits could not be saved on a branch: {}. Nothing was deleted.", r.detail),
        Removal::FilesLeft => format!("Some files in {} are still in use. Close the program that uses them and delete the folder.", r.detail),
        _ => format!("The worktree was not removed: {}", r.detail),
    };
    let saved: Vec<&str> = r.saved_branch.iter().chain(&r.saved_lost).map(String::as_str).collect();
    if saved.is_empty() { text } else { format!("{text}\nIts commits are saved as {}.", saved.join(", ")) }
}

struct RemoveSheet {
    sheet: Sheet,
    path: String,
    git: Git,
    report: RefCell<Option<Report>>,
    busy: Cell<bool>,
    on_removed: Rc<dyn Fn()>,
}

impl RemoveSheet {
    fn show(self: &Rc<Self>, rows: &[(String, &'static str)], action: Option<gtk::Button>, close: &str) {
        clear(&self.sheet.body);
        clear(&self.sheet.footer);
        let path = selectable(wrap_label(&self.path, &["monospace", "sy-small", "sy-muted"]));
        path.set_wrap_mode(gtk::pango::WrapMode::WordChar);
        self.sheet.body.append(&path);
        for (text, class) in rows {
            let l = selectable(wrap_label(text, &[class]));
            l.set_wrap_mode(gtk::pango::WrapMode::WordChar);
            self.sheet.body.append(&l);
        }
        self.sheet.add_footer_spacer();
        let close = button(close);
        let d = self.sheet.dialog.clone();
        close.connect_clicked(move |_| {
            d.close();
        });
        close.set_sensitive(!self.busy.get());
        self.sheet.footer.append(&close);
        let mut default = close;
        if let Some(action) = action {
            let w = Rc::downgrade(self);
            action.connect_clicked(move |_| {
                if let Some(me) = w.upgrade() {
                    me.act();
                }
            });
            self.sheet.footer.append(&action);
            if !action.has_css_class("destructive-action") {
                default = action;
            }
        }
        self.sheet.dialog.set_default_widget(Some(&default));
        default.grab_focus();
        let spoken: Vec<&str> = rows.iter().map(|(text, _)| text.as_str()).collect();
        if !spoken.is_empty() {
            self.sheet.body.announce(&spoken.join(" "), gtk::AccessibleAnnouncementPriority::Medium);
        }
    }

    fn wait(self: &Rc<Self>, text: &str) {
        self.show(&[], None, "Cancel");
        let row = hbox(8);
        row.append(&spinner(14));
        row.append(&label_with(text, &["sy-muted"]));
        self.sheet.body.append(&row);
        self.sheet.body.announce(text, gtk::AccessibleAnnouncementPriority::Medium);
    }

    fn fail(self: &Rc<Self>, text: String) {
        self.show(&[(text, "fg-red")], Some(suggested("Try Again")), "Close");
    }

    fn present(self: &Rc<Self>, r: Report, note: Option<String>) {
        if r.block.is_some() {
            return self.show(&[(block_text(&r), "fg-amber")], None, "Close");
        }
        let mut rows: Vec<(String, &'static str)> = note.into_iter().map(|n| (n, "fg-amber")).collect();
        rows.extend(lines(&r).into_iter().map(|l| (l, "sy-text")));
        let changes = r.has_changes();
        if changes && !r.marks_complete {
            return self.show(&rows, None, "Keep Worktree");
        }
        *self.report.borrow_mut() = Some(r);
        if changes {
            self.show(&rows, Some(destructive("Delete Changes Too")), "Keep Worktree");
        } else {
            self.show(&rows, Some(suggested("Remove Worktree")), "Cancel");
        }
    }

    fn act(self: &Rc<Self>) {
        if self.busy.get() {
            return;
        }
        match self.report.take() {
            Some(seen) => self.delete(seen),
            None => self.check(None),
        }
    }

    fn check(self: &Rc<Self>, note: Option<String>) {
        self.report.take();
        self.wait("Checking for unsaved work…");
        let (git, path, used) = (self.git.clone(), self.path.clone(), current_use());
        let w = Rc::downgrade(self);
        rt::spawn_local(async move {
            let found = rt::blocking(move || worktree_safety::inspect(&git, &path, &used)).await;
            let Some(me) = w.upgrade() else { return };
            match found {
                Ok(report) => me.present(report, note),
                Err(e) => me.fail(check_failed(&format!("{}: {}", e.what, e.error))),
            }
        });
    }

    fn delete(self: &Rc<Self>, seen: Report) {
        self.busy.set(true);
        self.sheet.dialog.set_can_close(false);
        self.wait("Removing the worktree…");
        let (git, used, me) = (self.git.clone(), current_use(), self.clone());
        rt::spawn_local(async move {
            let result = rt::blocking(move || worktree_removal::remove(&git, &seen, seen.has_changes(), &used)).await;
            me.busy.set(false);
            me.sheet.dialog.set_can_close(true);
            let text = failure_text(&result, &me.path);
            match (result.outcome, result.report) {
                (Removal::Removed, _) => {
                    me.sheet.dialog.close();
                    me.finished();
                }
                (Removal::Blocked, Some(report)) => me.present(report, None),
                (Removal::Changed, _) => me.check(Some(text)),
                (Removal::FilesLeft, _) => {
                    me.show(&[(text, "fg-amber")], None, "Close");
                    me.finished();
                }
                _ => me.fail(text),
            }
        });
    }

    fn finished(&self) {
        (self.on_removed)();
        let ws = app::get().claude.clone();
        rt::spawn_local(async move {
            ws.reload_projects().await;
            ws.emit(WsEvent::Projects);
        });
    }
}

pub fn remove(path: &str, on_removed: impl Fn() + 'static) {
    remove_with(path, Git::shared(), on_removed);
}

pub fn remove_with(path: &str, git: Git, on_removed: impl Fn() + 'static) {
    let sheet = Sheet::new(&format!("Remove the worktree “{}”?", util::last_component(path)), 560, 0);
    sheet.follow_content(560);
    let me = Rc::new(RemoveSheet { sheet, path: path.to_string(), git, report: RefCell::new(None), busy: Cell::new(false), on_removed: Rc::new(on_removed) });
    let open = RefCell::new(Some(me.clone()));
    me.sheet.dialog.connect_closed(move |_| {
        open.take();
    });
    me.check(None);
    me.sheet.present();
}

fn last_session(path: &str) -> Option<String> {
    let ws = app::get().claude.clone();
    let projects = ws.projects.borrow();
    let last = projects.iter().flat_map(|p| p.sessions.iter()).filter(|s| locate(&s.cwd).is_some_and(|p| p.path == path)).map(|s| s.modified).max()?;
    Some(format!("Last session {}", util::rel(Some(last))))
}

fn entry_card(entry: &Entry, git: &Git, refresh: Rc<dyn Fn()>) -> gtk::Box {
    let name = util::last_component(&entry.path);
    let state = label_with("…", &["sy-small", "sy-dim"]);
    let top = hbox(8);
    top.append(&label_with(&name, &["sy-bold", "sy-text"]));
    top.append(&state);
    if let Some(last) = last_session(&entry.path) {
        top.append(&label_with(&last, &["sy-small", "sy-dim"]));
    }
    let details = vbox(3);
    details.set_hexpand(true);
    details.append(&top);
    details.append(&ellipsized(entry.branch.as_deref().unwrap_or("detached HEAD"), &["monospace", "sy-small", "sy-muted"]));
    details.append(&ellipsized(&util::tilde(&entry.path), &["monospace", "sy-small", "sy-dim"]));
    let row = hbox(10);
    pad(&row, 10);
    row.append(&details);
    let remove_button = button(REMOVE_MENU);
    remove_button.set_valign(gtk::Align::Center);
    set_label(&remove_button, &format!("Remove the worktree {name}"));
    let path = entry.path.clone();
    let runner = git.clone();
    remove_button.connect_clicked(move |_| {
        let refresh = refresh.clone();
        remove_with(&path, runner.clone(), move || refresh());
    });
    row.append(&remove_button);
    let (git, path) = (git.clone(), entry.path.clone());
    let state = state.downgrade();
    rt::spawn_local(async move {
        let changed = rt::blocking(move || session_worktree::changed(&git, &path)).await;
        if let Some(state) = state.upgrade() {
            state.set_text(match changed {
                Ok(true) => "changed files",
                Ok(false) => "clean",
                Err(_) => "couldn’t check",
            });
        }
    });
    frame(&row, "sy-card")
}

fn fill(body: &gtk::Box, project: &str, git: &Git) {
    clear(body);
    let row = hbox(8);
    row.append(&spinner(14));
    row.append(&label_with("Loading…", &["sy-muted"]));
    body.append(&row);
    let (runner, folder, used) = (git.clone(), project.to_string(), current_use());
    let (body, project, git) = (body.downgrade(), project.to_string(), git.clone());
    rt::spawn_local(async move {
        let found = rt::blocking(move || worktree_safety::removable(&runner, &folder, &used)).await;
        let Some(body) = body.upgrade() else { return };
        clear(&body);
        match found {
            Err(e) => body.append(&selectable(wrap_label(&format!("Couldn’t check {}: {}", e.what, e.error), &["fg-red"]))),
            Ok(list) if list.is_empty() => body.append(&wrap_label("This project has no worktrees that PullYard can remove.", &["sy-muted"])),
            Ok(list) => {
                let weak = body.downgrade();
                let runner = git.clone();
                let refresh: Rc<dyn Fn()> = Rc::new(move || {
                    if let Some(body) = weak.upgrade() {
                        fill(&body, &project, &runner);
                    }
                });
                for entry in &list {
                    body.append(&entry_card(entry, &git, refresh.clone()));
                }
            }
        }
    });
}

pub fn list(project: &str) {
    let sheet = Sheet::new("Worktrees", 640, 0);
    sheet.follow_content(640);
    sheet.add_footer_spacer();
    let close = button("Close");
    let d = sheet.dialog.clone();
    close.connect_clicked(move |_| {
        d.close();
    });
    sheet.footer.append(&close);
    fill(&sheet.body, project, &Git::shared());
    sheet.present();
}

pub fn add_menu_item(menu: &mut Menu, s: &SessionInfo) {
    let Some(place) = locate(&s.cwd) else {
        if std::path::Path::new(&s.cwd).join(".git").is_file() {
            menu.section(None);
            menu.disabled(REMOVE_MENU);
            menu.disabled(ONLY_OURS);
        }
        return;
    };
    menu.section(None);
    let path = place.path.clone();
    let (action, section): (gio::SimpleAction, gio::Menu) = menu.live_item(REMOVE_MENU, move || remove(&path, || {}));
    let explain = menu.disabled_name();
    let used = current_use();
    rt::spawn_local(async move {
        let path = place.path;
        let answer = rt::blocking(move || {
            let git = Git::shared();
            match git.fs.exists(&path) {
                Ok(false) => Some("This worktree’s folder no longer exists."),
                _ if worktree_safety::is_removable(&git, &path, &used) => None,
                _ => Some(ONLY_OURS),
            }
        })
        .await;
        if let Some(reason) = answer {
            action.set_enabled(false);
            section.append(Some(reason), Some(&explain));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn report() -> Report {
        Report { path: "/r/.claude/worktrees/x-1".into(), branch: Some("claude/x-1".into()), branch_is_ours: true, head: "abcdef0123".into(), marks_complete: true, ..Report::default() }
    }

    #[test]
    fn clean_worktree_lines() {
        assert_eq!(
            lines(&report()),
            [
                "The branch claude/x-1 is deleted; its commits are in other branches or on the remote.",
                "The session stays in the list and can be read, but not continued.",
                "Your main checkout is not touched.",
            ]
        );
    }

    #[test]
    fn every_kind_of_work_is_named() {
        let files: Vec<String> = (1..=7).map(|i| format!("f{i}")).collect();
        let r = Report {
            changed: files.clone(),
            operation: Some("rebase".into()),
            ignored: vec![".env".into()],
            build_files: true,
            own_commits: 2,
            stashes: 1,
            lost_commits: files[..2].to_vec(),
            lost_tips: vec!["1234567890".into()],
            ..report()
        };
        assert_eq!(
            lines(&r)[..7],
            [
                "7 changed files are not committed: f1, f2, f3, f4, f5 and 2 more",
                "A rebase is not finished.",
                "Ignored files will be deleted too: .env",
                "Build files will be deleted too.",
                "The branch claude/x-1 has 2 commits that are nowhere else. The branch stays.",
                "2 earlier commits from this worktree are on no branch. They are saved as pullyard/saved-1234567.",
                "1 stash made on this branch stays in the repository.",
            ]
        );
        let detached = Report { branch: None, own_commits: 1, marks_complete: false, changed: files[..1].to_vec(), ..report() };
        assert_eq!(
            lines(&detached)[..3],
            [
                "1 changed file is not committed: f1",
                "There are too many files to delete them safely here. Commit, move or delete them first.",
                "1 commit is on no branch. It is saved as pullyard/saved-x-1-abcdef0.",
            ]
        );
    }

    #[test]
    fn blocks_and_failures_say_what_to_do() {
        let blocked = |block, detail: &str| block_text(&Report { block: Some(block), block_detail: detail.into(), ..report() });
        assert_eq!(blocked(Block::Locked, "on a disk"), "The worktree is locked: on a disk");
        assert_eq!(blocked(Block::NestedRepository, "/x"), "Another repository or worktree is inside: /x. Move or remove it first.");
        assert_eq!(blocked(Block::NotRemovable, ""), ONLY_OURS);
        assert!(blocked(Block::LostCommits, "21").contains("21 separate earlier commits"));
        let several = Report { lost_commits: vec!["x".into(); 6], lost_tips: ["aaaaaaaa", "bbbbbbbb", "cccccccc", "dddddddd"].map(String::from).to_vec(), ..report() };
        assert!(lines(&several).contains(&"6 earlier commits from this worktree are on no branch. They are saved on 4 branches: pullyard/saved-aaaaaaa, pullyard/saved-bbbbbbb, pullyard/saved-ccccccc and 1 more.".to_string()));
        let failed = Removed { outcome: Removal::CheckFailed, detail: "stashes: timed out".into(), report: None, saved_branch: Some("pullyard/saved-a".into()), saved_lost: vec![], branch_deleted: false };
        assert_eq!(failure_text(&failed, "/w"), "Couldn’t check stashes: timed out. Nothing was deleted.\nIts commits are saved as pullyard/saved-a.");
    }
}
