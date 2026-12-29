use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::glib;
use gtk::prelude::*;
use vte4::prelude::*;

use super::accounts;
use super::chat::{ChatImage, ChatItem, ChatSession};
use super::git::WorkingCopy;
use super::sessions::{self, Project, SessionInfo};
use super::{notifier, prefs, ClaudeMode, Indicator, ModelOption, TabKind, TabState};
use crate::host::{self, HostCmd};
use crate::activity::NotifyKind;
use crate::signal::Signal;
use crate::{demo, settings, util};

pub struct Tab {
    pub id: u64,
    pub folder: String,
    pub kind: TabKind,
    pub title: RefCell<String>,
    pub session_id: RefCell<String>,
    pub git: Rc<WorkingCopy>,
    pub chat: Option<Rc<ChatSession>>,
    pub config_dir: Option<String>,
    terminal: RefCell<Option<vte4::Terminal>>,
    pub terminal_running: Cell<bool>,
    pub terminal_sleeping: Cell<bool>,
    pub terminal_memory: Cell<i64>,
    pub exit_code: Cell<Option<i32>>,
    pub last_output: Cell<Instant>,
    pub unread: Cell<bool>,
    terminal_pid: Cell<i32>,
    wired: Cell<bool>,
}

impl Tab {
    pub fn terminal(&self) -> vte4::Terminal {
        if let Some(t) = self.terminal.borrow().as_ref() {
            return t.clone();
        }
        let t = vte4::Terminal::new();
        t.set_vexpand(true);
        t.set_hexpand(true);
        t.set_scrollback_lines(10000);
        t.set_mouse_autohide(true);
        t.set_allow_hyperlink(true);
        t.set_bold_is_bright(false);
        t.set_font(Some(&gtk::pango::FontDescription::from_string("Monospace 11")));
        apply_terminal_colors(&t);
        *self.terminal.borrow_mut() = Some(t.clone());
        t
    }

    pub fn has_terminal(&self) -> bool {
        self.terminal.borrow().is_some()
    }

    pub fn running(&self) -> bool {
        match &self.chat {
            Some(c) => c.running.get(),
            None => self.terminal_running.get(),
        }
    }

    pub fn state(&self) -> TabState {
        if let Some(chat) = &self.chat {
            if chat.pending_count() > 0 {
                return TabState::Waiting;
            }
            if chat.busy.get() {
                return TabState::Working;
            }
            if chat.running.get() {
                return TabState::Active;
            }
            return if chat.sleeping.get() { TabState::Sleeping } else { TabState::Stopped };
        }
        if self.terminal_running.get() {
            return if self.last_output.get().elapsed() < Duration::from_secs(3) { TabState::Working } else { TabState::Active };
        }
        if self.terminal_sleeping.get() {
            TabState::Sleeping
        } else {
            TabState::Stopped
        }
    }

    pub fn memory_bytes(&self) -> i64 {
        match &self.chat {
            Some(c) => c.memory_bytes.get(),
            None => self.terminal_memory.get(),
        }
    }

    pub fn pid(&self) -> i32 {
        match &self.chat {
            Some(c) => c.pid(),
            None => {
                if self.terminal_running.get() {
                    self.terminal_pid.get()
                } else {
                    0
                }
            }
        }
    }

    pub fn sleep_now(&self) {
        if let Some(c) = &self.chat {
            c.sleep();
        } else if self.terminal_running.get() {
            self.terminal_sleeping.set(true);
            self.kill_terminal();
        }
    }

    pub fn kill_terminal(&self) {
        let pid = self.terminal_pid.get();
        if pid > 0 && self.terminal_running.get() {
            unsafe {
                libc::kill(pid, libc::SIGHUP);
            }
        }
    }

    pub fn busy(&self) -> bool {
        self.chat.as_ref().map(|c| c.busy.get()).unwrap_or(false)
    }

    pub fn needs_attention(&self) -> bool {
        self.chat.as_ref().map(|c| c.pending_count() > 0).unwrap_or(false)
    }

    pub fn profile(&self) -> Option<crate::settings::ClaudeProfile> {
        accounts::by_config_dir(self.config_dir.as_deref())
    }

    pub fn project_name(&self) -> String {
        util::last_component(&sessions::project_root(&self.folder))
    }

    pub fn indicator(&self) -> Indicator {
        Indicator::for_state(self.state(), self.unread.get())
    }

    pub fn last_assistant_text(&self) -> Option<String> {
        let chat = self.chat.as_ref()?;
        let items = chat.items.borrow();
        items.iter().rev().find_map(|i| match i {
            super::chat::ChatItem::Text(t) => Some(t.text.borrow().clone()),
            _ => None,
        })
    }

    pub fn pending_tool(&self) -> String {
        self.chat.as_ref().and_then(|c| c.pending.borrow().last().map(|p| p.tool_name.clone())).unwrap_or_default()
    }
}

fn history_roots() -> Vec<(String, std::path::PathBuf)> {
    let mut dirs = std::collections::HashSet::new();
    accounts::visible()
        .into_iter()
        .filter_map(|p| {
            let dir = accounts::config_dir(Some(&p));
            dirs.insert(dir.clone()).then(|| (p.id.clone(), std::path::PathBuf::from(dir).join("projects")))
        })
        .collect()
}

