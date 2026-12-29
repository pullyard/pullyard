use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use adw::prelude::*;
use chrono::{DateTime, Utc};
use gtk::glib;

use super::item_row::{describe_row, item_menu, item_row_with};
use super::menu::{context_menu, Menu};
use super::widgets::*;
use crate::api::models::{Route, SearchItem};
use crate::list_sort::ListSort;
use crate::{app, queue, settings};

const SNOOZED_GROUP: &str = "__snoozed__";

fn snoozed_header(count: usize, expanded: bool) -> gtk::Box {
    let b = hbox(7);
    margins(&b, 6, 0, 3, 0);
    b.append(&icon(if expanded { "pan-down-symbolic" } else { "pan-end-symbolic" }, 12));
    b.append(&decor(icon_tile("sy-moon-symbolic", "indigo", 24)));
    let t = label_with("Snoozed", &["sy-bold", "sy-text"]);
    t.set_hexpand(true);
    b.append(&t);
    b.append(&decor(status_chip(&count.to_string(), "indigo", None)));
    b
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum StateFilter {
    Open,
    Closed,
    All,
}

impl StateFilter {
    pub const ALL: [StateFilter; 3] = [StateFilter::Open, StateFilter::Closed, StateFilter::All];

    pub fn title(&self) -> &'static str {
        match self {
            StateFilter::Open => "Open",
            StateFilter::Closed => "Closed",
            StateFilter::All => "All",
        }
    }

    pub fn query(&self) -> &'static str {
        match self {
            StateFilter::Open => "is:open",
            StateFilter::Closed => "is:closed",
            StateFilter::All => "",
        }
    }

    pub fn key(&self) -> &'static str {
        match self {
            StateFilter::Open => "open",
            StateFilter::Closed => "closed",
            StateFilter::All => "all",
        }
    }

    pub fn from_key(k: &str) -> Self {
        Self::ALL.into_iter().find(|f| f.key() == k).unwrap_or(StateFilter::Open)
    }

    pub fn stored(kind: &str) -> Self {
        settings::read(|s| s.list_state.get(kind).map(|k| Self::from_key(k))).unwrap_or(StateFilter::Open)
    }

    pub fn store(&self, kind: &str) {
        let key = self.key();
        if settings::read(|s| s.list_state.get(kind).map(String::as_str) != Some(key)) {
            settings::update(|s| {
                s.list_state.insert(kind.to_string(), key.to_string());
            });
        }
    }
}

pub fn loading_more_row() -> gtk::Widget {
    let b = hbox(8);
    b.set_halign(gtk::Align::Center);
    margins(&b, 8, 0, 8, 0);
    let s = spinner(12);
    s.set_spinning(true);
    b.append(&s);
    b.append(&label_with("Loading more…", &["sy-muted", "sy-small"]));
    b.upcast()
}

pub fn load_more_error_row(message: &str, retry: impl Fn() + 'static) -> gtk::Widget {
    let b = hbox(8);
    margins(&b, 6, 0, 6, 0);
    b.append(&colored_icon("dialog-warning-symbolic", 14, "amber"));
    let l = wrap_label(&format!("Couldn't load more: {message}"), &["sy-muted", "sy-small"]);
    l.set_hexpand(true);
    b.append(&l);
    let again = button("Retry");
    again.set_valign(gtk::Align::Center);
    again.connect_clicked(move |_| retry());
    b.append(&again);
    b.upcast()
}

pub fn footer_row(child: &gtk::Widget) -> gtk::ListBoxRow {
    let row = gtk::ListBoxRow::new();
    row.set_selectable(false);
    row.set_activatable(false);
    row.set_child(Some(child));
    row
}

#[derive(Clone)]
struct Snapshot {
    items: Vec<SearchItem>,
    total: i64,
    cursor: Option<String>,
    has_more: bool,
    updated: DateTime<Utc>,
}

thread_local! {
    static CACHE: RefCell<HashMap<String, Snapshot>> = RefCell::new(HashMap::new());
    static FILTERS: RefCell<HashMap<String, String>> = RefCell::new(HashMap::new());
    static PREVIEW: RefCell<Option<Vec<SearchItem>>> = const { RefCell::new(None) };
}

pub fn set_preview(items: Option<Vec<SearchItem>>) {
    PREVIEW.with(|p| *p.borrow_mut() = items);
}

