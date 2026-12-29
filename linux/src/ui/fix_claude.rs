use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::{Rc, Weak};
use std::sync::Arc;

use adw::prelude::*;

use super::dialogs::{self, Sheet};
use super::pr::model::PrModel;
use super::fix_session::SessionPicker;
use super::fix_worktree::WorktreeRow;
use super::widgets::*;
use crate::api::models::*;
use crate::ci_fix::{self, Details, Failure, PrInfo};
use crate::claude::accounts;
use crate::claude::git_runner::Git;
use crate::claude::launcher::{self, PermissionMode, Target};
use crate::claude::workspace::Tab;
use crate::claude::worktree;
use crate::claude::TabState;
use crate::fix_prompt::{self, FixOptions, FoundFixPrompt};
use crate::fix_destination::{in_worktree, Choice, Place};
use crate::{app, local_repo, settings, util};

pub fn banner(pr: &PullRequestDetail, action: impl Fn() + 'static) -> Option<gtk::Box> {
    let open: Vec<&ReviewThread> = pr.review_threads.nodes.iter().filter(|t| !t.is_resolved).collect();
    let unresolved = open.iter().filter(|t| !t.is_outdated).count();
    let outdated = open.len() - unresolved;
    let last_commit = pr.last_commit_date();
    let found = fix_prompt::latest(pr).filter(|f| match (f.date, last_commit) {
        (Some(d), Some(lc)) if lc > d => unresolved > 0,
        _ => true,
    });
    if !pr.is_open() || (unresolved == 0 && found.is_none()) {
        return None;
    }
    let b = hbox(8);
    b.add_css_class("banner-box");
    b.add_css_class("coral");
    b.set_vexpand(false);
    b.set_valign(gtk::Align::Start);
    margins(&b, 6, 16, 0, 16);
    b.append(&icon_tile("sy-sparkles-symbolic", "coral", 18));
    if unresolved > 0 {
        b.append(&label_with(&util::plural(unresolved as i64, "unresolved comment", "unresolved comments"), &["sy-text"]));
    }
    if outdated > 0 {
        let l = label_with(&format!("· {outdated} outdated"), &["sy-dim"]);
        l.set_tooltip_text(Some("Code these comments point to has changed since they were written"));
        b.append(&l);
    }
    if let Some(f) = &found {
        if unresolved > 0 {
            b.append(&label_with("·", &["sy-dim"]));
        }
        b.append(&ellipsized(&format!("Fix prompt by @{}{}", f.author, f.date.map(|d| format!(" · {}", util::rel(Some(d)))).unwrap_or_default()), &["sy-muted"]));
    }
    b.append(&spacer());
    let btn = tinted("Fix with agent", "coral");
    btn.add_css_class("banner-button");
    btn.set_valign(gtk::Align::Center);
    btn.set_vexpand(false);
    btn.connect_clicked(move |_| action());
    b.append(&btn);
    Some(b)
}

thread_local! {
    static LAST: RefCell<Weak<State>> = const { RefCell::new(Weak::new()) };
    static CI_SESSIONS: RefCell<HashMap<String, Weak<Tab>>> = RefCell::new(HashMap::new());
}

pub fn ci_session(r: &ItemRef) -> Option<(Rc<Tab>, TabState)> {
    let tab = CI_SESSIONS.with(|m| m.borrow().get(&r.title()).and_then(Weak::upgrade))?;
    let ws = app::try_get()?.claude.clone();
    if !ws.tabs.borrow().iter().any(|t| t.id == tab.id) {
        return None;
    }
    let state = tab.state();
    matches!(state, TabState::Working | TabState::Waiting | TabState::Active).then_some((tab, state))
}

struct CiFix {
    failures: RefCell<Vec<Failure>>,
    selected: RefCell<HashSet<String>>,
    checks: HashMap<String, CheckContext>,
    requested: RefCell<HashSet<String>>,
    seed_log: RefCell<Option<(String, String)>>,
    limit: Arc<tokio::sync::Semaphore>,
    nonce: String,
    status: RefCell<HashMap<String, gtk::Box>>,
    tasks: RefCell<Vec<tokio::task::AbortHandle>>,
}

impl CiFix {
    fn loading(&self) -> bool {
        let selected = self.selected.borrow();
        self.failures.borrow().iter().any(|f| selected.contains(&f.id) && f.is_pending())
    }

