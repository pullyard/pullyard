use std::cell::RefCell;
use std::os::unix::fs::{symlink, DirBuilderExt};
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};

use adw::prelude::*;
use gtk::{gio, glib};

use crate::api::models::*;
use crate::app::{self, App, IssueFilter, PrFilter, Section};
use crate::ci_fix::{self, Details, Failure};
use crate::sidebar_layout::SidebarLayout;
use crate::ui::pr::model::{Change, PrModel, PrTab};
use crate::{jira, rt};

const APPEAR_LIMIT: Duration = Duration::from_secs(10);
const DRAW_LIMIT: Duration = Duration::from_secs(4);
const JIRA_SITE: &str = "https://acme.atlassian.net";
const JIRA_NAME: &str = "Acme";
const JIRA_KEY: &str = "WEB-42";
const TOUR_RENAMED: &str = "My open work";

thread_local! {
    static DIR: RefCell<Option<PathBuf>> = const { RefCell::new(None) };
    static JIRA: RefCell<Option<Result<PathBuf, String>>> = const { RefCell::new(None) };
}

pub fn set_dir(dir: PathBuf) {
    DIR.with(|d| *d.borrow_mut() = Some(dir));
    if let Some(file) = crate::brand::env_var("TOUR_JIRA") {
        JIRA.with(|j| *j.borrow_mut() = Some(prepare_jira(&file)));
    }
}

fn prepare_jira(file: &str) -> Result<PathBuf, String> {
    let json = std::fs::read_to_string(file).map_err(|e| format!("{file}: {e}"))?;
    if !serde_json::from_str::<serde_json::Value>(&json).is_ok_and(|v| v.is_object()) {
        return Err(format!("{file} is not a JSON object"));
    }
    let config = private_config().map_err(|e| format!("could not make a private settings folder: {e}"))?;
    jira::set_fixture(&json);
    Ok(config)
}

fn private_config() -> std::io::Result<PathBuf> {
    let var = |name: &str| std::env::var_os(name).filter(|v| !v.is_empty()).map(PathBuf::from);
    let real = var("XDG_CONFIG_HOME").or_else(|| var("HOME").map(|h| h.join(".config")));
    let private = std::env::temp_dir().join(format!("{}-tour-{}", crate::brand::BIN_NAME, uuid::Uuid::new_v4()));
    std::fs::DirBuilder::new().mode(0o700).create(&private)?;
    for entry in real.and_then(|r| std::fs::read_dir(r).ok()).into_iter().flatten().flatten() {
        if entry.file_name() != crate::brand::BIN_NAME {
            symlink(entry.path(), private.join(entry.file_name()))?;
        }
    }
    std::env::set_var("XDG_CONFIG_HOME", &private);
    Ok(private)
}

pub(crate) fn keyring_reachable() -> bool {
    if crate::util::is_flatpak() {
        return true;
    }
    let Ok(bus) = gio::bus_get_sync(gio::BusType::Session, gio::Cancellable::NONE) else { return false };
    ["ListNames", "ListActivatableNames"].iter().any(|method| {
        bus.call_sync(Some("org.freedesktop.DBus"), "/org/freedesktop/DBus", "org.freedesktop.DBus", method, None, None, gio::DBusCallFlags::NONE, 2000, gio::Cancellable::NONE)
            .ok()
            .and_then(|reply| reply.get::<(Vec<String>,)>())
            .is_none_or(|(names,)| names.iter().any(|n| n == "org.freedesktop.secrets"))
    })
}

fn finish(code: i32) {
    if let Some(Ok(config)) = JIRA.with(|j| j.borrow_mut().take()) {
        let _ = std::fs::remove_dir_all(config);
    }
    app::finish_smoke(code);
}

pub fn active() -> bool {
    DIR.with(|d| d.borrow().is_some())
}

fn dir() -> Option<PathBuf> {
    DIR.with(|d| d.borrow().clone())
}

async fn shoot(name: &str) -> bool {
    let started = Instant::now();
    loop {
        let last = started.elapsed() > DRAW_LIMIT;
        if capture(name, last) {
            return true;
        }
        if last {
            eprintln!("tour: {name}: nothing to draw");
            return false;
        }
        rt::sleep(Duration::from_millis(23)).await;
    }
}