pub fn new_session_args(session_id: &str, name: Option<String>, prompt: Option<String>) -> Vec<String> {
    let mut args = vec!["--session-id".to_string(), session_id.to_string()];
    if let Some(n) = name.filter(|n| !n.is_empty()) {
        args.extend(["-n".into(), n]);
    }
    if let Some(p) = prompt.filter(|p| !p.is_empty()) {
        args.extend(["--".into(), p]);
    }
    args
}

pub fn apply_terminal_colors(t: &vte4::Terminal) {
    let dark = crate::theme::is_dark();
    let brand = crate::theme::is_brand();
    let (bg, fg, cursor) = match (brand, dark) {
        (true, _) => (
            crate::theme::brand_hex("panel", dark),
            crate::theme::brand_hex("text", dark),
            crate::theme::brand_hex("accent", dark),
        ),
        (false, true) => ("#1e1e1f", "#e6e6e6", "#3584e4"),
        (false, false) => ("#fcfcfc", "#1f1f1f", "#1c71d8"),
    };
    let palette: Vec<gtk::gdk::RGBA> = if dark {
        ["#2e3436", "#ef2929", "#8ae234", "#fce94f", "#729fcf", "#ad7fa8", "#34e2e2", "#d3d7cf", "#555753", "#ff6b6b", "#9ee66b", "#ffef7a", "#8fb8e8", "#c9a0dc", "#6af0f0", "#eeeeec"]
    } else {
        ["#2e3436", "#cc0000", "#4e9a06", "#c4a000", "#3465a4", "#75507b", "#06989a", "#d3d7cf", "#555753", "#ef2929", "#4e9a06", "#a68b00", "#3465a4", "#ad7fa8", "#06989a", "#eeeeec"]
    }
    .iter()
    .map(|c| util::rgba(c))
    .collect();
    let refs: Vec<&gtk::gdk::RGBA> = palette.iter().collect();
    t.set_colors(Some(&util::rgba(fg)), Some(&util::rgba(bg)), &refs);
    t.set_color_cursor(Some(&util::rgba(cursor)));
}

#[derive(Clone, Debug)]
pub enum WsEvent {
    Tabs,
    Selection,
    Projects,
    TabState,
    Loading,
}

pub struct Workspace {
    pub tabs: RefCell<Vec<Rc<Tab>>>,
    pub selected: Cell<Option<u64>>,
    pub projects: RefCell<Vec<Project>>,
    missing: RefCell<HashSet<String>>,
    pub loading_projects: Cell<bool>,
    pub projects_updated: Cell<Option<chrono::DateTime<chrono::Utc>>>,
    pub show_inspector: Cell<bool>,
    pub review_fixes: RefCell<HashMap<crate::api::models::ItemRef, crate::close_loop::ReviewFixLaunch>>,
    gits: RefCell<HashMap<String, Rc<WorkingCopy>>>,
    monitor: Cell<bool>,
    next_id: Cell<u64>,
    index_warmed: Cell<bool>,
    closed_working_timer: Cell<bool>,
    pub changed: Signal<WsEvent>,
}

impl Workspace {
    pub fn new() -> Rc<Self> {
        Rc::new(Workspace {
            tabs: RefCell::new(vec![]),
            selected: Cell::new(None),
            projects: RefCell::new(vec![]),
            missing: RefCell::default(),
            loading_projects: Cell::new(false),
            projects_updated: Cell::new(None),
            show_inspector: Cell::new(true),
            review_fixes: RefCell::new(HashMap::new()),
            gits: RefCell::new(HashMap::new()),
            monitor: Cell::new(false),
            next_id: Cell::new(1),
            index_warmed: Cell::new(false),
            closed_working_timer: Cell::new(false),
            changed: Signal::new(),
        })
    }

    pub fn emit(&self, e: WsEvent) {
        self.changed.emit(&e);
        notifier::set_badge(self.attention_badge());
    }

    pub fn attention_badge(&self) -> usize {
        self.tabs.borrow().iter().filter(|t| t.state() == TabState::Waiting || t.unread.get()).count()
    }

    fn set_selected(&self, id: Option<u64>) {
        self.selected.set(id);
        let Some(id) = id else { return };
        let tab = self.tabs.borrow().iter().find(|t| t.id == id).cloned();
        if let Some(tab) = tab {
            tab.unread.set(false);
            prefs::mark_seen(&tab.session_id.borrow());
            notifier::withdraw(tab.id);
        }
    }

    pub fn cycle_tab(&self, delta: i64) {
        let ids: Vec<u64> = self.tabs.borrow().iter().map(|t| t.id).collect();
        if ids.is_empty() {
            return;
        }
        let n = ids.len() as i64;
        let i = self.selected.get().and_then(|s| ids.iter().position(|t| *t == s)).unwrap_or(0) as i64;
        self.select(ids[(i + delta).rem_euclid(n) as usize]);
    }

    pub fn is_watching(&self, tab: &Tab) -> bool {
        self.selected.get() == Some(tab.id) && crate::app::is_active() && crate::app::section() == crate::app::Section::Claude
    }

    pub fn window_activated(&self) {
        let Some(tab) = self.selected_tab() else { return };
        if crate::app::section() != crate::app::Section::Claude {
            return;
        }
        prefs::mark_seen(&tab.session_id.borrow());
        notifier::withdraw(tab.id);
        if tab.unread.replace(false) {
            self.emit(WsEvent::TabState);
        }
    }

