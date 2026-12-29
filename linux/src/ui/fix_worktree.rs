use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;

use super::widgets::*;
use crate::claude::git_runner::Git;
use crate::claude::{session_worktree, worktree, worktree_paths};
use crate::fix_destination::{others, Choice, Place, Setting};
use crate::settings;

pub struct WorktreeRow {
    pub root: gtk::Box,
    number: i64,
    folder: RefCell<Option<String>>,
    isolated: RefCell<Option<(String, bool)>>,
    others: RefCell<Vec<Place>>,
    choice: RefCell<Choice>,
    warnings: RefCell<Vec<&'static str>>,
    error: RefCell<Option<String>>,
    busy: Cell<bool>,
    asked: Cell<u64>,
    change: RefCell<Option<gtk::MenuButton>>,
}

struct Found {
    isolated: (String, bool),
    others: Vec<Place>,
}

fn look(folder: &str, number: i64) -> Found {
    let git = Git::shared();
    let isolated = worktree::target(&git, folder, number);
    let list = worktree_paths::load_list(&git, folder).unwrap_or_default();
    let mut found = others(list, &[folder, &isolated.0]);
    found.retain(|p| std::path::Path::new(&p.path).is_dir());
    Found { isolated, others: found }
}

fn warnings(path: &str) -> Vec<&'static str> {
    let mut out = vec![];
    match session_worktree::changed(&Git::shared(), path) {
        Ok(true) => out.push("This worktree has uncommitted changes."),
        Ok(false) => {}
        Err(_) => out.push("Couldn’t check this worktree for uncommitted changes."),
    }
    match (super::worktree_dialogs::current_use().session_open)(path) {
        Ok(true) => out.push("Another session works in this worktree."),
        Ok(false) => {}
        Err(_) => out.push("Couldn’t check whether another session works in this worktree."),
    }
    out
}

impl WorktreeRow {
    pub fn new(number: i64) -> Rc<Self> {
        let isolated = settings::read(|s| s.agent_fix_isolated_worktree);
        Rc::new(WorktreeRow {
            root: vbox(4),
            number,
            folder: RefCell::new(None),
            isolated: RefCell::new(None),
            others: RefCell::new(vec![]),
            choice: RefCell::new(if isolated { Choice::Isolated } else { Choice::Main }),
            warnings: RefCell::new(vec![]),
            error: RefCell::new(None),
            busy: Cell::new(false),
            asked: Cell::new(0),
            change: RefCell::new(None),
        })
    }

    pub fn choice(&self) -> Choice {
        self.choice.borrow().clone()
    }

    pub fn set_folder(self: &Rc<Self>, folder: Option<String>) {
        if *self.folder.borrow() != folder {
            *self.isolated.borrow_mut() = None;
            self.others.borrow_mut().clear();
            *self.folder.borrow_mut() = folder;
        }
        self.refresh();
    }

    pub fn set_busy(self: &Rc<Self>, busy: bool, error: Option<String>) {
        self.busy.set(busy);
        *self.error.borrow_mut() = error;
        self.render();
    }

    fn next(&self) -> u64 {
        self.asked.set(self.asked.get() + 1);
        self.asked.get()
    }

    pub fn refresh(self: &Rc<Self>) {
        self.render();
        let ask = self.next();
        let Some(folder) = self.folder.borrow().clone() else { return };
        let (weak, number) = (Rc::downgrade(self), self.number);
        crate::rt::spawn_local(async move {
            let found = crate::rt::blocking(move || look(&folder, number)).await;
            let Some(me) = weak.upgrade().filter(|me| me.asked.get() == ask) else { return };
            me.show(found);
        });
    }

    fn show(self: &Rc<Self>, found: Found) {
        let gone = matches!(&*self.choice.borrow(), Choice::Existing(p) if !found.others.contains(p));
        *self.isolated.borrow_mut() = Some(found.isolated);
        *self.others.borrow_mut() = found.others;
        if gone {
            let isolated = settings::read(|s| s.agent_fix_isolated_worktree);
            self.choose(if isolated { Choice::Isolated } else { Choice::Main });
        } else {
            self.render();
        }
    }

    fn choose(self: &Rc<Self>, choice: Choice) {
        *self.choice.borrow_mut() = choice.clone();
        self.warnings.borrow_mut().clear();
        *self.error.borrow_mut() = None;
        self.render();
        let Choice::Existing(place) = choice else { return };
        let weak = Rc::downgrade(self);
        crate::rt::spawn_local(async move {
            let path = place.path.clone();
            let found = crate::rt::blocking(move || warnings(&path)).await;
            let Some(me) = weak.upgrade() else { return };
            if me.choice() == Choice::Existing(place) {
                *me.warnings.borrow_mut() = found;
                me.render();
            }
        });
    }

    fn pick(self: &Rc<Self>, choice: Choice) {
        if !matches!(choice, Choice::Existing(_)) {
            settings::update(|s| s.agent_fix_isolated_worktree = choice == Choice::Isolated);
        }
        self.choose(choice);
    }