fn capture(name: &str, incomplete: bool) -> bool {
    let Some(dir) = dir() else { return true };
    let Some(window) = app::main_window() else { return false };
    let (w, h) = (window.width(), window.height());
    if w <= 0 || h <= 0 {
        return false;
    }
    let paintable = gtk::WidgetPaintable::new(Some(&window));
    let snapshot = gtk::Snapshot::new();
    paintable.snapshot(&snapshot, w as f64, h as f64);
    let Some(content) = snapshot.to_node() else { return false };
    let snapshot = gtk::Snapshot::new();
    snapshot.append_node(&content);
    if !crate::tour_lists::draw_popovers(&window, &snapshot) && !incomplete {
        return false;
    }
    let Some(node) = snapshot.to_node() else { return false };
    let Some(renderer) = window.renderer() else { return false };
    let texture = renderer.render_texture(&node, Some(&gtk::graphene::Rect::new(0.0, 0.0, w as f32, h as f32)));
    let _ = std::fs::create_dir_all(&dir);
    let path = dir.join(format!("{name}.png"));
    match texture.save_to_png(&path) {
        Ok(()) => println!("tour: {}", path.display()),
        Err(e) => eprintln!("tour: {name}: {e}"),
    }
    if crate::brand::env_var("TOUR_X11").is_some() {
        let x11 = dir.join(format!("{name}-x11.png"));
        let _ = std::process::Command::new("import").arg("-window").arg("root").arg(&x11).status();
    }
    true
}

pub fn close_dialog() {
    if let Some(w) = app::main_window().and_then(|w| w.downcast::<adw::ApplicationWindow>().ok()) {
        if let Some(d) = w.visible_dialog() {
            d.force_close();
        }
    }
}

pub(crate) fn item_ref(var: &str, number: u32) -> ItemRef {
    let spec = crate::brand::env_var(var).unwrap_or_else(|| format!("{}#{number}", crate::demo::repo().unwrap_or_else(|| "migueldeicaza/SwiftTerm".into())));
    let (repo, number) = spec.split_once('#').unwrap_or((spec.as_str(), "1"));
    let (owner, name) = repo.split_once('/').unwrap_or(("octocat", "Hello-World"));
    ItemRef { repo: RepoRef::new(owner, name), number: number.parse().unwrap_or(1) }
}

