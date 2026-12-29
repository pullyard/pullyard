use std::cell::{Cell, RefCell};
use std::rc::Rc;

use gtk::prelude::*;

use crate::claude::chat::{ChatImage, ChatSession};
use crate::claude::git_runner::Git;
use crate::claude::workspace::{Tab, WsEvent};
use crate::claude::{session_worktree, titler};
use crate::ui::widgets::*;
use crate::ui::worktree_dialogs::hook_text;
use crate::{app, host, rt, settings};

pub type Message = (String, Vec<ChatImage>);

const CREATING: &str = "Creating worktree…";
const HELP: &str = "Start this session in its own git worktree on a new claude/… branch, under .claude/worktrees";
const AUTO_HELP: &str = "Messages you send while Claude is working reach it at its next step, marked as high priority, instead of waiting for the turn to end";

#[derive(Clone, Copy, PartialEq)]
enum Folder {
    Unknown,
    Plain,
    Repository { dirty: bool },
}

pub struct ComposerWorktree {
    pub toggle: gtk::ToggleButton,
    pub status: gtk::Box,
    progress: gtk::Box,
    note: gtk::Label,
    tab: Rc<Tab>,
    chat: Rc<ChatSession>,
    resumed: bool,
    folder: Cell<Folder>,
    checking: Cell<bool>,
    again: Cell<bool>,
    choice: Cell<Option<bool>>,
    creating: Cell<bool>,
    waiting: RefCell<Option<Box<dyn FnOnce()>>>,
    changed: RefCell<Rc<dyn Fn()>>,
}

fn switch(icon: &str, text: &str, help: &str) -> gtk::ToggleButton {
    let row = hbox(4);
    row.append(&crate::icons::image(icon, 12));
    row.append(&ellipsized(text, &[]));
    let b = gtk::ToggleButton::new();
    b.add_css_class("flat");
    b.set_child(Some(&row));
    b.set_tooltip_text(Some(help));
    set_label(&b, text);
    b.update_property(&[gtk::accessible::Property::Description(help)]);
    b.set_visible(false);
    b
}

pub fn auto_send_switch() -> gtk::ToggleButton {
    let b = switch("sy-bolt-symbolic", "Auto send now", AUTO_HELP);
    b.connect_clicked(|b| {
        let on = b.is_active();
        settings::update(|s| s.agents_auto_send_now = on);
    });
    b
}

impl ComposerWorktree {
    pub fn new(tab: Rc<Tab>, chat: Rc<ChatSession>) -> Rc<Self> {
        let resumed = !tab.session_id.borrow().is_empty();
        let progress = hbox(8);
        progress.append(&spinner(14));
        progress.append(&label_with(CREATING, &["sy-muted", "sy-small"]));
        let note = wrap_label("", &["fg-amber", "sy-small"]);
        let status = vbox(4);
        status.append(&progress);
        status.append(&note);
        let me = Rc::new(ComposerWorktree {
            toggle: switch("sy-branch-symbolic", "Worktree", HELP),
            status,
            progress,
            note,
            resumed,
            tab,
            chat,
            folder: Cell::new(Folder::Unknown),
            checking: Cell::new(false),
            again: Cell::new(false),
            choice: Cell::new(None),
            creating: Cell::new(false),
            waiting: RefCell::new(None),
            changed: RefCell::new(Rc::new(|| {})),
        });
        let w = Rc::downgrade(&me);
        me.toggle.connect_clicked(move |b| {
            let on = b.is_active();
            settings::update(|s| s.agents_use_worktree = on);
            if let Some(me) = w.upgrade() {
                me.choice.set(Some(on));
                me.update();
            }
        });
        let w = Rc::downgrade(&me);
        me.tab.git.changed.connect(move |_| match w.upgrade() {
            Some(me) => {
                me.refresh();
                true
            }
            None => false,
        });
        if let Some(a) = app::try_get() {
            let w = Rc::downgrade(&me);
            a.claude.changed.connect(move |e| match w.upgrade() {
                Some(me) => {
                    if matches!(e, WsEvent::Projects) {
                        me.refresh();
                    }
                    true
                }
                None => false,
            });
        }
        me.update();
        me.refresh();
        me
    }

