use std::cell::{Cell, RefCell};
use std::rc::Rc;

use adw::prelude::*;
use webkit6::prelude::*;

pub const FOCUS_THREAD_SCRIPT: &str = "(function(){var t=[].slice.call(document.querySelectorAll('details.thread[data-unresolved]'));if(!t.length)return 0;var y=window.scrollY+20;var n=t.find(function(e){return (e.closest('.item[data-bot]:not(.open)')||e).getBoundingClientRect().top+window.scrollY>y;})||t[0];if(window.pyReveal)pyReveal(n);n.open=true;n.scrollIntoView({block:'start',behavior:'smooth'});t.forEach(function(e){e.classList.remove('focus');});n.classList.add('focus');setTimeout(function(){n.classList.remove('focus');},1600);return t.length;})()";

const SCROLL_TOP: &str = "window.scrollTo(0,0)";
const SCROLL_NEWEST: &str = "(function(){var e=document.getElementById('py-latest');if(e)e.scrollIntoView({block:'start'});else window.scrollTo(0,document.body.scrollHeight);})()";
const PAGE_STATE: &str = "JSON.stringify({y:window.scrollY,open:window.pyOpen?pyOpen():[]})";

thread_local! {
    static HIDE_BOTS: crate::signal::Signal<bool> = const { crate::signal::Signal::new() };
}

fn hides_bots() -> bool {
    crate::settings::read(|s| s.conversation_hide_bots)
}

pub fn set_hide_bots(hide: bool) {
    if hides_bots() != hide {
        crate::settings::update(|s| s.conversation_hide_bots = hide);
    }
    HIDE_BOTS.with(|h| h.emit(&hide));
}

fn with_bots(html: &str, hide: bool) -> String {
    if hide {
        html.replacen("<body>", "<body class=\"hide-bots\">", 1)
    } else {
        html.to_string()
    }
}

pub struct HtmlView {
    pub view: webkit6::WebView,
    html: RefCell<String>,
    restore_y: Cell<Option<f64>>,
    open_bots: RefCell<Vec<serde_json::Value>>,
    scroll_to: Cell<Option<&'static str>>,
    loading: Cell<bool>,
    focus_pending: Cell<bool>,
    on_action: RefCell<Option<Rc<dyn Fn(String, String)>>>,
    on_link: RefCell<Option<Rc<dyn Fn(String)>>>,
}

impl HtmlView {
    pub fn new() -> Rc<Self> {
        let ucm = webkit6::UserContentManager::new();
        ucm.register_script_message_handler("app", None);
        let view = webkit6::WebView::builder().user_content_manager(&ucm).build();
        view.set_vexpand(true);
        view.set_hexpand(true);
        view.set_background_color(&gtk::gdk::RGBA::new(0.0, 0.0, 0.0, 0.0));
        if let Some(settings) = webkit6::prelude::WebViewExt::settings(&view) {
            settings.set_enable_developer_extras(crate::brand::env_var("DEBUG").is_some());
            settings.set_enable_back_forward_navigation_gestures(false);
        }
        view.set_zoom_level(crate::text_zoom::scale());
        let weak = view.downgrade();
        crate::text_zoom::on_change(move |z| match weak.upgrade() {
            Some(v) => {
                v.set_zoom_level(*z);
                true
            }
            None => false,
        });
        let me = Rc::new(HtmlView {
            view,
            html: RefCell::new(String::new()),
            restore_y: Cell::new(None),
            open_bots: RefCell::new(vec![]),
            scroll_to: Cell::new(None),
            loading: Cell::new(false),
            focus_pending: Cell::new(false),
            on_action: RefCell::new(None),
            on_link: RefCell::new(None),
        });

        let weak = Rc::downgrade(&me);
        ucm.connect_script_message_received(Some("app"), move |_, value| {
            let Some(me) = weak.upgrade() else { return };
            let text = value.to_str().to_string();
            let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) else { return };
            let t = v.get("type").and_then(|x| x.as_str()).unwrap_or("").to_string();
            let id = v.get("id").and_then(|x| x.as_str()).unwrap_or("").to_string();
            if t == "hideBots" {
                set_hide_bots(id == "1");
                return;
            }
            if !matches!(t.as_str(), "reply" | "resolve" | "unresolve" | "file") {
                return;
            }
            let f = me.on_action.borrow().clone();
            if let Some(f) = f {
                f(t, id);
            }
        });

