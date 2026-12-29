use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use adw::prelude::*;
use gtk::{gdk, gio, glib};

use crate::ui::menu::Menu;
use crate::ui::widgets::*;

const EDGE: f64 = 48.0;

pub(super) struct Rows<T> {
    pub view: gtk::ListView,
    store: gio::ListStore,
    rows: RefCell<Vec<T>>,
    bound: Rc<RefCell<Vec<gtk::ListItem>>>,
}

pub(super) struct Shown {
    pub position: u32,
    pub widget: gtk::Box,
}

pub(super) fn difference<T: PartialEq>(old: &[T], new: &[T]) -> Option<(usize, usize, usize)> {
    let start = old.iter().zip(new).take_while(|(a, b)| a == b).count();
    if start == old.len() && start == new.len() {
        return None;
    }
    let end = old[start..].iter().rev().zip(new[start..].iter().rev()).take_while(|(a, b)| a == b).count();
    Some((start, old.len() - start - end, new.len() - start - end))
}

pub(super) fn edge_pull(at: f64, length: f64) -> f64 {
    if length < 2.0 * EDGE {
        0.0
    } else if at < EDGE {
        -(EDGE - at.max(0.0)) / 3.0
    } else if at > length - EDGE {
        (at.min(length) - (length - EDGE)) / 3.0
    } else {
        0.0
    }
}

pub(super) fn row_data<T: Clone + 'static>(item: &gtk::ListItem) -> Option<T> {
    let object = item.item().and_downcast::<glib::BoxedAnyObject>()?;
    let data = object.try_borrow::<T>().ok()?.clone();
    Some(data)
}

impl<T: Clone + PartialEq + 'static> Rows<T> {
    pub fn new(setup: impl Fn(&gtk::Box, &gtk::ListItem) + 'static, bind: impl Fn(&gtk::Box, &gtk::ListItem, &T) + 'static) -> Self {
        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let factory = gtk::SignalListItemFactory::new();
        factory.connect_setup(move |_, object| {
            let Some(item) = object.downcast_ref::<gtk::ListItem>() else { return };
            let holder = vbox(0);
            setup(&holder, item);
            item.set_child(Some(&holder));
        });
        let bound: Rc<RefCell<Vec<gtk::ListItem>>> = Rc::default();
        let shown = bound.clone();
        factory.connect_bind(move |_, object| {
            let Some(item) = object.downcast_ref::<gtk::ListItem>() else { return };
            let (Some(holder), Some(data)) = (item.child().and_downcast::<gtk::Box>(), row_data::<T>(item)) else { return };
            clear(&holder);
            bind(&holder, item, &data);
            shown.borrow_mut().push(item.clone());
        });
        let shown = bound.clone();
        factory.connect_unbind(move |_, object| {
            let Some(item) = object.downcast_ref::<gtk::ListItem>() else { return };
            shown.borrow_mut().retain(|i| i != item);
            if let Some(holder) = item.child().and_downcast::<gtk::Box>() {
                clear(&holder);
            }
        });
        let view = gtk::ListView::new(Some(gtk::NoSelection::new(Some(store.clone()))), Some(factory));
        view.set_single_click_activate(true);
        Rows { view, store, rows: RefCell::new(vec![]), bound }
    }

    pub fn set(&self, new: Vec<T>) {
        let Some((start, removed, added)) = difference(&self.rows.borrow(), &new) else { return };
        let objects: Vec<glib::BoxedAnyObject> = new[start..start + added].iter().map(|row| glib::BoxedAnyObject::new(row.clone())).collect();
        *self.rows.borrow_mut() = new;
        self.store.splice(start as u32, removed as u32, &objects);
    }

    pub fn len(&self) -> usize {
        self.rows.borrow().len()
    }

    pub fn get(&self, position: u32) -> Option<T> {
        self.rows.borrow().get(position as usize).cloned()
    }

    pub fn all(&self) -> Vec<T> {
        self.rows.borrow().clone()
    }

    pub fn position(&self, test: impl Fn(&T) -> bool) -> Option<u32> {
        self.rows.borrow().iter().position(test).map(|i| i as u32)
    }

    pub fn shown(&self) -> Vec<Shown> {
        let mut shown: Vec<Shown> = self.bound.borrow().iter().filter_map(|i| Some(Shown { position: i.position(), widget: i.child().and_downcast::<gtk::Box>()? })).filter(|s| s.position != gtk::INVALID_LIST_POSITION).collect();
        shown.sort_by_key(|s| s.position);
        shown
    }

    pub fn widget_at(&self, position: u32) -> Option<gtk::Box> {
        self.shown().into_iter().find(|s| s.position == position).map(|s| s.widget)
    }

    pub fn focused(&self) -> Option<u32> {
        let focus = self.view.root()?.focus().filter(|f| f.is_ancestor(&self.view))?;
        self.shown().into_iter().find(|s| s.widget.parent().is_some_and(|row| row == focus || focus.is_ancestor(&row))).map(|s| s.position)
    }

    pub fn focus(&self, position: u32) {
        if (position as usize) < self.len() {
            self.view.scroll_to(position, gtk::ListScrollFlags::FOCUS, None);
            self.view.grab_focus();
        }
    }

    pub fn under(&self, x: f64, y: f64) -> Option<u32> {
        let picked = self.view.pick(x, y, gtk::PickFlags::DEFAULT)?;
        self.shown().into_iter().find(|s| s.widget.parent().is_some_and(|row| row == picked || picked.is_ancestor(&row))).map(|s| s.position)
    }
}

