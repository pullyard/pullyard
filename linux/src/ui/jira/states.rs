use adw::prelude::*;

use crate::ui::widgets::*;

pub(super) const COLUMN_WIDTH: i32 = 292;
const PLACEHOLDERS: [&[i32]; 4] = [&[96, 74, 110], &[84, 120], &[104, 80, 92], &[90]];

pub(super) fn failed_note(title: &str, message: &str, retry: impl Fn() + 'static) -> gtk::Widget {
    let b = vbox(12);
    b.add_css_class("sy-status");
    b.set_halign(gtk::Align::Center);
    b.set_valign(gtk::Align::Center);
    b.set_vexpand(true);
    pad(&b, 24);
    let tile = icon_tile("sy-attention-symbolic", "red", 44);
    tile.set_halign(gtk::Align::Center);
    decorative(&tile);
    b.append(&tile);
    let heading = wrap_label(title, &["sy-status-title"]);
    heading.set_accessible_role(gtk::AccessibleRole::Heading);
    let text = selectable(wrap_label(message, &["sy-status-message"]));
    for l in [&heading, &text] {
        l.set_xalign(0.5);
        l.set_justify(gtk::Justification::Center);
        l.set_max_width_chars(56);
        b.append(l);
    }
    let again = button("Try Again");
    again.add_css_class("pill");
    again.set_halign(gtk::Align::Center);
    again.connect_clicked(move |_| retry());
    b.append(&again);
    b.upcast()
}

fn bar(width: i32, height: i32) -> gtk::Box {
    let b = hbox(0);
    b.add_css_class("shimmer");
    b.set_size_request(width, height);
    b
}

fn waiting(b: &gtk::Box, name: &str) {
    b.set_accessible_role(gtk::AccessibleRole::Img);
    set_label(b, name);
    b.update_state(&[gtk::accessible::State::Busy(true)]);
}

pub(super) fn loading_columns(names: &[String]) -> gtk::Widget {
    let row = hbox(14);
    margins(&row, 4, 18, 18, 18);
    waiting(&row, "Loading board");
    let count = if names.is_empty() { PLACEHOLDERS.len() } else { names.len() };
    for i in 0..count {
        let column = vbox(8);
        column.add_css_class("jira-column");
        column.set_size_request(COLUMN_WIDTH, -1);
        let head = hbox(8);
        margins(&head, 12, 12, 4, 12);
        match names.get(i) {
            Some(name) => head.append(&ellipsized(name, &["sy-text", "sy-bold"])),
            None => head.append(&bar(110, 14)),
        }
        column.append(&head);
        for height in PLACEHOLDERS[i % PLACEHOLDERS.len()] {
            let card = bar(-1, *height);
            card.add_css_class("wide");
            margins(&card, 0, 8, 0, 8);
            column.append(&card);
        }
        row.append(&column);
    }
    let scroll = gtk::ScrolledWindow::new();
    scroll.set_policy(gtk::PolicyType::External, gtk::PolicyType::External);
    scroll.set_vexpand(true);
    scroll.set_child(Some(&row));
    scroll.upcast()
}

pub(super) fn loading_backlog() -> gtk::Widget {
    let b = vbox(10);
    margins(&b, 8, 24, 18, 24);
    b.set_vexpand(true);
    waiting(&b, "Loading backlog");
    for count in [4, 3] {
        b.append(&bar(180, 16));
        for _ in 0..count {
            let line = bar(-1, 32);
            line.add_css_class("wide");
            b.append(&line);
        }
    }
    b.upcast()
}

pub(super) struct Notice {
    pub text: String,
    pub error: bool,
    pub action: Option<(&'static str, Box<dyn Fn()>)>,
    pub close: Option<Box<dyn Fn()>>,
}

impl Notice {
    pub fn info(text: &str) -> Self {
        Notice { text: text.to_string(), error: false, action: None, close: None }
    }

    pub fn error(text: &str) -> Self {
        Notice { error: true, ..Self::info(text) }
    }

    pub fn action(mut self, label: &'static str, run: impl Fn() + 'static) -> Self {
        self.action = Some((label, Box::new(run)));
        self
    }

    pub fn close(mut self, run: impl Fn() + 'static) -> Self {
        self.close = Some(Box::new(run));
        self
    }

    pub fn build(self) -> gtk::Box {
        let row = hbox(10);
        row.add_css_class("banner-box");
        row.add_css_class(if self.error { "red" } else { "sky" });
        row.append(&if self.error { colored_icon("sy-attention-symbolic", 14, "red") } else { colored_icon("sy-bell-symbolic", 14, "muted") });
        let text = selectable(wrap_label(&self.text, &["sy-text", "sy-small"]));
        text.set_hexpand(true);
        row.append(&text);
        if let Some((label, run)) = self.action {
            let b = button(label);
            b.add_css_class("banner-button");
            b.set_valign(gtk::Align::Center);
            b.connect_clicked(move |_| run());
            row.append(&b);
        }
        if let Some(close) = self.close {
            let b = icon_button("sy-x-symbolic", "Dismiss");
            b.set_valign(gtk::Align::Center);
            b.connect_clicked(move |_| close());
            row.append(&b);
        }
        row
    }
}
