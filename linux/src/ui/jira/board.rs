use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gdk, glib};

use super::backlog::BacklogList;
use super::card::{dragged, end_menu, CardData};
use super::column::ColumnView;
use super::detail::{self, Slot};
use super::people::{choices, PeopleFilter};
use super::pick::{self, Choice, Part};
use super::required::Steps;
use super::rows::{area_of, edge_pull, popup, pull_at_edges, slide, wants_menu};
use super::states::{failed_note, loading_backlog, loading_columns, Notice};
use super::flow;
use crate::jira::{self, BacklogState, BacklogView, BoardState, BoardTab, BoardView, Column, JiraIssue, Moved, Sprint};
use crate::ui::menu::Menu;
use crate::ui::widgets::*;
use crate::{app, rt, util};

thread_local! {
    static SCREEN: RefCell<Weak<Screen>> = const { RefCell::new(Weak::new()) };
}

pub fn build() -> gtk::Widget {
    let (screen, root) = Screen::new();
    SCREEN.with(|s| *s.borrow_mut() = Rc::downgrade(&screen));
    keep_alive(&root, screen);
    root.upcast()
}

pub(crate) fn current() -> Option<Rc<Screen>> {
    SCREEN.with(|s| s.borrow().upgrade())
}

pub(crate) struct Screen {
    root: glib::WeakRef<adw::ToolbarView>,
    refresh: Rc<RefreshStatus>,
    connection: Slot,
    board: Slot,
    tabs: [gtk::ToggleButton; 2],
    sprint: Slot,
    people: Rc<PeopleFilter>,
    search: gtk::SearchEntry,
    notices: Slot,
    stack: gtk::Stack,
    state: Slot,
    across: gtk::ScrolledWindow,
    row: gtk::Box,
    columns: RefCell<Vec<Rc<ColumnView>>>,
    shown_columns: RefCell<String>,
    backlog: Rc<BacklogList>,
    droppable: Rc<Cell<bool>>,
    pending: Cell<bool>,
    drags: Cell<bool>,
    last_connection: RefCell<Option<String>>,
    last_moved: RefCell<Option<String>>,
    chase: RefCell<Option<String>>,
}

fn control() -> Slot {
    let slot = Slot::new();
    slot.widget.set_valign(gtk::Align::Center);
    slot
}

fn picker(text: &str, big: bool, tip: &str, parts: impl Fn() -> Vec<Part> + 'static) -> gtk::MenuButton {
    let b = gtk::MenuButton::new();
    b.add_css_class("flat");
    let line = hbox(6);
    let l = ellipsized(text, &[if big { "jira-board-name" } else { "sy-text" }]);
    l.set_max_width_chars(34);
    line.append(&l);
    line.append(&icon("pan-down-symbolic", 12));
    b.set_child(Some(&line));
    b.set_tooltip_text(Some(tip));
    set_label(&b, &super::spoken_list(&[text, tip]));
    pick::attach(&b, parts);
    b
}

fn board_kind(kind: &str) -> &str {
    match kind {
        "scrum" => "Scrum",
        "kanban" => "Kanban",
        "simple" => "Team-managed",
        other => other,
    }
}

pub(super) fn board_note(project: Option<&str>, kind: &str) -> String {
    [project.unwrap_or_default(), board_kind(kind)].into_iter().filter(|p| !p.is_empty()).collect::<Vec<_>>().join(" · ")
}

pub(super) fn unmapped_text(count: usize) -> String {
    if count == 1 {
        "1 work item has a status that isn’t on this board.".into()
    } else {
        format!("{count} work items have a status that isn’t on this board.")
    }
}

fn first_tab_name(by_sprint: bool) -> &'static str {
    if by_sprint {
        "Active sprint"
    } else {
        "Board"
    }
}

fn open_settings() {
    crate::ui::settings::show();
}

fn open_board_page(view: &BoardView) -> Option<String> {
    jira::board_address(view.connection.as_deref()?, view.page.board.as_ref()?.id)
}

fn open_board_choice() -> Option<Part> {
    let url = open_board_page(&jira::board_view())?;
    Some(Choice::new("Open Board in Jira", move || util::open_url(&url)).part())
}

fn board_parts() -> Vec<Part> {
    let view = jira::board_view();
    let shown = view.page.board.as_ref().map(|b| b.id);
    let mut parts: Vec<Part> = view
        .page
        .boards
        .iter()
        .map(|b| {
            let id = b.id;
            Choice::new(&b.name, move || jira::select_board(id)).note(board_note(b.project_key.as_deref(), &b.kind)).on(shown == Some(id)).part()
        })
        .collect();
    if parts.is_empty() {
        parts.push(Part::Note(if view.page.fetched_at.is_none() { "Loading…" } else { "No boards" }.into()));
    }
    if let Some(open) = open_board_choice() {
        parts.push(Part::Line);
        parts.push(open);
    }
    parts
}