enum Step {
    Wait(u64),
    Act(Box<dyn FnOnce()>),
    Until(&'static str, Box<dyn Fn() -> bool>),
    Shot(&'static str),
}

pub(crate) struct Plan {
    steps: Vec<Step>,
}

impl Plan {
    pub(crate) fn wait(&mut self, ms: u64) -> &mut Self {
        self.steps.push(Step::Wait(ms));
        self
    }

    pub(crate) fn act(&mut self, f: impl FnOnce() + 'static) -> &mut Self {
        self.steps.push(Step::Act(Box::new(f)));
        self
    }

    pub(crate) fn until(&mut self, what: &'static str, ready: impl Fn() -> bool + 'static) -> &mut Self {
        self.steps.push(Step::Until(what, Box::new(ready)));
        self
    }

    pub(crate) fn shot(&mut self, name: &'static str) -> &mut Self {
        self.steps.push(Step::Shot(name));
        self
    }

    async fn play(self) -> bool {
        let mut complete = true;
        let mut missing: Option<&'static str> = None;
        for step in self.steps {
            match step {
                Step::Wait(ms) => rt::sleep(Duration::from_millis(ms)).await,
                Step::Act(f) => f(),
                Step::Until(what, ready) => {
                    let started = Instant::now();
                    while !ready() {
                        if started.elapsed() > APPEAR_LIMIT {
                            missing = Some(what);
                            break;
                        }
                        rt::sleep(Duration::from_millis(100)).await;
                    }
                }
                Step::Shot(name) => match missing.take() {
                    Some(what) => {
                        eprintln!("tour: {name}: {what} did not appear within {} s", APPEAR_LIMIT.as_secs());
                        shoot(&format!("{name}-failed")).await;
                        complete = false;
                    }
                    None => complete &= shoot(name).await,
                },
            }
        }
        complete
    }
}

pub(crate) fn find(within: &gtk::Widget, test: &dyn Fn(&gtk::Widget) -> bool) -> Option<gtk::Widget> {
    if !within.is_mapped() {
        return None;
    }
    if test(within) {
        return Some(within.clone());
    }
    let mut child = within.first_child();
    while let Some(c) = child {
        if let Some(found) = find(&c, test) {
            return Some(found);
        }
        child = c.next_sibling();
    }
    None
}

pub(crate) fn shows(within: &gtk::Widget, text: &str) -> bool {
    find(within, &|w| w.downcast_ref::<gtk::Label>().is_some_and(|l| l.text().contains(text))).is_some()
}

fn has_class(within: &gtk::Widget, class: &str) -> bool {
    find(within, &|w| w.has_css_class(class)).is_some()
}

fn jira_page(key: &str) -> Option<gtk::Widget> {
    let window = app::main_window()?.downcast::<adw::ApplicationWindow>().ok()?;
    let nav = window.visible_dialog()?.child().and_downcast::<adw::NavigationView>()?;
    nav.visible_page().filter(|p| p.title().as_str() == key).map(|p| p.upcast())
}

pub fn jira_page_shows(key: &str, text: &str) -> bool {
    jira_page(key).is_some_and(|p| shows(&p, text))
}

fn jira_tab() -> Option<Rc<crate::ui::jira::JiraTab>> {
    let tab = crate::ui::jira::last();
    if tab.is_none() {
        eprintln!("tour: the Jira tab is not open");
    }
    tab
}

fn connect_jira(m: Rc<PrModel>) {
    if keyring_reachable() {
        eprintln!("tour: a keyring is reachable, so the demo Jira connection was not added. Run the tour under dbus-run-session on a machine without a Secret Service.");
        return;
    }
    rt::spawn_local(async move {
        if let Err(e) = jira::add(JIRA_NAME, "acme.atlassian.net", crate::demo::EMAIL, "demo").await {
            eprintln!("tour: could not add the demo Jira connection: {}", e.message);
            return;
        }
        let url = m.pr.borrow().as_ref().map(|p| p.url.clone()).unwrap_or_default();
        jira::link(&url, JIRA_KEY);
        m.emit(Change::Pr);
        m.set_tab(PrTab::Jira);
    });
}

fn disconnect_jira(m: &PrModel) {
    let url = m.pr.borrow().as_ref().map(|p| p.url.clone()).unwrap_or_default();
    jira::unlink(&url, JIRA_KEY);
    for c in jira::connections().iter().filter(|c| c.name == JIRA_NAME) {
        jira::remove(&c.id);
    }
    m.emit(Change::Pr);
    m.set_tab(PrTab::Conversation);
}

fn open_jira_item(key: &str) {
    if let Some(t) = jira_tab() {
        t.open_item(jira::placeholder(&jira::LinkTarget { site: JIRA_SITE.into(), key: key.into() }));
    }
}

fn open_jira_link(url: &str) {
    if let Some(t) = jira_tab() {
        t.open_link(url);
    }
}

fn click_jira_row(page: &str, key: &str) {
    let name = format!("jira:row:{JIRA_SITE}/browse/{key}");
    match jira_page(page).and_then(|p| find(&p, &|w| w.widget_name().as_str() == name)).and_downcast::<gtk::Button>() {
        Some(row) => row.emit_clicked(),
        None => eprintln!("tour: {page} has no row for {key}"),
    }
}

fn jira_screens(p: &mut Plan, model: impl Fn() -> Option<Rc<PrModel>> + Clone + 'static) {
    let m = model.clone();
    p.act(move || {
        if let Some(m) = m() {
            connect_jira(m);
        }
    })
    .until("the card of WEB-42", || crate::ui::jira::last().is_some_and(|t| shows(t.widget.upcast_ref(), "Linked work items")))
    .wait(1200)
    .shot("06j-jira-card");
    p.act(|| open_jira_item(JIRA_KEY))
        .until("WEB-42 with its subtasks and links", || jira_page_shows(JIRA_KEY, "1 of 2 done") && jira_page_shows(JIRA_KEY, "Linked work items"))
        .wait(1200)
        .shot("06k-jira-item");
    p.act(|| click_jira_row(JIRA_KEY, "WEB-43"))
        .until("WEB-43 with its parent", || jira_page("WEB-43").is_some_and(|p| has_class(&p, "jira-chip") && has_class(&p, "jira-parent")))
        .wait(1200)
        .shot("06l-jira-subtask")
        .act(close_dialog)
        .wait(800);
    p.act(|| open_jira_item("WEB-50"))
        .until("WEB-50", || jira_page("WEB-50").is_some_and(|p| has_class(&p, "jira-chip")))
        .wait(1200)
        .shot("06m-jira-empty")
        .act(close_dialog)
        .wait(800);
    p.act(|| open_jira_link("https://acme.atlassian.net/browse/WEB-60"))
        .until("the error of WEB-60", || jira_page_shows("WEB-60", "Jira isn’t responding properly") && jira_page_shows("WEB-60", "Try again"))
        .wait(1200)
        .shot("06n-jira-failed")
        .act(close_dialog)
        .wait(800);
    p.act(|| open_jira_link("https://other.atlassian.net/browse/X1-2"))
        .until("the no access view of X1-2", || jira_page_shows("X1-2", "You don’t have access to X1-2"))
        .wait(1200)
        .shot("06o-jira-no-access")
        .act(close_dialog)
        .wait(800);
    p.act(move || {
        if let Some(m) = model() {
            disconnect_jira(&m);
        }
    })
    .wait(800);
}

fn inject_failing_checks(m: &PrModel) {
    let Ok(checks) = serde_json::from_str::<Vec<CheckContext>>(crate::fixtures::TOUR_FAILING_CHECKS) else { return };
    {
        let mut pr = m.pr.borrow_mut();
        let Some(pr) = pr.as_mut() else { return };
        let rollup = StatusRollup { state: "FAILURE".into(), contexts: Some(Nodes { nodes: checks, total_count: None }) };
        match pr.last_commit.nodes.first_mut() {
            Some(n) => n.commit.status_check_rollup = Some(rollup),
            None => pr.last_commit.nodes.push(LastCommitNode { commit: LastCommit { oid: pr.head_ref_oid.clone(), committed_date: None, status_check_rollup: Some(rollup) } }),
        }
    }
    m.emit(Change::Pr);
}

fn tour_failures(m: &PrModel) -> Vec<Failure> {
    let Some(pr) = m.pr.borrow().clone() else { return vec![] };
    ci_fix::failing(&pr)
        .iter()
        .map(|c| {
            let mut f = Failure::from_check(c);
            f.details = Details::Log(ci_fix::excerpt(crate::fixtures::CI_LOG));
            f.annotations = vec![CheckAnnotation {
                path: "Tests/SwiftTermTests/SearchTests.swift".into(),
                start_line: Some(42),
                end_line: Some(42),
                annotation_level: Some("failure".into()),
                title: Some("SearchTests.testStaleResultsAreDropped".into()),
                message: "XCTAssertEqual failed: (\"2\") is not equal to (\"1\")".into(),
            }];
            f
        })
        .collect()
}

fn custom_sidebar() -> SidebarLayout {
    SidebarLayout::from_value(&serde_json::json!({
        "names": { "prs/mine": TOUR_RENAMED },
        "hidden": ["prs/mentioned"],
        "groupOrder": ["code", "prs", "issues"],
        "collapsed": { "issues": false },
    }))
}

pub fn run(_app: Rc<App>) {
    let r = item_ref("TOUR_PR", 753);
    let issue = item_ref("TOUR_ISSUE", 757);
    let repo = r.repo.clone();
    let mut p = Plan { steps: vec![] };
    p.wait(9000).shot("01-review-requests");
    p.act(|| app::set_section(Section::Prs(PrFilter::Mine))).wait(4000).shot("02-created-by-me");
    let rr = r.clone();
    p.act(|| app::set_section(Section::Prs(PrFilter::ReviewRequested))).wait(3000);
    p.act(move || app::select(Some(Route::Pr(rr)))).wait(9000).shot("03-pr-conversation");
    p.act(|| {
        if let Some(r) = app::visible_route() {
            crate::ui::item_row::copy_short_link(&r);
        }
    })
    .wait(600)
    .shot("03-pr-short-link")
    .wait(2000);
    let model = move || app::pr_model(&r);
    let m = model.clone();
    p.act(move || {
        if let Some(m) = m() {
            m.set_tab(PrTab::Files);
        }
    })
    .wait(7000)
    .shot("04-pr-files");
    let m = model.clone();
    p.act(move || {
        let Some(m) = m() else { return };
        let Some(oid) = m.pr.borrow().as_ref().map(|p| p.head_ref_oid.clone()) else { return };
        let file = m.files.borrow().iter().filter(|f| f.status != "removed").max_by_key(|f| f.additions + f.deletions).map(|f| f.id.clone());
        if let Some(path) = file {
            crate::ui::repos::open_blame(m.r.repo.clone(), oid, path);
        }
    })
    .wait(8000)
    .shot("04b-pr-diff-blame")
    .act(app::back)
    .wait(1500);
    let m = model.clone();
    p.act(move || {
        if let Some(m) = m() {
            m.set_tab(PrTab::Commits);
        }
    })
    .wait(4000)
    .shot("05-pr-commits");
    let m = model.clone();
    p.act(move || {
        if let Some(m) = m() {
            m.set_tab(PrTab::Checks);
        }
    })
    .wait(4000)
    .shot("06-pr-checks");
    let m = model.clone();
    p.act(move || {
        if let Some(m) = m() {
            crate::settings::update(|s| {
                s.stack_view = "list".into();
                s.stack_support_asked = false;
            });
            crate::smoke::inject_stack(&m, 8);
            m.set_tab(PrTab::Stack);
        }
    })
    .wait(2500)
    .shot("06b-pr-stack-list");
    p.act(|| {
        if let Some(t) = crate::ui::pr::stack_tab::last() {
            t.set_graph(true);
        }
    })
    .wait(2000)
    .shot("06c-stack-support")
    .act(close_dialog)
    .wait(1200)
    .shot("06d-pr-stack-graph");
    let m = model.clone();
    p.act(move || {
        let (Some(m), Some(t)) = (m(), crate::ui::pr::stack_tab::last()) else { return };
        let n = t.current();
        crate::stack::notes::commit(
            &m.stack_note_key(n),
            &[
                crate::stack::notes::StackNote::new(crate::stack::notes::NoteKind::Decision, "Merge the API client first, then rebase the screens."),
                crate::stack::notes::StackNote::new(crate::stack::notes::NoteKind::Question, "Do we still need the debounce once stale requests are cancelled?"),
            ],
        );
        t.show_notes(Some(n));
    })
    .wait(1500)
    .shot("06e-pr-stack-notes");
    p.act(|| {
        if let Some(t) = crate::ui::pr::stack_tab::last() {
            t.show_notes(None);
            if let Some(c) = t.canvas() {
                c.fit();
            }
        }
    })
    .wait(1500)
    .shot("06f-pr-stack-fit");
    p.act(|| {
        if let Some(t) = crate::ui::pr::stack_tab::last() {
            t.set_graph(false);
        }
        crate::text_zoom::zoom_in();
        crate::text_zoom::zoom_in();
    })
    .wait(1500)
    .shot("06g-text-zoom-120")
    .act(crate::text_zoom::reset)
    .wait(800);
    let jira_ready = match JIRA.with(|j| j.borrow().clone()) {
        Some(Ok(_)) => {
            jira_screens(&mut p, model.clone());
            true
        }
        Some(Err(e)) => {
            eprintln!("tour: no Jira screens: {e}");
            false
        }
        None => true,
    };
    let m = model.clone();
    p.act(move || {
        if let Some(m) = m() {
            m.set_tab(PrTab::Conversation);
            crate::ui::pr::sheets::review(m);
        }
    })
    .wait(2500)
    .shot("07-review-sheet")
    .act(close_dialog);
    let m = model.clone();
    p.wait(800)
        .act(move || {
            if let Some(m) = m() {
                crate::ui::pr::sheets::merge(m);
            }
        })
        .wait(2500)
        .shot("08-merge-sheet")
        .act(close_dialog);
    let m = model.clone();
    p.wait(800)
        .act(move || {
            if let Some(m) = m() {
                crate::ui::fix_claude::show(m);
            }
        })
        .wait(2500)
        .shot("09-fix-with-claude")
        .act(close_dialog);
    let m = model.clone();
    p.wait(800)
        .act(move || {
            if let Some(m) = m() {
                inject_failing_checks(&m);
            }
        })
        .wait(1500)
        .shot("09b-ci-failing-banner");
    let m = model.clone();
    p.act(move || {
        if let Some(m) = m() {
            m.set_tab(PrTab::Checks);
        }
    })
    .wait(2000)
    .shot("09c-ci-checks");
    let m = model.clone();
    p.act(move || {
        if let Some(m) = m() {
            let failures = tour_failures(&m);
            crate::ui::fix_claude::show_ci_prefetched(m, failures);
        }
    })
    .wait(2500)
    .shot("09d-fix-ci-with-claude")
    .act(close_dialog);
    let m = model.clone();
    p.wait(800).act(move || {
        if let Some(m) = m() {
            m.set_tab(PrTab::Conversation);
        }
    });
    p.wait(800).act(|| app::set_section(Section::Issues(IssueFilter::Mine))).wait(5000).shot("10-issues");
    p.act(move || app::select(Some(Route::Issue(issue)))).wait(7000).shot("11-issue");
    p.act(|| app::set_section(Section::Notifications)).wait(5000).shot("12-notifications");
    p.act(|| app::set_section(Section::Repos)).wait(5000).shot("13-repos");
    let rp = repo.clone();
    p.act(move || app::select(Some(Route::Repo(rp)))).wait(8000).shot("14-repo");
    p.act(|| crate::ui::repos::show_blame(crate::brand::env_var("TOUR_BLAME_PATH").unwrap_or_else(|| "Package.swift".into()), None)).wait(7000).shot("14-repo-blame");
    p.act(|| app::set_section(Section::Projects)).wait(5000).shot("15-projects");
    p.act(|| app::set_section(Section::Stacks)).wait(5000).act(crate::ui::stacks::open_first).wait(4000).shot("15b-stacks");
    p.act(|| app::set_section(Section::Claude)).wait(4000).shot("16-claude");
    p.act(|| {
        let ws = app::get().claude.clone();
        let folder = crate::demo::folder().unwrap_or_else(|| "/tmp".into());
        let prompt = crate::brand::env_var("TOUR_PROMPT");
        let tab = ws.new_session(&folder, prompt, Some("Cancel stale searches".into()), None, Some(crate::claude::TabKind::Chat));
        let script = crate::brand::env_var("TOUR_CHAT").and_then(|p| std::fs::read_to_string(p).ok());
        let chat = tab.chat.clone();
        glib::timeout_add_local_once(Duration::from_millis(1500), move || {
            let Some(chat) = chat else { return };
            match &script {
                Some(text) => text.lines().for_each(|line| chat.feed(line)),
                None => crate::fixtures::CHAT_STREAM.iter().for_each(|line| chat.feed(line)),
            }
        });
    })
    .wait(5000)
    .shot("16-claude-chat");
    p.act(crate::ui::settings::show).wait(2500).shot("17-preferences").act(close_dialog);
    let before = crate::settings::read(|s| (s.sidebar.clone(), s.sidebar_rail));
    p.wait(800)
        .act(|| {
            app::set_section(Section::Prs(PrFilter::ReviewRequested));
            crate::ui::sidebar::preview(custom_sidebar(), false);
        })
        .until("the customised sidebar", || app::main_window().is_some_and(|w| shows(w.upcast_ref(), TOUR_RENAMED)))
        .wait(2500)
        .shot("19a-sidebar-custom");
    p.act(crate::ui::sidebar_customize::show).wait(1500).shot("19b-sidebar-customize").act(close_dialog).wait(600);
    p.act(|| crate::ui::sidebar::preview(custom_sidebar(), true))
        .until("the collapsed sidebar", || app::main_window().is_some_and(|w| has_class(w.upcast_ref(), "sy-rail-separator")))
        .wait(1200)
        .shot("19c-sidebar-rail")
        .act(move || {
            crate::ui::sidebar::set_rail(before.1);
            crate::ui::sidebar::edit(|l| *l = before.0);
        })
        .wait(600);
    crate::tour_lists::plan(&mut p);
    if JIRA.with(|j| matches!(*j.borrow(), Some(Ok(_)))) {
        crate::tour_jira::plan(&mut p);
    }
    crate::tour_agents::plan(&mut p);
    p.act(app::set_smoke_logged_out).wait(2000).shot("18-login");
    p.act(|| crate::ui::login::select_provider(crate::git_accounts::GitProvider::Gitlab)).wait(800).shot("18b-login-gitlab");
    p.act(|| crate::ui::login::select_provider(crate::git_accounts::GitProvider::Bitbucket)).wait(800).shot("18c-login-bitbucket");
    p.wait(1000);
    rt::spawn_local(async move {
        let complete = p.play().await;
        println!("tour: done");
        finish(if complete && jira_ready { 0 } else { 1 });
    });
    glib::timeout_add_local_once(Duration::from_secs(420), || {
        eprintln!("tour: timed out");
        finish(3);
    });
}
