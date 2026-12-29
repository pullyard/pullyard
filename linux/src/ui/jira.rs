use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::time::Duration;

use adw::prelude::*;
use gtk::glib;

use super::menu::{context_menu, Menu};
use super::pr::model::{Change, PrModel};
use super::widgets::*;
use crate::jira::{self, Changes, JiraIssue, JiraIssueLink, JiraTransition, StatusChange, TextPart};
use crate::{rt, util};

mod backlog;
pub mod board;
mod card;
mod column;
mod describe;
mod detail;
mod fields;
mod implement;
pub mod layout;
mod people;
mod pick;
mod required;
mod rows;
mod states;

pub(crate) use detail::{edit_description, open_implement};
pub use detail::is_open;

const DESCRIPTION_LINES: i32 = 6;
const DESCRIPTION_LIMIT: usize = 20_000;
const MENU_LINE: usize = 44;
const FOCUS_PREFIX: &str = "jira:";

thread_local! {
    static LAST: RefCell<std::rc::Weak<JiraTab>> = const { RefCell::new(std::rc::Weak::new()) };
    static TABS: RefCell<Vec<std::rc::Weak<JiraTab>>> = const { RefCell::new(Vec::new()) };
    static STATUS_BUTTONS: RefCell<Vec<std::rc::Weak<StatusButton>>> = const { RefCell::new(Vec::new()) };
    static FOLLOW_UPS: RefCell<Vec<std::rc::Weak<MergeFollowUp>>> = const { RefCell::new(Vec::new()) };
    static LISTENING: Cell<bool> = const { Cell::new(false) };
}

pub fn close_open() {
    required::close_forms();
    detail::close_open();
}

fn listen() {
    if LISTENING.with(|l| l.replace(true)) {
        return;
    }
    jira::on_publish(|change| {
        for tab in TABS.with(living) {
            tab.adopt(change);
        }
        detail::status_changed(change);
        for banner in FOLLOW_UPS.with(living) {
            banner.status_changed(change);
        }
        true
    });
    jira::on_lock_change(|address| {
        show_moving(address);
        detail::lock_changed(address);
        true
    });
}

fn enlist<T>(list: &RefCell<Vec<std::rc::Weak<T>>>, item: &Rc<T>) {
    let mut list = list.borrow_mut();
    list.retain(|w| w.strong_count() > 0);
    list.push(Rc::downgrade(item));
}

fn living<T>(list: &RefCell<Vec<std::rc::Weak<T>>>) -> Vec<Rc<T>> {
    list.borrow().iter().filter_map(std::rc::Weak::upgrade).collect()
}

pub fn last() -> Option<Rc<JiraTab>> {
    LAST.with(|l| l.borrow().upgrade())
}

fn panel() -> gtk::Box {
    let c = vbox(10);
    c.add_css_class("jira-panel");
    c.set_hexpand(true);
    c
}

pub fn status_color(category: &str) -> &'static str {
    match category {
        "done" => "green",
        "indeterminate" => "sky",
        _ => "muted",
    }
}

fn type_icon(kind: Option<&str>) -> (&'static str, &'static str) {
    let t = kind.unwrap_or("").to_lowercase();
    if t.contains("bug") {
        ("sy-attention-symbolic", "red")
    } else if t.contains("epic") {
        ("sy-bolt-symbolic", "violet")
    } else if t.contains("story") {
        ("sy-tag-symbolic", "green")
    } else if t.contains("sub") {
        ("sy-checklist-symbolic", "sky")
    } else {
        ("sy-check-circle-symbolic", "sky")
    }
}

fn priority_color(priority: &str) -> &'static str {
    match priority.to_lowercase().as_str() {
        "highest" | "blocker" | "critical" => "red",
        "high" | "major" => "coral",
        "medium" => "amber",
        _ => "muted",
    }
}

fn clamp_lines(l: &gtk::Label, clamped: bool) {
    l.set_lines(if clamped { DESCRIPTION_LINES } else { -1 });
    l.set_ellipsize(if clamped { gtk::pango::EllipsizeMode::End } else { gtk::pango::EllipsizeMode::None });
}

struct Pill {
    widget: gtk::Box,
    dot: gtk::Box,
    busy: Loader,
}

fn status_pill(status: &str, category: &str, chevron: bool) -> Pill {
    let widget = hbox(5);
    widget.add_css_class("jira-status");
    widget.add_css_class(status_color(category));
    widget.set_valign(gtk::Align::Center);
    let dot = fixed_box(&["jira-dot"], 6, 6);
    let busy = spinner(10);
    busy.set_visible(false);
    widget.append(&dot);
    widget.append(&busy);
    widget.append(&ellipsized(&status.to_uppercase(), &[]));
    if chevron {
        widget.append(&icon("pan-down-symbolic", 10));
    }
    Pill { widget, dot, busy }
}

fn meta_chip<W: IsA<gtk::Widget>>(leading: &W, text: &str, tip: &str) -> gtk::Box {
    let b = hbox(5);
    b.add_css_class("jira-chip");
    b.add_css_class("sy-muted");
    b.add_css_class("sy-small");
    b.set_tooltip_text(Some(tip));
    leading.as_ref().set_valign(gtk::Align::Center);
    b.append(leading);
    let l = ellipsized(text, &[]);
    l.set_max_width_chars(32);
    b.append(&l);
    b
}

fn icon_text_button(icon_name: &str, text: &str) -> gtk::Button {
    let b = gtk::Button::new();
    b.set_child(Some(&icon_label_content(icon_name, text)));
    b
}

fn loading_panel(key: &str) -> gtk::Box {
    let p = panel();
    let row = hbox(10);
    row.append(&spinner(12));
    row.append(&label_with(key, &["sy-mono", "sy-muted"]));
    p.append(&row);
    p
}

fn link_field() -> (gtk::Box, gtk::Entry, gtk::Button) {
    let row = hbox(8);
    row.add_css_class("jira-link-panel");
    let glyph = colored_icon("insert-link-symbolic", 14, "muted");
    glyph.set_valign(gtk::Align::Center);
    row.append(&glyph);
    let entry = gtk::Entry::new();
    entry.set_placeholder_text(Some("Work item key, like ABC-123"));
    entry.set_width_chars(22);
    entry.set_max_width_chars(22);
    entry.set_valign(gtk::Align::Center);
    row.append(&entry);
    let go = suggested("Link");
    go.set_sensitive(false);
    go.set_valign(gtk::Align::Center);
    let g = go.clone();
    entry.connect_changed(move |e| g.set_sensitive(jira::parse_key(&e.text()).is_some()));
    row.append(&go);
    let note = ellipsized("Saved for this pull request on this computer.", &["sy-dim", "sy-small"]);
    note.set_hexpand(true);
    note.set_valign(gtk::Align::Center);
    row.append(&note);
    (row, entry, go)
}

fn busy_button(label: &str) -> (gtk::Button, gtk::Stack) {
    let b = suggested(label);
    let stack = gtk::Stack::new();
    stack.add_named(&gtk::Label::new(Some(label)), Some("label"));
    stack.add_named(&spinner(12), Some("busy"));
    b.set_child(Some(&stack));
    (b, stack)
}

#[derive(Clone, PartialEq)]
enum FormMode {
    List,
    Adding,
    Editing(String),
}

thread_local! {
    static REFRESHING: RefCell<HashSet<String>> = RefCell::new(HashSet::new());
}

pub fn connect_form() -> gtk::Box {
    let root = vbox(12);
    let mode = Rc::new(RefCell::new(FormMode::List));
    let holder: Rc<RefCell<Option<Rc<dyn Fn()>>>> = Rc::new(RefCell::new(None));
    let weak = root.downgrade();
    let (m, h) = (mode.clone(), holder.clone());
    let fill: Rc<dyn Fn()> = Rc::new(move || {
        let Some(root) = weak.upgrade() else { return };
        let Some(refill) = h.borrow().clone() else { return };
        clear(&root);
        build_form(&root, &m, refill);
    });
    *holder.borrow_mut() = Some(fill.clone());
    fill();
    let weak = root.downgrade();
    let f = fill.clone();
    jira::on_change(move |_| {
        if weak.upgrade().is_none() {
            return false;
        }
        f();
        true
    });
    root
}

fn build_form(root: &gtk::Box, mode: &Rc<RefCell<FormMode>>, refill: Rc<dyn Fn()>) {
    let list = jira::connections();
    let current = mode.borrow().clone();
    let set_mode = {
        let (mode, refill) = (mode.clone(), refill.clone());
        Rc::new(move |m: FormMode| {
            *mode.borrow_mut() = m;
            refill();
        })
    };
    if list.is_empty() && current != FormMode::Adding {
        root.append(&connection_editor(None, Rc::new(|| {})));
        return;
    }
    for c in &list {
        if current == FormMode::Editing(c.id.clone()) {
            let s = set_mode.clone();
            root.append(&connection_editor(Some(c.clone()), Rc::new(move || s(FormMode::List))));
        } else {
            root.append(&connection_row(c, set_mode.clone(), refill.clone()));
        }
    }
    if current == FormMode::Adding {
        let s = set_mode.clone();
        root.append(&connection_editor(None, Rc::new(move || s(FormMode::List))));
    } else {
        let add = gtk::Button::new();
        add.set_child(Some(&icon_label_content("list-add-symbolic", "Add Jira connection")));
        add.set_halign(gtk::Align::Start);
        let s = set_mode.clone();
        add.connect_clicked(move |_| s(FormMode::Adding));
        root.append(&add);
    }
    if jira::has_several() || !jira::org_overrides().is_empty() || !jira::repo_overrides().is_empty() {
        root.append(&routing_rules());
    }
}

