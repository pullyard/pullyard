use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gdk, glib};

use super::layout::PreferredWidth;
use super::pick::{chooser, Choice, Part};
use crate::app::{self, Section};
use crate::claude::git_runner::Git;
use crate::claude::session_worktree::Readiness;
use crate::claude::sessions::{project_root, SessionInfo};
use crate::claude::workspace::Tab;
use crate::claude::{accounts, session_worktree, ClaudeMode, TabKind};
use crate::jira::{self, ImplementPrefs, JiraIssue};
use crate::ui::dialogs::choose_folder;
use crate::ui::widgets::*;
use crate::{rt, settings, util};

const WIDTH: i32 = 720;
const RECENT: usize = 30;
const PAST: usize = 10;
const CHOOSE_PROJECT: &str = "Choose a project to start";
const TERMINAL_NOTE: &str = "Terminal sessions can’t receive prompts from here";
const NOT_A_CHAT: &str = "That session can’t receive prompts. Pick a chat session.";
const SESSION_GONE: &str = "The folder of that session is no longer there. Pick another session.";
const FOLDER_GONE: &str = "That folder is no longer there. Choose another project.";

#[derive(Clone)]
enum Target {
    Open(u64, String),
    Past(Box<SessionInfo>),
}

impl Target {
    fn title(&self) -> &str {
        match self {
            Target::Open(_, title) => title,
            Target::Past(session) => &session.title,
        }
    }

    fn is(&self, other: &Target) -> bool {
        match (self, other) {
            (Target::Open(a, _), Target::Open(b, _)) => a == b,
            (Target::Past(a), Target::Past(b)) => a.id == b.id,
            _ => false,
        }
    }
}

pub(super) struct ImplementForm {
    pub page: adw::NavigationPage,
    issue: RefCell<JiraIssue>,
    marker: String,
    folder: RefCell<Option<String>>,
    profile: RefCell<String>,
    mode: Cell<ClaudeMode>,
    target: RefCell<Option<Target>>,
    existing: Cell<bool>,
    repo: Cell<bool>,
    dirty: RefCell<Option<String>>,
    asked: Cell<u64>,
    checking: Cell<bool>,
    starting: Cell<bool>,
    edited: Cell<bool>,
    filling: Cell<bool>,
    filled: RefCell<String>,
    abandoned: Cell<bool>,
    changed: Box<dyn Fn()>,
    close: Box<dyn Fn()>,
    ui: Parts,
}

struct Parts {
    heading: gtk::Label,
    fresh: gtk::Box,
    old: gtk::Box,
    project: gtk::Label,
    path: gtk::Label,
    account: gtk::Label,
    mode: gtk::Label,
    mode_note: gtk::Label,
    warning: gtk::Label,
    session: gtk::Label,
    worktree_row: gtk::Box,
    worktree: gtk::CheckButton,
    worktree_note: gtk::Label,
    dirty_note: gtk::Label,
    prompt: gtk::TextView,
    count: gtk::Label,
    template: gtk::Button,
    place: gtk::Label,
    error: gtk::Label,
    start: gtk::Button,
    start_text: gtk::Label,
    start_busy: Loader,
}

fn mode_note(mode: ClaudeMode) -> &'static str {
    match mode {
        ClaudeMode::Standard => "Asks before every edit and command",
        ClaudeMode::AcceptEdits => "Edits files, asks before commands",
        ClaudeMode::Plan => "Reads and plans first, then asks",
        ClaudeMode::Auto => "Works on its own until done",
    }
}

fn worktree_note(on: bool, slug: &str, folder: &str) -> String {
    if on {
        format!("A separate checkout on a new claude/{slug}-… branch, so your current work stays untouched.")
    } else {
        format!("The agent works right in {folder}, on whatever is checked out there.")
    }
}

fn characters(n: usize) -> String {
    if n == 1 {
        "1 character".into()
    } else {
        format!("{n} characters")
    }
}