fn remembered_filter(key: &str) -> String {
    FILTERS.with(|f| f.borrow().get(key).cloned().unwrap_or_default())
}

fn remember_filter(key: &str, text: &str) {
    FILTERS.with(|f| {
        let mut f = f.borrow_mut();
        if text.is_empty() {
            f.remove(key);
        } else {
            f.insert(key.to_string(), text.to_string());
        }
    });
}

pub fn reset_cache() {
    CACHE.with(|c| c.borrow_mut().clear());
}

pub fn cached_items() -> Vec<SearchItem> {
    let prefix = format!("{}\n", account());
    CACHE.with(|c| c.borrow().iter().filter(|(k, _)| k.starts_with(&prefix)).flat_map(|(_, s)| s.items.clone()).collect())
}

fn account() -> String {
    app::cache_account()
}

fn cache_key(account: &str, query: &str) -> String {
    format!("{account}\n{query}")
}

async fn cached(account: &str, query: &str, disk: bool) -> Option<Snapshot> {
    let key = cache_key(account, query);
    if let Some(snap) = CACHE.with(|c| c.borrow().get(&key).cloned()) {
        return Some(snap);
    }
    if !disk {
        return None;
    }
    let entry = crate::list_cache::load(account, query).await?;
    let snap = Snapshot { items: entry.items, total: entry.total, cursor: entry.cursor, has_more: entry.has_more, updated: entry.saved_at };
    CACHE.with(|c| c.borrow_mut().insert(key, snap.clone()));
    Some(snap)
}

pub struct SearchModel {
    pub items: RefCell<Vec<SearchItem>>,
    pub total: Cell<i64>,
    pub loading: Cell<bool>,
    pub refreshing: Cell<bool>,
    pub last_updated: Cell<Option<DateTime<Utc>>>,
    pub error: RefCell<Option<String>>,
    cursor: RefCell<Option<String>>,
    has_more: Cell<bool>,
    loading_more: Cell<bool>,
    pub load_more_error: RefCell<Option<String>>,
    unconfirmed: Cell<bool>,
    current_query: RefCell<String>,
    generation: Cell<u64>,
    pub changed: crate::signal::Signal<()>,
}

impl SearchModel {
    pub fn new() -> Rc<Self> {
        Rc::new(SearchModel {
            items: RefCell::new(vec![]),
            total: Cell::new(0),
            loading: Cell::new(false),
            refreshing: Cell::new(false),
            last_updated: Cell::new(None),
            error: RefCell::new(None),
            cursor: RefCell::new(None),
            has_more: Cell::new(false),
            loading_more: Cell::new(false),
            load_more_error: RefCell::new(None),
            unconfirmed: Cell::new(false),
            current_query: RefCell::new(String::new()),
            generation: Cell::new(0),
            changed: crate::signal::Signal::new(),
        })
    }

    pub fn loading_more(&self) -> bool {
        self.loading_more.get()
    }

    pub fn has_more(&self) -> bool {
        self.has_more.get()
    }

    fn apply(&self, snap: &Snapshot) {
        *self.items.borrow_mut() = snap.items.clone();
        self.total.set(snap.total);
        *self.cursor.borrow_mut() = snap.cursor.clone();
        self.has_more.set(snap.has_more);
        self.last_updated.set(Some(snap.updated));
    }

