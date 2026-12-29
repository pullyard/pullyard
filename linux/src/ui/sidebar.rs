use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;
use gtk::{gdk, glib};

use super::menu::Menu;
use super::widgets::*;
use crate::app::{self, IssueFilter, PrFilter, Section};
use crate::sidebar_layout::{SidebarLayout, TOP};
use crate::signal::Signal;
use crate::{brand, settings, updater};

pub const CUSTOMIZE: &str = "Customize Sidebar…";
const RAIL_BADGE: i32 = 18;

thread_local! {
    static CHANGED: Signal<()> = const { Signal::new() };
    static RAIL_CHANGED: Signal<()> = const { Signal::new() };
    static DRAGGED: RefCell<Option<Target>> = const { RefCell::new(None) };
}

#[derive(Clone, PartialEq)]
pub enum Target {
    Row { group: &'static str, id: String },
    Section(&'static str),
}

struct Row {
    section: Section,
    group: &'static str,
    title: String,
    list: gtk::ListBox,
    row: gtk::ListBoxRow,
    count: gtk::Label,
}

pub fn layout<T>(f: impl FnOnce(&SidebarLayout) -> T) -> T {
    settings::read(|s| f(&s.sidebar))
}

pub fn edit<T>(f: impl FnOnce(&mut SidebarLayout) -> T) {
    settings::update(|s| {
        f(&mut s.sidebar);
    });
    CHANGED.with(|c| c.emit(&()));
}

pub fn is_rail() -> bool {
    settings::read(|s| s.sidebar_rail)
}

pub fn on_rail_change(f: impl Fn(&()) -> bool + 'static) {
    RAIL_CHANGED.with(|c| c.connect(f));
}

pub fn set_rail(rail: bool) {
    settings::update(|s| s.sidebar_rail = rail);
    RAIL_CHANGED.with(|c| c.emit(&()));
}

pub fn preview(sidebar: SidebarLayout, rail: bool) {
    settings::preview(|s| {
        s.sidebar = sidebar;
        s.sidebar_rail = rail;
    });
    RAIL_CHANGED.with(|c| c.emit(&()));
}

fn ids(items: &[Item]) -> Vec<String> {
    items.iter().map(|i| i.section.key()).collect()
}

fn items_of(group: &str) -> Vec<Item> {
    groups().into_iter().find(|g| g.key == group).map(|g| g.items).unwrap_or_default()
}

fn group_keys() -> Vec<String> {
    groups().iter().map(|g| g.key.to_string()).collect()
}

pub fn arranged_groups() -> Vec<Group> {
    let mut all = groups();
    let keys = layout(|l| l.arranged_groups(&group_keys()));
    all.sort_by_key(|g| keys.iter().position(|k| k == g.key));
    for g in &mut all {
        let order = layout(|l| l.arranged(g.key, &ids(&g.items)));
        g.items.sort_by_key(|i| order.iter().position(|id| *id == i.section.key()));
    }
    all
}

fn shown_groups() -> Vec<Group> {
    let mut all = arranged_groups();
    layout(|l| {
        for g in &mut all {
            g.items.retain(|i| !l.is_hidden(&i.section.key()));
        }
        all.retain(|g| !g.items.is_empty() && !l.is_group_hidden(g.key));
    });
    all
}

fn section_keys(groups: &[Group]) -> Vec<String> {
    groups.iter().filter(|g| g.key != TOP).map(|g| g.key.to_string()).collect()
}

fn shown_ids(shown: &[Group], key: &str) -> Vec<String> {
    shown.iter().find(|g| g.key == key).map(|g| ids(&g.items)).unwrap_or_default()
}

pub fn can_step(shown: &[Group], target: &Target, delta: isize) -> bool {
    match target {
        Target::Row { group, id } => SidebarLayout::can_move(&shown_ids(shown, group), id, delta),
        Target::Section(key) => SidebarLayout::can_move(&section_keys(shown), key, delta),
    }
}

pub fn step(shown: &[Group], target: &Target, delta: isize) {
    match target {
        Target::Row { group, id } => {
            let (all, visible) = (ids(&items_of(group)), shown_ids(shown, group));
            edit(|l| l.move_row(group, &all, &visible, id, delta));
        }
        Target::Section(key) => {
            let (all, visible) = (group_keys(), section_keys(shown));
            edit(|l| l.move_group(&all, &visible, key, delta));
        }
    }
}

fn accepts(dragged: &Target, target: &Target) -> bool {
    match (dragged, target) {
        (Target::Row { group, id }, Target::Row { group: other, id: over }) => group == other && id != over,
        (Target::Section(key), Target::Section(over) | Target::Row { group: over, .. }) => key != over && *over != TOP,
        _ => false,
    }
}

fn drop_on(shown: &[Group], dragged: &Target, target: &Target) {
    match (dragged, target) {
        (Target::Row { group, id }, Target::Row { id: over, .. }) => {
            let (all, visible) = (ids(&items_of(group)), shown_ids(shown, group));
            edit(|l| l.drop_row(group, &all, &visible, id, over));
        }
        (Target::Section(key), Target::Section(over) | Target::Row { group: over, .. }) => {
            let (all, visible) = (group_keys(), section_keys(shown));
            edit(|l| l.drop_group(&all, &visible, key, over));
        }
        _ => {}
    }
}

pub fn install_drag<W: IsA<gtk::Widget>>(widget: &W, target: Target, shown: fn() -> Vec<Group>, dropped: impl Fn() + 'static) {
    widget.add_css_class("sy-reorder");
    if target != Target::Section(TOP) {
        let source = gtk::DragSource::new();
        source.set_actions(gdk::DragAction::MOVE);
        source.set_propagation_phase(gtk::PropagationPhase::Capture);
        let dragged = target.clone();
        source.connect_prepare(move |_, _, _| {
            DRAGGED.with(|d| *d.borrow_mut() = Some(dragged.clone()));
            Some(gdk::ContentProvider::for_value(&glib::BoxedAnyObject::new(()).to_value()))
        });
        let icon = widget.clone().upcast::<gtk::Widget>().downgrade();
        source.connect_drag_begin(move |source, _| {
            source.set_icon(Some(&gtk::WidgetPaintable::new(icon.upgrade().as_ref())), 12, 12);
        });
        source.connect_drag_end(|_, _, _| DRAGGED.with(|d| *d.borrow_mut() = None));
        widget.add_controller(source);
    }
    let drop = gtk::DropTarget::new(glib::BoxedAnyObject::static_type(), gdk::DragAction::MOVE);
    let over = target.clone();
    drop.connect_accept(move |_, _| DRAGGED.with(|d| d.borrow().as_ref().is_some_and(|dragged| accepts(dragged, &over))));
    drop.connect_drop(move |_, _, _, _| {
        let Some(dragged) = DRAGGED.with(|d| d.borrow_mut().take()).filter(|d| accepts(d, &target)) else { return false };
        drop_on(&shown(), &dragged, &target);
        dropped();
        true
    });
    widget.add_controller(drop);
}

fn rename_dialog(id: String, default: String) {
    let d = adw::AlertDialog::new(Some(&format!("Rename “{default}”")), Some("Leave empty to use the original name."));
    let entry = gtk::Entry::new();
    entry.set_text(&layout(|l| l.title(&id, &default)));
    entry.set_activates_default(true);
    set_label(&entry, "Name");
    d.set_extra_child(Some(&entry));
    d.add_response("cancel", "Cancel");
    d.add_response("rename", "Rename");
    d.set_response_appearance("rename", adw::ResponseAppearance::Suggested);
    d.set_default_response(Some("rename"));
    d.set_close_response("cancel");
    d.set_focus(Some(&entry));
    d.connect_response(Some("rename"), move |_, _| edit(|l| l.rename(&id, &entry.text(), &default)));
    d.present(app::main_window().as_ref());
}

fn target_menu(target: &Target) -> Option<Menu> {
    let shown = shown_groups();
    let mut menu = Menu::ctx();
    let step_item = |menu: &Menu, label: &str, delta: isize| {
        if can_step(&shown, target, delta) {
            let target = target.clone();
            menu.item(label, move || step(&shown_groups(), &target, delta));
        } else {
            menu.disabled(label);
        }
    };
    let quoted = |name: &str| name.replace('_', "__");
    match target {
        Target::Row { group, id } => {
            let default = items_of(group).into_iter().find(|i| i.section.key() == *id)?.title;
            let title = layout(|l| l.title(id, &default));
            let row = id.clone();
            menu.item("Rename…", move || rename_dialog(row.clone(), default.clone()));
            if layout(|l| l.name(id).is_some()) {
                let row = id.clone();
                menu.item("Reset Name", move || edit(|l| l.rename(&row, "", "")));
            }
            step_item(&menu, "Move Up", -1);
            step_item(&menu, "Move Down", 1);
            let row = id.clone();
            menu.item(&format!("Hide “{}”", quoted(&title)), move || edit(|l| l.set_hidden(&row, true)));
        }
        Target::Section(key) => {
            let title = groups().into_iter().find(|g| g.key == *key)?.title;
            step_item(&menu, "Move Section Up", -1);
            step_item(&menu, "Move Section Down", 1);
            let key = *key;
            menu.item(&format!("Hide “{}”", quoted(&title)), move || edit(|l| l.set_group_hidden(key, true)));
        }
    }
    menu.section(None);
    menu.item(CUSTOMIZE, super::sidebar_customize::show);
    Some(menu)
}

pub struct Sidebar {
    pub widget: gtk::Widget,
    rows: RefCell<Vec<Row>>,
    heads: RefCell<Vec<(&'static str, gtk::Button)>>,
    area: adw::Bin,
    column: gtk::Box,
    rebuild_pending: Cell<bool>,
    refocus: RefCell<Option<Target>>,
    header: adw::HeaderBar,
    title: adw::WindowTitle,
    main_menu: gtk::MenuButton,
    inbox: gtk::MenuButton,
    rail_tools: gtk::Box,
    rail_button: gtk::Button,
    rail_label: gtk::Label,
    update_row: gtk::Button,
    update_label: gtk::Label,
    update_chevron: gtk::Image,
    footer: gtk::Box,
    today: gtk::Button,
    today_lines: gtk::Box,
}

fn sidebar_icon(icon_name: &str) -> gtk::Box {
    let b = fixed_box(&[], 20, 20);
    let i = icon(icon_name, 15);
    i.add_css_class("sy-sidebar-glyph");
    centered_in(&b, &i, 20, 20);
    decorative(&b);
    b
}

impl Sidebar {
    pub fn new() -> Rc<Self> {
        let column = vbox(0);
        let area = adw::Bin::new();
        area.set_child(Some(&column));
        let scroll = scrolled(&area);

        let update_row = gtk::Button::new();
        update_row.add_css_class("flat");
        update_row.add_css_class("update-row");
        let ub = hbox(8);
        ub.append(&colored_icon("sy-download-symbolic", 14, "sky"));
        let update_label = label_with("", &["sy-text"]);
        update_label.set_hexpand(true);
        ub.append(&update_label);
        let update_chevron = icon("go-next-symbolic", 12);
        ub.append(&update_chevron);
        update_row.set_child(Some(&ub));
        update_row.set_visible(false);
        update_row.set_tooltip_text(Some(&format!("A new version of {} is available", brand::APP_NAME)));
        update_row.connect_clicked(|_| updater::present());

        let footer = hbox(8);
        footer.add_css_class("user-footer");

        let today = gtk::Button::new();
        today.add_css_class("next-card");
        today.add_css_class("sy-today");
        let tb = vbox(4);
        tb.append(&label_with("TODAY", &["sy-eyebrow"]));
        let today_lines = vbox(2);
        tb.append(&today_lines);
        today.set_child(Some(&tb));
        margins(&today, 0, 8, 8, 8);
        today.set_tooltip_text(Some("Open Overview (Ctrl+Alt+0)"));
        today.connect_clicked(|_| app::set_section(Section::Overview));

        let bottom = vbox(0);
        bottom.append(&today);
        bottom.append(&update_row);
        bottom.append(&footer);
        let rail_button = gtk::Button::new();
        rail_button.add_css_class("flat");
        rail_button.add_css_class("sy-rail-toggle");
        let rb = hbox(8);
        rb.append(&sidebar_icon("sidebar-show-symbolic"));
        let rail_label = ellipsized("Collapse sidebar", &["sy-muted", "sy-small"]);
        rb.append(&rail_label);
        rail_button.set_child(Some(&rb));
        rail_button.connect_clicked(|_| set_rail(!is_rail()));
        bottom.append(&rail_button);

        let tv = adw::ToolbarView::new();
        let hb = adw::HeaderBar::new();
        let title = adw::WindowTitle::new(brand::APP_NAME, "");
        hb.set_title_widget(Some(&title));
        let menu = Menu::new();
        menu.item("Command Palette…", || ui_activate("command-palette"));
        menu.item("Open by Link…", || ui_activate("open-link"));
        menu.item("Refresh", || ui_activate("refresh"));
        let mut menu = menu;
        menu.section(None);
        menu.item("Zoom In", || ui_activate("zoom-in"));
        menu.item("Zoom Out", || ui_activate("zoom-out"));
        menu.item("Actual Size", || ui_activate("zoom-reset"));
        menu.section(None);
        menu.item("Preferences", || ui_activate("preferences"));
        menu.item("Keyboard Shortcuts", || ui_activate("show-shortcuts"));
        menu.item("Welcome Tour", super::welcome::show);
        menu.item(&super::whats_new::command(), super::whats_new::show);
        menu.item("Check for Updates…", || ui_activate("check-updates"));
        menu.item("Buy Me a Pizza…", || ui_activate("donate"));
        menu.item(&format!("About {}", brand::APP_NAME), || ui_activate("about"));
        menu.section(None);
        menu.item("Quit", || ui_activate("quit"));
        let mb = menu.button("open-menu-symbolic", "Main menu");
        mb.set_primary(true);
        hb.pack_end(&mb);
        let inbox = super::inbox::button();
        hb.pack_start(&inbox);
        tv.add_top_bar(&hb);
        let rail_tools = vbox(0);
        rail_tools.set_halign(gtk::Align::Center);
        tv.add_top_bar(&rail_tools);
        tv.set_content(Some(&scroll));
        tv.add_bottom_bar(&bottom);
        tv.add_css_class("sy-sidebar-pane");

        let me = Rc::new(Sidebar {
            widget: tv.upcast(),
            rows: RefCell::new(vec![]),
            heads: RefCell::new(vec![]),
            area,
            column,
            rebuild_pending: Cell::new(false),
            refocus: RefCell::new(None),
            header: hb,
            title,
            main_menu: mb,
            inbox,
            rail_tools,
            rail_button,
            rail_label,
            update_row,
            update_label,
            update_chevron,
            footer,
            today,
            today_lines,
        });
        me.install_menu();
        me.apply_rail();
        me.rebuild();
        let weak = Rc::downgrade(&me);
        CHANGED.with(|c| {
            c.connect(move |_| match weak.upgrade() {
                Some(me) => {
                    me.schedule_rebuild();
                    true
                }
                None => false,
            })
        });
        let weak = Rc::downgrade(&me);
        on_rail_change(move |_| match weak.upgrade() {
            Some(me) => {
                me.apply_rail();
                me.build_footer();
                me.schedule_rebuild();
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        app::get().section_changed.connect(move |s| match weak.upgrade() {
            Some(me) => {
                me.sync_selection(*s);
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        app::on_badges(move |_| match weak.upgrade() {
            Some(me) => {
                me.update_counts();
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        app::get().claude.changed.connect(move |_| match weak.upgrade() {
            Some(me) => {
                me.update_counts();
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        updater::on_change(move |_| match weak.upgrade() {
            Some(me) => {
                me.update_update_row();
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        app::get().phase_changed.connect(move |_| match weak.upgrade() {
            Some(me) => {
                me.build_footer();
                me.update_counts();
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        app::get().account_changed.connect(move |_| match weak.upgrade() {
            Some(me) => {
                me.rebuild();
                me.build_footer();
                true
            }
            None => false,
        });
        let weak = Rc::downgrade(&me);
        crate::jira::on_change(move |_| match weak.upgrade() {
            Some(me) => {
                me.schedule_rebuild();
                true
            }
            None => false,
        });
        me.update_counts();
        me.update_update_row();
        me.build_footer();
        keep_alive(&me.widget, me.clone());
        me
    }

    fn apply_rail(&self) {
        let rail = is_rail();
        if rail && self.inbox.parent().as_ref() != Some(self.rail_tools.upcast_ref()) {
            self.header.remove(&self.inbox);
            self.header.remove(&self.main_menu);
            self.header.set_title_widget(Some(&self.main_menu));
            self.rail_tools.append(&self.inbox);
        } else if !rail && self.inbox.parent().as_ref() == Some(self.rail_tools.upcast_ref()) {
            self.rail_tools.remove(&self.inbox);
            self.header.set_title_widget(Some(&self.title));
            self.header.pack_start(&self.inbox);
            self.header.pack_end(&self.main_menu);
        }
        self.rail_tools.set_visible(rail);
        let text = if rail { "Expand sidebar" } else { "Collapse sidebar" };
        self.rail_button.set_tooltip_text(Some(text));
        set_label(&self.rail_button, text);
        self.rail_label.set_visible(!rail);
        self.update_label.set_visible(!rail);
        self.update_chevron.set_visible(!rail);
        for content in [self.rail_button.child(), self.update_row.child()].into_iter().flatten() {
            content.set_halign(if rail { gtk::Align::Center } else { gtk::Align::Fill });
        }
        self.footer.set_orientation(if rail { gtk::Orientation::Vertical } else { gtk::Orientation::Horizontal });
        if rail {
            self.footer.add_css_class("rail");
        } else {
            self.footer.remove_css_class("rail");
        }
        self.update_update_row();
    }

    fn schedule_rebuild(self: &Rc<Self>) {
        if self.rebuild_pending.replace(true) {
            return;
        }
        let me = self.clone();
        glib::idle_add_local_once(move || {
            me.rebuild_pending.set(false);
            me.rebuild();
        });
    }

    fn target_of(&self, widget: Option<gtk::Widget>) -> Option<(Target, gtk::Widget)> {
        let mut current = widget;
        while let Some(w) = current {
            if let Some(r) = self.rows.borrow().iter().find(|r| r.row.upcast_ref::<gtk::Widget>() == &w) {
                return Some((Target::Row { group: r.group, id: r.section.key() }, w));
            }
            if let Some((key, _)) = self.heads.borrow().iter().find(|(_, h)| h.upcast_ref::<gtk::Widget>() == &w) {
                return Some((Target::Section(key), w));
            }
            current = w.parent();
        }
        None
    }

    fn open_menu(&self, target: &Target, at: gdk::Rectangle) {
        let Some(menu) = target_menu(target) else { return };
        let popover = gtk::PopoverMenu::from_model(Some(&menu.model));
        popover.set_parent(&self.area);
        menu.attach(&self.area);
        popover.set_has_arrow(false);
        popover.set_halign(gtk::Align::Start);
        popover.set_pointing_to(Some(&at));
        popover.connect_closed(|p| {
            let p = p.clone();
            glib::idle_add_local_once(move || p.unparent());
        });
        popover.popup();
    }

    fn install_menu(self: &Rc<Self>) {
        let click = gtk::GestureClick::new();
        click.set_button(gdk::BUTTON_SECONDARY);
        let weak = Rc::downgrade(self);
        click.connect_pressed(move |g, _, x, y| {
            let Some(me) = weak.upgrade() else { return };
            if let Some((target, _)) = me.target_of(me.area.pick(x, y, gtk::PickFlags::DEFAULT)) {
                g.set_state(gtk::EventSequenceState::Claimed);
                *me.refocus.borrow_mut() = None;
                me.open_menu(&target, gdk::Rectangle::new(x as i32, y as i32, 1, 1));
            }
        });
        self.area.add_controller(click);
        let keys = gtk::EventControllerKey::new();
        let weak = Rc::downgrade(self);
        keys.connect_key_pressed(move |_, key, _, modifiers| {
            let wanted = key == gdk::Key::Menu || (key == gdk::Key::F10 && modifiers.contains(gdk::ModifierType::SHIFT_MASK));
            let Some(me) = weak.upgrade().filter(|_| wanted) else { return glib::Propagation::Proceed };
            let focused = me.area.root().and_then(|r| r.focus());
            let Some((target, widget)) = me.target_of(focused) else { return glib::Propagation::Proceed };
            let Some(b) = widget.compute_bounds(&me.area) else { return glib::Propagation::Proceed };
            *me.refocus.borrow_mut() = Some(target.clone());
            me.open_menu(&target, gdk::Rectangle::new(b.x() as i32 + 24, (b.y() + b.height()) as i32, 1, 1));
            glib::Propagation::Stop
        });
        self.area.add_controller(keys);
    }

    fn section_head(&self, key: &'static str, title: &str, list: &gtk::ListBox) -> gtk::Button {
        let issues_collapsed = settings::read(|s| s.issues_collapsed);
        let collapsed = layout(|l| l.is_collapsed(key, issues_collapsed));
        let head = gtk::Button::new();
        head.add_css_class("flat");
        head.add_css_class("sy-section-toggle");
        let hb = hbox(4);
        hb.append(&label_with(title, &["sy-section-title"]));
        let chevron = icon(if collapsed { "pan-end-symbolic" } else { "pan-down-symbolic" }, 10);
        chevron.add_css_class("sy-dim");
        hb.append(&chevron);
        head.set_child(Some(&hb));
        set_expanded(&head, !collapsed);
        set_label(&head, title);
        list.set_visible(!collapsed);
        let l = list.clone();
        head.connect_clicked(move |b| {
            let show = !l.is_visible();
            l.set_visible(show);
            chevron.set_icon_name(Some(if show { "pan-down-symbolic" } else { "pan-end-symbolic" }));
            set_expanded(b, show);
            settings::update(|s| s.sidebar.set_collapsed(key, !show));
        });
        install_drag(&head, Target::Section(key), shown_groups, || {});
        head
    }

    fn rebuild(&self) {
        clear(&self.column);
        self.heads.borrow_mut().clear();
        let rail = is_rail();
        let mut rows = vec![];
        for (index, group) in shown_groups().into_iter().enumerate() {
            let list = gtk::ListBox::new();
            list.add_css_class("sy-sidebar-list");
            list.set_selection_mode(gtk::SelectionMode::Single);
            if rail {
                list.add_css_class("rail");
            }
            if index == 0 && (rail || group.key == TOP) {
                list.set_margin_top(6);
            } else if rail {
                let separator = line();
                separator.add_css_class("sy-rail-separator");
                self.column.append(&separator);
            } else {
                let head = self.section_head(group.key, &group.title, &list);
                self.column.append(&head);
                self.heads.borrow_mut().push((group.key, head));
            }
            for item in group.items {
                let section = item.section;
                let id = section.key();
                let title = layout(|l| l.title(&id, &item.title));
                let count = label_with("", &["sy-sidebar-badge"]);
                count.set_visible(false);
                let row = gtk::ListBoxRow::new();
                if rail {
                    let glyph = sidebar_icon(item.icon);
                    glyph.set_margin_start(RAIL_BADGE);
                    let slot = hbox(0);
                    slot.set_size_request(RAIL_BADGE, -1);
                    count.add_css_class("rail");
                    count.set_valign(gtk::Align::Start);
                    slot.append(&count);
                    let b = hbox(0);
                    b.set_halign(gtk::Align::Center);
                    b.append(&glyph);
                    b.append(&slot);
                    row.set_child(Some(&b));
                } else {
                    let b = hbox(8);
                    b.append(&sidebar_icon(item.icon));
                    let l = ellipsized(&title, &["sy-text"]);
                    l.set_hexpand(true);
                    b.append(&l);
                    count.set_valign(gtk::Align::Center);
                    b.append(&count);
                    row.set_child(Some(&b));
                }
                list.append(&row);
                let r = row.clone();
                list.connect_row_activated(move |_, activated| {
                    if activated == &r {
                        app::set_section(section);
                    }
                });
                install_drag(&row, Target::Row { group: group.key, id }, shown_groups, || {});
                let spoken = if matches!(section, Section::Prs(_) | Section::Issues(_)) && !group.title.is_empty() { format!("{}: {title}", group.title) } else { title };
                rows.push(Row { section, group: group.key, title: spoken, list: list.clone(), row, count });
            }
            self.column.append(&list);
        }
        *self.rows.borrow_mut() = rows;
        self.sync_selection(app::section());
        self.update_counts();
        self.restore_focus();
    }

    fn restore_focus(&self) {
        let widget: Option<gtk::Widget> = match self.refocus.borrow_mut().take() {
            Some(Target::Row { group, id }) => self.rows.borrow().iter().find(|r| r.group == group && r.section.key() == id).map(|r| r.row.clone().upcast()),
            Some(Target::Section(key)) => self.heads.borrow().iter().find(|(k, _)| *k == key).map(|(_, h)| h.clone().upcast()),
            None => None,
        };
        if let Some(w) = widget {
            w.grab_focus();
        }
    }

    fn sync_selection(&self, s: Section) {
        for r in self.rows.borrow().iter() {
            if r.section == s {
                r.list.select_row(Some(&r.row));
            } else if r.list.selected_row().as_ref() == Some(&r.row) {
                r.list.unselect_row(&r.row);
            }
        }
    }

    fn update_counts(&self) {
        let a = app::get();
        let (rr, mine, unread) = {
            let s = a.state.borrow();
            (s.review_request_count, s.my_pr_count, s.unread_count)
        };
        let attention = a.claude.attention_count();
        let running = a.claude.running_count();
        self.render_today(rr, running, attention, unread);
        for r in self.rows.borrow().iter() {
            let (n, urgent, noun): (i64, bool, &str) = match r.section {
                Section::Notifications => (unread as i64, false, "unread"),
                Section::Prs(PrFilter::ReviewRequested) => (rr, rr > 0, "waiting for your review"),
                Section::Prs(PrFilter::Mine) => (mine, false, "open"),
                Section::Claude => {
                    if attention > 0 {
                        (attention as i64, true, "need you")
                    } else {
                        (running as i64, false, "running")
                    }
                }
                _ => (0, false, ""),
            };
            let shown = if r.section == Section::Notifications && app::provider().is_github() { crate::list_sort::capped(n.max(0) as usize, crate::api::NOTIFICATION_PAGE_SIZE) } else { n.to_string() };
            let quiet = is_rail() && !urgent;
            if quiet {
                r.count.add_css_class("quiet");
            } else {
                r.count.remove_css_class("quiet");
            }
            let badge = if is_rail() && n > 9 { "9+".to_string() } else { shown.clone() };
            r.count.set_text(&if n > 0 && !quiet { badge } else { String::new() });
            r.count.set_visible(n > 0);
            if urgent {
                r.count.add_css_class("attention");
            } else {
                r.count.remove_css_class("attention");
            }
            set_label(&r.row, &if n > 0 { format!("{}, {shown} {noun}", r.title) } else { r.title.clone() });
            r.row.set_tooltip_text(Some(&if n > 0 { format!("{} ({shown})", r.title) } else { r.title.clone() }));
        }
    }

    fn render_today(&self, reviews: i64, running: usize, attention: usize, unread: usize) {
        clear(&self.today_lines);
        let github = app::provider().is_github();
        self.today.set_visible(!is_rail() && github && app::get().state.borrow().phase == app::Phase::LoggedIn);
        let line = |glyph: &str, color: &str, text: String| {
            let b = hbox(6);
            b.append(&colored_icon(glyph, 11, color));
            b.append(&ellipsized(&text, &["sy-text", "sy-small", "sy-meta-num"]));
            b
        };
        let mut spoken = vec![];
        let reviews_text = if reviews == 0 { "No reviews waiting".to_string() } else { crate::util::plural(reviews, "review waiting", "reviews waiting") };
        spoken.push(reviews_text.clone());
        self.today_lines.append(&line("sy-eye-symbolic", if reviews > 0 { "sky" } else { "muted" }, reviews_text));
        if attention > 0 {
            let t = crate::util::plural(attention as i64, "agent needs you", "agents need you");
            spoken.push(t.clone());
            self.today_lines.append(&line("sy-sparkles-symbolic", "coral", t));
        } else if running > 0 {
            let t = crate::util::plural(running as i64, "agent running", "agents running");
            spoken.push(t.clone());
            self.today_lines.append(&decor(line("sy-sparkles-symbolic", "coral", t)));
        }
        if unread > 0 {
            let t = format!("{unread} unread");
            spoken.push(t.clone());
            self.today_lines.append(&decor(line("sy-bell-symbolic", "amber", t)));
        }
        set_label(&self.today, &format!("Today: {}. Open Overview", spoken.join(", ")));
    }

    fn update_update_row(&self) {
        match updater::available_version() {
            Some(v) => {
                let text = format!("Update to {v}");
                self.update_label.set_text(&text);
                let rail = is_rail();
                self.update_row.set_tooltip_text(Some(&if rail { text.clone() } else { format!("A new version of {} is available", brand::APP_NAME) }));
                set_label(&self.update_row, &text);
                self.update_row.set_visible(true);
            }
            None => self.update_row.set_visible(false),
        }
    }

    fn build_footer(&self) {
        clear(&self.footer);
        let user = app::get().state.borrow().user.clone();
        let Some(user) = user else { return };
        let display = user.name.clone().filter(|n| !n.is_empty()).unwrap_or_else(|| user.login.clone());
        let picture = avatar(user.avatar_url.as_deref(), 24, Some(&display));
        let subtitle = app::account().map(|a| a.subtitle()).unwrap_or_else(|| format!("@{}", user.login));
        let settings = icon_button("emblem-system-symbolic", "Preferences");
        settings.connect_clicked(|_| ui_activate("preferences"));
        if is_rail() {
            let accounts = gtk::MenuButton::new();
            accounts.set_child(Some(&picture));
            accounts.add_css_class("flat");
            accounts.set_halign(gtk::Align::Center);
            accounts.set_tooltip_text(Some(&format!("{display} ({subtitle})")));
            set_label(&accounts, "Switch account");
            super::accounts::menu().apply_to(&accounts);
            self.footer.append(&accounts);
            settings.set_halign(gtk::Align::Center);
            self.footer.append(&settings);
            return;
        }
        self.footer.append(&picture);
        let texts = vbox(0);
        texts.set_hexpand(true);
        texts.append(&ellipsized(&display, &["sy-text", "sy-bold"]));
        texts.append(&ellipsized(&subtitle, &["sy-muted", "sy-small"]));
        self.footer.append(&texts);
        self.footer.append(&super::accounts::menu_button());
        self.footer.append(&settings);
    }
}

pub struct Item {
    pub section: Section,
    pub title: String,
    pub icon: &'static str,
    pub tint: &'static str,
}

pub struct Group {
    pub key: &'static str,
    pub title: String,
    pub items: Vec<Item>,
}

fn item(section: Section, title: impl Into<String>, icon: &'static str, tint: &'static str) -> Item {
    Item { section, title: title.into(), icon, tint }
}

fn group(key: &'static str, title: &str, items: Vec<Item>) -> Group {
    Group { key, title: title.into(), items }
}

fn pull_items(filters: &[PrFilter]) -> Vec<Item> {
    filters.iter().map(|f| item(Section::Prs(*f), f.title(), f.icon(), f.tint())).collect()
}

fn issue_items(filters: &[IssueFilter]) -> Vec<Item> {
    filters.iter().map(|f| item(Section::Issues(*f), f.title(), f.icon(), f.tint())).collect()
}

pub fn jira_item() -> Item {
    item(Section::Jira, Section::Jira.title(), "sy-ticket-symbolic", "sky")
}

pub fn groups() -> Vec<Group> {
    let provider = app::provider();
    let agents = item(Section::Claude, "Agents", "sy-sparkles-symbolic", "coral");
    let board = crate::jira::is_configured().then(jira_item);
    if provider.is_github() {
        let mut pulls = pull_items(&PrFilter::ALL);
        pulls.push(item(Section::MyPrsByRepo, "My PRs by project", "sy-folder-symbolic", "coral"));
        pulls.push(item(Section::AllPrs, "All PRs", "sy-list-symbolic", "teal"));
        pulls.push(item(Section::Stacks, "Stacks", "sy-stack-symbolic", "indigo"));
        return vec![
            group(TOP, "", [item(Section::Overview, "Overview", "sy-gauge-symbolic", "sky"), item(Section::Notifications, "Notifications", "sy-bell-symbolic", "amber"), agents].into_iter().chain(board).collect()),
            group("prs", "Pull requests", pulls),
            group("issues", "Issues", issue_items(&IssueFilter::ALL)),
            group("code", "Code", vec![item(Section::Repos, "Repositories", "sy-repo-symbolic", "teal"), item(Section::Projects, "Projects", "sy-project-symbolic", "indigo")]),
        ];
    }
    let caps = app::forge_caps();
    let mut top = vec![];
    if let Some(inbox) = caps.inbox_title {
        top.push(item(Section::Notifications, inbox, "sy-bell-symbolic", "amber"));
    }
    top.push(agents);
    top.extend(board);
    let mut pulls = pull_items(&caps.pull_filters);
    if caps.pull_filters.contains(&PrFilter::Mine) {
        pulls.push(item(Section::MyPrsByRepo, format!("My {}s by project", provider.request_short()), "sy-folder-symbolic", "coral"));
    }
    let mut out = vec![group(TOP, "", top), group("prs", provider.requests_title(), pulls)];
    if !caps.issue_filters.is_empty() {
        out.push(group("issues", "Issues", issue_items(&caps.issue_filters)));
    }
    if caps.repositories {
        out.push(group("code", "Code", vec![item(Section::Repos, provider.repositories_title(), "sy-repo-symbolic", "teal")]));
    }
    out
}

pub fn ui_activate(name: &str) {
    let a = app::get();
    gtk::prelude::ActionGroupExt::activate_action(&a.gtk_app, name, None);
}
