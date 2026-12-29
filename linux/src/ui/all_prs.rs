use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};

use adw::prelude::*;
use chrono::Utc;
use gtk::{gdk, glib};

use super::menu::{context_menu, Menu};
use super::widgets::*;
use crate::all_prs::{self, same, AddResult, AllPrsModel, MemoryStore, PickRow, PrAuthor, SettingsStore};
use crate::api::models::{RepoRef, RepoSummary};
use crate::api::{GitHubApi, GITHUB_HOST};
use crate::signal::Signal;
use crate::{app, util};

type Shared = Rc<RefCell<AllPrsModel>>;

pub struct Fixture {
    pub repos: Vec<RepoSummary>,
    pub organizations: Vec<String>,
    pub authors: Vec<PrAuthor>,
    pub counts: Vec<(String, i64)>,
}

enum Source {
    Live(GitHubApi),
    Fixture(Rc<Fixture>),
}

thread_local! {
    static STORED: Shared = Rc::new(RefCell::new(AllPrsModel::new(Rc::new(SettingsStore))));
    static PREVIEW: RefCell<Option<(Shared, Rc<Fixture>)>> = const { RefCell::new(None) };
    static CHANGED: Signal<()> = const { Signal::new() };
    static LAST: RefCell<Weak<Page>> = const { RefCell::new(Weak::new()) };
}

fn model() -> Shared {
    PREVIEW.with(|p| p.borrow().as_ref().map(|(m, _)| m.clone())).unwrap_or_else(|| STORED.with(Rc::clone))
}

fn source() -> Option<Source> {
    match PREVIEW.with(|p| p.borrow().as_ref().map(|(_, f)| f.clone())) {
        Some(f) => Some(Source::Fixture(f)),
        None => app::api().map(Source::Live),
    }
}

fn changed() {
    CHANGED.with(|c| c.emit(&()));
}

fn apply(f: impl FnOnce(&mut AllPrsModel) -> bool) {
    let any = f(&mut model().borrow_mut());
    if any {
        changed();
    }
}

pub fn begin_preview(fixture: Fixture, projects: &[&str]) {
    let m = Rc::new(RefCell::new(AllPrsModel::new(Rc::new(MemoryStore::default()))));
    {
        let mut m = m.borrow_mut();
        m.use_account(&account());
        for p in projects {
            m.add(p);
        }
    }
    PREVIEW.with(|p| *p.borrow_mut() = Some((m, Rc::new(fixture))));
    changed();
    if let Some(page) = last().filter(|p| p.root.is_mapped()) {
        page.load(false);
    }
}

pub fn end_preview() {
    if let Some(page) = last() {
        page.hide_panels();
    }
    PREVIEW.with(|p| p.borrow_mut().take());
    changed();
}

pub fn last() -> Option<Rc<Page>> {
    LAST.with(|l| l.borrow().upgrade())
}

fn host() -> String {
    app::api().map(|a| a.host().to_string()).unwrap_or_else(|| GITHUB_HOST.to_string())
}

fn me() -> Option<PrAuthor> {
    let user = app::get().state.borrow().user.clone();
    let login = user.as_ref().map(|u| u.login.clone()).or_else(|| app::account().map(|a| a.login)).filter(|l| !l.is_empty())?;
    Some(PrAuthor::new(&login, user.and_then(|u| u.avatar_url)))
}

fn account() -> String {
    format!("{}@{}", me().map(|m| m.login).unwrap_or_default(), host())
}

fn face_url(owner: &str) -> String {
    format!("https://{}/{owner}.png?size=40", host())
}

fn face(login: &str, url: Option<&str>, size: i32) -> adw::Avatar {
    let url = url.map(str::to_string).or_else(|| (!login.ends_with("[bot]")).then(|| face_url(login)));
    decor(avatar(url.as_deref(), size, Some(login)))
}

async fn load_catalog(refresh: bool) {
    let Some(source) = source() else { return };
    let m = model();
    let Some(generation) = m.borrow_mut().begin_catalog(refresh) else { return };
    changed();
    match source {
        Source::Fixture(f) => {
            m.borrow_mut().finish_organizations(generation, f.organizations.clone());
            m.borrow_mut().finish_catalog(generation, Ok(f.repos.clone()));
        }
        Source::Live(api) => {
            let (orgs, target) = (api.clone(), m.clone());
            crate::rt::spawn_local(async move {
                if let Ok(found) = crate::rt::run(async move { orgs.organizations().await }).await {
                    let any = target.borrow_mut().finish_organizations(generation, found);
                    if any {
                        changed();
                    }
                }
            });
            let found = crate::rt::run(async move {
                all_prs::pages(move |after| {
                    let api = api.clone();
                    async move { api.repos(after).await.map(Some) }
                })
                .await
            })
            .await;
            let any = m.borrow_mut().finish_catalog(generation, found.map_err(|e| e.message));
            if !any {
                return;
            }
        }
    }
    changed();
}

