use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;

use super::widgets::*;
use crate::claude::sessions::SessionInfo;
use crate::claude::workspace::Tab;
use crate::claude::{accounts, prefs, TabKind, TabState};
use crate::fix_destination::{preselect, Matcher, OpenChat, Pick};
use crate::{app, util};

const GONE: &str = "The folder of that session is no longer there. Pick another session.";
pub const UNAVAILABLE: &str = "That session can’t receive prompts. Pick a chat session.";
const TERMINAL_NOTE: &str = "Terminal sessions can’t receive prompts from here";
const RECENT: usize = 10;

pub struct SessionPicker {
    pub root: gtk::Box,
    body: gtk::Box,
    list: gtk::Box,
    warning: gtk::Label,
    existing: gtk::ToggleButton,
    repo: String,
    clone: RefCell<Option<String>>,
    pick: RefCell<Option<Pick>>,
    loading: Cell<bool>,
    asked: Cell<bool>,
    changed: RefCell<Option<Rc<dyn Fn()>>>,
}

fn state_name(state: TabState) -> &'static str {
    match state {
        TabState::Working => "Working",
        TabState::Waiting => "Waiting for you",
        TabState::Active => "Idle",
        TabState::Sleeping => "Asleep",
        TabState::Stopped => "Stopped",
    }
}

fn titled(title: &str) -> String {
    if title.trim().is_empty() { "Untitled session".into() } else { title.to_string() }
}

fn receives(tab: &Tab) -> bool {
    tab.chat.as_ref().is_some_and(|c| c.running.get() || !tab.session_id.borrow().is_empty())
}

impl SessionPicker {
    pub fn new(repo: &str) -> Rc<Self> {
        let root = vbox(6);
        let switch = hbox(0);
        switch.add_css_class("linked");
        let fresh = gtk::ToggleButton::with_label("New session");
        let existing = gtk::ToggleButton::with_label("Existing session");
        existing.set_group(Some(&fresh));
        fresh.set_active(true);
        switch.append(&fresh);
        switch.append(&existing);
        root.append(&switch);
        let body = vbox(4);
        body.append(&label_with("Send to", &["sy-muted", "sy-small", "sy-bold"]));
        let list = vbox(0);
        pad(&list, 4);
        let scroll = gtk::ScrolledWindow::new();
        scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        scroll.set_child(Some(&list));
        scroll.set_propagate_natural_height(true);
        scroll.set_max_content_height(170);
        scroll.set_min_content_height(170);
        body.append(&frame(&scroll, "sy-card-flat"));
        let warning = wrap_label("", &["fg-amber", "sy-small"]);
        body.append(&warning);
        body.set_visible(false);
        root.append(&body);
        let me = Rc::new(SessionPicker {
            root,
            body,
            list,
            warning,
            existing: existing.clone(),
            repo: repo.to_string(),
            clone: RefCell::new(None),
            pick: RefCell::new(None),
            loading: Cell::new(false),
            asked: Cell::new(false),
            changed: RefCell::new(None),
        });
        let weak = Rc::downgrade(&me);
        existing.connect_toggled(move |b| {
            let Some(me) = weak.upgrade() else { return };
            me.body.set_visible(b.is_active());
            if b.is_active() {
                me.load();
            }
            me.tell();
        });
        me
    }

    pub fn on_change(&self, f: impl Fn() + 'static) {
        *self.changed.borrow_mut() = Some(Rc::new(f));
    }

    fn tell(&self) {
        let f = self.changed.borrow().clone();
        if let Some(f) = f {
            f();
        }
    }

    pub fn set_clone(self: &Rc<Self>, clone: Option<String>) {
        if *self.clone.borrow() != clone {
            *self.clone.borrow_mut() = clone;
            self.render();
        }
    }

    pub fn choose_existing(&self) {
        self.existing.set_active(true);
    }

    pub fn is_existing(&self) -> bool {
        self.existing.is_active()
    }

    pub fn ready(&self) -> bool {
        self.pick.borrow().is_some()
    }

    fn matcher(&self) -> Matcher {
        Matcher { clone: self.clone.borrow().clone(), name: self.repo.clone() }
    }

    fn open(&self) -> Vec<Rc<Tab>> {
        let m = self.matcher();
        let mut tabs = app::get().claude.tabs.borrow().clone();
        tabs.sort_by_key(|t| (!m.contains(&t.folder), std::cmp::Reverse(t.id)));
        tabs
    }

    fn past(&self) -> Vec<SessionInfo> {
        let ws = app::get().claude.clone();
        let m = self.matcher();
        let open: Vec<String> = ws.tabs.borrow().iter().map(|t| t.session_id.borrow().clone()).collect();
        let projects = ws.projects.borrow();
        let mut found: Vec<SessionInfo> = prefs::read(|p| {
            projects
                .iter()
                .flat_map(|x| x.sessions.iter())
                .filter(|s| s.parent_id.is_none() && !open.contains(&s.id) && !p.is_archived(s) && m.contains(&s.cwd) && ws.has_folder(s))
                .map(|s| SessionInfo { title: p.title(s), ..s.clone() })
                .collect()
        });
        found.sort_by_key(|s| std::cmp::Reverse(s.modified));
        found.truncate(RECENT);
        found
    }

    fn load(self: &Rc<Self>) {
        self.render();
        if self.asked.replace(true) {
            return;
        }
        self.loading.set(true);
        self.render();
        let weak = Rc::downgrade(self);
        crate::rt::spawn_local(async move {
            app::get().claude.clone().reload_projects().await;
            if let Some(me) = weak.upgrade() {
                me.loading.set(false);
                me.render();
                me.tell();
            }
        });
    }

