use adw::prelude::*;

use super::widgets::*;
use crate::settings;
use crate::signal::Signal;

const TIP: &str = "Comment order — applies to every pull request and issue";

thread_local! {
    static CHANGED: Signal<bool> = const { Signal::new() };
}

fn newest_first() -> bool {
    settings::read(|s| s.conversation_newest_first)
}

pub fn set_newest_first(newest: bool) {
    if newest_first() != newest {
        settings::update(|s| s.conversation_newest_first = newest);
        CHANGED.with(|c| c.emit(&newest));
    }
}

pub fn on_change(f: impl Fn(&bool) -> bool + 'static) {
    CHANGED.with(|c| c.connect(f));
}

pub fn switch() -> gtk::Box {
    let group = hbox(0);
    group.add_css_class("linked");
    group.set_halign(gtk::Align::End);
    margins(&group, 6, 16, 2, 16);
    group.set_tooltip_text(Some(TIP));
    set_label(&group, "Comment order");
    let newest = toggle("Newest", "Newest first");
    let oldest = toggle("Oldest", "Oldest first");
    oldest.set_group(Some(&newest));
    if newest_first() {
        newest.set_active(true);
    } else {
        oldest.set_active(true);
    }
    for (b, value) in [(&newest, true), (&oldest, false)] {
        b.connect_clicked(move |_| {
            gtk::glib::idle_add_local_once(move || set_newest_first(value));
        });
        group.append(b);
    }
    let (n, o) = (newest.downgrade(), oldest.downgrade());
    on_change(move |first| match (n.upgrade(), o.upgrade()) {
        (Some(n), Some(o)) => {
            if *first { n } else { o }.set_active(true);
            true
        }
        _ => false,
    });
    group
}

fn toggle(text: &str, spoken: &str) -> gtk::ToggleButton {
    let b = gtk::ToggleButton::with_label(text);
    b.add_css_class("sy-small");
    set_label(&b, spoken);
    b
}