async fn load_owner(login: String) {
    let Some(source) = source() else { return };
    let m = model();
    let Some(generation) = m.borrow_mut().begin_owner(&login) else { return };
    changed();
    let found = match source {
        Source::Fixture(f) => Ok(f.repos.iter().filter(|r| same(&all_prs::owner_of(&r.name_with_owner), &login)).cloned().collect()),
        Source::Live(api) => {
            let owner = login.clone();
            crate::rt::run(async move {
                all_prs::pages(move |after| {
                    let (api, owner) = (api.clone(), owner.clone());
                    async move { api.owner_repos(&owner, after).await }
                })
                .await
            })
            .await
            .map_err(|e| e.message)
        }
    };
    let any = m.borrow_mut().finish_owner(generation, &login, found);
    if any {
        changed();
    }
}

async fn load_authors() {
    let Some(source) = source() else { return };
    let m = model();
    let Some((generation, repo)) = m.borrow_mut().begin_authors() else { return };
    changed();
    let found = match source {
        Source::Fixture(f) => Some(f.authors.clone()),
        Source::Live(api) => crate::rt::run(async move { api.pull_request_authors(&repo).await }).await.ok(),
    };
    let any = m.borrow_mut().finish_authors(generation, found, me());
    if any {
        changed();
    }
}

async fn load_counts() {
    let Some(source) = source() else { return };
    let m = model();
    let Some((generation, repos)) = m.borrow_mut().begin_counts(Utc::now()) else { return };
    let found = match source {
        Source::Fixture(f) => f.counts.clone(),
        Source::Live(api) => match crate::rt::run(async move { api.open_pull_request_counts(&repos).await }).await {
            Ok(found) => found,
            Err(_) => return,
        },
    };
    let any = m.borrow_mut().finish_counts(generation, found);
    if any {
        changed();
    }
}

async fn add_by_name(repo: Option<RepoRef>) -> AddResult {
    let Some(repo) = repo else { return AddResult::BadName };
    let Some(source) = source() else { return AddResult::NotSignedIn };
    let m = model();
    let generation = m.borrow().account_generation();
    let found = match source {
        Source::Fixture(_) => Ok(None),
        Source::Live(api) => crate::rt::run(async move { api.repo_info(&repo).await }).await.map_err(|e| e.message),
    };
    let result = m.borrow_mut().finish_add(generation, found);
    if result == AddResult::Added {
        changed();
    }
    result
}

struct Chip {
    repo: String,
    button: gtk::ToggleButton,
    count: gtk::Label,
}

pub struct Page {
    root: adw::ToolbarView,
    title: adw::WindowTitle,
    projects: gtk::MenuButton,
    chips: gtk::Box,
    chip_list: RefCell<Vec<Chip>>,
    author_row: gtk::Box,
    author: gtk::MenuButton,
    every_author: gtk::Button,
    host: gtk::Box,
    picker: Rc<Picker>,
    authors: Rc<AuthorPanel>,
    shown: RefCell<String>,
    author_key: RefCell<String>,
    authors_for: RefCell<String>,
    offered: Cell<bool>,
    stale: Cell<bool>,
}

pub fn build() -> gtk::Widget {
    let page = Page::new();
    let root = page.root.clone();
    LAST.with(|l| *l.borrow_mut() = Rc::downgrade(&page));
    keep_alive(&root, page);
    root.upcast()
}

impl Page {
    fn new() -> Rc<Self> {
        let picker = Picker::new();
        let projects = gtk::MenuButton::new();
        projects.set_popover(Some(&picker.popover));
        projects.set_tooltip_text(Some("Choose which projects show up here"));

        let authors = AuthorPanel::new();
        let author = gtk::MenuButton::new();
        author.set_popover(Some(&authors.popover));
        author.set_always_show_arrow(true);
        author.set_tooltip_text(Some("Filter by author"));
        let every_author = icon_button("window-close-symbolic", "Show every author");
        every_author.add_css_class("flat");
        let author_row = hbox(4);
        margins(&author_row, 2, 10, 4, 10);
        author_row.append(&author);
        author_row.append(&every_author);

        let chips = hbox(0);
        chips.set_layout_manager(Some(super::jira::layout::Wrap::new(4, 4)));
        margins(&chips, 2, 10, 8, 10);

        let host = vbox(0);
        host.set_vexpand(true);
        let content = vbox(0);
        content.append(&chips);
        content.append(&author_row);
        content.append(&host);
        let (root, header, title) = toolbar_page("All pull requests", "", &content);
        header.set_show_end_title_buttons(false);
        header.pack_end(&projects);

        let me = Rc::new(Page {
            root,
            title,
            projects,
            chips,
            chip_list: RefCell::new(vec![]),
            author_row,
            author,
            every_author,
            host,
            picker,
            authors,
            shown: RefCell::new(String::new()),
            author_key: RefCell::new(String::new()),
            authors_for: RefCell::new(String::new()),
            offered: Cell::new(false),
            stale: Cell::new(false),
        });
        me.connect();
        me.render();
        me
    }