    pub fn indicator_for(self: &Rc<Self>, s: &SessionInfo) -> Indicator {
        if let Some(tab) = self.tab_for_session(&s.id) {
            return tab.indicator();
        }
        let age = chrono::Utc::now().signed_duration_since(s.modified);
        if age < chrono::Duration::seconds(15) {
            self.schedule_closed_refresh(15 - age.num_seconds().max(0));
            return Indicator::Working;
        }
        if prefs::read(|p| p.is_unread(&s.id, s.modified)) {
            Indicator::Done
        } else {
            Indicator::None
        }
    }

    fn schedule_closed_refresh(self: &Rc<Self>, secs: i64) {
        if self.closed_working_timer.replace(true) {
            return;
        }
        let w = Rc::downgrade(self);
        glib::timeout_add_local_once(Duration::from_millis(secs.max(1) as u64 * 1000 + 300), move || {
            if let Some(me) = w.upgrade() {
                me.closed_working_timer.set(false);
                me.emit(WsEvent::TabState);
            }
        });
    }

    pub fn model(&self) -> ModelOption {
        ModelOption::from_key(&settings::read(|s| s.claude_model.clone()))
    }

    pub fn set_model(&self, m: ModelOption) {
        settings::update(|s| s.claude_model = m.key().to_string());
        self.emit(WsEvent::TabState);
    }

    pub fn model_value(&self) -> String {
        let v = settings::read(|s| s.claude_model.clone());
        if v == "default" {
            String::new()
        } else {
            v
        }
    }

    pub fn set_model_value(&self, value: &str) {
        let v = if value == "default" { String::new() } else { value.to_string() };
        settings::update(|s| s.claude_model = v);
        self.emit(WsEvent::TabState);
    }

    pub fn remember_composer(&self) -> bool {
        settings::read(|s| s.claude_remember_composer)
    }

    pub fn set_remember_composer(&self, on: bool) {
        settings::update(|s| s.claude_remember_composer = on);
    }

    pub fn composer_changed_model(&self, value: &str) {
        if self.remember_composer() {
            self.set_model_value(value);
        }
    }

    pub fn composer_changed_effort(&self, value: &str) {
        if self.remember_composer() {
            self.set_effort(value);
        }
    }

    pub fn composer_changed_mode(&self, value: &str) {
        if self.remember_composer() {
            self.set_mode(ClaudeMode::from_key(value).unwrap_or(ClaudeMode::Standard));
        }
    }

    pub fn defaults_key(&self) -> String {
        format!("{}|{}|{}", self.model_value(), self.effort(), self.mode().key())
    }

    pub fn effort(&self) -> String {
        settings::read(|s| s.claude_effort.clone())
    }

    pub fn set_effort(&self, e: &str) {
        let e = e.to_string();
        settings::update(|s| s.claude_effort = e);
        self.emit(WsEvent::TabState);
    }

    pub fn mode(&self) -> ClaudeMode {
        ClaudeMode::from_key(&settings::read(|s| s.claude_mode.clone())).unwrap_or(ClaudeMode::Standard)
    }

    pub fn set_mode(&self, m: ClaudeMode) {
        settings::update(|s| s.claude_mode = m.key().to_string());
        self.emit(WsEvent::TabState);
    }

    pub fn idle_minutes(&self) -> i64 {
        settings::read(|s| s.claude_idle_minutes)
    }

    pub fn set_idle_minutes(&self, m: i64) {
        settings::update(|s| s.claude_idle_minutes = m);
        self.emit(WsEvent::TabState);
    }

    pub fn preferred_kind(&self) -> TabKind {
        TabKind::from_key(&settings::read(|s| s.claude_ui.clone())).unwrap_or(TabKind::Chat)
    }

    pub fn set_preferred_kind(&self, k: TabKind) {
        settings::update(|s| s.claude_ui = k.key().to_string());
        self.emit(WsEvent::TabState);
    }

    pub fn selected_tab(&self) -> Option<Rc<Tab>> {
        let id = self.selected.get()?;
        self.tabs.borrow().iter().find(|t| t.id == id).cloned()
    }

    pub fn select(&self, id: u64) {
        self.set_selected(Some(id));
        self.emit(WsEvent::Selection);
    }

    pub fn total_memory(&self) -> i64 {
        self.tabs.borrow().iter().map(|t| t.memory_bytes()).sum()
    }

    pub fn running_count(&self) -> usize {
        self.tabs.borrow().iter().filter(|t| t.running()).count()
    }

    pub fn attention_count(&self) -> usize {
        self.tabs.borrow().iter().filter(|t| t.needs_attention()).count()
    }

    pub fn git(&self, folder: &str) -> Rc<WorkingCopy> {
        if let Some(g) = self.gits.borrow().get(folder) {
            return g.clone();
        }
        let g = WorkingCopy::new(folder);
        self.gits.borrow_mut().insert(folder.to_string(), g.clone());
        g.start_watching();
        g.refresh();
        g
    }

    fn start_monitoring(self: &Rc<Self>) {
        if self.monitor.replace(true) {
            return;
        }
        let weak = Rc::downgrade(self);
        glib::timeout_add_seconds_local(15, move || {
            let Some(me) = weak.upgrade() else { return glib::ControlFlow::Break };
            me.tick();
            glib::ControlFlow::Continue
        });
        let weak = Rc::downgrade(self);
        glib::timeout_add_seconds_local(2, move || {
            let Some(me) = weak.upgrade() else { return glib::ControlFlow::Break };
            if me.tabs.borrow().iter().any(|t| t.chat.is_none() && t.terminal_running.get()) {
                me.emit(WsEvent::TabState);
            }
            glib::ControlFlow::Continue
        });
    }