    pub async fn load(self: Rc<Self>, query: String, silent: bool, persist: bool) {
        if let Some(items) = PREVIEW.with(|p| p.borrow().clone()) {
            self.apply(&Snapshot { total: items.len() as i64, items, cursor: None, has_more: false, updated: Utc::now() });
            self.changed.emit(&());
            return;
        }
        let Some(api) = app::api() else { return };
        let account = account();
        let mut from_cache = false;
        let gen = self.generation.get() + 1;
        self.generation.set(gen);
        let switching = *self.current_query.borrow() != query;
        let snap = if switching { cached(&account, &query, persist).await } else { None };
        if gen != self.generation.get() {
            return;
        }
        if switching {
            *self.current_query.borrow_mut() = query.clone();
            *self.error.borrow_mut() = None;
            *self.load_more_error.borrow_mut() = None;
            self.unconfirmed.set(snap.is_some());
            match snap {
                Some(snap) => {
                    self.apply(&snap);
                    from_cache = true;
                }
                None => {
                    self.items.borrow_mut().clear();
                    self.total.set(0);
                    self.last_updated.set(None);
                }
            }
        }
        let show_loading = if switching { !from_cache } else { !silent };
        if show_loading {
            self.loading.set(true);
        }
        self.refreshing.set(true);
        self.changed.emit(&());
        let q = query.clone();
        let result = crate::rt::run(async move { api.search(&q, None).await }).await;
        if gen != self.generation.get() {
            return;
        }
        match result {
            Ok(r) => {
                let mut merged = r.nodes.clone();
                let mut next_cursor = r.page_info.as_ref().and_then(|p| p.end_cursor.clone());
                let mut more = r.page_info.as_ref().map(|p| p.has_next_page).unwrap_or(false);
                if persist && account == self::account() {
                    let entry = crate::list_cache::Entry { query: query.clone(), saved_at: Utc::now(), total: r.issue_count, cursor: next_cursor.clone(), has_more: more, items: r.nodes.clone() };
                    crate::list_cache::store(&account, entry);
                }
                let current_len = self.items.borrow().len();
                let confirmed = !self.unconfirmed.replace(false);
                if !switching && confirmed && current_len > r.nodes.len() {
                    let fresh: HashSet<String> = r.nodes.iter().map(|n| n.url.clone()).collect();
                    let rest: Vec<SearchItem> = self.items.borrow().iter().skip(r.nodes.len()).filter(|i| !fresh.contains(&i.url)).cloned().collect();
                    merged.extend(rest);
                    next_cursor = self.cursor.borrow().clone();
                    more = self.has_more.get();
                }
                let snap = Snapshot { items: merged, total: r.issue_count, cursor: next_cursor, has_more: more, updated: Utc::now() };
                CACHE.with(|c| c.borrow_mut().insert(cache_key(&account, &query), snap.clone()));
                self.apply(&snap);
                *self.error.borrow_mut() = None;
            }
            Err(e) => {
                *self.error.borrow_mut() = Some(e.message);
            }
        }
        self.loading.set(false);
        self.refreshing.set(false);
        self.changed.emit(&());
    }

    pub async fn load_more(self: Rc<Self>) -> bool {
        let Some(api) = app::api() else { return false };
        let cursor = self.cursor.borrow().clone();
        if !self.has_more.get() || self.loading_more.get() || cursor.is_none() {
            return false;
        }
        let query = self.current_query.borrow().clone();
        self.loading_more.set(true);
        *self.load_more_error.borrow_mut() = None;
        self.changed.emit(&());
        let q = query.clone();
        let result = crate::rt::run(async move { api.search(&q, cursor).await }).await;
        self.loading_more.set(false);
        let same = *self.current_query.borrow() == query;
        let r = match result {
            Ok(r) if same => r,
            Ok(_) => {
                self.changed.emit(&());
                return false;
            }
            Err(e) => {
                if same {
                    *self.load_more_error.borrow_mut() = Some(e.message);
                }
                self.changed.emit(&());
                return false;
            }
        };
        let known: HashSet<String> = self.items.borrow().iter().map(|i| i.url.clone()).collect();
        let added: Vec<SearchItem> = r.nodes.into_iter().filter(|n| !known.contains(&n.url)).collect();
        let any = !added.is_empty();
        self.items.borrow_mut().extend(added);
        *self.cursor.borrow_mut() = r.page_info.as_ref().and_then(|p| p.end_cursor.clone());
        self.has_more.set(r.page_info.as_ref().map(|p| p.has_next_page).unwrap_or(false));
        let snap = Snapshot {
            items: self.items.borrow().clone(),
            total: self.total.get(),
            cursor: self.cursor.borrow().clone(),
            has_more: self.has_more.get(),
            updated: self.last_updated.get().unwrap_or_else(Utc::now),
        };
        CACHE.with(|c| c.borrow_mut().insert(cache_key(&account(), &query), snap));
        self.changed.emit(&());
        any
    }

    pub async fn load_all(self: Rc<Self>, limit: usize) {
        while self.has_more.get() && self.items.borrow().len() < limit {
            if !self.clone().load_more().await {
                return;
            }
        }
    }
}

