use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::glib;

use super::{copy_button, description_view, error_line, family_section, flow, focus_name, focus_named, issue_head, issue_rows, links_section, named_focus, open_in_jira_button, parent_button, section_title, status_menu};
use super::describe::{ask_discard, Editor, Handlers};
use super::fields::{Change, Field, Fields};
use super::implement::ImplementForm;
use super::layout::PreferredWidth;
use crate::jira::{self, Detail, EditInfo, JiraIssue, Moved, Saved, Phase, StatusChange, Trail, TrailItem};
use crate::ui::widgets::*;
use crate::{app, rt, util};

const WIDTH: i32 = 920;

thread_local! {
    static OPEN: RefCell<Vec<Weak<Window>>> = const { RefCell::new(Vec::new()) };
}

pub(super) struct Slot {
    pub widget: gtk::Box,
    shown: RefCell<String>,
}

impl Slot {
    pub fn new() -> Self {
        let widget = vbox(14);
        widget.set_visible(false);
        Slot { widget, shown: RefCell::new(String::new()) }
    }

    pub fn show(&self, signature: String, build: impl FnOnce(&gtk::Box)) {
        if *self.shown.borrow() == signature {
            return;
        }
        *self.shown.borrow_mut() = signature;
        clear(&self.widget);
        build(&self.widget);
        self.widget.set_visible(self.widget.first_child().is_some());
    }

    pub fn signature(&self) -> String {
        self.shown.borrow().clone()
    }

