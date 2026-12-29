use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gdk, glib};

use super::board::Screen;
use super::card::{dragged, end_menu, fill_row, install_drag, spoken_card, CardData};
use super::rows::{area_of, edge_pull, popup, pull_at_edges, row_data, slide, wants_menu, Rows};
use super::spoken_list;
use crate::jira::{self, JiraIssue, Section, Sprint, SUBTASK_STAYS};
use crate::ui::menu::Menu;
use crate::ui::widgets::*;

const TITLE: &str = "Backlog";

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Head {
    section: String,
    name: String,
    dates: Option<String>,
    visible: usize,
    total: usize,
    active: bool,
    counts: (usize, usize, usize),
    goal: Option<String>,
    open: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub(super) enum Line {
    Head(Head),
    Item(String, CardData),
    Note(String, String),
}

impl Line {
    fn section(&self) -> &str {
        match self {
            Line::Head(head) => &head.section,
            Line::Item(section, _) | Line::Note(section, _) => section,
        }
    }
}

fn thousands(n: usize) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i) % 3 == 0 {
            out.push(',');
        }
        out.push(c);
    }
    out
}

fn amount(visible: usize, total: usize) -> String {
    match (visible, total) {
        (v, t) if v != t => format!("{v} of {t} work items"),
        (_, 1) => "1 work item".to_string(),
        (_, t) => format!("{t} work items"),
    }
}

fn spoken_head(head: &Head) -> String {
    let count = amount(head.visible, head.total);
    spoken_list(&[&head.name, head.dates.as_deref().unwrap_or_default(), if head.active { "Active" } else { "" }, &count, if head.open { "expanded" } else { "collapsed" }])
}

fn name_of(sprint: Option<&Sprint>) -> &str {
    sprint.map_or(TITLE, |s| s.name.as_str())
}

pub(super) fn section_id(place: &str, sprint: Option<i64>) -> String {
    match sprint {
        Some(id) => format!("{place}|{id}"),
        None => format!("{place}|backlog"),
    }
}

pub(super) fn lines(sections: &[Section], place: &str, folded: &HashSet<String>, people: &[String], query: &str, avatar: bool) -> Vec<Line> {
    let mut out = vec![];
    for section in sections {
        let id = section_id(place, section.sprint_id());
        let visible = jira::filter(&section.issues, people, query);
        let open = !folded.contains(&id);
        out.push(Line::Head(Head {
            section: id.clone(),
            name: name_of(section.sprint.as_ref()).to_string(),
            dates: section.sprint.as_ref().and_then(jira::sprint_dates),
            visible: visible.len(),
            total: section.issues.len(),
            active: section.sprint.as_ref().is_some_and(Sprint::is_active),
            counts: jira::category_counts(&section.issues),
            goal: section.sprint.as_ref().and_then(|s| s.goal.clone()).filter(|g| !g.is_empty()),
            open,
        }));
        if !open {
            continue;
        }
        if visible.is_empty() {
            let text = if !section.issues.is_empty() {
                "Nothing here matches the filter"
            } else if section.sprint.is_some() {
                "Plan this sprint by dragging work items here"
            } else {
                "Your backlog is empty"
            };
            out.push(Line::Note(id.clone(), text.to_string()));
        }
        out.extend(visible.into_iter().map(|issue| Line::Item(id.clone(), CardData { moving: jira::is_moving(&issue.url), issue, progress: None, avatar })));
        if section.truncated {
            out.push(Line::Note(id, format!("Showing the first {} work items.", thousands(section.issues.len()))));
        }
    }
    out
}

fn fill_head(row: &gtk::Box, head: &Head) {
    let line = hbox(8);
    line.set_hexpand(true);
    line.append(&icon(if head.open { "pan-down-symbolic" } else { "pan-end-symbolic" }, 14));
    line.append(&ellipsized(&head.name, &["sy-text", "sy-bold"]));
    if let Some(dates) = &head.dates {
        line.append(&label_with(dates, &["sy-muted", "sy-small"]));
    }
    line.append(&label_with(&format!("({})", amount(head.visible, head.total)), &["sy-muted", "sy-small"]));
    if head.active {
        line.append(&chip("Active", "sky", None, false));
    }
    line.append(&spacer());
    let counts = hbox(4);
    for (count, color) in [(head.counts.0, "muted"), (head.counts.1, "sky"), (head.counts.2, "green")] {
        let l = label_with(&count.to_string(), &["jira-status", "sy-meta-num", color]);
        l.set_valign(gtk::Align::Center);
        counts.append(&l);
    }
    line.append(&tooltip(counts, "To do · In progress · Done"));
    row.append(&line);
    row.set_tooltip_text(Some(head.goal.as_deref().unwrap_or(if head.open { "Collapse" } else { "Expand" })));
}

