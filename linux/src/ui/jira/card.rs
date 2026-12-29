use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gdk, glib};

use super::rows::row_data;
use super::{issue_icon, key_label, priority_color, spoken_list, status_pill};
use crate::jira::{self, JiraIssue, Progress};
use crate::ui::menu::Menu;
use crate::ui::widgets::*;
use crate::{app, util};

const CARD_TAGS: usize = 3;
const CARD_LABELS: usize = 4;

#[derive(Clone, Debug, PartialEq)]
pub(super) struct CardData {
    pub issue: JiraIssue,
    pub progress: Option<Progress>,
    pub moving: bool,
    pub avatar: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Dragged {
    pub connection: Option<String>,
    pub address: String,
    pub subtask: bool,
}

thread_local! {
    static DRAGGED: RefCell<Option<Dragged>> = const { RefCell::new(None) };
}

pub(super) fn dragged() -> Option<Dragged> {
    DRAGGED.with(|d| d.borrow().clone())
}

pub(super) fn spoken_card(issue: &JiraIssue) -> String {
    spoken_list(&[&issue.key, &issue.summary, &issue.status])
}

pub(super) fn install_drag<T: Clone + 'static>(widget: &gtk::Box, item: &gtk::ListItem, card: impl Fn(&T) -> Option<CardData> + 'static, changed: Rc<dyn Fn(bool)>) {
    let source = gtk::DragSource::new();
    source.set_actions(gdk::DragAction::MOVE);
    let (item, started) = (item.downgrade(), Rc::new(Cell::new(false)));
    source.connect_prepare(move |_, _, _| {
        let data = card(&row_data::<T>(&item.upgrade()?)?)?;
        if jira::is_moving(&data.issue.url) {
            return None;
        }
        DRAGGED.with(|d| *d.borrow_mut() = Some(Dragged { connection: data.issue.connection_id.clone(), address: data.issue.url.clone(), subtask: data.issue.is_subtask }));
        Some(gdk::ContentProvider::for_value(&glib::BoxedAnyObject::new(()).to_value()))
    });
    let (icon, begun, begin) = (widget.downgrade(), started.clone(), changed.clone());
    source.connect_drag_begin(move |source, _| {
        source.set_icon(Some(&gtk::WidgetPaintable::new(icon.upgrade().as_ref())), 16, 16);
        begun.set(true);
        begin(true);
    });
    source.connect_drag_end(move |_, _, _| {
        DRAGGED.with(|d| *d.borrow_mut() = None);
        if started.replace(false) {
            changed(false);
        }
    });
    widget.add_controller(source);
}

fn struck(l: &gtk::Label) {
    let attrs = gtk::pango::AttrList::new();
    attrs.insert(gtk::pango::AttrInt::new_strikethrough(true));
    l.set_attributes(Some(&attrs));
}

fn key_of(issue: &JiraIssue) -> gtk::Label {
    let key = key_label(&issue.key, &["sy-mono", "sy-small", if issue.is_done() { "sy-dim" } else { "sy-muted" }]);
    if issue.is_done() {
        struck(&key);
    }
    key
}

fn small_tag(text: &str, class: &str) -> gtk::Label {
    let l = ellipsized(text, &["jira-tag", "sy-tiny", class]);
    l.set_max_width_chars(18);
    l
}

fn priority_icon(issue: &JiraIssue) -> Option<gtk::Image> {
    let name = issue.priority.as_deref().filter(|p| !p.is_empty())?;
    Some(tooltip(colored_icon("sy-flag-symbolic", 12, priority_color(name)), &format!("Priority: {name}")))
}

pub(super) fn assignee_icon(issue: &JiraIssue, size: i32) -> gtk::Widget {
    match &issue.assignee {
        Some(name) => tooltip(avatar(issue.assignee_avatar.as_deref(), size, Some(name)), name).upcast(),
        None => {
            let nobody = colored_icon("sy-person-symbolic", size - 4, "muted");
            let cell = fixed_box(&[], size, size);
            cell.set_valign(gtk::Align::Center);
            centered_in(&cell, &nobody, size, size);
            tooltip(cell, "Unassigned").upcast()
        }
    }
}