    fn tick(self: &Rc<Self>) {
        let live: Vec<Rc<Tab>> = self.tabs.borrow().iter().filter(|t| t.running()).cloned().collect();
        if !live.is_empty() {
            let me = self.clone();
            crate::rt::spawn_local(async move {
                let snap = crate::rt::blocking(super::memory::snapshot).await;
                for tab in &live {
                    let bytes = super::memory::tree_bytes(tab.pid(), &snap);
                    match &tab.chat {
                        Some(c) => c.memory_bytes.set(bytes),
                        None => tab.terminal_memory.set(bytes),
                    }
                }
                me.emit(WsEvent::TabState);
            });
        }
        let limit = self.idle_minutes();
        if limit <= 0 {
            return;
        }
        let threshold = Duration::from_secs(limit as u64 * 60);
        for tab in self.tabs.borrow().iter() {
            if let Some(c) = &tab.chat {
                if c.can_sleep() && c.last_activity.get().elapsed() > threshold {
                    c.sleep();
                }
            } else if tab.terminal_running.get() && tab.last_output.get().elapsed() > threshold {
                tab.sleep_now();
            }
        }
    }

    pub fn close_tabs(&self, config_dir: Option<&str>) {
        let doomed: Vec<Rc<Tab>> = self.tabs.borrow().iter().filter(|t| t.config_dir.as_deref() == config_dir).cloned().collect();
        if doomed.is_empty() {
            return;
        }
        for t in &doomed {
            if let Some(c) = &t.chat {
                c.stop();
            }
            t.kill_terminal();
            notifier::withdraw(t.id);
        }
        self.tabs.borrow_mut().retain(|t| t.config_dir.as_deref() != config_dir);
        if let Some(sel) = self.selected.get() {
            if !self.tabs.borrow().iter().any(|t| t.id == sel) {
                let first = self.tabs.borrow().first().map(|t| t.id);
                self.set_selected(first);
            }
        }
        self.emit(WsEvent::Tabs);
        self.emit(WsEvent::Selection);
    }

    pub fn account_filter(&self) -> Option<String> {
        settings::read(|s| s.agents_account_filter.clone()).filter(|id| accounts::is_visible(id))
    }

    pub fn set_account_filter(&self, id: Option<String>) {
        settings::update(|s| s.agents_account_filter = id);
        self.emit(WsEvent::Projects);
    }

    pub fn visible_sessions(&self, sessions: &[SessionInfo]) -> Vec<SessionInfo> {
        match self.account_filter().filter(|_| accounts::has_several()) {
            Some(f) => sessions.iter().filter(|s| s.profile_id.as_deref().unwrap_or(accounts::DEFAULT_ID) == f).cloned().collect(),
            None => sessions.to_vec(),
        }
    }

    pub fn close_all_for_profile_switch(&self) {
        for t in self.tabs.borrow().iter() {
            if let Some(c) = &t.chat {
                c.stop();
            }
            t.kill_terminal();
        }
        self.tabs.borrow_mut().clear();
        self.set_selected(None);
        self.projects.borrow_mut().clear();
        self.emit(WsEvent::Tabs);
        self.emit(WsEvent::Projects);
    }

    pub fn sleep_all(&self) {
        for t in self.tabs.borrow().iter() {
            if let Some(c) = &t.chat {
                c.cancel_start();
            }
            if t.running() && t.state() != TabState::Working && t.state() != TabState::Waiting {
                t.sleep_now();
            }
        }
    }

    pub fn stop_all(&self) {
        for t in self.tabs.borrow().iter() {
            if let Some(c) = &t.chat {
                c.stop();
            }
            t.kill_terminal();
        }
    }

    pub async fn reload_projects(self: &Rc<Self>) {
        self.loading_projects.set(true);
        self.emit(WsEvent::Loading);
        let roots = history_roots();
        let scope = roots.clone();
        let (loaded, missing) = crate::rt::blocking(move || {
            let loaded = sessions::load_accounts(roots);
            let missing = sessions::missing_folders(&loaded, |f| Path::new(f).is_dir());
            (loaded, missing)
        })
        .await;
        self.loading_projects.set(false);
        if scope != history_roots() {
            return;
        }
        let next = match demo::folder() {
            Some(f) => loaded.into_iter().filter(|p| p.path.starts_with(&f)).collect(),
            None => loaded,
        };
        self.projects_updated.set(Some(chrono::Utc::now()));
        let same_folders = self.missing.replace(missing.clone()) == missing;
        if same_folders && *self.projects.borrow() == next {
            self.emit(WsEvent::Loading);
            return;
        }
        *self.projects.borrow_mut() = next;
        self.emit(WsEvent::Projects);
        self.prewarm_index();
    }

    fn prewarm_index(self: &Rc<Self>) {
        if self.index_warmed.replace(true) {
            return;
        }
        let files = self.all_session_files();
        crate::rt::spawn_local(async move {
            crate::rt::sleep(Duration::from_secs(8)).await;
            for chunk in files.chunks(10) {
                let chunk = chunk.to_vec();
                crate::rt::blocking(move || {
                    if let Ok(mut index) = super::session_index::shared().lock() {
                        index.update(&chunk);
                    }
                })
                .await;
            }
            crate::rt::blocking(|| {
                if let Ok(mut index) = super::session_index::shared().lock() {
                    index.release();
                }
            })
            .await;
        });
    }