    fn connect(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.every_author.connect_clicked(move |_| {
            apply(|m| m.set_author(None));
            if let Some(me) = weak.upgrade() {
                me.author.grab_focus();
            }
        });
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let weak = Rc::downgrade(self);
        keys.connect_key_pressed(move |_, key, _, _| {
            let step = match key {
                gdk::Key::Left => -1,
                gdk::Key::Right => 1,
                _ => return glib::Propagation::Proceed,
            };
            if weak.upgrade().is_some_and(|me| me.move_focus(step)) {
                glib::Propagation::Stop
            } else {
                glib::Propagation::Proceed
            }
        });
        self.chips.add_controller(keys);
        let weak = Rc::downgrade(self);
        CHANGED.with(|c| {
            c.connect(move |_| match weak.upgrade() {
                Some(me) => {
                    me.render();
                    me.picker.changed();
                    me.authors.changed();
                    true
                }
                None => false,
            })
        });
        let weak = Rc::downgrade(self);
        self.root.connect_map(move |_| {
            let Some(me) = weak.upgrade() else { return };
            me.offered.set(false);
            me.load(me.stale.replace(false));
        });
        let weak = Rc::downgrade(self);
        app::on_refresh(move |_| {
            let Some(me) = weak.upgrade() else { return false };
            if me.root.is_mapped() {
                me.load(true);
            } else {
                me.stale.set(true);
            }
            true
        });
        let weak = Rc::downgrade(self);
        app::on_live_visible(&self.root, move |_| {
            let Some(me) = weak.upgrade() else { return false };
            let switched = model().borrow_mut().use_account(&account());
            if switched {
                changed();
                me.load(false);
            } else {
                crate::rt::spawn_local(load_counts());
            }
            true
        });
    }

    fn load(self: &Rc<Self>, refresh: bool) {
        apply(|m| m.use_account(&account()));
        if refresh {
            self.authors_for.borrow_mut().clear();
            self.load_authors();
        }
        crate::rt::spawn_local(load_counts());
        let me = Rc::downgrade(self);
        crate::rt::spawn_local(async move {
            load_catalog(refresh).await;
            let Some(me) = me.upgrade() else { return };
            let empty = {
                let m = model();
                let m = m.borrow();
                m.projects().is_empty() && !m.loading_repos
            };
            if empty && me.root.is_mapped() && !me.offered.replace(true) {
                me.show_projects();
            }
        });
    }

    fn load_authors(&self) {
        let key = {
            let m = model();
            let m = m.borrow();
            let Some(repo) = m.repo.clone() else { return };
            format!("{} {repo} {}", m.account, Rc::as_ptr(&model()) as usize)
        };
        if source().is_none() || *self.authors_for.borrow() == key {
            return;
        }
        *self.authors_for.borrow_mut() = key;
        crate::rt::spawn_local(load_authors());
    }

    pub fn show_projects(&self) {
        if self.projects.is_mapped() {
            self.projects.popup();
        }
    }

    pub fn show_authors(&self) {
        if self.author.is_mapped() {
            self.author.popup();
        }
    }

    pub fn hide_panels(&self) {
        self.projects.popdown();
        self.author.popdown();
    }

    pub fn picker_shown(&self) -> bool {
        self.picker.popover.is_mapped()
    }

    pub fn authors_shown(&self) -> bool {
        self.authors.popover.is_mapped()
    }

    fn move_focus(&self, step: isize) -> bool {
        let chips = self.chip_list.borrow();
        let Some(at) = chips.iter().position(|c| c.button.has_focus()) else { return false };
        at.checked_add_signed(step).and_then(|to| chips.get(to)).is_some_and(|c| c.button.grab_focus())
    }

    fn render(self: &Rc<Self>) {
        let m = model();
        let m = m.borrow();
        let count = m.projects().len();
        self.title.set_subtitle(&match count {
            0 => "No projects chosen".to_string(),
            1 => "1 project".to_string(),
            n => format!("{n} projects"),
        });
        let label = if count == 0 { "Choose projects" } else { "Projects" };
        self.projects.set_label(label);
        self.render_chips(&m);
        self.render_author(&m);
        self.render_list(&m);
        drop(m);
        if self.root.is_mapped() {
            self.load_authors();
        }
    }

