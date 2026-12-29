use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::path::PathBuf;
use std::rc::{Rc, Weak};
use std::time::Duration;

use adw::prelude::*;
use gtk::{gdk, glib};
use serde_json::{Map, Value};

use crate::claude::chat::{self, ChatImage, ChatItem, ChatSession, ChatText, Event, PermissionRequest, ToolCall, ToolStatus};
use crate::claude::sessions::{self, SessionInfo};
use crate::claude::tool_groups::{self, relative, tool_summary, tool_title, DisplayItem, ToolStep};
use crate::claude::workspace::{Tab, WsEvent};
use crate::claude::{accounts, payload, prompt_library, relogin, rewind, session_cost, ship, ClaudeMode, TabKind};
use crate::diff::{DiffLine, LineKind};
use crate::ui::claude::composer_worktree::{auto_send_switch, ComposerWorktree};
use crate::ui::claude::fold;
use crate::ui::markdown;
use crate::ui::menu::Menu;
use crate::ui::pr::files::line_widget;
use crate::ui::widgets::*;
use crate::{app, util};

struct Rendered {
    sig: String,
    ids: Vec<String>,
    widget: gtk::Widget,
}

pub struct ChatView {
    pub widget: gtk::Box,
    tab: Rc<Tab>,
    chat: Rc<ChatSession>,
    items_box: gtk::Box,
    rendered: RefCell<Vec<Rendered>>,
    welcome: gtk::Box,
    welcome_key: RefCell<String>,
    working: gtk::Box,
    working_label: gtk::Label,
    working_time: gtk::Label,
    error_box: gtk::Box,
    budget_box: gtk::Box,
    budget_key: RefCell<String>,
    pr_card: gtk::Box,
    pr_key: RefCell<Option<String>>,
    sleeping: gtk::Box,
    permission_bar: gtk::Box,
    permission_wanted: Cell<bool>,
    permission_card: RefCell<Option<glib::WeakRef<gtk::Box>>>,
    todo_bar: gtk::Box,
    todo_key: RefCell<String>,
    todo_open: Cell<bool>,
    scroller: gtk::ScrolledWindow,
    jump: gtk::Revealer,
    jump_button: gtk::Button,
    jump_badge: gtk::Label,
    away_count: Cell<Option<usize>>,
    scroll_anim: RefCell<Option<adw::TimedAnimation>>,
    stick: Cell<bool>,
    scrolling: Cell<bool>,
    last_value: Cell<f64>,
    read_anchor: RefCell<Option<(glib::WeakRef<gtk::Widget>, f64)>>,
    last_width: Cell<i32>,
    dirty_texts: RefCell<Vec<String>>,
    flush_scheduled: Cell<bool>,
    markdowns: RefCell<std::collections::HashMap<String, Rc<markdown::MarkdownView>>>,
    relogin_waiting: Cell<bool>,
    relogin_error: RefCell<Option<String>>,
    composer: Rc<ChatComposer>,
}

thread_local! {
    static LAST: RefCell<Weak<ChatView>> = const { RefCell::new(Weak::new()) };
}

pub fn last() -> Option<Rc<ChatView>> {
    LAST.with(|l| l.borrow().upgrade())
}

fn diff_lines(c: &ToolCall) -> Vec<DiffLine> {
    let mut out = vec![];
    let mut idx = 0;
    if let Some(patch) = c.structured.borrow().as_ref().and_then(|s| s.get("structuredPatch")).and_then(|p| p.as_array()).filter(|p| !p.is_empty()) {
        for hunk in patch {
            let mut old = hunk.get("oldStart").and_then(|v| v.as_i64()).unwrap_or(1);
            let mut new = hunk.get("newStart").and_then(|v| v.as_i64()).unwrap_or(1);
            for l in hunk.get("lines").and_then(|v| v.as_array()).cloned().unwrap_or_default() {
                let l = l.as_str().unwrap_or("").to_string();
                let body: String = l.chars().skip(1).collect();
                match l.chars().next() {
                    Some('+') => {
                        out.push(DiffLine { id: idx, kind: LineKind::Add, text: body, old_line: None, new_line: Some(new), word: None, outside: false });
                        new += 1;
                    }
                    Some('-') => {
                        out.push(DiffLine { id: idx, kind: LineKind::Del, text: body, old_line: Some(old), new_line: None, word: None, outside: false });
                        old += 1;
                    }
                    _ => {
                        out.push(DiffLine { id: idx, kind: LineKind::Context, text: body, old_line: Some(old), new_line: Some(new), word: None, outside: false });
                        old += 1;
                        new += 1;
                    }
                }
                idx += 1;
            }
        }
        return out;
    }
    if c.name == "Write" {
        for (n, l) in c.string("content").unwrap_or_default().split('\n').enumerate() {
            out.push(DiffLine { id: idx, kind: LineKind::Add, text: l.to_string(), old_line: None, new_line: Some(n as i64 + 1), word: None, outside: false });
            idx += 1;
        }
        return out;
    }
    let input = c.input.borrow();
    let edits: Vec<Map<String, Value>> = if c.name == "MultiEdit" {
        input.get("edits").and_then(|e| e.as_array()).map(|a| a.iter().filter_map(|x| x.as_object().cloned()).collect()).unwrap_or_default()
    } else {
        vec![input.clone()]
    };
    for e in edits {
        for l in e.get("old_string").and_then(|v| v.as_str()).unwrap_or("").split('\n') {
            out.push(DiffLine { id: idx, kind: LineKind::Del, text: l.to_string(), old_line: None, new_line: None, word: None, outside: false });
            idx += 1;
        }
        for l in e.get("new_string").and_then(|v| v.as_str()).unwrap_or("").split('\n') {
            out.push(DiffLine { id: idx, kind: LineKind::Add, text: l.to_string(), old_line: None, new_line: None, word: None, outside: false });
            idx += 1;
        }
    }
    out
}

fn tool_diff_stat(c: &ToolCall) -> Option<(i64, i64)> {
    if let Some(patch) = c.structured.borrow().as_ref().and_then(|s| s.get("structuredPatch")).and_then(|p| p.as_array()).filter(|p| !p.is_empty()) {
        let lines: Vec<String> = patch.iter().flat_map(|h| h.get("lines").and_then(|l| l.as_array()).cloned().unwrap_or_default()).filter_map(|l| l.as_str().map(|s| s.to_string())).collect();
        return Some((lines.iter().filter(|l| l.starts_with('+')).count() as i64, lines.iter().filter(|l| l.starts_with('-')).count() as i64));
    }
    if c.name == "Write" {
        if let Some(content) = c.string("content") {
            return Some((content.split('\n').count() as i64, 0));
        }
    }
    None
}

pub fn hand_off_scroll(inner: &gtk::ScrolledWindow) {
    let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::VERTICAL);
    scroll.set_propagation_phase(gtk::PropagationPhase::Capture);
    let w = inner.downgrade();
    scroll.connect_scroll(move |c, _, dy| {
        let Some(inner) = w.upgrade() else { return glib::Propagation::Proceed };
        if dy == 0.0 || c.current_event_state().contains(gdk::ModifierType::SHIFT_MASK) {
            return glib::Propagation::Proceed;
        }
        let adj = inner.vadjustment();
        let max = adj.upper() - adj.page_size();
        let scrollable = max - adj.lower() > 1.0;
        let at_edge = if dy < 0.0 { adj.value() <= adj.lower() + 0.5 } else { adj.value() >= max - 0.5 };
        if scrollable && !at_edge {
            return glib::Propagation::Proceed;
        }
        let Some(outer) = inner.parent().and_then(|p| p.ancestor(gtk::ScrolledWindow::static_type())).and_then(|o| o.downcast::<gtk::ScrolledWindow>().ok()) else {
            return glib::Propagation::Proceed;
        };
        let oadj = outer.vadjustment();
        let step = if c.unit() == gdk::ScrollUnit::Wheel { oadj.page_size().powf(2.0 / 3.0) } else { 1.0 };
        let omax = (oadj.upper() - oadj.page_size()).max(oadj.lower());
        oadj.set_value((oadj.value() + dy * step).clamp(oadj.lower(), omax));
        glib::Propagation::Stop
    });
    inner.add_controller(scroll);
}

pub fn mono_output(text: &str, color: &str, max_height: i32) -> gtk::ScrolledWindow {
    let shown: String = text.chars().take(200_000).collect();
    let view = gtk::TextView::new();
    view.set_editable(false);
    view.set_cursor_visible(false);
    view.set_monospace(true);
    view.set_wrap_mode(gtk::WrapMode::None);
    view.set_top_margin(8);
    view.set_bottom_margin(8);
    view.set_left_margin(8);
    view.set_right_margin(8);
    view.add_css_class("chat-output");
    view.add_css_class(color);
    view.buffer().set_text(shown.trim_end_matches('\n'));
    let s = gtk::ScrolledWindow::new();
    s.set_policy(gtk::PolicyType::Automatic, gtk::PolicyType::Automatic);
    s.set_propagate_natural_height(true);
    s.set_max_content_height(max_height);
    s.set_hexpand(true);
    s.add_css_class("chat-output-scroll");
    s.set_child(Some(&view));
    hand_off_scroll(&s);
    s
}

pub fn tool_stop_button(chat: &Rc<ChatSession>, call: &Rc<ToolCall>) -> gtk::Button {
    let b = gtk::Button::new();
    b.set_child(Some(&crate::icons::image("sy-stop-symbolic", 10)));
    b.add_css_class("flat");
    b.add_css_class("chat-stop");
    b.set_valign(gtk::Align::Center);
    b.set_tooltip_text(Some(if call.task_id.borrow().is_some() { "Stop this task" } else { "Stop — interrupts Claude's current turn" }));
    set_label(&b, "Stop");
    let (chat, call) = (Rc::downgrade(chat), Rc::downgrade(call));
    b.connect_clicked(move |btn| {
        if let (Some(chat), Some(call)) = (chat.upgrade(), call.upgrade()) {
            btn.set_sensitive(false);
            chat.stop_task(&call);
        }
    });
    b
}

fn task_state_label(c: &ToolCall) -> Option<gtk::Label> {
    if !chat::TASK_TOOLS.contains(&c.name.as_str()) {
        return None;
    }
    match c.task_state() {
        chat::TaskState::Stopping => Some(label_with("Stopping…", &["sy-muted", "sy-small"])),
        chat::TaskState::Stopped if c.task_status.borrow().is_some() => Some(label_with("Stopped", &["sy-muted", "sy-small"])),
        _ => None,
    }
}

fn output_view(text: Option<&str>, title: Option<&str>) -> Option<gtk::Widget> {
    let text = text?;
    if text.trim().is_empty() {
        return None;
    }
    let b = vbox(4);
    if let Some(t) = title {
        b.append(&label_with(t, &["sy-muted", "sy-small", "sy-bold"]));
    }
    b.append(&mono_output(text, "sy-muted", 260));
    Some(b.upcast())
}

fn todo_list(todos: &[Value]) -> gtk::Box {
    let b = vbox(4);
    for t in todos {
        let status = t.get("status").and_then(|s| s.as_str()).unwrap_or("pending");
        let row = hbox(8);
        let (icon_name, color) = match status {
            "completed" => ("sy-check-symbolic", "green"),
            "in_progress" => ("sy-clock-symbolic", "sky"),
            _ => ("sy-dot-symbolic", "dim"),
        };
        row.append(&colored_icon(icon_name, 12, color));
        let text = t.get("content").or_else(|| t.get("subject")).and_then(|c| c.as_str()).unwrap_or("");
        let l = if status == "completed" { markdown_strike(text) } else { label_with(text, &["sy-text"]) };
        l.set_wrap(true);
        row.append(&l);
        b.append(&row);
    }
    b
}

fn markdown_strike(text: &str) -> gtk::Label {
    let l = gtk::Label::new(None);
    l.set_markup(&format!("<s>{}</s>", util::markup_esc(text)));
    l.add_css_class("sy-muted");
    l.set_xalign(0.0);
    l
}

fn actions_row() -> gtk::Box {
    let b = hbox(2);
    b.add_css_class("chat-actions");
    b.set_can_target(false);
    b
}

fn action_button(icon_name: &str, tip: &str) -> gtk::Button {
    let b = gtk::Button::new();
    b.add_css_class("flat");
    b.set_child(Some(&crate::icons::image(icon_name, 14)));
    b.set_tooltip_text(Some(tip));
    b
}

fn copy_button(text: impl Fn() -> String + 'static) -> gtk::Button {
    let b = action_button("edit-copy-symbolic", "Copy");
    b.connect_clicked(move |btn| {
        util::copy(&text());
        btn.set_child(Some(&crate::icons::image("sy-check-symbolic", 14)));
        let weak = btn.downgrade();
        glib::timeout_add_local_once(Duration::from_millis(1200), move || {
            if let Some(btn) = weak.upgrade() {
                btn.set_child(Some(&crate::icons::image("edit-copy-symbolic", 14)));
            }
        });
    });
    b
}

fn linger_hover(target: &impl IsA<gtk::Widget>, actions: &gtk::Box, enabled: impl Fn() -> bool + 'static) {
    let timer: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
    let motion = gtk::EventControllerMotion::new();
    let (t, a) = (timer.clone(), actions.downgrade());
    motion.connect_enter(move |_, _, _| {
        if let Some(id) = t.borrow_mut().take() {
            id.remove();
        }
        if let Some(a) = a.upgrade() {
            if enabled() {
                a.add_css_class("shown");
                a.set_can_target(true);
            }
        }
    });
    let (t, a) = (timer, actions.downgrade());
    motion.connect_leave(move |_| {
        if let Some(id) = t.borrow_mut().take() {
            id.remove();
        }
        let (t2, a2) = (t.clone(), a.clone());
        let id = glib::timeout_add_local_once(Duration::from_millis(600), move || {
            t2.borrow_mut().take();
            if let Some(a) = a2.upgrade() {
                a.remove_css_class("shown");
                a.set_can_target(false);
            }
        });
        *t.borrow_mut() = Some(id);
    });
    target.add_controller(motion);
}

