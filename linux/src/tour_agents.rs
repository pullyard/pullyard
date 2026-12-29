use std::cell::{Cell, RefCell};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::Instant;

use adw::prelude::*;
use serde_json::json;

use crate::app::{self, Section};
use crate::claude::chat::ChatItem;
use crate::claude::git_runner::Git;
use crate::claude::session_worktree::{self, SessionWorktree};
use crate::claude::workspace::Tab;
use crate::claude::TabKind;
use crate::tour::{self, Plan};
use crate::ui::claude::{chat_view, composer_worktree::ComposerWorktree};
use crate::ui::worktree_dialogs;
use crate::{rt, settings};

struct Made {
    clean: SessionWorktree,
    changed: SessionWorktree,
}

struct Scene {
    home: PathBuf,
    made: RefCell<Option<Made>>,
    tab: RefCell<Option<Rc<Tab>>>,
    before: Cell<Option<u64>>,
    saved: Cell<(bool, bool)>,
}

impl Scene {
    fn repo(&self) -> String {
        self.home.join("web-app").to_string_lossy().to_string()
    }

    fn missing_git(&self) -> Git {
        Git { program: Some(self.home.join("missing-git").to_string_lossy().to_string()), ..Git::shared() }
    }

    fn remove(&self, pick: impl Fn(&Made) -> &SessionWorktree, git: Git) {
        match self.made.borrow().as_ref() {
            Some(made) => worktree_dialogs::remove_with(&pick(made).path, git, || {}),
            None => eprintln!("tour: the example worktrees are missing"),
        }
    }

    fn open(&self) {
        let ws = app::get().claude.clone();
        self.before.set(ws.selected_tab().map(|t| t.id));
        app::set_section(Section::Claude);
        let tab = ws.add_tab(&self.repo(), TabKind::Chat, "New session", "", None);
        ws.select(tab.id);
        *self.tab.borrow_mut() = Some(tab);
    }

    fn talk(&self) {
        let Some(chat) = self.tab.borrow().as_ref().and_then(|t| t.chat.clone()) else { return };
        chat.running.set(true);
        chat.busy.set(true);
        chat.turn_started.set(Some(Instant::now()));
        chat.items.borrow_mut().push(ChatItem::User { id: "tour".into(), text: "Searching quickly shows results for an older query. Cancel stale requests.".into(), images: vec![] });
        let reply = "I’ll read the search hook first, then cancel the request that is no longer needed.";
        chat.feed(&json!({ "type": "assistant", "message": { "id": "tour-reply", "role": "assistant", "content": [{ "type": "text", "text": reply }] } }).to_string());
        chat.send("Keep the delay at 250 ms.", vec![]);
    }

    fn close(&self) {
        let ws = app::get().claude.clone();
        if let Some(tab) = self.tab.take() {
            ws.close(&tab);
        }
        if let Some(id) = self.before.get().filter(|id| ws.tabs.borrow().iter().any(|t| t.id == *id)) {
            ws.select(id);
        }
        let (worktree, auto) = self.saved.get();
        settings::preview(|s| {
            s.agents_use_worktree = worktree;
            s.agents_auto_send_now = auto;
        });
        ws.release_git(&self.home.to_string_lossy());
        let home = self.home.clone();
        rt::spawn_local(async move {
            if let Err(e) = rt::blocking(move || std::fs::remove_dir_all(home)).await {
                eprintln!("tour: the example repository was not deleted: {e}");
            }
        });
    }
}

fn git(dir: &str, args: &[&str]) -> Result<(), String> {
    let mut all = vec!["-c", "user.name=Demo", "-c", "user.email=demo@example.com", "-c", "commit.gpgsign=false"];
    all.extend_from_slice(args);
    let r = Git::shared().run(dir, &all);
    if r.ok() { Ok(()) } else { Err(format!("git {} failed: {}", args[0], r.reason())) }
}

fn write(dir: &str, file: &str, text: &str) -> Result<(), String> {
    let path = Path::new(dir).join(file);
    path.parent().map_or(Ok(()), std::fs::create_dir_all).and_then(|_| std::fs::write(&path, text)).map_err(|e| format!("{}: {e}", path.display()))
}

fn prepare(repo: &str) -> Result<Made, String> {
    write(repo, ".gitignore", ".env\nnode_modules/\n")?;
    write(repo, "search.ts", "export const delay = 300;\n")?;
    git(repo, &["init", "--quiet", "-b", "main"])?;
    git(repo, &["add", "."])?;
    git(repo, &["commit", "--quiet", "-m", "Search"])?;
    let clean = session_worktree::create(&Git::shared(), repo, "Tidy search styles")?;
    let changed = session_worktree::create(&Git::shared(), repo, "Cancel stale searches")?;
    let dir = &changed.path;
    write(dir, "search.ts", "export const delay = 100;\n")?;
    git(dir, &["stash", "push", "--quiet"])?;
    write(dir, "search.ts", "export const delay = 200;\n")?;
    git(dir, &["commit", "--quiet", "-am", "Shorter delay"])?;
    write(dir, "search.ts", "export const delay = 250;\n")?;
    write(dir, ".env", "SEARCH_URL=http://localhost\n")?;
    write(dir, "node_modules/vite/index.js", "")?;
    write(repo, "search.ts", "export const delay = 250;\n")?;
    Ok(Made { clean, changed })
}