pub(super) fn pull_at_edges(widget: &gtk::ScrolledWindow, pull: impl Fn(f64, f64) + 'static) {
    let at = Rc::new(Cell::new(None::<(f64, f64)>));
    let (running, pull) = (Rc::new(Cell::new(false)), Rc::new(pull));
    let start = {
        let at = at.clone();
        move |x: f64, y: f64| {
            at.set(Some((x, y)));
            if running.replace(true) {
                return;
            }
            let (at, running, pull) = (at.clone(), running.clone(), pull.clone());
            glib::timeout_add_local(Duration::from_millis(16), move || {
                let Some((x, y)) = at.get().filter(|_| super::card::dragged().is_some()) else {
                    running.set(false);
                    return glib::ControlFlow::Break;
                };
                pull(x, y);
                glib::ControlFlow::Continue
            });
        }
    };
    let motion = gtk::DropControllerMotion::new();
    let enter = start.clone();
    motion.connect_enter(move |_, x, y| enter(x, y));
    motion.connect_motion(move |_, x, y| start(x, y));
    motion.connect_leave(move |_| at.set(None));
    widget.add_controller(motion);
}

pub(super) fn slide(adjustment: &gtk::Adjustment, by: f64) {
    if by != 0.0 {
        adjustment.set_value((adjustment.value() + by).clamp(adjustment.lower(), (adjustment.upper() - adjustment.page_size()).max(adjustment.lower())));
    }
}

pub(super) fn popup(menu: &Menu, within: &gtk::Widget, at: gdk::Rectangle) {
    let popover = gtk::PopoverMenu::from_model(Some(&menu.model));
    popover.set_parent(within);
    menu.attach(within);
    popover.set_has_arrow(false);
    popover.set_halign(gtk::Align::Start);
    popover.set_pointing_to(Some(&at));
    popover.connect_closed(|p| {
        let p = p.clone();
        glib::idle_add_local_once(move || p.unparent());
    });
    popover.popup();
}

pub(super) fn area_of(widget: &gtk::Box, within: &gtk::Widget) -> gdk::Rectangle {
    match widget.compute_bounds(within) {
        Some(b) => gdk::Rectangle::new(b.x() as i32 + 24, (b.y() + b.height().min(40.0)) as i32, 1, 1),
        None => gdk::Rectangle::new(within.width() / 2, within.height() / 3, 1, 1),
    }
}

pub(super) fn wants_menu(key: gdk::Key, modifiers: gdk::ModifierType) -> bool {
    key == gdk::Key::Menu || (key == gdk::Key::F10 && modifiers.contains(gdk::ModifierType::SHIFT_MASK))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_changed_rows_are_replaced() {
        assert_eq!(difference(&[1, 2, 3], &[1, 2, 3]), None);
        assert_eq!(difference(&[1, 2, 3], &[1, 3]), Some((1, 1, 0)));
        assert_eq!(difference(&[1, 3], &[1, 2, 3]), Some((1, 0, 1)));
        assert_eq!(difference(&[1, 2, 3, 4], &[1, 9, 3, 4]), Some((1, 1, 1)));
        assert_eq!(difference(&[1, 1, 1], &[1, 1]), Some((2, 1, 0)));
        assert_eq!(difference::<i32>(&[], &[]), None);
        assert_eq!(difference(&[], &[1, 2]), Some((0, 0, 2)));
    }

    #[test]
    fn edges_pull_harder_the_closer_the_pointer() {
        assert_eq!(edge_pull(200.0, 400.0), 0.0);
        assert_eq!(edge_pull(0.0, 400.0), -16.0);
        assert_eq!(edge_pull(400.0, 400.0), 16.0);
        assert_eq!(edge_pull(-30.0, 400.0), -16.0);
        assert!(edge_pull(30.0, 400.0) > edge_pull(10.0, 400.0));
        assert_eq!(edge_pull(10.0, 60.0), 0.0);
    }
}