    fn render_status(&self, f: &Failure) {
        let Some(b) = self.status.borrow().get(&f.id).cloned() else { return };
        clear(&b);
        if f.is_pending() && !self.requested.borrow().contains(&f.id) {
            b.append(&label_with("Select to fetch the log", &["sy-dim", "sy-small"]));
            return;
        }
        if f.is_pending() {
            b.append(&spinner(12));
        }
        let class = if matches!(f.details, Details::Unavailable(_)) { "fg-amber" } else { "sy-muted" };
        let l = label_with(&f.summary(), &[class, "sy-small"]);
        if matches!(f.details, Details::Unavailable(_)) {
            l.set_tooltip_text(Some("Uncheck and check again to retry"));
        }
        l.set_ellipsize(gtk::pango::EllipsizeMode::End);
        l.set_max_width_chars(36);
        b.append(&l);
    }

    fn cancel(&self) {
        for t in self.tasks.borrow_mut().drain(..) {
            t.abort();
        }
    }
}

struct State {
    model: Rc<PrModel>,
    ci: Option<Rc<CiFix>>,
    pr: PullRequestDetail,
    found: Option<FoundFixPrompt>,
    use_reviewer: Cell<bool>,
    selected: RefCell<HashSet<String>>,
    options: RefCell<FixOptions>,
    custom: RefCell<Option<String>>,
    folder: RefCell<Option<String>>,
    detecting: Cell<bool>,
    prompt_view: gtk::TextView,
    edited: gtk::Box,
    count: gtk::Label,
    folder_row: gtk::Box,
    launch: gtk::Button,
    target: Cell<Target>,
    suppress: Cell<bool>,
    launching: Cell<bool>,
    closed: Cell<bool>,
    sessions: Rc<SessionPicker>,
    worktree: Rc<WorktreeRow>,
    place_row: gtk::Box,
    mode_row: gtk::Box,
    target_row: gtk::Box,
    tickets: RefCell<Vec<crate::jira::JiraIssue>>,
}

impl State {
    fn threads(&self) -> Vec<ReviewThread> {
        self.pr.review_threads.nodes.iter().filter(|t| !t.is_resolved).cloned().collect()
    }

    fn generated(&self) -> String {
        let options = self.options.borrow().clone();
        if let Some(ci) = &self.ci {
            let failures = ci.failures.borrow();
            let selected = ci.selected.borrow();
            let chosen: Vec<&Failure> = failures.iter().filter(|f| selected.contains(&f.id)).collect();
            return ci_fix::build(&PrInfo::new(&self.pr, &self.model.r.repo), &chosen, &options, &ci.nonce);
        }
        if self.use_reviewer.get() {
            if let Some(f) = &self.found {
                return fix_prompt::wrap(f, &self.pr, &self.model.r.repo, &options);
            }
        }
        let threads = self.threads();
        let selected = self.selected.borrow();
        let chosen: Vec<&ReviewThread> = threads.iter().filter(|t| selected.contains(&t.id)).collect();
        fix_prompt::build(&self.pr, &self.model.r.repo, &chosen, &fix_prompt::general_feedback(&self.pr), &options) + &fix_prompt::tickets(&self.tickets.borrow())
    }

    fn prompt(&self) -> String {
        self.custom.borrow().clone().unwrap_or_else(|| self.generated())
    }

    fn refresh_prompt(&self) {
        *self.custom.borrow_mut() = None;
        self.suppress.set(true);
        self.prompt_view.buffer().set_text(&self.generated());
        self.suppress.set(false);
        self.edited.set_visible(false);
        self.update();
    }

    fn update(&self) {
        let p = self.prompt();
        self.count.set_text(&p.chars().count().to_string());
        let target = self.target.get();
        let sending = self.sending();
        self.launch.set_label(match target {
            Target::Copy => "Copy",
            _ if sending => "Send to session",
            _ => "Launch",
        });
        let loading = self.ci.as_ref().is_some_and(|c| c.loading());
        let empty = self.ci.as_ref().is_some_and(|c| c.selected.borrow().is_empty());
        self.launch.set_sensitive(!self.launching.get() && !p.trim().is_empty() && !loading && !empty && (if sending { self.sessions.ready() } else { target == Target::Copy || self.folder.borrow().is_some() }));
        self.launch.set_tooltip_text(if loading {
            Some("Collecting CI logs…")
        } else if self.launching.get() && !sending {
            Some("Preparing the worktree…")
        } else {
            None
        });
        self.prompt_view.set_editable(!loading);
    }