    pub fn all_session_files(&self) -> Vec<std::path::PathBuf> {
        self.projects.borrow().iter().flat_map(|p| p.sessions.iter().map(|s| s.file.clone())).collect()
    }

    pub fn find_session(&self, id: &str) -> Option<SessionInfo> {
        self.projects.borrow().iter().flat_map(|p| p.sessions.iter()).find(|s| s.id == id).cloned()
    }

    pub fn has_folder(&self, s: &SessionInfo) -> bool {
        !self.missing.borrow().contains(&s.cwd)
    }

    pub async fn mode_of_past(&self, s: &SessionInfo) -> Option<String> {
        let (folder, file) = (s.cwd.clone(), s.file.clone());
        let found = crate::rt::blocking(move || Path::new(&folder).is_dir().then(|| sessions::last_mode(&file))).await;
        match found {
            Some(last) => {
                self.missing.borrow_mut().remove(&s.cwd);
                Some(sessions::mode_to_send_into(last.as_deref(), self.mode().key()))
            }
            None => {
                self.missing.borrow_mut().insert(s.cwd.clone());
                None
            }
        }
    }

    pub fn tab_for_session(&self, id: &str) -> Option<Rc<Tab>> {
        self.tabs.borrow().iter().find(|t| *t.session_id.borrow() == id).cloned()
    }

    fn make_tab(self: &Rc<Self>, folder: &str, kind: TabKind, title: &str, session_id: &str, config_dir: Option<String>) -> Rc<Tab> {
        let tab = self.add_tab(folder, kind, title, session_id, config_dir);
        self.set_selected(Some(tab.id));
        self.emit(WsEvent::Tabs);
        self.emit(WsEvent::Selection);
        tab
    }

    pub fn add_tab(self: &Rc<Self>, folder: &str, kind: TabKind, title: &str, session_id: &str, config_dir: Option<String>) -> Rc<Tab> {
        let id = self.next_id.get();
        self.next_id.set(id + 1);
        let tab = Rc::new(Tab {
            id,
            folder: folder.to_string(),
            kind,
            title: RefCell::new(title.to_string()),
            session_id: RefCell::new(session_id.to_string()),
            git: self.git(folder),
            chat: if kind == TabKind::Chat { Some(ChatSession::new(folder, config_dir.clone())) } else { None },
            config_dir,
            terminal: RefCell::new(None),
            terminal_running: Cell::new(false),
            terminal_sleeping: Cell::new(false),
            terminal_memory: Cell::new(0),
            exit_code: Cell::new(None),
            last_output: Cell::new(Instant::now()),
            unread: Cell::new(false),
            terminal_pid: Cell::new(0),
            wired: Cell::new(false),
        });
        if let Some(chat) = &tab.chat {
            let w = Rc::downgrade(self);
            chat.changed.connect(move |e| match w.upgrade() {
                Some(me) => {
                    if matches!(e, super::chat::Event::State) {
                        me.emit(WsEvent::TabState);
                    }
                    true
                }
                None => false,
            });
        }
        self.tabs.borrow_mut().push(tab.clone());
        self.start_monitoring();
        let w = Rc::downgrade(self);
        glib::timeout_add_local_once(Duration::from_secs(4), move || {
            if let Some(me) = w.upgrade() {
                crate::rt::spawn_local(async move { me.reload_projects().await });
            }
        });
        tab
    }

    pub fn new_session(self: &Rc<Self>, folder: &str, prompt: Option<String>, name: Option<String>, mode: Option<ClaudeMode>, kind: Option<TabKind>) -> Rc<Tab> {
        self.new_session_as(folder, prompt, name, mode, kind, None)
    }

    pub fn new_session_as(self: &Rc<Self>, folder: &str, prompt: Option<String>, name: Option<String>, mode: Option<ClaudeMode>, kind: Option<TabKind>, profile_id: Option<&str>) -> Rc<Tab> {
        let kind = kind.unwrap_or_else(|| self.preferred_kind());
        let title = name.clone().or_else(|| prompt.as_ref().map(|p| p.chars().take(48).collect())).unwrap_or_else(|| "New session".into());
        let config_dir = accounts::tab_config_dir(profile_id);
        if kind == TabKind::Chat {
            let tab = self.make_tab(folder, TabKind::Chat, &title, "", config_dir);
            if let Some(c) = tab.chat.as_ref().filter(|_| mode.is_some()) {
                c.keep_mode();
            }
            self.start_chat(&tab, prompt, mode.unwrap_or_else(|| self.mode()).key());
            return tab;
        }
        let session_id = uuid::Uuid::new_v4().to_string().to_lowercase();
        let args = new_session_args(&session_id, name, prompt);
        let tab = self.make_tab(folder, TabKind::Terminal, &title, &session_id, config_dir);
        self.launch_terminal(&tab, args, mode);
        tab
    }

    pub fn resume(self: &Rc<Self>, s: &SessionInfo, fork: bool, kind: Option<TabKind>) -> Rc<Tab> {
        self.resume_in(s, fork, kind, None)
    }

