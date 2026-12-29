use std::rc::Rc;

use adw::prelude::*;
use gtk::glib;

use crate::ui::widgets::*;

pub(super) struct Choice {
    text: String,
    note: Option<String>,
    on: bool,
    off: bool,
    face: Option<gtk::Widget>,
    run: Box<dyn Fn()>,
}

pub(super) enum Part {
    Title(String),
    Note(String),
    Line,
    Row(Choice),
}

impl Choice {
    pub fn new(text: &str, run: impl Fn() + 'static) -> Self {
        Choice { text: text.to_string(), note: None, on: false, off: false, face: None, run: Box::new(run) }
    }

    pub fn on(mut self, on: bool) -> Self {
        self.on = on;
        self
    }

    pub fn off(mut self, off: bool) -> Self {
        self.off = off;
        self
    }

    pub fn note(mut self, note: impl Into<Option<String>>) -> Self {
        self.note = note.into().filter(|n| !n.is_empty());
        self
    }

    pub fn face(mut self, face: &impl IsA<gtk::Widget>) -> Self {
        self.face = Some(face.clone().upcast());
        self
    }

    pub fn part(self) -> Part {
        Part::Row(self)
    }
}

pub(super) fn spoken_choice(text: &str, note: Option<&str>, on: bool) -> String {
    super::spoken_list(&[text, note.unwrap_or_default(), if on { "current" } else { "" }])
}

fn row(choice: Choice, close: &Rc<dyn Fn()>) -> gtk::Button {
    let line = hbox(8);
    let check = icon("sy-check-symbolic", 12);
    check.set_opacity(if choice.on { 1.0 } else { 0.0 });
    line.append(&check);
    if let Some(face) = &choice.face {
        face.set_valign(gtk::Align::Center);
        face.set_size_request(20, -1);
        line.append(face);
    }
    let texts = vbox(1);
    texts.set_valign(gtk::Align::Center);
    texts.append(&{
        let l = ellipsized(&choice.text, &["sy-text"]);
        l.set_max_width_chars(44);
        l
    });
    if let Some(note) = &choice.note {
        let l = ellipsized(note, &["sy-muted", "sy-small"]);
        l.set_max_width_chars(52);
        texts.append(&l);
    }
    line.append(&texts);
    let b = gtk::Button::new();
    b.add_css_class("flat");
    b.add_css_class("jira-choice");
    b.set_child(Some(&line));
    b.set_sensitive(!choice.off);
    set_label(&b, &spoken_choice(&choice.text, choice.note.as_deref(), choice.on));
    let (close, run) = (close.clone(), choice.run);
    b.connect_clicked(move |_| {
        close();
        run();
    });
    b
}

pub(super) fn fill(list: &gtk::Box, parts: Vec<Part>, close: &Rc<dyn Fn()>) -> Option<gtk::Button> {
    clear(list);
    let mut current = None;
    for part in parts {
        match part {
            Part::Title(text) => {
                let l = label_with(&text, &["sy-muted", "sy-small", "sy-bold"]);
                margins(&l, 6, 10, 2, 10);
                list.append(&l);
            }
            Part::Note(text) => {
                let l = wrap_label(&text, &["sy-muted", "sy-small"]);
                l.set_max_width_chars(40);
                margins(&l, 4, 10, 4, 10);
                list.append(&l);
            }
            Part::Line => list.append(&line()),
            Part::Row(choice) => {
                let on = choice.on;
                let b = row(choice, close);
                list.append(&b);
                if on {
                    current = Some(b);
                }
            }
        }
    }
    current
}

pub(super) fn long_list(list: &gtk::Box) -> gtk::ScrolledWindow {
    let scroll = gtk::ScrolledWindow::new();
    scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
    scroll.set_propagate_natural_height(true);
    scroll.set_propagate_natural_width(true);
    scroll.set_max_content_height(380);
    scroll.set_min_content_width(220);
    scroll.set_child(Some(list));
    scroll
}

pub(super) fn closer(popover: &gtk::Popover) -> Rc<dyn Fn()> {
    let popover = popover.downgrade();
    Rc::new(move || {
        if let Some(p) = popover.upgrade() {
            p.popdown();
        }
    })
}

pub(super) fn attach(button: &gtk::MenuButton, parts: impl Fn() -> Vec<Part> + 'static) -> gtk::Popover {
    let popover = gtk::Popover::new();
    let list = vbox(2);
    popover.set_child(Some(&long_list(&list)));
    let close = closer(&popover);
    popover.connect_show(move |_| {
        if let Some(current) = fill(&list, parts(), &close) {
            glib::idle_add_local_once(move || {
                current.grab_focus();
            });
        }
    });
    button.set_popover(Some(&popover));
    popover
}

pub(super) fn chooser(tip: &str, parts: impl Fn() -> Vec<Part> + 'static) -> (gtk::MenuButton, gtk::Label) {
    let b = gtk::MenuButton::new();
    b.set_halign(gtk::Align::Start);
    b.set_tooltip_text(Some(tip));
    let line = hbox(8);
    let text = ellipsized("", &["sy-text"]);
    text.set_max_width_chars(48);
    line.append(&text);
    line.append(&icon("pan-down-symbolic", 12));
    b.set_child(Some(&line));
    attach(&b, parts);
    let (weak, tip) = (b.downgrade(), tip.to_string());
    text.connect_label_notify(move |l| {
        if let Some(b) = weak.upgrade() {
            set_label(&b, &super::spoken_list(&[&tip, &l.text()]));
        }
    });
    (b, text)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_choice_says_whether_it_is_current() {
        assert_eq!(spoken_choice("Web", Some("WEB · Scrum"), true), "Web, WEB · Scrum, current");
        assert_eq!(spoken_choice("Web", None, false), "Web");
    }
}