fn labelled(text: &str, control: &impl IsA<gtk::Widget>) -> gtk::Box {
    let b = vbox(5);
    b.append(&label_with(text, &["sy-muted", "sy-small", "sy-bold"]));
    b.append(control);
    b
}

fn note(text: &str, color: &str) -> gtk::Label {
    wrap_label(text, &[color, "sy-small"])
}

fn prefs() -> ImplementPrefs {
    settings::read(|s| s.jira_implement.clone())
}

fn logged_in() -> bool {
    app::get().state.borrow().phase == app::Phase::LoggedIn
}

fn tell_unused(worktree: &str) {
    let text = format!("The session was not started. The new worktree is still in {}.", util::tilde(worktree));
    let app = app::get();
    if app.state.borrow().phase != app::Phase::Locked {
        return app::toast_error(&text);
    }
    app.phase_changed.connect(move |phase| {
        if *phase == app::Phase::Locked {
            return true;
        }
        app::toast_error(&text);
        false
    });
}

fn of_folder(folder: Option<&str>, of: &str) -> bool {
    folder.is_some_and(|f| project_root(of) == project_root(f))
}

type Runner = Rc<dyn Fn(Box<dyn Fn(&Rc<ImplementForm>)>)>;

impl ImplementForm {
    pub fn new(issue: JiraIssue, changed: impl Fn() + 'static, close: impl Fn() + 'static) -> Rc<Self> {
        let slot: Rc<RefCell<std::rc::Weak<ImplementForm>>> = Rc::default();
        let on: Runner = {
            let slot = slot.clone();
            Rc::new(move |f| {
                let me = slot.borrow().upgrade();
                if let Some(me) = me {
                    f(&me);
                }
            })
        };
        let parts_of = |f: fn(&Rc<ImplementForm>) -> Vec<Part>| {
            let slot = slot.clone();
            move || {
                let me = slot.borrow().upgrade();
                me.map(|me| f(&me)).unwrap_or_default()
            }
        };
        let content = vbox(16);
        content.add_css_class("jira-window");
        pad(&content, 18);
        let heading = wrap_label("", &["sy-text", "jira-summary"]);
        heading.set_accessible_role(gtk::AccessibleRole::Heading);
        content.append(&heading);
        let linked = hbox(0);
        linked.add_css_class("linked");
        linked.set_halign(gtk::Align::Start);
        let new = gtk::ToggleButton::with_label("New session");
        let existing = gtk::ToggleButton::with_label("Existing session");
        existing.set_group(Some(&new));
        new.set_active(true);
        linked.append(&new);
        linked.append(&existing);
        content.append(&linked);
        let run = on.clone();
        existing.connect_toggled(move |b| {
            let on = b.is_active();
            run(Box::new(move |me| {
                me.existing.set(on);
                me.sync();
                if on {
                    rt::spawn_local(async { app::get().claude.clone().reload_projects().await });
                }
            }));
        });
        let (project_button, project) = chooser("Project", parts_of(|me| me.project_parts()));
        let path = selectable(note("", "sy-muted"));
        let project_row = labelled("Project", &project_button);
        project_row.append(&path);
        content.append(&project_row);
        let fresh = vbox(16);
        let (account_button, account) = chooser("Claude account", parts_of(|me| me.account_parts()));
        let account_row = labelled("Claude account", &account_button);
        account_row.set_visible(accounts::has_several());
        fresh.append(&account_row);
        let (mode_button, mode) = chooser("Mode", parts_of(|me| me.mode_parts()));
        let mode_row = labelled("Mode", &mode_button);
        let mode_text = note("", "sy-muted");
        let warning = note("The agent acts without asking. Read the work item text first.", "fg-amber");
        mode_row.append(&mode_text);
        mode_row.append(&warning);
        fresh.append(&mode_row);
        let worktree_row = vbox(4);
        let worktree = gtk::CheckButton::with_label("Work in a new git worktree");
        worktree.set_active(prefs().worktree.unwrap_or(true));
        let run = on.clone();
        worktree.connect_toggled(move |_| run(Box::new(|me| me.sync())));
        worktree_row.append(&worktree);
        let (tree_note, dirty_note) = (note("", "sy-muted"), note("", "fg-amber"));
        for l in [&tree_note, &dirty_note] {
            l.set_margin_start(28);
            worktree_row.append(l);
        }
        fresh.append(&worktree_row);
        content.append(&fresh);
        let (session_button, session) = chooser("Session", parts_of(|me| me.session_parts()));
        let old = labelled("Session", &session_button);
        old.append(&note("The session keeps its folder, account and mode.", "sy-muted"));
        content.append(&old);
        let prompt = gtk::TextView::new();
        prompt.set_wrap_mode(gtk::WrapMode::WordChar);
        prompt.set_accepts_tab(false);
        prompt.add_css_class("sy-mono");
        for set in [gtk::TextView::set_top_margin, gtk::TextView::set_bottom_margin, gtk::TextView::set_left_margin, gtk::TextView::set_right_margin] {
            set(&prompt, 10);
        }
        set_label(&prompt, "Prompt");
        let scroll = gtk::ScrolledWindow::new();
        scroll.add_css_class("jira-editor");
        scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        scroll.set_min_content_height(220);
        scroll.set_max_content_height(320);
        scroll.set_propagate_natural_height(true);
        scroll.set_child(Some(&prompt));
        let prompt_row = labelled("Prompt", &scroll);
        let under = hbox(8);
        let count = label_with("", &["sy-muted", "sy-small", "sy-meta-num"]);
        under.append(&count);
        under.append(&spacer());
        let template = flat("Template");
        template.set_tooltip_text(Some("Put the original text back"));
        let run = on.clone();
        template.connect_clicked(move |_| {
            run(Box::new(|me| {
                me.edited.set(false);
                me.fill_prompt();
            }))
        });
        under.append(&template);
        prompt_row.append(&under);
        let place = note("", "sy-muted");
        prompt_row.append(&place);
        content.append(&prompt_row);
        let column = vbox(0);
        let body = scrolled(&content);
        body.set_propagate_natural_height(true);
        column.append(&body);
        column.append(&line());
        let foot = vbox(8);
        margins(&foot, 12, 18, 14, 18);
        let error = selectable(note("", "fg-red"));
        error.set_visible(false);
        foot.append(&error);
        let start = suggested("Start session");
        start.set_halign(gtk::Align::End);
        start.set_tooltip_text(Some("Ctrl+Enter"));
        let face = hbox(8);
        let start_busy = spinner(12);
        let start_text = gtk::Label::new(Some("Start session"));
        face.append(&start_busy);
        face.append(&start_text);
        start.set_child(Some(&face));
        let run = on.clone();
        start.connect_clicked(move |_| run(Box::new(|me| me.start())));
        foot.append(&start);
        column.append(&foot);
        let toolbar = adw::ToolbarView::new();
        let header = adw::HeaderBar::new();
        header.set_show_back_button(false);
        let back = flat("Back to work item");
        back.connect_clicked(|b| {
            let _ = b.activate_action("navigation.pop", None);
        });
        header.pack_start(&back);
        toolbar.add_top_bar(&header);
        toolbar.set_content(Some(&column));
        let sized = hbox(0);
        sized.set_layout_manager(Some(PreferredWidth::new(WIDTH)));
        sized.append(&toolbar);
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let run = on.clone();
        keys.connect_key_pressed(move |_, key, _, modifiers| {
            if !matches!(key, gdk::Key::Return | gdk::Key::KP_Enter) || !modifiers.contains(gdk::ModifierType::CONTROL_MASK) {
                return glib::Propagation::Proceed;
            }
            run(Box::new(|me| me.start()));
            glib::Propagation::Stop
        });
        sized.add_controller(keys);
        let saved = prefs();
        let profile = saved.profile.clone().filter(|id| accounts::is_visible(id)).unwrap_or_else(accounts::active_id);
        let folder = saved.folder(&issue);
        let ui = Parts { heading, fresh, old, project, path, account, mode, mode_note: mode_text, warning, session, worktree_row, worktree, worktree_note: tree_note, dirty_note, prompt, count, template, place, error, start, start_text, start_busy };
        let me = Rc::new(ImplementForm {
            page: adw::NavigationPage::new(&sized, &format!("Implement {}", issue.key)),
            issue: RefCell::new(issue),
            marker: jira::prompt_marker(),
            folder: RefCell::new(None),
            profile: RefCell::new(profile),
            mode: Cell::new(saved.start_mode()),
            target: RefCell::default(),
            existing: Cell::new(false),
            repo: Cell::new(false),
            dirty: RefCell::new(None),
            asked: Cell::new(0),
            checking: Cell::new(false),
            starting: Cell::new(false),
            edited: Cell::new(false),
            filling: Cell::new(false),
            filled: RefCell::default(),
            abandoned: Cell::new(false),
            changed: Box::new(changed),
            close: Box::new(close),
            ui,
        });
        *slot.borrow_mut() = Rc::downgrade(&me);
        me.ui.prompt.buffer().connect_changed(move |_| {
            on(Box::new(|me| {
                if me.filling.get() {
                    return;
                }
                me.edited.set(me.text() != *me.filled.borrow());
                me.sync();
                (me.changed)();
            }))
        });
        me.fill_prompt();
        me.set_folder(folder);
        let ws = app::get().claude.clone();
        if ws.projects.borrow().is_empty() {
            rt::spawn_local(async move { ws.reload_projects().await });
        }
        me
    }

