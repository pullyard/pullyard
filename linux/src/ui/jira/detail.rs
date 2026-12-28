use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::glib;

use super::{copy_button, description_view, error_line, family_section, flow, focus_name, focus_named, issue_head, issue_rows, links_section, meta, named_focus, open_in_jira_button, parent_button, section_title, status_menu};
use super::layout::PreferredWidth;
use crate::jira::{self, Detail, JiraIssue, Phase, StatusChange, Trail, TrailItem};
use crate::ui::widgets::*;
use crate::{app, rt, util};

const WIDTH: i32 = 920;

thread_local! {
    static OPEN: RefCell<Vec<Weak<Window>>> = const { RefCell::new(Vec::new()) };
}

struct Slot {
    widget: gtk::Box,
    shown: RefCell<String>,
}

impl Slot {
    fn new() -> Self {
        let widget = vbox(14);
        widget.set_visible(false);
        Slot { widget, shown: RefCell::new(String::new()) }
    }

    fn show(&self, signature: String, build: impl FnOnce(&gtk::Box)) {
        if *self.shown.borrow() == signature {
            return;
        }
        *self.shown.borrow_mut() = signature;
        clear(&self.widget);
        build(&self.widget);
        self.widget.set_visible(self.widget.first_child().is_some());
    }

    fn empty(&self) {
        self.show(String::new(), |_| {});
    }
}

struct Page {
    step: u64,
    page: adw::NavigationPage,
    header: adw::HeaderBar,
    scroll: gtk::ScrolledWindow,
    parent: Slot,
    head: Slot,
    body: Slot,
    children: Slot,
    links: Slot,
    footer: Slot,
    show_error: Rc<dyn Fn(Option<String>)>,
    expanded: Rc<Cell<bool>>,
}

struct Window {
    dialog: adw::Dialog,
    nav: adw::NavigationView,
    trail: RefCell<Trail>,
    pages: RefCell<Vec<Rc<Page>>>,
    on_change: Rc<dyn Fn(&StatusChange)>,
}

pub fn is_open() -> bool {
    OPEN.with(|o| o.borrow().iter().any(|w| w.strong_count() > 0))
}

pub fn close_open() {
    let open: Vec<Rc<Window>> = OPEN.with(|o| o.take()).iter().filter_map(Weak::upgrade).collect();
    for window in open {
        window.dialog.set_child(None::<&gtk::Widget>);
        window.dialog.force_close();
    }
}

pub(super) fn open(issue: JiraIssue, preferred: Option<String>, complete: bool, on_change: Rc<dyn Fn(&StatusChange)>, on_closed: Box<dyn Fn()>) {
    let already = OPEN.with(|o| o.borrow().iter().filter_map(Weak::upgrade).any(|w| w.trail.borrow().shows(&issue.url)));
    if already {
        return;
    }
    let dialog = adw::Dialog::new();
    dialog.set_title(&issue.key);
    dialog.set_follows_content_size(true);
    let nav = adw::NavigationView::new();
    dialog.set_child(Some(&nav));
    let me = Rc::new(Window { dialog: dialog.clone(), nav, trail: RefCell::new(Trail::default()), pages: RefCell::new(vec![]), on_change });
    let weak = Rc::downgrade(&me);
    me.nav.connect_popped(move |_, page| {
        if let Some(me) = weak.upgrade() {
            me.forget(page);
            me.settle();
        }
    });
    me.show(issue, preferred, complete);
    OPEN.with(|o| o.borrow_mut().push(Rc::downgrade(&me)));
    app::sync_actions();
    let held = RefCell::new(Some(me.clone()));
    dialog.connect_closed(move |_| {
        let Some(me) = held.take() else { return };
        OPEN.with(|o| o.borrow_mut().retain(|w| w.strong_count() > 0 && !std::ptr::eq(w.as_ptr(), Rc::as_ptr(&me))));
        app::sync_actions();
        on_closed();
        glib::idle_add_local_once(move || drop(me));
    });
    let parent = app::main_window();
    dialog.present(parent.as_ref());
    me.settle();
}