    fn render(self: &Rc<Self>) {
        if !self.is_existing() {
            return;
        }
        let (open, past) = (self.open(), self.past());
        let m = self.matcher();
        let chats: Vec<OpenChat> = open.iter().filter(|t| receives(t)).map(|t| OpenChat { id: t.id, matches: m.contains(&t.folder) }).collect();
        let ids: Vec<String> = past.iter().map(|s| s.id.clone()).collect();
        let waits = self.loading.get() && past.is_empty() && !chats.iter().any(|t| t.matches);
        let pick = if waits { self.pick.borrow().clone() } else { preselect(self.pick.borrow().clone(), &chats, &ids) };
        *self.pick.borrow_mut() = pick;
        clear(&self.list);
        let mut group: Option<gtk::CheckButton> = None;
        if !open.is_empty() {
            self.heading("Open");
        }
        for tab in &open {
            let state = if tab.chat.is_some() { state_name(tab.state()) } else { "Terminal" };
            self.row(&mut group, Pick::Open(tab.id), &titled(&tab.title.borrow()), &tab.folder, state, receives(tab));
        }
        if !past.is_empty() {
            self.heading(&format!("Recent in {}", self.repo));
        }
        for s in &past {
            self.row(&mut group, Pick::Past(s.id.clone()), &titled(&s.title), &s.cwd, &util::rel(Some(s.modified)), true);
        }
        if self.loading.get() {
            let line = hbox(6);
            pad(&line, 6);
            line.append(&spinner(12));
            line.append(&label_with("Loading sessions…", &["sy-muted", "sy-small"]));
            self.list.append(&line);
        } else if open.is_empty() && past.is_empty() {
            let none = wrap_label("No open agent sessions and no past sessions for this repository", &["sy-muted", "sy-small"]);
            pad(&none, 6);
            self.list.append(&none);
        }
        self.warn();
    }

    fn heading(&self, text: &str) {
        let l = label_with(text, &["sy-muted", "sy-small", "sy-bold"]);
        margins(&l, 4, 6, 2, 6);
        self.list.append(&l);
    }

    fn row(self: &Rc<Self>, group: &mut Option<gtk::CheckButton>, pick: Pick, title: &str, folder: &str, state: &str, usable: bool) {
        let line = hbox(8);
        let texts = vbox(0);
        texts.set_hexpand(true);
        texts.append(&ellipsized(title, &["sy-text"]));
        let place = label_with(&util::tilde(folder), &["sy-muted", "sy-small"]);
        place.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
        texts.append(&place);
        line.append(&texts);
        line.append(&label_with(state, &["sy-muted", "sy-small"]));
        let b = gtk::CheckButton::new();
        b.set_child(Some(&line));
        match group {
            Some(first) => b.set_group(Some(&*first)),
            None => *group = Some(b.clone()),
        }
        b.set_active(self.pick.borrow().as_ref() == Some(&pick));
        b.set_sensitive(usable);
        let outer = vbox(0);
        margins(&outer, 2, 6, 2, 6);
        outer.append(&b);
        if !usable {
            outer.set_tooltip_text(Some(if state == "Terminal" { TERMINAL_NOTE } else { UNAVAILABLE }));
        }
        let weak = Rc::downgrade(self);
        b.connect_toggled(move |b| {
            let Some(me) = weak.upgrade().filter(|_| b.is_active()) else { return };
            *me.pick.borrow_mut() = Some(pick.clone());
            me.warn();
            me.tell();
        });
        self.list.append(&outer);
    }

    fn warn(&self) {
        let folder = match self.pick.borrow().as_ref() {
            Some(Pick::Open(id)) => app::get().claude.tabs.borrow().iter().find(|t| t.id == *id).map(|t| t.folder.clone()),
            _ => None,
        };
        let other = folder.filter(|f| !self.matcher().contains(f));
        self.warning.set_visible(other.is_some());
        self.warning.set_text(&other.map(|f| format!("This session works in {}", util::tilde(&f))).unwrap_or_default());
    }

    async fn receiver(self: &Rc<Self>, wanted: impl Fn() -> bool) -> Result<Option<Rc<Tab>>, &'static str> {
        let ws = app::get().claude.clone();
        let pick = self.pick.borrow().clone();
        let id = match pick.ok_or(UNAVAILABLE)? {
            Pick::Open(id) => return ws.tabs.borrow().iter().find(|t| t.id == id).cloned().map(Some).ok_or(UNAVAILABLE),
            Pick::Past(id) => id,
        };
        if let Some(open) = ws.tab_for_session(&id) {
            return Ok(Some(open));
        }
        let session = ws.find_session(&id).ok_or(UNAVAILABLE)?;
        let mode = ws.mode_of_past(&session).await;
        if !wanted() {
            return Ok(None);
        }
        let Some(mode) = mode else {
            self.render();
            self.tell();
            return Err(GONE);
        };
        Ok(Some(ws.resume_in(&session, false, Some(TabKind::Chat), Some(mode))))
    }

    pub async fn send(self: &Rc<Self>, prompt: &str, wanted: impl Fn() -> bool) -> Result<Option<Rc<Tab>>, &'static str> {
        let ws = app::get().claude.clone();
        let Some(tab) = self.receiver(wanted).await? else { return Ok(None) };
        let chat = tab.chat.clone().filter(|_| receives(&tab)).ok_or(UNAVAILABLE)?;
        if !chat.running.get() {
            chat.wake();
        }
        chat.send(prompt, vec![]);
        let owner = accounts::by_config_dir(tab.config_dir.as_deref()).map(|p| p.id);
        if let Some(owner) = owner.filter(|o| ws.account_filter().is_some_and(|f| f != *o)) {
            ws.set_account_filter(Some(owner));
        }
        Ok(Some(tab))
    }
}