    pub fn on_change(&self, f: impl Fn() + 'static) {
        *self.changed.borrow_mut() = Rc::new(f);
    }

    fn notify(&self) {
        self.update();
        let changed = self.changed.borrow().clone();
        changed();
    }

    fn fresh(&self) -> bool {
        !self.resumed && !self.chat.has_conversation()
    }

    fn wanted(&self) -> bool {
        self.choice.get().unwrap_or_else(|| settings::read(|s| s.agents_use_worktree))
    }

    pub fn creating(&self) -> bool {
        self.creating.get()
    }

    pub fn available(&self) -> bool {
        matches!(self.folder.get(), Folder::Repository { .. }) && (self.fresh() || self.creating.get())
    }

    pub fn on(&self) -> bool {
        self.available() && self.wanted()
    }

    pub fn wait_for_check(&self, then: impl FnOnce() + 'static) -> bool {
        if self.folder.get() != Folder::Unknown || !self.fresh() || !self.wanted() {
            return false;
        }
        *self.waiting.borrow_mut() = Some(Box::new(then));
        true
    }

    fn refresh(self: &Rc<Self>) {
        if !self.fresh() || self.creating.get() {
            return;
        }
        if self.checking.replace(true) {
            self.again.set(true);
            return;
        }
        let (me, folder) = (self.clone(), self.tab.folder.clone());
        rt::spawn_local(async move {
            let found = rt::blocking(move || {
                let git = Git::shared();
                if session_worktree::can_create(&git, &folder) {
                    Folder::Repository { dirty: session_worktree::changed(&git, &folder).unwrap_or(false) }
                } else {
                    Folder::Plain
                }
            })
            .await;
            me.checking.set(false);
            me.folder.set(found);
            me.notify();
            let waiting = me.waiting.borrow_mut().take();
            if let Some(then) = waiting {
                then();
            }
            if me.again.take() {
                me.refresh();
            }
        });
    }

    pub fn update(&self) {
        let (creating, on) = (self.creating.get(), self.on());
        self.toggle.set_visible(self.available());
        self.toggle.set_sensitive(!creating);
        self.toggle.set_active(on);
        self.progress.set_visible(creating);
        let dirty = self.folder.get() == Folder::Repository { dirty: true };
        self.note.set_text(&format!("Uncommitted changes in {} are not in the new worktree.", crate::util::last_component(&self.tab.folder)));
        self.note.set_visible(on && dirty && !creating);
        self.status.set_visible(creating || self.note.get_visible());
    }

    pub fn start(self: &Rc<Self>, message: Message, draft: Message) {
        if self.creating.replace(true) {
            return;
        }
        self.notify();
        self.status.announce(CREATING, gtk::AccessibleAnnouncementPriority::Medium);
        let me = self.clone();
        rt::spawn_local(async move {
            let bin = rt::blocking(host::claude_binary).await;
            let titler = titler::command(bin, me.tab.config_dir.as_deref());
            let (text, folder) = (message.0.clone(), me.tab.folder.clone());
            let (title, made) = rt::blocking(move || {
                let title = titler::title(titler, &text);
                let made = session_worktree::create(&Git::shared(), &folder, &title);
                (title, made)
            })
            .await;
            me.creating.set(false);
            let ws = app::get().claude.clone();
            if !ws.tabs.borrow().iter().any(|t| t.id == me.tab.id) {
                return;
            }
            match made {
                Ok(made) => {
                    let tab = ws.move_to_folder(&me.tab, &made.work_folder, &title, message, draft);
                    if let (Some(problem), Some(chat)) = (&made.warning, &tab.chat) {
                        chat.notice(&hook_text(problem), false);
                    }
                }
                Err(e) => {
                    me.choice.set(Some(false));
                    me.chat.notice(&format!("Couldn’t create a worktree: {e}"), true);
                    me.notify();
                }
            }
        });
    }

    pub fn preview(&self, creating: bool) {
        self.folder.set(Folder::Repository { dirty: true });
        self.choice.set(Some(true));
        self.creating.set(creating);
        self.notify();
    }
}