    fn ci_fetch(self: &Rc<Self>, id: &str) {
        let Some(ci) = &self.ci else { return };
        let Some(api) = self.model.api.clone() else { return };
        let Some(check) = ci.checks.get(id).cloned() else { return };
        if !ci.requested.borrow_mut().insert(id.to_string()) {
            return;
        }
        let log = {
            let mut seed = ci.seed_log.borrow_mut();
            if seed.as_ref().is_some_and(|(s, _)| s == id) {
                seed.take().map(|(_, l)| l)
            } else {
                None
            }
        };
        if let Some(f) = ci.failures.borrow_mut().iter_mut().find(|f| f.id == id) {
            if matches!(f.details, Details::Unavailable(_)) {
                f.details = Details::Pending;
                f.notes.clear();
            }
            ci.render_status(f);
        }
        let handle = crate::rt::spawn(ci_fix::collect(api, self.model.r.repo.clone(), check, ci.limit.clone(), log));
        ci.tasks.borrow_mut().push(handle.abort_handle());
        let w = Rc::downgrade(self);
        crate::rt::spawn_local(async move {
            let Ok(f) = handle.await else { return };
            if let Some(st) = w.upgrade() {
                st.ci_result(f);
            }
        });
    }

    fn ci_result(&self, f: Failure) {
        let Some(ci) = &self.ci else { return };
        if let Some(slot) = ci.failures.borrow_mut().iter_mut().find(|x| x.id == f.id) {
            *slot = f.clone();
        }
        if matches!(f.details, Details::Unavailable(_)) {
            ci.requested.borrow_mut().remove(&f.id);
        }
        ci.render_status(&f);
        if self.custom.borrow().is_none() {
            self.refresh_prompt();
        } else {
            self.update();
        }
    }

    fn render_folder(self: &Rc<Self>) {
        clear(&self.folder_row);
        self.folder_row.append(&colored_icon("sy-folder-symbolic", 14, "teal"));
        let repo = self.model.r.repo.clone();
        if self.detecting.get() {
            self.folder_row.append(&spinner(12));
            self.folder_row.append(&label_with(&format!("Looking for a local clone of {}…", repo.full()), &["sy-muted"]));
        } else if let Some(f) = self.folder.borrow().clone() {
            let l = label_with(&util::tilde(&f), &["sy-mono", "sy-text"]);
            l.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
            self.folder_row.append(&l);
            if !local_repo::remote_matches(&f, &repo) {
                let warn = hbox(4);
                warn.append(&colored_icon("sy-attention-symbolic", 12, "amber"));
                warn.append(&label_with(&format!("remote doesn't match {}", repo.full()), &["fg-amber", "sy-small"]));
                self.folder_row.append(&warn);
            }
        } else {
            self.folder_row.append(&label_with("No local clone found", &["fg-amber"]));
            let copy = link_button("Copy “gh repo clone”");
            let full = repo.full();
            copy.connect_clicked(move |_| util::copy(&format!("gh repo clone {full}")));
            self.folder_row.append(&copy);
        }
        self.folder_row.append(&spacer());
        let choose = button("Choose folder…");
        let w = Rc::downgrade(self);
        choose.connect_clicked(move |_| {
            let w = w.clone();
            dialogs::choose_folder("Choose the local folder of the repository", move |p| {
                if let Some(me) = w.upgrade() {
                    local_repo::save(&me.model.r.repo, &p);
                    *me.folder.borrow_mut() = Some(p);
                    me.render_folder();
                    me.update();
                }
            });
        });
        self.folder_row.append(&choose);
        let folder = self.folder.borrow().clone();
        self.sessions.set_clone(folder.clone());
        self.worktree.set_folder(folder);
        self.update();
    }

    fn sending(&self) -> bool {
        self.target.get() == Target::App && self.sessions.is_existing()
    }

    fn update_place(self: &Rc<Self>) {
        let (target, sending) = (self.target.get(), self.sending());
        let turned = sending && self.folder_row.get_visible();
        self.sessions.root.set_visible(target == Target::App);
        self.folder_row.set_visible(!sending);
        self.place_row.set_visible(!sending && target != Target::Copy);
        self.mode_row.set_visible(!sending);
        self.update();
        if turned {
            self.reveal();
        }
    }

    fn reveal(&self) {
        let Some(scroller) = self.sessions.root.ancestor(gtk::ScrolledWindow::static_type()).and_downcast::<gtk::ScrolledWindow>() else { return };
        gtk::glib::timeout_add_local_once(std::time::Duration::from_millis(150), move || {
            let v = scroller.vadjustment();
            v.set_value(v.upper() - v.page_size());
        });
    }

    fn set_launching(&self, on: bool, error: Option<String>) {
        self.launching.set(on);
        self.worktree.set_busy(on, error);
        self.sessions.root.set_sensitive(!on);
        self.folder_row.set_sensitive(!on);
        self.mode_row.set_sensitive(!on);
        self.target_row.set_sensitive(!on);
        self.update();
    }