    fn text(&self) -> String {
        let buffer = self.ui.prompt.buffer();
        buffer.text(&buffer.start_iter(), &buffer.end_iter(), false).to_string()
    }

    fn fill_prompt(self: &Rc<Self>) {
        let text = jira::implement_prompt(&self.issue.borrow(), &self.marker);
        self.filling.set(true);
        let buffer = self.ui.prompt.buffer();
        buffer.set_text(&text);
        buffer.place_cursor(&buffer.start_iter());
        self.filling.set(false);
        *self.filled.borrow_mut() = self.text();
        self.sync();
        (self.changed)();
    }

    pub fn address(&self) -> String {
        self.issue.borrow().url.clone()
    }

    pub fn is_edited(&self) -> bool {
        self.edited.get()
    }

    pub fn abandon(&self) {
        self.abandoned.set(true);
    }

    fn stop(&self) {
        self.starting.set(false);
        self.sync();
    }

    fn fail(&self, text: &str) {
        self.stop();
        self.show_error(Some(text));
        if !self.page.is_mapped() {
            app::toast_error(text);
        }
    }

    pub fn item_changed(self: &Rc<Self>, issue: &JiraIssue, before: &str) {
        if self.issue.borrow().url != before || self.starting.get() {
            return;
        }
        *self.issue.borrow_mut() = issue.clone();
        if self.edited.get() {
            self.sync();
        } else {
            self.fill_prompt();
        }
    }