    pub fn resume_in(self: &Rc<Self>, s: &SessionInfo, fork: bool, kind: Option<TabKind>, mode: Option<String>) -> Rc<Tab> {
        let open = self.tab_for_session(&s.id).filter(|_| fork).and_then(|t| t.chat.clone());
        let shown = open.and_then(|c| c.known_mode());
        if !fork {
            if let Some(open) = self.tab_for_session(&s.id) {
                self.select(open.id);
                return open;
            }
        }
        let kind = kind.unwrap_or_else(|| self.preferred_kind());
        let tab = self.make_tab(&s.cwd, kind, &s.title, if fork { "" } else { &s.id }, accounts::tab_config_dir(s.profile_id.as_deref()));
        if kind == TabKind::Chat {
            if let Some(c) = &tab.chat {
                c.load_history(&s.file, 600);
                if shown.is_some() {
                    c.keep_mode();
                }
            }
            self.resume_chat(&tab, &s.id, fork, Some(&s.file), shown.or(mode));
        } else {
            let mut args = vec!["--resume".to_string(), s.id.clone()];
            if fork {
                args.push("--fork-session".into());
            }
            self.launch_terminal(&tab, args, None);
        }
        tab
    }

    fn session_file(&self, id: &str) -> Option<std::path::PathBuf> {
        self.find_session(id).map(|s| s.file)
    }

    pub fn open_in_terminal(self: &Rc<Self>, tab: &Rc<Tab>) {
        let sid = tab.session_id.borrow().clone();
        if sid.is_empty() {
            return;
        }
        if let Some(c) = &tab.chat {
            c.stop();
        }
        let title = tab.title.borrow().clone();
        let t = self.make_tab(&tab.folder, TabKind::Terminal, &title, &sid, tab.config_dir.clone());
        self.launch_terminal(&t, vec!["--resume".into(), sid], None);
        self.tabs.borrow_mut().retain(|x| x.id != tab.id);
        self.set_selected(Some(t.id));
        self.emit(WsEvent::Tabs);
        self.emit(WsEvent::Selection);
    }

    pub fn open_in_chat(self: &Rc<Self>, tab: &Rc<Tab>) {
        let sid = tab.session_id.borrow().clone();
        if sid.is_empty() {
            return;
        }
        tab.kill_terminal();
        let title = tab.title.borrow().clone();
        let c = self.make_tab(&tab.folder, TabKind::Chat, &title, &sid, tab.config_dir.clone());
        let file = self.session_file(&sid);
        if let (Some(file), Some(chat)) = (&file, &c.chat) {
            chat.load_history(file, 600);
        }
        self.resume_chat(&c, &sid, false, file.as_deref(), None);
        self.tabs.borrow_mut().retain(|x| x.id != tab.id);
        self.set_selected(Some(c.id));
        self.emit(WsEvent::Tabs);
        self.emit(WsEvent::Selection);
    }

    pub fn restart(self: &Rc<Self>, tab: &Rc<Tab>) {
        if tab.running() {
            return;
        }
        if tab.kind == TabKind::Chat {
            let has_sid = tab.chat.as_ref().and_then(|c| c.session_id.borrow().clone()).map(|s| !s.is_empty()).unwrap_or(false);
            if has_sid {
                if let Some(c) = &tab.chat {
                    c.wake();
                }
            } else {
                let sid = tab.session_id.borrow().clone();
                let picked = tab.chat.as_ref().and_then(|c| c.chosen_mode());
                if sid.is_empty() {
                    self.start_chat(tab, None, picked.as_deref().unwrap_or(self.mode().key()));
                } else {
                    self.resume_chat(tab, &sid, false, self.session_file(&sid).as_deref(), picked);
                }
            }
        } else {
            tab.terminal_sleeping.set(false);
            let sid = tab.session_id.borrow().clone();
            self.launch_terminal(tab, vec!["--resume".into(), sid], None);
        }
        self.emit(WsEvent::TabState);
    }

    pub fn close(&self, tab: &Rc<Tab>) {
        if let Some(c) = &tab.chat {
            c.stop();
        }
        tab.kill_terminal();
        self.tabs.borrow_mut().retain(|t| t.id != tab.id);
        notifier::withdraw(tab.id);
        if self.selected.get() == Some(tab.id) {
            let last = self.tabs.borrow().last().map(|t| t.id);
            self.set_selected(last);
        }
        self.emit(WsEvent::Tabs);
        self.emit(WsEvent::Selection);
    }

    pub fn continue_edited(self: &Rc<Self>, tab: &Rc<Tab>, info: Option<SessionInfo>, prompt: String) -> Rc<Tab> {
        let title = tab.title.borrow().clone();
        let index = self.tabs.borrow().iter().position(|t| t.id == tab.id);
        let shown = tab.chat.as_ref().and_then(|c| c.known_mode());
        let new = match info {
            Some(mut info) => {
                info.title = title.clone();
                let new = self.resume_in(&info, false, Some(TabKind::Chat), shown.clone());
                if let Some(c) = &new.chat {
                    if shown.is_some() {
                        c.keep_mode();
                    }
                    c.items.borrow_mut().retain(|i| i.id() != "nresumed");
                    c.changed.emit(&super::chat::Event::Reset);
                    c.send(&prompt, vec![]);
                }
                new
            }
            None => {
                let new = self.make_tab(&tab.folder, TabKind::Chat, &title, "", accounts::tab_config_dir(tab.profile().map(|p| p.id).as_deref()));
                if let Some(c) = new.chat.as_ref().filter(|_| shown.is_some()) {
                    c.keep_mode();
                }
                self.start_chat(&new, Some(prompt), shown.as_deref().unwrap_or(self.mode().key()));
                new
            }
        };
        *new.title.borrow_mut() = title;
        if let Some(c) = &tab.chat {
            c.stop();
        }
        tab.kill_terminal();
        notifier::withdraw(tab.id);
        {
            let mut tabs = self.tabs.borrow_mut();
            tabs.retain(|t| t.id != tab.id);
            if let (Some(index), Some(current)) = (index, tabs.iter().position(|t| t.id == new.id)) {
                if index < current {
                    let moved = tabs.remove(current);
                    tabs.insert(index, moved);
                }
            }
        }
        self.set_selected(Some(new.id));
        self.emit(WsEvent::Tabs);
        self.emit(WsEvent::Selection);
        new
    }