    fn render_chips(self: &Rc<Self>, m: &AllPrsModel) {
        self.chips.set_visible(!m.projects().is_empty());
        if self.chip_list.borrow().iter().map(|c| &c.repo).ne(m.projects().iter()) {
            let focused = self.chip_list.borrow().iter().find(|c| c.button.has_focus()).map(|c| c.repo.clone());
            clear(&self.chips);
            let mut list: Vec<Chip> = vec![];
            for repo in m.projects() {
                let chip = self.chip(repo, m.projects());
                chip.button.set_group(list.first().map(|c| &c.button));
                self.chips.append(&chip.button);
                list.push(chip);
            }
            if let Some(repo) = focused {
                if let Some(c) = list.iter().find(|c| c.repo == repo).or(list.first()) {
                    c.button.grab_focus();
                }
            }
            *self.chip_list.borrow_mut() = list;
        }
        for c in self.chip_list.borrow().iter() {
            c.button.set_active(m.repo.as_deref() == Some(c.repo.as_str()));
            let open = m.open(&c.repo);
            c.count.set_visible(open.is_some_and(|n| n > 0));
            c.count.set_label(&open.unwrap_or(0).to_string());
            let tip = open.map(|n| format!("{} · {n} open", c.repo)).unwrap_or_else(|| c.repo.clone());
            c.button.set_tooltip_text(Some(&tip));
            set_label(&c.button, &tip);
        }
    }

    fn chip(&self, repo: &str, chosen: &[String]) -> Chip {
        let owner = all_prs::owner_of(repo);
        let content = hbox(6);
        content.append(&decor(avatar(Some(&face_url(&owner)), 18, Some(&owner))));
        content.append(&ellipsized(&all_prs::chip_name(repo, chosen), &[]));
        let count = label_with("", &["sy-small", "sy-muted"]);
        content.append(&count);
        let button = gtk::ToggleButton::new();
        button.add_css_class("flat");
        button.set_child(Some(&content));
        let name = repo.to_string();
        button.connect_clicked(move |_| apply(|m| m.select(&name)));
        let name = repo.to_string();
        context_menu(&button, move || {
            let menu = Menu::ctx();
            let page = format!("https://{}/{name}/pulls", host());
            menu.item("Open on GitHub", move || util::open_url(&page));
            let repo = name.clone();
            menu.item("Remove from All PRs", move || {
                let repo = repo.clone();
                glib::idle_add_local_full(glib::Priority::LOW, move || {
                    apply(|m| m.remove(&repo));
                    glib::ControlFlow::Break
                });
            });
            menu
        });
        Chip { repo: repo.to_string(), button, count }
    }

    fn render_author(&self, m: &AllPrsModel) {
        self.author_row.set_visible(m.repo.is_some());
        let login = m.author();
        self.every_author.set_visible(login.is_some());
        let url = login.and_then(|l| m.authors.iter().find(|a| same(&a.login, l))).and_then(|a| a.avatar.clone());
        let key = format!("{login:?} {url:?}");
        if *self.author_key.borrow() == key {
            return;
        }
        *self.author_key.borrow_mut() = key;
        let content = hbox(6);
        match login {
            Some(login) => content.append(&face(login, url.as_deref(), 16)),
            None => content.append(&icon("sy-person-symbolic", 14)),
        }
        let text = login.unwrap_or("Author: anyone");
        content.append(&ellipsized(text, &[]));
        self.author.set_child(Some(&content));
        set_label(&self.author, &login.map(|l| format!("Author: {l}")).unwrap_or_else(|| text.to_string()));
    }

    fn render_list(self: &Rc<Self>, m: &AllPrsModel) {
        let loading = m.loading_repos && !m.repos_loaded;
        let key = match &m.repo {
            Some(_) => format!("{} {}", m.account, m.query()),
            None if loading => "loading".to_string(),
            None => format!("empty {:?}", m.repos_error),
        };
        if *self.shown.borrow() == key {
            return;
        }
        *self.shown.borrow_mut() = key;
        if let Some(repo) = &m.repo {
            let list = super::lists::SearchList::build_embedded(&format!("All PRs · {}", all_prs::short_name(repo)), "pr", m.query());
            list.set_vexpand(true);
            set_status(&self.host, &list);
        } else if loading {
            set_status(&self.host, &super::widgets::loading());
        } else {
            let text = m.repos_error.clone().unwrap_or_else(|| "Pick which repositories show up here, then switch between them to see every pull request.".into());
            let weak = Rc::downgrade(self);
            let choose: Box<dyn Fn()> = Box::new(move || {
                if let Some(me) = weak.upgrade() {
                    me.show_projects();
                }
            });
            set_status(&self.host, &empty_note_action("Choose your projects", Some(&text), Some(("Choose projects…", choose))));
        }
    }
}