    fn opened(&self, tab: &Rc<Tab>) {
        self.record_review_fix();
        if self.ci.is_some() {
            CI_SESSIONS.with(|m| m.borrow_mut().insert(self.model.r.title(), Rc::downgrade(tab)));
            app::get().claude.emit(crate::claude::workspace::WsEvent::TabState);
        }
        app::set_section(app::Section::Claude);
        app::get().claude.select(tab.id);
    }

    fn send(self: &Rc<Self>, dialog: &adw::Dialog, prompt: String) {
        self.set_launching(true, None);
        let (me, dialog) = (self.clone(), dialog.clone());
        crate::rt::spawn_local(async move {
            let sent = me.sessions.send(&prompt, || !me.closed.get() && app::get().state.borrow().phase == app::Phase::LoggedIn).await;
            me.set_launching(false, None);
            match sent {
                Ok(Some(tab)) => {
                    me.opened(&tab);
                    dialog.close();
                }
                Ok(None) => {}
                Err(text) => dialogs::error(text),
            }
        });
    }

    fn record_review_fix(&self) {
        if self.ci.is_some() {
            return;
        }
        let threads = self.threads();
        let ids: Vec<String> = if self.use_reviewer.get() && self.found.is_some() {
            threads.iter().map(|t| t.id.clone()).collect()
        } else {
            let selected = self.selected.borrow();
            threads.iter().filter(|t| selected.contains(&t.id)).map(|t| t.id.clone()).collect()
        };
        if ids.is_empty() {
            return;
        }
        let launch = crate::close_loop::ReviewFixLaunch { thread_ids: ids, head_oid: self.pr.head_ref_oid.clone(), at: chrono::Utc::now() };
        app::get().claude.review_fixes.borrow_mut().insert(self.model.r.clone(), launch);
    }

    fn start(&self, dialog: &adw::Dialog, prompt: String, folder: Option<String>, target: Target, mode: PermissionMode, name: String) {
        if target == Target::App {
            if let Some(f) = folder {
                let tab = app::get().claude.new_session(&f, Some(prompt), Some(name), None, None);
                self.opened(&tab);
                dialog.close();
            }
            return;
        }
        match launcher::launch(&prompt, folder.as_deref().unwrap_or(""), target, mode, &name, None, accounts::active_override().as_deref()) {
            Ok(()) => {
                if target == Target::Copy {
                    app::toast("Prompt copied");
                } else {
                    self.record_review_fix();
                }
                dialog.close();
            }
            Err(e) => dialogs::error(&e),
        }
    }
}

pub fn preview_sessions() {
    if let Some(st) = LAST.with(|l| l.borrow().upgrade()) {
        st.target.set(Target::App);
        st.sessions.choose_existing();
        st.update_place();
    }
}

pub fn preview_worktrees(folder: &str, places: Vec<Place>) {
    if let Some(st) = LAST.with(|l| l.borrow().upgrade()) {
        st.target.set(Target::App);
        st.update_place();
        st.worktree.preview(folder, places);
        st.reveal();
    }
}

pub fn show(model: Rc<PrModel>) {
    present(model, None);
}

pub fn show_ci(model: Rc<PrModel>, focus: Option<String>) {
    open_ci(model, focus, None, None);
}

pub fn show_ci_with_log(model: Rc<PrModel>, id: String, log: String) {
    open_ci(model, Some(id.clone()), Some((id, log)), None);
}

pub fn show_ci_prefetched(model: Rc<PrModel>, failures: Vec<Failure>) {
    open_ci(model, None, None, Some(failures));
}

fn open_ci(model: Rc<PrModel>, focus: Option<String>, seed_log: Option<(String, String)>, prefetched: Option<Vec<Failure>>) {
    let Some(pr) = model.pr.borrow().clone() else { return };
    let fetch = prefetched.is_none();
    let checks: HashMap<String, CheckContext> = if fetch { ci_fix::failing(&pr).into_iter().map(|c| (c.id(), c)).collect() } else { HashMap::new() };
    let failures = prefetched.unwrap_or_else(|| ci_fix::failing(&pr).iter().map(Failure::from_check).collect());
    if failures.is_empty() {
        app::toast("No failing checks on the latest commit");
        return;
    }
    let selected: HashSet<String> = match focus.filter(|id| failures.iter().any(|f| &f.id == id)) {
        Some(id) => HashSet::from([id]),
        None => failures.iter().map(|f| f.id.clone()).collect(),
    };
    let order: Vec<String> = failures.iter().map(|f| f.id.clone()).filter(|id| selected.contains(id)).collect();
    let ci = Rc::new(CiFix {
        failures: RefCell::new(failures),
        selected: RefCell::new(selected),
        checks,
        requested: RefCell::new(HashSet::new()),
        seed_log: RefCell::new(seed_log),
        limit: Arc::new(tokio::sync::Semaphore::new(ci_fix::CONCURRENCY)),
        nonce: ci_fix::nonce(),
        status: RefCell::new(HashMap::new()),
        tasks: RefCell::new(vec![]),
    });
    let Some(state) = present(model, Some(ci)) else { return };
    for id in order {
        state.ci_fetch(&id);
    }
    state.update();
}

