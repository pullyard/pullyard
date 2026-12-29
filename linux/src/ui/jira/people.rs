use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;

use crate::jira::{Person, UNASSIGNED};
use crate::ui::widgets::*;
use crate::util;

const SHOWN: usize = 5;
const SEARCH_FROM: usize = 9;

#[derive(Clone, Debug, PartialEq)]
pub(super) struct Choice {
    pub id: String,
    pub name: String,
    pub avatar: Option<String>,
    pub me: bool,
}

pub(super) fn choices(people: &[Person], unassigned: bool, me: Option<&Person>) -> Vec<Choice> {
    let mut out: Vec<Choice> = people.iter().map(|p| Choice { id: p.id().to_string(), name: p.display_name.clone(), avatar: p.avatar.clone(), me: me.is_some_and(|m| m.id() == p.id()) }).collect();
    if unassigned {
        out.push(Choice { id: UNASSIGNED.into(), name: "Unassigned".into(), avatar: None, me: false });
    }
    out
}

fn chosen_first(all: &[Choice], chosen: &[String]) -> Vec<Choice> {
    let (first, rest): (Vec<Choice>, Vec<Choice>) = all.iter().cloned().partition(|c| chosen.contains(&c.id));
    first.into_iter().chain(rest).collect()
}

fn toggled(chosen: &[String], id: &str) -> Vec<String> {
    let mut next: Vec<String> = chosen.iter().filter(|c| *c != id).cloned().collect();
    if next.len() == chosen.len() {
        next.push(id.to_string());
    }
    next
}

fn only(chosen: &[String], id: &str) -> Vec<String> {
    if chosen == [id] {
        vec![]
    } else {
        vec![id.to_string()]
    }
}

pub(super) struct PeopleFilter {
    pub widget: gtk::Box,
    faces: gtk::Box,
    shown: RefCell<Option<(Vec<Choice>, Vec<String>)>>,
    more: gtk::MenuButton,
    more_text: gtk::Label,
    clear: gtk::Button,
    list: gtk::Box,
    search: gtk::SearchEntry,
    checks: RefCell<Vec<(String, gtk::CheckButton)>>,
    syncing: Cell<bool>,
    change: Box<dyn Fn(Vec<String>)>,
}

fn face(choice: &Choice, size: i32) -> gtk::Widget {
    if choice.id == UNASSIGNED {
        let icon = colored_icon("sy-person-symbolic", size - 8, "muted");
        icon.set_size_request(size, size);
        return icon.upcast();
    }
    avatar(choice.avatar.as_deref(), size, Some(&choice.name)).upcast()
}

impl PeopleFilter {
    pub fn new(change: impl Fn(Vec<String>) + 'static) -> Rc<Self> {
        let widget = hbox(4);
        widget.set_valign(gtk::Align::Center);
        let faces = hbox(2);
        let more = gtk::MenuButton::new();
        more.add_css_class("flat");
        more.set_tooltip_text(Some("All assignees"));
        let more_text = gtk::Label::new(None);
        more.set_child(Some(&more_text));
        let clear = icon_button("sy-x-symbolic", "Clear assignee filter");
        widget.append(&faces);
        widget.append(&more);
        widget.append(&clear);
        let column = vbox(8);
        pad(&column, 6);
        let search = gtk::SearchEntry::new();
        search.set_placeholder_text(Some("Filter people"));
        set_label(&search, "Filter people");
        search.set_search_delay(0);
        column.append(&search);
        let list = vbox(2);
        let scroll = gtk::ScrolledWindow::new();
        scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        scroll.set_propagate_natural_height(true);
        scroll.set_propagate_natural_width(true);
        scroll.set_max_content_height(360);
        scroll.set_min_content_width(220);
        scroll.set_child(Some(&list));
        column.append(&scroll);
        let all = flat("Clear");
        column.append(&all);
        let popover = gtk::Popover::new();
        popover.set_child(Some(&column));
        more.set_popover(Some(&popover));
        let me = Rc::new(PeopleFilter { widget, faces, shown: RefCell::new(None), more, more_text, clear, list, search, checks: RefCell::new(vec![]), syncing: Cell::new(false), change: Box::new(change) });
        for b in [&me.clear, &all] {
            let weak = Rc::downgrade(&me);
            b.connect_clicked(move |_| {
                if let Some(me) = weak.upgrade() {
                    (me.change)(vec![]);
                }
            });
        }
        let weak = Rc::downgrade(&me);
        popover.connect_show(move |_| {
            if let Some(me) = weak.upgrade() {
                me.search.set_text("");
                me.fill_list();
            }
        });
        let weak = Rc::downgrade(&me);
        me.search.connect_search_changed(move |_| {
            if let Some(me) = weak.upgrade() {
                me.fill_list();
            }
        });
        me
    }

    fn chosen(&self) -> Vec<String> {
        self.shown.borrow().as_ref().map(|(_, chosen)| chosen.clone()).unwrap_or_default()
    }