        let weak = Rc::downgrade(&me);
        me.view.connect_decide_policy(move |_, decision, kind| {
            let Some(me) = weak.upgrade() else { return false };
            if kind == webkit6::PolicyDecisionType::NavigationAction || kind == webkit6::PolicyDecisionType::NewWindowAction {
                if let Some(nav) = decision.downcast_ref::<webkit6::NavigationPolicyDecision>() {
                    if let Some(action) = nav.navigation_action() {
                        let ty = action.navigation_type();
                        let uri = action.request().and_then(|r| r.uri()).map(|u| u.to_string()).unwrap_or_default();
                        if ty == webkit6::NavigationType::Reload || ty == webkit6::NavigationType::BackForward {
                            decision.ignore();
                            return true;
                        }
                        if ty == webkit6::NavigationType::LinkClicked || kind == webkit6::PolicyDecisionType::NewWindowAction {
                            decision.ignore();
                            let f = me.on_link.borrow().clone();
                            match f {
                                Some(f) => f(uri),
                                None => crate::util::open_url(&uri),
                            }
                            return true;
                        }
                    }
                }
            }
            false
        });

        let weak = Rc::downgrade(&me);
        me.view.connect_load_changed(move |view, event| {
            let Some(me) = weak.upgrade() else { return };
            if event != webkit6::LoadEvent::Finished {
                return;
            }
            let open = std::mem::take(&mut *me.open_bots.borrow_mut());
            if !open.is_empty() && hides_bots() {
                me.eval(&format!("window.pyBots&&pyBots(true,{})", serde_json::Value::Array(open)));
            }
            let restore = me.restore_y.take();
            if let Some(script) = me.scroll_to.take() {
                me.eval(script);
            } else if let Some(y) = restore {
                view.evaluate_javascript(&format!("window.scrollTo(0, {y})"), None, None, None::<&gtk::gio::Cancellable>, |_| {});
            }
            me.loading.set(false);
            if me.focus_pending.replace(false) {
                view.evaluate_javascript(FOCUS_THREAD_SCRIPT, None, None, None::<&gtk::gio::Cancellable>, |_| {});
            }
        });
        let weak = Rc::downgrade(&me);
        HIDE_BOTS.with(|h| {
            h.connect(move |hide| match weak.upgrade() {
                Some(me) => {
                    me.eval(&format!("window.pyBots&&pyHides()!=={hide}&&pyBots({hide})"));
                    true
                }
                None => false,
            })
        });
        me
    }

    fn eval(&self, script: &str) {
        self.view.evaluate_javascript(script, None, None, None::<&gtk::gio::Cancellable>, |_| {});
    }

    pub fn on_action(&self, f: impl Fn(String, String) + 'static) {
        *self.on_action.borrow_mut() = Some(Rc::new(f));
    }

    pub fn on_link(&self, f: impl Fn(String) + 'static) {
        *self.on_link.borrow_mut() = Some(Rc::new(f));
    }

    pub fn set_html(self: &Rc<Self>, html: &str) {
        if *self.html.borrow() == html {
            return;
        }
        let first = self.html.borrow().is_empty();
        *self.html.borrow_mut() = html.to_string();
        self.loading.set(true);
        if first {
            self.view.load_html(&with_bots(html, hides_bots()), Some("https://github.com/"));
            return;
        }
        let weak = Rc::downgrade(self);
        self.view.evaluate_javascript(PAGE_STATE, None, None, None::<&gtk::gio::Cancellable>, move |res| {
            let Some(me) = weak.upgrade() else { return };
            let state = res.ok().and_then(|v| serde_json::from_str::<serde_json::Value>(&v.to_str()).ok()).unwrap_or_default();
            if let Some(y) = state["y"].as_f64() {
                me.restore_y.set(Some(y));
            }
            *me.open_bots.borrow_mut() = state["open"].as_array().cloned().unwrap_or_default();
            let html = with_bots(&me.html.borrow(), hides_bots());
            me.view.load_html(&html, Some("https://github.com/"));
        });
    }

    pub fn scroll_to_newest_after_load(&self) {
        self.scroll_to.set(Some(SCROLL_NEWEST));
    }

    pub fn scroll_to_top_after_load(&self) {
        self.scroll_to.set(Some(SCROLL_TOP));
    }

    pub fn focus_next_unresolved(&self) {
        if self.loading.get() || self.html.borrow().is_empty() {
            self.focus_pending.set(true);
            return;
        }
        self.view.evaluate_javascript(FOCUS_THREAD_SCRIPT, None, None, None::<&gtk::gio::Cancellable>, |_| {});
    }
}
