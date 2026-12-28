use adw::prelude::*;
use gtk::glib;
use gtk::subclass::prelude::*;

const HORIZONTAL: gtk::Orientation = gtk::Orientation::Horizontal;
const VERTICAL: gtk::Orientation = gtk::Orientation::Vertical;

mod imp {
    use std::cell::{Cell, RefCell};
    use std::rc::Rc;

    use super::*;

    #[derive(Default)]
    pub struct PreferredWidth {
        pub width: Cell<i32>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for PreferredWidth {
        const NAME: &'static str = "PullYardPreferredWidth";
        type Type = super::PreferredWidth;
        type ParentType = gtk::LayoutManager;
    }

    impl ObjectImpl for PreferredWidth {}

    impl LayoutManagerImpl for PreferredWidth {
        fn request_mode(&self, _: &gtk::Widget) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::HeightForWidth
        }

        fn measure(&self, widget: &gtk::Widget, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let Some(child) = widget.first_child() else { return (0, 0, -1, -1) };
            let min = child.measure(HORIZONTAL, -1).0;
            if orientation == HORIZONTAL {
                return (min, min.max(self.width.get()), -1, -1);
            }
            let width = if for_size < 0 { self.width.get() } else { for_size };
            let (min, natural, _, _) = child.measure(VERTICAL, width.max(min));
            (min, natural, -1, -1)
        }

        fn allocate(&self, widget: &gtk::Widget, width: i32, height: i32, baseline: i32) {
            if let Some(child) = widget.first_child() {
                child.allocate(width, height, baseline, None);
            }
        }
    }

    #[derive(Default)]
    pub struct Watched {
        pub after: RefCell<Option<Rc<dyn Fn()>>>,
        pending: Cell<bool>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for Watched {
        const NAME: &'static str = "PullYardWatched";
        type Type = super::Watched;
        type ParentType = gtk::LayoutManager;
    }

    impl ObjectImpl for Watched {}

    impl LayoutManagerImpl for Watched {
        fn request_mode(&self, widget: &gtk::Widget) -> gtk::SizeRequestMode {
            widget.first_child().map_or(gtk::SizeRequestMode::ConstantSize, |c| c.request_mode())
        }

        fn measure(&self, widget: &gtk::Widget, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            widget.first_child().map_or((0, 0, -1, -1), |c| c.measure(orientation, for_size))
        }

        fn allocate(&self, widget: &gtk::Widget, width: i32, height: i32, baseline: i32) {
            if let Some(child) = widget.first_child() {
                child.allocate(width, height, baseline, None);
            }
            if self.pending.replace(true) {
                return;
            }
            let weak = self.obj().downgrade();
            glib::idle_add_local_once(move || {
                let Some(layout) = weak.upgrade() else { return };
                layout.imp().pending.set(false);
                let after = layout.imp().after.borrow().clone();
                if let Some(after) = after {
                    after();
                }
            });
        }
    }

    #[derive(Default)]
    pub struct Wrap {
        pub gap: Cell<i32>,
        pub line_gap: Cell<i32>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for Wrap {
        const NAME: &'static str = "PullYardWrap";
        type Type = super::Wrap;
        type ParentType = gtk::LayoutManager;
    }

    impl ObjectImpl for Wrap {}

    impl LayoutManagerImpl for Wrap {
        fn request_mode(&self, _: &gtk::Widget) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::HeightForWidth
        }

        fn measure(&self, widget: &gtk::Widget, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            if orientation == HORIZONTAL {
                let sizes: Vec<(i32, i32)> = shown(widget).iter().map(|c| c.measure(HORIZONTAL, -1)).map(|m| (m.0, m.1)).collect();
                let min = sizes.iter().map(|s| s.0).max().unwrap_or(0);
                let natural = sizes.iter().map(|s| s.1).sum::<i32>() + self.gap.get() * (sizes.len() as i32 - 1).max(0);
                return (min, natural.max(min), -1, -1);
            }
            let lines = self.lines(widget, if for_size < 0 { i32::MAX } else { for_size });
            let height = lines.iter().map(|l| l.height).sum::<i32>() + self.line_gap.get() * (lines.len() as i32 - 1).max(0);
            (height, height, -1, -1)
        }

        fn allocate(&self, widget: &gtk::Widget, width: i32, _: i32, _: i32) {
            let rtl = widget.direction() == gtk::TextDirection::Rtl;
            let mut y = 0;
            for line in self.lines(widget, width) {
                let mut x = 0;
                for (child, size) in &line.items {
                    let left = if rtl { width - x - size } else { x };
                    child.size_allocate(&gtk::gdk::Rectangle::new(left, y, *size, line.height), -1);
                    x += size + self.gap.get();
                }
                y += line.height + self.line_gap.get();
            }
        }
    }

    struct Line {
        items: Vec<(gtk::Widget, i32)>,
        height: i32,
    }

    impl Wrap {
        fn lines(&self, widget: &gtk::Widget, available: i32) -> Vec<Line> {
            let mut lines: Vec<Line> = vec![];
            let mut left = 0;
            for child in shown(widget) {
                let (min, natural, _, _) = child.measure(HORIZONTAL, -1);
                let width = natural.min(available).max(min);
                let height = child.measure(VERTICAL, width).1;
                match lines.last_mut().filter(|_| left >= width + self.gap.get()) {
                    Some(line) => {
                        left -= width + self.gap.get();
                        line.height = line.height.max(height);
                        line.items.push((child, width));
                    }
                    None => {
                        left = available - width;
                        lines.push(Line { items: vec![(child, width)], height });
                    }
                }
            }
            lines
        }
    }

    fn shown(widget: &gtk::Widget) -> Vec<gtk::Widget> {
        std::iter::successors(widget.first_child(), |c| c.next_sibling()).filter(|c| c.should_layout()).collect()
    }
}

glib::wrapper! {
    pub struct PreferredWidth(ObjectSubclass<imp::PreferredWidth>) @extends gtk::LayoutManager;
}

glib::wrapper! {
    pub struct Watched(ObjectSubclass<imp::Watched>) @extends gtk::LayoutManager;
}

glib::wrapper! {
    pub struct Wrap(ObjectSubclass<imp::Wrap>) @extends gtk::LayoutManager;
}

impl PreferredWidth {
    pub fn new(width: i32) -> Self {
        let layout: Self = glib::Object::new();
        layout.imp().width.set(width);
        layout
    }
}

impl Watched {
    pub fn new(after: impl Fn() + 'static) -> Self {
        let layout: Self = glib::Object::new();
        layout.imp().after.replace(Some(std::rc::Rc::new(after)));
        layout
    }
}

impl Wrap {
    pub fn new(gap: i32, line_gap: i32) -> Self {
        let layout: Self = glib::Object::new();
        layout.imp().gap.set(gap);
        layout.imp().line_gap.set(line_gap);
        layout
    }
}