fn refresh_connection(id: String, refill: Rc<dyn Fn()>) {
    REFRESHING.with(|r| r.borrow_mut().insert(id.clone()));
    refill();
    rt::spawn_local(async move {
        jira::refresh_projects(&id).await;
        REFRESHING.with(|r| r.borrow_mut().remove(&id));
        refill();
    });
}

fn connection_row(c: &jira::JiraConnection, set_mode: Rc<dyn Fn(FormMode)>, refill: Rc<dyn Fn()>) -> gtk::Box {
    let row = hbox(10);
    let missing = jira::known_token(&c.id) == Some(false);
    if jira::known_token(&c.id).is_none() {
        let (id, refill) = (c.id.clone(), refill.clone());
        rt::spawn_local(async move {
            if jira::token(&id).await.is_none() {
                refill();
            }
        });
    }
    let status = if missing { colored_icon("sy-attention-symbolic", 18, "amber") } else { colored_icon("sy-check-circle-symbolic", 18, "green") };
    status.set_tooltip_text(Some(if missing { "No API token saved for this connection" } else { "Connected" }));
    row.append(&status);
    let texts = vbox(1);
    texts.set_hexpand(true);
    let top = hbox(6);
    top.append(&ellipsized(&c.name, &["sy-text"]));
    if let Some(me) = &c.display_name {
        top.append(&ellipsized(me, &["sy-muted", "sy-small"]));
    }
    texts.append(&top);
    let sub = ellipsized(&c.subtitle(), &["sy-muted", "sy-small"]);
    if !c.project_keys.is_empty() {
        sub.set_tooltip_text(Some(&c.project_keys.join(", ")));
    }
    texts.append(&sub);
    row.append(&texts);
    if REFRESHING.with(|r| r.borrow().contains(&c.id)) {
        row.append(&wake_spinner(14));
    }
    let mut menu = Menu::new();
    let (s, id) = (set_mode.clone(), c.id.clone());
    menu.item("Edit…", move || s(FormMode::Editing(id.clone())));
    let (s, id) = (set_mode.clone(), c.id.clone());
    menu.item("Reconnect with a new token…", move || s(FormMode::Editing(id.clone())));
    let (id, r) = (c.id.clone(), refill.clone());
    menu.item("Refresh projects", move || refresh_connection(id.clone(), r.clone()));
    menu.section(None);
    let (id, name) = (c.id.clone(), c.name.clone());
    menu.item("Remove…", move || {
        let id = id.clone();
        crate::ui::dialogs::confirm(&format!("Remove {name}?"), Some("Its API token is deleted from the system keyring. Rules that point to it are removed too."), "Remove", true, move || jira::remove(&id));
    });
    let more = menu.button("view-more-symbolic", &format!("Actions for {}", c.name));
    more.add_css_class("flat");
    more.set_valign(gtk::Align::Center);
    row.append(&more);
    row
}

fn connection_editor(existing: Option<jira::JiraConnection>, done: Rc<dyn Fn()>) -> gtk::Box {
    let configured = jira::is_configured();
    let framed = existing.is_some() || configured;
    let root = vbox(10);
    if framed {
        root.add_css_class("sy-card-flat");
        pad(&root, 12);
    }
    if existing.is_none() {
        let text = if configured {
            "Add another Jira site. PullYard picks the right one for each ticket by its project key."
        } else {
            "Connect Jira to see the ticket for a pull request and move it between statuses. Your API token stays in the system keyring."
        };
        root.append(&wrap_label(text, &["sy-muted"]));
    }
    let name = gtk::Entry::new();
    name.set_placeholder_text(Some("Name — e.g. Work A"));
    root.append(&name);
    let site = gtk::Entry::new();
    site.set_placeholder_text(Some("Jira address — acme.atlassian.net"));
    site.set_input_purpose(gtk::InputPurpose::Url);
    root.append(&site);
    let email = gtk::Entry::new();
    email.set_placeholder_text(Some("Atlassian account email (empty for a Data Center token)"));
    email.set_input_purpose(gtk::InputPurpose::Email);
    root.append(&email);
    if let Some(c) = &existing {
        name.set_text(&c.name);
        site.set_text(&c.site);
        email.set_text(&c.email);
    }
    let row = hbox(8);
    let token = gtk::PasswordEntry::new();
    token.set_show_peek_icon(true);
    token.set_hexpand(true);
    token.set_property("placeholder-text", if existing.is_none() { "API token" } else { "New API token (leave empty to keep the current one)" });
    let (connect, connect_stack) = busy_button(if existing.is_none() { "Connect" } else { "Save" });
    row.append(&token);
    row.append(&connect);
    if framed {
        let cancel = button("Cancel");
        let d = done.clone();
        cancel.connect_clicked(move |_| d());
        row.append(&cancel);
    }
    root.append(&row);
    let create = link_button("Create an API token at id.atlassian.com");
    create.set_halign(gtk::Align::Start);
    create.connect_clicked(|_| util::open_url(jira::TOKEN_URL));
    root.append(&create);
    let error = wrap_label("", &["fg-red", "sy-small"]);
    error.set_selectable(true);
    error.set_visible(false);
    root.append(&error);
    let editing = existing.is_some();
    let sync = {
        let (site, token, connect) = (site.clone(), token.clone(), connect.clone());
        move || connect.set_sensitive(!site.text().trim().is_empty() && (editing || !token.text().trim().is_empty()))
    };
    sync();
    let s = sync.clone();
    site.connect_changed(move |_| s());
    let s = sync.clone();
    token.connect_changed(move |_| s());
    let busy = Rc::new(Cell::new(false));
    let token_entry = token.clone();
    let id = existing.map(|c| c.id);
    let submit = Rc::new(move || {
        if busy.get() || site.text().trim().is_empty() || (id.is_none() && token.text().trim().is_empty()) {
            return;
        }
        busy.set(true);
        connect_stack.set_visible_child_name("busy");
        error.set_visible(false);
        let (name_v, site_v, email_v, token_v) = (name.text().to_string(), site.text().to_string(), email.text().to_string(), token.text().to_string());
        let (busy, stack, error, token, done, id) = (busy.clone(), connect_stack.clone(), error.clone(), token.clone(), done.clone(), id.clone());
        rt::spawn_local(async move {
            let result = match &id {
                Some(id) => jira::update(id, &name_v, &site_v, &email_v, Some(token_v)).await,
                None => jira::add(&name_v, &site_v, &email_v, &token_v).await.map(|_| ()),
            };
            busy.set(false);
            stack.set_visible_child_name("label");
            match result {
                Ok(()) => {
                    token.set_text("");
                    done();
                }
                Err(e) => {
                    error.set_text(&e.message);
                    error.set_visible(true);
                }
            }
        });
    });
    let s = submit.clone();
    connect.connect_clicked(move |_| s());
    let s = submit.clone();
    token_entry.connect_activate(move |_| s());
    root
}

fn routing_rules() -> gtk::Box {
    let root = vbox(8);
    root.set_margin_top(6);
    root.append(&label_with("Rules", &["sy-dim", "sy-small", "sy-bold"]));
    root.append(&wrap_label("Tickets go to the site that owns their project key. A rule wins over that: a repository rule first, then an organization rule.", &["sy-muted", "sy-small"]));
    let mut rules: Vec<(String, String, bool)> = vec![];
    let mut repos: Vec<(String, String)> = jira::repo_overrides().into_iter().collect();
    repos.sort();
    rules.extend(repos.into_iter().map(|(k, v)| (k, v, true)));
    let mut orgs: Vec<(String, String)> = jira::org_overrides().into_iter().collect();
    orgs.sort();
    rules.extend(orgs.into_iter().map(|(k, v)| (k, v, false)));
    for (key, id, is_repo) in rules {
        let row = hbox(8);
        row.append(&colored_icon(if is_repo { "sy-repo-symbolic" } else { "sy-project-symbolic" }, 14, "muted"));
        row.append(&label_with(&if is_repo { key.clone() } else { format!("{key}/*") }, &["sy-mono", "sy-text"]));
        row.append(&label_with("→", &["sy-dim"]));
        let target = label_with(&jira::connection(Some(&id)).map(|c| c.name).unwrap_or_else(|| "—".into()), &["sy-text"]);
        target.set_hexpand(true);
        target.set_xalign(0.0);
        row.append(&target);
        let remove = icon_button("list-remove-symbolic", &format!("Remove rule for {key}"));
        remove.set_tooltip_text(Some("Remove this rule"));
        remove.connect_clicked(move |_| {
            if is_repo {
                if let Some(repo) = crate::api::models::RepoRef::from_full(&key) {
                    jira::set_repo_override(None, &repo);
                }
            } else {
                jira::set_org_override(None, &key);
            }
        });
        row.append(&remove);
        root.append(&row);
    }
    let list = jira::connections();
    let add_row = hbox(8);
    let org = gtk::Entry::new();
    org.set_placeholder_text(Some("GitHub organization"));
    org.set_width_chars(18);
    add_row.append(&org);
    let names: Vec<&str> = list.iter().map(|c| c.name.as_str()).collect();
    let picker = gtk::DropDown::from_strings(&names);
    picker.set_tooltip_text(Some("Jira connection"));
    add_row.append(&picker);
    let add = button("Add rule");
    add_row.append(&add);
    let sync = {
        let (org, add) = (org.clone(), add.clone());
        move || add.set_sensitive(!org.text().trim().is_empty())
    };
    sync();
    let s = sync.clone();
    org.connect_changed(move |_| s());
    let ids: Vec<String> = list.iter().map(|c| c.id.clone()).collect();
    let submit = {
        let (org, picker) = (org.clone(), picker.clone());
        Rc::new(move || {
            let name = org.text().trim().trim_matches(|c| c == '@' || c == '/' || c == '*').to_string();
            let Some(id) = ids.get(picker.selected() as usize).cloned() else { return };
            if name.is_empty() {
                return;
            }
            jira::set_org_override(Some(id), &name);
        })
    };
    let s = submit.clone();
    add.connect_clicked(move |_| s());
    let s = submit.clone();
    org.connect_activate(move |_| s());
    root.append(&add_row);
    root
}

