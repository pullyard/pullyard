use std::cell::Cell;
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gdk, glib};

use crate::app;
use crate::jira;
use crate::ui::widgets::*;

const FORMATTING: &str = "Jira formatting: *bold*, # numbered, * bullet, h3. heading";
const CLOUD_NOTE: &str = "Mentions, images and panels may be lost when you save here.";
pub(super) const CONFLICT: &str = "Someone changed this description in Jira while you were editing.";

pub(super) struct Editor {
    pub widget: gtk::Box,
    pub started: String,
    view: gtk::TextView,
    save: gtk::Button,
    cancel: gtk::Button,
    error: gtk::Label,
    saving: Cell<bool>,
}

pub(super) struct Handlers {
    pub changed: Box<dyn Fn()>,
    pub save: Rc<dyn Fn(bool)>,
    pub cancel: Box<dyn Fn()>,
}

pub(super) fn may_lose_content(host: &str) -> bool {
    host.to_lowercase().ends_with(".atlassian.net")
}

impl Editor {
    pub fn new(host: &str, started: &str, on: Handlers) -> Rc<Self> {
        let widget = vbox(8);
        let view = gtk::TextView::new();
        view.set_wrap_mode(gtk::WrapMode::WordChar);
        view.set_accepts_tab(false);
        for set in [gtk::TextView::set_top_margin, gtk::TextView::set_bottom_margin, gtk::TextView::set_left_margin, gtk::TextView::set_right_margin] {
            set(&view, 10);
        }
        view.buffer().set_text(started);
        view.buffer().place_cursor(&view.buffer().start_iter());
        set_label(&view, "Description");
        let scroll = gtk::ScrolledWindow::new();
        scroll.add_css_class("jira-editor");
        scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        scroll.set_propagate_natural_height(true);
        scroll.set_min_content_height(180);
        scroll.set_max_content_height(360);
        scroll.set_child(Some(&view));
        widget.append(&scroll);
        widget.append(&wrap_label(FORMATTING, &["sy-muted", "sy-small"]));
        if may_lose_content(host) {
            widget.append(&wrap_label(CLOUD_NOTE, &["fg-amber", "sy-small"]));
        }
        let error = selectable(wrap_label("", &["fg-red", "sy-small"]));
        error.set_visible(false);
        widget.append(&error);
        let row = hbox(8);
        let save = suggested("Save");
        save.set_tooltip_text(Some("Save · Ctrl+Enter"));
        let cancel = button("Cancel");
        row.append(&save);
        row.append(&cancel);
        widget.append(&row);
        let me = Rc::new(Editor { widget, started: started.to_string(), view, save, cancel, error, saving: Cell::new(false) });
        let Handlers { changed, save, cancel } = on;
        let weak = Rc::downgrade(&me);
        me.view.buffer().connect_changed(move |_| {
            if let Some(me) = weak.upgrade() {
                me.sync();
                changed();
            }
        });
        let submit = save.clone();
        me.save.connect_clicked(move |_| submit(false));
        me.cancel.connect_clicked(move |_| cancel());
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let weak = Rc::downgrade(&me);
        keys.connect_key_pressed(move |_, key, _, modifiers| {
            if !matches!(key, gdk::Key::Return | gdk::Key::KP_Enter) || !modifiers.contains(gdk::ModifierType::CONTROL_MASK) {
                return glib::Propagation::Proceed;
            }
            if weak.upgrade().is_some_and(|me| me.save.is_sensitive()) {
                save(false);
            }
            glib::Propagation::Stop
        });
        me.view.add_controller(keys);
        me.sync();
        me
    }

    pub fn text(&self) -> String {
        let buffer = self.view.buffer();
        buffer.text(&buffer.start_iter(), &buffer.end_iter(), false).to_string()
    }

    pub fn is_dirty(&self) -> bool {
        self.saving.get() || !jira::same_text(&self.text(), &self.started)
    }

    pub fn focus(&self) {
        self.view.grab_focus();
    }

    fn sync(&self) {
        self.save.set_sensitive(!self.saving.get() && self.is_dirty());
    }

    pub fn is_saving(&self) -> bool {
        self.saving.get()
    }

    pub fn set_saving(&self, saving: bool) {
        self.saving.set(saving);
        self.save.set_label(if saving { "Saving…" } else { "Save" });
        self.view.set_editable(!saving);
        self.cancel.set_sensitive(!saving);
        if saving {
            self.fail(None);
        }
        self.sync();
    }

    pub fn fail(&self, text: Option<&str>) {
        self.error.set_visible(text.is_some());
        self.error.set_text(text.unwrap_or_default());
        if let Some(text) = text {
            self.error.announce(text, gtk::AccessibleAnnouncementPriority::High);
        }
    }

    pub fn conflict(self: &Rc<Self>, overwrite: impl Fn() + 'static) {
        let dialog = adw::AlertDialog::new(Some(CONFLICT), None);
        dialog.add_responses(&[("cancel", "Cancel"), ("copy", "Copy My Text"), ("overwrite", "Overwrite")]);
        dialog.set_response_appearance("overwrite", adw::ResponseAppearance::Destructive);
        dialog.set_default_response(Some("cancel"));
        dialog.set_close_response("cancel");
        let weak = Rc::downgrade(self);
        dialog.connect_response(None, move |_, answer| match answer {
            "overwrite" => overwrite(),
            "copy" => {
                if let Some(me) = weak.upgrade() {
                    app::copy(&me.text(), "Copied your text");
                }
            }
            _ => {}
        });
        dialog.present(Some(&self.widget));
    }
}

pub(super) fn ask_discard(within: &impl IsA<gtk::Widget>, discard: impl Fn() + 'static) {
    let dialog = adw::AlertDialog::new(Some("Discard your changes?"), None);
    dialog.add_responses(&[("keep", "Keep Editing"), ("discard", "Discard")]);
    dialog.set_response_appearance("discard", adw::ResponseAppearance::Destructive);
    dialog.set_default_response(Some("keep"));
    dialog.set_close_response("keep");
    dialog.connect_response(Some("discard"), move |_, _| discard());
    dialog.present(Some(within));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_cloud_sites_warn_about_lost_content() {
        assert!(may_lose_content("acme.atlassian.net"));
        assert!(!may_lose_content("jira.acme.com"));
        assert!(!may_lose_content("atlassian.net.evil.com"));
    }
}
