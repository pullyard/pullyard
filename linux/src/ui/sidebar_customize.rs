use std::rc::Rc;

use adw::prelude::*;

use super::dialogs::Sheet;
use super::sidebar::{self, Group, Target};
use super::widgets::*;
use crate::sidebar_layout::TOP;

struct Customize {
    sheet: Sheet,
    content: gtk::Box,
    show_all: gtk::Button,
    reset: gtk::Button,
}

fn toggle(name: &str, on: bool) -> gtk::Switch {
    let s = gtk::Switch::new();
    s.set_active(on);
    s.set_valign(gtk::Align::Center);
    set_label(&s, &format!("Show {name}"));
    s
}

fn dim(list: &gtk::ListBox, off: bool) {
    if off {
        list.add_css_class("sy-customize-off");
    } else {
        list.remove_css_class("sy-customize-off");
    }
}

impl Customize {
    fn sync_buttons(&self) {
        let (hidden, customised) = sidebar::layout(|l| (l.has_hidden(), l.is_customised()));
        self.show_all.set_sensitive(hidden);
        self.reset.set_sensitive(customised);
    }

    fn refresh_later(self: &Rc<Self>) {
        let me = self.clone();
        gtk::glib::idle_add_local_once(move || me.refresh(None));
    }

    fn step_button(self: &Rc<Self>, groups: &[Group], group: &Group, delta: isize) -> gtk::Button {
        let (icon_name, way) = if delta < 0 { ("go-up-symbolic", "up") } else { ("go-down-symbolic", "down") };
        let b = icon_button(icon_name, &format!("Move {} {way}", group.title));
        let target = Target::Section(group.key);
        b.set_sensitive(sidebar::can_step(groups, &target, delta));
        let key = group.key;
        let weak = Rc::downgrade(self);
        b.connect_clicked(move |_| {
            sidebar::step(&sidebar::arranged_groups(), &target, delta);
            if let Some(me) = weak.upgrade() {
                gtk::glib::idle_add_local_once(move || me.refresh(Some((key, delta))));
            }
        });
        b
    }

    fn row(self: &Rc<Self>, group: &Group, id: String, title: &str, icon_name: &str) -> gtk::ListBoxRow {
        let b = hbox(10);
        b.add_css_class("sy-customize-row");
        let glyph = icon(icon_name, 15);
        glyph.add_css_class("sy-sidebar-glyph");
        b.append(&glyph);
        let l = ellipsized(title, &["sy-text"]);
        l.set_hexpand(true);
        b.append(&l);
        let shown = toggle(title, !sidebar::layout(|l| l.is_hidden(&id)));
        b.append(&shown);
        let row = gtk::ListBoxRow::new();
        row.set_child(Some(&b));
        row.set_activatable(false);
        set_label(&row, title);
        let weak = Rc::downgrade(self);
        sidebar::install_drag(&row, Target::Row { group: group.key, id: id.clone() }, sidebar::arranged_groups, move || {
            if let Some(me) = weak.upgrade() {
                me.refresh_later();
            }
        });
        let weak = Rc::downgrade(self);
        shown.connect_active_notify(move |s| {
            let hide = !s.is_active();
            sidebar::edit(|l| l.set_hidden(&id, hide));
            if let Some(me) = weak.upgrade() {
                me.sync_buttons();
            }
        });
        row
    }

    fn refresh(self: &Rc<Self>, focus: Option<(&'static str, isize)>) {
        clear(&self.content);
        let groups = sidebar::arranged_groups();
        for group in &groups {
            let list = gtk::ListBox::new();
            list.add_css_class("boxed-list");
            list.set_selection_mode(gtk::SelectionMode::None);
            let head = hbox(4);
            let movable = group.key != TOP;
            let title = label_with(if movable { &group.title } else { "General" }, &["heading"]);
            title.set_hexpand(true);
            head.append(&title);
            if movable {
                let up = self.step_button(&groups, group, -1);
                let down = self.step_button(&groups, group, 1);
                head.append(&up);
                head.append(&down);
                if let Some((_, delta)) = focus.filter(|(key, _)| *key == group.key) {
                    let (first, second) = if delta < 0 { (up, down) } else { (down, up) };
                    let wanted = if first.is_sensitive() { first } else { second };
                    gtk::glib::idle_add_local_once(move || {
                        wanted.grab_focus();
                    });
                }
                let off = sidebar::layout(|l| l.is_group_hidden(group.key));
                dim(&list, off);
                let shown = toggle(&format!("{} section", group.title), !off);
                shown.set_margin_start(6);
                shown.set_margin_end(12);
                head.append(&shown);
                let key = group.key;
                let (weak, rows) = (Rc::downgrade(self), list.downgrade());
                shown.connect_active_notify(move |s| {
                    let hide = !s.is_active();
                    sidebar::edit(|l| l.set_group_hidden(key, hide));
                    if let Some(rows) = rows.upgrade() {
                        dim(&rows, hide);
                    }
                    if let Some(me) = weak.upgrade() {
                        me.sync_buttons();
                    }
                });
                let weak = Rc::downgrade(self);
                sidebar::install_drag(&head, Target::Section(key), sidebar::arranged_groups, move || {
                    if let Some(me) = weak.upgrade() {
                        me.refresh_later();
                    }
                });
            }
            for item in &group.items {
                let id = item.section.key();
                let title = sidebar::layout(|l| l.title(&id, &item.title));
                list.append(&self.row(group, id, &title, item.icon));
            }
            let block = vbox(6);
            block.append(&head);
            block.append(&list);
            self.content.append(&block);
        }
        self.sync_buttons();
    }
}

pub fn show() {
    let sheet = Sheet::new("Customize Sidebar", 440, 620);
    sheet.body.append(&wrap_label("Show, hide and reorder rows and sections. Drag rows to reorder them.", &["sy-muted"]));
    let content = vbox(16);
    sheet.body.append(&content);
    let show_all = button("Show All");
    let reset = button("Reset Sidebar");
    sheet.footer.append(&show_all);
    sheet.footer.append(&reset);
    sheet.add_footer_spacer();
    let done = suggested("Done");
    sheet.footer.append(&done);
    sheet.dialog.set_default_widget(Some(&done));
    let d = sheet.dialog.downgrade();
    done.connect_clicked(move |_| {
        if let Some(d) = d.upgrade() {
            d.close();
        }
    });
    let me = Rc::new(Customize { sheet, content, show_all, reset });
    let weak = Rc::downgrade(&me);
    me.show_all.connect_clicked(move |_| {
        sidebar::edit(|l| l.show_all());
        if let Some(me) = weak.upgrade() {
            me.refresh(None);
        }
    });
    let weak = Rc::downgrade(&me);
    me.reset.connect_clicked(move |_| {
        sidebar::edit(|l| l.reset());
        if let Some(me) = weak.upgrade() {
            me.refresh(None);
        }
    });
    me.refresh(None);
    me.sheet.present();
    let keep = std::cell::RefCell::new(Some(me.clone()));
    me.sheet.dialog.connect_closed(move |_| {
        keep.borrow_mut().take();
    });
}