fn header_button(widget: &gtk::Widget, back: bool) -> Option<gtk::Button> {
    if !widget.is_mapped() || (back && widget.is::<gtk::Button>()) {
        return None;
    }
    if let Some(b) = widget.downcast_ref::<gtk::Button>() {
        return Some(b.clone());
    }
    let inside = back && widget.type_().name() != "AdwBackButton";
    let mut child = widget.first_child();
    while let Some(c) = child {
        if let Some(b) = header_button(&c, inside) {
            return Some(b);
        }
        child = c.next_sibling();
    }
    None
}

impl Page {
    fn focus_header(&self) {
        let header = self.header.upcast_ref::<gtk::Widget>();
        if let Some(b) = header_button(header, true).or_else(|| header_button(header, false)) {
            let mut blocked = b.parent();
            while let Some(w) = blocked.filter(|w| w != header) {
                w.set_can_focus(true);
                blocked = w.parent();
            }
            b.set_can_focus(true);
            b.set_focusable(true);
            b.grab_focus();
        }
    }

    fn has_focus(&self) -> bool {
        self.page.root().and_then(|r| r.focus()).is_some_and(|f| f.is_ancestor(&self.page))
    }
}

impl Window {
    fn visible(&self) -> Option<Rc<Page>> {
        let page = self.nav.visible_page()?;
        self.pages.borrow().iter().find(|p| p.page == page).cloned()
    }

    fn forget(&self, page: &adw::NavigationPage) {
        let gone: Vec<Rc<Page>> = {
            let mut pages = self.pages.borrow_mut();
            let (gone, kept) = pages.drain(..).partition(|p| p.page == *page);
            *pages = kept;
            gone
        };
        for page in &gone {
            self.trail.borrow_mut().leave(page.step);
        }
    }

    fn settle(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        glib::idle_add_local_once(move || {
            let Some(me) = weak.upgrade() else { return };
            let Some(page) = me.visible() else { return };
            me.dialog.set_title(&page.page.title());
            page.scroll.vadjustment().set_value(0.0);
            page.focus_header();
        });
    }

    fn opener(self: &Rc<Self>) -> Rc<dyn Fn(JiraIssue)> {
        let weak = Rc::downgrade(self);
        Rc::new(move |issue: JiraIssue| {
            if let Some(me) = weak.upgrade() {
                me.go(issue);
            }
        })
    }

    fn go(self: &Rc<Self>, issue: JiraIssue) {
        if self.trail.borrow().shows(&issue.url) {
            return;
        }
        let from = self.trail.borrow().current().and_then(|i| i.issue.connection_id.clone());
        self.show(issue, from, false);
        self.settle();
    }

    fn follow(self: &Rc<Self>, url: &str) {
        match jira::link_target(url, &jira::connections()) {
            Some(target) => self.go(jira::placeholder(&target)),
            None => util::open_url(url),
        }
    }

    fn show(self: &Rc<Self>, issue: JiraIssue, preferred: Option<String>, complete: bool) {
        let address = issue.url.clone();
        let (step, start) = self.trail.borrow_mut().open(issue, preferred, complete);
        let page = self.page(step);
        self.pages.borrow_mut().push(page.clone());
        if start {
            self.load(&address);
        } else {
            self.render_all(&address);
        }
        self.nav.push(&page.page);
    }

    fn load(self: &Rc<Self>, address: &str) {
        let Some(load) = self.trail.borrow_mut().begin(address) else { return };
        if jira::candidates(&load.issue, load.preferred.as_deref(), &jira::connections()).is_empty() {
            self.loaded(address, load.id, Detail::NoAccess { site_connected: false });
            return;
        }
        self.render_all(address);
        let (weak, address) = (Rc::downgrade(self), address.to_string());
        rt::spawn_local(async move {
            let detail = jira::load_detail(load.issue, load.preferred).await;
            if let Some(me) = weak.upgrade() {
                me.loaded(&address, load.id, detail);
            }
        });
    }

    fn loaded(self: &Rc<Self>, address: &str, load: u64, detail: Detail) {
        let Some(phase) = self.trail.borrow_mut().finish(address, load, detail) else { return };
        if phase == Phase::Loaded {
            self.load_children(address);
            return;
        }
        self.render_all(address);
        if let Phase::Failed(message) = phase {
            if let Some(page) = self.visible().filter(|_| self.trail.borrow().shows(address)) {
                page.page.upcast_ref::<gtk::Widget>().announce(&message, gtk::AccessibleAnnouncementPriority::Medium);
            }
        }
    }