pub(super) struct BacklogList {
    pub widget: gtk::ScrolledWindow,
    rows: Rows<Line>,
    folded: RefCell<HashSet<String>>,
    sections: RefCell<Vec<(String, Option<Sprint>)>>,
    movable: Rc<Cell<bool>>,
    screen: Weak<Screen>,
}

impl BacklogList {
    pub fn new(screen: Weak<Screen>) -> Rc<Self> {
        let movable = Rc::new(Cell::new(false));
        let (can_drag, around, menus) = (movable.clone(), screen.clone(), screen.clone());
        let changed: Rc<dyn Fn(bool)> = Rc::new(move |on| {
            if let Some(screen) = around.upgrade() {
                screen.dragging(on);
            }
        });
        let rows = Rows::new(
            move |holder, item| {
                let can_drag = can_drag.clone();
                install_drag::<Line>(
                    holder,
                    item,
                    move |line| match line {
                        Line::Item(_, card) if can_drag.get() && !card.issue.is_subtask => Some(card.clone()),
                        _ => None,
                    },
                    changed.clone(),
                );
                let click = gtk::GestureClick::new();
                click.set_button(3);
                let (item, menus) = (item.downgrade(), menus.clone());
                click.connect_pressed(move |g, _, x, y| {
                    let (Some(screen), Some(Line::Item(section, card))) = (menus.upgrade(), item.upgrade().and_then(|i| row_data::<Line>(&i))) else { return };
                    g.set_state(gtk::EventSequenceState::Claimed);
                    let Some(widget) = g.widget() else { return };
                    let list = screen.backlog();
                    let within = screen.within();
                    let at = widget.compute_point(&within, &gtk::graphene::Point::new(x as f32, y as f32)).map_or((x, y), |p| (p.x() as f64, p.y() as f64));
                    popup(&list.menu(&section, &card.issue), &within, gdk::Rectangle::new(at.0 as i32, at.1 as i32, 1, 1));
                });
                holder.add_controller(click);
            },
            |holder, item, line| {
                for class in ["jira-backlog-head", "jira-backlog-row", "jira-backlog-note", "moving", "drop-target"] {
                    holder.remove_css_class(class);
                }
                holder.set_tooltip_text(None);
                item.set_activatable(!matches!(line, Line::Note(..)));
                item.set_focusable(!matches!(line, Line::Note(..)));
                match line {
                    Line::Head(head) => {
                        holder.add_css_class("jira-backlog-head");
                        item.set_accessible_label(&spoken_head(head));
                        fill_head(holder, head);
                    }
                    Line::Item(_, card) => {
                        holder.add_css_class("jira-backlog-row");
                        if card.moving {
                            holder.add_css_class("moving");
                        }
                        item.set_accessible_label(&spoken_card(&card.issue));
                        fill_row(holder, card);
                    }
                    Line::Note(_, text) => {
                        holder.add_css_class("jira-backlog-note");
                        item.set_accessible_label(text);
                        holder.append(&wrap_label(text, &["sy-muted", "sy-small"]));
                    }
                }
            },
        );
        rows.view.add_css_class("jira-backlog");
        set_label(&rows.view, TITLE);
        let widget = gtk::ScrolledWindow::new();
        widget.set_hscrollbar_policy(gtk::PolicyType::Never);
        widget.set_vexpand(true);
        widget.set_child(Some(&rows.view));
        let me = Rc::new(BacklogList { widget, rows, folded: RefCell::default(), sections: RefCell::default(), movable, screen });
        me.connect();
        me
    }