fn list_area(list: &gtk::ListBox, overlay: &gtk::Box) -> gtk::Overlay {
    list.set_selection_mode(gtk::SelectionMode::None);
    list.add_css_class("sy-list");
    let scroll = scrolled(list);
    scroll.set_size_request(-1, 300);
    overlay.set_halign(gtk::Align::Center);
    overlay.set_valign(gtk::Align::Center);
    overlay.set_can_target(false);
    let area = gtk::Overlay::new();
    area.set_child(Some(&scroll));
    area.add_overlay(overlay);
    area
}

fn fill_overlay(overlay: &gtk::Box, busy: bool, empty: bool) {
    clear(overlay);
    if busy {
        let s = spinner(20);
        s.set_spinning(true);
        overlay.append(&s);
    } else if empty {
        overlay.append(&label_with("Nothing matches", &["sy-muted", "sy-small"]));
    }
}

struct Picker {
    popover: gtk::Popover,
    owners: gtk::DropDown,
    names: RefCell<Vec<String>>,
    owner: RefCell<Option<String>>,
    title: gtk::Label,
    field: gtk::SearchEntry,
    notes: gtk::Box,
    list: gtk::ListBox,
    overlay: gtk::Box,
    rows: RefCell<Vec<PickRow>>,
    seen: RefCell<Vec<String>>,
    shown: RefCell<String>,
    add_error: RefCell<Option<String>>,
    adding: Cell<bool>,
    syncing: Cell<bool>,
}

impl Picker {
    fn new() -> Rc<Self> {
        let popover = gtk::Popover::new();
        let body = vbox(8);
        pad(&body, 8);
        body.set_size_request(336, -1);
        let owners = gtk::DropDown::from_strings(&["All owners"]);
        owners.set_hexpand(true);
        set_label(&owners, "Owner");
        let owner_row = hbox(8);
        owner_row.append(&label_with("Owner", &["sy-muted", "sy-small"]));
        owner_row.append(&owners);
        let title = ellipsized("Projects", &["sy-bold"]);
        let field = gtk::SearchEntry::new();
        field.set_placeholder_text(Some("Filter, or owner/repo to add any"));
        let notes = vbox(6);
        let list = gtk::ListBox::new();
        set_label(&list, "Projects");
        let overlay = vbox(0);
        body.append(&owner_row);
        body.append(&title);
        body.append(&field);
        body.append(&notes);
        body.append(&list_area(&list, &overlay));
        popover.set_child(Some(&body));
        let me = Rc::new(Picker {
            popover,
            owners,
            names: RefCell::new(vec![]),
            owner: RefCell::new(None),
            title,
            field,
            notes,
            list,
            overlay,
            rows: RefCell::new(vec![]),
            seen: RefCell::new(vec![]),
            shown: RefCell::new(String::new()),
            add_error: RefCell::new(None),
            adding: Cell::new(false),
            syncing: Cell::new(false),
        });
        me.connect();
        me
    }

    fn connect(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.popover.connect_map(move |_| {
            let Some(me) = weak.upgrade() else { return };
            me.seen.borrow_mut().clear();
            me.add_error.borrow_mut().take();
            *me.owner.borrow_mut() = None;
            me.names.borrow_mut().clear();
            me.field.set_text("");
            me.render();
            me.field.grab_focus();
            crate::rt::spawn_local(load_catalog(false));
        });
        let weak = Rc::downgrade(self);
        self.owners.connect_selected_notify(move |d| {
            let Some(me) = weak.upgrade() else { return };
            if me.syncing.get() {
                return;
            }
            let picked = (d.selected() as usize).checked_sub(1).and_then(|i| me.names.borrow().get(i).cloned());
            *me.owner.borrow_mut() = picked.clone();
            if let Some(login) = picked {
                crate::rt::spawn_local(load_owner(login));
            }
            me.render();
        });
        let weak = Rc::downgrade(self);
        self.field.connect_changed(move |_| {
            if let Some(me) = weak.upgrade() {
                me.add_error.borrow_mut().take();
                me.changed();
            }
        });
        let weak = Rc::downgrade(self);
        self.field.connect_stop_search(move |_| {
            if let Some(me) = weak.upgrade() {
                me.popover.popdown();
            }
        });
        let weak = Rc::downgrade(self);
        self.field.connect_activate(move |f| {
            let Some(me) = weak.upgrade() else { return };
            if !f.text().trim().is_empty() && (me.candidate().is_some() || me.visible_rows().is_empty()) {
                me.add();
            }
        });
        let weak = Rc::downgrade(self);
        self.list.connect_row_activated(move |_, row| {
            let Some(me) = weak.upgrade() else { return };
            let name = usize::try_from(row.index()).ok().and_then(|i| me.rows.borrow().get(i).map(|r| r.name.clone()));
            if let Some(name) = name {
                apply(|m| m.toggle(&name));
            }
        });
    }