    fn load_children(self: &Rc<Self>, address: &str) {
        let Some(load) = self.trail.borrow_mut().begin_children(address) else { return };
        self.render_all(address);
        let (weak, address) = (Rc::downgrade(self), address.to_string());
        rt::spawn_local(async move {
            let children = jira::load_children(load.issue).await;
            let Some(me) = weak.upgrade() else { return };
            let current = me.trail.borrow_mut().finish_children(&address, load.id, children);
            if current {
                me.render_all(&address);
            }
        });
    }

    fn status_changed(self: &Rc<Self>, address: &str, change: &StatusChange) {
        let first = self.trail.borrow_mut().status_changed(address, change);
        let pages = self.pages.borrow().clone();
        for page in &pages {
            self.render(page);
        }
        if first {
            self.load_children(address);
        }
    }

    fn page(&self, step: u64) -> Rc<Page> {
        let content = vbox(14);
        pad(&content, 18);
        let (error_row, show_error) = error_line();
        let (parent, head, body, children, links, footer) = (Slot::new(), Slot::new(), Slot::new(), Slot::new(), Slot::new(), Slot::new());
        content.append(&parent.widget);
        content.append(&head.widget);
        content.append(&error_row);
        content.append(&body.widget);
        content.append(&children.widget);
        content.append(&links.widget);
        let scroll = scrolled(&content);
        scroll.set_propagate_natural_height(true);
        let toolbar = adw::ToolbarView::new();
        let header = adw::HeaderBar::new();
        toolbar.add_top_bar(&header);
        let column = vbox(0);
        column.append(&scroll);
        column.append(&footer.widget);
        toolbar.set_content(Some(&column));
        let sized = hbox(0);
        sized.set_layout_manager(Some(PreferredWidth::new(WIDTH)));
        sized.append(&toolbar);
        let key = self.trail.borrow().item(step).map(|i| i.issue.key.clone()).unwrap_or_default();
        let page = Rc::new(Page {
            step,
            page: adw::NavigationPage::new(&sized, &key),
            header,
            scroll,
            parent,
            head,
            body,
            children,
            links,
            footer,
            show_error,
            expanded: Rc::new(Cell::new(false)),
        });
        let weak = Rc::downgrade(&page);
        page.page.connect_shown(move |_| {
            if let Some(page) = weak.upgrade().filter(|p| !p.has_focus()) {
                page.focus_header();
            }
        });
        let weak = Rc::downgrade(&page);
        page.header.connect_map(move |_| {
            if let Some(page) = weak.upgrade().filter(|p| !p.has_focus()) {
                page.focus_header();
            }
        });
        page
    }

    fn render_all(self: &Rc<Self>, address: &str) {
        let pages: Vec<Rc<Page>> = {
            let trail = self.trail.borrow();
            let address = trail.resolve(address);
            self.pages.borrow().iter().filter(|p| trail.address(p.step) == Some(address.as_str())).cloned().collect()
        };
        for page in &pages {
            self.render(page);
        }
    }

    fn render(self: &Rc<Self>, page: &Page) {
        let Some(item) = self.trail.borrow().item(page.step).cloned() else { return };
        let had_focus = page.has_focus();
        let focus = named_focus(&page.page);
        page.page.set_title(&item.issue.key);
        if self.nav.visible_page().as_ref() == Some(&page.page) {
            self.dialog.set_title(&item.issue.key);
        }
        match item.phase {
            Phase::NoAccess { site_connected } => self.render_no_access(page, &item.issue, site_connected),
            _ => self.render_issue(page, &item),
        }
        if had_focus && !page.has_focus() && !focus.is_some_and(|name| focus_named(&page.page, &name)) {
            page.focus_header();
        }
    }

    fn render_no_access(self: &Rc<Self>, page: &Page, issue: &JiraIssue, site_connected: bool) {
        for slot in [&page.parent, &page.head, &page.children, &page.links, &page.footer] {
            slot.empty();
        }
        (page.show_error)(None);
        let dialog = self.dialog.downgrade();
        page.body.show(format!("no access|{}|{site_connected}", issue.url), |b| {
            b.append(&no_access(issue, site_connected, move || {
                if let Some(d) = dialog.upgrade() {
                    d.close();
                }
            }));
        });
    }