    fn connect(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.rows.view.connect_activate(move |_, position| {
            let Some(me) = weak.upgrade() else { return };
            match me.rows.get(position) {
                Some(Line::Head(head)) => me.toggle(&head.section),
                Some(Line::Item(_, card)) => {
                    if let Some(screen) = me.screen.upgrade() {
                        screen.open_card(&card.issue);
                    }
                }
                _ => {}
            }
        });
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let weak = Rc::downgrade(self);
        keys.connect_key_pressed(move |_, key, _, modifiers| {
            let Some(me) = weak.upgrade() else { return glib::Propagation::Proceed };
            let Some(position) = me.rows.focused() else { return glib::Propagation::Proceed };
            match me.rows.get(position) {
                Some(Line::Item(section, card)) if wants_menu(key, modifiers) => {
                    let within = me.screen.upgrade().map_or_else(|| me.widget.clone().upcast(), |s| s.within());
                    let at = me.rows.widget_at(position).map(|w| area_of(&w, &within)).unwrap_or(gdk::Rectangle::new(24, 24, 1, 1));
                    popup(&me.menu(&section, &card.issue), &within, at);
                    glib::Propagation::Stop
                }
                Some(Line::Head(head)) if modifiers.is_empty() && matches!((key, head.open), (gdk::Key::Left, true) | (gdk::Key::Right, false)) => {
                    me.toggle(&head.section);
                    glib::Propagation::Stop
                }
                _ => glib::Propagation::Proceed,
            }
        });
        self.rows.view.add_controller(keys);
        let target = gtk::DropTarget::new(glib::BoxedAnyObject::static_type(), gdk::DragAction::MOVE);
        let weak = Rc::downgrade(self);
        target.connect_accept(move |_, _| weak.upgrade().is_some_and(|me| me.movable.get() && dragged().is_some_and(|d| d.connection == jira::board_view().connection)));
        for enter in [true, false] {
            let weak = Rc::downgrade(self);
            let follow = move |_: &gtk::DropTarget, x: f64, y: f64| {
                let Some(me) = weak.upgrade() else { return gdk::DragAction::empty() };
                let section = me.target_at(x, y);
                me.mark(section.as_deref());
                if section.is_some() { gdk::DragAction::MOVE } else { gdk::DragAction::empty() }
            };
            if enter {
                target.connect_enter(follow);
            } else {
                target.connect_motion(follow);
            }
        }
        let weak = Rc::downgrade(self);
        target.connect_leave(move |_| {
            if let Some(me) = weak.upgrade() {
                me.mark(None);
            }
        });
        let weak = Rc::downgrade(self);
        target.connect_drop(move |_, _, x, y| {
            let Some(me) = weak.upgrade() else { return false };
            me.mark(None);
            let (Some(section), Some(drag), Some(screen)) = (me.target_at(x, y), dragged(), me.screen.upgrade()) else { return false };
            let sprint = me.sections.borrow().iter().find(|(id, _)| *id == section).map(|(_, s)| s.clone());
            let Some(sprint) = sprint else { return false };
            screen.plan(&drag.address, sprint);
            true
        });
        self.widget.add_controller(target);
        let weak = Rc::downgrade(self);
        pull_at_edges(&self.widget, move |_, y| {
            if let Some(me) = weak.upgrade() {
                slide(&me.widget.vadjustment(), edge_pull(y, me.widget.height() as f64));
            }
        });
    }

    fn target_at(&self, x: f64, y: f64) -> Option<String> {
        let address = dragged()?.address;
        let at = self.widget.compute_point(&self.rows.view, &gtk::graphene::Point::new(x as f32, y as f32))?;
        let under = self.rows.under(at.x() as f64, at.y() as f64).and_then(|p| self.rows.get(p)).map(|l| l.section().to_string());
        let section = under.or_else(|| self.sections.borrow().last().map(|(id, _)| id.clone()))?;
        (self.section_of(&address).as_deref() != Some(section.as_str())).then_some(section)
    }

    fn section_of(&self, address: &str) -> Option<String> {
        self.rows.all().iter().find_map(|l| match l {
            Line::Item(section, card) if card.issue.url == address => Some(section.clone()),
            _ => None,
        })
    }

    fn mark(&self, section: Option<&str>) {
        for shown in self.rows.shown() {
            let on = section.is_some() && self.rows.get(shown.position).is_some_and(|l| Some(l.section()) == section);
            if on {
                shown.widget.add_css_class("drop-target");
            } else {
                shown.widget.remove_css_class("drop-target");
            }
        }
    }

    pub fn toggle(&self, section: &str) {
        {
            let mut folded = self.folded.borrow_mut();
            if !folded.remove(section) {
                folded.insert(section.to_string());
            }
        }
        let had_focus = self.rows.focused().is_some();
        if let Some(screen) = self.screen.upgrade() {
            screen.render();
        }
        if had_focus {
            if let Some(at) = self.rows.position(|l| matches!(l, Line::Head(h) if h.section == section)) {
                self.rows.focus(at);
            }
        }
    }