    fn typed(&self) -> Option<RepoRef> {
        all_prs::parse_repo(&self.field.text(), &host())
    }

    fn candidate(&self) -> Option<String> {
        let repo = self.typed()?.full();
        (!self.all_rows().iter().any(|r| same(&r.name, &repo))).then_some(repo)
    }

    fn all_rows(&self) -> Vec<PickRow> {
        let m = model();
        let m = m.borrow();
        let owner = self.owner.borrow().clone();
        let rows = m.rows(owner.as_deref());
        if owner.is_some() {
            return rows;
        }
        let mut seen = self.seen.borrow_mut();
        for p in m.projects() {
            if !seen.contains(p) {
                seen.push(p.clone());
            }
        }
        let gone = seen.iter().filter(|p| !rows.iter().any(|r| same(&r.name, p)));
        gone.map(|p| PickRow { name: p.clone(), open: m.open(p) }).chain(rows.iter().cloned()).collect()
    }

    fn visible_rows(&self) -> Vec<PickRow> {
        let text = self.field.text().trim().to_lowercase();
        let typed = self.typed().map(|r| r.full());
        let mut rows = self.all_rows();
        if !text.is_empty() {
            rows.retain(|r| r.name.to_lowercase().contains(&text) || typed.as_ref().is_some_and(|t| same(t, &r.name)));
        }
        rows
    }

    fn changed(self: &Rc<Self>) {
        if self.popover.is_mapped() {
            self.render();
        }
    }

    fn render(self: &Rc<Self>) {
        self.render_owners();
        let owner = self.owner.borrow().clone();
        self.title.set_label(&owner.as_ref().map(|o| format!("Projects · {o}")).unwrap_or_else(|| "Projects".into()));
        let rows = self.visible_rows();
        let m = model();
        let m = m.borrow();
        let key = rows.iter().map(|r| format!("{} {:?} {}\n", r.name, r.open, m.is_chosen(&r.name))).collect::<String>();
        if *self.shown.borrow() != key || self.list.first_child().is_none() {
            *self.shown.borrow_mut() = key;
            rebuild_rows(&self.list, || {
                for r in &rows {
                    self.list.append(&repo_row(r, m.is_chosen(&r.name)));
                }
            });
        }
        let empty = rows.is_empty();
        *self.rows.borrow_mut() = rows;
        self.render_notes(&m, owner.as_deref(), empty);
    }

    fn render_owners(&self) {
        let m = model();
        let m = m.borrow();
        let login = me().map(|a| a.login);
        let mut names = all_prs::owners(login.as_deref(), &m.organizations, &m.repos);
        let owner = self.owner.borrow().clone();
        if let Some(o) = &owner {
            if !names.iter().any(|n| same(n, o)) {
                names.push(o.clone());
            }
        }
        if *self.names.borrow() == names {
            return;
        }
        self.syncing.set(true);
        let mut titles = vec!["All owners"];
        titles.extend(names.iter().map(String::as_str));
        self.owners.set_model(Some(&gtk::StringList::new(&titles)));
        let at = owner.and_then(|o| names.iter().position(|n| same(n, &o))).map_or(0, |i| i + 1);
        self.owners.set_selected(at as u32);
        *self.names.borrow_mut() = names;
        self.syncing.set(false);
    }

    fn render_notes(self: &Rc<Self>, m: &AllPrsModel, owner: Option<&str>, empty: bool) {
        clear(&self.notes);
        let loading = match owner {
            Some(o) => m.is_loading_owner(o),
            None => m.loading_repos && m.repos.is_empty(),
        };
        let problem = match owner {
            Some(o) => owner_problem(m, o),
            None => m.repos_error.clone(),
        };
        if let Some(p) = &problem {
            let row = hbox(8);
            row.append(&colored_icon("dialog-warning-symbolic", 14, "amber"));
            let l = wrap_label(p, &["sy-muted", "sy-small"]);
            l.set_hexpand(true);
            row.append(&l);
            self.notes.append(&row);
        }
        let candidate = self.candidate();
        if let Some(repo) = &candidate {
            self.notes.append(&self.add_button(repo));
        }
        if let Some(e) = self.add_error.borrow().as_ref() {
            let l = wrap_label(e, &["error", "sy-small"]);
            l.set_accessible_role(gtk::AccessibleRole::Alert);
            self.notes.append(&l);
        }
        self.notes.set_visible(self.notes.first_child().is_some());
        fill_overlay(&self.overlay, empty && loading, empty && problem.is_none() && candidate.is_none());
    }

