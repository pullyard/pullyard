use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;

use adw::prelude::*;

use super::dialogs::Sheet;
use super::widgets::*;
use crate::api::models::Route;
use crate::app::{self, Section};
use crate::nav_memory::ForwardStack;
use crate::{brand, settings, util};

const SIDEBAR_MIN: f64 = 180.0;
const SIDEBAR_MAX: f64 = 320.0;
const SIDEBAR_DEFAULT: (f64, f64) = (200.0, 300.0);
const SIDEBAR_RAIL: f64 = 60.0;
const SIDEBAR_GRIP: f64 = 4.0;

pub struct MainView {
    pub widget: gtk::Widget,
    content: adw::Bin,
    detail: gtk::Stack,
    nav: adw::NavigationView,
    cache: RefCell<HashMap<String, gtk::Widget>>,
    claude_view: RefCell<Option<gtk::Widget>>,
    overview_view: RefCell<Option<gtk::Widget>>,
    jira_view: RefCell<Option<gtk::Widget>>,
    routes: RefCell<Vec<(gtk::glib::WeakRef<adw::NavigationPage>, Route)>>,
    forward: RefCell<ForwardStack>,
}

fn near_sidebar_edge(split: &adw::OverlaySplitView, x: f64) -> Option<f64> {
    let width = split.sidebar().map(|s| s.width()).unwrap_or(0) as f64;
    if width > 0.0 && !super::sidebar::is_rail() && (x - width).abs() <= SIDEBAR_GRIP {
        Some(width)
    } else {
        None
    }
}

fn set_sidebar_width(split: &adw::OverlaySplitView, width: f64) {
    if width < split.min_sidebar_width() {
        split.set_min_sidebar_width(width);
        split.set_max_sidebar_width(width);
    } else {
        split.set_max_sidebar_width(width);
        split.set_min_sidebar_width(width);
    }
}

fn apply_sidebar_width(split: &adw::OverlaySplitView) {
    let stored = settings::read(|s| s.sidebar_width);
    if super::sidebar::is_rail() {
        set_sidebar_width(split, SIDEBAR_RAIL);
    } else if stored > 0 {
        set_sidebar_width(split, (stored as f64).clamp(SIDEBAR_MIN, SIDEBAR_MAX));
    } else {
        split.set_max_sidebar_width(SIDEBAR_DEFAULT.1);
        split.set_min_sidebar_width(SIDEBAR_DEFAULT.0);
    }
}

fn install_sidebar_resize(split: &adw::OverlaySplitView) {
    apply_sidebar_width(split);
    let s = split.downgrade();
    super::sidebar::on_rail_change(move |_| match s.upgrade() {
        Some(split) => {
            apply_sidebar_width(&split);
            true
        }
        None => false,
    });
    let start: Rc<Cell<Option<f64>>> = Rc::new(Cell::new(None));
    let drag = gtk::GestureDrag::new();
    drag.set_propagation_phase(gtk::PropagationPhase::Capture);
    let (s, st) = (split.downgrade(), start.clone());
    drag.connect_drag_begin(move |g, x, _| {
        let edge = s.upgrade().and_then(|split| near_sidebar_edge(&split, x));
        st.set(edge);
        g.set_state(if edge.is_some() { gtk::EventSequenceState::Claimed } else { gtk::EventSequenceState::Denied });
    });
    let (s, st) = (split.downgrade(), start.clone());
    drag.connect_drag_update(move |_, dx, _| {
        if let (Some(split), Some(from)) = (s.upgrade(), st.get()) {
            set_sidebar_width(&split, (from + dx).clamp(SIDEBAR_MIN, SIDEBAR_MAX));
        }
    });
    let (s, st) = (split.downgrade(), start.clone());
    drag.connect_drag_end(move |_, _, _| {
        if let (Some(split), Some(_)) = (s.upgrade(), st.take()) {
            let width = split.max_sidebar_width().round() as i32;
            settings::update(|st| st.sidebar_width = width);
        }
    });
    split.add_controller(drag);
    let motion = gtk::EventControllerMotion::new();
    let s = split.downgrade();
    motion.connect_motion(move |_, x, _| {
        if let Some(split) = s.upgrade() {
            split.set_cursor_from_name(near_sidebar_edge(&split, x).map(|_| "col-resize"));
        }
    });
    split.add_controller(motion);
}