    fn set_folder(self: &Rc<Self>, folder: Option<String>) {
        *self.folder.borrow_mut() = folder.clone();
        self.show_error(None);
        self.repo.set(false);
        *self.dirty.borrow_mut() = None;
        let ask = self.asked.get() + 1;
        self.asked.set(ask);
        self.checking.set(folder.is_some());
        self.sync();
        let Some(folder) = folder else { return };
        let weak = Rc::downgrade(self);
        rt::spawn_local(async move {
            let name = util::last_component(&folder);
            let found = rt::blocking(move || session_worktree::readiness(&Git::shared(), &folder)).await;
            let Some(me) = weak.upgrade().filter(|me| me.asked.get() == ask) else { return };
            me.repo.set(found != Readiness::Plain);
            *me.dirty.borrow_mut() = match &found {
                Readiness::Repository { changed: Ok(true) } => Some(format!("Your uncommitted changes stay in {name}.")),
                Readiness::Repository { changed: Err(e) } => Some(format!("Couldn’t check {name} for uncommitted changes: {e}")),
                Readiness::Failed(e) => Some(format!("Couldn’t check whether {name} can have a worktree: {e}")),
                _ => None,
            };
            me.checking.set(false);
            me.sync();
        });
    }

    fn on_worktree(&self) -> bool {
        self.repo.get() && self.ui.worktree.is_active()
    }

