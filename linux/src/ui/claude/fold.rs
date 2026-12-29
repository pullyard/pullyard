use adw::prelude::*;
use gtk::glib;
use gtk::subclass::prelude::*;

const HORIZONTAL: gtk::Orientation = gtk::Orientation::Horizontal;

mod imp {
    use std::cell::Cell;

    use super::*;

    #[derive(Default)]
    pub struct IconAndText {
        pub gap: Cell<i32>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for IconAndText {
        const NAME: &'static str = "PullYardIconAndText";
        type Type = super::IconAndText;
        type ParentType = gtk::LayoutManager;
    }

    impl ObjectImpl for IconAndText {}

    impl LayoutManagerImpl for IconAndText {
        fn measure(&self, widget: &gtk::Widget, orientation: gtk::Orientation, _: i32) -> (i32, i32, i32, i32) {
            let (Some(icon), Some(text)) = (widget.first_child(), widget.last_child()) else { return (0, 0, -1, -1) };
            let (icon, text) = (icon.measure(orientation, -1).1, text.measure(orientation, -1).1);
            if orientation == HORIZONTAL {
                (icon, icon + self.gap.get() + text, -1, -1)
            } else {
                (icon.max(text), icon.max(text), -1, -1)
            }
        }

        fn allocate(&self, widget: &gtk::Widget, width: i32, height: i32, _: i32) {
            let (Some(icon), Some(text)) = (widget.first_child(), widget.last_child()) else { return };
            let (icon_width, text_width) = (icon.measure(HORIZONTAL, -1).1, text.measure(HORIZONTAL, -1).1);
            let start = icon_width + self.gap.get();
            let fits = width >= start + text_width;
            text.set_child_visible(fits);
            let left = if fits { 0 } else { (width - icon_width) / 2 };
            icon.size_allocate(&gtk::gdk::Rectangle::new(left, 0, icon_width, height), -1);
            if fits {
                text.size_allocate(&gtk::gdk::Rectangle::new(start, 0, width - start, height), -1);
            }
        }
    }

    #[derive(Default)]
    pub struct WholeOrSmallest;

    #[glib::object_subclass]
    impl ObjectSubclass for WholeOrSmallest {
        const NAME: &'static str = "PullYardWholeOrSmallest";
        type Type = super::WholeOrSmallest;
        type ParentType = gtk::LayoutManager;
    }

    impl ObjectImpl for WholeOrSmallest {}

    impl LayoutManagerImpl for WholeOrSmallest {
        fn measure(&self, widget: &gtk::Widget, orientation: gtk::Orientation, _: i32) -> (i32, i32, i32, i32) {
            let Some(child) = widget.first_child() else { return (0, 0, -1, -1) };
            let (min, natural, _, _) = child.measure(orientation, -1);
            (min, natural, -1, -1)
        }

        fn allocate(&self, widget: &gtk::Widget, width: i32, height: i32, _: i32) {
            let Some(child) = widget.first_child() else { return };
            let (min, natural, _, _) = child.measure(HORIZONTAL, -1);
            child.allocate(if width >= natural { natural } else { min }, height, -1, None);
        }
    }
}

glib::wrapper! {
    pub struct IconAndText(ObjectSubclass<imp::IconAndText>) @extends gtk::LayoutManager;
}

glib::wrapper! {
    pub struct WholeOrSmallest(ObjectSubclass<imp::WholeOrSmallest>) @extends gtk::LayoutManager;
}

pub fn icon_and_text(icon: &impl IsA<gtk::Widget>, text: &gtk::Label, gap: i32) -> gtk::Box {
    let layout: IconAndText = glib::Object::new();
    layout.imp().gap.set(gap);
    let row = gtk::Box::new(HORIZONTAL, 0);
    row.append(icon);
    row.append(text);
    row.set_layout_manager(Some(layout));
    row
}

pub fn whole_or_smallest(child: &impl IsA<gtk::Widget>) -> adw::Bin {
    let layout: WholeOrSmallest = glib::Object::new();
    let bin = adw::Bin::new();
    bin.set_child(Some(child));
    bin.set_layout_manager(Some(layout));
    child.bind_property("visible", &bin, "visible").sync_create().build();
    bin
}