pub fn repo_chip(repo: &crate::api::models::RepoRef) -> gtk::Box {
    let holder = hbox(0);
    let weak = holder.downgrade();
    let repo = repo.clone();
    let fill = Rc::new(move || {
        let Some(holder) = weak.upgrade() else { return };
        clear(&holder);
        holder.set_visible(jira::is_configured());
        if jira::is_configured() {
            holder.append(&repo_chip_button(&repo));
        }
    });
    fill();
    let weak = holder.downgrade();
    jira::on_change(move |_| {
        if weak.upgrade().is_none() {
            return false;
        }
        fill();
        true
    });
    holder
}

fn repo_chip_button(repo: &crate::api::models::RepoRef) -> gtk::MenuButton {
    let (by_repo, by_org) = jira::override_for(repo);
    let several = jira::has_several();
    let list = jira::connections();
    let mark = |on: bool, text: &str| format!("{}{text}", if on { "✓ " } else { "" });
    let automatic = match jira::connection(by_org.as_deref()) {
        Some(c) => format!("Same as {} ({})", repo.owner, c.name),
        None if several => "Automatic — by project key".to_string(),
        None => "Automatic".to_string(),
    };
    let mut menu = Menu::new();
    menu.section(Some(&format!("Jira for {}", repo.full())));
    let r = repo.clone();
    menu.item(&mark(by_repo.is_none(), &automatic), move || jira::set_repo_override(None, &r));
    for c in &list {
        let (r, id) = (repo.clone(), c.id.clone());
        menu.item(&mark(by_repo.as_deref() == Some(c.id.as_str()), &c.name), move || jira::set_repo_override(Some(id.clone()), &r));
    }
    if several {
        menu.section(Some(&format!("All of {}", repo.owner)));
        let owner = repo.owner.clone();
        menu.item(&mark(by_org.is_none(), "By project key"), move || jira::set_org_override(None, &owner));
        for c in &list {
            let (owner, id) = (repo.owner.clone(), c.id.clone());
            menu.item(&mark(by_org.as_deref() == Some(c.id.as_str()), &c.name), move || jira::set_org_override(Some(id.clone()), &owner));
        }
    }
    let title = jira::connection(jira::connection_for_repo(repo).as_deref()).map(|c| c.name).unwrap_or_else(|| "Jira: by key".into());
    let b = gtk::MenuButton::new();
    b.add_css_class("flat");
    b.add_css_class("chip-button");
    b.set_child(Some(&chip(&title, "sky", Some("sy-ticket-symbolic"), false)));
    b.set_tooltip_text(Some("Which Jira this repository's tickets come from"));
    b.set_valign(gtk::Align::Center);
    menu.apply_to(&b);
    b
}

pub fn repo_badge(full: &str) -> Option<gtk::Box> {
    if !jira::has_several() {
        return None;
    }
    let repo = crate::api::models::RepoRef::from_full(full)?;
    let c = jira::connection(jira::connection_for_repo(&repo).as_deref())?;
    let b = hbox(3);
    b.append(&colored_icon("sy-ticket-symbolic", 10, "sky"));
    b.append(&label_with(&c.name, &["fg-sky", "sy-tiny"]));
    b.set_tooltip_text(Some(&format!("Jira tickets come from {}", c.name)));
    b.set_valign(gtk::Align::Center);
    Some(b)
}

pub struct JiraTab {
    pub widget: gtk::ScrolledWindow,
    model: Rc<PrModel>,
    content: gtk::Box,
    link_panel: gtk::Box,
    link_entry: gtk::Entry,
    issues: RefCell<HashMap<String, JiraIssue>>,
    errors: RefCell<HashMap<String, String>>,
    signature: RefCell<String>,
    pending: Cell<usize>,
    linking: Cell<bool>,
    open: RefCell<HashSet<String>>,
    expanded: RefCell<HashSet<String>>,
    generation: Cell<u64>,
    changes: RefCell<Changes>,
}

pub fn keys(model: &PrModel) -> Vec<String> {
    let pr = model.pr.borrow();
    match pr.as_ref() {
        Some(pr) => jira::keys_for(&pr.url, &pr.title, &pr.head_ref_name, &pr.body),
        None => vec![],
    }
}

