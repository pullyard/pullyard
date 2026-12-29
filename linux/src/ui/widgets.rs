use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gdk, glib};

pub use super::logo::Loader;
use crate::api::models::{CheckOutcome, LabelInfo, VisualState};
use crate::util;

pub fn label(text: &str) -> gtk::Label {
    let l = gtk::Label::new(Some(text));
    l.set_xalign(0.0);
    l
}

pub fn label_with(text: &str, classes: &[&str]) -> gtk::Label {
    let l = label(text);
    for c in classes {
        l.add_css_class(c);
    }
    l
}

pub fn wrap_label(text: &str, classes: &[&str]) -> gtk::Label {
    let l = label_with(text, classes);
    l.set_wrap(true);
    l.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    l
}

pub fn ellipsized(text: &str, classes: &[&str]) -> gtk::Label {
    let l = label_with(text, classes);
    l.set_ellipsize(gtk::pango::EllipsizeMode::End);
    l
}

pub fn selectable(l: gtk::Label) -> gtk::Label {
    l.set_selectable(true);
    l
}

pub fn hbox(spacing: i32) -> gtk::Box {
    gtk::Box::new(gtk::Orientation::Horizontal, spacing)
}

pub fn vbox(spacing: i32) -> gtk::Box {
    gtk::Box::new(gtk::Orientation::Vertical, spacing)
}

pub fn spacer() -> gtk::Box {
    let b = hbox(0);
    b.set_hexpand(true);
    b
}

pub fn line() -> gtk::Separator {
    let s = gtk::Separator::new(gtk::Orientation::Horizontal);
    s.add_css_class("sy-line");
    s
}

pub fn icon(name: &str, size: i32) -> gtk::Image {
    crate::icons::image(name, size)
}

pub fn icon_label_content(icon_name: &str, text: &str) -> gtk::Widget {
    if crate::icons::glyph(icon_name).is_some() {
        let b = hbox(6);
        b.append(&icon(icon_name, 16));
        b.append(&gtk::Label::new(Some(text)));
        b.set_halign(gtk::Align::Center);
        b.upcast()
    } else {
        let content = adw::ButtonContent::new();
        content.set_icon_name(icon_name);
        content.set_label(text);
        content.upcast()
    }
}

pub fn fixed_box(css: &[&str], width: i32, height: i32) -> gtk::Box {
    let b = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    for c in css {
        b.add_css_class(c);
    }
    b.set_size_request(width, height);
    b.set_hexpand(false);
    b.set_vexpand(false);
    b.set_halign(gtk::Align::Center);
    b.set_valign(gtk::Align::Center);
    b
}

pub fn centered_in<W: IsA<gtk::Widget>>(b: &gtk::Box, child: &W, width: i32, height: i32) {
    let c = child.as_ref();
    c.set_halign(gtk::Align::Center);
    c.set_valign(gtk::Align::Center);
    c.set_hexpand(true);
    c.set_vexpand(true);
    b.set_hexpand(false);
    b.set_vexpand(false);
    b.set_size_request(width, height);
    b.append(c);
}

pub fn colored_icon(name: &str, size: i32, color: &str) -> gtk::Image {
    let i = icon(name, size);
    i.add_css_class(&format!("fg-{color}"));
    i
}

pub fn margins<W: IsA<gtk::Widget>>(w: &W, top: i32, end: i32, bottom: i32, start: i32) {
    w.set_margin_top(top);
    w.set_margin_end(end);
    w.set_margin_bottom(bottom);
    w.set_margin_start(start);
}

pub fn pad<W: IsA<gtk::Widget>>(w: &W, all: i32) {
    margins(w, all, all, all, all);
}