    fn sync(&self) {
        let ui = &self.ui;
        let issue = self.issue.borrow();
        ui.heading.set_text(&jira::session_name(&issue));
        let folder = self.folder.borrow().clone();
        let existing = self.existing.get();
        ui.fresh.set_visible(!existing);
        ui.old.set_visible(existing);
        ui.project.set_text(&folder.as_deref().map_or("Choose a project".to_string(), util::last_component));
        ui.path.set_text(folder.as_deref().unwrap_or(CHOOSE_PROJECT));
        ui.account.set_text(&accounts::by_id(Some(&self.profile.borrow())).map(|p| accounts::display_name(&p)).unwrap_or_default());
        ui.mode.set_text(self.mode.get().title());
        ui.mode_note.set_text(mode_note(self.mode.get()));
        ui.warning.set_visible(self.mode.get() == ClaudeMode::Auto);
        ui.session.set_text(self.target.borrow().as_ref().map_or("Choose a session", |t| t.title()));
        ui.worktree_row.set_visible(self.repo.get());
        let name = folder.as_deref().map(util::last_component).unwrap_or_default();
        ui.worktree_note.set_text(&worktree_note(ui.worktree.is_active(), &session_worktree::slug(&jira::session_name(&issue)), &name));
        ui.dirty_note.set_visible(self.dirty.borrow().is_some() && ui.worktree.is_active());
        ui.dirty_note.set_text(self.dirty.borrow().as_deref().unwrap_or_default());
        let text = self.text();
        ui.count.set_text(&characters(text.chars().count()));
        ui.template.set_visible(self.edited.get());
        ui.place.set_visible(!existing);
        ui.place.set_text(&format!("Added at the end: {}", jira::place_line(self.on_worktree())));
        let starting = self.starting.get();
        let ready = !text.trim().is_empty() && if existing { self.target.borrow().is_some() } else { folder.is_some() && !self.checking.get() };
        ui.start.set_sensitive(ready && !starting);
        ui.start_busy.set_visible(starting);
        ui.start_text.set_text(if starting && !existing && self.on_worktree() { "Creating worktree…" } else { "Start session" });
    }

    fn show_error(&self, text: Option<&str>) {
        self.ui.error.set_visible(text.is_some());
        self.ui.error.set_text(text.unwrap_or_default());
        if let Some(text) = text {
            self.ui.error.announce(text, gtk::AccessibleAnnouncementPriority::High);
        }
    }

    fn project_parts(self: &Rc<Self>) -> Vec<Part> {
        let current = self.folder.borrow().clone();
        let projects = app::get().claude.projects.borrow().clone();
        let mut parts: Vec<Part> = vec![];
        let recent: Vec<_> = projects.into_iter().filter(|p| p.exists()).take(RECENT).collect();
        if !recent.is_empty() {
            parts.push(Part::Title("Recent projects".into()));
        }
        for p in recent {
            let (weak, path) = (Rc::downgrade(self), p.path.clone());
            let row = Choice::new(&p.name(), move || {
                if let Some(me) = weak.upgrade() {
                    me.set_folder(Some(path.clone()));
                }
            });
            parts.push(row.note(p.path.clone()).on(current.as_ref() == Some(&p.path)).part());
        }
        if !parts.is_empty() {
            parts.push(Part::Line);
        }
        let weak = Rc::downgrade(self);
        parts.push(
            Choice::new("Choose Folder…", move || {
                let weak = weak.clone();
                choose_folder("Choose a project", move |folder| {
                    if let Some(me) = weak.upgrade() {
                        me.set_folder(Some(folder));
                    }
                });
            })
            .part(),
        );
        parts
    }