fn empty_content() -> gtk::Widget {
    let provider = app::provider();
    let shortcuts: &[(&str, &str)] = if provider.is_github() { &[("Ctrl+L", "Open by link"), ("Ctrl+K", "Commands"), ("Ctrl+?", "Shortcuts")] } else { &[("Ctrl+K", "Commands"), ("Ctrl+?", "Shortcuts")] };
    let message = if provider.is_github() { "Pick a pull request, issue or project from the list, or jump straight to one.".to_string() } else { format!("Pick a {} from the list, or jump straight to one.", provider.request_title()) };
    super::empty_state::build(super::empty_state::EmptyState { key: "detail-empty", title: "Nothing open yet", message: &message, shortcuts, aurora: true, next_up: provider.is_github() })
}

fn empty_page() -> adw::NavigationPage {
    let bin = adw::Bin::new();
    bin.set_child(Some(&empty_content()));
    let weak = bin.downgrade();
    app::on_badges(move |_| match weak.upgrade() {
        Some(bin) => {
            bin.set_child(Some(&empty_content()));
            true
        }
        None => false,
    });
    let (tv, _, _) = toolbar_page("", "", &bin);
    tv.add_css_class("sy-panel-pane");
    let page = adw::NavigationPage::new(&tv, brand::APP_NAME);
    page.set_tag(Some("empty"));
    page
}

impl MainView {
    pub fn new() -> Rc<Self> {
        let split = adw::OverlaySplitView::new();
        split.set_sidebar_width_fraction(0.18);
        let sidebar = super::sidebar::Sidebar::new();
        split.set_sidebar(Some(&sidebar.widget));
        install_sidebar_resize(&split);

        let content = adw::Bin::new();
        content.add_css_class("sy-list-pane");
        content.set_size_request(300, -1);
        let nav = adw::NavigationView::new();
        nav.add(&empty_page());
        let detail = gtk::Stack::new();
        detail.set_transition_type(gtk::StackTransitionType::Crossfade);
        detail.add_named(&nav, Some("nav"));
        detail.set_hexpand(true);

        let paned = gtk::Paned::new(gtk::Orientation::Horizontal);
        paned.set_start_child(Some(&content));
        paned.set_end_child(Some(&detail));
        paned.set_resize_start_child(false);
        paned.set_shrink_start_child(false);
        paned.set_shrink_end_child(false);
        paned.set_position(380);
        paned.set_wide_handle(false);
        split.set_content(Some(&paned));

        let me = Rc::new(MainView { widget: split.upcast(), content, detail, nav, cache: RefCell::new(HashMap::new()), claude_view: RefCell::new(None), overview_view: RefCell::new(None), jira_view: RefCell::new(None), routes: RefCell::new(vec![]), forward: RefCell::new(ForwardStack::default()) });
        me.nav.connect_visible_page_notify(|_| {
            gtk::glib::idle_add_local_once(app::sync_actions);
        });
        let weak = Rc::downgrade(&me);
        me.nav.connect_popped(move |_, page| {
            let Some(me) = weak.upgrade() else { return };
            let route = me.routes.borrow().iter().rev().find(|(w, _)| w.upgrade().as_ref() == Some(page)).map(|(_, r)| r.clone());
            if let Some(route) = route {
                me.forward.borrow_mut().popped(route);
            }
        });
        me.show_section(app::section());
        let weak = Rc::downgrade(&me);
        app::get().section_changed.connect(move |s| match weak.upgrade() {
            Some(me) => {
                me.show_section(*s);
                gtk::glib::idle_add_local_once(app::sync_actions);
                true
            }
            None => false,
        });
        let route = app::get().state.borrow().route.clone();
        if route.is_some() {
            me.show_route(route, false);
        }
        me
    }

