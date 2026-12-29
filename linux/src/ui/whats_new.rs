use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use adw::prelude::*;
use gtk::glib;

use super::dialogs::Sheet;
use super::widgets::*;
use crate::app::{self, Phase};
use crate::updater::current_version;
use crate::whats_new::{self, Group, Item, Load, Release};
use crate::{brand, util};

thread_local! {
    static OPEN: RefCell<Option<glib::WeakRef<adw::Dialog>>> = const { RefCell::new(None) };
}

enum Source {
    Ready(Release),
    Latest,
}

pub fn command() -> String {
    format!("What’s New in {}", brand::APP_NAME)
}

pub async fn check_on_launch() {
    if crate::demo::is_on() {
        return;
    }
    let Some(release) = whats_new::check(current_version()).await else { return };
    loop {
        crate::rt::sleep(Duration::from_millis(1500)).await;
        if is_free() {
            present(Source::Ready(release));
            whats_new::store(current_version());
            return;
        }
    }
}

fn is_free() -> bool {
    let ready = app::get().state.borrow().phase == Phase::LoggedIn && app::get().splash_done.get();
    let window = app::main_window().and_downcast::<adw::ApplicationWindow>();
    ready && window.is_some_and(|w| w.is_mapped() && w.visible_dialog().is_none())
}

pub fn show() {
    present(Source::Latest);
}

pub fn preview(release: Release) {
    present(Source::Ready(release));
}

fn title(r: &Release) -> String {
    match &r.date {
        Some(date) => format!("What’s new in {} · {date}", r.version),
        None => format!("What’s new in {}", r.version),
    }
}

fn changes(count: usize) -> String {
    if count == 1 {
        "1 change".into()
    } else {
        format!("{count} changes")
    }
}

fn present(source: Source) {
    let open = OPEN.with(|o| o.borrow().as_ref().and_then(|d| d.upgrade()));
    if open.is_some_and(|d| d.is_mapped()) {
        return;
    }
    let sheet = Sheet::new(&command(), 620, -1);
    sheet.add_footer_spacer();
    let skip = button("Skip");
    skip.set_tooltip_text(Some("Skip (Esc)"));
    let go = suggested("Continue");
    for b in [&skip, &go] {
        let d = sheet.dialog.downgrade();
        b.connect_clicked(move |_| {
            if let Some(d) = d.upgrade() {
                d.close();
            }
        });
        sheet.footer.append(b);
    }
    sheet.dialog.set_default_widget(Some(&go));
    sheet.dialog.set_focus(Some(&go));
    match source {
        Source::Ready(release) => fill(&sheet.dialog, &sheet.body, &release),
        Source::Latest => load(&sheet.dialog, &sheet.body),
    }
    OPEN.with(|o| *o.borrow_mut() = Some(sheet.dialog.downgrade()));
    sheet.present();
}

fn load(dialog: &adw::Dialog, body: &gtk::Box) {
    clear(body);
    let wait = loading();
    wait.set_size_request(-1, 200);
    body.append(&wait);
    let (dialog, body) = (dialog.downgrade(), body.downgrade());
    crate::rt::spawn_local(async move {
        let Load { release, .. } = whats_new::load_latest(current_version()).await;
        let (Some(dialog), Some(body)) = (dialog.upgrade(), body.upgrade()) else { return };
        match release {
            Some(r) => fill(&dialog, &body, &r),
            None => failed(&dialog, &body),
        }
    });
}

fn failed(dialog: &adw::Dialog, body: &gtk::Box) {
    clear(body);
    body.append(&wrap_label("Couldn’t load the release notes.", &["sy-text"]));
    let row = hbox(12);
    let again = button("Try Again");
    let (d, b) = (dialog.downgrade(), body.downgrade());
    again.connect_clicked(move |_| {
        if let (Some(d), Some(b)) = (d.upgrade(), b.upgrade()) {
            load(&d, &b);
        }
    });
    row.append(&again);
    row.append(&full_changelog(current_version()));
    body.append(&row);
}

fn full_changelog(version: &str) -> gtk::Button {
    let b = link_button("Full changelog");
    let url = whats_new::link_to(version);
    b.connect_clicked(move |_| util::open_url(&url));
    b
}

fn fill(dialog: &adw::Dialog, body: &gtk::Box, release: &Release) {
    dialog.set_title(&title(release));
    clear(body);
    body.append(&wrap_label(&release.title, &["title-2", "sy-text"]));
    if !release.lede.is_empty() {
        body.append(&wrap_label(&release.lede, &["sy-muted"]));
    }
    let list = vbox(12);
    list.set_margin_end(12);
    let scroll = scrolled(&list);
    scroll.set_propagate_natural_height(true);
    scroll.set_min_content_height(120);
    scroll.set_max_content_height(320);
    if release.groups.len() > 1 {
        body.append(&tabs(&release.groups, &list, &scroll));
    }
    if let Some(first) = release.groups.first() {
        pick(first, &list, &scroll);
    }
    body.append(&scroll);
    body.append(&line());
    let foot = hbox(8);
    let count = label_with(&changes(release.count()), &["sy-muted", "sy-small"]);
    count.set_hexpand(true);
    foot.append(&count);
    foot.append(&full_changelog(&release.version));
    body.append(&foot);
}

fn tabs(groups: &[Group], list: &gtk::Box, scroll: &gtk::ScrolledWindow) -> gtk::Box {
    let row = hbox(0);
    row.add_css_class("linked");
    row.set_halign(gtk::Align::Start);
    let shown = Rc::new(Cell::new(0));
    let mut first: Option<gtk::ToggleButton> = None;
    for (i, g) in groups.iter().enumerate() {
        let t = gtk::ToggleButton::with_label(&format!("{} {}", g.title, g.items.len()));
        t.set_group(first.as_ref());
        t.set_active(i == 0);
        first.get_or_insert_with(|| t.clone());
        let (g, list, scroll, shown) = (g.clone(), list.clone(), scroll.clone(), shown.clone());
        t.connect_toggled(move |t| {
            if t.is_active() && shown.replace(i) != i {
                pick(&g, &list, &scroll);
            }
        });
        row.append(&t);
    }
    row
}

fn pick(group: &Group, list: &gtk::Box, scroll: &gtk::ScrolledWindow) {
    clear(list);
    for item in &group.items {
        list.append(&entry(item));
    }
    scroll.vadjustment().set_value(0.0);
}

fn entry(item: &Item) -> gtk::Widget {
    let Some(headline) = &item.headline else {
        return selectable(wrap_label(&item.text, &["sy-text"])).upcast();
    };
    let b = vbox(2);
    b.append(&wrap_label(headline, &["sy-bold", "sy-text"]));
    b.append(&selectable(wrap_label(&item.text, &["sy-muted"])));
    b.upcast()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn titles_and_counts() {
        let mut r = Release { version: "2.15.0".into(), date: Some("November 20, 2026".into()), title: String::new(), lede: String::new(), groups: vec![] };
        assert_eq!(title(&r), "What’s new in 2.15.0 · November 20, 2026");
        r.date = None;
        assert_eq!(title(&r), "What’s new in 2.15.0");
        assert_eq!((changes(1).as_str(), changes(4).as_str()), ("1 change", "4 changes"));
        assert_eq!(command(), "What’s New in PullYard");
    }
}