    fn account_parts(self: &Rc<Self>) -> Vec<Part> {
        let current = self.profile.borrow().clone();
        accounts::visible()
            .into_iter()
            .map(|p| {
                let (weak, id) = (Rc::downgrade(self), p.id.clone());
                Choice::new(&accounts::display_name(&p), move || {
                    if let Some(me) = weak.upgrade() {
                        *me.profile.borrow_mut() = id.clone();
                        me.sync();
                    }
                })
                .note(p.email.clone())
                .on(p.id == current)
                .part()
            })
            .collect()
    }

    fn mode_parts(self: &Rc<Self>) -> Vec<Part> {
        ClaudeMode::ALL
            .into_iter()
            .map(|mode| {
                let weak = Rc::downgrade(self);
                Choice::new(mode.title(), move || {
                    if let Some(me) = weak.upgrade() {
                        me.mode.set(mode);
                        me.sync();
                    }
                })
                .note(mode_note(mode).to_string())
                .on(mode == self.mode.get())
                .part()
            })
            .collect()
    }

    fn pick_target(self: &Rc<Self>, target: Target) -> Choice {
        let weak = Rc::downgrade(self);
        let current = self.target.borrow().as_ref().is_some_and(|t| t.is(&target));
        let title = target.title().to_string();
        Choice::new(&title, move || {
            if let Some(me) = weak.upgrade() {
                *me.target.borrow_mut() = Some(target.clone());
                me.sync();
            }
        })
        .on(current)
    }

    fn session_parts(self: &Rc<Self>) -> Vec<Part> {
        let ws = app::get().claude.clone();
        let folder = self.folder.borrow().clone();
        let mut open: Vec<Rc<Tab>> = ws.tabs.borrow().iter().cloned().collect();
        open.sort_by_key(|t| (t.chat.is_none(), !of_folder(folder.as_deref(), &t.folder)));
        let mut parts = vec![];
        if !open.is_empty() {
            parts.push(Part::Title("Open sessions".into()));
        }
        for tab in &open {
            let row = self.pick_target(Target::Open(tab.id, tab.title.borrow().clone()));
            let terminal = tab.chat.is_none();
            let text = if terminal { TERMINAL_NOTE.to_string() } else { util::last_component(&tab.folder) };
            parts.push(row.note(text).off(terminal).part());
        }
        let running: Vec<String> = open.iter().map(|t| t.session_id.borrow().clone()).collect();
        let past: Vec<SessionInfo> = ws
            .projects
            .borrow()
            .iter()
            .filter(|p| of_folder(folder.as_deref(), &p.path))
            .flat_map(|p| p.sessions.iter())
            .filter(|s| !s.archived && s.parent_id.is_none() && !running.contains(&s.id) && ws.has_folder(s))
            .take(PAST)
            .cloned()
            .collect();
        if !past.is_empty() {
            parts.push(Part::Title("Past sessions".into()));
        }
        for session in past {
            let at = util::rel(Some(session.modified));
            parts.push(self.pick_target(Target::Past(Box::new(session))).note(at).part());
        }
        if parts.is_empty() {
            parts.push(Part::Note(if folder.is_some() { "No sessions in this project yet" } else { CHOOSE_PROJECT }.into()));
        }
        parts
    }