impl JiraTab {
    pub fn new(model: Rc<PrModel>) -> Rc<Self> {
        let content = vbox(16);
        pad(&content, 20);
        let clamp = adw::Clamp::new();
        clamp.set_maximum_size(860);
        clamp.set_child(Some(&content));
        let widget = scrolled(&clamp);
        let (link_panel, link_entry, link_go) = link_field();
        let me = Rc::new(JiraTab {
            widget,
            model,
            content,
            link_panel,
            link_entry,
            issues: RefCell::new(HashMap::new()),
            errors: RefCell::new(HashMap::new()),
            signature: RefCell::new(String::new()),
            pending: Cell::new(0),
            linking: Cell::new(false),
            open: RefCell::new(HashSet::new()),
            expanded: RefCell::new(HashSet::new()),
            generation: Cell::new(0),
            changes: RefCell::new(Changes::default()),
        });
        let w = Rc::downgrade(&me);
        link_go.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.link();
            }
        });
        let w = Rc::downgrade(&me);
        me.link_entry.connect_activate(move |_| {
            if let Some(me) = w.upgrade() {
                me.link();
            }
        });
        let esc = gtk::EventControllerKey::new();
        let w = Rc::downgrade(&me);
        esc.connect_key_pressed(move |_, key, _, _| {
            if key != gtk::gdk::Key::Escape {
                return glib::Propagation::Proceed;
            }
            if let Some(me) = w.upgrade() {
                me.set_linking(false);
            }
            glib::Propagation::Stop
        });
        me.link_entry.add_controller(esc);
        let w = Rc::downgrade(&me);
        jira::on_change(move |_| match w.upgrade() {
            Some(me) => {
                me.forget();
                me.signature.borrow_mut().clear();
                me.update();
                true
            }
            None => false,
        });
        me.update();
        LAST.with(|l| *l.borrow_mut() = Rc::downgrade(&me));
        TABS.with(|t| enlist(t, &me));
        listen();
        me
    }

    pub fn open_item(self: &Rc<Self>, issue: JiraIssue) {
        self.show_item(issue, None);
    }

    pub fn open_link(self: &Rc<Self>, url: &str) {
        self.follow(url, None);
    }

    fn follow(self: &Rc<Self>, url: &str, preferred: Option<String>) {
        match jira::link_target(url, &jira::connections()) {
            Some(target) => self.show_item(jira::placeholder(&target), preferred),
            None => util::open_url(url),
        }
    }

    fn show_item(self: &Rc<Self>, issue: JiraIssue, preferred: Option<String>) {
        let known = self.issues.borrow().values().find(|i| i.url == issue.url).cloned();
        let complete = known.is_some();
        let issue = known.unwrap_or(issue);
        let from = named_focus(&self.content);
        let closed = Rc::downgrade(self);
        let on_closed = Box::new(move || {
            if let Some(me) = closed.upgrade() {
                me.return_focus(from.clone());
            }
        });
        detail::open(issue, preferred, complete, false, on_closed);
    }

    fn opener(self: &Rc<Self>) -> Rc<dyn Fn(JiraIssue)> {
        let w = Rc::downgrade(self);
        Rc::new(move |issue: JiraIssue| {
            if let Some(me) = w.upgrade() {
                me.open_item(issue);
            }
        })
    }

    fn adopt(self: &Rc<Self>, change: &StatusChange) {
        self.changes.borrow_mut().push(change.clone());
        let changed = {
            let mut issues = self.issues.borrow_mut();
            let mut changed = false;
            for issue in issues.values_mut() {
                let before = issue.clone();
                change.apply(issue);
                changed |= *issue != before;
            }
            changed
        };
        if changed {
            self.render();
        }
    }

    fn return_focus(self: &Rc<Self>, name: Option<String>) {
        let w = Rc::downgrade(self);
        rt::spawn_local(async move {
            for wait in [1, 300] {
                rt::sleep(Duration::from_millis(wait)).await;
                let Some(me) = w.upgrade() else { return };
                if !me.content.is_mapped() {
                    return;
                }
                if named_focus(&me.content).is_none() {
                    if let Some(name) = &name {
                        focus_named(&me.content, name);
                    }
                }
                let focus = me.content.root().and_then(|r| r.focus()).filter(|f| f.is_ancestor(&me.content));
                if let Some(label) = focus.and_downcast::<gtk::Label>() {
                    label.select_region(0, 0);
                }
            }
        });
    }

    fn pr_url(&self) -> String {
        self.model.pr.borrow().as_ref().map(|p| p.url.clone()).unwrap_or_default()
    }

    pub fn update(self: &Rc<Self>) {
        let keys = keys(&self.model);
        let signature = format!("{}|{}", jira::is_configured(), keys.join(","));
        if *self.signature.borrow() == signature {
            return;
        }
        *self.signature.borrow_mut() = signature;
        self.load(keys);
    }

    fn refresh(self: &Rc<Self>) {
        self.signature.borrow_mut().clear();
        self.update();
    }

    fn forget(&self) {
        self.generation.set(self.generation.get() + 1);
        self.pending.set(0);
        self.issues.borrow_mut().clear();
        self.errors.borrow_mut().clear();
    }

    fn reload(self: &Rc<Self>) {
        self.forget();
        jira::clear_cache();
        self.refresh();
    }

    fn set_linking(self: &Rc<Self>, on: bool) {
        self.linking.set(on);
        self.render();
        if on {
            self.link_entry.grab_focus();
        }
    }

    fn link(self: &Rc<Self>) {
        let url = self.pr_url();
        if url.is_empty() || jira::link(&url, &self.link_entry.text()).is_none() {
            return;
        }
        self.link_entry.set_text("");
        self.linking.set(false);
        self.refresh();
        self.model.emit(Change::Pr);
    }

    fn hide(self: &Rc<Self>, key: &str) {
        jira::hide(&self.pr_url(), key);
        self.issues.borrow_mut().remove(key);
        self.open.borrow_mut().remove(key);
        self.refresh();
        self.model.emit(Change::Pr);
    }

    fn show_hidden(self: &Rc<Self>) {
        jira::set_hidden(&self.pr_url(), vec![]);
        self.refresh();
        self.model.emit(Change::Pr);
    }

    fn unlink(self: &Rc<Self>, key: &str) {
        jira::unlink(&self.pr_url(), key);
        self.issues.borrow_mut().remove(key);
        self.errors.borrow_mut().remove(key);
        self.open.borrow_mut().remove(key);
        self.refresh();
        self.model.emit(Change::Pr);
    }

    fn load(self: &Rc<Self>, keys: Vec<String>) {
        if !jira::is_configured() {
            self.render();
            return;
        }
        let mut missing = vec![];
        for key in keys {
            if self.issues.borrow().contains_key(&key) || self.errors.borrow().contains_key(&key) {
                continue;
            }
            match jira::cached(&key, Some(&self.model.r.repo)) {
                Some(hit) => {
                    self.issues.borrow_mut().insert(key, hit);
                }
                None => missing.push(key),
            }
        }
        self.pending.set(self.pending.get() + missing.len());
        self.render();
        if missing.is_empty() {
            return;
        }
        let weak = Rc::downgrade(self);
        let repo = self.model.r.repo.clone();
        let (generation, started) = (self.generation.get(), self.changes.borrow_mut().tick());
        rt::spawn_local(async move {
            for key in missing {
                let weak = weak.clone();
                let repo = repo.clone();
                rt::spawn_local(async move {
                    let result = jira::fetch_issue(&key, Some(&repo)).await;
                    let Some(me) = weak.upgrade().filter(|me| me.generation.get() == generation) else { return };
                    me.pending.set(me.pending.get().saturating_sub(1));
                    match result {
                        Ok(mut issue) => {
                            me.changes.borrow().apply_since(started, &mut issue);
                            jira::remember(&issue);
                            me.errors.borrow_mut().remove(&key);
                            me.issues.borrow_mut().insert(key, issue);
                        }
                        Err(e) => {
                            me.errors.borrow_mut().insert(key, e.message);
                        }
                    }
                    me.render();
                });
            }
        });
    }

    fn render(self: &Rc<Self>) {
        let focus = named_focus(&self.content);
        self.fill();
        if let Some(name) = focus {
            focus_named(&self.content, &name);
        }
    }

    fn fill(self: &Rc<Self>) {
        clear(&self.content);
        if !jira::is_configured() {
            let p = panel();
            p.append(&connect_form());
            self.content.append(&p);
            return;
        }
        let keys = keys(&self.model);
        let linked = jira::linked(&self.pr_url());
        self.content.append(&self.header(keys.len()));
        if self.linking.get() {
            self.content.append(&self.link_panel);
        }
        if keys.is_empty() {
            self.content.append(&self.empty_state());
        }
        for (index, key) in keys.iter().enumerate() {
            let manual = linked.contains(key);
            let issue = self.issues.borrow().get(key).cloned();
            let error = self.errors.borrow().get(key).cloned();
            let entry: gtk::Widget = match (issue, error) {
                (Some(issue), _) if index == 0 || self.open.borrow().contains(key) => self.issue_card(key, issue, manual, index != 0).upcast(),
                (Some(issue), _) => self.issue_row(key, &issue, manual).upcast(),
                (None, Some(e)) => self.error_panel(key, &e, manual).upcast(),
                (None, None) => loading_panel(key).upcast(),
            };
            self.content.append(&entry);
        }
        let hidden = jira::hidden(&self.pr_url()).len();
        if hidden > 0 {
            let show = link_button(&if hidden == 1 { "Show 1 hidden work item".to_string() } else { format!("Show {hidden} hidden work items") });
            show.add_css_class("sy-small");
            show.set_halign(gtk::Align::Start);
            let w = Rc::downgrade(self);
            show.connect_clicked(move |_| {
                if let Some(me) = w.upgrade() {
                    me.show_hidden();
                }
            });
            self.content.append(&show);
        }
    }

    fn header(self: &Rc<Self>, count: usize) -> gtk::Box {
        let row = hbox(10);
        row.append(&icon_tile("sy-ticket-symbolic", "sky", 26));
        let texts = vbox(1);
        texts.set_hexpand(true);
        texts.set_valign(gtk::Align::Center);
        let title = if count == 1 { "1 linked work item".to_string() } else { format!("{count} linked work items") };
        texts.append(&ellipsized(&title, &["sy-heading", "sy-text"]));
        let loaded: Vec<JiraIssue> = keys(&self.model).iter().filter_map(|k| self.issues.borrow().get(k).cloned()).collect();
        let subtitle = jira::header_subtitle(&loaded);
        if !subtitle.is_empty() {
            texts.append(&ellipsized(&subtitle, &["sy-muted", "sy-small"]));
        }
        row.append(&texts);
        if self.pending.get() > 0 {
            row.append(&spinner(14));
        }
        let toggle = gtk::ToggleButton::new();
        if self.linking.get() {
            toggle.set_label("Cancel");
        } else {
            toggle.set_child(Some(&icon_label_content("list-add-symbolic", "Link work item")));
        }
        toggle.set_active(self.linking.get());
        toggle.set_valign(gtk::Align::Center);
        let w = Rc::downgrade(self);
        toggle.connect_toggled(move |t| {
            if let Some(me) = w.upgrade() {
                me.set_linking(t.is_active());
            }
        });
        row.append(&toggle);
        let reload = icon_button("view-refresh-symbolic", "Reload from Jira");
        reload.set_valign(gtk::Align::Center);
        let w = Rc::downgrade(self);
        reload.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.reload();
            }
        });
        row.append(&reload);
        row
    }

    fn empty_state(self: &Rc<Self>) -> gtk::Box {
        let b = vbox(10);
        b.add_css_class("jira-empty");
        b.set_hexpand(true);
        let glyph = icon("sy-ticket-symbolic", 30);
        glyph.add_css_class("sy-dim");
        b.append(&glyph);
        let title = label_with("No Jira work item on this pull request", &["sy-heading", "sy-text"]);
        title.set_xalign(0.5);
        b.append(&title);
        let note = wrap_label("PullYard looks for keys like ABC-123 in the title, branch name and description.", &["sy-muted"]);
        note.set_xalign(0.5);
        note.set_justify(gtk::Justification::Center);
        b.append(&note);
        if !self.linking.get() {
            let go = button("Link a work item");
            go.set_halign(gtk::Align::Center);
            let w = Rc::downgrade(self);
            go.connect_clicked(move |_| {
                if let Some(me) = w.upgrade() {
                    me.set_linking(true);
                }
            });
            b.append(&go);
        }
        b
    }

    fn unlink_button(self: &Rc<Self>, key: &str) -> gtk::Button {
        let b = icon_text_button("sy-x-symbolic", "Unlink");
        b.add_css_class("flat");
        b.add_css_class("fg-red");
        b.set_valign(gtk::Align::Center);
        let w = Rc::downgrade(self);
        let key = key.to_string();
        b.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.unlink(&key);
            }
        });
        b
    }

    fn error_panel(self: &Rc<Self>, key: &str, error: &str, manual: bool) -> gtk::Box {
        let p = panel();
        let row = hbox(8);
        row.append(&colored_icon("sy-attention-symbolic", 14, "amber"));
        row.append(&label_with(key, &["sy-mono", "sy-bold", "sy-text"]));
        let l = wrap_label(error, &["sy-muted"]);
        l.set_lines(2);
        l.set_ellipsize(gtk::pango::EllipsizeMode::End);
        l.set_selectable(true);
        l.set_hexpand(true);
        row.append(&l);
        if manual {
            row.append(&self.unlink_button(key));
        }
        p.append(&row);
        p
    }

    fn issue_row(self: &Rc<Self>, key: &str, issue: &JiraIssue, manual: bool) -> gtk::Button {
        let b = gtk::Button::new();
        b.add_css_class("jira-row");
        b.set_tooltip_text(Some("Show details"));
        let row = hbox(10);
        let (icon_name, color) = issue_icon(issue);
        row.append(&colored_icon(icon_name, 14, color));
        row.append(&key_label(&issue.key, &["sy-mono", "sy-bold", "sy-text"]));
        let summary = ellipsized(&issue.summary, &["sy-muted"]);
        summary.set_hexpand(true);
        row.append(&summary);
        row.append(&status_pill(&issue.status, &issue.status_category, false).widget);
        let chevron = icon("pan-end-symbolic", 12);
        chevron.add_css_class("sy-dim");
        row.append(&chevron);
        b.set_child(Some(&row));
        let w = Rc::downgrade(self);
        let (key, hidden_key) = (key.to_string(), key.to_string());
        b.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.open.borrow_mut().insert(key.clone());
                me.render();
            }
        });
        let (w, key, url) = (Rc::downgrade(self), hidden_key, issue.url.clone());
        context_menu(&b, move || {
            let menu = Menu::ctx();
            let url = url.clone();
            menu.item("Open in Jira", move || util::open_url(&url));
            if !manual {
                let (w, key) = (w.clone(), key.clone());
                menu.item("Hide on this pull request", move || {
                    if let Some(me) = w.upgrade() {
                        me.hide(&key);
                    }
                });
            }
            menu
        });
        b
    }

    fn issue_card(self: &Rc<Self>, key: &str, issue: JiraIssue, manual: bool, collapsible: bool) -> gtk::Box {
        let c = vbox(14);
        c.add_css_class("jira-card");
        c.set_hexpand(true);
        let open_issue = self.opener();
        if let Some(parent) = parent_button(&issue, &open_issue) {
            c.append(&parent);
        }
        let (error_row, show_error) = error_line();
        let head = issue_head(&issue, true);
        head.append(&status_menu(&issue, show_error));
        let open = icon_button("view-fullscreen-symbolic", "Open work item");
        open.set_valign(gtk::Align::Center);
        open.set_widget_name(&focus_name("open", key));
        let (f, target) = (open_issue.clone(), issue.clone());
        open.connect_clicked(move |_| f(target.clone()));
        head.append(&open);
        if collapsible {
            let collapse = icon_button("pan-up-symbolic", "Collapse");
            set_expanded(&collapse, true);
            collapse.set_valign(gtk::Align::Center);
            let w = Rc::downgrade(self);
            let key = key.to_string();
            collapse.connect_clicked(move |_| {
                if let Some(me) = w.upgrade() {
                    me.open.borrow_mut().remove(&key);
                    me.render();
                }
            });
            head.append(&collapse);
        }
        c.append(&head);
        let summary = wrap_label(&issue.summary, &["sy-text", "jira-summary"]);
        summary.set_tooltip_text(Some("Open work item"));
        let button = open.downgrade();
        on_click_widget(&summary, move || {
            if let Some(b) = button.upgrade() {
                b.grab_focus();
                b.emit_clicked();
            }
        });
        c.append(&summary);
        c.append(&meta(&issue));
        if !issue.description.is_empty() {
            c.append(&self.description(key, &issue));
        }
        if let Some(links) = links_section(&issue.links, &open_issue) {
            c.append(&links);
        }
        c.append(&error_row);
        c.append(&line());
        let foot = hbox(8);
        foot.append(&open_in_jira_button(&issue.url));
        foot.append(&copy_button("sy-link-symbolic", "Copy link", &issue.url));
        foot.append(&spacer());
        if manual {
            foot.append(&self.unlink_button(key));
        } else {
            let hide = icon_text_button("sy-eye-symbolic", "Hide");
            hide.add_css_class("flat");
            hide.set_tooltip_text(Some("Hide this work item on this pull request"));
            let w = Rc::downgrade(self);
            let key = key.to_string();
            hide.connect_clicked(move |_| {
                if let Some(me) = w.upgrade() {
                    me.hide(&key);
                }
            });
            foot.append(&hide);
        }
        c.append(&foot);
        c
    }

    fn description(self: &Rc<Self>, key: &str, issue: &JiraIssue) -> gtk::Box {
        let expanded = self.expanded.borrow().contains(key);
        let (toggled, linked) = (Rc::downgrade(self), Rc::downgrade(self));
        let (key, connection) = (key.to_string(), issue.connection_id.clone());
        let on_toggle = move |open: bool| {
            let Some(me) = toggled.upgrade() else { return };
            let mut set = me.expanded.borrow_mut();
            if open {
                set.insert(key.clone());
            } else {
                set.remove(&key);
            }
        };
        let on_link = move |url: &str| {
            if let Some(me) = linked.upgrade() {
                me.follow(url, connection.clone());
            }
        };
        description_view(issue, expanded, on_toggle, on_link)
    }
}

