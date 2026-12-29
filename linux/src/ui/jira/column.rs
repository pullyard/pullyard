use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gdk, glib};

use super::board::Screen;
use super::card::{dragged, fill_card, install_drag, spoken_card, CardData};
use super::rows::{row_data, Rows};
use super::states::COLUMN_WIDTH;
use super::{spoken_list, status_color};
use crate::jira::{self, Column};
use crate::ui::widgets::*;

const COLORS: [&str; 3] = ["muted", "sky", "green"];

pub(super) struct ColumnView {
    pub widget: gtk::Box,
    pub column: Column,
    pub rows: Rows<CardData>,
    pub scroll: gtk::ScrolledWindow,
    index: usize,
    dot: gtk::Box,
    count: gtk::Label,
    empty: gtk::Label,
    category: RefCell<&'static str>,
    screen: Weak<Screen>,
}

pub(super) fn slot_at(middles: &[(String, f64)], y: f64) -> Option<String> {
    middles.iter().find(|(_, middle)| *middle > y).map(|(key, _)| key.clone())
}

impl ColumnView {
    pub fn new(screen: Weak<Screen>, index: usize, column: Column, droppable: Rc<Cell<bool>>) -> Rc<Self> {
        let widget = vbox(0);
        widget.add_css_class("jira-column");
        widget.set_size_request(COLUMN_WIDTH, -1);
        widget.set_accessible_role(gtk::AccessibleRole::Group);
        let head = hbox(8);
        margins(&head, 12, 12, 8, 12);
        let dot = fixed_box(&["jira-column-dot"], 8, 8);
        head.append(&dot);
        let name = ellipsized(&column.name, &["sy-text", "sy-bold"]);
        name.set_accessible_role(gtk::AccessibleRole::Heading);
        head.append(&name);
        let count = label_with("", &["sy-muted", "sy-small", "sy-meta-num"]);
        head.append(&count);
        widget.append(&head);
        let (can_drag, around, menus) = (droppable.clone(), screen.clone(), screen.clone());
        let changed: Rc<dyn Fn(bool)> = Rc::new(move |on| {
            if let Some(screen) = around.upgrade() {
                screen.dragging(on);
            }
        });
        let rows = Rows::new(
            move |holder, item| {
                holder.set_spacing(7);
                holder.add_css_class("jira-board-card");
                let can_drag = can_drag.clone();
                install_drag::<CardData>(holder, item, move |card| can_drag.get().then(|| card.clone()), changed.clone());
                let click = gtk::GestureClick::new();
                click.set_button(3);
                let (item, menus) = (item.downgrade(), menus.clone());
                click.connect_pressed(move |g, _, x, y| {
                    let (Some(screen), Some(card), Some(widget)) = (menus.upgrade(), item.upgrade().and_then(|i| row_data::<CardData>(&i)), g.widget()) else { return };
                    g.set_state(gtk::EventSequenceState::Claimed);
                    screen.card_menu(index, &card.issue, &widget, x, y);
                });
                holder.add_controller(click);
            },
            |holder, item, card: &CardData| {
                holder.remove_css_class("drop-before");
                holder.remove_css_class("drop-after");
                if card.moving {
                    holder.add_css_class("moving");
                } else {
                    holder.remove_css_class("moving");
                }
                item.set_accessible_label(&spoken_card(&card.issue));
                fill_card(holder, card);
            },
        );
        rows.view.add_css_class("jira-cards");
        set_label(&rows.view, &column.name);
        let scroll = gtk::ScrolledWindow::new();
        scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        scroll.set_vexpand(true);
        scroll.set_child(Some(&rows.view));
        let empty = label_with("Nothing here", &["sy-dim", "sy-small"]);
        empty.set_xalign(0.5);
        empty.set_valign(gtk::Align::Start);
        empty.set_can_target(false);
        empty.set_margin_top(18);
        let over = gtk::Overlay::new();
        over.set_vexpand(true);
        over.set_child(Some(&scroll));
        over.add_overlay(&empty);
        widget.append(&over);
        let me = Rc::new(ColumnView { widget, column, rows, scroll, index, dot, count, empty, category: RefCell::new(""), screen });
        me.connect(droppable);
        me
    }