fn sees(texts: &'static [&'static str]) -> impl Fn() -> bool {
    move || app::main_window().is_some_and(|w| texts.iter().all(|t| tour::shows(w.upcast_ref(), t)))
}

fn sees_whole(texts: &'static [&'static str]) -> impl Fn() -> bool {
    move || {
        let Some(dialog) = app::main_window().and_downcast::<adw::ApplicationWindow>().and_then(|w| w.visible_dialog()) else { return false };
        let clipped = |w: &gtk::Widget| w.downcast_ref::<gtk::ScrolledWindow>().is_some_and(|s| s.vadjustment().upper() > s.vadjustment().page_size() + 1.0);
        texts.iter().all(|t| tour::shows(dialog.upcast_ref(), t)) && tour::find(dialog.upcast_ref(), &clipped).is_none()
    }
}

fn composer(f: impl FnOnce(&ComposerWorktree)) {
    match chat_view::last() {
        Some(v) => f(v.worktree()),
        None => eprintln!("tour: no chat is open"),
    }
}

pub(crate) fn plan(p: &mut Plan) {
    let scene = Rc::new(Scene {
        home: std::env::temp_dir().join(format!("{}-tour-agents-{}", crate::brand::BIN_NAME, uuid::Uuid::new_v4())),
        made: RefCell::new(None),
        tab: RefCell::new(None),
        before: Cell::new(None),
        saved: Cell::new((true, false)),
    });
    let s = scene.clone();
    p.act(move || {
        s.saved.set(settings::read(|s| (s.agents_use_worktree, s.agents_auto_send_now)));
        settings::preview(|s| {
            s.agents_use_worktree = true;
            s.agents_auto_send_now = false;
        });
        rt::spawn_local(async move {
            let repo = s.repo();
            match rt::blocking(move || prepare(&repo)).await {
                Ok(made) => {
                    *s.made.borrow_mut() = Some(made);
                    s.open();
                }
                Err(e) => eprintln!("tour: agents: {e}"),
            }
        });
    });
    p.until("the worktree switch", sees(&["Worktree", "Uncommitted changes in web-app are not in the new worktree."])).wait(1200).shot("21a-worktree-toggle");
    p.act(|| composer(|c| c.preview(true))).until("the progress line", sees(&["Creating worktree…"])).wait(500).shot("21b-worktree-creating");
    let s = scene.clone();
    p.act(move || {
        composer(|c| c.preview(false));
        s.remove(|m| &m.clean, Git::shared());
    })
    .until("the clean worktree, not clipped", sees_whole(&["Your main checkout is not touched."]))
    .wait(600)
    .shot("21c-worktree-remove-clean")
    .act(tour::close_dialog)
    .wait(600);
    let s = scene.clone();
    p.act(move || s.remove(|m| &m.changed, Git::shared()))
        .until("the unsaved work, not clipped", sees_whole(&["1 changed file is not committed", ".env", "1 commit that is nowhere else", "1 stash"]))
        .wait(600)
        .shot("21d-worktree-remove-changes")
        .act(tour::close_dialog)
        .wait(600);
    let s = scene.clone();
    p.act(move || s.remove(|m| &m.changed, s.missing_git()))
        .until("the failed check, not clipped", sees_whole(&["Nothing was deleted."]))
        .wait(600)
        .shot("21e-worktree-check-failed")
        .act(tour::close_dialog)
        .wait(600);
    let s = scene.clone();
    p.act(move || worktree_dialogs::list(&s.repo()))
        .until("both worktrees, not clipped", sees_whole(&["tidy-search-styles", "cancel-stale-searches", "clean", "changed files"]))
        .wait(600)
        .shot("21f-worktrees-list")
        .act(tour::close_dialog)
        .wait(600);
    let s = scene.clone();
    p.act(move || s.talk()).until("the queued message", sees(&["Queued — sends when Claude finishes", "Auto send now"])).wait(1000).shot("22a-send-now-queued");
    let s = scene.clone();
    p.act(move || {
        settings::preview(|s| s.agents_auto_send_now = true);
        if let Some(chat) = s.tab.borrow().as_ref().and_then(|t| t.chat.clone()) {
            let queued: Vec<String> = chat.items.borrow().iter().filter_map(|i| if let ChatItem::User { id, .. } = i { Some(id.clone()) } else { None }).filter(|id| chat.is_queued(id)).collect();
            for id in queued {
                chat.cancel_queued(&id);
            }
        }
    })
    .until("the switch for sending at once", || chat_view::last().is_some_and(|v| v.sends_now()))
    .wait(1000)
    .shot("22b-auto-send-now")
    .act(move || scene.close())
    .wait(800);
}