pub struct MergeFollowUp {
    pub widget: gtk::Box,
    signature: RefCell<String>,
    pr_url: RefCell<String>,
    asked: RefCell<Option<(Vec<String>, crate::api::models::RepoRef)>>,
    issues: RefCell<Vec<JiraIssue>>,
    moves: RefCell<HashMap<String, JiraTransition>>,
    error: RefCell<Option<String>>,
    generation: Cell<u64>,
}

impl MergeFollowUp {
    pub fn new() -> Rc<Self> {
        let widget = vbox(6);
        widget.add_css_class("banner-box");
        widget.add_css_class("sky");
        widget.set_visible(false);
        widget.update_property(&[gtk::accessible::Property::Label("Jira follow-up")]);
        let me = Rc::new(MergeFollowUp {
            widget,
            signature: RefCell::new(String::new()),
            pr_url: RefCell::new(String::new()),
            asked: RefCell::new(None),
            issues: RefCell::new(vec![]),
            moves: RefCell::new(HashMap::new()),
            error: RefCell::new(None),
            generation: Cell::new(0),
        });
        FOLLOW_UPS.with(|f| enlist(f, &me));
        listen();
        me
    }

    fn shows(&self, address: &str) -> bool {
        self.issues.borrow().iter().any(|i| i.url == address)
    }

    fn status_changed(self: &Rc<Self>, change: &StatusChange) {
        let concerned = self.asked.borrow().as_ref().is_some_and(|(keys, _)| change.concerns(keys, &self.issues.borrow()));
        if !concerned {
            return;
        }
        for issue in self.issues.borrow_mut().iter_mut().filter(|i| change.is_about(&i.url)) {
            self.moves.borrow_mut().remove(&issue.key);
            change.apply(issue);
        }
        *self.error.borrow_mut() = None;
        self.render();
        self.load();
    }

    pub fn reset(&self) {
        self.signature.borrow_mut().clear();
    }

    pub fn update(self: &Rc<Self>, url: &str, merged: bool, keys: Vec<String>, repo: &crate::api::models::RepoRef) {
        let keys: Vec<String> = keys.into_iter().take(5).collect();
        let signature = format!("{url}|{merged}|{}|{}", keys.join(","), jira::is_configured());
        if *self.signature.borrow() == signature {
            return;
        }
        *self.signature.borrow_mut() = signature;
        *self.pr_url.borrow_mut() = url.to_string();
        self.issues.borrow_mut().clear();
        self.moves.borrow_mut().clear();
        *self.error.borrow_mut() = None;
        *self.asked.borrow_mut() = (merged && !keys.is_empty()).then(|| (keys, repo.clone()));
        self.render();
        self.load();
    }