    fn connect(self: &Rc<Self>, droppable: Rc<Cell<bool>>) {
        let weak = Rc::downgrade(self);
        self.rows.view.connect_activate(move |_, position| {
            let Some(me) = weak.upgrade() else { return };
            if let (Some(card), Some(screen)) = (me.rows.get(position), me.screen.upgrade()) {
                screen.open_card(&card.issue);
            }
        });
        let target = gtk::DropTarget::new(glib::BoxedAnyObject::static_type(), gdk::DragAction::MOVE);
        let filled = !self.column.status_ids.is_empty();
        target.connect_accept(move |_, _| filled && droppable.get() && dragged().is_some_and(|d| d.connection == jira::board_view().connection));
        for enter in [true, false] {
            let weak = Rc::downgrade(self);
            let follow = move |_: &gtk::DropTarget, _: f64, y: f64| {
                if let Some(me) = weak.upgrade() {
                    me.mark(Some(y));
                }
                gdk::DragAction::MOVE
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
        target.connect_drop(move |_, _, _, y| {
            let Some(me) = weak.upgrade() else { return false };
            me.mark(None);
            let (Some(drag), Some(screen)) = (dragged(), me.screen.upgrade()) else { return false };
            screen.move_card(&drag.address, &me.column, me.before(y), false);
            true
        });
        self.widget.add_controller(target);
    }

    fn middles(&self) -> Vec<(String, f64)> {
        let skipped = dragged().map(|d| d.address);
        let mut out = vec![];
        for shown in self.rows.shown() {
            let Some(card) = self.rows.get(shown.position).filter(|c| Some(&c.issue.url) != skipped.as_ref()) else { continue };
            if let Some(b) = shown.widget.compute_bounds(&self.widget) {
                out.push((card.issue.key, (b.y() + b.height() / 2.0) as f64));
            }
        }
        out
    }

    fn before(&self, y: f64) -> Option<String> {
        slot_at(&self.middles(), y)
    }

    fn mark(&self, y: Option<f64>) {
        let shown = self.rows.shown();
        let before = y.and_then(|y| self.before(y));
        let last = shown.last().map(|s| s.position);
        for s in &shown {
            let key = self.rows.get(s.position).map(|c| c.issue.key);
            let above = y.is_some() && key.is_some() && key == before;
            let below = y.is_some() && before.is_none() && Some(s.position) == last;
            for (class, on) in [("drop-before", above), ("drop-after", below)] {
                if on {
                    s.widget.add_css_class(class);
                } else {
                    s.widget.remove_css_class(class);
                }
            }
        }
        if y.is_some() {
            self.widget.add_css_class("drop-target");
        } else {
            self.widget.remove_css_class("drop-target");
        }
    }

    pub fn waits(&self, dragging: bool) {
        self.empty.set_text(if dragging && !self.column.status_ids.is_empty() { "Drop to move here" } else { "Nothing here" });
    }

    pub fn update(&self, cards: Vec<CardData>, category: &'static str) {
        if *self.category.borrow() != category {
            *self.category.borrow_mut() = category;
            for color in COLORS {
                self.dot.remove_css_class(color);
            }
            self.dot.add_css_class(status_color(category));
        }
        self.count.set_text(&cards.len().to_string());
        self.empty.set_visible(cards.is_empty());
        let count = if cards.len() == 1 { "1 work item".to_string() } else { format!("{} work items", cards.len()) };
        set_label(&self.widget, &spoken_list(&[&self.column.name, &count]));
        self.rows.set(cards);
    }

    pub fn index(&self) -> usize {
        self.index
    }

    pub fn keys(&self) -> Vec<String> {
        self.rows.all().into_iter().map(|c| c.issue.key).collect()
    }

    pub fn find(&self, address: &str) -> Option<u32> {
        self.rows.position(|c| c.issue.url == address)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_drop_lands_before_the_first_card_below_the_pointer() {
        let middles = [("WEB-1".to_string(), 40.0), ("WEB-2".to_string(), 120.0)];
        assert_eq!(slot_at(&middles, 10.0).as_deref(), Some("WEB-1"));
        assert_eq!(slot_at(&middles, 41.0).as_deref(), Some("WEB-2"));
        assert_eq!(slot_at(&middles, 300.0), None);
        assert_eq!(slot_at(&[], 5.0), None);
    }
}