    pub fn move_to_folder(self: &Rc<Self>, from: &Rc<Tab>, folder: &str, title: &str, message: (String, Vec<ChatImage>), draft: (String, Vec<ChatImage>)) -> Rc<Tab> {
        let selected = self.selected.get() == Some(from.id);
        let new = self.add_tab(folder, TabKind::Chat, title, "", from.config_dir.clone());
        if let (Some(old), Some(chat)) = (&from.chat, &new.chat) {
            let model = Some(old.model_value.borrow().clone()).filter(|m| !m.is_empty() && m != "default");
            let effort = old.effort.borrow().clone();
            let mode = old.permission_mode.borrow().clone();
            if old.chosen_mode().is_some() {
                chat.keep_mode();
            }
            self.start_chat_with(&new, None, false, None, &mode, model.unwrap_or_default(), effort);
            if !draft.0.is_empty() || !draft.1.is_empty() {
                *chat.draft.borrow_mut() = Some(draft.0);
                *chat.draft_images.borrow_mut() = draft.1;
            }
            chat.send(&message.0, message.1);
            old.stop();
        }
        notifier::withdraw(from.id);
        {
            let mut tabs = self.tabs.borrow_mut();
            let place = tabs.iter().position(|t| t.id == from.id);
            tabs.retain(|t| t.id != from.id && t.id != new.id);
            let place = place.unwrap_or(tabs.len()).min(tabs.len());
            tabs.insert(place, new.clone());
        }
        if selected {
            self.set_selected(Some(new.id));
        }
        self.emit(WsEvent::Tabs);
        self.emit(WsEvent::Selection);
        new
    }

    pub fn open_work(&self) -> Vec<(String, Vec<serde_json::Value>)> {
        let inputs = |chat: &ChatSession| {
            let items = chat.items.borrow();
            items
                .iter()
                .rev()
                .take(super::agent_activity::WINDOW)
                .filter_map(|i| match i {
                    ChatItem::Tool(t) => Some(serde_json::Value::Object(t.input.borrow().clone())),
                    _ => None,
                })
                .collect()
        };
        self.tabs.borrow().iter().map(|t| (t.folder.clone(), t.chat.as_deref().map(inputs).unwrap_or_default())).collect()
    }

    pub fn release_git(&self, folder: &str) {
        self.gits.borrow_mut().retain(|path, _| !super::host_fs::holds(folder, path));
    }

    pub fn apply_model_to_current(&self) {
        let Some(tab) = self.selected_tab() else { return };
        let model = self.model_value();
        if !tab.running() || model.is_empty() {
            return;
        }
        match &tab.chat {
            Some(c) => c.set_model(&model),
            None => tab.terminal().feed_child(format!("/model {model}\r").as_bytes()),
        }
    }

    pub fn send(self: &Rc<Self>, text: &str, tab: Option<Rc<Tab>>, submit: bool) {
        let Some(tab) = tab.or_else(|| self.selected_tab()) else { return };
        if let Some(c) = &tab.chat {
            if !c.running.get() {
                self.restart(&tab);
            }
            c.send(text, vec![]);
            return;
        }
        if !tab.running() {
            return;
        }
        let t = tab.terminal();
        t.feed_child(format!("\u{1b}[200~{text}\u{1b}[201~").as_bytes());
        if submit {
            t.feed_child(b"\r");
        }
        t.grab_focus();
    }

    fn start_chat(self: &Rc<Self>, tab: &Rc<Tab>, prompt: Option<String>, mode: &str) {
        self.start_chat_with(tab, None, false, prompt, mode, self.model_value(), self.effort());
    }

    fn resume_chat(self: &Rc<Self>, tab: &Rc<Tab>, session: &str, fork: bool, file: Option<&Path>, mode: Option<String>) {
        if let (Some(chat), Some(file), None) = (&tab.chat, file, &mode) {
            chat.find_mode(file);
        }
        let mode = mode.unwrap_or_else(|| self.mode().key().to_string());
        self.start_chat_with(tab, Some(session.to_string()), fork, None, &mode, self.model_value(), self.effort());
    }

