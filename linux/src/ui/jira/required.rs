use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gdk, glib};
use serde_json::{Map, Value};

use crate::jira::{self, Answer, FieldKind, FieldsQuestion, Guide, JiraTransition, RequiredField};
use crate::ui::dialogs::Sheet;
use crate::ui::widgets::*;

const CHOOSE: &str = "Choose…";

thread_local! {
    static FORMS: RefCell<Vec<Weak<Form>>> = const { RefCell::new(Vec::new()) };
}

pub(super) fn close_forms() {
    for form in FORMS.with(|f| f.take()).iter().filter_map(Weak::upgrade) {
        form.close();
    }
}

type Anchor = Box<dyn Fn() -> Option<(gtk::Widget, gdk::Rectangle)>>;

pub(super) struct Steps {
    anchor: Anchor,
    form: RefCell<Option<Rc<Form>>>,
}

impl Steps {
    pub fn new(anchor: impl Fn() -> Option<(gtk::Widget, gdk::Rectangle)> + 'static) -> Rc<Self> {
        Rc::new(Steps { anchor: Box::new(anchor), form: RefCell::new(None) })
    }

    pub fn alone() -> Rc<Self> {
        Self::new(|| None)
    }
}

impl Guide for Steps {
    fn choose_status(&self, key: &str, options: Vec<JiraTransition>) -> Answer<JiraTransition> {
        let Some((within, at)) = (self.anchor)() else { return Box::pin(async { None }) };
        let (send, receive) = async_channel::bounded(1);
        let popover = gtk::Popover::new();
        let list = vbox(2);
        let title = label_with(&format!("Move {key} to"), &["sy-muted", "sy-small", "sy-bold"]);
        margins(&title, 4, 8, 4, 8);
        list.append(&title);
        let choose = |text: &str, answer: Option<JiraTransition>| {
            let b = flat(text);
            if let Some(l) = b.child().and_downcast::<gtk::Label>() {
                l.set_xalign(0.0);
            }
            let (send, popover) = (send.clone(), popover.downgrade());
            b.connect_clicked(move |_| {
                let _ = send.try_send(answer.clone());
                if let Some(p) = popover.upgrade() {
                    p.popdown();
                }
            });
            list.append(&b);
        };
        for option in options {
            choose(&option.to.clone(), Some(option));
        }
        choose("Cancel", None);
        popover.set_child(Some(&list));
        popover.set_parent(&within);
        popover.set_pointing_to(Some(&at));
        popover.connect_closed(move |p| {
            let _ = send.try_send(None);
            let p = p.clone();
            glib::idle_add_local_once(move || p.unparent());
        });
        popover.popup();
        Box::pin(async move { receive.recv().await.ok().flatten() })
    }

    fn fill_fields(&self, question: FieldsQuestion) -> Answer<Map<String, Value>> {
        let form = self.form.borrow_mut().get_or_insert_with(|| Form::open(&question)).clone();
        form.ask(question.error)
    }

    fn fields_done(&self) {
        if let Some(form) = self.form.borrow_mut().take() {
            form.close();
        }
    }
}

enum Input {
    Choice(gtk::DropDown, Vec<String>),
    Text(gtk::Entry),
}

impl Input {
    fn new(field: &RequiredField) -> Self {
        if let FieldKind::Choice(options) = &field.kind {
            let names: Vec<&str> = std::iter::once(CHOOSE).chain(options.iter().map(|o| o.name.as_str())).collect();
            let list = gtk::DropDown::from_strings(&names);
            list.set_enable_search(options.len() > 12);
            return Input::Choice(list, options.iter().map(|o| o.id.clone()).collect());
        }
        let entry = gtk::Entry::new();
        entry.set_activates_default(true);
        match field.kind {
            FieldKind::Number => entry.set_input_purpose(gtk::InputPurpose::Number),
            FieldKind::Date => entry.set_placeholder_text(Some("YYYY-MM-DD")),
            _ => {}
        }
        Input::Text(entry)
    }

    fn widget(&self) -> gtk::Widget {
        match self {
            Input::Choice(list, _) => list.clone().upcast(),
            Input::Text(entry) => entry.clone().upcast(),
        }
    }

    fn raw(&self) -> String {
        match self {
            Input::Choice(list, ids) => (list.selected() as usize).checked_sub(1).and_then(|i| ids.get(i)).cloned().unwrap_or_default(),
            Input::Text(entry) => entry.text().to_string(),
        }
    }
}