fn sprint_parts() -> Vec<Part> {
    let view = jira::board_view();
    let shown = view.page.sprint.as_ref().map(|s| s.id);
    let mut parts = vec![];
    if view.page.sprints.len() > 1 {
        parts.push(Part::Title("Active Sprints".into()));
        for s in &view.page.sprints {
            let id = s.id;
            parts.push(Choice::new(&s.name, move || jira::select_sprint(id)).on(shown == Some(id)).part());
        }
        parts.push(Part::Line);
    }
    if let Some(end) = view.page.sprint.as_ref().and_then(ends) {
        parts.push(Part::Note(format!("Ends {end}")));
    }
    parts.extend(open_board_choice());
    parts.push(Choice::new("Refresh", jira::refresh_board).part());
    parts
}

pub(super) fn ends(sprint: &Sprint) -> Option<String> {
    sprint.end.map(|d| d.with_timezone(&chrono::Local).format("%-d %b").to_string())
}

fn connection_parts() -> Vec<Part> {
    let shown = jira::board_view().connection.clone();
    jira::connections()
        .into_iter()
        .map(|c| {
            let (id, on) = (c.id.clone(), shown.as_ref() == Some(&c.id));
            Choice::new(&c.name, move || jira::select_connection(&id)).note(format!("{} · {}", c.host(), c.email)).on(on).part()
        })
        .collect()
}

fn announce(widget: &impl IsA<gtk::Widget>, text: &str, urgent: bool) {
    widget.upcast_ref::<gtk::Widget>().announce(text, if urgent { gtk::AccessibleAnnouncementPriority::High } else { gtk::AccessibleAnnouncementPriority::Medium });
}

impl Screen {
    fn new() -> (Rc<Self>, adw::ToolbarView) {
        let content = vbox(0);
        let (root, header, _) = toolbar_page("Jira board", "", &content);
        let refresh = RefreshStatus::new(true, || {
            if let Some(screen) = current() {
                screen.refresh_now();
            }
        });
        header.pack_end(&refresh.detail_pill());
        let controls = flow();
        margins(&controls, 10, 18, 8, 18);
        let (connection, board, sprint) = (control(), control(), control());
        let linked = hbox(0);
        linked.add_css_class("linked");
        linked.set_valign(gtk::Align::Center);
        let tabs = [gtk::ToggleButton::with_label("Active sprint"), gtk::ToggleButton::with_label("Backlog")];
        tabs[1].set_group(Some(&tabs[0]));
        for tab in &tabs {
            linked.append(tab);
        }
        let people = PeopleFilter::new(|people| {
            if let Some(id) = &jira::board_view().connection {
                jira::save_people(id, people);
            }
            if let Some(screen) = current() {
                screen.schedule();
            }
        });
        let search = gtk::SearchEntry::new();
        search.set_search_delay(0);
        search.set_width_request(200);
        search.set_valign(gtk::Align::Center);
        controls.append(&connection.widget);
        controls.append(&board.widget);
        controls.append(&linked);
        controls.append(&sprint.widget);
        controls.append(&people.widget);
        controls.append(&search);
        content.append(&controls);
        let notices = Slot::new();
        notices.widget.set_spacing(6);
        margins(&notices.widget, 0, 18, 8, 18);
        content.append(&notices.widget);
        let stack = gtk::Stack::new();
        stack.set_vexpand(true);
        stack.set_hhomogeneous(false);
        stack.set_vhomogeneous(false);
        let state = Slot::new();
        state.widget.set_vexpand(true);
        let row = hbox(14);
        margins(&row, 4, 18, 18, 18);
        let across = gtk::ScrolledWindow::new();
        across.set_vscrollbar_policy(gtk::PolicyType::Never);
        across.set_vexpand(true);
        across.set_child(Some(&row));
        stack.add_named(&state.widget, Some("state"));
        stack.add_named(&across, Some("columns"));
        content.append(&stack);
        let me = Rc::new_cyclic(|weak: &Weak<Screen>| Screen {
            root: root.downgrade(),
            refresh,
            connection,
            board,
            tabs,
            sprint,
            people,
            search,
            notices,
            stack,
            state,
            across,
            row,
            columns: RefCell::default(),
            shown_columns: RefCell::default(),
            backlog: BacklogList::new(weak.clone()),
            droppable: Rc::default(),
            pending: Cell::new(false),
            drags: Cell::new(false),
            last_connection: RefCell::default(),
            last_moved: RefCell::default(),
            chase: RefCell::default(),
        });
        me.stack.add_named(&me.backlog.widget, Some("backlog"));
        me.connect(&root);
        me.render();
        (me, root)
    }