    fn add_button(self: &Rc<Self>, repo: &str) -> gtk::Button {
        let row = hbox(10);
        if self.adding.get() {
            let s = spinner(14);
            s.set_spinning(true);
            row.append(&s);
        } else {
            row.append(&icon("list-add-symbolic", 14));
        }
        let words = vbox(1);
        words.append(&ellipsized(&format!("Add {repo}"), &["sy-bold"]));
        words.append(&wrap_label("Any repository you can see, from any organization", &["sy-muted", "sy-small"]));
        words.set_hexpand(true);
        row.append(&words);
        let b = gtk::Button::new();
        b.set_child(Some(&row));
        b.set_sensitive(!self.adding.get());
        set_label(&b, &format!("Add {repo}"));
        let weak = Rc::downgrade(self);
        b.connect_clicked(move |_| {
            if let Some(me) = weak.upgrade() {
                me.add();
            }
        });
        b
    }

    fn add(self: &Rc<Self>) {
        if self.adding.replace(true) {
            return;
        }
        let repo = self.typed();
        self.add_error.borrow_mut().take();
        let me = self.clone();
        crate::rt::spawn_local(async move {
            me.changed();
            let name = repo.as_ref().map(|r| r.full()).unwrap_or_default();
            let result = add_by_name(repo).await;
            me.adding.set(false);
            let error = match result {
                AddResult::Added => {
                    me.field.set_text("");
                    None
                }
                AddResult::Dropped => None,
                AddResult::BadName => Some("Type it as owner/repo".to_string()),
                AddResult::NotSignedIn => Some("Not signed in".to_string()),
                AddResult::NotFound => Some(format!("{name} not found, or this account has no access")),
                AddResult::Failed(e) => Some(format!("{name}: {e}")),
            };
            *me.add_error.borrow_mut() = error;
            me.changed();
        });
    }
}

fn owner_problem(m: &AllPrsModel, login: &str) -> Option<String> {
    if let Some(e) = m.owner_error(login) {
        return Some(format!("{login}: {}. The organization may need to grant PullYard access in GitHub (Settings → Applications).", e.trim_end_matches('.')));
    }
    m.is_owner_empty(login).then(|| format!("No repositories visible. If {login} restricts third-party apps, grant PullYard access in GitHub (Settings → Applications)."))
}

fn repo_row(r: &PickRow, chosen: bool) -> gtk::ListBoxRow {
    let owner = all_prs::owner_of(&r.name);
    let b = hbox(10);
    margins(&b, 5, 8, 5, 8);
    b.append(&decor(avatar(Some(&face_url(&owner)), 22, Some(&owner))));
    let words = vbox(1);
    words.set_hexpand(true);
    words.append(&ellipsized(&all_prs::short_name(&r.name), &[]));
    words.append(&tooltip(ellipsized(&r.name, &["sy-muted", "sy-small"]), &r.name));
    b.append(&words);
    let open = r.open.filter(|n| *n > 0);
    if let Some(n) = open {
        b.append(&label_with(&n.to_string(), &["sy-muted", "sy-small"]));
    }
    let mark = icon("sy-check-symbolic", 14);
    mark.set_opacity(if chosen { 1.0 } else { 0.0 });
    b.append(&mark);
    let row = gtk::ListBoxRow::new();
    row.set_child(Some(&b));
    let name = open.map(|n| format!("{} · {n} open", r.name)).unwrap_or_else(|| r.name.clone());
    set_label(&row, &if chosen { format!("{name}, Selected") } else { name });
    row
}

struct AuthorPick {
    login: Option<String>,
    avatar: Option<String>,
    is_me: bool,
    selected: bool,
}

struct AuthorPanel {
    popover: gtk::Popover,
    field: gtk::SearchEntry,
    list: gtk::ListBox,
    overlay: gtk::Box,
    picks: RefCell<Vec<AuthorPick>>,
    shown: RefCell<String>,
}