fn status_glyph(c: &ToolCall, pending_permission: bool) -> Option<gtk::Widget> {
    match c.status.get() {
        ToolStatus::Running if pending_permission => Some(colored_icon("sy-attention-symbolic", 14, "amber").upcast()),
        ToolStatus::Running => Some(wake_spinner(12).upcast()),
        ToolStatus::Done => None,
        ToolStatus::Error => Some(colored_icon("sy-x-symbolic", 14, "red").upcast()),
        ToolStatus::Denied => Some(colored_icon("sy-issue-skip-symbolic", 14, "amber").upcast()),
    }
}

impl ChatView {
    pub fn new(tab: Rc<Tab>) -> Rc<Self> {
        let chat = tab.chat.clone().expect("chat tab");
        let items_box = vbox(14);
        margins(&items_box, 16, 20, 16, 20);
        let clamp = adw::Clamp::new();
        clamp.set_maximum_size(920);
        clamp.set_tightening_threshold(700);
        let column = vbox(14);
        column.append(&items_box);
        clamp.set_child(Some(&column));
        let scroller = gtk::ScrolledWindow::new();
        scroller.set_hscrollbar_policy(gtk::PolicyType::Never);
        scroller.set_child(Some(&clamp));
        scroller.set_vexpand(true);
        scroller.add_css_class("chat-scroller");

        let welcome = vbox(14);
        welcome.add_css_class("chat-welcome");
        margins(&welcome, 16, 20, 0, 20);
        column.prepend(&welcome);

        let pr_card = vbox(0);
        pr_card.set_visible(false);
        margins(&pr_card, 0, 20, 0, 20);
        column.append(&pr_card);

        let working = hbox(8);
        working.append(&wake_spinner(14));
        let working_label = label_with("Working…", &["sy-muted"]);
        working.append(&working_label);
        let working_time = label_with("", &["sy-dim", "sy-small", "sy-mono"]);
        working.append(&working_time);
        working.append(&spacer());
        let stop = button("Stop");
        let c = chat.clone();
        stop.connect_clicked(move |_| c.interrupt());
        working.append(&stop);
        working.set_visible(false);
        let error_box = vbox(8);
        error_box.add_css_class("chat-error");
        error_box.set_visible(false);
        let budget_box = vbox(8);
        budget_box.add_css_class("chat-error");
        budget_box.set_visible(false);
        column.append(&working);
        column.append(&budget_box);
        column.append(&error_box);
        margins(&working, 0, 20, 0, 20);
        margins(&budget_box, 0, 20, 16, 20);
        margins(&error_box, 0, 20, 16, 20);

        let jump_button = gtk::Button::new();
        jump_button.add_css_class("chat-jump");
        jump_button.set_child(Some(&crate::icons::image("sy-down-symbolic", 18)));
        jump_button.set_tooltip_text(Some("Jump to the latest message"));
        set_label(&jump_button, "Jump to the latest message");
        let jump_badge = label_with("", &["chat-jump-badge"]);
        jump_badge.set_halign(gtk::Align::End);
        jump_badge.set_valign(gtk::Align::Start);
        jump_badge.set_can_target(false);
        jump_badge.set_visible(false);
        let jump_overlay = gtk::Overlay::new();
        jump_overlay.set_child(Some(&jump_button));
        jump_overlay.add_overlay(&jump_badge);
        let jump = gtk::Revealer::new();
        jump.set_transition_type(gtk::RevealerTransitionType::Crossfade);
        jump.set_transition_duration(220);
        jump.set_child(Some(&jump_overlay));
        jump.set_halign(gtk::Align::Center);
        jump.set_valign(gtk::Align::End);
        jump.set_margin_bottom(16);
        jump.set_can_target(false);
        let scroll_overlay = gtk::Overlay::new();
        scroll_overlay.set_child(Some(&scroller));
        scroll_overlay.add_overlay(&jump);
        scroll_overlay.set_vexpand(true);

        let sleeping = hbox(8);
        sleeping.add_css_class("banner-box");
        sleeping.add_css_class("indigo");
        margins(&sleeping, 0, 12, 0, 12);
        sleeping.append(&colored_icon("sy-moon-symbolic", 14, "indigo"));
        let sl = wrap_label("Session is sleeping — process stopped, memory freed. A new message resumes it.", &["sy-muted"]);
        sl.set_hexpand(true);
        sleeping.append(&sl);
        let wake = button("Wake up");
        let c = chat.clone();
        wake.connect_clicked(move |_| c.wake());
        sleeping.append(&wake);
        sleeping.set_visible(false);

        let permission_bar = hbox(6);
        permission_bar.add_css_class("banner-box");
        permission_bar.add_css_class("amber");
        margins(&permission_bar, 6, 12, 0, 12);
        permission_bar.set_visible(false);

        let todo_bar = vbox(0);
        todo_bar.add_css_class("chat-todo");
        margins(&todo_bar, 6, 12, 0, 12);
        todo_bar.set_visible(false);

        let composer = ChatComposer::new(tab.clone(), chat.clone());
        let widget = vbox(0);
        widget.add_css_class("sy-panel-pane");
        widget.append(&scroll_overlay);
        widget.append(&sleeping);
        widget.append(&permission_bar);
        widget.append(&todo_bar);
        widget.append(&composer.widget);
        widget.add_css_class("chat-drop-zone");
        let drop = gtk::DropTarget::new(gdk::FileList::static_type(), gdk::DragAction::COPY);
        let drop_composer = Rc::downgrade(&composer);
        drop.connect_drop(move |_, value, _, _| {
            let Some(composer) = drop_composer.upgrade() else { return false };
            let Ok(list) = value.get::<gdk::FileList>() else { return false };
            for f in list.files() {
                if let Some(p) = f.path() {
                    composer.add_image_path(&p);
                }
            }
            true
        });
        widget.add_controller(drop);

        let me = Rc::new(ChatView {
            widget,
            tab,
            chat: chat.clone(),
            items_box,
            rendered: RefCell::new(vec![]),
            welcome,
            welcome_key: RefCell::new(String::new()),
            working,
            working_label,
            working_time,
            error_box,
            budget_box,
            budget_key: RefCell::new(String::new()),
            pr_card,
            pr_key: RefCell::new(None),
            sleeping,
            permission_bar,
            permission_wanted: Cell::new(false),
            permission_card: RefCell::new(None),
            todo_bar,
            todo_key: RefCell::new(String::new()),
            todo_open: Cell::new(false),
            scroller,
            jump,
            jump_button: jump_button.clone(),
            jump_badge,
            away_count: Cell::new(None),
            scroll_anim: RefCell::new(None),
            stick: Cell::new(true),
            scrolling: Cell::new(false),
            last_value: Cell::new(0.0),
            read_anchor: RefCell::new(None),
            last_width: Cell::new(0),
            dirty_texts: RefCell::new(vec![]),
            flush_scheduled: Cell::new(false),
            markdowns: RefCell::new(std::collections::HashMap::new()),
            relogin_waiting: Cell::new(false),
            relogin_error: RefCell::new(None),
            composer,
        });
        let w = Rc::downgrade(&me);
        jump_button.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.glide_to_end();
            }
        });
        let w = Rc::downgrade(&me);
        me.scroller.vadjustment().connect_value_changed(move |adj| {
            if let Some(me) = w.upgrade() {
                me.on_scrolled(adj);
                me.sync_permission_bar();
            }
        });
        let w = Rc::downgrade(&me);
        me.scroller.vadjustment().connect_changed(move |_| {
            if let Some(me) = w.upgrade() {
                me.keep_reading_position();
                me.scroll_down();
                me.sync_permission_bar();
            }
        });
        let w = Rc::downgrade(&me);
        chat.changed.connect(move |e| match w.upgrade() {
            Some(me) => {
                me.on_event(e);
                true
            }
            None => false,
        });
        let w = Rc::downgrade(&me);
        me.tab.git.changed.connect(move |_| match w.upgrade() {
            Some(me) => {
                me.render_welcome();
                true
            }
            None => false,
        });
        if let Some(a) = app::try_get() {
            let w = Rc::downgrade(&me);
            a.claude.changed.connect(move |e| match w.upgrade() {
                Some(me) => {
                    if matches!(e, WsEvent::Projects) {
                        me.render_welcome();
                    }
                    true
                }
                None => false,
            });
        }
        let w = Rc::downgrade(&me);
        glib::timeout_add_seconds_local(1, move || match w.upgrade() {
            Some(me) => {
                if let Some(start) = me.chat.turn_started.get() {
                    if me.chat.busy.get() {
                        me.working_time.set_text(&format!("{}s", start.elapsed().as_secs()));
                    }
                }
                glib::ControlFlow::Continue
            }
            None => glib::ControlFlow::Break,
        });
        me.reset();
        me.render_state();
        LAST.with(|l| *l.borrow_mut() = Rc::downgrade(&me));
        me
    }

    pub fn worktree(&self) -> &ComposerWorktree {
        &self.composer.worktree
    }

    pub fn sends_now(&self) -> bool {
        self.composer.auto_send.is_mapped() && self.composer.auto_send.is_active()
    }

    fn on_event(self: &Rc<Self>, e: &Event) {
        match e {
            Event::Reset => self.reset(),
            Event::Appended => {
                self.sync(&HashSet::new());
                let sent = matches!(self.chat.items.borrow().last(), Some(ChatItem::User { .. }));
                if sent {
                    self.jump_to_bottom();
                } else {
                    self.scroll_down();
                }
                self.update_jump();
            }
            Event::Updated(id) => {
                self.dirty_texts.borrow_mut().push(id.clone());
                self.schedule_flush();
            }
            Event::State => self.render_state(),
        }
    }

    fn schedule_flush(self: &Rc<Self>) {
        if self.flush_scheduled.replace(true) {
            return;
        }
        let w = Rc::downgrade(self);
        glib::timeout_add_local_once(Duration::from_millis(80), move || {
            if let Some(me) = w.upgrade() {
                let _span = crate::diagnostics::ui_span("chat.flush");
                me.flush_scheduled.set(false);
                let ids: Vec<String> = std::mem::take(&mut *me.dirty_texts.borrow_mut());
                let mut dirty = HashSet::new();
                for id in ids {
                    dirty.insert(format!("t{id}"));
                    dirty.insert(format!("k{id}"));
                    dirty.insert(id);
                }
                me.sync(&dirty);
                me.scroll_down();
            }
        });
    }

    fn refresh(self: &Rc<Self>, id: String) {
        let mut dirty = HashSet::new();
        dirty.insert(id);
        self.sync(&dirty);
    }

    fn reset(self: &Rc<Self>) {
        clear(&self.items_box);
        self.rendered.borrow_mut().clear();
        self.markdowns.borrow_mut().clear();
        self.sync(&HashSet::new());
        self.jump_to_bottom();
    }

    fn sync(self: &Rc<Self>, dirty: &HashSet<String>) {
        let (display, total) = {
            let items = self.chat.items.borrow();
            (tool_groups::build(&items), items.len())
        };
        let first_diff = {
            let r = self.rendered.borrow();
            let mut i = 0;
            while i < r.len() && i < display.len() && r[i].sig == display[i].signature() {
                i += 1;
            }
            i
        };
        if !dirty.is_empty() {
            for (i, d) in display.iter().enumerate().take(first_diff) {
                let hit = self.rendered.borrow()[i].ids.iter().any(|id| dirty.contains(id));
                if hit {
                    self.refresh_entry(i, d);
                }
            }
        }
        let removed: Vec<Rendered> = self.rendered.borrow_mut().drain(first_diff..).collect();
        for r in removed {
            self.items_box.remove(&r.widget);
            let mut m = self.markdowns.borrow_mut();
            for id in &r.ids {
                m.remove(id);
            }
        }
        for d in &display[first_diff..] {
            let w = self.entry_widget(d);
            self.items_box.append(&w);
            self.rendered.borrow_mut().push(Rendered { sig: d.signature(), ids: d.item_ids(), widget: w });
        }
        self.welcome.set_visible(total == 0);
        if total == 0 {
            self.render_welcome();
        }
        self.render_todos();
    }

    fn refresh_entry(self: &Rc<Self>, i: usize, d: &DisplayItem) {
        if let DisplayItem::Item(item @ ChatItem::Text(t)) = d {
            let view = self.markdowns.borrow().get(&item.id()).cloned();
            if let Some(view) = view {
                view.set_text(&t.text.borrow());
                return;
            }
        }
        let new = self.entry_widget(d);
        let old = self.rendered.borrow()[i].widget.clone();
        self.items_box.insert_child_after(&new, Some(&old));
        self.items_box.remove(&old);
        self.rendered.borrow_mut()[i].widget = new;
    }

    fn entry_widget(self: &Rc<Self>, d: &DisplayItem) -> gtk::Widget {
        match d {
            DisplayItem::Item(item) => self.item_widget(item),
            DisplayItem::Tools { id, steps } => self.group_widget(id, steps),
        }
    }

    fn set_stick(&self, v: bool) {
        if self.stick.replace(v) != v {
            self.update_jump();
        }
    }

    fn update_jump(&self) {
        let total = self.chat.items.borrow().len();
        let show = !self.stick.get() && total > 0;
        if !show {
            self.away_count.set(None);
        } else if self.away_count.get().is_none() {
            self.away_count.set(Some(total));
        }
        let fresh = total.saturating_sub(self.away_count.get().unwrap_or(total));
        self.jump_badge.set_visible(fresh > 0);
        self.jump_badge.set_text(&if fresh > 99 { "99+".to_string() } else { fresh.to_string() });
        if fresh > 0 {
            self.jump_button.add_css_class("fresh");
            self.jump_button.set_tooltip_text(Some(&format!("{fresh} new — jump to the latest message")));
        } else {
            self.jump_button.remove_css_class("fresh");
            self.jump_button.set_tooltip_text(Some("Jump to the latest message"));
        }
        if self.jump.reveals_child() != show {
            self.jump.set_reveal_child(show);
        }
        self.jump.set_can_target(show);
    }

    fn on_scrolled(&self, adj: &gtk::Adjustment) {
        let value = adj.value();
        let previous = self.last_value.replace(value);
        if self.scrolling.get() {
            return;
        }
        let distance = adj.upper() - adj.page_size() - value;
        if distance <= 1.0 {
            self.set_stick(true);
        } else if value < previous {
            self.set_stick(false);
            if let Some(anim) = self.scroll_anim.borrow_mut().take() {
                anim.pause();
            }
        } else if distance <= 40.0 {
            self.set_stick(true);
        }
        self.capture_anchor();
    }

    fn capture_anchor(&self) {
        if self.stick.get() {
            self.read_anchor.replace(None);
            return;
        }
        let mut kids = vec![];
        let mut next = self.items_box.first_child();
        while let Some(w) = next {
            next = w.next_sibling();
            kids.push(w);
        }
        let bounds = |w: &gtk::Widget| w.compute_bounds(&self.scroller);
        let (mut lo, mut hi) = (0, kids.len());
        while lo < hi {
            let mid = (lo + hi) / 2;
            if bounds(&kids[mid]).is_some_and(|b| b.y() + b.height() > 0.0) {
                hi = mid;
            } else {
                lo = mid + 1;
            }
        }
        let anchor = kids.get(lo).and_then(|w| bounds(w).map(|b| (w.downgrade(), b.y() as f64)));
        self.read_anchor.replace(anchor);
    }

    fn keep_reading_position(self: &Rc<Self>) {
        let width = self.scroller.width();
        if self.last_width.replace(width) == width || self.stick.get() || self.read_anchor.borrow().is_none() {
            return;
        }
        let w = Rc::downgrade(self);
        glib::idle_add_local_once(move || {
            let Some(me) = w.upgrade().filter(|me| !me.stick.get()) else { return };
            let Some((widget, top)) = me.read_anchor.borrow().as_ref().and_then(|(r, top)| r.upgrade().map(|w| (w, *top))) else { return };
            let Some(now) = widget.compute_bounds(&me.scroller) else { return };
            let delta = now.y() as f64 - top;
            if delta.abs() < 0.5 {
                return;
            }
            let adj = me.scroller.vadjustment();
            me.scrolling.set(true);
            adj.set_value(adj.value() + delta);
            me.last_value.set(adj.value());
            me.scrolling.set(false);
        });
    }

    fn scroll_to_end(&self) {
        let adj = self.scroller.vadjustment();
        self.scrolling.set(true);
        adj.set_value(adj.upper());
        self.last_value.set(adj.value());
        self.scrolling.set(false);
    }

    fn glide_to_end(self: &Rc<Self>) {
        self.set_stick(true);
        let adj = self.scroller.vadjustment();
        let from = adj.value();
        let to = adj.upper() - adj.page_size();
        if to - from < 2.0 {
            self.scroll_to_end();
            return;
        }
        let duration = (250.0 + (to - from) / 12.0).min(550.0) as u32;
        let w = Rc::downgrade(self);
        let target = adw::CallbackAnimationTarget::new(move |v| {
            if let Some(me) = w.upgrade() {
                let adj = me.scroller.vadjustment();
                me.scrolling.set(true);
                adj.set_value(v);
                me.last_value.set(adj.value());
                me.scrolling.set(false);
            }
        });
        let anim = adw::TimedAnimation::new(&self.scroller, from, to, duration, target);
        anim.set_easing(adw::Easing::EaseOutCubic);
        let w = Rc::downgrade(self);
        anim.connect_done(move |_| {
            if let Some(me) = w.upgrade() {
                me.scroll_anim.borrow_mut().take();
                if me.stick.get() {
                    me.scroll_to_end();
                }
            }
        });
        let old = self.scroll_anim.borrow_mut().take();
        if let Some(old) = old {
            old.pause();
        }
        *self.scroll_anim.borrow_mut() = Some(anim.clone());
        anim.play();
    }

    fn scroll_down(self: &Rc<Self>) {
        if !self.stick.get() || self.scroll_anim.borrow().is_some() {
            return;
        }
        let w = Rc::downgrade(self);
        glib::idle_add_local_once(move || {
            if let Some(me) = w.upgrade().filter(|me| me.stick.get()) {
                me.scroll_to_end();
            }
        });
    }

    fn jump_to_bottom(self: &Rc<Self>) {
        self.set_stick(true);
        for delay in [50u64, 200, 500] {
            let w = Rc::downgrade(self);
            glib::timeout_add_local_once(Duration::from_millis(delay), move || {
                if let Some(me) = w.upgrade().filter(|me| me.stick.get()) {
                    me.scroll_to_end();
                }
            });
        }
    }

    fn render_state(self: &Rc<Self>) {
        let c = &self.chat;
        self.working.set_visible(c.busy.get());
        self.working_label.set_text(&c.status.borrow().clone().unwrap_or_else(|| if c.pending_count() > 0 { "Waiting for you".into() } else { "Working…".into() }));
        if !c.busy.get() {
            self.working_time.set_text("");
        }
        self.render_budget();
        self.render_error();
        self.render_created_pr();
        self.sleeping.set_visible(c.sleeping.get() && !c.running.get());
        clear(&self.permission_bar);
        let pending = c.pending.borrow().iter().find(|p| !p.resolved.get()).cloned();
        match pending {
            Some(p) => {
                self.permission_wanted.set(true);
                self.permission_bar.append(&status_icon("sy-attention-symbolic", 14, "amber", "Needs your input"));
                if p.tool_name == "AskUserQuestion" || p.tool_name == "ExitPlanMode" {
                    let l = label_with(if p.tool_name == "AskUserQuestion" { "Your agent asked a question" } else { "Your agent is waiting for plan approval" }, &["sy-text"]);
                    l.set_hexpand(true);
                    self.permission_bar.append(&l);
                } else {
                    let l = ellipsized(&format!("Your agent needs permission: {}", p.tool_name), &["sy-text"]);
                    l.set_hexpand(true);
                    self.permission_bar.append(&l);
                }
                let show = flat("Show");
                show.set_tooltip_text(Some("Scroll to the request"));
                let w = Rc::downgrade(self);
                show.connect_clicked(move |_| {
                    if let Some(me) = w.upgrade() {
                        me.reveal_permission_card();
                    }
                });
                self.permission_bar.append(&show);
                if p.tool_name != "AskUserQuestion" && p.tool_name != "ExitPlanMode" {
                    let allow = suggested("Allow");
                    let (c1, p1) = (c.clone(), p.clone());
                    allow.connect_clicked(move |_| c1.respond(&p1, true, None, None, None));
                    let deny = button("Deny");
                    let (c2, p2) = (c.clone(), p.clone());
                    deny.connect_clicked(move |_| c2.respond(&p2, false, None, None, None));
                    self.permission_bar.append(&allow);
                    self.permission_bar.append(&deny);
                }
            }
            None => self.permission_wanted.set(false),
        }
        self.sync_permission_bar();
        let w = Rc::downgrade(self);
        glib::idle_add_local_once(move || {
            if let Some(me) = w.upgrade() {
                me.sync_permission_bar();
            }
        });
        if c.items.borrow().is_empty() {
            self.render_welcome();
        }
        self.composer.render_state();
        self.scroll_down();
    }

    fn live_permission_card(&self) -> Option<gtk::Box> {
        let card = self.permission_card.borrow().as_ref().and_then(|w| w.upgrade())?;
        if card.root().is_none() {
            return None;
        }
        Some(card)
    }

    fn permission_card_in_view(&self) -> bool {
        let Some(card) = self.live_permission_card().filter(|c| c.is_mapped()) else { return false };
        let Some(bounds) = card.compute_bounds(&self.scroller) else { return false };
        let height = self.scroller.height() as f32;
        bounds.y() + bounds.height() > 0.0 && bounds.y() < height
    }

    fn sync_permission_bar(&self) {
        let visible = self.permission_wanted.get() && !self.permission_card_in_view();
        if self.permission_bar.is_visible() != visible {
            self.permission_bar.set_visible(visible);
        }
    }

    fn reveal_permission_card(self: &Rc<Self>) {
        let Some(card) = self.live_permission_card() else { return };
        let Some(bounds) = card.compute_bounds(&self.scroller) else { return };
        let adj = self.scroller.vadjustment();
        self.set_stick(false);
        let target = (adj.value() + bounds.y() as f64 - 24.0).clamp(adj.lower(), (adj.upper() - adj.page_size()).max(adj.lower()));
        adj.set_value(target);
    }

    fn render_budget(self: &Rc<Self>) {
        let c = &self.chat;
        let paused = c.budget_paused.get();
        let budget = c.budget();
        let key = if paused { format!("{}|{}", session_cost::format(c.total_cost.get()), session_cost::format(budget)) } else { String::new() };
        if *self.budget_key.borrow() == key {
            return;
        }
        *self.budget_key.borrow_mut() = key;
        clear(&self.budget_box);
        self.budget_box.set_visible(paused);
        if !paused {
            return;
        }
        let row = hbox(10);
        row.append(&colored_icon("sy-gauge-symbolic", 14, "amber"));
        let text = vbox(2);
        text.set_hexpand(true);
        text.append(&wrap_label(&session_cost::banner_title(c.total_cost.get(), budget), &["sy-bold", "sy-text"]));
        text.append(&wrap_label(session_cost::BANNER_DETAIL, &["sy-muted", "sy-small"]));
        row.append(&text);
        let resume = tinted(&session_cost::continue_label(budget), "amber");
        resume.set_valign(gtk::Align::Center);
        let cc = c.clone();
        resume.connect_clicked(move |_| cc.continue_past_budget());
        row.append(&resume);
        self.budget_box.append(&row);
    }

    fn render_error(self: &Rc<Self>) {
        clear(&self.error_box);
        let Some(e) = self.chat.last_error.borrow().clone() else {
            self.error_box.set_visible(false);
            return;
        };
        self.error_box.set_visible(true);
        let actions = hbox(6);
        if payload::is_auth_error(&e) {
            let waiting = self.relogin_waiting.get();
            let head = hbox(8);
            head.append(&colored_icon("sy-person-symbolic", 14, "amber"));
            head.append(&label_with("Claude sign-in expired", &["sy-bold", "fg-amber"]));
            self.error_box.append(&head);
            self.error_box.append(&wrap_label(
                if waiting { "Finish signing in in the terminal. The session picks up where it stopped." } else { "Sign in again and the session resumes where it stopped." },
                &["sy-muted"],
            ));
            let detail = selectable(wrap_label(&e, &["sy-dim", "sy-small"]));
            detail.set_lines(3);
            detail.set_ellipsize(gtk::pango::EllipsizeMode::End);
            self.error_box.append(&detail);
            if let Some(err) = self.relogin_error.borrow().clone() {
                self.error_box.append(&wrap_label(&err, &["fg-red", "sy-small"]));
            }
            let sign_in = tinted(if waiting { "Waiting for sign-in…" } else { "Sign in again" }, "coral");
            if waiting {
                let content = hbox(6);
                content.append(&spinner(12));
                content.append(&label("Waiting for sign-in…"));
                sign_in.set_child(Some(&content));
            }
            sign_in.set_sensitive(!waiting);
            let w = Rc::downgrade(self);
            sign_in.connect_clicked(move |_| {
                if let Some(me) = w.upgrade() {
                    me.sign_in_again();
                }
            });
            actions.append(&sign_in);
        } else {
            let row = hbox(8);
            row.append(&colored_icon("sy-attention-symbolic", 14, "amber"));
            let l = selectable(wrap_label(&e, &["fg-amber"]));
            row.append(&l);
            self.error_box.append(&row);
        }
        let restart = button("Restart session");
        let w = Rc::downgrade(self);
        restart.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.reconnect();
            }
        });
        actions.append(&restart);
        self.error_box.append(&actions);
    }

    fn sign_in_again(self: &Rc<Self>) {
        if self.relogin_waiting.replace(true) {
            return;
        }
        *self.relogin_error.borrow_mut() = None;
        self.render_error();
        let w = Rc::downgrade(self);
        relogin::sign_in_again(self.chat.config_dir.clone(), move |res| {
            let Some(me) = w.upgrade() else { return };
            me.relogin_waiting.set(false);
            match res {
                Ok(()) => me.reconnect(),
                Err(e) => {
                    *me.relogin_error.borrow_mut() = Some(e);
                    me.render_error();
                }
            }
        });
    }

    fn reconnect(self: &Rc<Self>) {
        *self.chat.last_error.borrow_mut() = None;
        *self.relogin_error.borrow_mut() = None;
        let Some(a) = app::try_get() else { return };
        if !self.chat.running.get() {
            a.claude.restart(&self.tab);
            self.render_state();
            return;
        }
        self.chat.stop();
        let (chat, tab) = (self.chat.clone(), self.tab.clone());
        crate::rt::spawn_local(async move {
            for _ in 0..40 {
                if !chat.running.get() {
                    break;
                }
                crate::rt::sleep(Duration::from_millis(100)).await;
            }
            if let Some(a) = app::try_get() {
                a.claude.restart(&tab);
            }
        });
        self.render_state();
    }

    fn render_created_pr(self: &Rc<Self>) {
        let pr = self.chat.created_pr.borrow().clone();
        if *self.pr_key.borrow() == pr {
            return;
        }
        *self.pr_key.borrow_mut() = pr.clone();
        clear(&self.pr_card);
        let Some(url) = pr else {
            self.pr_card.set_visible(false);
            return;
        };
        self.pr_card.set_visible(true);
        let row = hbox(12);
        row.add_css_class("chat-pr-card");
        row.append(&icon_tile("sy-pr-symbolic", "violet", 30));
        let text = vbox(2);
        text.set_hexpand(true);
        text.set_valign(gtk::Align::Center);
        let info = ship::describe(&url);
        text.append(&label_with(&info.title(), &["sy-bold", "sy-text"]));
        if !info.repo.is_empty() {
            text.append(&label_with(&info.repo, &["sy-muted", "sy-small"]));
        }
        row.append(&text);
        let copy = button("Copy link");
        copy.set_valign(gtk::Align::Center);
        let u = url.clone();
        copy.connect_clicked(move |b| {
            util::copy(&u);
            b.set_label("Copied");
            let weak = b.downgrade();
            glib::timeout_add_local_once(Duration::from_millis(1200), move || {
                if let Some(b) = weak.upgrade() {
                    b.set_label("Copy link");
                }
            });
        });
        row.append(&copy);
        let open = tinted("Open in app", "violet");
        open.set_valign(gtk::Align::Center);
        let u = url.clone();
        open.connect_clicked(move |_| match util::parse_github_url(&u, false) {
            Some(route) => app::open(route, false),
            None => util::open_url(&u),
        });
        row.append(&open);
        self.pr_card.append(&row);
    }

    fn render_todos(self: &Rc<Self>) {
        let todos = tool_groups::latest_todos(&self.chat.items.borrow());
        let progress = tool_groups::todo_progress(&todos);
        let open = self.todo_open.get();
        let key = progress.as_ref().map(|p| format!("{open}|{}", p.key())).unwrap_or_default();
        if *self.todo_key.borrow() == key {
            return;
        }
        *self.todo_key.borrow_mut() = key;
        clear(&self.todo_bar);
        let Some(p) = progress else {
            self.todo_bar.set_visible(false);
            return;
        };
        self.todo_bar.set_visible(true);
        let head = gtk::Button::new();
        head.add_css_class("flat");
        head.add_css_class("chat-todo-head");
        let hb = hbox(8);
        let bar = gtk::ProgressBar::new();
        bar.add_css_class("chat-todo-progress");
        bar.set_fraction(p.done as f64 / p.todos.len().max(1) as f64);
        bar.set_valign(gtk::Align::Center);
        bar.set_size_request(44, -1);
        hb.append(&bar);
        hb.append(&label_with(&format!("{}/{}", p.done, p.todos.len()), &["sy-muted", "sy-small", "sy-mono", "sy-bold"]));
        let current = ellipsized(p.current.as_deref().unwrap_or(""), &["sy-text"]);
        current.set_hexpand(true);
        current.set_xalign(0.0);
        hb.append(&current);
        hb.append(&icon(if open { "pan-down-symbolic" } else { "pan-up-symbolic" }, 12));
        head.set_child(Some(&hb));
        head.set_tooltip_text(Some(if open { "Hide the plan" } else { "Show the plan" }));
        let w = Rc::downgrade(self);
        head.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.todo_open.set(!me.todo_open.get());
                me.render_todos();
            }
        });
        self.todo_bar.append(&head);
        if open {
            let list = todo_list(&todos);
            margins(&list, 2, 10, 8, 10);
            self.todo_bar.append(&list);
        }
    }

    fn render_welcome(self: &Rc<Self>) {
        if !self.chat.items.borrow().is_empty() {
            return;
        }
        let Some(a) = app::try_get() else { return };
        let ws = a.claude.clone();
        let git = self.tab.git.clone();
        let branch = git.branch.borrow().clone().filter(|b| b != "HEAD");
        let changes = git.changes.borrow().len();
        let ahead = git.ahead();
        let remote = git.remote.borrow().clone();
        let remote_key = remote.as_ref().map(|r| r.web_url()).unwrap_or_default();
        let sid = self.chat.session_id.borrow().clone().unwrap_or_default();
        let root = sessions::project_root(&self.tab.folder);
        let recent: Vec<SessionInfo> = ws.projects.borrow().iter().find(|p| p.path == root).map(|p| p.sessions.iter().filter(|s| s.id != sid).take(3).cloned().collect()).unwrap_or_default();
        let linked: Option<(i64, String)> = if sid.is_empty() { None } else { ws.find_session(&sid).and_then(|s| Some((s.pr_number?, s.pr_url?))) };
        let key = format!(
            "{:?}|{changes}|{ahead}|{remote_key}|{:?}|{}",
            branch,
            linked,
            recent.iter().map(|s| format!("{}:{}:{}", s.id, s.title, s.modified.timestamp())).collect::<Vec<_>>().join(",")
        );
        if *self.welcome_key.borrow() == key {
            return;
        }
        *self.welcome_key.borrow_mut() = key;
        clear(&self.welcome);
        let head = hbox(12);
        head.append(&icon_tile("sy-sparkles-symbolic", "violet", 30));
        let titles = vbox(4);
        titles.set_valign(gtk::Align::Center);
        titles.append(&label_with(&util::last_component(&self.tab.folder), &["title-3", "sy-text"]));
        let sub = hbox(6);
        sub.add_css_class("sy-small");
        match &branch {
            Some(b) => {
                sub.append(&colored_icon("sy-branch-symbolic", 12, "muted"));
                sub.append(&ellipsized(b, &["sy-muted"]));
                if changes > 0 {
                    sub.append(&label_with(&format!("· {changes} changed"), &["fg-amber"]));
                }
                if ahead > 0 {
                    sub.append(&label_with(&format!("· {ahead} unpushed"), &["sy-muted"]));
                }
            }
            None => {
                let l = ellipsized(&util::tilde(&self.tab.folder), &["sy-muted"]);
                l.set_ellipsize(gtk::pango::EllipsizeMode::Start);
                sub.append(&l);
            }
        }
        titles.append(&sub);
        head.append(&titles);
        self.welcome.append(&head);
        self.welcome.append(&wrap_label("Describe a task. The agent reads the code, proposes changes and asks before acting.", &["sy-muted"]));
        let mut suggestions: Vec<(&str, String, String)> = vec![];
        if changes > 0 {
            suggestions.push(("sy-eye-symbolic", "Review my uncommitted changes".into(), "Review my uncommitted changes (git diff HEAD). Point out bugs, risky parts and missing tests.".into()));
            if let (Some(b), Some(r)) = (&branch, &remote) {
                suggestions.push(("sy-pr-symbolic", format!("Open a {}", r.noun()), ship::open_request_prompt(b, None, true, ahead, Some(r))));
            }
        }
        if let Some((n, url)) = &linked {
            suggestions.push(("sy-comment-symbolic", format!("Address review on #{n}"), format!("Read the review comments on pull request #{n} ({url}) with gh, fix what is valid and reply to what is not.")));
        }
        suggestions.push(("sy-folder-symbolic", "Explain the project structure".into(), "Explain the project structure: main modules, how they connect, and where to start reading.".into()));
        suggestions.push(("sy-issue-symbolic", "Find bugs in recent changes".into(), "Look at the last few commits and find likely bugs or regressions.".into()));
        suggestions.push(("sy-check-circle-symbolic", "Write tests for changed code".into(), "Write tests for the code changed on this branch, following the existing test style.".into()));
        let grid = gtk::Grid::new();
        grid.set_column_spacing(10);
        grid.set_row_spacing(10);
        grid.set_column_homogeneous(true);
        for (i, (icon_name, title, prompt)) in suggestions.into_iter().take(4).enumerate() {
            let b = gtk::Button::new();
            b.add_css_class("flat");
            b.add_css_class("chat-suggestion");
            let row = hbox(10);
            row.append(&colored_icon(icon_name, 14, "violet"));
            let l = wrap_label(&title, &["sy-text"]);
            l.set_hexpand(true);
            row.append(&l);
            b.set_child(Some(&row));
            let composer = Rc::downgrade(&self.composer);
            b.connect_clicked(move |_| {
                if let Some(composer) = composer.upgrade() {
                    composer.suggest(&prompt);
                }
            });
            grid.attach(&b, (i % 2) as i32, (i / 2) as i32, 1, 1);
        }
        self.welcome.append(&grid);
        if !recent.is_empty() {
            let list = vbox(2);
            list.append(&label_with("Recent in this project", &["sy-dim", "sy-small", "sy-bold"]));
            for s in recent {
                let b = gtk::Button::new();
                b.add_css_class("flat");
                let row = hbox(8);
                row.append(&colored_icon("sy-clock-symbolic", 12, "dim"));
                let t = ellipsized(&s.title, &["sy-text"]);
                t.set_hexpand(true);
                t.set_xalign(0.0);
                row.append(&t);
                row.append(&label_with(&util::rel(Some(s.modified)), &["sy-dim", "sy-small"]));
                b.set_child(Some(&row));
                b.connect_clicked(move |_| {
                    if let Some(a) = app::try_get() {
                        a.claude.resume(&s, false, Some(TabKind::Chat));
                    }
                });
                list.append(&b);
            }
            self.welcome.append(&list);
        }
        self.welcome.append(&label_with("/ commands · @ files · Shift+Enter new line · paste a screenshot Ctrl+V", &["sy-dim", "sy-small"]));
    }

    fn can_edit(&self) -> bool {
        !self.chat.busy.get() && self.chat.session_id.borrow().as_deref().is_some_and(|s| !s.is_empty())
    }

    fn edit_from_here(self: &Rc<Self>, item_id: &str, text: &str, replacement: &str) {
        let chat = self.chat.clone();
        let sid = chat.session_id.borrow().clone().filter(|s| !s.is_empty());
        let index = chat.items.borrow().iter().position(|i| matches!(i, ChatItem::User { .. }) && i.id() == item_id);
        let (Some(sid), Some(index), false) = (sid, index, chat.busy.get()) else {
            *chat.draft.borrow_mut() = Some(replacement.to_string());
            self.composer.render_state();
            return;
        };
        let later = chat.items.borrow()[index + 1..].iter().filter(|i| matches!(i, ChatItem::User { text: t, .. } if t == text)).count();
        let mut roots: Vec<PathBuf> = vec![PathBuf::from(chat.config_dir.clone().unwrap_or_else(|| accounts::config_dir(None))).join("projects")];
        let fallback = PathBuf::from(accounts::default_config_dir()).join("projects");
        if !roots.contains(&fallback) {
            roots.push(fallback);
        }
        let (tab, original, prompt) = (self.tab.clone(), text.to_string(), replacement.to_string());
        crate::rt::spawn_local(async move {
            let res = crate::rt::blocking(move || -> Result<Option<SessionInfo>, String> {
                let file = rewind::session_file(&sid, &roots).ok_or_else(|| "Couldn't find the session file".to_string())?;
                let (_, forked) = rewind::fork(&file, &original, later)?;
                let info = sessions::parse(&forked);
                if info.is_none() {
                    let _ = std::fs::remove_file(&forked);
                }
                Ok(info)
            })
            .await;
            let Some(a) = app::try_get() else { return };
            match res {
                Ok(info) => {
                    a.claude.continue_edited(&tab, info, prompt);
                }
                Err(e) => {
                    *chat.draft.borrow_mut() = Some(prompt);
                    *chat.last_error.borrow_mut() = Some(e);
                    chat.changed.emit(&Event::State);
                }
            }
        });
    }

    fn user_editor(self: &Rc<Self>, item_id: &str, text: &str, bubble: &gtk::Box, actions: &gtk::Box, outer: &gtk::Box) {
        let editor = vbox(8);
        editor.add_css_class("chat-user");
        editor.add_css_class("chat-user-edit");
        let view = gtk::TextView::new();
        view.set_wrap_mode(gtk::WrapMode::WordChar);
        view.set_accepts_tab(false);
        view.add_css_class("sy-text");
        let buffer = view.buffer();
        buffer.set_text(text);
        buffer.place_cursor(&buffer.end_iter());
        let scroll = gtk::ScrolledWindow::new();
        scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        scroll.set_propagate_natural_height(true);
        scroll.set_max_content_height(320);
        scroll.set_child(Some(&view));
        editor.append(&scroll);
        let row = hbox(6);
        row.set_halign(gtk::Align::End);
        let cancel = button("Cancel");
        let send = suggested("Send");
        row.append(&cancel);
        row.append(&send);
        editor.append(&row);
        let original = text.trim().to_string();
        let changed = {
            let (send, original) = (send.downgrade(), original.clone());
            move |b: &gtk::TextBuffer| {
                let draft = b.text(&b.start_iter(), &b.end_iter(), false).trim().to_string();
                if let Some(send) = send.upgrade() {
                    send.set_sensitive(!draft.is_empty() && draft != original);
                }
            }
        };
        changed(&buffer);
        buffer.connect_changed(changed);
        let close: Rc<dyn Fn()> = {
            let (editor, bubble, actions, outer) = (editor.downgrade(), bubble.downgrade(), actions.downgrade(), outer.downgrade());
            Rc::new(move || {
                if let (Some(editor), Some(outer)) = (editor.upgrade(), outer.upgrade()) {
                    outer.remove(&editor);
                }
                if let Some(b) = bubble.upgrade() {
                    b.set_visible(true);
                }
                if let Some(a) = actions.upgrade() {
                    a.set_visible(true);
                }
            })
        };
        let submit: Rc<dyn Fn()> = {
            let (w, id, text, view, close) = (Rc::downgrade(self), item_id.to_string(), text.to_string(), view.downgrade(), close.clone());
            Rc::new(move || {
                let Some(view) = view.upgrade() else { return };
                let b = view.buffer();
                let draft = b.text(&b.start_iter(), &b.end_iter(), false).trim().to_string();
                if draft.is_empty() || draft == text.trim() {
                    return;
                }
                close();
                if let Some(me) = w.upgrade() {
                    me.edit_from_here(&id, &text, &draft);
                }
            })
        };
        let c = close.clone();
        cancel.connect_clicked(move |_| c());
        let sm = submit.clone();
        send.connect_clicked(move |_| sm());
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let (c, sm) = (close.clone(), submit.clone());
        keys.connect_key_pressed(move |_, key, _, state| match key {
            gdk::Key::Escape => {
                c();
                glib::Propagation::Stop
            }
            gdk::Key::Return | gdk::Key::KP_Enter if !state.contains(gdk::ModifierType::SHIFT_MASK) => {
                sm();
                glib::Propagation::Stop
            }
            _ => glib::Propagation::Proceed,
        });
        view.add_controller(keys);
        bubble.set_visible(false);
        actions.set_visible(false);
        outer.append(&editor);
        view.grab_focus();
        let v = view.downgrade();
        glib::idle_add_local_once(move || {
            if let Some(v) = v.upgrade() {
                let b = v.buffer();
                b.place_cursor(&b.end_iter());
                v.grab_focus();
            }
        });
    }

    fn item_widget(self: &Rc<Self>, item: &ChatItem) -> gtk::Widget {
        match item {
            ChatItem::User { id, text, images } => {
                let outer = vbox(4);
                let b = vbox(8);
                b.add_css_class("chat-user");
                if !images.is_empty() {
                    let row = hbox(6);
                    for img in images {
                        if let Ok(tex) = gdk::Texture::from_bytes(&glib::Bytes::from(&img.data[..])) {
                            let p = gtk::Picture::for_paintable(&tex);
                            p.set_size_request(64, 64);
                            p.set_content_fit(gtk::ContentFit::Cover);
                            row.append(&p);
                        }
                    }
                    b.append(&row);
                }
                if !text.is_empty() {
                    let lines = text.split('\n').count();
                    let l = selectable(wrap_label(text, &["sy-text"]));
                    if lines > 12 {
                        l.set_lines(12);
                        l.set_ellipsize(gtk::pango::EllipsizeMode::End);
                        b.append(&l);
                        let more = link_button("Show all");
                        more.set_halign(gtk::Align::Start);
                        let ll = l.clone();
                        more.connect_clicked(move |btn| {
                            let expanded = ll.lines() < 0;
                            ll.set_lines(if expanded { 12 } else { -1 });
                            ll.set_ellipsize(if expanded { gtk::pango::EllipsizeMode::End } else { gtk::pango::EllipsizeMode::None });
                            btn.set_label(if expanded { "Show all" } else { "Collapse" });
                        });
                        b.append(&more);
                    } else {
                        b.append(&l);
                    }
                }
                outer.append(&b);
                if self.chat.is_queued(id) {
                    b.set_opacity(0.6);
                    let queued = hbox(6);
                    queued.set_halign(gtk::Align::End);
                    queued.append(&ellipsized("Queued — sends when Claude finishes", &["sy-dim", "sy-small"]));
                    if self.chat.can_send_now(id) {
                        let now = link_button("Send now");
                        now.set_tooltip_text(Some("Hand this to Claude at its next step, without stopping the current turn"));
                        let (chat, queued_id) = (Rc::downgrade(&self.chat), id.clone());
                        now.connect_clicked(move |_| {
                            if let Some(chat) = chat.upgrade() {
                                chat.send_queued_now(&queued_id);
                            }
                        });
                        queued.append(&now);
                    }
                    let cancel = link_button("Cancel");
                    cancel.set_tooltip_text(Some("Remove from the queue and put the text back in the composer"));
                    let (w, queued_id) = (Rc::downgrade(self), id.clone());
                    cancel.connect_clicked(move |_| {
                        let Some(me) = w.upgrade() else { return };
                        if let Some((text, images)) = me.chat.cancel_queued(&queued_id) {
                            me.composer.put_back(&text, images);
                        }
                    });
                    queued.append(&cancel);
                    outer.append(&queued);
                }
                if !text.is_empty() {
                    let actions = actions_row();
                    actions.set_halign(gtk::Align::End);
                    let t = text.clone();
                    actions.append(&copy_button(move || t.clone()));
                    let edit = action_button("document-edit-symbolic", "Edit message");
                    edit.set_visible(self.can_edit());
                    let (w, id, t, bubble, acts, out) = (Rc::downgrade(self), item.id(), text.clone(), b.downgrade(), actions.downgrade(), outer.downgrade());
                    edit.connect_clicked(move |_| {
                        let (Some(me), Some(bubble), Some(acts), Some(out)) = (w.upgrade(), bubble.upgrade(), acts.upgrade(), out.upgrade()) else { return };
                        acts.remove_css_class("shown");
                        acts.set_can_target(false);
                        me.user_editor(&id, &t, &bubble, &acts, &out);
                    });
                    actions.append(&edit);
                    outer.append(&actions);
                    let (w, e) = (Rc::downgrade(self), edit.downgrade());
                    linger_hover(&outer, &actions, move || {
                        if let (Some(me), Some(e)) = (w.upgrade(), e.upgrade()) {
                            e.set_visible(me.can_edit());
                        }
                        true
                    });
                }
                outer.upcast()
            }
            ChatItem::Text(t) => {
                let view = markdown::MarkdownView::new(&t.text.borrow());
                self.markdowns.borrow_mut().insert(item.id(), view.clone());
                let outer = vbox(2);
                outer.append(&view.widget);
                let actions = actions_row();
                actions.set_halign(gtk::Align::Start);
                let tt = t.clone();
                actions.append(&copy_button(move || tt.text.borrow().clone()));
                outer.append(&actions);
                let tt = t.clone();
                linger_hover(&outer, &actions, move || tt.finalized.get() && !tt.text.borrow().trim().is_empty());
                outer.upcast()
            }
            ChatItem::Thinking(t) => {
                let text = t.text.borrow().clone();
                if text.is_empty() {
                    return vbox(0).upcast();
                }
                let e = gtk::Expander::new(None);
                let head = hbox(5);
                head.append(&colored_icon("sy-sparkles-symbolic", 12, "violet"));
                head.append(&label_with("Thinking", &["sy-muted", "sy-small"]));
                e.set_label_widget(Some(&head));
                let key = item.id();
                e.set_expanded(self.chat.expanded.borrow().get(&key).copied().unwrap_or(false));
                let c = self.chat.clone();
                e.connect_expanded_notify(move |e| {
                    c.expanded.borrow_mut().insert(key.clone(), e.is_expanded());
                });
                let l = selectable(wrap_label(&text, &["sy-muted"]));
                l.set_margin_start(18);
                e.set_child(Some(&l));
                e.upcast()
            }
            ChatItem::Tool(c) => self.tool_widget(c, false),
            ChatItem::Notice { text, is_error, .. } => {
                let b = hbox(6);
                let l1 = line();
                l1.set_hexpand(true);
                l1.set_valign(gtk::Align::Center);
                let l2 = line();
                l2.set_hexpand(true);
                l2.set_valign(gtk::Align::Center);
                b.append(&l1);
                b.append(&label_with(text, &[if *is_error { "fg-red" } else { "chat-notice" }, "sy-small"]));
                b.append(&l2);
                b.upcast()
            }
        }
    }

    fn group_widget(self: &Rc<Self>, id: &str, steps: &[ToolStep]) -> gtk::Widget {
        if steps.len() == 1 {
            if let Some(c) = steps[0].call() {
                return self.tool_widget(c, false);
            }
        }
        let folder = self.tab.folder.clone();
        let calls: Vec<Rc<ToolCall>> = steps.iter().filter_map(|s| s.call().cloned()).collect();
        let key = format!("g{id}");
        let open = self.chat.expanded.borrow().get(&key).copied().unwrap_or(false);
        let b = vbox(6);
        b.add_css_class("chat-group");
        let head = gtk::Button::new();
        head.add_css_class("flat");
        head.add_css_class("chat-group-head");
        head.set_halign(gtk::Align::Start);
        let hb = hbox(6);
        let (title, running) = tool_groups::group_header(&calls, &folder);
        if running {
            hb.append(&wake_spinner(12));
        }
        let names: Vec<&str> = calls.iter().map(|c| c.name.as_str()).collect();
        for (icon_name, tint) in tool_groups::kind_icons(&names) {
            hb.append(&colored_icon(icon_name, 12, tint));
        }
        let l = label_with(&title, &[if running { "sy-text" } else { "chat-step-title" }]);
        l.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
        hb.append(&l);
        let failed = calls.iter().filter(|c| c.status.get() == ToolStatus::Error).count();
        if failed > 0 {
            hb.append(&label_with(&format!("· {failed} failed"), &["fg-red"]));
        }
        hb.append(&icon(if open { "pan-down-symbolic" } else { "pan-end-symbolic" }, 12));
        head.set_child(Some(&hb));
        let w = Rc::downgrade(self);
        let first = steps.first().map(|s| s.id()).unwrap_or_default();
        head.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.chat.expanded.borrow_mut().insert(key.clone(), !open);
                me.refresh(first.clone());
            }
        });
        b.append(&head);
        if open {
            let list = vbox(0);
            list.add_css_class("chat-group-steps");
            for (i, s) in steps.iter().enumerate() {
                if i > 0 {
                    list.append(&line());
                }
                match s {
                    ToolStep::Call(c) => list.append(&self.tool_widget(c, true)),
                    ToolStep::Thinking(t) => list.append(&self.thinking_step(t)),
                }
            }
            b.append(&list);
        }
        b.upcast()
    }

    fn thinking_step(self: &Rc<Self>, t: &Rc<ChatText>) -> gtk::Widget {
        let key = format!("k{}", t.id);
        let open = self.chat.expanded.borrow().get(&key).copied().unwrap_or(false);
        let b = vbox(0);
        let head = gtk::Button::new();
        head.add_css_class("flat");
        head.add_css_class("chat-step-head");
        let hb = hbox(6);
        hb.append(&label_with("Thinking", &["sy-dim"]));
        hb.append(&icon(if open { "pan-down-symbolic" } else { "pan-end-symbolic" }, 12));
        hb.append(&spacer());
        head.set_child(Some(&hb));
        let w = Rc::downgrade(self);
        let k = key.clone();
        head.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.chat.expanded.borrow_mut().insert(k.clone(), !open);
                me.refresh(k.clone());
            }
        });
        b.append(&head);
        if open {
            let l = selectable(wrap_label(&t.text.borrow(), &["sy-muted"]));
            margins(&l, 0, 10, 10, 10);
            b.append(&l);
        }
        b.upcast()
    }

    fn tool_widget(self: &Rc<Self>, c: &Rc<ToolCall>, in_group: bool) -> gtk::Widget {
        let folder = self.tab.folder.clone();
        let permission = c.permission.borrow().clone();
        let pending_permission = permission.as_ref().map(|p| !p.resolved.get()).unwrap_or(false);
        let default_open = pending_permission || (!in_group && matches!(c.name.as_str(), "Edit" | "MultiEdit" | "Write" | "ExitPlanMode" | "TodoWrite"));
        let open = self.chat.expanded.borrow().get(&c.id).copied().unwrap_or(default_open);
        let card = vbox(0);
        card.add_css_class(if in_group { "chat-step" } else { "chat-tool" });
        match c.status.get() {
            ToolStatus::Error if !pending_permission && !in_group => card.add_css_class("error"),
            ToolStatus::Denied if !pending_permission && !in_group => card.add_css_class("denied"),
            _ => {}
        }
        let head = gtk::Button::new();
        head.add_css_class("flat");
        if in_group {
            head.add_css_class("chat-step-head");
        }
        let hb = hbox(8);
        if in_group {
            if let Some(g) = status_glyph(c, pending_permission) {
                hb.append(&g);
            }
            hb.append(&colored_icon(tool_groups::icon(&c.name), 14, tool_groups::Kind::of(&c.name).tint()));
            let title = label_with(&tool_groups::step_title(c, &folder), &[if c.status.get() == ToolStatus::Running { "sy-text" } else { "chat-step-title" }]);
            title.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
            title.set_xalign(0.0);
            hb.append(&title);
            match c.command_hint() {
                Some(cmd) => {
                    let hint = label_with(&cmd, &["chat-command-hint"]);
                    hint.set_ellipsize(gtk::pango::EllipsizeMode::End);
                    hint.set_hexpand(true);
                    hint.set_xalign(0.0);
                    hb.append(&hint);
                }
                None => title.set_hexpand(true),
            }
        } else {
            hb.append(&status_glyph(c, pending_permission).unwrap_or_else(|| colored_icon("sy-check-symbolic", 14, "green").upcast()));
            hb.append(&colored_icon(tool_groups::icon(&c.name), 14, "muted"));
            hb.append(&label_with(&tool_title(c), &["sy-bold", "sy-text"]));
            let summary = label_with(&tool_summary(c, &folder), &["chat-tool-summary"]);
            summary.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
            hb.append(&summary);
            match c.command_hint() {
                Some(cmd) => {
                    let hint = label_with(&cmd, &["chat-command-hint"]);
                    hint.set_ellipsize(gtk::pango::EllipsizeMode::End);
                    hint.set_hexpand(true);
                    hint.set_xalign(0.0);
                    hb.append(&hint);
                }
                None => summary.set_hexpand(true),
            }
        }
        if let Some((a, d)) = tool_diff_stat(c) {
            hb.append(&diff_stat(a, d));
        }
        if let Some(l) = task_state_label(c) {
            hb.append(&l);
        }
        hb.append(&icon(if open { "pan-down-symbolic" } else { "pan-end-symbolic" }, 12));
        head.set_child(Some(&hb));
        head.set_hexpand(true);
        let w = Rc::downgrade(self);
        let id = c.id.clone();
        head.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.chat.expanded.borrow_mut().insert(id.clone(), !open);
                me.refresh(format!("c{id}"));
            }
        });
        if c.can_stop() {
            let row = hbox(4);
            row.append(&head);
            let stop = tool_stop_button(&self.chat, c);
            stop.set_margin_end(if in_group { 4 } else { 8 });
            row.append(&stop);
            card.append(&row);
        } else {
            card.append(&head);
        }
        if open {
            if !in_group {
                card.append(&line());
            }
            let details = self.tool_details(c, &folder);
            pad(&details, 10);
            if in_group {
                details.set_margin_top(0);
            }
            card.append(&details);
        }
        if let Some(p) = permission.filter(|p| !p.resolved.get()) {
            let pc = self.permission_card(&p, &folder);
            pad(&pc, 10);
            card.append(&pc);
            *self.permission_card.borrow_mut() = Some(pc.downgrade());
        }
        card.upcast()
    }

    fn tool_details(self: &Rc<Self>, c: &Rc<ToolCall>, folder: &str) -> gtk::Box {
        let b = vbox(8);
        match c.name.as_str() {
            "Edit" | "MultiEdit" | "Write" => {
                if let Some(path) = c.string("file_path") {
                    let row = hbox(6);
                    let l = label_with(&relative(&path, folder), &["sy-mono", "sy-muted", "sy-small"]);
                    l.set_hexpand(true);
                    l.set_ellipsize(gtk::pango::EllipsizeMode::Start);
                    row.append(&l);
                    let open = link_button("Open");
                    open.connect_clicked(move |_| util::open_path(&path));
                    row.append(&open);
                    b.append(&row);
                }
                let lines = diff_lines(c);
                let diff = vbox(0);
                diff.add_css_class("sy-sunken");
                let total = lines.len();
                for l in lines.iter().take(60) {
                    diff.append(&line_widget(l, false));
                }
                b.append(&diff);
                if total > 60 {
                    let more = link_button(&format!("Show {} more lines", total - 60));
                    more.set_halign(gtk::Align::Start);
                    let d = diff.clone();
                    more.connect_clicked(move |btn| {
                        for l in lines.iter().skip(60) {
                            d.append(&line_widget(l, false));
                        }
                        btn.set_visible(false);
                    });
                    b.append(&more);
                }
            }
            "Bash" => {
                if let Some(cmd) = c.string("command") {
                    b.append(&mono_output(&format!("$ {cmd}"), "sy-text", 180));
                }
                let out = match c.structured.borrow().as_ref() {
                    Some(s) => {
                        let stdout = s.get("stdout").and_then(|v| v.as_str()).unwrap_or("").to_string();
                        let stderr = s.get("stderr").and_then(|v| v.as_str()).unwrap_or("").to_string();
                        let joined = if stderr.is_empty() { stdout } else { format!("{stdout}\n{stderr}") };
                        if joined.is_empty() {
                            c.result_text.borrow().clone()
                        } else {
                            Some(joined)
                        }
                    }
                    None => c.result_text.borrow().clone(),
                };
                if let Some(w) = output_view(out.as_deref(), None) {
                    b.append(&w);
                }
            }
            "TodoWrite" => {
                let todos = c.input.borrow().get("todos").and_then(|t| t.as_array()).cloned().unwrap_or_default();
                b.append(&todo_list(&todos));
            }
            "ExitPlanMode" => b.append(&markdown::view(&c.string("plan").unwrap_or_default())),
            "AskUserQuestion" => {
                for q in c.input.borrow().get("questions").and_then(|q| q.as_array()).cloned().unwrap_or_default() {
                    b.append(&wrap_label(q.get("question").and_then(|x| x.as_str()).unwrap_or(""), &["sy-bold", "sy-text"]));
                }
                if let Some(r) = c.result_text.borrow().clone() {
                    b.append(&selectable(wrap_label(&r, &["sy-muted"])));
                }
            }
            "Read" => {
                let content = c.structured.borrow().as_ref().and_then(|s| s.get("file")).and_then(|f| f.get("content")).and_then(|x| x.as_str()).map(|s| s.to_string());
                let text = content.or_else(|| c.result_text.borrow().clone());
                if let Some(w) = output_view(text.as_deref(), None) {
                    b.append(&w);
                }
            }
            _ => {
                let input = c.input.borrow().clone();
                if !input.is_empty() {
                    if let Ok(pretty) = serde_json::to_string_pretty(&Value::Object(input)) {
                        if let Some(w) = output_view(Some(&pretty), Some("Input")) {
                            b.append(&w);
                        }
                    }
                }
                if let Some(w) = output_view(c.result_text.borrow().as_deref(), Some("Result")) {
                    b.append(&w);
                }
            }
        }
        b
    }

    fn permission_card(self: &Rc<Self>, p: &Rc<PermissionRequest>, folder: &str) -> gtk::Box {
        let chat = self.chat.clone();
        let card = vbox(10);
        card.add_css_class("chat-permission");
        let feedback = gtk::Entry::new();
        let deny_row = |placeholder: &str, card: &gtk::Box| {
            let row = hbox(6);
            feedback.set_placeholder_text(Some(placeholder));
            feedback.set_hexpand(true);
            row.append(&feedback);
            let deny = button("Deny");
            let (c, pp, f) = (chat.clone(), p.clone(), feedback.clone());
            deny.connect_clicked(move |_| c.respond(&pp, false, None, Some(f.text().to_string()), None));
            let (c, pp) = (chat.clone(), p.clone());
            feedback.connect_activate(move |f| c.respond(&pp, false, None, Some(f.text().to_string()), None));
            row.append(&deny);
            card.append(&row);
        };
        match p.tool_name.as_str() {
            "AskUserQuestion" => {
                let questions: Vec<Value> = p.input.get("questions").and_then(|q| q.as_array()).cloned().unwrap_or_default();
                let answers: Rc<RefCell<Map<String, Value>>> = Rc::new(RefCell::new(Map::new()));
                let submit = suggested("Submit");
                submit.set_sensitive(questions.is_empty());
                let n = questions.len();
                for q in &questions {
                    let text = q.get("question").and_then(|x| x.as_str()).unwrap_or("").to_string();
                    let qb = vbox(6);
                    qb.append(&wrap_label(&text, &["sy-bold", "sy-text"]));
                    let mut group: Option<gtk::CheckButton> = None;
                    for o in q.get("options").and_then(|o| o.as_array()).cloned().unwrap_or_default() {
                        let label = o.get("label").and_then(|x| x.as_str()).unwrap_or("").to_string();
                        let r = gtk::CheckButton::new();
                        let content = vbox(1);
                        content.append(&label_with(&label, &["sy-text"]));
                        if let Some(d) = o.get("description").and_then(|x| x.as_str()) {
                            content.append(&wrap_label(d, &["sy-muted", "sy-small"]));
                        }
                        r.set_child(Some(&content));
                        if let Some(g) = &group {
                            r.set_group(Some(g));
                        } else {
                            group = Some(r.clone());
                        }
                        let (a, t, s) = (answers.clone(), text.clone(), submit.clone());
                        r.connect_toggled(move |b| {
                            if b.is_active() {
                                a.borrow_mut().insert(t.clone(), Value::String(label.clone()));
                                s.set_sensitive(a.borrow().len() >= n);
                            }
                        });
                        qb.append(&r);
                    }
                    let other = gtk::Entry::new();
                    other.set_placeholder_text(Some("Other…"));
                    let (a, t, s) = (answers.clone(), text.clone(), submit.clone());
                    other.connect_changed(move |e| {
                        let v = e.text().to_string();
                        if v.is_empty() {
                            a.borrow_mut().remove(&t);
                        } else {
                            a.borrow_mut().insert(t.clone(), Value::String(v));
                        }
                        s.set_sensitive(a.borrow().len() >= n);
                    });
                    qb.append(&other);
                    card.append(&qb);
                }
                let row = hbox(6);
                let (c, pp, a) = (chat.clone(), p.clone(), answers.clone());
                submit.connect_clicked(move |_| {
                    let mut input = pp.input.clone();
                    input.insert("answers".into(), Value::Object(a.borrow().clone()));
                    c.respond(&pp, true, None, None, Some(input));
                });
                let skip = button("Skip");
                let (c, pp) = (chat.clone(), p.clone());
                skip.connect_clicked(move |_| c.respond(&pp, false, None, Some("The user skipped the question".into()), None));
                row.append(&submit);
                row.append(&skip);
                card.append(&row);
            }
            "ExitPlanMode" => {
                card.append(&label_with("Claude has a plan. Start implementing?", &["sy-bold", "sy-text"]));
                let row = hbox(6);
                let yes_auto = suggested("Yes, auto-accept edits");
                let (c, pp) = (chat.clone(), p.clone());
                yes_auto.connect_clicked(move |_| {
                    c.respond(&pp, true, None, None, None);
                    c.set_permission_mode("acceptEdits");
                });
                let yes_ask = button("Yes, ask before edits");
                let (c, pp) = (chat.clone(), p.clone());
                yes_ask.connect_clicked(move |_| {
                    c.respond(&pp, true, None, None, None);
                    c.set_permission_mode("default");
                });
                row.append(&yes_auto);
                row.append(&yes_ask);
                card.append(&row);
                deny_row("What to change in the plan…", &card);
            }
            _ => {
                let question = match p.tool_name.as_str() {
                    "Bash" => "Claude wants to run a command".to_string(),
                    "Edit" | "MultiEdit" => "Claude wants to edit a file".into(),
                    "Write" => "Claude wants to write a file".into(),
                    "WebFetch" => "Claude wants to fetch a URL".into(),
                    other => format!("Claude wants to use {other}"),
                };
                card.append(&label_with(&question, &["fg-amber", "sy-small"]));
                if let Some(d) = p.description.as_deref().filter(|d| !d.is_empty()) {
                    card.append(&wrap_label(d, &["sy-muted"]));
                }
                if let Some(path) = &p.blocked_path {
                    card.append(&label_with(&relative(path, folder), &["sy-mono", "sy-muted", "sy-small"]));
                }
                let row = hbox(6);
                let allow = suggested("Allow");
                let (c, pp) = (chat.clone(), p.clone());
                allow.connect_clicked(move |_| c.respond(&pp, true, None, None, None));
                row.append(&allow);
                card.append(&row);
                for s in &p.suggestions {
                    let b = link_button(&format!("Allow, and don't ask again for {}", s.label));
                    b.set_halign(gtk::Align::Start);
                    let (c, pp, ss) = (chat.clone(), p.clone(), s.clone());
                    b.connect_clicked(move |_| c.respond(&pp, true, Some(ss.clone()), None, None));
                    card.append(&b);
                }
                deny_row("No — tell Claude what to do instead…", &card);
            }
        }
        card
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Completion {
    Slash,
    File,
}

struct CompletionItem {
    title: String,
    detail: String,
    insert: String,
}

pub struct ChatComposer {
    pub widget: gtk::Box,
    tab: Rc<Tab>,
    chat: Rc<ChatSession>,
    view: gtk::TextView,
    placeholder: gtk::Label,
    images: RefCell<Vec<ChatImage>>,
    images_row: gtk::Box,
    completion_box: gtk::ListBox,
    completion: Cell<Option<Completion>>,
    items: RefCell<Vec<CompletionItem>>,
    items_token: RefCell<String>,
    file_search: RefCell<Option<Rc<util::FuzzySearch>>>,
    loading_files: Cell<bool>,
    completion_timer: RefCell<Option<glib::SourceId>>,
    left: gtk::Box,
    left_key: RefCell<String>,
    stop: gtk::Button,
    send: gtk::Button,
    usage: gtk::MenuButton,
    worktree: Rc<ComposerWorktree>,
    auto_send: gtk::ToggleButton,
}

pub fn token_short(n: i64) -> String {
    if n >= 1_000_000 {
        if n % 1_000_000 == 0 {
            format!("{}M", n / 1_000_000)
        } else {
            format!("{:.1}M", n as f64 / 1_000_000.0)
        }
    } else if n >= 1000 {
        format!("{:.1}k", n as f64 / 1000.0)
    } else {
        n.to_string()
    }
}

fn window_title(key: &str) -> String {
    match key {
        "five_hour" => "Session limit".into(),
        "seven_day" => "Weekly · all models".into(),
        k => {
            let model: String = k.replace("seven_day_", "").replace('_', " ");
            if k.starts_with("seven_day") {
                format!("Weekly · {model}")
            } else {
                k.replace('_', " ")
            }
        }
    }
}

fn resets(date: Option<chrono::DateTime<chrono::Utc>>) -> String {
    let Some(d) = date else { return String::new() };
    let secs = (d - chrono::Utc::now()).num_seconds();
    if secs <= 0 {
        return "Resetting".into();
    }
    if secs < 24 * 3600 {
        let (h, m) = (secs / 3600, (secs % 3600) / 60);
        return if h > 0 { format!("Resets in {h} hr {m} min") } else { format!("Resets in {m} min") };
    }
    format!("Resets {}", d.with_timezone(&chrono::Local).format("%a %H:%M"))
}

impl ChatComposer {
    fn new(tab: Rc<Tab>, chat: Rc<ChatSession>) -> Rc<Self> {
        let view = gtk::TextView::new();
        view.set_wrap_mode(gtk::WrapMode::WordChar);
        view.set_top_margin(6);
        view.set_bottom_margin(6);
        view.set_left_margin(6);
        view.set_accepts_tab(false);
        let scroll = gtk::ScrolledWindow::new();
        scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        scroll.set_propagate_natural_height(true);
        scroll.set_min_content_height(34);
        scroll.set_max_content_height(220);
        scroll.set_child(Some(&view));
        let overlay = gtk::Overlay::new();
        overlay.set_child(Some(&scroll));
        let placeholder = label_with("Ask Claude or describe a task…", &["sy-dim"]);
        placeholder.set_halign(gtk::Align::Start);
        placeholder.set_valign(gtk::Align::Start);
        placeholder.set_margin_start(8);
        placeholder.set_margin_top(7);
        placeholder.set_can_target(false);
        overlay.add_overlay(&placeholder);
        let completion_box = gtk::ListBox::new();
        completion_box.add_css_class("sy-sunken");
        completion_box.set_visible(false);
        let images_row = hbox(6);
        images_row.set_visible(false);
        let bottom = hbox(6);
        bottom.add_css_class("sy-small");
        let left = hbox(6);
        bottom.append(&left);
        let worktree = ComposerWorktree::new(tab.clone(), chat.clone());
        let auto_send = auto_send_switch();
        bottom.append(&fold::whole_or_smallest(&worktree.toggle));
        bottom.append(&fold::whole_or_smallest(&auto_send));
        bottom.append(&spacer());
        let stop = gtk::Button::new();
        crate::icons::set_button_icon(&stop, "sy-stop-symbolic");
        stop.add_css_class("tint-red");
        stop.set_tooltip_text(Some("Stop (Esc)"));
        set_label(&stop, "Stop");
        let send = gtk::Button::new();
        crate::icons::set_button_icon(&send, "sy-send-symbolic");
        send.add_css_class("tint-coral");
        send.set_tooltip_text(Some("Send (Enter)"));
        set_label(&send, "Send");
        let usage = gtk::MenuButton::new();
        usage.add_css_class("flat");
        set_label(&usage, "Usage");
        let widget = vbox(6);
        widget.add_css_class("chat-composer");
        widget.append(&completion_box);
        widget.append(&images_row);
        widget.append(&overlay);
        widget.append(&worktree.status);
        widget.append(&bottom);
        let me = Rc::new(ChatComposer {
            widget,
            tab,
            chat,
            view: view.clone(),
            placeholder,
            images: RefCell::new(vec![]),
            images_row,
            completion_box: completion_box.clone(),
            completion: Cell::new(None),
            items: RefCell::new(vec![]),
            items_token: RefCell::new(String::new()),
            file_search: RefCell::new(None),
            loading_files: Cell::new(false),
            completion_timer: RefCell::new(None),
            left,
            left_key: RefCell::new(String::new()),
            stop: stop.clone(),
            send: send.clone(),
            usage,
            worktree,
            auto_send,
        });
        let w = Rc::downgrade(&me);
        me.worktree.on_change(move || {
            if let Some(me) = w.upgrade() {
                me.render_state();
            }
        });
        let w = Rc::downgrade(&me);
        view.buffer().connect_changed(move |_| {
            if let Some(me) = w.upgrade() {
                me.placeholder.set_visible(me.text().is_empty());
                me.update_completion();
                me.update_send();
            }
        });
        let w = Rc::downgrade(&me);
        view.buffer().connect_cursor_position_notify(move |_| {
            if let Some(me) = w.upgrade() {
                me.update_completion();
            }
        });
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let w = Rc::downgrade(&me);
        keys.connect_key_pressed(move |_, key, _, state| {
            let Some(me) = w.upgrade() else { return glib::Propagation::Proceed };
            me.handle_key(key, state)
        });
        view.add_controller(keys);
        let w = Rc::downgrade(&me);
        view.connect_paste_clipboard(move |v| {
            let Some(me) = w.upgrade() else { return };
            let clip = v.clipboard();
            if clip.formats().contain_mime_type("image/png") || clip.formats().contains_type(gdk::Texture::static_type()) {
                v.stop_signal_emission_by_name("paste-clipboard");
                let me2 = me.clone();
                clip.read_texture_async(None::<&gtk::gio::Cancellable>, move |res| {
                    if let Ok(Some(tex)) = res {
                        let bytes = tex.save_to_png_bytes();
                        me2.add_image(ChatImage { data: bytes.to_vec(), media_type: "image/png".into() });
                    }
                });
            }
        });
        let w = Rc::downgrade(&me);
        completion_box.connect_row_activated(move |_, row| {
            if let Some(me) = w.upgrade() {
                me.accept(row.index().max(0) as usize);
            }
        });
        let w = Rc::downgrade(&me);
        send.connect_clicked(move |_| {
            if let Some(me) = w.upgrade() {
                me.submit();
            }
        });
        let c = me.chat.clone();
        stop.connect_clicked(move |_| c.interrupt());
        let popover = gtk::Popover::new();
        let w = Rc::downgrade(&me);
        popover.connect_show(move |p| {
            if let Some(me) = w.upgrade() {
                me.chat.refresh_context();
                p.set_child(Some(&me.usage_overlay()));
            }
        });
        me.usage.set_popover(Some(&popover));
        bottom.append(&me.usage);
        bottom.append(&me.stop);
        bottom.append(&me.send);
        me.render_state();
        me
    }

    fn text(&self) -> String {
        let b = self.view.buffer();
        b.text(&b.start_iter(), &b.end_iter(), false).to_string()
    }

    fn cursor(&self) -> usize {
        self.view.buffer().cursor_position().max(0) as usize
    }

    fn update_send(&self) {
        self.send.set_sensitive(!self.worktree.creating() && (!self.text().trim().is_empty() || !self.images.borrow().is_empty()));
    }

    fn add_image(self: &Rc<Self>, img: ChatImage) {
        if self.worktree.creating() {
            return;
        }
        self.images.borrow_mut().push(img);
        self.render_images();
        self.update_send();
    }

    fn add_image_path(self: &Rc<Self>, p: &std::path::Path) {
        let Ok(data) = std::fs::read(p) else { return };
        let ext = util::extension(&p.to_string_lossy());
        let media = match ext.as_str() {
            "png" => "image/png",
            "gif" => "image/gif",
            "webp" => "image/webp",
            "jpg" | "jpeg" => "image/jpeg",
            _ => return,
        };
        self.add_image(ChatImage { data, media_type: media.into() });
    }

    fn render_images(self: &Rc<Self>) {
        clear(&self.images_row);
        let images = self.images.borrow().clone();
        self.images_row.set_visible(!images.is_empty());
        for (i, img) in images.iter().enumerate() {
            let o = gtk::Overlay::new();
            if let Ok(tex) = gdk::Texture::from_bytes(&glib::Bytes::from(&img.data[..])) {
                let p = gtk::Picture::for_paintable(&tex);
                p.set_size_request(52, 52);
                p.set_content_fit(gtk::ContentFit::Cover);
                o.set_child(Some(&p));
            }
            let x = gtk::Button::from_icon_name("window-close-symbolic");
            x.add_css_class("circular");
            x.add_css_class("osd");
            x.set_tooltip_text(Some("Remove image"));
            set_label(&x, "Remove image");
            x.set_halign(gtk::Align::End);
            x.set_valign(gtk::Align::Start);
            let w = Rc::downgrade(self);
            x.connect_clicked(move |_| {
                if let Some(me) = w.upgrade() {
                    if i < me.images.borrow().len() {
                        me.images.borrow_mut().remove(i);
                    }
                    me.render_images();
                    me.update_send();
                }
            });
            o.add_overlay(&x);
            self.images_row.append(&o);
        }
    }

    fn handle_key(self: &Rc<Self>, key: gdk::Key, state: gdk::ModifierType) -> glib::Propagation {
        let shift = state.contains(gdk::ModifierType::SHIFT_MASK);
        if matches!(key, gdk::Key::Return | gdk::Key::KP_Enter | gdk::Key::Tab | gdk::Key::ISO_Left_Tab) {
            self.flush_file_completion();
        }
        let completing = self.completion.get().is_some() && !self.items.borrow().is_empty();
        match key {
            gdk::Key::Escape => {
                if self.completion.get().is_some() {
                    self.completion.set(None);
                    self.completion_box.set_visible(false);
                    return glib::Propagation::Stop;
                }
                if self.chat.busy.get() {
                    self.chat.interrupt();
                    return glib::Propagation::Stop;
                }
            }
            gdk::Key::Return | gdk::Key::KP_Enter => {
                if shift {
                    return glib::Propagation::Proceed;
                }
                if completing {
                    let i = self.completion_box.selected_row().map(|r| r.index().max(0) as usize).unwrap_or(0);
                    self.accept(i);
                } else {
                    self.submit();
                }
                return glib::Propagation::Stop;
            }
            gdk::Key::Tab | gdk::Key::ISO_Left_Tab => {
                if shift && !completing {
                    let order = ClaudeMode::ALL;
                    let cur = self.chat.permission_mode.borrow().clone();
                    let i = order.iter().position(|m| m.key() == cur).unwrap_or(0);
                    let next = order[(i + 1) % order.len()].key();
                    self.chat.set_permission_mode(next);
                    app::get().claude.composer_changed_mode(next);
                    return glib::Propagation::Stop;
                }
                if completing {
                    let i = self.completion_box.selected_row().map(|r| r.index().max(0) as usize).unwrap_or(0);
                    self.accept(i);
                    return glib::Propagation::Stop;
                }
            }
            gdk::Key::Down | gdk::Key::Up if completing => {
                let n = self.items.borrow().len() as i32;
                let cur = self.completion_box.selected_row().map(|r| r.index()).unwrap_or(0);
                let next = if key == gdk::Key::Down { (cur + 1).min(n - 1) } else { (cur - 1).max(0) };
                if let Some(row) = self.completion_box.row_at_index(next) {
                    self.completion_box.select_row(Some(&row));
                }
                return glib::Propagation::Stop;
            }
            _ => {}
        }
        glib::Propagation::Proceed
    }

    fn token_range(&self) -> Option<(usize, usize)> {
        let chars: Vec<char> = self.text().chars().collect();
        let pos = self.cursor().min(chars.len());
        let mut start = pos;
        while start > 0 {
            let c = chars[start - 1];
            if c == ' ' || c == '\n' || c == '\t' {
                break;
            }
            start -= 1;
        }
        if start < pos {
            Some((start, pos))
        } else {
            None
        }
    }

    fn update_completion(self: &Rc<Self>) {
        if let Some(id) = self.completion_timer.take() {
            id.remove();
        }
        let Some((start, end)) = self.token_range() else {
            self.completion.set(None);
            self.completion_box.set_visible(false);
            return;
        };
        let token: String = self.text().chars().skip(start).take(end - start).collect();
        if token.starts_with('@') {
            self.completion.set(Some(Completion::File));
            if self.file_search.borrow().is_none() {
                self.load_files();
                self.show_completion(&token, vec![]);
                return;
            }
            let w = Rc::downgrade(self);
            let id = glib::timeout_add_local_once(Duration::from_millis(80), move || {
                if let Some(me) = w.upgrade() {
                    me.completion_timer.take();
                    me.run_file_completion();
                }
            });
            *self.completion_timer.borrow_mut() = Some(id);
            return;
        }
        if !(token.starts_with('/') && start == 0) {
            self.completion.set(None);
            self.completion_box.set_visible(false);
            return;
        }
        self.completion.set(Some(Completion::Slash));
        let mut all = vec![("compact".to_string(), "Compact the conversation".to_string()), ("clear".to_string(), "Start a new session".to_string())];
        all.extend(self.chat.commands.borrow().iter().filter(|c| c.name != "compact" && c.name != "clear").map(|c| (c.name.clone(), c.description.clone())));
        let q = token[1..].to_lowercase();
        let mut f: Vec<(String, String)> = all.into_iter().filter(|(n, _)| q.is_empty() || n.to_lowercase().contains(&q)).collect();
        f.sort_by_key(|(n, _)| (if n.to_lowercase().starts_with(&q) { 0 } else { 1 }, n.clone()));
        self.show_completion(&token, f.into_iter().take(12).map(|(n, d)| CompletionItem { title: format!("/{n}"), detail: d, insert: format!("/{n} ") }).collect());
    }

    fn current_token(&self) -> Option<String> {
        let (start, end) = self.token_range()?;
        Some(self.text().chars().skip(start).take(end - start).collect())
    }

    fn file_items(paths: Vec<String>) -> Vec<CompletionItem> {
        paths.into_iter().map(|p| CompletionItem { title: util::last_component(&p), detail: p.clone(), insert: format!("@{p} ") }).collect()
    }

    fn flush_file_completion(self: &Rc<Self>) {
        if self.completion.get() != Some(Completion::File) {
            return;
        }
        let Some(token) = self.current_token() else { return };
        let pending = self.completion_timer.borrow().is_some();
        if !pending && *self.items_token.borrow() == token {
            return;
        }
        if let Some(id) = self.completion_timer.take() {
            id.remove();
        }
        let Some(search) = self.file_search.borrow().clone() else {
            self.show_completion(&token, vec![]);
            return;
        };
        let Some(query) = token.strip_prefix('@') else { return };
        let paths = search.run_now(query, 12, "chat.mention");
        self.show_completion(&token, Self::file_items(paths));
    }

    fn run_file_completion(self: &Rc<Self>) {
        let Some(search) = self.file_search.borrow().clone() else { return };
        let Some(token) = self.current_token() else { return };
        let Some(query) = token.strip_prefix('@').map(str::to_string) else { return };
        let w = Rc::downgrade(self);
        crate::rt::spawn_local(async move {
            let Some(paths) = search.run(&query, 12, "chat.mention").await else { return };
            let Some(me) = w.upgrade() else { return };
            if me.completion.get() != Some(Completion::File) || me.current_token().as_deref() != Some(token.as_str()) {
                return;
            }
            me.show_completion(&token, Self::file_items(paths));
        });
    }

    fn show_completion(&self, token: &str, items: Vec<CompletionItem>) {
        self.completion_box.remove_all();
        for it in &items {
            let row = hbox(8);
            pad(&row, 4);
            row.append(&label_with(&it.title, &["sy-text", "sy-bold"]));
            let d = ellipsized(&it.detail, &["sy-muted", "sy-small"]);
            row.append(&d);
            self.completion_box.append(&row);
        }
        if let Some(first) = self.completion_box.row_at_index(0) {
            self.completion_box.select_row(Some(&first));
        }
        self.completion_box.set_visible(!items.is_empty());
        *self.items.borrow_mut() = items;
        *self.items_token.borrow_mut() = token.to_string();
    }

    fn accept(self: &Rc<Self>, i: usize) {
        let insert = match self.items.borrow().get(i) {
            Some(it) => it.insert.clone(),
            None => return,
        };
        let Some((start, end)) = self.token_range() else { return };
        if insert == "/clear " {
            self.view.buffer().set_text("");
            self.completion.set(None);
            self.completion_box.set_visible(false);
            let f = self.tab.folder.clone();
            app::get().claude.new_session(&f, None, None, None, Some(crate::claude::TabKind::Chat));
            return;
        }
        let buffer = self.view.buffer();
        let mut s = buffer.iter_at_offset(start as i32);
        let mut e = buffer.iter_at_offset(end as i32);
        buffer.delete(&mut s, &mut e);
        let mut at = buffer.iter_at_offset(start as i32);
        buffer.insert(&mut at, &insert);
        self.completion.set(None);
        self.completion_box.set_visible(false);
        self.view.grab_focus();
    }

    fn load_files(self: &Rc<Self>) {
        if self.loading_files.replace(true) {
            return;
        }
        let folder = self.tab.folder.clone();
        let w = Rc::downgrade(self);
        crate::rt::spawn_local(async move {
            let list = crate::rt::blocking(move || {
                let (out, _) = crate::claude::git::run(&["ls-files", "--cached", "--others", "--exclude-standard"], &folder);
                let mut list: Vec<String> = out.lines().map(|s| s.to_string()).collect();
                if list.is_empty() {
                    let mut stack = vec![(std::path::PathBuf::from(&folder), String::new())];
                    while let Some((dir, rel)) = stack.pop() {
                        if list.len() >= 5000 {
                            break;
                        }
                        let Ok(rd) = std::fs::read_dir(&dir) else { continue };
                        for e in rd.flatten() {
                            let name = e.file_name().to_string_lossy().to_string();
                            if name == ".git" || name == "node_modules" || name == "build" || name == "target" {
                                continue;
                            }
                            let r = if rel.is_empty() { name.clone() } else { format!("{rel}/{name}") };
                            if e.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                                stack.push((e.path(), r));
                            } else {
                                list.push(r);
                            }
                        }
                    }
                }
                list.truncate(50_000);
                list
            })
            .await;
            let search = if list.is_empty() { None } else { Some(util::FuzzySearch::build(list).await) };
            let Some(me) = w.upgrade() else { return };
            let Some(search) = search else {
                me.loading_files.set(false);
                return;
            };
            *me.file_search.borrow_mut() = Some(search);
            me.loading_files.set(false);
            me.update_completion();
        });
    }

    fn submit(self: &Rc<Self>) {
        let message = self.text();
        let images = self.images.borrow().clone();
        if (message.trim().is_empty() && images.is_empty()) || self.worktree.creating() {
            return;
        }
        let w = Rc::downgrade(self);
        let waits = self.worktree.wait_for_check(move || {
            if let Some(me) = w.upgrade() {
                me.submit();
            }
        });
        if waits {
            return;
        }
        self.completion.set(None);
        self.completion_box.set_visible(false);
        if self.worktree.on() {
            return self.worktree.start((message, images), Default::default());
        }
        self.send_here(&message, images);
        self.view.buffer().set_text("");
        self.images.borrow_mut().clear();
        self.render_images();
    }

    fn send_here(&self, message: &str, images: Vec<ChatImage>) {
        if !self.chat.running.get() {
            app::get().claude.restart(&self.tab);
        }
        self.chat.send(message, images);
    }

    fn suggest(self: &Rc<Self>, prompt: &str) {
        if self.worktree.creating() {
            return;
        }
        let (w, text) = (Rc::downgrade(self), prompt.to_string());
        let waits = self.worktree.wait_for_check(move || {
            if let Some(me) = w.upgrade() {
                me.suggest(&text);
            }
        });
        if waits {
            return;
        }
        if self.worktree.on() {
            let draft = (self.text(), self.images.borrow().clone());
            return self.worktree.start((prompt.to_string(), vec![]), draft);
        }
        self.send_here(prompt, vec![]);
    }

    fn put_back(self: &Rc<Self>, text: &str, images: Vec<ChatImage>) {
        if !text.is_empty() {
            self.insert_saved(text);
        }
        self.images.borrow_mut().extend(images);
        self.render_images();
        self.update_send();
    }

    fn render_state(self: &Rc<Self>) {
        let c = &self.chat;
        let draft = c.draft.borrow_mut().take();
        if let Some(d) = draft {
            let buffer = self.view.buffer();
            buffer.set_text(&d);
            buffer.place_cursor(&buffer.end_iter());
            self.view.grab_focus();
        }
        let draft_images = std::mem::take(&mut *c.draft_images.borrow_mut());
        if !draft_images.is_empty() {
            self.images.borrow_mut().extend(draft_images);
            self.render_images();
        }
        self.worktree.update();
        let creating = self.worktree.creating();
        let locked = !self.view.is_sensitive();
        for part in [self.view.upcast_ref::<gtk::Widget>(), self.images_row.upcast_ref(), self.left.upcast_ref()] {
            part.set_sensitive(!creating);
        }
        if locked && !creating {
            self.view.grab_focus();
        }
        self.auto_send.set_visible(c.has_conversation());
        self.auto_send.set_active(crate::settings::read(|s| s.agents_auto_send_now));
        self.placeholder.set_text(if c.budget_paused.get() {
            "Paused at the cost limit — messages wait until you continue…"
        } else if c.queued_count() > 0 && !c.running.get() {
            "Queued — sends when the session starts…"
        } else if c.busy.get() {
            "Message will be queued…"
        } else {
            "Ask Claude or describe a task…"
        });
        self.stop.set_visible(c.busy.get());
        self.update_send();
        let pct = c.context.borrow().as_ref().map(|x| x.percentage).or(c.context_percent.get()).unwrap_or(0);
        self.usage.set_label(&format!("ctx {pct}%"));
        self.usage.set_tooltip_text(Some(&format!("Context {pct}% — click for usage and limits")));
        let models = c.models.borrow().clone();
        let current = c.model_value.borrow().clone();
        let ws = app::get().claude.clone();
        let saved = prompt_library::all();
        let key = format!(
            "{}|{}|{}|{}|{}|{}|{}",
            ws.defaults_key(),
            c.permission_mode.borrow(),
            current,
            c.effort.borrow(),
            c.model.borrow(),
            models.iter().map(|m| format!("{}:{}", m.value, m.efforts.join(","))).collect::<Vec<_>>().join(";"),
            saved.iter().map(|p| format!("{}:{}", p.id, p.title)).collect::<Vec<_>>().join(";")
        );
        if *self.left_key.borrow() == key {
            return;
        }
        *self.left_key.borrow_mut() = key;
        clear(&self.left);
        let mode = ClaudeMode::from_key(&c.permission_mode.borrow()).unwrap_or(ClaudeMode::Standard);
        let mut mode_menu = Menu::new();
        for m in ClaudeMode::ALL {
            let cc = c.clone();
            let w = ws.clone();
            mode_menu.item(&format!("{}{}", if m == mode { "✓ " } else { "" }, m.title()), move || {
                cc.set_permission_mode(m.key());
                w.composer_changed_mode(m.key());
            });
        }
        {
            let w = ws.clone();
            defaults_footer(&mut mode_menu, ws.mode() == mode, move || w.set_mode(mode));
        }
        let mb = crate::ui::menu::dropdown_button(mode.title(), Some(mode.icon()), &mode_menu);
        mb.add_css_class("flat");
        mb.set_tooltip_text(Some("Permission mode (Shift+Tab to cycle)"));
        self.left.append(&mb);
        let model_title = models.iter().find(|m| m.value == current).map(|m| m.display_name.clone()).unwrap_or_else(|| {
            let m = c.model.borrow().replace("claude-", "");
            if m.is_empty() {
                "Model".into()
            } else {
                m
            }
        });
        let mut model_menu = Menu::new();
        for m in &models {
            let cc = c.clone();
            let w = ws.clone();
            let v = m.value.clone();
            model_menu.item(&format!("{}{} — {}", if m.value == current { "✓ " } else { "" }, m.display_name, m.description), move || {
                cc.set_model(&v);
                w.composer_changed_model(&v);
            });
        }
        {
            let w = ws.clone();
            let v = current.clone();
            let normalized = if current == "default" { String::new() } else { current.clone() };
            defaults_footer(&mut model_menu, ws.model_value() == normalized, move || w.set_model_value(&v));
        }
        let modb = crate::ui::menu::dropdown_button(&model_title, Some("sy-memory-symbolic"), &model_menu);
        modb.add_css_class("flat");
        modb.set_sensitive(!models.is_empty());
        self.left.append(&modb);
        let efforts = models.iter().find(|m| m.value == current).map(|m| m.efforts.clone()).or_else(|| models.first().map(|m| m.efforts.clone())).unwrap_or_default();
        if !efforts.is_empty() {
            let cur = c.effort.borrow().clone();
            let mut em = Menu::new();
            let cc = c.clone();
            let w = ws.clone();
            em.item(&format!("{}Default", if cur.is_empty() { "✓ " } else { "" }), move || {
                cc.set_effort("");
                w.composer_changed_effort("");
            });
            for e in efforts {
                let cc = c.clone();
                let w = ws.clone();
                let ee = e.clone();
                em.item(&format!("{}{e}", if cur == e { "✓ " } else { "" }), move || {
                    cc.set_effort(&ee);
                    w.composer_changed_effort(&ee);
                });
            }
            {
                let w = ws.clone();
                let v = cur.clone();
                defaults_footer(&mut em, ws.effort() == cur, move || w.set_effort(&v));
            }
            let eb = crate::ui::menu::dropdown_button(if cur.is_empty() { "effort" } else { &cur }, Some("sy-gauge-symbolic"), &em);
            eb.add_css_class("flat");
            self.left.append(&eb);
        }
        let attach = icon_button("sy-photo-symbolic", "Attach image");
        let w = Rc::downgrade(self);
        attach.connect_clicked(move |_| {
            let w = w.clone();
            crate::ui::dialogs::choose_images(move |paths| {
                if let Some(me) = w.upgrade() {
                    for p in paths {
                        me.add_image_path(&p);
                    }
                }
            });
        });
        self.left.append(&attach);
        let mut prompts_menu = Menu::new();
        for p in &saved {
            let w = Rc::downgrade(self);
            let text = p.text.clone();
            prompts_menu.item(&p.title.replace('_', "__"), move || {
                if let Some(me) = w.upgrade() {
                    me.insert_saved(&text);
                }
            });
        }
        if !saved.is_empty() {
            prompts_menu.section(None);
        }
        let w = Rc::downgrade(self);
        prompts_menu.item("Save current text as a prompt", move || {
            if let Some(me) = w.upgrade() {
                if prompt_library::add(&me.text(), None).is_some() {
                    me.render_state();
                }
            }
        });
        prompts_menu.item("Manage saved prompts…", crate::ui::settings::show);
        let prompts = prompts_menu.button("sy-star-symbolic", "Saved prompts");
        prompts.add_css_class("flat");
        self.left.append(&prompts);
    }

    fn insert_saved(&self, text: &str) {
        let current = self.text().trim().to_string();
        let buffer = self.view.buffer();
        buffer.set_text(&if current.is_empty() { text.to_string() } else { format!("{current}\n\n{text}") });
        buffer.place_cursor(&buffer.end_iter());
        self.view.grab_focus();
    }

    fn usage_overlay(self: &Rc<Self>) -> gtk::Widget {
        let b = vbox(10);
        pad(&b, 12);
        b.set_size_request(320, -1);
        let c = &self.chat;
        b.append(&label_with("Context", &["heading"]));
        match c.context.borrow().clone() {
            Some(ctx) => {
                let bar = gtk::LevelBar::for_interval(0.0, 100.0);
                bar.set_value(ctx.percentage.clamp(0, 100) as f64);
                b.append(&bar);
                b.append(&label_with(&format!("{} / {} tokens · {}%", token_short(ctx.total), token_short(ctx.max), ctx.percentage), &["sy-muted", "sy-small"]));
                if let Some(t) = ctx.auto_compact_threshold.filter(|_| ctx.auto_compact_enabled) {
                    b.append(&label_with(&format!("Auto-compacts at {}", token_short(t)), &["sy-dim", "sy-small"]));
                }
                for cat in ctx.categories.iter().filter(|c| c.kind != "free" && c.tokens > 0) {
                    let row = hbox(6);
                    let n = label_with(&cat.name, &["sy-text", "sy-small"]);
                    n.set_hexpand(true);
                    row.append(&n);
                    row.append(&label_with(&token_short(cat.tokens), &["sy-muted", "sy-small", "sy-mono"]));
                    b.append(&row);
                }
            }
            None => b.append(&label_with("No context data yet", &["sy-muted", "sy-small"])),
        }
        let compact = button("Compact now");
        let cc = c.clone();
        compact.connect_clicked(move |_| cc.compact());
        compact.set_sensitive(c.running.get() && !c.busy.get());
        b.append(&compact);
        b.append(&line());
        let usage = chat::usage_for(c.config_dir.as_deref());
        let (windows, sub, note) = (usage.windows, usage.subscription, usage.overage_note);
        let head = hbox(6);
        head.append(&label_with("Plan usage", &["heading"]));
        if let Some(s) = sub {
            head.append(&chip(&s, "coral", None, false));
        }
        if let Some(a) = super::auth_view::account_chip(accounts::by_config_dir(c.config_dir.as_deref()).as_ref(), false) {
            head.append(&a);
        }
        b.append(&head);
        if windows.is_empty() {
            b.append(&wrap_label("Limits appear after the first reply in this session.", &["sy-muted", "sy-small"]));
        }
        for w in windows {
            let row = vbox(3);
            let top = hbox(6);
            let t = label_with(&window_title(&w.key), &["sy-text", "sy-small"]);
            t.set_hexpand(true);
            top.append(&t);
            top.append(&label_with(&format!("{}%", (w.utilization * 100.0).round() as i64), &["sy-muted", "sy-small"]));
            row.append(&top);
            let bar = gtk::LevelBar::for_interval(0.0, 1.0);
            bar.set_value(w.utilization.clamp(0.0, 1.0));
            row.append(&bar);
            row.append(&label_with(&resets(w.resets_at), &["sy-dim", "sy-tiny"]));
            b.append(&row);
        }
        if let Some(n) = note {
            b.append(&label_with(&n, &["fg-amber", "sy-small"]));
        }
        let page = link_button("Usage page");
        page.set_halign(gtk::Align::Start);
        page.connect_clicked(|_| util::open_url("https://claude.ai/settings/usage"));
        b.append(&page);
        b.upcast()
    }
}

fn defaults_footer(menu: &mut Menu, is_default: bool, adopt: impl Fn() + 'static) {
    menu.section(None);
    if is_default {
        menu.disabled("Default for new chats");
    } else {
        menu.item("Use for new chats", adopt);
    }
    menu.item("Agent Settings…", crate::ui::settings::show);
}