    pub(super) fn within(&self) -> gtk::Widget {
        self.stack.parent().unwrap_or_else(|| self.stack.clone().upcast())
    }

    pub(super) fn backlog(&self) -> Rc<BacklogList> {
        self.backlog.clone()
    }

    fn connect(self: &Rc<Self>, root: &adw::ToolbarView) {
        let later = |me: &Rc<Self>| {
            let weak = Rc::downgrade(me);
            move || match weak.upgrade() {
                Some(me) => {
                    me.schedule();
                    true
                }
                None => false,
            }
        };
        let (board, backlog, lock) = (later(self), later(self), later(self));
        jira::on_board_change(move |_| board());
        jira::on_backlog_change(move |_| backlog());
        jira::on_lock_change(move |_| lock());
        let connections = later(self);
        jira::on_change(move |_| connections());
        let weak = Rc::downgrade(self);
        app::on_refresh(move |_| match weak.upgrade() {
            Some(me) => {
                if me.stack.is_mapped() {
                    me.refresh_now();
                }
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(self);
        app::on_live_visible(root, move |_| match weak.upgrade() {
            Some(me) => {
                me.load();
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(self);
        root.connect_map(move |_| {
            if let Some(me) = weak.upgrade() {
                me.load();
            }
        });
        for (at, tab) in self.tabs.iter().enumerate() {
            let weak = Rc::downgrade(self);
            tab.connect_toggled(move |tab| {
                let Some(me) = weak.upgrade().filter(|_| tab.is_active()) else { return };
                let next = if at == 0 { BoardTab::Sprint } else { BoardTab::Backlog };
                if jira::board_tab() != next {
                    me.show_tab(next);
                }
            });
        }
        let weak = Rc::downgrade(self);
        self.search.connect_search_changed(move |_| {
            if let Some(me) = weak.upgrade() {
                me.schedule();
            }
        });
        self.search.connect_stop_search(|entry| entry.set_text(""));
        let shortcuts = gtk::ShortcutController::new();
        shortcuts.set_scope(gtk::ShortcutScope::Managed);
        let search = self.search.downgrade();
        let find = gtk::CallbackAction::new(move |_, _| match search.upgrade().filter(|s| s.is_mapped()) {
            Some(s) => {
                s.grab_focus();
                s.select_region(0, -1);
                glib::Propagation::Stop
            }
            None => glib::Propagation::Proceed,
        });
        shortcuts.add_shortcut(gtk::Shortcut::new(gtk::ShortcutTrigger::parse_string("<Control>f"), Some(find)));
        root.add_controller(shortcuts);
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let weak = Rc::downgrade(self);
        keys.connect_key_pressed(move |_, key, _, modifiers| match weak.upgrade() {
            Some(me) if me.key(key, modifiers) => glib::Propagation::Stop,
            _ => glib::Propagation::Proceed,
        });
        self.row.add_controller(keys);
        let weak = Rc::downgrade(self);
        pull_at_edges(&self.across, move |x, y| {
            if let Some(me) = weak.upgrade() {
                me.pull(x, y);
            }
        });
    }

    fn pull(&self, x: f64, y: f64) {
        slide(&self.across.hadjustment(), edge_pull(x, self.across.width() as f64));
        for c in self.columns.borrow().iter() {
            let Some(b) = c.scroll.compute_bounds(&self.across) else { continue };
            let (left, right) = (b.x() as f64, (b.x() + b.width()) as f64);
            if (left..right).contains(&x) {
                slide(&c.scroll.vadjustment(), edge_pull(y - b.y() as f64, b.height() as f64));
            }
        }
    }

    fn load(&self) {
        jira::open_board();
        if jira::board_tab() == BoardTab::Backlog {
            jira::open_backlog();
        }
    }

    fn refresh_now(&self) {
        jira::refresh_board();
        if jira::board_tab() == BoardTab::Backlog {
            jira::refresh_backlog();
        }
    }

    pub(crate) fn show_tab(self: &Rc<Self>, tab: BoardTab) {
        jira::set_board_tab(tab);
        self.load();
        self.schedule();
    }

    pub(crate) fn set_search(&self, text: &str) {
        self.search.set_text(text);
    }

    pub(super) fn schedule(self: &Rc<Self>) {
        if self.pending.replace(true) {
            return;
        }
        let weak = Rc::downgrade(self);
        glib::idle_add_local_once(move || {
            let Some(me) = weak.upgrade() else { return };
            me.pending.set(false);
            if !me.drags.get() {
                me.render();
            }
        });
    }

    pub(super) fn dragging(self: &Rc<Self>, on: bool) {
        self.drags.set(on);
        for column in self.columns.borrow().iter() {
            column.waits(on);
        }
        if !on {
            self.schedule();
        }
    }

    pub(super) fn render(self: &Rc<Self>) {
        let view = jira::board_view();
        if *self.last_connection.borrow() != view.connection {
            let had = self.last_connection.replace(view.connection.clone()).is_some();
            if had && !self.search.text().is_empty() {
                self.search.set_text("");
            }
        }
        let tab = jira::board_tab();
        let backlog = (tab == BoardTab::Backlog).then(jira::backlog_view);
        let people = view.connection.as_deref().map(|id| jira::chosen_people(jira::saved_people(id).as_deref(), view.page.me.as_ref())).unwrap_or_default();
        let query = self.search.text().trim().to_string();
        let only_me = matches!((people.as_slice(), &view.page.me), ([one], Some(me)) if one == me.id());
        self.render_controls(&view, backlog.as_deref(), &people);
        let shown = match &backlog {
            Some(backlog) => self.render_backlog(&view, backlog, &people, &query, !only_me),
            None => self.render_board(&view, &people, &query, !only_me),
        };
        self.render_notices(&view, backlog.as_deref(), shown);
        let (updated, loading, error) = match &backlog {
            Some(b) if !matches!(b.state, BacklogState::Board(_)) => (b.backlog.fetched_at, b.loading, b.load_error.clone()),
            _ => (view.page.fetched_at, view.loading, view.load_error.clone()),
        };
        self.refresh.update(updated, loading, error);
    }

    fn render_controls(self: &Rc<Self>, view: &Rc<BoardView>, backlog: Option<&BacklogView>, people: &[String]) {
        let connected = view.connection.is_some();
        let connection = view.connection.as_deref().filter(|_| jira::has_several()).and_then(|id| jira::connection(Some(id)));
        let signature = connection.as_ref().map(|c| format!("{}|{}|{}", c.name, c.host(), c.email)).unwrap_or_default();
        self.connection.show(signature, |b| {
            if let Some(c) = &connection {
                b.append(&picker(&c.name, false, &format!("{} · {}", c.host(), c.email), connection_parts));
            }
        });
        let name = match &view.page.board {
            Some(board) => board.name.clone(),
            None if view.page.fetched_at.is_none() && view.load_error.is_none() => "Loading…".into(),
            None => "No boards".into(),
        };
        self.board.show(if connected { name.clone() } else { String::new() }, |b| b.append(&picker(&name, true, "Choose a board", board_parts)));
        let on_backlog = backlog.is_some();
        let by_sprint = view.page.board.as_ref().is_none_or(|b| view.page.by_sprint || b.asks_for_sprints());
        self.tabs[0].set_label(first_tab_name(by_sprint));
        self.tabs[usize::from(on_backlog)].set_active(true);
        if let Some(tabs) = self.tabs[0].parent() {
            tabs.set_visible(connected && view.page.board.is_some());
        }
        let sprint = view.page.sprint.as_ref().filter(|_| !on_backlog && view.page.by_sprint);
        let total = view.page.issues.len();
        let done = format!("{} of {total} done", view.done);
        self.sprint.show(sprint.map(|s| format!("{}|{}|{done}", s.id, s.name)).unwrap_or_default(), |b| {
            let Some(sprint) = sprint else { return };
            let line = hbox(10);
            line.append(&picker(&sprint.name, false, "Sprint", sprint_parts));
            line.append(&detail::progress(if total == 0 { 0.0 } else { view.done as f64 / total as f64 }, &done));
            line.append(&label_with(&done, &["sy-muted", "sy-small", "sy-meta-num"]));
            b.append(&line);
        });
        let (everyone, nobody) = match backlog {
            Some(b) => jira::board_people(b.backlog.sections.iter().flat_map(|s| s.issues.iter()), view.page.me.as_ref()),
            None => jira::board_people(view.page.issues.iter(), view.page.me.as_ref()),
        };
        self.people.update(choices(&everyone, nobody, view.page.me.as_ref()), people.to_vec());
        let found = view.page.board.is_some();
        self.people.widget.set_visible(found && (nobody || !everyone.is_empty() || !people.is_empty()));
        self.search.set_visible(connected && found);
        let hint = if on_backlog { "Search backlog" } else { "Search board" };
        self.search.set_placeholder_text(Some(hint));
        set_label(&self.search, hint);
    }

    fn render_board(self: &Rc<Self>, view: &Rc<BoardView>, people: &[String], query: &str, avatars: bool) -> Option<usize> {
        if view.state != BoardState::Ready {
            self.show_state(&view.state, view);
            return None;
        }
        self.state.empty();
        let page = &view.page;
        let issues = jira::filter(&page.issues, people, query);
        let grouping = jira::group(&issues, &page.columns);
        let all = jira::group(&page.issues, &page.columns);
        let progress = jira::child_progress(page.issues.iter());
        self.droppable.set(grouping.droppable);
        let mut columns: Vec<Column> = all.groups.iter().map(|g| g.column.clone()).collect();
        if columns.is_empty() {
            columns = page.columns.clone();
        }
        let focused = self.focused_card();
        let signature = format!("{:?}|{:?}|{columns:?}", view.connection, page.board.as_ref().map(|b| b.id));
        if *self.shown_columns.borrow() != signature {
            clear(&self.row);
            let made: Vec<Rc<ColumnView>> = columns.iter().enumerate().map(|(i, c)| ColumnView::new(Rc::downgrade(self), i, c.clone(), self.droppable.clone())).collect();
            for column in &made {
                self.row.append(&column.widget);
            }
            *self.columns.borrow_mut() = made;
            *self.shown_columns.borrow_mut() = signature;
            self.across.hadjustment().set_value(0.0);
        }
        let views = self.columns.borrow().clone();
        let mut visible = 0;
        for column in &views {
            let cards: Vec<CardData> = grouping
                .groups
                .iter()
                .find(|g| g.column == column.column)
                .map(|g| g.issues.iter().filter_map(|i| issues.get(*i)).map(|i| CardData { issue: i.clone(), progress: progress.get(&i.key).copied(), moving: jira::is_moving(&i.url), avatar: avatars }).collect())
                .unwrap_or_default();
            visible += cards.len();
            let members = all.groups.iter().find(|g| g.column == column.column).map(|g| g.issues.clone()).unwrap_or_default();
            let category = jira::column_category(members.iter().filter_map(|i| page.issues.get(*i)).map(|i| i.status_category.as_str()), column.index(), views.len());
            column.update(cards, category);
        }
        self.stack.set_visible_child_name("columns");
        self.refocus(focused);
        Some(visible)
    }

    fn render_backlog(self: &Rc<Self>, view: &Rc<BoardView>, backlog: &BacklogView, people: &[String], query: &str, avatars: bool) -> Option<usize> {
        match &backlog.state {
            BacklogState::Board(state) => {
                self.show_state(state, view);
                None
            }
            BacklogState::Loading => {
                self.show_waiting("loading backlog".into(), loading_backlog);
                None
            }
            BacklogState::Failed(text) => {
                self.show_waiting(format!("backlog failed|{text}"), || failed_note("Couldn’t load the backlog", text, jira::refresh_backlog));
                None
            }
            BacklogState::Missing => {
                self.show_waiting("no backlog".into(), || empty_note("No backlog", Some("This board doesn’t use a backlog.")));
                None
            }
            BacklogState::Ready => {
                self.state.empty();
                let focused = self.backlog.focused();
                let place = format!("{}|{}", view.connection.as_deref().unwrap_or_default(), view.page.board.as_ref().map(|b| b.id).unwrap_or_default());
                self.backlog.update(&backlog.backlog.sections, backlog.backlog.by_sprint, &place, people, query, avatars);
                self.stack.set_visible_child_name("backlog");
                self.refocus(focused);
                Some(backlog.backlog.sections.iter().map(|s| jira::filter(&s.issues, people, query).len()).sum())
            }
        }
    }

    fn show_waiting(&self, signature: String, build: impl FnOnce() -> gtk::Widget) {
        self.state.show(signature, |b| b.append(&build()));
        self.stack.set_visible_child_name("state");
    }

    fn show_state(self: &Rc<Self>, state: &BoardState, view: &BoardView) {
        let names: Vec<String> = view.page.columns.iter().map(|c| c.name.clone()).collect();
        let weak = Rc::downgrade(self);
        self.show_waiting(format!("{state:?}|{names:?}"), move || match state {
            BoardState::NotConnected => empty_note_action("Connect Jira", Some("Add a Jira account in Settings → Jira to see your boards here."), Some(("Open Settings", Box::new(open_settings)))),
            BoardState::NoToken(text) => empty_note_action("Connect Jira", Some(text), Some(("Open Settings", Box::new(open_settings)))),
            BoardState::Failed(text) => failed_note("Couldn’t load the board", text, jira::refresh_board),
            BoardState::NoBoards => empty_note("No boards", Some("This Jira account has no boards you can see.")),
            BoardState::NoSprint => empty_note_action(
                "No active sprint",
                Some("Start one in Jira, or check Backlog for what’s planned."),
                Some((
                    "Open Backlog",
                    Box::new(move || {
                        if let Some(me) = weak.upgrade() {
                            me.show_tab(BoardTab::Backlog);
                        }
                    }),
                )),
            ),
            BoardState::Empty => empty_note("Nothing on this board", Some("This board has no open work items.")),
            BoardState::Loading | BoardState::Ready => loading_columns(&names),
        });
    }

    fn render_notices(self: &Rc<Self>, view: &Rc<BoardView>, backlog: Option<&BacklogView>, visible: Option<usize>) {
        let Some(visible) = visible else {
            self.notices.empty();
            return;
        };
        let (move_error, load_error, total) = match backlog {
            Some(b) => (b.move_error.clone(), b.load_error.clone(), b.backlog.sections.iter().map(|s| s.issues.len()).sum()),
            None => (view.move_error.clone(), view.load_error.clone(), view.page.issues.len()),
        };
        let on_board = backlog.is_none();
        let hidden = total > 0 && visible == 0;
        let grouped = on_board && !self.droppable.get();
        let truncated = on_board && view.page.truncated;
        let unmapped = if on_board && !grouped { view.unmapped } else { 0 };
        let moved = self.last_moved.borrow().clone();
        let news = move_error.clone().or_else(|| load_error.clone());
        let before = self.notices.signature();
        let signature = if news.is_none() && !hidden && !grouped && !truncated && unmapped == 0 { String::new() } else { format!("{on_board}|{move_error:?}|{moved:?}|{load_error:?}|{hidden}|{grouped}|{truncated}|{unmapped}") };
        self.notices.show(signature.clone(), |b| {
            if let Some(text) = &move_error {
                let mut notice = Notice::error(text).close(move || if on_board { jira::dismiss_move_error() } else { jira::dismiss_backlog_error() });
                if let Some(url) = moved.clone() {
                    notice = notice.action("Open in Jira", move || util::open_url(&url));
                }
                b.append(&notice.build());
            }
            if let Some(text) = &load_error {
                b.append(&Notice::error(text).action("Try Again", move || if on_board { jira::refresh_board() } else { jira::refresh_backlog() }).build());
            }
            if grouped {
                b.append(&Notice::info("Jira didn’t send this board’s columns, so cards are grouped by status and can’t be moved here.").build());
            }
            if truncated {
                b.append(&Notice::info("Showing the first 1,000 work items.").build());
            }
            if unmapped > 0 {
                b.append(&Notice::info(&unmapped_text(unmapped)).build());
            }
            if hidden {
                let weak = Rc::downgrade(self);
                b.append(
                    &Notice::info("No work items match your filter.")
                        .action("Show Everyone", move || {
                            if let Some(me) = weak.upgrade() {
                                me.show_everyone();
                            }
                        })
                        .build(),
                );
            }
        });
        if let Some(text) = news.filter(|t| before != signature && !before.contains(&format!("{t:?}"))) {
            announce(&self.stack, &text, true);
        }
    }

    pub(crate) fn show_everyone(self: &Rc<Self>) {
        if let Some(id) = &jira::board_view().connection {
            jira::save_people(id, vec![]);
        }
        self.search.set_text("");
        self.schedule();
    }

    fn focused_at(&self) -> Option<(Rc<ColumnView>, u32)> {
        self.columns.borrow().iter().find_map(|c| c.rows.focused().map(|at| (c.clone(), at)))
    }

    fn focused_card(&self) -> Option<String> {
        let (column, at) = self.focused_at()?;
        Some(column.rows.get(at)?.issue.url)
    }

    fn refocus(&self, focused: Option<String>) {
        let chase = self.chase.take();
        let Some(address) = chase.or(focused) else { return };
        if self.focused_card().or_else(|| self.backlog.focused()).as_ref() != Some(&address) {
            self.focus_card(&address);
        }
    }

    pub(super) fn focus_card(&self, address: &str) {
        if self.stack.visible_child_name().as_deref() == Some("backlog") {
            return self.backlog.focus(address);
        }
        let found = self.columns.borrow().iter().find_map(|c| c.find(address).map(|at| (c.clone(), at)));
        if let Some((column, at)) = found {
            column.rows.focus(at);
            self.reveal(&column);
        }
    }

    fn reveal(&self, column: &ColumnView) {
        let Some(b) = column.widget.compute_bounds(&self.row) else { return };
        let across = self.across.hadjustment();
        let (left, right) = (b.x() as f64, (b.x() + b.width()) as f64 + 36.0);
        if left < across.value() {
            across.set_value(left);
        } else if right > across.value() + across.page_size() {
            across.set_value(right - across.page_size());
        }
    }

    pub(super) fn open_card(self: &Rc<Self>, issue: &JiraIssue) {
        let (weak, address) = (Rc::downgrade(self), issue.url.clone());
        detail::open(
            issue.clone(),
            None,
            true,
            true,
            Box::new(move || {
                let (weak, address) = (weak.clone(), address.clone());
                glib::idle_add_local_once(move || {
                    if let Some(me) = weak.upgrade().filter(|me| me.stack.is_mapped()) {
                        me.focus_card(&address);
                    }
                });
            }),
        );
    }

    fn anchor(self: &Rc<Self>, address: &str) -> Rc<Steps> {
        let (weak, address) = (Rc::downgrade(self), address.to_string());
        Steps::new(move || {
            let me = weak.upgrade()?;
            let within = me.within();
            let found = me.columns.borrow().iter().find_map(|c| c.rows.widget_at(c.find(&address)?));
            let at = found.map(|w| area_of(&w, &within)).unwrap_or_else(|| gdk::Rectangle::new(within.width() / 2, within.height() / 3, 1, 1));
            Some((within, at))
        })
    }

    pub(super) fn move_card(self: &Rc<Self>, address: &str, column: &Column, before: Option<String>, chase: bool) {
        *self.last_moved.borrow_mut() = Some(address.to_string());
        if chase {
            *self.chase.borrow_mut() = Some(address.to_string());
        }
        let (me, address, column) = (self.clone(), address.to_string(), column.clone());
        let guide = self.anchor(&address);
        rt::spawn_local(async move {
            let moved = jira::move_card(&address, &column, before.as_deref(), guide).await;
            me.settled(moved);
        });
    }

    pub(super) fn plan(self: &Rc<Self>, address: &str, sprint: Option<Sprint>) {
        *self.last_moved.borrow_mut() = Some(address.to_string());
        let (me, address) = (self.clone(), address.to_string());
        rt::spawn_local(async move {
            let moved = jira::move_in_backlog(&address, sprint).await;
            me.settled(moved);
        });
    }

    fn settled(self: &Rc<Self>, moved: Moved) {
        if let Moved::Done(text) = moved {
            announce(&self.stack, &text, false);
        }
        self.schedule();
    }

    pub(super) fn card_menu(self: &Rc<Self>, column: usize, issue: &JiraIssue, from: &gtk::Widget, x: f64, y: f64) {
        let within = self.within();
        let at = from.compute_point(&within, &gtk::graphene::Point::new(x as f32, y as f32)).map_or((x, y), |p| (p.x() as f64, p.y() as f64));
        popup(&self.menu(column, issue), &within, gdk::Rectangle::new(at.0 as i32, at.1 as i32, 1, 1));
    }

    fn menu(self: &Rc<Self>, column: usize, issue: &JiraIssue) -> Menu {
        let mut menu = Menu::ctx();
        let (weak, target) = (Rc::downgrade(self), issue.clone());
        menu.item("Open", move || {
            if let Some(me) = weak.upgrade() {
                me.open_card(&target);
            }
        });
        if self.droppable.get() {
            let busy = jira::is_moving(&issue.url);
            menu.submenu("Move to", |sub| {
                for view in self.columns.borrow().iter() {
                    let name = view.column.name.replace('_', "__");
                    if busy || view.index() == column || view.column.status_ids.is_empty() {
                        sub.disabled(&name);
                        continue;
                    }
                    let (weak, address, to) = (Rc::downgrade(self), issue.url.clone(), view.column.clone());
                    sub.item(&name, move || {
                        if let Some(me) = weak.upgrade() {
                            me.move_card(&address, &to, None, true);
                        }
                    });
                }
            });
            for (name, down) in [("Move Up", false), ("Move Down", true)] {
                if busy || self.step(column, &issue.key, down).is_none() {
                    menu.disabled(name);
                    continue;
                }
                let (weak, issue) = (Rc::downgrade(self), issue.clone());
                menu.item(name, move || {
                    if let Some(me) = weak.upgrade() {
                        me.shift(column, &issue, down);
                    }
                });
            }
        }
        end_menu(&mut menu, issue);
        menu
    }

    fn step(&self, column: usize, key: &str, down: bool) -> Option<Option<String>> {
        let columns = self.columns.borrow();
        let view = columns.get(column)?;
        jira::neighbour_step(&view.keys(), &jira::column_keys(&jira::board_view().page.issues, &view.column), key, down)
    }

    fn shift(self: &Rc<Self>, column: usize, issue: &JiraIssue, down: bool) {
        let Some(before) = self.step(column, &issue.key, down) else { return };
        let Some(to) = self.columns.borrow().get(column).map(|c| c.column.clone()) else { return };
        self.move_card(&issue.url, &to, before, true);
    }

    fn beside(&self, column: usize, right: bool, test: impl Fn(&ColumnView) -> bool) -> Option<Rc<ColumnView>> {
        let columns = self.columns.borrow();
        let mut at = column;
        loop {
            at = if right { at + 1 } else { at.checked_sub(1)? };
            let next = columns.get(at)?;
            if test(next) {
                return Some(next.clone());
            }
        }
    }

    fn key(self: &Rc<Self>, key: gdk::Key, modifiers: gdk::ModifierType) -> bool {
        let Some((column, at)) = self.focused_at() else { return false };
        let Some(card) = column.rows.get(at) else { return false };
        let used = modifiers & (gdk::ModifierType::SHIFT_MASK | gdk::ModifierType::ALT_MASK | gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SUPER_MASK);
        if wants_menu(key, used) {
            if let Some(widget) = column.rows.widget_at(at) {
                let within = self.within();
                popup(&self.menu(column.index(), &card.issue), &within, area_of(&widget, &within));
            }
            return true;
        }
        let sideways = match key {
            gdk::Key::Left | gdk::Key::KP_Left => Some(false),
            gdk::Key::Right | gdk::Key::KP_Right => Some(true),
            _ => None,
        };
        if used == gdk::ModifierType::SHIFT_MASK | gdk::ModifierType::ALT_MASK {
            let vertical = matches!(key, gdk::Key::Up | gdk::Key::Down | gdk::Key::KP_Up | gdk::Key::KP_Down);
            if sideways.is_none() && !vertical {
                return false;
            }
            if !self.droppable.get() || jira::is_moving(&card.issue.url) || dragged().is_some() {
                return true;
            }
            match sideways {
                Some(right) => {
                    if let Some(next) = self.beside(column.index(), right, |c| !c.column.status_ids.is_empty()) {
                        self.move_card(&card.issue.url, &next.column, None, true);
                    }
                }
                None => self.shift(column.index(), &card.issue, matches!(key, gdk::Key::Down | gdk::Key::KP_Down)),
            }
            return true;
        }
        let Some(right) = sideways.filter(|_| used.is_empty()) else { return false };
        if let Some(next) = self.beside(column.index(), right, |c| c.rows.len() > 0) {
            next.rows.focus(at.min(next.rows.len() as u32 - 1));
            self.reveal(&next);
        }
        true
    }

    pub(crate) fn move_to(self: &Rc<Self>, key: &str, column: &str) -> bool {
        let view = jira::board_view();
        let issue = view.page.issues.iter().find(|i| i.key == key);
        let to = view.page.columns.iter().find(|c| c.name == column);
        let (Some(issue), Some(to)) = (issue, to) else { return false };
        self.move_card(&issue.url, to, None, false);
        true
    }

    pub(crate) fn open_key(self: &Rc<Self>, key: &str) -> bool {
        let view = jira::board_view();
        match view.page.issues.iter().find(|i| i.key == key) {
            Some(issue) => {
                self.open_card(issue);
                true
            }
            None => false,
        }
    }

    pub(crate) fn toggle_backlog_section(&self, sprint: Option<i64>) {
        let view = jira::board_view();
        let place = format!("{}|{}", view.connection.as_deref().unwrap_or_default(), view.page.board.as_ref().map(|b| b.id).unwrap_or_default());
        self.backlog.toggle(&super::backlog::section_id(&place, sprint));
    }

    pub(crate) fn widget(&self) -> Option<gtk::Widget> {
        self.root.upgrade().map(|r| r.upcast())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn board_menu_rows_name_the_project_and_type() {
        assert_eq!(board_note(Some("WEB"), "scrum"), "WEB · Scrum");
        assert_eq!(board_note(None, "kanban"), "Kanban");
        assert_eq!(board_note(Some("WEB"), ""), "WEB");
    }

    #[test]
    fn hidden_work_items_are_counted_in_words() {
        assert_eq!(unmapped_text(1), "1 work item has a status that isn’t on this board.");
        assert_eq!(unmapped_text(3), "3 work items have a status that isn’t on this board.");
    }

    #[test]
    fn the_first_tab_follows_the_board_type() {
        assert_eq!(first_tab_name(true), "Active sprint");
        assert_eq!(first_tab_name(false), "Board");
    }
}