    fn start(self: &Rc<Self>) {
        if self.starting.get() || !self.ui.start.is_sensitive() {
            return;
        }
        self.show_error(None);
        if self.existing.get() {
            return self.send();
        }
        let Some(folder) = self.folder.borrow().clone() else { return };
        if !jira::is_folder(&folder) {
            return self.show_error(Some(FOLDER_GONE));
        }
        self.starting.set(true);
        let (issue, mode, profile, text) = (self.issue.borrow().clone(), self.mode.get(), self.profile.borrow().clone(), self.text());
        let (repo, worktree) = (self.repo.get(), self.on_worktree());
        settings::update(|s| {
            let saved = &mut s.jira_implement;
            saved.folders.insert(jira::folder_key(&issue), folder.clone());
            saved.profile = Some(profile.clone());
            saved.remember_mode(mode);
            if repo {
                saved.worktree = Some(worktree);
            }
        });
        self.sync();
        let me = self.clone();
        rt::spawn_local(async move {
            let name = jira::session_name(&issue);
            let mut place = folder.clone();
            let mut made = None;
            if worktree {
                let (from, title) = (folder.clone(), name.clone());
                match rt::blocking(move || session_worktree::create(&Git::shared(), &from, &title)).await {
                    Ok(worktree) => {
                        place = worktree.work_folder.clone();
                        made = Some(worktree);
                    }
                    Err(reason) => return me.fail(&format!("Couldn’t create a worktree: {reason}")),
                }
            }
            if me.abandoned.get() || !logged_in() {
                me.stop();
                if let Some(worktree) = made {
                    tell_unused(&worktree.path);
                }
                return;
            }
            if let Some(warning) = made.and_then(|w| w.warning) {
                app::toast_error(&warning);
            }
            let ws = app::get().claude.clone();
            if ws.account_filter().is_some_and(|id| id != profile) {
                ws.set_account_filter(Some(profile.clone()));
            }
            let tab = ws.new_session_as(&place, Some(jira::final_prompt(&text, worktree)), Some(name), Some(mode), Some(TabKind::Chat), Some(&profile));
            me.finish(tab.id);
        });
    }

    fn send(self: &Rc<Self>) {
        let ws = app::get().claude.clone();
        let (target, text) = (self.target.borrow().clone(), self.text());
        let session = match target {
            Some(Target::Open(id, _)) => {
                let tab = ws.tabs.borrow().iter().find(|t| t.id == id).cloned();
                return self.deliver(tab, &text);
            }
            Some(Target::Past(session)) => session,
            None => return self.deliver(None, &text),
        };
        if let Some(open) = ws.tab_for_session(&session.id) {
            return self.deliver(Some(open), &text);
        }
        self.starting.set(true);
        self.sync();
        let me = self.clone();
        rt::spawn_local(async move {
            let mode = ws.mode_of_past(&session).await;
            if me.abandoned.get() || !logged_in() {
                return me.stop();
            }
            match mode {
                Some(mode) => me.deliver(Some(ws.resume_in(&session, false, Some(TabKind::Chat), Some(mode))), &text),
                None => {
                    me.target.take();
                    me.fail(SESSION_GONE);
                }
            }
        });
    }

    fn deliver(&self, tab: Option<Rc<Tab>>, text: &str) {
        let ws = app::get().claude.clone();
        let Some((tab, chat)) = tab.and_then(|t| Some((t.clone(), t.chat.clone()?))) else { return self.fail(NOT_A_CHAT) };
        self.starting.set(true);
        if !chat.running.get() {
            chat.wake();
        }
        chat.send(text, vec![]);
        let owner = accounts::by_config_dir(tab.config_dir.as_deref()).map(|p| p.id);
        if let Some(owner) = owner.filter(|o| ws.account_filter().is_some_and(|f| f != *o)) {
            ws.set_account_filter(Some(owner));
        }
        self.finish(tab.id);
    }

    fn finish(&self, tab: u64) {
        self.edited.set(false);
        (self.close)();
        app::set_section(Section::Claude);
        app::get().claude.select(tab);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn worktree_choice_is_explained() {
        assert_eq!(worktree_note(true, "web-1-search", "web"), "A separate checkout on a new claude/web-1-search-… branch, so your current work stays untouched.");
        assert_eq!(worktree_note(false, "web-1-search", "web"), "The agent works right in web, on whatever is checked out there.");
    }

    #[test]
    fn prompt_length_is_counted_in_words() {
        assert_eq!(characters(1), "1 character");
        assert_eq!(characters(1200), "1200 characters");
    }

    #[test]
    fn sessions_of_a_worktree_belong_to_its_project() {
        assert!(of_folder(Some("/home/me/web"), "/home/me/web/.claude/worktrees/web-1-a1b2c3"));
        assert!(!of_folder(Some("/home/me/web"), "/home/me/api"));
        assert!(!of_folder(None, "/home/me/web"));
    }
}