    pub fn empty(&self) {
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
    summary: Slot,
    fields: Slot,
    info: Slot,
    body: Slot,
    problem: Slot,
    children: Slot,
    links: Slot,
    footer: Slot,
    show_error: Rc<dyn Fn(Option<String>)>,
    expanded: Rc<Cell<bool>>,
    back: gtk::Button,
    editor: RefCell<Option<Rc<Editor>>>,
}

struct Window {
    dialog: adw::Dialog,
    nav: adw::NavigationView,
    trail: RefCell<Trail>,
    pages: RefCell<Vec<Rc<Page>>>,
    infos: RefCell<HashMap<String, Rc<EditInfo>>>,
    info_errors: RefCell<HashMap<String, String>>,
    asks: RefCell<HashMap<String, u64>>,
    saving: RefCell<HashMap<String, Field>>,
    implement: RefCell<Option<Rc<ImplementForm>>>,
    wants_implement: Cell<bool>,
    offers_implement: bool,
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

fn windows() -> Vec<Rc<Window>> {
    OPEN.with(|o| o.borrow().iter().filter_map(Weak::upgrade).collect())
}

pub(super) fn status_changed(change: &StatusChange) {
    for window in windows() {
        window.status_changed(&change.before, change);
    }
}

pub(super) fn lock_changed(address: &str) {
    for window in windows() {
        window.render_all(address);
    }
}

pub(super) fn saves_field(address: &str) -> bool {
    windows().iter().any(|w| w.saving.borrow().contains_key(address))
}

pub(crate) fn open_implement(issue: JiraIssue) {
    let address = issue.url.clone();
    let back = address.clone();
    open(
        issue,
        None,
        true,
        true,
        Box::new(move || {
            if let Some(board) = super::board::current() {
                board.focus_card(&back);
            }
        }),
    );
    if let Some(window) = windows().into_iter().find(|w| w.trail.borrow().shows(&address)) {
        window.wants_implement.set(true);
        window.implement_if_ready();
    }
}

pub(crate) fn edit_description() {
    if let Some((window, page)) = windows().last().and_then(|w| Some((w.clone(), w.visible()?))) {
        window.edit(&page);
    }
}

pub(super) fn open(issue: JiraIssue, preferred: Option<String>, complete: bool, implement: bool, on_closed: Box<dyn Fn()>) {
    super::listen();
    let already = OPEN.with(|o| o.borrow().iter().filter_map(Weak::upgrade).any(|w| w.trail.borrow().shows(&issue.url)));
    if already {
        return;
    }
    let dialog = adw::Dialog::new();
    dialog.set_title(&issue.key);
    dialog.set_follows_content_size(true);
    let nav = adw::NavigationView::new();
    dialog.set_child(Some(&nav));
    let me = Rc::new(Window { dialog: dialog.clone(), nav, trail: RefCell::new(Trail::default()), pages: RefCell::new(vec![]), infos: RefCell::default(), info_errors: RefCell::default(), asks: RefCell::default(), saving: RefCell::default(), implement: RefCell::default(), wants_implement: Cell::new(false), offers_implement: implement });
    let weak = Rc::downgrade(&me);
    me.nav.connect_popped(move |_, page| {
        if let Some(me) = weak.upgrade() {
            me.forget(page);
            me.guard();
            me.settle();
        }
    });
    let weak = Rc::downgrade(&me);
    dialog.connect_close_attempt(move |dialog| {
        if weak.upgrade().is_some_and(|me| me.pages.borrow().iter().any(|p| p.is_saving())) {
            return;
        }
        let (closing, weak) = (dialog.downgrade(), weak.clone());
        ask_discard(dialog, move || {
            if let Some(form) = weak.upgrade().and_then(|me| me.implement.borrow().clone()) {
                form.abandon();
            }
            if let Some(d) = closing.upgrade() {
                d.force_close();
            }
        });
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

    fn is_dirty(&self) -> bool {
        self.editor.borrow().as_ref().is_some_and(|e| e.is_dirty())
    }

    fn is_saving(&self) -> bool {
        self.editor.borrow().as_ref().is_some_and(|e| e.is_saving())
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
        self.wants_implement.set(false);
        for page in &gone {
            self.trail.borrow_mut().leave(page.step);
        }
    }

    fn guard(&self) {
        let pages = self.pages.borrow();
        for (i, page) in pages.iter().enumerate() {
            let dirty = page.is_dirty();
            page.page.set_can_pop(!dirty);
            page.back.set_visible(dirty && i > 0);
        }
        self.dialog.set_can_close(!pages.iter().any(|p| p.is_dirty()) && !self.prompt_edited());
    }

    fn prompt_edited(&self) -> bool {
        self.implement.borrow().as_ref().is_some_and(|f| f.is_edited())
    }

    fn discard_drafts(self: &Rc<Self>) {
        let pages: Vec<Rc<Page>> = self.pages.borrow().iter().filter(|p| p.is_dirty()).cloned().collect();
        for page in &pages {
            page.editor.take();
            self.render(page);
        }
        self.guard();
    }

    fn step_back(self: &Rc<Self>, page: &Rc<Page>) {
        if page.is_saving() {
            return;
        }
        let (weak, page) = (Rc::downgrade(self), Rc::downgrade(page));
        ask_discard(&self.dialog, move || {
            let (Some(me), Some(page)) = (weak.upgrade(), page.upgrade()) else { return };
            page.editor.take();
            me.guard();
            me.nav.pop();
        });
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
        self.wants_implement.set(false);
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
            self.load_info(address);
            self.implement_if_ready();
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

    fn load_info(self: &Rc<Self>, address: &str) {
        let address = self.trail.borrow().resolve(address);
        let Some(issue) = self.issue(&address) else { return };
        let ask = {
            let mut asks = self.asks.borrow_mut();
            let ask = asks.entry(address.clone()).or_default();
            *ask += 1;
            *ask
        };
        if self.info_errors.borrow_mut().remove(&address).is_some() {
            self.render_all(&address);
        }
        let weak = Rc::downgrade(self);
        rt::spawn_local(async move {
            let info = jira::edit_info(&issue).await;
            let Some(me) = weak.upgrade() else { return };
            if me.asks.borrow().get(&address) != Some(&ask) {
                return;
            }
            match info {
                Ok(info) => {
                    me.infos.borrow_mut().insert(address.clone(), Rc::new(info));
                }
                Err(text) => {
                    if let Some(page) = me.visible().filter(|p| me.trail.borrow().address(p.step) == Some(address.as_str())) {
                        page.page.upcast_ref::<gtk::Widget>().announce(&text, gtk::AccessibleAnnouncementPriority::Medium);
                    }
                    me.info_errors.borrow_mut().insert(address.clone(), text);
                }
            }
            me.render_all(&address);
        });
    }

    fn issue(&self, address: &str) -> Option<JiraIssue> {
        let trail = self.trail.borrow();
        let address = trail.resolve(address);
        let step = self.pages.borrow().iter().map(|p| p.step).find(|s| trail.address(*s) == Some(address.as_str()))?;
        trail.item(step).map(|i| i.issue.clone())
    }

    fn save_field(self: &Rc<Self>, page: &Rc<Page>, issue: &JiraIssue, change: Change) {
        let address = issue.url.clone();
        let Some(info) = self.infos.borrow().get(&address).cloned() else { return };
        if jira::is_moving(&address) || self.saving.borrow().contains_key(&address) {
            return;
        }
        (page.show_error)(None);
        self.saving.borrow_mut().insert(address.clone(), change.field());
        self.render_all(&address);
        let (me, page, issue) = (self.clone(), page.clone(), issue.clone());
        rt::spawn_local(async move {
            let error = match &change {
                Change::Edit(edit) => match jira::save_field(&issue, edit.clone(), &info).await {
                    Saved::Done(_) => Ok(()),
                    Saved::Failed(text) | Saved::Conflict(text) => Err(Some(text)),
                    Saved::Busy => Err(None),
                },
                Change::Sprint(sprint) => match jira::set_sprint(&issue, sprint.clone()).await {
                    Moved::Done(_) => Ok(()),
                    Moved::Refused(text) => Err(Some(text)),
                    _ => Err(None),
                },
            };
            me.saving.borrow_mut().remove(&address);
            if error.is_ok() {
                me.infos.borrow_mut().insert(address.clone(), Rc::new(change.note(&info)));
                me.load_info(&address);
            }
            super::show_moving(&address);
            me.render_all(&address);
            match error {
                Ok(()) => page.page.upcast_ref::<gtk::Widget>().announce(&format!("{} saved", change.field().title()), gtk::AccessibleAnnouncementPriority::Medium),
                Err(Some(text)) => (page.show_error)(Some(text)),
                Err(None) => {}
            }
        });
    }

    fn edit(self: &Rc<Self>, page: &Rc<Page>) {
        let Some(item) = self.trail.borrow().item(page.step).cloned() else { return };
        let Some(info) = self.infos.borrow().get(&item.issue.url).cloned().filter(|i| i.rules.description) else { return };
        if page.editor.borrow().is_some() || jira::is_moving(&item.issue.url) {
            return;
        }
        let (me, for_save, for_cancel) = (Rc::downgrade(self), Rc::downgrade(self), Rc::downgrade(self));
        let (save_page, cancel_page) = (Rc::downgrade(page), Rc::downgrade(page));
        let on = Handlers {
            changed: Box::new(move || {
                if let Some(me) = me.upgrade() {
                    me.guard();
                }
            }),
            save: Rc::new(move |overwrite| {
                if let (Some(me), Some(page)) = (for_save.upgrade(), save_page.upgrade()) {
                    me.save_description(&page, overwrite);
                }
            }),
            cancel: Box::new(move || {
                if let (Some(me), Some(page)) = (for_cancel.upgrade(), cancel_page.upgrade()) {
                    me.end_edit(&page);
                }
            }),
        };
        let editor = Editor::new(&item.issue.host(), &info.description, on);
        *page.editor.borrow_mut() = Some(editor.clone());
        self.render(page);
        editor.focus();
    }

    fn end_edit(self: &Rc<Self>, page: &Rc<Page>) {
        page.editor.take();
        self.guard();
        self.render(page);
        let address = self.trail.borrow().address(page.step).map(str::to_string);
        if let Some(address) = address {
            focus_named(&page.page, &focus_name("describe", &address));
        }
    }

    fn save_description(self: &Rc<Self>, page: &Rc<Page>, overwrite: bool) {
        let Some(editor) = page.editor.borrow().clone().filter(|e| !e.is_saving()) else { return };
        let Some(issue) = self.trail.borrow().item(page.step).map(|i| i.issue.clone()) else { return };
        let Some(info) = self.infos.borrow().get(&issue.url).cloned() else { return };
        editor.set_saving(true);
        self.guard();
        let (me, page) = (self.clone(), page.clone());
        rt::spawn_local(async move {
            let text = editor.text();
            let saved = jira::save_description(&issue, &editor.started, &text, &info, overwrite).await;
            editor.set_saving(false);
            let gone = !editor.widget.is_mapped();
            match saved {
                Saved::Done(_) => {
                    let address = me.trail.borrow().resolve(&issue.url);
                    me.infos.borrow_mut().insert(address.clone(), Rc::new(EditInfo { description: text, ..(*info).clone() }));
                    me.end_edit(&page);
                    me.load_info(&address);
                }
                Saved::Conflict(_) if gone => app::toast_error(super::describe::CONFLICT),
                Saved::Conflict(_) => {
                    let (me, page) = (Rc::downgrade(&me), Rc::downgrade(&page));
                    editor.conflict(move || {
                        if let (Some(me), Some(page)) = (me.upgrade(), page.upgrade()) {
                            me.save_description(&page, true);
                        }
                    });
                }
                Saved::Failed(text) if gone => app::toast_error(&text),
                Saved::Failed(text) => editor.fail(Some(&text)),
                Saved::Busy => editor.fail(Some("This work item is being saved. Try again in a moment.")),
            }
            me.guard();
            if page.editor.borrow().is_some() {
                me.wants_implement.set(false);
            } else {
                me.implement_if_ready();
            }
        });
    }

    fn implement_if_ready(self: &Rc<Self>) {
        if !self.wants_implement.get() || self.pages.borrow().iter().any(|p| p.is_saving()) {
            return;
        }
        let Some(item) = self.trail.borrow().current().cloned().filter(|i| i.phase == Phase::Loaded) else { return };
        self.wants_implement.set(false);
        let known = self.implement.borrow().clone();
        let same = known.as_ref().is_some_and(|f| f.address() == item.issue.url);
        let drafts = self.pages.borrow().iter().any(|p| p.is_dirty());
        if drafts || (!same && self.prompt_edited()) {
            let weak = Rc::downgrade(self);
            return ask_discard(&self.dialog, move || {
                let Some(me) = weak.upgrade() else { return };
                if !same {
                    me.drop_form();
                }
                me.discard_drafts();
                me.show_implement(item.issue.clone());
            });
        }
        self.show_implement(item.issue);
    }

    fn drop_form(&self) {
        if let Some(form) = self.implement.take() {
            form.abandon();
            self.nav.remove(&form.page);
        }
    }

    fn show_implement(self: &Rc<Self>, issue: JiraIssue) {
        let known = self.implement.borrow().clone().filter(|f| f.address() == issue.url);
        let form = match known {
            Some(form) => {
                form.item_changed(&issue, &issue.url);
                form
            }
            None => {
                self.drop_form();
                let (weak, dialog) = (Rc::downgrade(self), self.dialog.downgrade());
                let changed = move || {
                    if let Some(me) = weak.upgrade() {
                        me.guard();
                    }
                };
                let form = ImplementForm::new(issue, changed, move || {
                    if let Some(d) = dialog.upgrade() {
                        d.force_close();
                    }
                });
                self.nav.add(&form.page);
                *self.implement.borrow_mut() = Some(form.clone());
                form
            }
        };
        self.dialog.set_title(&form.page.title());
        self.nav.push(&form.page);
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
        let now = self.trail.borrow().resolve(address);
        if self.issue(&now).is_some() && !self.saving.borrow().contains_key(&now) {
            self.load_info(&now);
        }
        let form = self.implement.borrow().clone();
        if let Some(form) = form.filter(|_| change.complete) {
            form.item_changed(&change.issue, &change.before);
        }
    }

    fn page(self: &Rc<Self>, step: u64) -> Rc<Page> {
        let content = vbox(14);
        content.add_css_class("jira-window");
        pad(&content, 18);
        let (error_row, show_error) = error_line();
        let (summary, fields, info, problem) = (Slot::new(), Slot::new(), Slot::new(), Slot::new());
        let (parent, head, body, children, links, footer) = (Slot::new(), Slot::new(), Slot::new(), Slot::new(), Slot::new(), Slot::new());
        content.append(&parent.widget);
        content.append(&head.widget);
        content.append(&error_row);
        content.append(&summary.widget);
        content.append(&fields.widget);
        content.append(&info.widget);
        content.append(&body.widget);
        content.append(&problem.widget);
        content.append(&children.widget);
        content.append(&links.widget);
        let scroll = scrolled(&content);
        scroll.set_propagate_natural_height(true);
        let toolbar = adw::ToolbarView::new();
        let header = adw::HeaderBar::new();
        let back = icon_button("go-previous-symbolic", "Back");
        back.set_visible(false);
        header.pack_start(&back);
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
            summary,
            fields,
            info,
            body,
            problem,
            children,
            links,
            footer,
            show_error,
            expanded: Rc::new(Cell::new(false)),
            back,
            editor: RefCell::default(),
        });
        let (window, weak) = (Rc::downgrade(self), Rc::downgrade(&page));
        page.back.connect_clicked(move |_| {
            if let (Some(window), Some(page)) = (window.upgrade(), weak.upgrade()) {
                window.step_back(&page);
            }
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

    fn render(self: &Rc<Self>, page: &Rc<Page>) {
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
        for slot in [&page.parent, &page.head, &page.summary, &page.fields, &page.info, &page.problem, &page.children, &page.links, &page.footer] {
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

    fn render_issue(self: &Rc<Self>, page: &Rc<Page>, item: &TrailItem) {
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
                row.append(&status_menu(issue, page.show_error.clone()));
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
        let ready = item.phase == Phase::Loaded;
        page.footer.show(format!("{}|{ready}", issue.url), |b| {
            let buttons = flow();
            let implement = icon_label_button("sy-sparkles-symbolic", "Implement with agent");
            implement.set_sensitive(ready);
            implement.set_widget_name(&focus_name("implement", &issue.url));
            let weak = Rc::downgrade(self);
            implement.connect_clicked(move |_| {
                if let Some(me) = weak.upgrade() {
                    me.wants_implement.set(true);
                    me.implement_if_ready();
                }
            });
            if self.offers_implement {
                buttons.append(&implement);
            }
            buttons.append(&open_in_jira_button(&issue.url));
            buttons.append(&copy_button("sy-link-symbolic", "Copy link", &issue.url));
            buttons.append(&tooltip(copy_button("edit-copy-symbolic", &format!("Copy {}", issue.key), &issue.key), "Copy the work item key"));
            margins(&buttons, 0, 18, 14, 18);
            b.append(&line());
            b.append(&buttons);
        });
    }

    fn fields(self: &Rc<Self>, page: &Rc<Page>, issue: &JiraIssue) -> Fields {
        let (weak, on, target) = (Rc::downgrade(self), Rc::downgrade(page), issue.clone());
        Fields {
            issue: issue.clone(),
            info: self.infos.borrow().get(&issue.url).cloned(),
            saving: self.saving.borrow().get(&issue.url).copied(),
            locked: jira::is_moving(&issue.url),
            save: Rc::new(move |change| {
                if let (Some(me), Some(page)) = (weak.upgrade(), on.upgrade()) {
                    me.save_field(&page, &target, change);
                }
            }),
        }
    }

    fn render_body(self: &Rc<Self>, page: &Rc<Page>, item: &TrailItem) {
        let issue = &item.issue;
        let loading = item.phase == Phase::Loading;
        page.summary.show(issue.summary.clone(), |b| b.append(&selectable(wrap_label(&issue.summary, &["sy-text", "jira-summary"]))));
        if item.complete && !loading {
            let mut fields = self.fields(page, issue);
            if item.phase != Phase::Loaded {
                fields.info = None;
            }
            page.fields.show(fields.signature(), |b| b.append(&fields.build()));
        } else {
            page.fields.empty();
        }
        let info_error = self.info_errors.borrow().get(&issue.url).cloned().filter(|_| item.phase == Phase::Loaded);
        page.info.show(info_error.clone().unwrap_or_default(), |b| {
            let Some(text) = &info_error else { return };
            let (weak, address) = (Rc::downgrade(self), issue.url.clone());
            b.append(&retry_line(text, &focus_name("retry-info", &issue.url), move || {
                if let Some(me) = weak.upgrade() {
                    me.load_info(&address);
                }
            }));
        });
        self.render_description(page, item, loading);
        match &item.phase {
            Phase::Failed(message) => page.problem.show(message.clone(), |b| {
                let (weak, address) = (Rc::downgrade(self), issue.url.clone());
                b.append(&retry_line(message, &focus_name("retry", &issue.url), move || {
                    if let Some(me) = weak.upgrade() {
                        me.load(&address);
                    }
                }));
            }),
            _ => page.problem.empty(),
        }
    }

    fn render_description(self: &Rc<Self>, page: &Rc<Page>, item: &TrailItem, loading: bool) {
        let issue = &item.issue;
        if let Some(editor) = page.editor.borrow().clone() {
            page.body.show(format!("editing|{:p}", Rc::as_ptr(&editor)), |b| b.append(&editor.widget));
            return;
        }
        if loading {
            page.body.show("loading".into(), |b| b.append(&loading_details()));
            return;
        }
        let info = self.infos.borrow().get(&issue.url).cloned().filter(|i| i.rules.description && item.phase == Phase::Loaded);
        let label = info.map(|i| if i.description.trim().is_empty() { "Add description" } else { "Edit" });
        let locked = jira::is_moving(&issue.url);
        if label.is_none() && issue.description.is_empty() {
            page.body.empty();
            return;
        }
        page.body.show(format!("{}|{label:?}|{locked}|{}", issue.url, issue.description), |b| {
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
            if let Some(label) = label {
                let edit = button(label);
                edit.set_halign(gtk::Align::Start);
                edit.set_sensitive(!locked);
                edit.set_widget_name(&focus_name("describe", &issue.url));
                set_label(&edit, if label == "Edit" { "Edit description" } else { label });
                let (weak, page) = (Rc::downgrade(self), Rc::downgrade(page));
                edit.connect_clicked(move |_| {
                    if let (Some(me), Some(page)) = (weak.upgrade(), page.upgrade()) {
                        me.edit(&page);
                    }
                });
                b.append(&edit);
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
                title.append(&section_title(if jira::only_subtasks(&issues) { "Subtasks" } else { "Child work items" }, &["sy-text", "sy-small", "sy-bold"]));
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

pub(super) fn progress(fraction: f64, text: &str) -> gtk::ProgressBar {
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