    #[allow(clippy::too_many_arguments)]
    fn start_chat_with(self: &Rc<Self>, tab: &Rc<Tab>, resume: Option<String>, fork: bool, prompt: Option<String>, mode: &str, model: String, effort: String) {
        let Some(chat) = tab.chat.clone() else { return };
        let wt = Rc::downgrade(tab);
        let ws = Rc::downgrade(self);
        *chat.on_session_id.borrow_mut() = Some(Rc::new(move |sid| {
            if let Some(t) = wt.upgrade() {
                *t.session_id.borrow_mut() = sid;
            }
            if let Some(w) = ws.upgrade() {
                w.emit(WsEvent::TabState);
            }
        }));
        let wt = Rc::downgrade(tab);
        let ws = Rc::downgrade(self);
        *chat.on_turn_finished.borrow_mut() = Some(Rc::new(move || {
            let Some(t) = wt.upgrade() else { return };
            t.git.refresh();
            let Some(w) = ws.upgrade() else { return };
            if w.is_watching(&t) {
                prefs::mark_seen(&t.session_id.borrow());
            } else {
                t.unread.set(true);
                let title = format!("Agent finished · {}", t.title.borrow());
                notifier::post(t.id, NotifyKind::AgentFinished, &title, &notifier::snippet(t.last_assistant_text().as_deref()));
                w.emit(WsEvent::TabState);
            }
        }));
        let wt = Rc::downgrade(tab);
        let ws = Rc::downgrade(self);
        *chat.on_attention.borrow_mut() = Some(Rc::new(move || {
            let Some(t) = wt.upgrade() else { return };
            let Some(w) = ws.upgrade() else { return };
            w.emit(WsEvent::TabState);
            if !w.is_watching(&t) {
                let title = t.title.borrow().clone();
                notifier::post(t.id, NotifyKind::AgentInput, &title, &notifier::needs_input_body(&t.pending_tool()));
            }
        }));
        chat.start(
            resume,
            fork,
            if model.is_empty() { None } else { Some(model) },
            if effort.is_empty() { None } else { Some(effort) },
            Some(mode.to_string()),
            prompt,
        );
    }

    pub fn launch_terminal(self: &Rc<Self>, tab: &Rc<Tab>, extra: Vec<String>, mode: Option<ClaudeMode>) {
        let Some(bin) = host::claude_binary() else {
            tab.exit_code.set(Some(127));
            self.emit(WsEvent::TabState);
            return;
        };
        let mode = mode.unwrap_or_else(|| self.mode());
        let mut args: Vec<String> = vec![];
        let model = self.model_value();
        if !model.is_empty() {
            args.extend(["--model".into(), model]);
        }
        let effort = self.effort();
        if !effort.is_empty() {
            args.extend(["--effort".into(), effort]);
        }
        if mode != ClaudeMode::Standard {
            args.extend(["--permission-mode".into(), mode.key().into()]);
        }
        args.extend(extra);
        let env = accounts::env(tab.config_dir.as_deref(), &bin);
        let unset: String = env.unset.iter().map(|k| format!("-u {} ", util::shell_quote(k))).collect();
        let command = format!("exec env {unset}{} {}", util::shell_quote(&bin), args.iter().map(|a| util::shell_quote(a)).collect::<Vec<_>>().join(" "));
        let shell = host::user_shell();
        let mut cmd = HostCmd::new(&shell).args(["-l", "-c", command.as_str()]).cwd(&tab.folder);
        let mut envs: Vec<(String, String)> = vec![("TERM".into(), "xterm-256color".into()), ("COLORTERM".into(), "truecolor".into())];
        envs.extend(env.set);
        if std::env::var("LANG").is_err() {
            envs.push(("LANG".into(), "C.UTF-8".into()));
        }
        for (k, v) in &envs {
            cmd = cmd.env(k, v);
        }
        let argv = cmd.argv();
        let argv_refs: Vec<&str> = argv.iter().map(|s| s.as_str()).collect();
        let env_strings: Vec<String> = if util::is_flatpak() { vec![] } else { envs.iter().map(|(k, v)| format!("{k}={v}")).collect() };
        let env_refs: Vec<&str> = env_strings.iter().map(|s| s.as_str()).collect();
        let term = tab.terminal();
        tab.terminal_running.set(true);
        tab.exit_code.set(None);
        tab.last_output.set(Instant::now());
        if !tab.wired.replace(true) {
            let wt = Rc::downgrade(tab);
            term.connect_contents_changed(move |_| {
                if let Some(t) = wt.upgrade() {
                    t.last_output.set(Instant::now());
                }
            });
            let wt = Rc::downgrade(tab);
            let ws = Rc::downgrade(self);
            term.connect_child_exited(move |_, status| {
                if let Some(t) = wt.upgrade() {
                    t.terminal_running.set(false);
                    t.exit_code.set(Some(status));
                }
                if let Some(w) = ws.upgrade() {
                    w.emit(WsEvent::TabState);
                }
            });
        }
        let wt = Rc::downgrade(tab);
        let ws = Rc::downgrade(self);
        term.spawn_async(
            vte4::PtyFlags::DEFAULT,
            Some(&tab.folder),
            &argv_refs,
            &env_refs,
            glib::SpawnFlags::SEARCH_PATH,
            || {},
            -1,
            None::<&gtk::gio::Cancellable>,
            move |res| {
                let Some(t) = wt.upgrade() else { return };
                match res {
                    Ok(pid) => t.terminal_pid.set(pid.0),
                    Err(e) => {
                        t.terminal_running.set(false);
                        t.exit_code.set(Some(-1));
                        t.terminal().feed(format!("\r\nCouldn't start claude: {e}\r\n").as_bytes());
                    }
                }
                if let Some(w) = ws.upgrade() {
                    w.emit(WsEvent::TabState);
                }
            },
        );
        self.emit(WsEvent::TabState);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prompt_is_passed_after_separator() {
        let args = new_session_args("abc", Some("Fix".into()), Some("--dangerously-skip-permissions".into()));
        assert_eq!(args, vec!["--session-id", "abc", "-n", "Fix", "--", "--dangerously-skip-permissions"]);
        assert_eq!(new_session_args("abc", None, Some(String::new())), vec!["--session-id", "abc"]);
    }
}