    fn load(self: &Rc<Self>) {
        self.generation.set(self.generation.get() + 1);
        let Some((keys, repo)) = self.asked.borrow().clone() else { return };
        if jira::is_follow_up_dismissed(&self.pr_url.borrow()) || !jira::is_configured() {
            return;
        }
        let generation = self.generation.get();
        let known: Vec<(String, Option<JiraIssue>)> = keys.into_iter().map(|k| (k.clone(), jira::cached(&k, Some(&repo)))).collect();
        let weak = Rc::downgrade(self);
        rt::spawn_local(async move {
            let mut found = vec![];
            for (key, hit) in known {
                match hit {
                    Some(issue) => found.push(issue),
                    None => {
                        if let Ok(issue) = jira::fetch_issue(&key, Some(&repo)).await {
                            found.push(issue);
                        }
                    }
                }
            }
            let mut moves = HashMap::new();
            for issue in jira::open_issues(&found) {
                let Ok(client) = jira::client_for(&issue).await else { continue };
                let key = issue.key.clone();
                let transitions = rt::run(async move { client.transitions(&key).await }).await.unwrap_or_default();
                if let Some(t) = jira::done_transition(&transitions) {
                    moves.insert(issue.key, t);
                }
            }
            let Some(me) = weak.upgrade() else { return };
            if me.generation.get() != generation {
                return;
            }
            *me.issues.borrow_mut() = found;
            *me.moves.borrow_mut() = moves;
            me.render();
        });
    }

    fn render(self: &Rc<Self>) {
        clear(&self.widget);
        let pending = jira::open_issues(&self.issues.borrow());
        self.widget.set_visible(!pending.is_empty());
        if pending.is_empty() {
            return;
        }
        let later = link_button("Not now");
        later.add_css_class("sy-small");
        later.set_valign(gtk::Align::Center);
        let weak = Rc::downgrade(self);
        later.connect_clicked(move |_| {
            let Some(me) = weak.upgrade() else { return };
            jira::dismiss_follow_up(&me.pr_url.borrow());
            me.generation.set(me.generation.get() + 1);
            me.issues.borrow_mut().clear();
            me.render();
        });
        let single = pending.len() == 1;
        for issue in pending {
            let row = hbox(8);
            row.append(&colored_icon("sy-tag-symbolic", 14, "sky"));
            row.append(&label_with(&issue.key, &["sy-mono", "sy-bold", "sy-text"]));
            row.append(&ellipsized(&format!("is still {}", issue.status), &["sy-muted"]));
            row.append(&spacer());
            if let Some(t) = self.moves.borrow().get(&issue.key).cloned() {
                let moving = jira::is_moving(&issue.url);
                let text = if moving { "Moving…".to_string() } else { format!("Move to {}", t.to) };
                let mv = button(&text);
                mv.add_css_class("banner-button");
                mv.add_css_class("tint-green");
                mv.set_valign(gtk::Align::Center);
                mv.set_sensitive(!moving);
                let (weak, issue) = (Rc::downgrade(self), issue.clone());
                mv.connect_clicked(move |_| {
                    if let Some(me) = weak.upgrade() {
                        me.move_issue(&issue, &t);
                    }
                });
                row.append(&mv);
            }
            let open = button("Open in Jira");
            open.add_css_class("banner-button");
            open.set_valign(gtk::Align::Center);
            let url = issue.url.clone();
            open.connect_clicked(move |_| util::open_url(&url));
            row.append(&open);
            if single {
                row.append(&later);
            }
            self.widget.append(&row);
        }
        let error = self.error.borrow().as_ref().map(|e| wrap_label(e, &["fg-red", "sy-small"]));
        if single {
            if let Some(error) = error {
                self.widget.append(&error);
            }
            return;
        }
        let footer = hbox(8);
        if let Some(error) = error {
            footer.append(&error);
        }
        footer.append(&spacer());
        footer.append(&later);
        self.widget.append(&footer);
    }

    fn move_issue(self: &Rc<Self>, issue: &JiraIssue, t: &JiraTransition) {
        *self.error.borrow_mut() = None;
        let (weak, address) = (Rc::downgrade(self), issue.url.clone());
        let (key, target) = (issue.key.clone(), t.to.clone());
        start_move(issue, t, move |moved| match moved {
            Ok(true) => crate::app::toast(&format!("{key} moved to {target}")),
            Ok(false) => {}
            Err(error) => {
                if let Some(me) = weak.upgrade().filter(|me| me.shows(&address)) {
                    *me.error.borrow_mut() = Some(error);
                    me.render();
                }
            }
        });
    }
}

fn flow() -> gtk::Box {
    let f = hbox(0);
    f.set_layout_manager(Some(layout::Wrap::new(8, 6)));
    f
}

fn meta(issue: &JiraIssue) -> gtk::Box {
    let f = flow();
    match &issue.assignee {
        Some(a) => f.append(&meta_chip(&avatar(issue.assignee_avatar.as_deref(), 16, Some(a)), a, "Assignee")),
        None => f.append(&meta_chip(&icon("sy-person-symbolic", 12), "Unassigned", "Assignee")),
    }
    if let Some(p) = &issue.priority {
        f.append(&meta_chip(&colored_icon("sy-flag-symbolic", 12, priority_color(p)), p, "Priority"));
    }
    if let Some(r) = issue.reporter.as_ref().filter(|r| Some(*r) != issue.assignee.as_ref()) {
        f.append(&meta_chip(&icon("sy-comment-symbolic", 12), r, "Reporter"));
    }
    if issue.updated.is_some() {
        f.append(&meta_chip(&icon("sy-clock-symbolic", 12), &util::rel(issue.updated), "Updated"));
    }
    f
}

struct StatusButton {
    address: String,
    button: glib::WeakRef<gtk::MenuButton>,
    pill: Pill,
}

impl StatusButton {
    fn show_moving(&self) {
        let moving = jira::is_moving(&self.address);
        let busy = moving && !detail::saves_field(&self.address);
        self.pill.dot.set_visible(!busy);
        self.pill.busy.set_visible(busy);
        if let Some(b) = self.button.upgrade() {
            b.set_sensitive(!moving);
        }
    }

    fn take_free_focus(&self) {
        if let Some(b) = self.button.upgrade().filter(|b| b.is_mapped() && b.root().is_some_and(|r| r.focus().is_none())) {
            b.grab_focus();
        }
    }
}

fn status_buttons(address: &str) -> Vec<Rc<StatusButton>> {
    STATUS_BUTTONS.with(living).into_iter().filter(|b| b.address == address).collect()
}

fn show_moving(address: &str) {
    for button in status_buttons(address) {
        button.show_moving();
    }
    for banner in FOLLOW_UPS.with(living).iter().filter(|b| b.shows(address)) {
        banner.render();
    }
}

fn start_move(issue: &JiraIssue, to: &JiraTransition, done: impl FnOnce(Result<bool, String>) + 'static) {
    let Some(lock) = jira::lock_item(&issue.url) else { return };
    let (issue, to) = (issue.clone(), to.clone());
    rt::spawn_local(async move {
        let guide = required::Steps::alone();
        let result = jira::change_status_with(&issue, &to, Some(guide.as_ref())).await;
        drop(lock);
        done(result.map(|change| change.is_some()));
    });
}

fn menu_note(answer: &Result<Vec<JiraTransition>, String>) -> Option<String> {
    let text = match answer {
        Ok(list) if !list.is_empty() => return None,
        Ok(_) => "No transitions available",
        Err(reason) => reason,
    };
    let mut lines = vec![String::new()];
    for word in text.split_whitespace() {
        let line = lines.last_mut().filter(|l| l.is_empty() || l.chars().count() + word.chars().count() < MENU_LINE);
        match line {
            Some(line) if line.is_empty() => line.push_str(word),
            Some(line) => line.extend([" ", word]),
            None => lines.push(word.to_string()),
        }
    }
    Some(lines.join("\n").replace('_', "__"))
}

fn status_menu(issue: &JiraIssue, show_error: Rc<dyn Fn(Option<String>)>) -> gtk::MenuButton {
    let mb = gtk::MenuButton::new();
    mb.add_css_class("flat");
    mb.add_css_class("jira-status-menu");
    mb.set_valign(gtk::Align::Center);
    mb.set_tooltip_text(Some("Change status"));
    set_label(&mb, &format!("Status: {}, change status", issue.status));
    mb.set_always_show_arrow(false);
    mb.set_widget_name(&focus_name("status", &issue.url));
    let pill = status_pill(&issue.status, &issue.status_category, true);
    mb.set_child(Some(&pill.widget));
    let waiting = Menu::new();
    waiting.disabled("Loading…");
    let popover = gtk::PopoverMenu::from_model(Some(&waiting.model));
    waiting.attach(&mb);
    mb.set_popover(Some(&popover));
    let status = Rc::new(StatusButton { address: issue.url.clone(), button: mb.downgrade(), pill });
    status.show_moving();
    STATUS_BUTTONS.with(|b| enlist(b, &status));
    let mover: Rc<dyn Fn(JiraTransition)> = {
        let issue = issue.clone();
        Rc::new(move |to: JiraTransition| {
            show_error(None);
            let (status, show_error) = (Rc::downgrade(&status), show_error.clone());
            let address = issue.url.clone();
            start_move(&issue, &to, move |moved| {
                for button in status.upgrade().into_iter().chain(status_buttons(&address).into_iter().rev()) {
                    button.take_free_focus();
                }
                if let Err(error) = moved {
                    show_error(Some(error));
                }
            });
        })
    };
    let (opening, attached) = (Rc::new(Cell::new(0u64)), Rc::new(RefCell::new(None::<Menu>)));
    let (issue, mb_weak) = (issue.clone(), mb.downgrade());
    popover.connect_show(move |p| {
        let turn = opening.get() + 1;
        opening.set(turn);
        p.set_menu_model(Some(&waiting.model));
        let (issue, mb_weak, popover, mover) = (issue.clone(), mb_weak.clone(), p.downgrade(), mover.clone());
        let (opening, attached) = (opening.clone(), attached.clone());
        rt::spawn_local(async move {
            let host = issue.host();
            let answer = match jira::client_for(&issue).await {
                Ok(client) => rt::run(async move { client.transitions(&issue.key).await }).await,
                Err(e) => Err(e),
            };
            let answer = answer.map_err(|e| jira::failure_text(&e, &host));
            let (Some(mb), Some(popover)) = (mb_weak.upgrade(), popover.upgrade()) else { return };
            if opening.get() != turn {
                return;
            }
            let mut menu = Menu::new();
            if let Some(note) = menu_note(&answer) {
                menu.disabled(&note);
            } else {
                menu.section(Some("Move to"));
                for t in answer.unwrap_or_default() {
                    let mover = mover.clone();
                    menu.item(&t.title(), move || mover(t.clone()));
                }
            }
            popover.set_menu_model(Some(&menu.model));
            menu.attach(&mb);
            if let Some(old) = attached.replace(Some(menu)) {
                old.detach(&mb);
            }
        });
    });
    mb
}