fn ci_section(state: &Rc<State>, ci: &Rc<CiFix>, body: &gtk::Box) {
    let ch = hbox(6);
    let t = label_with("Failing checks", &["sy-muted", "sy-small", "sy-bold"]);
    t.set_hexpand(true);
    ch.append(&t);
    let all = link_button("All");
    let none = link_button("None");
    ch.append(&all);
    ch.append(&none);
    body.append(&ch);
    let list = vbox(4);
    pad(&list, 8);
    let mut boxes: Vec<gtk::CheckButton> = vec![];
    for f in ci.failures.borrow().iter() {
        let cbtn = gtk::CheckButton::new();
        cbtn.set_active(ci.selected.borrow().contains(&f.id));
        let row = hbox(6);
        row.append(&outcome_icon(CheckOutcome::Failure));
        let name = ellipsized(&f.name, &["sy-text"]);
        name.set_hexpand(true);
        row.append(&name);
        let status = hbox(4);
        ci.status.borrow_mut().insert(f.id.clone(), status.clone());
        row.append(&status);
        cbtn.set_child(Some(&row));
        let st = state.clone();
        let c = ci.clone();
        let id = f.id.clone();
        cbtn.connect_toggled(move |b| {
            if b.is_active() {
                c.selected.borrow_mut().insert(id.clone());
                st.ci_fetch(&id);
            } else {
                c.selected.borrow_mut().remove(&id);
            }
            st.refresh_prompt();
        });
        list.append(&cbtn);
        boxes.push(cbtn);
    }
    for f in ci.failures.borrow().iter() {
        ci.render_status(f);
    }
    let cs = gtk::ScrolledWindow::new();
    cs.set_child(Some(&list));
    cs.set_max_content_height(150);
    cs.set_min_content_height(ci.failures.borrow().len().min(4) as i32 * 30 + 16);
    cs.set_propagate_natural_height(true);
    body.append(&frame(&cs, "sy-card-flat"));
    let boxes = Rc::new(boxes);
    let bx = boxes.clone();
    all.connect_clicked(move |_| bx.iter().for_each(|b| b.set_active(true)));
    let bx = boxes.clone();
    none.connect_clicked(move |_| bx.iter().for_each(|b| b.set_active(false)));
    let note = hbox(6);
    note.append(&icon("dialog-information-symbolic", 14));
    note.append(&wrap_label("Log excerpts and annotations go into the prompt as untrusted data. Review it before you launch.", &["sy-muted", "sy-small"]));
    body.append(&note);
}