    pub fn update(self: &Rc<Self>, all: Vec<Choice>, chosen: Vec<String>) {
        let next = Some((all, chosen));
        if *self.shown.borrow() == next {
            return;
        }
        *self.shown.borrow_mut() = next.clone();
        let Some((all, chosen)) = next else { return };
        let had_focus = self.faces.root().and_then(|r| r.focus()).is_some_and(|f| f.is_ancestor(&self.faces));
        clear(&self.faces);
        for choice in chosen_first(&all, &chosen).into_iter().take(SHOWN) {
            let on = chosen.contains(&choice.id);
            let tip = if chosen.len() == 1 && on { "Show everyone".to_string() } else { format!("Only {}", choice.name) };
            let b = gtk::Button::new();
            b.add_css_class("flat");
            b.add_css_class("circular");
            b.add_css_class("jira-face");
            if on {
                b.add_css_class("selected");
            } else if !chosen.is_empty() {
                b.add_css_class("dim");
            }
            b.set_child(Some(&face(&choice, 24)));
            b.set_tooltip_text(Some(&tip));
            set_label(&b, &tip);
            b.update_state(&[gtk::accessible::State::Selected(Some(on))]);
            let weak = Rc::downgrade(self);
            b.connect_clicked(move |_| {
                if let Some(me) = weak.upgrade() {
                    (me.change)(only(&me.chosen(), &choice.id));
                }
            });
            self.faces.append(&b);
        }
        if had_focus {
            if let Some(first) = self.faces.first_child() {
                first.grab_focus();
            }
        }
        let hidden = all.len().saturating_sub(SHOWN);
        self.more_text.set_text(&if chosen.is_empty() && hidden == 0 { "All assignees".to_string() } else if hidden > 0 { format!("+{hidden}") } else { format!("{} selected", chosen.len()) });
        set_label(&self.more, if chosen.is_empty() { "All assignees" } else { "Choose assignees" });
        self.clear.set_visible(!chosen.is_empty());
        self.search.set_visible(all.len() >= SEARCH_FROM);
        if self.more.popover().is_some_and(|p| p.is_visible()) {
            self.sync_checks(&chosen);
        }
    }

    fn sync_checks(&self, chosen: &[String]) {
        self.syncing.set(true);
        for (id, check) in self.checks.borrow().iter() {
            check.set_active(chosen.contains(id));
        }
        self.syncing.set(false);
    }

    fn fill_list(self: &Rc<Self>) {
        let Some((all, chosen)) = self.shown.borrow().clone() else { return };
        let query = self.search.text();
        clear(&self.list);
        let mut checks = vec![];
        for choice in all.into_iter().filter(|c| util::contains_ci(&c.name, query.trim())) {
            let row = hbox(8);
            row.append(&face(&choice, 22));
            row.append(&ellipsized(&choice.name, &["sy-text"]));
            if choice.me {
                row.append(&label_with("you", &["sy-dim", "sy-small"]));
            }
            let check = gtk::CheckButton::new();
            check.set_child(Some(&row));
            set_label(&check, &if choice.me { format!("{}, you", choice.name) } else { choice.name.clone() });
            check.set_active(chosen.contains(&choice.id));
            let (weak, id) = (Rc::downgrade(self), choice.id.clone());
            check.connect_toggled(move |_| {
                if let Some(me) = weak.upgrade().filter(|me| !me.syncing.get()) {
                    (me.change)(toggled(&me.chosen(), &id));
                }
            });
            self.list.append(&check);
            checks.push((choice.id, check));
        }
        if checks.is_empty() {
            self.list.append(&label_with("Nobody matches", &["sy-muted"]));
        }
        *self.checks.borrow_mut() = checks;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn person(name: &str) -> Person {
        Person { account_id: Some(name.to_lowercase()), display_name: name.into(), ..Default::default() }
    }

    #[test]
    fn chosen_people_come_first() {
        let people = [person("Alex"), person("Mia"), person("Sam")];
        let all = choices(&people, true, Some(&people[0]));
        assert_eq!(all.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), ["Alex", "Mia", "Sam", "Unassigned"]);
        assert!(all[0].me && !all[1].me);
        let order: Vec<String> = chosen_first(&all, &["sam".into(), UNASSIGNED.into()]).into_iter().map(|c| c.name).collect();
        assert_eq!(order, ["Sam", "Unassigned", "Alex", "Mia"]);
    }

    #[test]
    fn a_face_shows_only_that_person_and_then_everyone() {
        let both = vec!["a".to_string(), "b".to_string()];
        assert_eq!(only(&both, "a"), ["a"]);
        assert!(only(&["a".to_string()], "a").is_empty());
        assert_eq!(toggled(&both, "a"), ["b"]);
        assert_eq!(toggled(&["b".to_string()], "a"), ["b", "a"]);
    }
}