    fn render_issue(self: &Rc<Self>, page: &Page, item: &TrailItem) {
        let issue = &item.issue;
        let open = self.opener();
        let parent = jira::parent_of(issue);
        page.parent.show(parent.map(|p| format!("{}|{}|{:?}|{}", p.url, p.summary, p.kind, p.is_subtask)).unwrap_or_default(), |b| {
            if let Some(parent) = parent_button(issue, &open) {
                b.append(&parent);
            }
        });
        let head = format!("{}|{:?}|{}|{}|{:?}|{}", issue.url, issue.kind, issue.status, issue.status_category, issue.connection_id, issue.is_subtask);
        page.head.show(head, |b| {
            if issue.kind.is_none() && issue.status.is_empty() {
                return;
            }
            let row = issue_head(issue, false);
            if !issue.status.is_empty() {
                row.append(&status_menu(issue, page.show_error.clone(), self.mover(&issue.url)));
            }
            b.append(&row);
        });
        self.render_body(page, item);
        let settled = item.phase != Phase::Loading;
        if settled {
            self.render_children(page, item);
        } else {
            page.children.empty();
        }
        if settled && !issue.links.is_empty() {
            page.links.show(format!("{:?}", issue.links), |b| {
                if let Some(links) = links_section(&issue.links, &open) {
                    b.append(&links);
                }
            });
        } else {
            page.links.empty();
        }
        page.footer.show(issue.url.clone(), |b| {
            let buttons = flow();
            buttons.append(&open_in_jira_button(&issue.url));
            buttons.append(&copy_button("Copy link", &issue.url));
            buttons.append(&tooltip(copy_button(&format!("Copy {}", issue.key), &issue.key), "Copy the work item key"));
            margins(&buttons, 0, 18, 14, 18);
            b.append(&line());
            b.append(&buttons);
        });
    }

    fn mover(self: &Rc<Self>, address: &str) -> Rc<dyn Fn(StatusChange)> {
        let (weak, address, on_change) = (Rc::downgrade(self), address.to_string(), self.on_change.clone());
        Rc::new(move |change: StatusChange| {
            if let Some(me) = weak.upgrade() {
                me.status_changed(&address, &change);
            }
            on_change(&change);
        })
    }

    fn render_body(self: &Rc<Self>, page: &Page, item: &TrailItem) {
        let issue = &item.issue;
        let facts = (&issue.summary, &issue.description, &issue.assignee, &issue.assignee_avatar, &issue.reporter, &issue.priority, &issue.updated);
        page.body.show(format!("{:?}|{}|{facts:?}", item.phase, item.complete), |b| {
            if !issue.summary.is_empty() {
                b.append(&selectable(wrap_label(&issue.summary, &["sy-text", "jira-summary"])));
            }
            if item.phase == Phase::Loading {
                b.append(&loading_details());
                return;
            }
            if item.complete {
                b.append(&meta(issue));
            }
            if !issue.description.is_empty() {
                let expanded = page.expanded.clone();
                let weak = Rc::downgrade(self);
                let on_link = move |url: &str| {
                    if let Some(me) = weak.upgrade() {
                        me.follow(url);
                    }
                };
                b.append(&description_view(issue, page.expanded.get(), move |open| expanded.set(open), on_link));
            }
            if let Phase::Failed(message) = &item.phase {
                let (weak, address) = (Rc::downgrade(self), issue.url.clone());
                b.append(&retry_line(message, &focus_name("retry", &issue.url), move || {
                    if let Some(me) = weak.upgrade() {
                        me.load(&address);
                    }
                }));
            }
        });
    }