    fn show_section(self: &Rc<Self>, s: Section) {
        let key = s.key();
        let cached = self.cache.borrow().get(&key).cloned();
        let w = match cached {
            Some(w) => w,
            None => {
                let w = super::sections::build(s);
                self.cache.borrow_mut().insert(key, w.clone());
                w
            }
        };
        self.content.set_child(Some(&w));
        self.content.set_visible(!matches!(s, Section::Overview | Section::Jira));
        if s == Section::Overview {
            let existing = self.overview_view.borrow().clone();
            let ov = match existing {
                Some(v) => v,
                None => {
                    let v = super::overview::build();
                    self.detail.add_named(&v, Some("overview"));
                    *self.overview_view.borrow_mut() = Some(v.clone());
                    v
                }
            };
            self.detail.set_visible_child(&ov);
        } else if s == Section::Jira {
            let view = self.jira_view.borrow_mut().get_or_insert_with(super::jira::board::build).clone();
            if view.parent().is_none() {
                self.detail.add_named(&view, Some("jira"));
            }
            self.detail.set_visible_child(&view);
        } else if s == Section::Claude {
            let existing = self.claude_view.borrow().clone();
            let cv = match existing {
                Some(v) => v,
                None => {
                    let v = super::claude::workspace_view::build();
                    self.detail.add_named(&v, Some("claude"));
                    *self.claude_view.borrow_mut() = Some(v.clone());
                    v
                }
            };
            self.detail.set_visible_child(&cv);
        } else {
            self.detail.set_visible_child_name("nav");
        }
    }

    pub fn show_route(&self, route: Option<Route>, push: bool) {
        match route {
            None => {
                self.nav.replace(&[empty_page()]);
                self.forward.borrow_mut().clear();
            }
            Some(r) => {
                app::remember_recent(&r);
                let page = super::route_page(&r);
                if push {
                    self.forward.borrow_mut().pushed(&r);
                }
                {
                    let mut routes = self.routes.borrow_mut();
                    routes.retain(|(w, _)| w.upgrade().is_some_and(|p| p.parent().is_some()));
                    routes.push((page.downgrade(), r));
                }
                if push {
                    self.nav.push(&page);
                } else {
                    self.nav.replace(&[page]);
                    self.forward.borrow_mut().clear();
                }
            }
        }
    }

    pub fn visible_route(&self) -> Option<Route> {
        let page = self.nav.visible_page()?;
        self.routes.borrow().iter().rev().find(|(w, _)| w.upgrade().as_ref() == Some(&page)).map(|(_, r)| r.clone())
    }

    pub fn back(&self) {
        self.nav.pop();
    }

    pub fn can_forward(&self) -> bool {
        !self.forward.borrow().is_empty()
    }

    pub fn forward(&self) {
        let next = self.forward.borrow().peek();
        if let Some(route) = next {
            self.show_route(Some(route), true);
        }
    }
}

pub fn open_link_dialog() {
    let sheet = Sheet::new("Open by link", 520, -1);
    let entry = gtk::Entry::new();
    entry.set_placeholder_text(Some("https://github.com/org/repo/pull/123 or org/repo#123"));
    entry.set_hexpand(true);
    let invalid = label_with("Couldn't recognize the link", &["fg-red", "sy-small"]);
    invalid.set_visible(false);
    sheet.body.append(&entry);
    sheet.body.append(&invalid);
    sheet.add_footer_spacer();
    sheet.cancel_button();
    let open = suggested("Open");
    sheet.footer.append(&open);
    let d = sheet.dialog.clone();
    let e = entry.clone();
    let inv = invalid.clone();
    let go = Rc::new(move || match util::parse_github_url(&e.text(), true) {
        Some(r) => {
            d.close();
            app::open(r, false);
        }
        None => inv.set_visible(true),
    });
    let g = go.clone();
    open.connect_clicked(move |_| g());
    let g = go.clone();
    entry.connect_activate(move |_| g());
    if let Some(display) = gtk::gdk::Display::default() {
        let e = entry.clone();
        display.clipboard().read_text_async(None::<&gtk::gio::Cancellable>, move |res| {
            if let Ok(Some(t)) = res {
                if util::parse_github_url(&t, true).is_some() {
                    e.set_text(t.trim());
                }
            }
        });
    }
    sheet.present();
    entry.grab_focus();
}