impl AuthorPanel {
    fn new() -> Rc<Self> {
        let popover = gtk::Popover::new();
        let body = vbox(8);
        pad(&body, 8);
        body.set_size_request(276, -1);
        body.append(&label_with("FILTER BY AUTHOR", &["sy-muted", "sy-small", "sy-bold"]));
        let field = gtk::SearchEntry::new();
        field.set_placeholder_text(Some("Filter authors"));
        body.append(&field);
        let list = gtk::ListBox::new();
        set_label(&list, "FILTER BY AUTHOR");
        let overlay = vbox(0);
        body.append(&list_area(&list, &overlay));
        popover.set_child(Some(&body));
        let me = Rc::new(AuthorPanel { popover, field, list, overlay, picks: RefCell::new(vec![]), shown: RefCell::new(String::new()) });
        let weak = Rc::downgrade(&me);
        me.popover.connect_map(move |_| {
            if let Some(me) = weak.upgrade() {
                me.field.set_text("");
                me.render();
                me.field.grab_focus();
            }
        });
        let weak = Rc::downgrade(&me);
        me.field.connect_changed(move |_| {
            if let Some(me) = weak.upgrade() {
                me.changed();
            }
        });
        let weak = Rc::downgrade(&me);
        me.field.connect_stop_search(move |_| {
            if let Some(me) = weak.upgrade() {
                me.popover.popdown();
            }
        });
        let weak = Rc::downgrade(&me);
        me.field.connect_activate(move |f| {
            if let Some(me) = weak.upgrade().filter(|_| !f.text().trim().is_empty()) {
                me.pick(0);
            }
        });
        let weak = Rc::downgrade(&me);
        me.list.connect_row_activated(move |_, row| {
            if let (Some(me), Ok(at)) = (weak.upgrade(), usize::try_from(row.index())) {
                me.pick(at);
            }
        });
        me
    }

    fn pick(&self, at: usize) {
        let Some(login) = self.picks.borrow().get(at).map(|p| p.login.clone()) else { return };
        self.popover.popdown();
        apply(|m| m.set_author(login.as_deref()));
    }

    fn changed(&self) {
        if self.popover.is_mapped() {
            self.render();
        }
    }

    fn find(&self, m: &AllPrsModel) -> Vec<AuthorPick> {
        let text = self.field.text().trim().to_string();
        let current = m.author();
        let mut known = m.authors.clone();
        if let Some(c) = current.filter(|c| !known.iter().any(|a| same(&a.login, c))) {
            known.push(PrAuthor::new(c, None));
        }
        let mut picks = vec![];
        if text.is_empty() {
            picks.push(AuthorPick { login: None, avatar: None, is_me: false, selected: current.is_none() });
        }
        let typed = all_prs::is_author(&text) && !known.iter().any(|a| same(&a.login, &text));
        let wanted = text.to_lowercase();
        picks.extend(known.into_iter().filter(|a| a.login.to_lowercase().contains(&wanted)).map(|a| AuthorPick {
            selected: current.is_some_and(|c| same(c, &a.login)),
            login: Some(a.login),
            avatar: a.avatar,
            is_me: a.is_me,
        }));
        if typed {
            picks.push(AuthorPick { login: Some(text), avatar: None, is_me: false, selected: false });
        }
        picks
    }

    fn render(&self) {
        let m = model();
        let m = m.borrow();
        let picks = self.find(&m);
        let key = picks.iter().map(|p| format!("{:?} {} {}\n", p.login, p.is_me, p.selected)).collect::<String>();
        if *self.shown.borrow() != key || self.list.first_child().is_none() {
            *self.shown.borrow_mut() = key;
            rebuild_rows(&self.list, || picks.iter().for_each(|p| self.list.append(&author_row(p))));
        }
        fill_overlay(&self.overlay, m.loading_authors && m.authors.is_empty(), picks.is_empty());
        *self.picks.borrow_mut() = picks;
    }
}

fn author_row(p: &AuthorPick) -> gtk::ListBoxRow {
    let b = hbox(10);
    margins(&b, 6, 8, 6, 8);
    match &p.login {
        Some(login) => b.append(&face(login, p.avatar.as_deref(), 20)),
        None => {
            let i = icon("sy-person-symbolic", 14);
            i.set_size_request(20, 20);
            b.append(&i);
        }
    }
    let name = p.login.as_deref().unwrap_or("Anyone");
    b.append(&ellipsized(name, if p.selected { &["sy-bold"] } else { &[] }));
    if p.is_me {
        b.append(&decor(status_chip("you", "accent", None)));
    }
    b.append(&spacer());
    let mark = icon("sy-check-symbolic", 14);
    mark.set_opacity(if p.selected { 1.0 } else { 0.0 });
    b.append(&mark);
    let row = gtk::ListBoxRow::new();
    row.set_child(Some(&b));
    let mut spoken = name.to_string();
    if p.is_me {
        spoken.push_str(", you");
    }
    if p.selected {
        spoken.push_str(", Selected");
    }
    set_label(&row, &spoken);
    row
}