    fn menu(&self, section: &str, issue: &JiraIssue) -> Menu {
        let mut menu = Menu::ctx();
        let (screen, target) = (self.screen.clone(), issue.clone());
        menu.item("Open", move || {
            if let Some(screen) = screen.upgrade() {
                screen.open_card(&target);
            }
        });
        if issue.is_subtask {
            menu.disabled(SUBTASK_STAYS);
        } else if self.movable.get() {
            let busy = jira::is_moving(&issue.url);
            menu.submenu("Move to", |sub| {
                for (id, sprint) in self.sections.borrow().iter() {
                    let name = name_of(sprint.as_ref()).replace('_', "__");
                    if id == section || busy {
                        sub.disabled(&name);
                        continue;
                    }
                    let (screen, address, sprint) = (self.screen.clone(), issue.url.clone(), sprint.clone());
                    sub.item(&name, move || {
                        if let Some(screen) = screen.upgrade() {
                            screen.plan(&address, sprint.clone());
                        }
                    });
                }
            });
        }
        end_menu(&mut menu, issue);
        menu
    }

    pub fn update(&self, sections: &[Section], movable: bool, place: &str, people: &[String], query: &str, avatar: bool) {
        self.movable.set(movable);
        *self.sections.borrow_mut() = sections.iter().map(|s| (section_id(place, s.sprint_id()), s.sprint.clone())).collect();
        let next = lines(sections, place, &self.folded.borrow(), people, query, avatar);
        self.rows.set(next);
    }

    pub fn focused(&self) -> Option<String> {
        match self.rows.get(self.rows.focused()?)? {
            Line::Item(_, card) => Some(card.issue.url),
            _ => None,
        }
    }

    pub fn focus(&self, address: &str) {
        if let Some(at) = self.rows.position(|l| matches!(l, Line::Item(_, c) if c.issue.url == address)) {
            self.rows.focus(at);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn issue(key: &str, category: &str) -> JiraIssue {
        JiraIssue { key: key.into(), url: format!("https://acme.atlassian.net/browse/{key}"), summary: key.into(), status_category: category.into(), ..Default::default() }
    }

    fn sprint(id: i64, state: &str) -> Sprint {
        Sprint { id, name: format!("Sprint {id}"), state: state.into(), ..Default::default() }
    }

    fn sample() -> Vec<Section> {
        vec![
            Section { sprint: Some(sprint(1, "active")), issues: vec![issue("WEB-1", "new"), issue("WEB-2", "done")], truncated: false },
            Section { sprint: Some(sprint(2, "future")), issues: vec![], truncated: false },
            Section { sprint: None, issues: vec![issue("WEB-3", "indeterminate")], truncated: true },
        ]
    }

    #[test]
    fn sections_become_one_list() {
        let list = lines(&sample(), "c|7", &HashSet::new(), &[], "", true);
        assert_eq!(list.len(), 8);
        assert!(matches!(&list[0], Line::Head(h) if h.name == "Sprint 1" && h.active && h.counts == (1, 0, 1) && h.open));
        assert!(matches!(&list[4], Line::Note(_, t) if t == "Plan this sprint by dragging work items here"));
        assert!(matches!(&list[5], Line::Head(h) if h.name == "Backlog" && !h.active));
        assert!(matches!(&list[7], Line::Note(s, t) if s == "c|7|backlog" && t == "Showing the first 1 work items."));
    }

    #[test]
    fn a_folded_section_shows_only_its_header() {
        let folded = HashSet::from([section_id("c|7", Some(1))]);
        let list = lines(&sample(), "c|7", &folded, &[], "", true);
        assert!(matches!(&list[0], Line::Head(h) if !h.open));
        assert!(matches!(&list[1], Line::Head(h) if h.name == "Sprint 2"));
        assert_eq!(spoken_head(&Head { section: "a".into(), name: "Sprint 1".into(), dates: Some("1 Dec – 14 Dec".into()), visible: 2, total: 5, active: true, counts: (1, 1, 3), goal: None, open: false }), "Sprint 1, 1 Dec – 14 Dec, Active, 2 of 5 work items, collapsed");
    }

    #[test]
    fn a_filter_keeps_the_totals() {
        let list = lines(&sample(), "c|7", &HashSet::new(), &[], "web-2", true);
        assert!(matches!(&list[0], Line::Head(h) if h.visible == 1 && h.total == 2));
        assert!(list.iter().any(|l| matches!(l, Line::Note(_, t) if t == "Nothing here matches the filter")));
        assert_eq!(amount(1, 1), "1 work item");
        assert_eq!(amount(3, 3), "3 work items");
        assert_eq!(amount(0, 1), "0 of 1 work items");
        assert_eq!(thousands(2000), "2,000");
    }
}