fn parent_line(issue: &JiraIssue) -> Option<gtk::Box> {
    let parent = jira::parent_of(issue)?;
    let row = hbox(5);
    let (icon_name, color) = issue_icon(&parent);
    row.append(&colored_icon(icon_name, 11, color));
    row.append(&key_label(&parent.key, &["sy-mono", "sy-tiny", "sy-muted"]));
    if !parent.summary.is_empty() {
        row.append(&ellipsized(&parent.summary, &["sy-tiny", "sy-muted"]));
    }
    let tip = [parent.key.as_str(), parent.summary.as_str()].into_iter().filter(|p| !p.is_empty()).collect::<Vec<_>>().join(" · ");
    Some(tooltip(row, &format!("Parent: {tip}")))
}

pub(super) fn fill_card(card: &gtk::Box, data: &CardData) {
    let issue = &data.issue;
    let (tags, title) = jira::split_title(&issue.summary);
    let top = hbox(6);
    let (icon_name, color) = issue_icon(issue);
    top.append(&colored_icon(icon_name, 13, color));
    top.append(&key_of(issue));
    for tag in tags.iter().take(CARD_TAGS) {
        top.append(&small_tag(tag, "sy-muted"));
    }
    top.append(&spacer());
    if data.moving {
        top.append(&spinner(12));
    }
    if let Some(priority) = priority_icon(issue) {
        top.append(&priority);
    }
    card.append(&top);
    let summary = wrap_label(&title, &["sy-text"]);
    summary.set_lines(3);
    summary.set_ellipsize(gtk::pango::EllipsizeMode::End);
    card.append(&summary);
    if let Some(parent) = parent_line(issue) {
        card.append(&parent);
    }
    let bottom = hbox(5);
    for label in issue.labels.iter().take(CARD_LABELS) {
        bottom.append(&small_tag(label, "jira-label"));
    }
    bottom.append(&spacer());
    if let Some(p) = data.progress.filter(|p| p.total > 0) {
        let count = hbox(3);
        count.append(&colored_icon("sy-checklist-symbolic", 11, if p.done == p.total { "green" } else { "muted" }));
        count.append(&label_with(&format!("{}/{}", p.done, p.total), &["sy-muted", "sy-tiny", "sy-meta-num"]));
        bottom.append(&tooltip(count, &format!("{} of {} subtasks done", p.done, p.total)));
    }
    if data.avatar {
        bottom.append(&assignee_icon(issue, 20));
    }
    let empty = issue.labels.is_empty() && data.progress.is_none_or(|p| p.total == 0) && !data.avatar;
    if !empty {
        card.append(&bottom);
    }
    card.set_tooltip_text(Some(&format!("{} · {} · {}", issue.key, issue.summary, issue.status)));
}

pub(super) fn fill_row(row: &gtk::Box, data: &CardData) {
    let issue = &data.issue;
    let line = hbox(10);
    line.set_hexpand(true);
    line.set_vexpand(true);
    let (icon_name, color) = issue_icon(issue);
    line.append(&colored_icon(icon_name, 13, color));
    let key = key_of(issue);
    key.set_width_chars(9);
    line.append(&key);
    let summary = ellipsized(&issue.summary, &[if issue.is_done() { "sy-muted" } else { "sy-text" }]);
    summary.set_hexpand(true);
    line.append(&summary);
    if data.moving {
        line.append(&spinner(12));
    }
    if !issue.status.is_empty() {
        line.append(&status_pill(&issue.status, &issue.status_category, false).widget);
    }
    match priority_icon(issue) {
        Some(priority) => line.append(&priority),
        None => line.append(&fixed_box(&[], 12, 12)),
    }
    if data.avatar {
        line.append(&assignee_icon(issue, 20));
    }
    row.append(&line);
    row.set_tooltip_text(Some(&format!("{} · {} · {}", issue.key, issue.summary, issue.status)));
}

pub(super) fn end_menu(menu: &mut Menu, issue: &JiraIssue) {
    menu.section(None);
    let target = issue.clone();
    menu.item("Implement with Agent…", move || super::detail::open_implement(target.clone()));
    let (url, key, link) = (issue.url.clone(), issue.key.clone(), issue.url.clone());
    menu.item("Open in Jira", move || util::open_url(&url));
    let copied = format!("Copied {key}");
    menu.item("Copy Key", move || app::copy(&key, &copied));
    menu.item("Copy Link", move || app::copy(&link, "Copied link"));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_card_is_read_out_with_its_status() {
        let issue = JiraIssue { key: "WEB-1".into(), summary: "Faster search".into(), status: "In Progress".into(), ..Default::default() };
        assert_eq!(spoken_card(&issue), "WEB-1, Faster search, In Progress");
        assert_eq!(spoken_card(&JiraIssue { status: String::new(), ..issue }), "WEB-1, Faster search");
    }
}