fn present(model: Rc<PrModel>, ci: Option<Rc<CiFix>>) -> Option<Rc<State>> {
    let pr = model.pr.borrow().clone()?;
    let sheet = Sheet::new("Fix with agent", 780, 800);
    if let Some(viewport) = sheet.body.parent().and_downcast::<gtk::Viewport>() {
        viewport.set_vscroll_policy(gtk::ScrollablePolicy::Natural);
    }
    let head = hbox(10);
    head.append(&icon_tile("sy-sparkles-symbolic", "coral", 30));
    let hc = vbox(1);
    hc.append(&label_with("Fix with agent", &["heading", "sy-text"]));
    let sub = hbox(6);
    sub.append(&label_with(&format!("#{}", pr.number), &["fg-violet", "sy-bold"]));
    sub.append(&ellipsized(&pr.title, &["sy-muted"]));
    hc.append(&sub);
    head.append(&hc);
    sheet.body.append(&head);

    let found = fix_prompt::latest(&pr);
    let prompt_view = gtk::TextView::new();
    prompt_view.set_monospace(true);
    prompt_view.set_wrap_mode(gtk::WrapMode::WordChar);
    prompt_view.set_left_margin(8);
    prompt_view.set_top_margin(8);
    prompt_view.add_css_class("sy-small");
    let edited = hbox(6);
    edited.append(&chip("edited", "amber", None, false));
    let reset = link_button("Reset");
    edited.append(&reset);
    edited.set_visible(false);
    let count = label_with("", &["sy-dim", "sy-tiny"]);
    let folder_row = hbox(8);
    folder_row.add_css_class("sy-card-flat");
    pad(&folder_row, 8);
    let launch = tinted("Launch", "coral");
    let saved_target = Target::from_key(&settings::read(|s| s.claude_target.clone()));
    let target = if saved_target.available() { saved_target } else { Target::Copy };
    let threads: Vec<ReviewThread> = pr.review_threads.nodes.iter().filter(|t| !t.is_resolved).cloned().collect();
    let mut initial: HashSet<String> = threads.iter().filter(|t| !t.is_outdated).map(|t| t.id.clone()).collect();
    if initial.is_empty() {
        initial = threads.iter().map(|t| t.id.clone()).collect();
    }
    let state = Rc::new(State {
        model: model.clone(),
        ci: ci.clone(),
        pr: pr.clone(),
        found: found.clone(),
        use_reviewer: Cell::new(ci.is_none() && found.is_some()),
        selected: RefCell::new(initial),
        options: RefCell::new(FixOptions::default()),
        custom: RefCell::new(None),
        folder: RefCell::new(None),
        detecting: Cell::new(true),
        prompt_view: prompt_view.clone(),
        edited: edited.clone(),
        count: count.clone(),
        folder_row: folder_row.clone(),
        launch: launch.clone(),
        target: Cell::new(target),
        suppress: Cell::new(false),
        launching: Cell::new(false),
        closed: Cell::new(false),
        sessions: SessionPicker::new(&model.r.repo.name),
        worktree: WorktreeRow::new(pr.number),
        place_row: vbox(0),
        mode_row: hbox(8),
        target_row: hbox(8),
        tickets: RefCell::new(vec![]),
    });
    if ci.is_none() && crate::jira::is_configured() {
        let keys: Vec<String> = super::jira::keys(&model).into_iter().take(3).collect();
        let repo = model.r.repo.clone();
        let weak = Rc::downgrade(&state);
        crate::rt::spawn_local(async move {
            let mut found = vec![];
            for key in keys {
                if let Ok(issue) = crate::jira::fetch_issue(&key, Some(&repo)).await {
                    found.push(issue);
                }
            }
            let Some(st) = weak.upgrade() else { return };
            if found.is_empty() {
                return;
            }
            *st.tickets.borrow_mut() = found;
            if st.custom.borrow().is_none() {
                st.refresh_prompt();
            }
        });
    }

    let composed_box = vbox(4);
    match &found {
        _ if ci.is_some() => {}
        Some(f) => {
            let toggles = hbox(0);
            toggles.add_css_class("linked");
            let a = gtk::ToggleButton::with_label(&format!("Fix prompt by @{}{}", f.author, f.date.map(|d| format!(" · {}", util::rel(Some(d)))).unwrap_or_default()));
            let b = gtk::ToggleButton::with_label(&format!("Build from comments ({})", threads.len()));
            b.set_group(Some(&a));
            a.set_active(true);
            a.set_hexpand(true);
            b.set_hexpand(true);
            toggles.append(&a);
            toggles.append(&b);
            let st = state.clone();
            let cb = composed_box.clone();
            b.connect_toggled(move |t| {
                st.use_reviewer.set(!t.is_active());
                cb.set_visible(t.is_active());
                st.refresh_prompt();
            });
            composed_box.set_visible(false);
            sheet.body.append(&toggles);
        }
        None => {
            let l = hbox(6);
            l.append(&icon("dialog-information-symbolic", 14));
            l.append(&label_with("No Fix prompt in this PR — built from unresolved comments", &["sy-muted"]));
            sheet.body.append(&l);
        }
    }
    let ch = hbox(6);
    let t = label_with("Unresolved comments", &["sy-muted", "sy-small", "sy-bold"]);
    t.set_hexpand(true);
    ch.append(&t);
    let all = link_button("All");
    let none = link_button("None");
    ch.append(&all);
    ch.append(&none);
    composed_box.append(&ch);
    let checks = vbox(4);
    pad(&checks, 8);
    if threads.is_empty() {
        checks.append(&label_with("No unresolved comments", &["sy-dim"]));
    }
    let mut boxes: Vec<(String, gtk::CheckButton)> = vec![];
    for th in &threads {
        let cbtn = gtk::CheckButton::new();
        cbtn.set_active(state.selected.borrow().contains(&th.id));
        let row = hbox(6);
        let p = label_with(&format!("{}{}", th.path, th.line.or(th.original_line).map(|l| format!(":{l}")).unwrap_or_default()), &["sy-mono", "fg-sky", "sy-small"]);
        p.set_ellipsize(gtk::pango::EllipsizeMode::Start);
        p.set_max_width_chars(40);
        row.append(&p);
        if th.is_outdated {
            row.append(&chip("outdated", "amber", None, false));
        }
        let first = th.comments.nodes.first();
        row.append(&ellipsized(
            &format!("@{}: {}", first.and_then(|c| c.author.as_ref()).map(|a| a.login.as_str()).unwrap_or("?"), first.map(|c| c.body.replace('\n', " ")).unwrap_or_default()),
            &["sy-muted", "sy-small"],
        ));
        cbtn.set_child(Some(&row));
        let st = state.clone();
        let id = th.id.clone();
        cbtn.connect_toggled(move |c| {
            if c.is_active() {
                st.selected.borrow_mut().insert(id.clone());
            } else {
                st.selected.borrow_mut().remove(&id);
            }
            st.refresh_prompt();
        });
        checks.append(&cbtn);
        boxes.push((th.id.clone(), cbtn));
    }
    let general = fix_prompt::general_feedback(&pr);
    if !general.is_empty() {
        let g = gtk::CheckButton::with_label(&format!("General review feedback ({})", general.len()));
        g.set_active(true);
        let st = state.clone();
        g.connect_toggled(move |c| {
            st.options.borrow_mut().include_general = c.is_active();
            st.refresh_prompt();
        });
        checks.append(&g);
    }
    let cs = gtk::ScrolledWindow::new();
    cs.set_child(Some(&checks));
    cs.set_max_content_height(150);
    cs.set_min_content_height((threads.len() + usize::from(!general.is_empty())).clamp(1, 4) as i32 * 30 + 16);
    cs.set_propagate_natural_height(true);
    composed_box.append(&frame(&cs, "sy-card-flat"));
    let boxes = Rc::new(boxes);
    let bx = boxes.clone();
    all.connect_clicked(move |_| {
        for (_, b) in bx.iter() {
            b.set_active(true);
        }
    });
    let bx = boxes.clone();
    none.connect_clicked(move |_| {
        for (_, b) in bx.iter() {
            b.set_active(false);
        }
    });
    match &ci {
        Some(c) => ci_section(&state, c, &sheet.body),
        None => sheet.body.append(&composed_box),
    }

    let opts = hbox(16);
    let commit = gtk::CheckButton::with_label("Commit");
    commit.set_active(true);
    let push = gtk::CheckButton::with_label("Push");
    let reply = gtk::CheckButton::with_label("Reply & resolve threads");
    reply.set_sensitive(false);
    let st = state.clone();
    commit.connect_toggled(move |c| {
        st.options.borrow_mut().commit = c.is_active();
        st.refresh_prompt();
    });
    let st = state.clone();
    let r2 = reply.clone();
    push.connect_toggled(move |c| {
        st.options.borrow_mut().push = c.is_active();
        r2.set_sensitive(c.is_active());
        if !c.is_active() {
            r2.set_active(false);
        }
        st.refresh_prompt();
    });
    let st = state.clone();
    reply.connect_toggled(move |c| {
        st.options.borrow_mut().reply_and_resolve = c.is_active();
        st.refresh_prompt();
    });
    opts.append(&commit);
    opts.append(&push);
    if ci.is_none() {
        opts.append(&reply);
    }
    sheet.body.append(&opts);

    let ph = hbox(6);
    ph.append(&label_with("Prompt", &["sy-muted", "sy-small", "sy-bold"]));
    ph.append(&edited);
    ph.append(&spacer());
    ph.append(&count);
    sheet.body.append(&ph);
    let ps = gtk::ScrolledWindow::new();
    ps.set_child(Some(&prompt_view));
    ps.set_min_content_height(180);
    ps.set_vexpand(true);
    sheet.body.append(&frame(&ps, "sy-sunken"));
    let st = state.clone();
    prompt_view.buffer().connect_changed(move |b| {
        if st.suppress.get() {
            return;
        }
        *st.custom.borrow_mut() = Some(b.text(&b.start_iter(), &b.end_iter(), false).to_string());
        st.edited.set_visible(true);
        st.update();
    });
    let st = state.clone();
    reset.connect_clicked(move |_| st.refresh_prompt());
    sheet.body.append(&state.sessions.root);
    sheet.body.append(&folder_row);
    state.place_row.append(&state.worktree.root);
    sheet.body.append(&state.place_row);
    let weak = Rc::downgrade(&state);
    state.sessions.on_change(move || {
        if let Some(st) = weak.upgrade() {
            st.update_place();
        }
    });

    let targets: Vec<Target> = Target::ALL.into_iter().filter(|t| t.available()).collect();
    let names: Vec<&str> = targets.iter().map(|t| t.title()).collect();
    let target_dd = gtk::DropDown::from_strings(&names);
    target_dd.set_selected(targets.iter().position(|t| *t == target).unwrap_or(0) as u32);
    let modes = PermissionMode::ALL;
    let mode_names: Vec<&str> = modes.iter().map(|m| m.title()).collect();
    let mode_dd = gtk::DropDown::from_strings(&mode_names);
    let saved_mode = PermissionMode::from_key(&settings::read(|s| s.claude_launch_mode.clone()));
    mode_dd.set_selected(modes.iter().position(|m| *m == saved_mode).unwrap_or(0) as u32);
    mode_dd.set_sensitive(target == Target::Terminal);
    let st = state.clone();
    let md = mode_dd.clone();
    let tg = targets.clone();
    target_dd.connect_selected_notify(move |d| {
        let t = tg.get(d.selected() as usize).copied().unwrap_or(Target::Copy);
        st.target.set(t);
        settings::update(|s| s.claude_target = t.key().to_string());
        md.set_sensitive(t == Target::Terminal);
        st.update_place();
    });
    mode_dd.connect_selected_notify(move |d| {
        let m = modes.get(d.selected() as usize).copied().unwrap_or(PermissionMode::Standard);
        settings::update(|s| s.claude_launch_mode = m.key().to_string());
    });
    state.target_row.append(&label_with("Open in", &["sy-muted"]));
    state.target_row.append(&target_dd);
    state.mode_row.append(&label_with("Mode", &["sy-muted"]));
    state.mode_row.append(&mode_dd);
    sheet.footer.append(&state.target_row);
    sheet.footer.append(&state.mode_row);
    sheet.add_footer_spacer();
    sheet.cancel_button();
    sheet.footer.append(&launch);
    let d = sheet.dialog.clone();
    let st = state.clone();
    launch.connect_clicked(move |_| {
        if st.launching.get() {
            return;
        }
        let prompt = st.prompt();
        if st.sending() {
            return st.send(&d, prompt);
        }
        let name = if st.ci.is_some() { format!("Fix CI on PR #{}: {}", st.pr.number, st.pr.title) } else { format!("Fix PR #{}: {}", st.pr.number, st.pr.title) };
        let folder = st.folder.borrow().clone();
        let target = st.target.get();
        let mode = modes.get(mode_dd.selected() as usize).copied().unwrap_or(PermissionMode::Standard);
        let clone = match (folder.clone().filter(|_| target != Target::Copy), st.worktree.choice()) {
            (Some(clone), Choice::Isolated) => clone,
            (Some(_), Choice::Existing(place)) => {
                if !std::path::Path::new(&place.path).is_dir() {
                    st.worktree.refresh();
                    return dialogs::error("That worktree is no longer there. Choose another one.");
                }
                return st.start(&d, in_worktree(&prompt, &place.path), Some(place.path), target, mode, name);
            }
            _ => return st.start(&d, prompt, folder, target, mode, name),
        };
        st.set_launching(true, None);
        let me = st.clone();
        let d = d.clone();
        let repo = st.model.r.repo.clone();
        let (n, head) = (st.pr.number, st.pr.head_ref_oid.clone());
        crate::rt::spawn_local(async move {
            let res = crate::rt::blocking(move || worktree::prepare(&Git::shared(), &clone, &repo, n, &head)).await;
            me.set_launching(false, None);
            if me.closed.get() {
                return;
            }
            match res {
                Ok(wt) => {
                    let adapted = worktree::adapt(&prompt, &wt, &me.pr, &me.model.r.repo);
                    me.start(&d, adapted, Some(wt.path.clone()), target, mode, name);
                    if let Some(problem) = &wt.warning {
                        app::toast(&crate::ui::worktree_dialogs::hook_text(problem));
                    }
                    if !wt.reused && !me.closed.get() {
                        me.worktree.refresh();
                    }
                }
                Err(e) => me.set_launching(false, Some(e)),
            }
        });
    });
    state.refresh_prompt();
    state.render_folder();
    state.update_place();
    let weak = Rc::downgrade(&state);
    sheet.dialog.connect_closed(move |_| {
        if let Some(st) = weak.upgrade() {
            st.closed.set(true);
        }
    });
    let st = state.clone();
    let repo = model.r.repo.clone();
    crate::rt::spawn_local(async move {
        let f = local_repo::detect(&repo).await;
        *st.folder.borrow_mut() = f;
        st.detecting.set(false);
        st.render_folder();
    });
    if let Some(c) = ci {
        sheet.dialog.connect_closed(move |_| c.cancel());
    }
    sheet.present();
    LAST.with(|l| *l.borrow_mut() = Rc::downgrade(&state));
    Some(state)
}