    fn render_children(self: &Rc<Self>, page: &Page, item: &TrailItem) {
        let (issues, truncated, failed) = match &item.children {
            Some(c) => (c.issues.clone(), c.truncated, c.failed),
            None => (jira::merge_children(vec![], &item.issue.subtasks), false, false),
        };
        if issues.is_empty() && !failed {
            page.children.empty();
            return;
        }
        page.children.show(format!("{truncated}|{failed}|{issues:?}"), |b| {
            let (section, title) = family_section();
            title.set_visible(!issues.is_empty());
            if !issues.is_empty() {
                title.append(&section_title(if jira::only_subtasks(&issues) { "Subtasks" } else { "Child work items" }, &["sy-dim", "sy-small", "sy-bold"]));
                title.append(&spacer());
                let (done, total) = (jira::done_count(&issues), issues.len());
                let text = format!("{done} of {total} done");
                title.append(&ellipsized(&text, &["sy-muted", "sy-small", "sy-meta-num"]));
                title.append(&progress(done as f64 / total as f64, &text));
                section.append(&issue_rows(&issues, &self.opener()));
            }
            if truncated {
                let note = wrap_label(&format!("Showing the first {} child work items.", issues.len()), &["sy-muted", "sy-small"]);
                margins(&note, 0, 8, 0, 8);
                section.append(&note);
            }
            if failed {
                let (weak, address) = (Rc::downgrade(self), item.issue.url.clone());
                let line = retry_line("Couldn’t load all child work items.", &focus_name("retry-children", &item.issue.url), move || {
                    if let Some(me) = weak.upgrade() {
                        me.load_children(&address);
                    }
                });
                margins(&line, 0, 8, 0, 8);
                section.append(&line);
            }
            b.append(&section);
        });
    }
}

fn progress(fraction: f64, text: &str) -> gtk::ProgressBar {
    let bar = gtk::ProgressBar::new();
    bar.add_css_class("jira-progress");
    bar.set_fraction(fraction);
    bar.set_size_request(120, -1);
    bar.set_valign(gtk::Align::Center);
    set_label(&bar, text);
    bar
}

fn retry_line(message: &str, name: &str, retry: impl Fn() + 'static) -> gtk::Box {
    let row = hbox(8);
    let warn = colored_icon("sy-attention-symbolic", 12, "red");
    warn.set_valign(gtk::Align::Center);
    row.append(&warn);
    let text = selectable(wrap_label(message, &["fg-red", "sy-small"]));
    text.set_hexpand(true);
    row.append(&text);
    let again = button("Try again");
    again.set_valign(gtk::Align::Center);
    again.set_widget_name(name);
    again.connect_clicked(move |_| retry());
    row.append(&again);
    row
}

fn loading_details() -> gtk::Box {
    let b = vbox(10);
    b.add_css_class("jira-desc");
    b.set_accessible_role(gtk::AccessibleRole::Img);
    set_label(&b, "Loading work item details");
    b.update_state(&[gtk::accessible::State::Busy(true)]);
    for inset in [0, 40, 160] {
        let bar = hbox(0);
        bar.add_css_class("shimmer");
        bar.set_size_request(-1, 14);
        bar.set_hexpand(true);
        bar.set_margin_end(inset);
        b.append(&bar);
    }
    b
}

fn no_access(issue: &JiraIssue, site_connected: bool, close: impl Fn() + 'static) -> gtk::Box {
    let b = vbox(12);
    b.add_css_class("sy-status");
    b.set_valign(gtk::Align::Center);
    b.set_vexpand(true);
    margins(&b, 24, 0, 24, 0);
    let tile = icon_tile("sy-lock-symbolic", "muted", 44);
    decorative(&tile);
    b.append(&tile);
    let texts = vbox(4);
    let title = wrap_label(&format!("You don’t have access to {}", issue.key), &["sy-status-title"]);
    title.set_accessible_role(gtk::AccessibleRole::Heading);
    let host = issue.host();
    let message = if site_connected {
        format!("Your Jira account on {host} can’t view this work item, or it no longer exists.")
    } else {
        format!("{host} isn’t one of your connected Jira sites. You can add it in Settings → Jira.")
    };
    let message = wrap_label(&message, &["sy-status-message"]);
    for l in [&title, &message] {
        l.set_xalign(0.5);
        l.set_justify(gtk::Justification::Center);
        l.set_max_width_chars(48);
        texts.append(l);
    }
    b.append(&texts);
    let buttons = hbox(8);
    buttons.set_halign(gtk::Align::Center);
    buttons.append(&open_in_jira_button(&issue.url));
    let done = button("Close");
    done.connect_clicked(move |_| close());
    buttons.append(&done);
    b.append(&buttons);
    b
}