struct Form {
    dialog: adw::Dialog,
    body: gtk::Box,
    go: gtk::Button,
    busy: gtk::Stack,
    error: gtk::Label,
    fields: Vec<RequiredField>,
    inputs: Vec<(String, Input)>,
    waiting: RefCell<Option<async_channel::Sender<Option<Map<String, Value>>>>>,
    closed: Cell<bool>,
}

impl Form {
    fn open(question: &FieldsQuestion) -> Rc<Self> {
        let to = &question.transition.to;
        let sheet = Sheet::new(&format!("Move {} to {to}", question.key), 440, -1);
        let fields = question.transition.fields.clone();
        let inputs: Vec<(String, Input)> = fields.iter().map(|f| (f.id.clone(), Input::new(f))).collect();
        for (field, (_, input)) in fields.iter().zip(&inputs) {
            let row = vbox(4);
            row.append(&label_with(&field.name, &["sy-muted", "sy-small", "sy-bold"]));
            let control = input.widget();
            set_label(&control, &field.name);
            row.append(&control);
            sheet.body.append(&row);
        }
        let error = selectable(wrap_label("", &["fg-red", "sy-small"]));
        error.set_visible(false);
        sheet.body.append(&error);
        sheet.add_footer_spacer();
        sheet.cancel_button();
        let (go, busy) = super::busy_button("Move");
        sheet.footer.append(&go);
        sheet.dialog.set_default_widget(Some(&go));
        let me = Rc::new(Form { dialog: sheet.dialog.clone(), body: sheet.body.clone(), go, busy, error, fields, inputs, waiting: RefCell::new(None), closed: Cell::new(false) });
        for (_, input) in &me.inputs {
            let weak = Rc::downgrade(&me);
            let sync = move || {
                if let Some(me) = weak.upgrade() {
                    me.sync();
                }
            };
            match input {
                Input::Choice(list, _) => {
                    list.connect_selected_notify(move |_| sync());
                }
                Input::Text(entry) => {
                    entry.connect_changed(move |_| sync());
                }
            }
        }
        let weak = Rc::downgrade(&me);
        me.go.connect_clicked(move |_| {
            if let Some(me) = weak.upgrade() {
                me.submit();
            }
        });
        let weak = Rc::downgrade(&me);
        me.dialog.connect_closed(move |_| {
            let Some(me) = weak.upgrade() else { return };
            me.closed.set(true);
            me.answer(None);
        });
        FORMS.with(|f| {
            let mut forms = f.borrow_mut();
            forms.retain(|w| w.strong_count() > 0);
            forms.push(Rc::downgrade(&me));
        });
        sheet.present();
        if let Some((_, first)) = me.inputs.first() {
            first.widget().grab_focus();
        }
        me
    }

    fn values(&self) -> Result<Map<String, Value>, String> {
        let raw: HashMap<String, String> = self.inputs.iter().map(|(id, input)| (id.clone(), input.raw())).collect();
        jira::field_values(&self.fields, &raw)
    }

    fn sync(&self) {
        self.go.set_sensitive(self.waiting.borrow().is_some() && self.values().is_ok());
    }

    fn set_busy(&self, busy: bool) {
        self.busy.set_visible_child_name(if busy { "busy" } else { "label" });
        self.body.set_sensitive(!busy);
        self.dialog.set_can_close(!busy);
        self.sync();
    }

    fn submit(&self) {
        let Ok(values) = self.values() else { return };
        if self.waiting.borrow().is_none() {
            return;
        }
        self.error.set_visible(false);
        self.answer(Some(values));
        self.set_busy(true);
    }

    fn answer(&self, values: Option<Map<String, Value>>) {
        if let Some(send) = self.waiting.borrow_mut().take() {
            let _ = send.try_send(values);
        }
    }

    fn ask(&self, error: Option<String>) -> Answer<Map<String, Value>> {
        if self.closed.get() {
            return Box::pin(async { None });
        }
        let (send, receive) = async_channel::bounded(1);
        *self.waiting.borrow_mut() = Some(send);
        self.set_busy(false);
        self.error.set_visible(error.is_some());
        if let Some(text) = error {
            self.error.set_text(&text);
            self.error.announce(&text, gtk::AccessibleAnnouncementPriority::High);
        }
        Box::pin(async move { receive.recv().await.ok().flatten() })
    }

    fn close(&self) {
        if !self.closed.get() {
            self.dialog.force_close();
        }
    }
}