pub fn clear(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

pub fn button(label: &str) -> gtk::Button {
    gtk::Button::with_label(label)
}

pub fn suggested(label: &str) -> gtk::Button {
    let b = gtk::Button::with_label(label);
    b.add_css_class("suggested-action");
    b
}

pub fn destructive(label: &str) -> gtk::Button {
    let b = gtk::Button::with_label(label);
    b.add_css_class("destructive-action");
    b
}

pub fn flat(label: &str) -> gtk::Button {
    let b = gtk::Button::with_label(label);
    b.add_css_class("flat");
    b
}

pub fn link_button(label: &str) -> gtk::Button {
    let b = gtk::Button::with_label(label);
    b.add_css_class("flat");
    b.add_css_class("sy-link");
    b
}

pub fn spoken(text: &str) -> &str {
    let t = text.trim();
    match t.rfind(" (") {
        Some(i) if t.ends_with(')') && i > 0 => t[..i].trim_end_matches('…').trim_end(),
        _ => t.trim_end_matches('…').trim_end(),
    }
}

pub fn set_label<W: IsA<gtk::Accessible>>(w: &W, text: &str) {
    w.update_property(&[gtk::accessible::Property::Label(spoken(text))]);
}

pub fn set_expanded<W: IsA<gtk::Accessible>>(w: &W, expanded: bool) {
    w.update_state(&[gtk::accessible::State::Expanded(Some(expanded))]);
}

pub fn decorative<W: IsA<gtk::Accessible>>(w: &W) {
    w.update_state(&[gtk::accessible::State::Hidden(true)]);
}

pub fn icon_button(icon_name: &str, tooltip: &str) -> gtk::Button {
    let b = gtk::Button::new();
    crate::icons::set_button_icon(&b, icon_name);
    b.set_tooltip_text(Some(tooltip));
    set_label(&b, tooltip);
    b.add_css_class("flat");
    b
}

pub fn tinted(label: &str, color: &str) -> gtk::Button {
    let b = gtk::Button::with_label(label);
    b.add_css_class(&format!("tint-{color}"));
    b
}

pub fn icon_label_button(icon_name: &str, text: &str) -> gtk::Button {
    let b = gtk::Button::new();
    b.set_child(Some(&icon_label_content(icon_name, text)));
    b
}

pub fn chip(text: &str, color: &str, icon_name: Option<&str>, mono: bool) -> gtk::Box {
    let b = hbox(4);
    b.add_css_class("chip");
    b.add_css_class(color);
    if mono {
        b.add_css_class("mono");
    }
    if let Some(i) = icon_name {
        b.append(&icon(i, 11));
    }
    let l = gtk::Label::new(Some(text));
    l.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
    l.set_max_width_chars(40);
    b.append(&l);
    b.set_valign(gtk::Align::Center);
    b.set_halign(gtk::Align::Start);
    b
}

pub fn label_chip(l: &LabelInfo) -> gtk::Label {
    let w = gtk::Label::new(Some(&l.name));
    w.add_css_class("label-chip");
    w.add_css_class(&crate::theme::hex_class(&l.color));
    w.set_valign(gtk::Align::Center);
    w
}

pub fn icon_tile(icon_name: &str, color: &str, size: i32) -> gtk::Box {
    let tile_class = format!("tile-{color}");
    let b = fixed_box(&["icon-tile", tile_class.as_str()], size, size);
    centered_in(&b, &icon(icon_name, ((size as f64) * 0.55).round() as i32), size, size);
    b
}

pub fn decor<W: IsA<gtk::Widget>>(w: W) -> W {
    w.add_css_class("decor");
    w
}

pub fn state_badge(state: VisualState, compact: bool) -> gtk::Widget {
    if compact {
        let b = fixed_box(&["state-dot", state.css()], 22, 22);
        b.set_valign(gtk::Align::Start);
        centered_in(&b, &icon(state.compact_icon(), 12), 22, 22);
        b.set_tooltip_text(Some(state.title()));
        b.set_accessible_role(gtk::AccessibleRole::Img);
        set_label(&b, state.title());
        b.upcast()
    } else {
        let b = hbox(5);
        b.add_css_class("state-pill");
        b.add_css_class(state.css());
        b.append(&icon(state.icon(), 13));
        b.append(&gtk::Label::new(Some(state.title())));
        b.set_valign(gtk::Align::Center);
        b.upcast()
    }
}

pub fn diff_stat(additions: i64, deletions: i64) -> gtk::Box {
    let b = hbox(4);
    let a = label_with(&format!("+{}", util::thousands(additions)), &["fg-green", "sy-small", "sy-mono"]);
    let d = label_with(&format!("−{}", util::thousands(deletions)), &["fg-red", "sy-small", "sy-mono"]);
    b.append(&a);
    b.append(&d);
    b.set_valign(gtk::Align::Center);
    b
}

pub fn status_chip(text: &str, color: &str, icon_name: Option<&str>) -> gtk::Box {
    let b = hbox(3);
    b.add_css_class("status-chip");
    b.add_css_class(color);
    if let Some(i) = icon_name {
        let img = icon(i, 10);
        decorative(&img);
        b.append(&img);
    }
    let l = gtk::Label::new(Some(text));
    l.add_css_class("sy-meta-num");
    l.set_single_line_mode(true);
    b.append(&l);
    b.set_valign(gtk::Align::Center);
    b.set_halign(gtk::Align::Start);
    b.set_hexpand(false);
    b
}

pub fn ci_chip(state: Option<&str>) -> Option<gtk::Box> {
    let (text, color, glyph, tip) = match state? {
        "SUCCESS" => ("Passing", "green", "sy-check-circle-symbolic", "All checks passed"),
        "FAILURE" | "ERROR" => ("Failing", "red", "sy-x-circle-symbolic", "Some checks failed"),
        "PENDING" | "EXPECTED" => ("Running", "amber", "sy-clock-symbolic", "Checks are running"),
        _ => return None,
    };
    let c = status_chip(text, color, Some(glyph));
    c.set_tooltip_text(Some(tip));
    set_label(&c, tip);
    Some(c)
}

pub fn review_chip(decision: Option<&str>) -> Option<gtk::Widget> {
    match decision? {
        "APPROVED" => Some(tooltip(status_chip("Approved", "green", Some("sy-check-symbolic")), "Approved").upcast()),
        "CHANGES_REQUESTED" => Some(tooltip(status_chip("Changes requested", "red", Some("sy-plusminus-symbolic")), "Changes requested").upcast()),
        "REVIEW_REQUIRED" => Some(status_icon("sy-eye-symbolic", 12, "muted", "Review required").upcast()),
        _ => None,
    }
}

pub fn checks_summary(failed: usize, pending: usize, passed: usize) -> String {
    let mut parts = vec![];
    if failed > 0 {
        parts.push(format!("{failed} failing"));
    }
    if pending > 0 {
        parts.push(format!("{pending} running"));
    }
    if passed > 0 || parts.is_empty() {
        parts.push(format!("{passed} passing"));
    }
    parts.join(" · ")
}

pub fn ci_icon(state: Option<&str>) -> Option<gtk::Image> {
    let (name, color) = match state? {
        "SUCCESS" => ("sy-check-symbolic", "green"),
        "FAILURE" | "ERROR" => ("sy-x-symbolic", "red"),
        "PENDING" | "EXPECTED" => ("sy-clock-symbolic", "amber"),
        _ => return None,
    };
    let i = colored_icon(name, 12, color);
    let text = match color {
        "green" => "Checks passed",
        "red" => "Checks failed",
        _ => "Checks running",
    };
    i.set_tooltip_text(Some(text));
    set_label(&i, text);
    Some(i)
}

pub fn outcome_icon(o: CheckOutcome) -> gtk::Image {
    let (i, text) = match o {
        CheckOutcome::Success => (colored_icon("sy-check-symbolic", 14, "green"), "Passed"),
        CheckOutcome::Failure => (colored_icon("sy-x-symbolic", 14, "red"), "Failed"),
        CheckOutcome::Pending => (colored_icon("sy-clock-symbolic", 14, "amber"), "Pending"),
        CheckOutcome::Neutral => (colored_icon("sy-dot-symbolic", 14, "muted"), "Neutral"),
        CheckOutcome::Skipped => (colored_icon("sy-issue-skip-symbolic", 14, "muted"), "Skipped"),
    };
    set_label(&i, text);
    i
}

pub fn status_icon(name: &str, size: i32, color: &str, text: &str) -> gtk::Image {
    let i = colored_icon(name, size, color);
    i.set_tooltip_text(Some(text));
    set_label(&i, text);
    i
}

pub fn rebuild_rows(list: &gtk::ListBox, build: impl FnOnce()) {
    let scroller = list.ancestor(gtk::ScrolledWindow::static_type()).and_downcast::<gtk::ScrolledWindow>();
    let pos = scroller.as_ref().map(|s| s.vadjustment().value());
    let focused = list.root().and_then(|r| r.focus()).is_some_and(|f| f.is_ancestor(list));
    let focus = list.focus_child().and_downcast::<gtk::ListBoxRow>().map(|r| r.index()).filter(|_| focused);
    list.remove_all();
    build();
    if let (Some(s), Some(v)) = (scroller, pos) {
        let adj = s.vadjustment();
        adj.set_value(v);
        glib::idle_add_local_once(move || adj.set_value(v));
    }
    if let Some(row) = focus.and_then(|i| list.row_at_index(i)) {
        row.grab_focus();
    }
}

pub fn scrolled<W: IsA<gtk::Widget>>(child: &W) -> gtk::ScrolledWindow {
    let s = gtk::ScrolledWindow::new();
    s.set_hscrollbar_policy(gtk::PolicyType::Never);
    s.set_child(Some(child));
    s.set_vexpand(true);
    s.set_hexpand(true);
    s
}

pub fn scrolled_both<W: IsA<gtk::Widget>>(child: &W) -> gtk::ScrolledWindow {
    let s = gtk::ScrolledWindow::new();
    s.set_child(Some(child));
    s.set_vexpand(true);
    s.set_hexpand(true);
    s
}

pub fn loading() -> gtk::Widget {
    let s = Loader::logo(44);
    s.set_halign(gtk::Align::Center);
    s.set_valign(gtk::Align::Center);
    s.set_vexpand(true);
    s.set_hexpand(true);
    s.upcast()
}

pub fn after_next_paint<W: IsA<gtk::Widget>>(w: &W, f: impl FnOnce() + 'static) {
    let Some(clock) = w.frame_clock() else { return };
    let pending = RefCell::new(Some(f));
    let handler: Rc<RefCell<Option<glib::SignalHandlerId>>> = Rc::new(RefCell::new(None));
    let h = handler.clone();
    let id = clock.connect_after_paint(move |c| {
        if let Some(f) = pending.borrow_mut().take() {
            f();
        }
        if let Some(id) = h.borrow_mut().take() {
            c.disconnect(id);
        }
    });
    *handler.borrow_mut() = Some(id);
    clock.request_phase(gdk::FrameClockPhase::PAINT);
}

pub fn spinner(size: i32) -> Loader {
    let s = Loader::inline(size);
    s.set_valign(gtk::Align::Center);
    s
}

pub fn wake_spinner(size: i32) -> Loader {
    let s = Loader::wake(size);
    s.set_valign(gtk::Align::Center);
    s
}

pub fn logo_loader(size: i32) -> Loader {
    let s = Loader::logo(size);
    s.set_halign(gtk::Align::Center);
    s.set_valign(gtk::Align::Center);
    s
}

fn status_box() -> gtk::Box {
    let b = vbox(12);
    b.add_css_class("sy-status");
    b.set_valign(gtk::Align::Center);
    b.set_halign(gtk::Align::Center);
    b.set_vexpand(true);
    b.set_hexpand(true);
    pad(&b, 24);
    b
}

fn status_texts(b: &gtk::Box, title: &str, message: Option<&str>, selectable: bool) {
    let texts = vbox(4);
    let t = label_with(title, &["sy-status-title"]);
    t.set_xalign(0.5);
    t.set_justify(gtk::Justification::Center);
    t.set_wrap(true);
    t.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    t.set_lines(2);
    t.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
    t.set_max_width_chars(36);
    texts.append(&t);
    if let Some(m) = message.filter(|m| !m.is_empty()) {
        let l = wrap_label(m, &["sy-status-message"]);
        l.set_justify(gtk::Justification::Center);
        l.set_xalign(0.5);
        l.set_max_width_chars(if selectable { 60 } else { 40 });
        l.set_selectable(selectable);
        texts.append(&l);
    }
    b.append(&texts);
}

fn status_button(b: &gtk::Box, title: &str, action: impl Fn() + 'static) -> gtk::Button {
    let btn = button(title);
    btn.add_css_class("pill");
    btn.add_css_class("sy-status-button");
    btn.set_halign(gtk::Align::Center);
    btn.connect_clicked(move |_| action());
    b.append(&btn);
    btn
}

pub fn error_state(message: &str, retry: Option<Box<dyn Fn()>>) -> gtk::Widget {
    let b = status_box();
    let tile = icon_tile("sy-attention-symbolic", "red", 44);
    decorative(&tile);
    b.append(&tile);
    status_texts(&b, "Couldn't load", Some(message), true);
    if let Some(retry) = retry {
        status_button(&b, "Retry", retry);
    }
    b.upcast()
}

pub fn empty_note(title: &str, message: Option<&str>) -> gtk::Widget {
    empty_note_action(title, message, None)
}

pub fn empty_note_action(title: &str, message: Option<&str>, action: Option<(&str, Box<dyn Fn()>)>) -> gtk::Widget {
    let b = status_box();
    b.append(&Loader::draw_once(64, title, 1.4));
    status_texts(&b, title, message, false);
    if let Some((label, f)) = action {
        status_button(&b, label, f);
    }
    b.upcast()
}

pub fn no_matches(filter: &str, clear: impl Fn() + 'static) -> gtk::Widget {
    let b = status_box();
    let tile = icon_tile("system-search-symbolic", "muted", 44);
    decorative(&tile);
    b.append(&tile);
    status_texts(&b, &format!("No matches for “{filter}”"), Some("Try a different search."), false);
    status_button(&b, "Clear filter", clear);
    b.upcast()
}

pub fn set_status<W: IsA<gtk::Widget>>(holder: &gtk::Box, child: &W) {
    clear(holder);
    holder.append(child);
}

pub fn empty_state(icon_name: &str, color: &str, title: &str, subtitle: Option<&str>) -> gtk::Widget {
    let b = vbox(10);
    b.set_valign(gtk::Align::Center);
    b.set_halign(gtk::Align::Center);
    b.set_vexpand(true);
    b.set_hexpand(true);
    pad(&b, 24);
    b.append(&decor(icon_tile(icon_name, color, 52)));
    let t = label_with(title, &["sy-muted"]);
    t.set_xalign(0.5);
    t.set_justify(gtk::Justification::Center);
    t.set_wrap(true);
    t.set_natural_wrap_mode(gtk::NaturalWrapMode::None);
    t.set_max_width_chars(48);
    b.append(&t);
    if let Some(s) = subtitle {
        let l = label_with(s, &["sy-dim", "sy-small"]);
        l.set_xalign(0.5);
        b.append(&l);
    }
    b.upcast()
}

thread_local! {
    static TEXTURES: RefCell<HashMap<String, Option<gdk::Texture>>> = RefCell::new(HashMap::new());
    static WAITING: RefCell<HashMap<String, Vec<glib::WeakRef<adw::Avatar>>>> = RefCell::new(HashMap::new());
}

pub fn ringed_avatar(url: Option<&str>, size: i32, name: Option<&str>) -> adw::Avatar {
    let a = avatar(url, size, name);
    a.add_css_class("sy-avatar-ring");
    a
}

pub fn avatar(url: Option<&str>, size: i32, name: Option<&str>) -> adw::Avatar {
    let a = adw::Avatar::new(size, name, name.is_some());
    a.set_valign(gtk::Align::Center);
    if let Some(url) = url.filter(|u| !u.is_empty()) {
        load_avatar(&a, url, size);
    }
    a
}

pub fn load_avatar(a: &adw::Avatar, url: &str, size: i32) {
    let key = format!("{url}|{}", size.max(24));
    let cached = TEXTURES.with(|t| t.borrow().get(&key).cloned());
    match cached {
        Some(Some(tex)) => {
            a.set_custom_image(Some(&tex));
            return;
        }
        Some(None) => return,
        None => {}
    }
    let first = WAITING.with(|w| {
        let mut w = w.borrow_mut();
        let entry = w.entry(key.clone()).or_default();
        entry.push(a.downgrade());
        entry.len() == 1
    });
    if !first {
        return;
    }
    let url = url.to_string();
    let px = size.max(24);
    crate::rt::spawn_local(async move {
        let bytes = crate::rt::run(async move { crate::api::GitHubApi::avatar(&url, px).await }).await;
        let tex = bytes.and_then(|b| gdk::Texture::from_bytes(&glib::Bytes::from_owned(b)).ok());
        TEXTURES.with(|t| t.borrow_mut().insert(key.clone(), tex.clone()));
        let waiters = WAITING.with(|w| w.borrow_mut().remove(&key)).unwrap_or_default();
        if let Some(tex) = tex {
            for w in waiters {
                if let Some(a) = w.upgrade() {
                    a.set_custom_image(Some(&tex));
                }
            }
        }
    });
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RefreshFailure {
    Offline,
    RateLimited(Option<String>),
    SignIn,
    Other,
}

impl RefreshFailure {
    pub fn classify(message: &str, rate_limited_until: Option<String>, online: bool) -> Self {
        let m = message.to_lowercase();
        if rate_limited_until.is_some() {
            return RefreshFailure::RateLimited(rate_limited_until);
        }
        if m.contains("rate limit") {
            return RefreshFailure::RateLimited(None);
        }
        if !online || m.contains("offline") || m.contains("not connected") || m.contains("network is unreachable") || m.contains("error sending request") || m.contains("dns error") || m.contains("connection refused") || m.contains("timed out") {
            return RefreshFailure::Offline;
        }
        if m.contains("bad credentials") || m.contains("401") || m.contains("sign in") || m.contains("unauthorized") {
            return RefreshFailure::SignIn;
        }
        RefreshFailure::Other
    }

    pub fn short(&self) -> String {
        match self {
            RefreshFailure::Offline => "Offline".into(),
            RefreshFailure::RateLimited(Some(at)) => format!("Rate-limited until {at}"),
            RefreshFailure::RateLimited(None) => "Rate-limited".into(),
            RefreshFailure::SignIn => "Sign in again".into(),
            RefreshFailure::Other => "Couldn't refresh".into(),
        }
    }
}

pub const STALE_AFTER_SECONDS: i64 = 300;

pub fn is_stale(updated: Option<chrono::DateTime<chrono::Utc>>, refreshing: bool, failed: bool, now: chrono::DateTime<chrono::Utc>) -> bool {
    !refreshing && !failed && updated.is_some_and(|u| (now - u).num_seconds() > STALE_AFTER_SECONDS)
}

fn network_available() -> bool {
    gtk::gio::NetworkMonitor::default().is_network_available()
}

thread_local! {
    static DETAIL_PILLS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    static DETAIL_PILLS_CHANGED: crate::signal::Signal<usize> = const { crate::signal::Signal::new() };
}

fn set_detail_pills(delta: isize) {
    let n = DETAIL_PILLS.with(|c| {
        let n = (c.get() as isize + delta).max(0) as usize;
        c.set(n);
        n
    });
    DETAIL_PILLS_CHANGED.with(|s| s.emit(&n));
}

struct Pill {
    button: glib::WeakRef<gtk::Button>,
    icon: gtk::Stack,
    text: gtk::Label,
}

pub struct RefreshStatus {
    pub widget: gtk::Box,
    icon: gtk::Stack,
    text: gtk::Label,
    retry: gtk::Button,
    state: Rc<RefCell<(Option<chrono::DateTime<chrono::Utc>>, bool, Option<String>)>>,
    compact: bool,
    pills: RefCell<Vec<Pill>>,
    on_refresh: Rc<dyn Fn()>,
}

fn refresh_icon_stack(size: i32) -> gtk::Stack {
    let icon_stack = gtk::Stack::new();
    icon_stack.add_named(&spinner(size), Some("spin"));
    icon_stack.add_named(&status_icon("sy-attention-symbolic", size, "amber", "Refresh failed"), Some("warn"));
    icon_stack.add_named(&icon("view-refresh-symbolic", size), Some("idle"));
    icon_stack.set_visible_child_name("idle");
    icon_stack
}

impl RefreshStatus {
    pub fn new(compact: bool, on_retry: impl Fn() + 'static) -> Rc<Self> {
        let widget = hbox(5);
        widget.add_css_class("sy-muted");
        widget.add_css_class("sy-small");
        widget.add_css_class("refresh-status");
        widget.set_valign(gtk::Align::Center);
        let icon_stack = refresh_icon_stack(12);
        let text = label("");
        text.add_css_class("sy-meta-num");
        let retry = link_button("Retry");
        retry.set_visible(false);
        let on_refresh: Rc<dyn Fn()> = Rc::new(on_retry);
        let r = on_refresh.clone();
        retry.connect_clicked(move |_| r());
        widget.append(&icon_stack);
        widget.append(&text);
        widget.append(&retry);
        let me = Rc::new(RefreshStatus { widget, icon: icon_stack, text, retry, state: Rc::new(RefCell::new((None, false, None))), compact, pills: RefCell::new(Vec::new()), on_refresh });
        let weak = Rc::downgrade(&me);
        glib::timeout_add_seconds_local(5, move || match weak.upgrade() {
            Some(me) => {
                me.render();
                glib::ControlFlow::Continue
            }
            None => glib::ControlFlow::Break,
        });
        me.render();
        me
    }

    pub fn update(&self, updated: Option<chrono::DateTime<chrono::Utc>>, refreshing: bool, error: Option<String>) {
        *self.state.borrow_mut() = (updated, refreshing, error);
        self.render();
    }

    fn pill(&self) -> gtk::Button {
        let b = gtk::Button::new();
        b.add_css_class("refresh-pill");
        b.set_valign(gtk::Align::Center);
        let content = hbox(5);
        let icon_stack = refresh_icon_stack(12);
        let text = label("");
        content.append(&icon_stack);
        content.append(&text);
        b.set_child(Some(&content));
        set_label(&b, "Refresh");
        let r = self.on_refresh.clone();
        b.connect_clicked(move |_| r());
        self.pills.borrow_mut().push(Pill { button: b.downgrade(), icon: icon_stack, text });
        self.render();
        b
    }

    pub fn header_button(&self) -> gtk::Button {
        let b = self.pill();
        b.set_visible(DETAIL_PILLS.with(|c| c.get()) == 0);
        let weak = b.downgrade();
        DETAIL_PILLS_CHANGED.with(|s| {
            s.connect(move |n| match weak.upgrade() {
                Some(b) => {
                    b.set_visible(*n == 0);
                    true
                }
                None => false,
            })
        });
        b
    }

    pub fn detail_pill(&self) -> gtk::Button {
        let b = self.pill();
        b.connect_map(|_| set_detail_pills(1));
        b.connect_unmap(|_| set_detail_pills(-1));
        b
    }

    fn failure(&self, error: &Option<String>) -> Option<RefreshFailure> {
        let paused = crate::api::rate_limited_until().map(|t| t.with_timezone(&chrono::Local).format("%H:%M").to_string());
        match error {
            Some(e) => Some(RefreshFailure::classify(e, paused, network_available())),
            None => paused.map(|at| RefreshFailure::RateLimited(Some(at))),
        }
    }

    fn render(&self) {
        let (updated, refreshing, error) = self.state.borrow().clone();
        let failure = if refreshing { None } else { self.failure(&error) };
        let now = chrono::Utc::now();
        let stale = is_stale(updated, refreshing, failure.is_some(), now);
        let icon_name = if refreshing {
            "spin"
        } else if failure.is_some() {
            "warn"
        } else {
            "idle"
        };
        self.icon.set_visible_child_name(icon_name);
        let compact_text = if refreshing {
            "Updating…".to_string()
        } else if let Some(f) = &failure {
            f.short()
        } else {
            updated.map(util::refresh_ago).unwrap_or_default()
        };
        let text = if refreshing {
            match updated.filter(|u| !self.compact && (now - *u).num_seconds() >= 60) {
                Some(u) => format!("Updated {} · updating…", util::refresh_ago(u)),
                None => "Updating…".to_string(),
            }
        } else if let Some(f) = &failure {
            f.short()
        } else if let Some(u) = updated {
            let ago = util::refresh_ago(u);
            if self.compact {
                ago
            } else {
                format!("Updated {ago}")
            }
        } else if self.compact {
            String::new()
        } else {
            "Not updated yet".into()
        };
        self.text.set_text(&text);
        let rate_limited = matches!(failure, Some(RefreshFailure::RateLimited(_)));
        self.retry.set_visible(failure.is_some() && !rate_limited);
        if stale {
            self.widget.add_css_class("stale");
        } else {
            self.widget.remove_css_class("stale");
        }
        let tooltip = match (&failure, &error) {
            (Some(RefreshFailure::RateLimited(Some(at))), _) => format!("{} rate limit reached. Live updates and loading resume at {at}; your changes still go through.", crate::app::provider().title()),
            (Some(RefreshFailure::SignIn), _) => "Your session expired. Sign in again from the account menu.".to_string(),
            (Some(_), Some(e)) => format!("Last refresh failed: {e}. Click to retry"),
            _ => "Refresh this view · Ctrl+R refreshes everything".to_string(),
        };
        self.widget.set_tooltip_text(Some(&tooltip));
        self.pills.borrow_mut().retain(|p| match p.button.upgrade() {
            Some(b) => {
                b.set_sensitive(!refreshing);
                p.icon.set_visible_child_name(icon_name);
                p.text.set_text(&compact_text);
                p.text.set_visible(!compact_text.is_empty());
                b.set_tooltip_text(Some(&tooltip));
                for (class, on) in [("stale", stale), ("failed", failure.is_some())] {
                    if on {
                        b.add_css_class(class);
                    } else {
                        b.remove_css_class(class);
                    }
                }
                true
            }
            None => false,
        });
    }
}

pub fn footer(status: &RefreshStatus) -> gtk::Box {
    let b = hbox(0);
    b.add_css_class("refresh-footer");
    status.widget.set_halign(gtk::Align::Center);
    status.widget.set_hexpand(true);
    b.append(&status.widget);
    b
}

pub fn header_title(title: &str, subtitle: &str) -> adw::WindowTitle {
    adw::WindowTitle::new(title, subtitle)
}

pub fn toolbar_page(title: &str, subtitle: &str, content: &impl IsA<gtk::Widget>) -> (adw::ToolbarView, adw::HeaderBar, adw::WindowTitle) {
    let tv = adw::ToolbarView::new();
    let hb = adw::HeaderBar::new();
    let wt = header_title(title, subtitle);
    hb.set_title_widget(Some(&wt));
    tv.add_top_bar(&hb);
    tv.set_content(Some(content));
    (tv, hb, wt)
}

pub fn frame<W: IsA<gtk::Widget>>(child: &W, class: &str) -> gtk::Box {
    let b = vbox(0);
    b.add_css_class(class);
    b.append(child);
    b
}

pub fn tooltip<W: IsA<gtk::Widget>>(w: W, text: &str) -> W {
    w.set_tooltip_text(Some(text));
    w
}

pub fn on_click_widget<W: IsA<gtk::Widget>>(w: &W, f: impl Fn() + 'static) {
    let g = gtk::GestureClick::new();
    g.set_button(1);
    g.connect_released(move |gesture, n, _, _| {
        if n == 1 {
            gesture.set_state(gtk::EventSequenceState::Claimed);
            f();
        }
    });
    w.add_controller(g);
    w.set_cursor_from_name(Some("pointer"));
}

pub fn branch_chip(name: &str, color: &str) -> gtk::Button {
    let b = gtk::Button::new();
    b.add_css_class("flat");
    b.add_css_class("chip-button");
    b.set_child(Some(&chip(name, color, None, true)));
    b.set_valign(gtk::Align::Center);
    b.set_tooltip_text(Some("Copy branch name"));
    set_label(&b, &format!("Branch {name}, copy the branch name"));
    let n = name.to_string();
    b.connect_clicked(move |_| crate::app::copy(&n, &format!("Copied {n}")));
    b
}

pub fn branch_tag(name: &str) -> gtk::Box {
    chip(name, crate::theme::branch_color(name), Some("sy-branch-symbolic"), false)
}

pub fn pr_tag(number: i64) -> gtk::Box {
    chip(&format!("#{number}"), "violet", Some("sy-pr-symbolic"), false)
}

pub fn keep_alive<W: IsA<gtk::Widget>, T: 'static>(widget: &W, value: T) {
    let holder = RefCell::new(Some(value));
    widget.connect_destroy(move |_| {
        holder.borrow_mut().take();
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refresh_failures_are_typed() {
        assert_eq!(RefreshFailure::classify("API rate limit exceeded", None, true), RefreshFailure::RateLimited(None));
        assert_eq!(RefreshFailure::classify("x", Some("14:02".into()), true).short(), "Rate-limited until 14:02");
        assert_eq!(RefreshFailure::classify("Bad credentials", None, true), RefreshFailure::SignIn);
        assert_eq!(RefreshFailure::classify("error sending request for url", None, true), RefreshFailure::Offline);
        assert_eq!(RefreshFailure::classify("boom", None, false), RefreshFailure::Offline);
        assert_eq!(RefreshFailure::classify("HTTP 502", None, true).short(), "Couldn't refresh");
    }

    #[test]
    fn stale_after_five_minutes() {
        let now = chrono::Utc::now();
        assert!(!is_stale(Some(now - chrono::Duration::seconds(299)), false, false, now));
        assert!(is_stale(Some(now - chrono::Duration::seconds(301)), false, false, now));
        assert!(!is_stale(Some(now - chrono::Duration::seconds(900)), true, false, now));
        assert!(!is_stale(None, false, false, now));
    }
}