pub fn state_toggles(initial: StateFilter, on_change: impl Fn(StateFilter) + 'static) -> (gtk::Box, Rc<Cell<StateFilter>>) {
    let b = hbox(0);
    b.add_css_class("linked");
    b.update_property(&[gtk::accessible::Property::Label("State")]);
    let current = Rc::new(Cell::new(initial));
    let on_change = Rc::new(on_change);
    let mut first: Option<gtk::ToggleButton> = None;
    for f in StateFilter::ALL {
        let t = gtk::ToggleButton::with_label(f.title());
        t.set_hexpand(true);
        if let Some(g) = &first {
            t.set_group(Some(g));
        } else {
            first = Some(t.clone());
        }
        if f == initial {
            t.set_active(true);
        }
        let cur = current.clone();
        let cb = on_change.clone();
        t.connect_toggled(move |t| {
            if t.is_active() && cur.get() != f {
                cur.set(f);
                cb(f);
            }
        });
        b.append(&t);
    }
    (b, current)
}

pub struct SearchList {
    kind: &'static str,
    base_query: String,
    grouped: bool,
    model: Rc<SearchModel>,
    list: gtk::ListBox,
    keys: RefCell<Vec<Option<Route>>>,
    collapsed: RefCell<HashSet<String>>,
    text: RefCell<String>,
    state: Rc<Cell<StateFilter>>,
    title: adw::WindowTitle,
    spinner: Loader,
    status: Rc<RefreshStatus>,
    overlay_stack: gtk::Stack,
    debounce: RefCell<Option<glib::SourceId>>,
    rendered: RefCell<String>,
    search: gtk::SearchEntry,
    status_key: RefCell<String>,
    sort: Cell<ListSort>,
    sort_button: gtk::MenuButton,
    memory_key: String,
    me: RefCell<std::rc::Weak<SearchList>>,
}

impl SearchList {
    pub fn build(title: &str, kind: &'static str, base_query: String, grouped: bool) -> gtk::Widget {
        Self::build_in(title, kind, base_query, grouped, false)
    }

    pub fn build_embedded(title: &str, kind: &'static str, base_query: String) -> gtk::Widget {
        Self::build_in(title, kind, base_query, false, true)
    }