fn focus_name(kind: &str, id: &str) -> String {
    format!("{FOCUS_PREFIX}{kind}:{id}")
}

fn named_focus<W: IsA<gtk::Widget>>(within: &W) -> Option<String> {
    let within = within.upcast_ref::<gtk::Widget>();
    let mut widget = within.root()?.focus()?;
    while widget != *within {
        let name = widget.widget_name();
        if name.starts_with(FOCUS_PREFIX) {
            return widget.is_ancestor(within).then(|| name.to_string());
        }
        widget = widget.parent()?;
    }
    None
}

fn focus_named<W: IsA<gtk::Widget>>(within: &W, name: &str) -> bool {
    let mut child = within.upcast_ref::<gtk::Widget>().first_child();
    while let Some(c) = child {
        if (c.widget_name().as_str() == name && c.grab_focus()) || focus_named(&c, name) {
            return true;
        }
        child = c.next_sibling();
    }
    false
}

fn issue_icon(issue: &JiraIssue) -> (&'static str, &'static str) {
    match type_icon(issue.kind.as_deref()) {
        ("sy-check-circle-symbolic", _) if issue.is_subtask => ("sy-checklist-symbolic", "sky"),
        found => found,
    }
}

fn key_label(key: &str, classes: &[&str]) -> gtk::Label {
    let l = label_with(key, classes);
    l.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
    l
}

fn section_title(text: &str, classes: &[&str]) -> gtk::Label {
    let l = ellipsized(text, classes);
    l.set_accessible_role(gtk::AccessibleRole::Heading);
    l
}

fn error_line() -> (gtk::Box, Rc<dyn Fn(Option<String>)>) {
    let label = wrap_label("", &["fg-red", "sy-small"]);
    label.set_selectable(true);
    label.set_hexpand(true);
    let row = hbox(6);
    let warn = colored_icon("sy-attention-symbolic", 12, "red");
    warn.set_valign(gtk::Align::Start);
    row.append(&warn);
    row.append(&label);
    row.set_visible(false);
    let line = row.clone();
    let show: Rc<dyn Fn(Option<String>)> = Rc::new(move |e: Option<String>| {
        label.set_text(e.as_deref().unwrap_or_default());
        line.set_visible(e.is_some());
        if let Some(message) = e.filter(|_| !line.parent().is_some_and(|p| p.is_mapped())) {
            crate::app::toast_error(&message);
        }
    });
    (row, show)
}

fn open_in_jira_button(url: &str) -> gtk::Button {
    let b = icon_text_button("sy-external-symbolic", "Open in Jira");
    let url = url.to_string();
    b.connect_clicked(move |_| util::open_url(&url));
    b
}

fn copy_button(icon_name: &'static str, text: &str, value: &str) -> gtk::Button {
    let b = icon_text_button(icon_name, text);
    let (text, value) = (text.to_string(), value.to_string());
    b.connect_clicked(move |b| {
        util::copy(&value);
        b.set_child(Some(&icon_label_content("sy-check-symbolic", "Copied")));
        let (weak, text) = (b.downgrade(), text.clone());
        glib::timeout_add_local_once(Duration::from_millis(1200), move || {
            if let Some(b) = weak.upgrade() {
                b.set_child(Some(&icon_label_content(icon_name, &text)));
            }
        });
    });
    b
}

fn parent_button(issue: &JiraIssue, open: &Rc<dyn Fn(JiraIssue)>) -> Option<gtk::Button> {
    let parent = jira::parent_of(issue)?;
    let line = hbox(5);
    line.append(&icon("sy-arrow-up-symbolic", 12));
    let (icon_name, color) = issue_icon(&parent);
    line.append(&colored_icon(icon_name, 12, color));
    line.append(&key_label(&parent.key, &["sy-mono", "sy-bold", "sy-small"]));
    if !parent.summary.is_empty() {
        line.append(&ellipsized(&parent.summary, &["sy-small"]));
    }
    let b = gtk::Button::new();
    b.add_css_class("flat");
    b.add_css_class("jira-parent");
    b.add_css_class("sy-muted");
    b.set_halign(gtk::Align::Start);
    b.set_child(Some(&line));
    b.set_widget_name(&focus_name("parent", &issue.url));
    let tip = match parent.kind.as_deref().filter(|k| !k.is_empty()) {
        Some(kind) => format!("Open the parent {}", kind.to_lowercase()),
        None => "Open the parent work item".to_string(),
    };
    b.set_tooltip_text(Some(&tip));
    let name = spoken_list(&[&format!("Parent {}", parent.key), &parent.summary]);
    b.update_property(&[gtk::accessible::Property::Label(&name)]);
    let open = open.clone();
    b.connect_clicked(move |_| open(parent.clone()));
    Some(b)
}

fn spoken_list(parts: &[&str]) -> String {
    parts.iter().filter(|p| !p.is_empty()).copied().collect::<Vec<_>>().join(", ")
}

fn issue_head(issue: &JiraIssue, with_key: bool) -> gtk::Box {
    let head = hbox(10);
    let (icon_name, color) = issue_icon(issue);
    head.append(&icon_tile(icon_name, color, 24));
    if with_key {
        head.append(&key_label(&issue.key, &["sy-mono", "sy-bold", "sy-text"]));
    }
    if let Some(kind) = &issue.kind {
        head.append(&ellipsized(kind, &["sy-muted", "sy-small"]));
    }
    if let Some(c) = jira::connection(issue.connection_id.as_deref()).filter(|_| jira::has_several()) {
        let tag = chip(&c.name, "sky", None, false);
        tag.set_tooltip_text(Some(&format!("From {}", c.host())));
        head.append(&tag);
    }
    head.append(&spacer());
    head
}

fn link_markup(parts: &[TextPart]) -> String {
    parts
        .iter()
        .map(|p| {
            let text = util::markup_esc(&p.text);
            match &p.url {
                Some(url) => {
                    let address = util::markup_esc(url);
                    format!("<a href=\"{address}\" title=\"{}\">{text}</a>", util::markup_esc(&address))
                }
                None => text,
            }
        })
        .collect()
}

fn visible_text(parts: &[TextPart]) -> String {
    parts.iter().map(|p| p.text.as_str()).collect()
}

fn first_lines(parts: &[TextPart], limit: usize) -> Vec<TextPart> {
    let mut out: Vec<TextPart> = vec![];
    let (mut lines, mut filled) = (0, false);
    for part in parts {
        if part.url.is_some() {
            filled = true;
            out.push(part.clone());
            continue;
        }
        for (i, c) in part.text.char_indices() {
            if c != '\n' {
                filled |= !c.is_whitespace();
                continue;
            }
            if filled {
                lines += 1;
                filled = false;
            }
            if lines == limit {
                out.push(TextPart { text: format!("{}…", part.text[..i].trim_end()), url: None });
                return out;
            }
        }
        out.push(part.clone());
    }
    out
}

fn cap(parts: Vec<TextPart>, limit: usize) -> Vec<TextPart> {
    if parts.iter().map(|p| p.text.chars().count()).sum::<usize>() <= limit {
        return parts;
    }
    let mut left = limit.saturating_sub(1);
    let mut out = vec![];
    for mut part in parts {
        let count = part.text.chars().count();
        if let Some((end, _)) = part.text.char_indices().nth(left) {
            part.text.truncate(end);
        }
        if !part.text.is_empty() {
            out.push(part);
        }
        left = left.saturating_sub(count);
        if left == 0 {
            break;
        }
    }
    out.push(TextPart { text: "…".into(), url: None });
    out
}

fn show_parts(l: &gtk::Label, parts: &[TextPart]) {
    l.set_markup(&link_markup(parts));
    if l.text().is_empty() {
        l.set_text(&visible_text(parts));
    }
}