fn third_party_notices() -> Option<std::path::PathBuf> {
    let file = "THIRD-PARTY-NOTICES.txt";
    let prefix = std::env::current_exe().ok()?.parent()?.parent()?.to_path_buf();
    [
        prefix.join("share/licenses").join(brand::APP_ID).join(file),
        prefix.join("share/doc").join(brand::BIN_NAME).join(file),
        prefix.join(file),
    ]
    .into_iter()
    .find(|p| p.is_file())
}

pub fn about() {
    let d = adw::AboutDialog::builder()
        .application_name(brand::APP_NAME)
        .application_icon(brand::APP_ID)
        .version(brand::VERSION)
        .comments(brand::TAGLINE)
        .website(brand::repo_url())
        .issue_url(format!("{}/issues", brand::repo_url()))
        .license_type(gtk::License::MitX11)
        .developer_name(env!("BRAND_DEVELOPER_NAME"))
        .build();
    d.add_acknowledgement_section(Some("Built with"), &["GTK https://gtk.org", "libadwaita https://gnome.pages.gitlab.gnome.org/libadwaita/", "VTE https://gitlab.gnome.org/GNOME/vte", "WebKitGTK https://webkitgtk.org"]);
    d.add_legal_section(
        "Trademarks",
        None,
        gtk::License::Custom,
        Some(&format!("{} is an independent project and is not affiliated with or endorsed by GitHub, Inc. or Anthropic. GitHub and Claude are trademarks of their respective owners.", brand::APP_NAME)),
    );
    d.add_acknowledgement_section(
        Some("Rust crates"),
        &[
            "gtk4-rs and libadwaita-rs https://gtk-rs.org",
            "vte4 https://crates.io/crates/vte4",
            "webkit6 https://crates.io/crates/webkit6",
            "sourceview5 https://crates.io/crates/sourceview5",
            "reqwest https://crates.io/crates/reqwest",
            "tokio https://tokio.rs",
            "serde and serde_json https://serde.rs",
            "chrono https://crates.io/crates/chrono",
            "regex https://crates.io/crates/regex",
            "url https://crates.io/crates/url",
            "uuid https://crates.io/crates/uuid",
            "base64 https://crates.io/crates/base64",
            "async-channel https://crates.io/crates/async-channel",
            "oo7 https://crates.io/crates/oo7",
            "rust-openssl https://crates.io/crates/openssl",
            "libc https://crates.io/crates/libc",
        ],
    );
    let notices = third_party_notices();
    let location = match &notices {
        Some(path) => format!("The full list of crates with their license texts is installed at {}.", util::markup_esc(&path.to_string_lossy())),
        None => "The full list of crates with their license texts ships with every package as THIRD-PARTY-NOTICES.txt.".to_string(),
    };
    d.add_legal_section(
        "Third-party licenses",
        None,
        gtk::License::Custom,
        Some(&format!(
            "{} includes open source Rust crates distributed under the MIT, Apache-2.0, BSD, ISC, Zlib, Unicode and MPL-2.0 licenses. {location}\n\nGTK 4, libadwaita, VTE, WebKitGTK and GtkSourceView are LGPL libraries and OpenSSL is Apache-2.0 licensed; they are provided by the system or the Flatpak runtime and linked dynamically, not bundled.",
            brand::APP_NAME
        )),
    );
    if let Some(uri) = notices.and_then(|p| gtk::glib::filename_to_uri(p, None).ok()) {
        d.add_link("Third-Party Licenses", &uri);
    }
    let w = app::main_window();
    d.present(w.as_ref());
}