    fn build_in(title: &str, kind: &'static str, base_query: String, grouped: bool, embedded: bool) -> gtk::Widget {
        let model = SearchModel::new();
        let list = gtk::ListBox::new();
        list.add_css_class("sy-list");
        list.set_selection_mode(gtk::SelectionMode::Single);
        let title_w = adw::WindowTitle::new(title, "");
        let spinner = spinner(14);
        spinner.set_visible(false);
        let overlay_stack = gtk::Stack::new();
        let search = gtk::SearchEntry::new();
        let (toggles, state) = state_toggles(StateFilter::stored(kind), |_| {});
        let memory_key = format!("{kind}|{base_query}|{grouped}");
        let initial_text = remembered_filter(&memory_key);
        let sort_button = gtk::MenuButton::new();
        sort_button.set_icon_name("view-sort-descending-symbolic");
        sort_button.add_css_class("flat");
        let model_c = model.clone();
        let weak_holder: Rc<RefCell<Option<std::rc::Weak<SearchList>>>> = Rc::new(RefCell::new(None));
        let wh = weak_holder.clone();
        let status = RefreshStatus::new(false, move || {
            if let Some(me) = wh.borrow().as_ref().and_then(|w| w.upgrade()) {
                me.reload(true);
            }
        });
        let me = Rc::new(SearchList {
            kind,
            base_query,
            grouped,
            model: model_c,
            list: list.clone(),
            keys: RefCell::new(vec![]),
            collapsed: RefCell::new(HashSet::new()),
            text: RefCell::new(initial_text.clone()),
            state,
            title: title_w.clone(),
            spinner: spinner.clone(),
            status,
            overlay_stack: overlay_stack.clone(),
            debounce: RefCell::new(None),
            rendered: RefCell::new(String::new()),
            search: search.clone(),
            status_key: RefCell::new(String::new()),
            sort: Cell::new(ListSort::from_key(&settings::read(|s| s.list_sort.get(kind).cloned().unwrap_or_default()))),
            sort_button: sort_button.clone(),
            memory_key,
            me: RefCell::new(std::rc::Weak::new()),
        });
        *weak_holder.borrow_mut() = Some(Rc::downgrade(&me));
        *me.me.borrow_mut() = Rc::downgrade(&me);
        me.sync_sort_menu();

        let weak = Rc::downgrade(&me);
        for child in toggles_children(&toggles) {
            let weak = weak.clone();
            child.connect_toggled(move |t| {
                if t.is_active() {
                    if let Some(me) = weak.upgrade() {
                        me.state.get().store(me.kind);
                        glib::idle_add_local_once(move || me.reload(false));
                    }
                }
            });
        }

        search.set_placeholder_text(Some("Filter: text, repo:org/name, label:bug"));
        search.set_hexpand(true);
        if !initial_text.is_empty() {
            search.set_text(&initial_text);
        }
        let weak = Rc::downgrade(&me);
        search.connect_search_changed(move |e| {
            let Some(me) = weak.upgrade() else { return };
            let text = e.text().trim().to_string();
            if *me.text.borrow() == text {
                return;
            }
            remember_filter(&me.memory_key, &text);
            *me.text.borrow_mut() = text;
            if let Some(id) = me.debounce.borrow_mut().take() {
                id.remove();
            }
            let weak = Rc::downgrade(&me);
            let id = glib::timeout_add_local_once(std::time::Duration::from_millis(350), move || {
                if let Some(me) = weak.upgrade() {
                    *me.debounce.borrow_mut() = None;
                    me.reload(false);
                }
            });
            *me.debounce.borrow_mut() = Some(id);
        });

        let weak = Rc::downgrade(&me);
        list.connect_row_activated(move |_, row| {
            let Some(me) = weak.upgrade() else { return };
            let idx = row.index();
            if idx < 0 {
                return;
            }
            let key = me.keys.borrow().get(idx as usize).cloned().flatten();
            match key {
                Some(route) => app::select(Some(route)),
                None => {
                    let name = row.widget_name().to_string();
                    if let Some(group) = name.strip_prefix("group:") {
                        let g = group.to_string();
                        let mut c = me.collapsed.borrow_mut();
                        if !c.remove(&g) {
                            c.insert(g);
                        }
                        drop(c);
                        me.render();
                    }
                }
            }
        });

        let scroll = scrolled(&list);
        let weak = Rc::downgrade(&me);
        scroll.connect_edge_reached(move |_, pos| {
            if pos == gtk::PositionType::Bottom {
                if let Some(me) = weak.upgrade() {
                    if !me.grouped && me.model.load_more_error.borrow().is_none() {
                        me.load_more();
                    }
                }
            }
        });
        overlay_stack.add_named(&scroll, Some("list"));
        overlay_stack.add_named(&loading(), Some("loading"));
        overlay_stack.add_named(&vbox(0), Some("empty"));
        let err_box = vbox(0);
        err_box.set_widget_name("error");
        overlay_stack.add_named(&err_box, Some("error"));

        let toggles_bar = hbox(0);
        margins(&toggles_bar, 6, 10, 6, 10);
        toggles.set_hexpand(true);
        toggles_bar.append(&toggles);
        sort_button.set_margin_start(6);
        toggles_bar.append(&sort_button);

        let content = vbox(0);
        content.append(&toggles_bar);
        content.append(&line());
        content.append(&overlay_stack);
        content.append(&footer(&me.status));

        let tv = adw::ToolbarView::new();
        let hb = adw::HeaderBar::new();
        hb.set_show_end_title_buttons(false);
        hb.set_show_start_title_buttons(!embedded);
        hb.set_title_widget(Some(&title_w));
        hb.pack_end(&me.status.header_button());
        hb.pack_end(&spinner);
        let search_bar = gtk::SearchBar::new();
        search_bar.set_child(Some(&search));
        search_bar.connect_entry(&search);
        let search_btn = gtk::ToggleButton::new();
        search_btn.set_icon_name("system-search-symbolic");
        search_btn.set_tooltip_text(Some("Filter"));
        set_label(&search_btn, "Filter");
        search_btn.bind_property("active", &search_bar, "search-mode-enabled").bidirectional().build();
        if !initial_text.is_empty() {
            search_btn.set_active(true);
        }
        hb.pack_start(&search_btn);
        tv.add_top_bar(&hb);
        tv.add_top_bar(&search_bar);
        tv.set_content(Some(&content));

        let weak = Rc::downgrade(&me);
        me.model.changed.connect(move |_| match weak.upgrade() {
            Some(me) => {
                me.render();
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        app::on_refresh(move |_| match weak.upgrade() {
            Some(me) => {
                me.reload(false);
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        app::on_live_visible(&tv, move |_| match weak.upgrade() {
            Some(me) => {
                me.reload(true);
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        app::get().route_changed.connect(move |_| match weak.upgrade() {
            Some(me) => {
                me.sync_selection();
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        queue::on_change(move |_| match weak.upgrade() {
            Some(me) => {
                me.render();
                true
            }
            None => false,
        });
        me.reload(false);
        keep_alive(&tv, me);
        tv.upcast()
    }

    fn query(&self) -> String {
        let state = self.state.get();
        let parts = [self.base_query.clone(), format!("is:{}", self.kind), state.query().to_string(), "archived:false".into(), self.sort.get().query().to_string(), self.text.borrow().clone()];
        parts.into_iter().filter(|p| !p.is_empty()).collect::<Vec<_>>().join(" ")
    }

    fn reload(self: &Rc<Self>, silent: bool) {
        let q = self.query();
        let persist = self.text.borrow().is_empty();
        let m = self.model.clone();
        let grouped = self.grouped;
        crate::rt::spawn_local(async move {
            m.clone().load(q, silent, persist).await;
            if grouped {
                m.load_all(400).await;
            }
        });
    }

    fn sync_sort_menu(self: &Rc<Self>) {
        let current = self.sort.get();
        let menu = Menu::new();
        for sort in ListSort::ALL {
            let weak = Rc::downgrade(self);
            menu.item(&format!("{}{}", if sort == current { "✓ " } else { "" }, sort.title()), move || {
                let Some(me) = weak.upgrade() else { return };
                if me.sort.get() == sort {
                    return;
                }
                me.sort.set(sort);
                let kind = me.kind;
                settings::update(|s| {
                    s.list_sort.insert(kind.to_string(), sort.key().to_string());
                });
                glib::idle_add_local_once(move || {
                    me.sync_sort_menu();
                    me.reload(false);
                });
            });
        }
        menu.apply_to(&self.sort_button);
        let tip = format!("Sort: {}", current.title());
        self.sort_button.set_tooltip_text(Some(&tip));
        set_label(&self.sort_button, &tip);
    }

    fn load_more(&self) {
        let m = self.model.clone();
        let grouped = self.grouped;
        crate::rt::spawn_local(async move {
            if grouped {
                let limit = m.items.borrow().len() + 400;
                m.load_all(limit).await;
            } else {
                m.load_more().await;
            }
        });
    }

    fn append_footer(&self, keys: &mut Vec<Option<Route>>) {
        let m = &self.model;
        let error = m.load_more_error.borrow().clone();
        let child: Option<gtk::Widget> = if let Some(e) = error {
            let weak = self.me.borrow().clone();
            Some(load_more_error_row(&e, move || {
                if let Some(me) = weak.upgrade() {
                    me.load_more();
                }
            }))
        } else if m.loading_more() {
            Some(loading_more_row())
        } else if self.grouped && m.has_more() && !m.loading.get() {
            let more = link_button(&format!("Showing {} of {} — load more", m.items.borrow().len(), m.total.get()));
            more.set_halign(gtk::Align::Start);
            let weak = self.me.borrow().clone();
            more.connect_clicked(move |_| {
                if let Some(me) = weak.upgrade() {
                    me.load_more();
                }
            });
            Some(more.upcast())
        } else {
            None
        };
        if let Some(child) = child {
            self.list.append(&footer_row(&child));
            keys.push(None);
        }
    }

    fn render(&self) {
        let _span = crate::diagnostics::ui_span("list.render");
        let m = &self.model;
        let total = m.total.get();
        self.title.set_subtitle(&if total > 0 { total.to_string() } else { String::new() });
        let items = m.items.borrow().clone();
        let loading = m.loading.get();
        self.spinner.set_visible(loading && !items.is_empty());
        self.spinner.set_spinning(loading);
        self.list.set_opacity(if loading && !items.is_empty() { 0.55 } else { 1.0 });
        let err = m.error.borrow().clone();
        self.status.update(m.last_updated.get(), m.refreshing.get(), if items.is_empty() { None } else { err.clone() });
        if items.is_empty() {
            if loading {
                self.overlay_stack.set_visible_child_name("loading");
            } else if let Some(e) = err {
                if let Some(page) = self.overlay_stack.child_by_name("error").and_downcast::<gtk::Box>() {
                    let weak = self.me.borrow().clone();
                    set_status(&page, &error_state(&e, Some(Box::new(move || {
                        if let Some(me) = weak.upgrade() {
                            me.reload(false);
                        }
                    }))));
                }
                self.status_key.borrow_mut().clear();
                self.overlay_stack.set_visible_child_name("error");
            } else {
                self.show_empty();
                self.overlay_stack.set_visible_child_name("empty");
            }
            self.list.remove_all();
            self.keys.borrow_mut().clear();
            self.rendered.borrow_mut().clear();
            return;
        }
        self.overlay_stack.set_visible_child_name("list");
        let sig = self.signature(&items);
        if *self.rendered.borrow() == sig {
            self.sync_selection();
            return;
        }
        *self.rendered.borrow_mut() = sig;
        rebuild_rows(&self.list, || self.build_rows(&items));
        self.sync_selection();
    }

    fn show_empty(&self) {
        let Some(page) = self.overlay_stack.child_by_name("empty").and_downcast::<gtk::Box>() else { return };
        let filter = self.text.borrow().clone();
        let state = self.state.get();
        let key = format!("{filter}|{}", state.title());
        if *self.status_key.borrow() == key && page.first_child().is_some() {
            return;
        }
        *self.status_key.borrow_mut() = key;
        if filter.is_empty() {
            let copy = if self.grouped {
                super::empty_copy::prs(crate::app::PrFilter::Mine, "pull request", state)
            } else {
                super::empty_copy::search(self.kind, &self.base_query, state)
            };
            set_status(&page, &empty_note(&copy.title, Some(&copy.message)));
        } else {
            let entry = self.search.clone();
            set_status(&page, &no_matches(&filter, move || entry.set_text("")));
        }
    }

    fn signature(&self, items: &[SearchItem]) -> String {
        let mut sig = serde_json::to_string(items).unwrap_or_default();
        for item in items {
            sig.push('|');
            sig.push_str(&crate::util::rel(Some(item.updated_at)));
            let key = item.item_ref().title();
            sig.push_str(&format!("|{:?}|{:?}", queue::seen(&key), queue::snoozed_until(&key)));
        }
        sig.push_str(&format!("|{}", self.collapsed.borrow().contains(SNOOZED_GROUP)));
        if self.grouped {
            let mut collapsed: Vec<String> = self.collapsed.borrow().iter().cloned().collect();
            collapsed.sort();
            sig.push_str(&format!("|{}|{}", collapsed.join(","), self.text.borrow().is_empty()));
        }
        let m = &self.model;
        sig.push_str(&format!("|{}|{}|{}|{:?}", m.loading_more(), m.has_more(), m.loading.get(), m.load_more_error.borrow()));
        sig
    }

    fn build_rows(&self, items: &[SearchItem]) {
        let mut keys = vec![];
        if self.grouped {
            let mut order: Vec<String> = vec![];
            let mut by_repo: HashMap<String, Vec<SearchItem>> = HashMap::new();
            for item in items {
                let k = item.repository.name_with_owner.clone();
                if !by_repo.contains_key(&k) {
                    order.push(k.clone());
                }
                by_repo.entry(k).or_default().push(item.clone());
            }
            let text_empty = self.text.borrow().is_empty();
            for key in order {
                let group = by_repo.remove(&key).unwrap_or_default();
                let open = !self.collapsed.borrow().contains(&key) || !text_empty;
                let row = gtk::ListBoxRow::new();
                row.set_widget_name(&format!("group:{key}"));
                row.set_child(Some(&group_header(&key, group.len(), open)));
                row.set_selectable(false);
                set_label(&row, &format!("{key}, {} items", group.len()));
                set_expanded(&row, open);
                self.list.append(&row);
                keys.push(None);
                if open {
                    for item in group {
                        self.append_item(&item, false);
                        keys.push(Some(item.route()));
                    }
                }
            }
        } else {
            let now = Utc::now();
            let (active, snoozed): (Vec<&SearchItem>, Vec<&SearchItem>) = items.iter().partition(|i| !queue::is_snoozed(queue::snoozed_until(&i.item_ref().title()), now));
            for item in active {
                self.append_item(item, true);
                keys.push(Some(item.route()));
            }
            if !snoozed.is_empty() {
                let open = self.collapsed.borrow().contains(SNOOZED_GROUP);
                let row = gtk::ListBoxRow::new();
                row.set_widget_name(&format!("group:{SNOOZED_GROUP}"));
                row.set_child(Some(&snoozed_header(snoozed.len(), open)));
                row.set_selectable(false);
                set_label(&row, &format!("Snoozed, {} items", snoozed.len()));
                set_expanded(&row, open);
                self.list.append(&row);
                keys.push(None);
                if open {
                    for item in snoozed {
                        self.append_item(item, true);
                        keys.push(Some(item.route()));
                    }
                }
            }
        }
        self.append_footer(&mut keys);
        *self.keys.borrow_mut() = keys;
    }

    fn append_item(&self, item: &SearchItem, show_repo: bool) {
        let row = gtk::ListBoxRow::new();
        let key = item.item_ref().title();
        let news = queue::has_news(queue::seen(&key), item.updated_at);
        row.set_child(Some(&item_row_with(item, show_repo, news)));
        describe_row(&row, item);
        let it = item.clone();
        context_menu(&row, move || {
            let mut menu = item_menu(&it);
            menu.section(None);
            let key = it.item_ref().title();
            match queue::snoozed_until(&key) {
                Some(until) => {
                    let k = key.clone();
                    menu.item(&format!("Wake Up ({})", queue::wake_label(until)), move || queue::wake(&k));
                }
                None => {
                    let k = key.clone();
                    menu.submenu("Snooze", move |sub| {
                        for preset in queue::Snooze::ALL {
                            let k = k.clone();
                            sub.item(preset.title(), move || snooze_with_undo(&k, preset));
                        }
                    });
                }
            }
            if queue::has_news(queue::seen(&key), it.updated_at) {
                let k = key.clone();
                menu.item("Mark as Seen", move || queue::mark_seen(&k, Utc::now()));
            }
            menu
        });
        self.list.append(&row);
    }

    fn sync_selection(&self) {
        let route = app::get().state.borrow().route.clone();
        let keys = self.keys.borrow();
        match route.and_then(|r| keys.iter().position(|k| k.as_ref() == Some(&r))) {
            Some(i) => {
                if let Some(row) = self.list.row_at_index(i as i32) {
                    self.list.select_row(Some(&row));
                }
            }
            None => self.list.unselect_all(),
        }
    }
}

fn snooze_with_undo(key: &str, preset: queue::Snooze) {
    let until = preset.until(chrono::Local::now());
    queue::snooze(key, until);
    let k = key.to_string();
    app::toast_action(&format!("Snoozed {key} {}", queue::wake_label(until.with_timezone(&Utc).timestamp())), "Undo", move || queue::wake(&k));
}

fn toggles_children(b: &gtk::Box) -> Vec<gtk::ToggleButton> {
    let mut out = vec![];
    let mut c = b.first_child();
    while let Some(w) = c {
        if let Ok(t) = w.clone().downcast::<gtk::ToggleButton>() {
            out.push(t);
        }
        c = w.next_sibling();
    }
    out
}

pub fn group_header(full: &str, count: usize, expanded: bool) -> gtk::Box {
    let color = crate::theme::palette_for(full);
    let (owner, name) = full.split_once('/').unwrap_or(("", full));
    let b = hbox(7);
    margins(&b, 3, 0, 3, 0);
    b.append(&icon(if expanded { "pan-down-symbolic" } else { "pan-end-symbolic" }, 12));
    b.append(&icon_tile("sy-repo-symbolic", color, 24));
    let texts = vbox(0);
    texts.set_hexpand(true);
    texts.append(&ellipsized(name, &["sy-bold", "sy-text"]));
    texts.append(&ellipsized(owner, &["sy-dim", "sy-tiny"]));
    b.append(&texts);
    b.append(&chip(&count.to_string(), color, None, false));
    b.set_tooltip_text(Some(full));
    b
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn state_filter_keys_round_trip() {
        for f in StateFilter::ALL {
            assert!(StateFilter::from_key(f.key()) == f);
        }
        assert!(StateFilter::from_key("") == StateFilter::Open);
        assert!(StateFilter::from_key("merged") == StateFilter::Open);
        assert_eq!(StateFilter::Closed.query(), "is:closed");
        assert_eq!(StateFilter::All.query(), "");
    }
}