fn description_view(issue: &JiraIssue, expanded: bool, on_toggle: impl Fn(bool) + 'static, on_link: impl Fn(&str) + 'static) -> gtk::Box {
    let b = vbox(6);
    b.add_css_class("jira-desc");
    b.append(&section_title("Description", &["sy-text", "sy-small", "sy-bold"]));
    let parts = cap(jira::text_parts(&issue.description), DESCRIPTION_LIMIT);
    let text = wrap_label("", &["sy-text"]);
    text.set_selectable(true);
    text.set_widget_name(&focus_name("description", &issue.url));
    text.connect_activate_link(move |_, url| {
        on_link(url);
        glib::Propagation::Stop
    });
    let short = first_lines(&parts, DESCRIPTION_LINES as usize);
    let cut = short != parts;
    let more = link_button("");
    more.add_css_class("sy-small");
    more.add_css_class("jira-more");
    more.set_halign(gtk::Align::Start);
    more.set_widget_name(&focus_name("more", &issue.url));
    let state = Rc::new(Cell::new(expanded));
    let refresh = {
        let (state, text, more) = (state.clone(), text.downgrade(), more.downgrade());
        move || {
            let (Some(text), Some(more)) = (text.upgrade(), more.upgrade()) else { return };
            let needed = state.get() || cut || text.layout().is_ellipsized();
            if more.get_visible() != needed {
                more.set_visible(needed);
            }
        }
    };
    more.set_visible(expanded || cut);
    let holder = hbox(0);
    holder.set_layout_manager(Some(layout::Watched::new(refresh)));
    holder.append(&text);
    b.append(&holder);
    let show = move |more: &gtk::Button, open: bool| {
        show_parts(&text, if open { &parts } else { &short });
        clamp_lines(&text, !open);
        more.set_label(if open { "Show less" } else { "Show more" });
        set_expanded(more, open);
    };
    show(&more, expanded);
    more.connect_clicked(move |b| {
        let open = !state.get();
        state.set(open);
        show(b, open);
        on_toggle(open);
    });
    b.append(&more);
    b
}

fn issue_button(issue: &JiraIssue, open: &Rc<dyn Fn(JiraIssue)>) -> gtk::Button {
    let b = gtk::Button::new();
    b.add_css_class("flat");
    b.add_css_class("jira-child");
    b.set_tooltip_text(Some(&format!("Open {}", issue.key)));
    b.set_widget_name(&focus_name("row", &issue.url));
    let name = spoken_list(&[&issue.key, &issue.summary, &issue.status]);
    b.update_property(&[gtk::accessible::Property::Label(&name)]);
    let done = issue.is_done();
    let row = hbox(10);
    let (icon_name, color) = issue_icon(issue);
    row.append(&colored_icon(icon_name, 14, color));
    let key = key_label(&issue.key, &["sy-mono", "sy-bold", if done { "sy-dim" } else { "sy-text" }]);
    if done {
        let attrs = gtk::pango::AttrList::new();
        attrs.insert(gtk::pango::AttrInt::new_strikethrough(true));
        key.set_attributes(Some(&attrs));
    }
    row.append(&key);
    let summary = ellipsized(&issue.summary, &[if done { "sy-muted" } else { "sy-text" }]);
    summary.set_hexpand(true);
    row.append(&summary);
    if let Some(name) = &issue.assignee {
        row.append(&tooltip(avatar(issue.assignee_avatar.as_deref(), 16, Some(name)), name));
    }
    if !issue.status.is_empty() {
        row.append(&status_pill(&issue.status, &issue.status_category, false).widget);
    }
    let chevron = icon("pan-end-symbolic", 12);
    chevron.add_css_class("sy-dim");
    row.append(&chevron);
    b.set_child(Some(&row));
    let (open, target) = (open.clone(), issue.clone());
    b.connect_clicked(move |_| open(target.clone()));
    let (url, key) = (issue.url.clone(), issue.key.clone());
    context_menu(&b, move || {
        let menu = Menu::ctx();
        let (url, key) = (url.clone(), key.clone());
        menu.item("Open in Jira", move || util::open_url(&url));
        menu.item("Copy Key", move || util::copy(&key));
        menu
    });
    b
}

fn family_section() -> (gtk::Box, gtk::Box) {
    let section = vbox(6);
    section.add_css_class("jira-family");
    let title = hbox(8);
    margins(&title, 0, 8, 0, 8);
    section.append(&title);
    (section, title)
}

fn issue_rows(issues: &[JiraIssue], open: &Rc<dyn Fn(JiraIssue)>) -> gtk::Box {
    let rows = vbox(0);
    for issue in issues {
        rows.append(&issue_button(issue, open));
    }
    rows
}

fn links_section(links: &[JiraIssueLink], open: &Rc<dyn Fn(JiraIssue)>) -> Option<gtk::Box> {
    if links.is_empty() {
        return None;
    }
    let (section, title) = family_section();
    title.append(&section_title("Linked work items", &["sy-text", "sy-small", "sy-bold"]));
    title.append(&label_with(&links.len().to_string(), &["sy-dim", "sy-small", "sy-meta-num"]));
    for group in jira::link_groups(links) {
        let relation = section_title(&group.title, &["sy-muted", "sy-small"]);
        margins(&relation, 4, 8, 0, 8);
        section.append(&relation);
        section.append(&issue_rows(&group.issues, open));
    }
    Some(section)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colors_follow_status_category_and_priority() {
        assert_eq!(status_color("done"), "green");
        assert_eq!(status_color("indeterminate"), "sky");
        assert_eq!(status_color("new"), "muted");
        assert_eq!(priority_color("Blocker"), "red");
        assert_eq!(priority_color("Major"), "coral");
        assert_eq!(priority_color("Medium"), "amber");
        assert_eq!(priority_color("Low"), "muted");
    }

    #[test]
    fn type_icons_match_issue_kind() {
        assert_eq!(type_icon(Some("Bug")).1, "red");
        assert_eq!(type_icon(Some("Epic")).1, "violet");
        assert_eq!(type_icon(Some("Story")).1, "green");
        assert_eq!(type_icon(Some("Sub-task")).0, "sy-checklist-symbolic");
        assert_eq!(type_icon(None).0, "sy-check-circle-symbolic");
    }

    fn part(text: &str, url: Option<&str>) -> TextPart {
        TextPart { text: text.into(), url: url.map(str::to_string) }
    }

    #[test]
    fn descriptions_are_escaped_before_drawing() {
        assert_eq!(link_markup(&[part("a <b> & snake_case", None)]), "a &lt;b&gt; &amp; snake_case");
        assert_eq!(
            link_markup(&[part("<i>x</i>", Some("https://a.example/?a=1&b=\"2\""))]),
            "<a href=\"https://a.example/?a=1&amp;b=&quot;2&quot;\" title=\"https://a.example/?a=1&amp;amp;b=&amp;quot;2&amp;quot;\">&lt;i&gt;x&lt;/i&gt;</a>"
        );
    }

    #[test]
    fn short_view_keeps_the_first_filled_lines() {
        let parts = [part("one\n\ntwo ", None), part("link", Some("https://a.example")), part("\nthree\nfour", None)];
        assert_eq!(visible_text(&first_lines(&parts, 2)), "one\n\ntwo link…");
        assert_eq!(visible_text(&first_lines(&parts, 3)), "one\n\ntwo link\nthree…");
        assert_eq!(first_lines(&parts, 4), parts);
    }

    #[test]
    fn subtasks_with_a_translated_type_keep_their_icon() {
        let issue = JiraIssue { kind: Some("Подзадача".into()), is_subtask: true, ..Default::default() };
        assert_eq!(issue_icon(&issue).0, "sy-checklist-symbolic");
        assert_eq!(issue_icon(&JiraIssue::default()).0, "sy-check-circle-symbolic");
    }

    #[test]
    fn drawn_text_is_capped_between_characters() {
        let parts = vec![part("жжж", None), part("ссылка", Some("https://a.example")), part("end", None)];
        assert_eq!(cap(parts.clone(), 12), parts);
        assert_eq!(cap(parts.clone(), 6), vec![part("жжж", None), part("сс", Some("https://a.example")), part("…", None)]);
        assert_eq!(link_markup(&cap(parts.clone(), 6)), "жжж<a href=\"https://a.example\" title=\"https://a.example\">сс</a>…");
        assert_eq!(cap(parts, 4), vec![part("жжж", None), part("…", None)]);
        let long = cap(jira::text_parts(&"é&<".repeat(40_000)), DESCRIPTION_LIMIT);
        assert_eq!(visible_text(&long).chars().count(), 20_000);
        assert!(visible_text(&long).ends_with('…'));
    }

    #[test]
    fn status_menu_shows_why_the_list_is_missing() {
        assert_eq!(menu_note(&Err("Couldn’t reach acme_site.atlassian.net. Check your connection and try again.".into())).as_deref(), Some("Couldn’t reach acme__site.atlassian.net.\nCheck your connection and try again."));
        assert_eq!(menu_note(&Ok(vec![])).as_deref(), Some("No transitions available"));
        assert_eq!(menu_note(&Ok(vec![JiraTransition { id: "1".into(), name: "Done".into(), to: "Done".into(), to_category: "done".into(), ..Default::default() }])), None);
    }
}