    fn render(self: &Rc<Self>) {
        clear(&self.root);
        self.change.borrow_mut().take();
        let folder = self.folder.borrow().clone();
        let isolated = self.isolated.borrow().clone();
        self.root.set_visible(folder.is_some());
        let (Some(folder), Some((path, exists))) = (folder, isolated) else { return };
        let branch = worktree::branch(self.number);
        let at = Setting { number: self.number, folder: &folder, isolated: &path, isolated_exists: exists, branch: &branch };
        let choice = self.choice();
        let top = hbox(8);
        top.append(&label_with("Worktree", &["sy-muted", "sy-small", "sy-bold"]));
        top.append(&ellipsized(&choice.title(&at), &["sy-text"]));
        let change = gtk::MenuButton::new();
        change.set_label("Change");
        change.set_sensitive(!self.busy.get());
        change.set_popover(Some(&self.menu(&at)));
        top.append(&change);
        *self.change.borrow_mut() = Some(change);
        top.append(&spacer());
        if choice == Choice::Isolated && exists {
            let remove = button("Remove worktree");
            remove.set_sensitive(!self.busy.get());
            remove.set_tooltip_text(Some("Check the worktree for unsaved work, then ask before deleting it"));
            let (weak, path) = (Rc::downgrade(self), path.clone());
            remove.connect_clicked(move |_| {
                let weak = weak.clone();
                super::worktree_dialogs::remove(&path, move || {
                    if let Some(me) = weak.upgrade() {
                        me.refresh();
                    }
                });
            });
            top.append(&remove);
        }
        self.root.append(&top);
        self.root.append(&wrap_label(&choice.explanation(&at), &["sy-muted", "sy-small"]));
        for text in self.warnings.borrow().iter() {
            self.root.append(&wrap_label(text, &["fg-amber", "sy-small"]));
        }
        if self.busy.get() {
            let line = hbox(6);
            line.append(&spinner(12));
            line.append(&label_with("Preparing the worktree…", &["sy-muted", "sy-small"]));
            self.root.append(&line);
        }
        if let Some(e) = self.error.borrow().as_deref() {
            self.root.append(&wrap_label(e, &["fg-red", "sy-small"]));
        }
    }

    fn menu(self: &Rc<Self>, at: &Setting) -> gtk::Popover {
        let popover = gtk::Popover::new();
        let list = vbox(2);
        for choice in [Choice::Isolated, Choice::Main] {
            list.append(&self.option(&popover, choice, at));
        }
        let others = self.others.borrow();
        if !others.is_empty() {
            let title = label_with("Existing worktrees", &["sy-muted", "sy-small", "sy-bold"]);
            margins(&title, 6, 10, 2, 10);
            list.append(&title);
        }
        for place in others.iter() {
            list.append(&self.option(&popover, Choice::Existing(place.clone()), at));
        }
        let scroll = gtk::ScrolledWindow::new();
        scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        scroll.set_propagate_natural_height(true);
        scroll.set_propagate_natural_width(true);
        scroll.set_max_content_height(320);
        scroll.set_child(Some(&list));
        popover.set_child(Some(&scroll));
        popover
    }

    fn option(self: &Rc<Self>, popover: &gtk::Popover, choice: Choice, at: &Setting) -> gtk::Button {
        let line = hbox(8);
        let on = choice == self.choice();
        let check = decor(icon("sy-check-symbolic", 12));
        check.set_opacity(if on { 1.0 } else { 0.0 });
        line.append(&check);
        let (title, detail) = (choice.title(at), choice.detail(at));
        let texts = vbox(1);
        texts.append(&ellipsized(&title, &["sy-text"]));
        let second = label_with(&detail, &["sy-muted", "sy-small"]);
        second.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
        second.set_max_width_chars(60);
        texts.append(&second);
        line.append(&texts);
        let b = gtk::Button::new();
        b.add_css_class("flat");
        b.set_child(Some(&line));
        set_label(&b, &format!("{title}, {detail}{}", if on { ", current" } else { "" }));
        let (weak, popover) = (Rc::downgrade(self), popover.downgrade());
        b.connect_clicked(move |_| {
            if let Some(p) = popover.upgrade() {
                p.popdown();
            }
            let (weak, choice) = (weak.clone(), choice.clone());
            gtk::glib::idle_add_local_once(move || {
                if let Some(me) = weak.upgrade() {
                    me.pick(choice);
                }
            });
        });
        b
    }

    pub fn preview(self: &Rc<Self>, folder: &str, places: Vec<Place>) {
        self.next();
        *self.folder.borrow_mut() = Some(folder.to_string());
        self.show(Found { isolated: (worktree::new_path(folder, self.number), false), others: places });
        let change = self.change.borrow().clone();
        if let Some(b) = change {
            gtk::glib::timeout_add_local_once(std::time::Duration::from_millis(600), move || b.popup());
        }
    }
}
