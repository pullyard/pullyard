use std::path::PathBuf;
use std::rc::Rc;

use adw::prelude::*;

use crate::app::{self, Section};
use crate::claude::git_runner::Git;
use crate::jira::{self, BoardTab, JiraIssue};
use crate::tour::{self, Plan};
use crate::ui::jira::board::{self, Screen};
use crate::ui::jira::{edit_description, open_implement};
use crate::{rt, settings};

const NAME: &str = "Acme board";
const HOST: &str = "acme.atlassian.net";

fn screen(f: impl FnOnce(&Rc<Screen>)) {
    match board::current() {
        Some(s) => f(&s),
        None => eprintln!("tour: the Jira board is not open"),
    }
}

fn sees(texts: &'static [&'static str], hidden: &'static [&'static str]) -> impl Fn() -> bool {
    move || board::current().and_then(|s| s.widget()).is_some_and(|w| texts.iter().all(|t| tour::shows(&w, t)) && !hidden.iter().any(|t| tour::shows(&w, t)))
}

fn dialog() -> Option<gtk::Widget> {
    app::main_window()?.downcast::<adw::ApplicationWindow>().ok()?.visible_dialog().map(|d| d.upcast())
}

fn dialog_shows(texts: &'static [&'static str]) -> impl Fn() -> bool {
    move || dialog().is_some_and(|d| texts.iter().all(|t| tour::shows(&d, t)))
}

fn issue(key: &str) -> Option<JiraIssue> {
    jira::board_view().page.issues.iter().find(|i| i.key == key).cloned()
}

fn moving(key: &str) -> bool {
    issue(key).is_some_and(|i| jira::is_moving(&i.url))
}

fn field(name: &str) -> Option<gtk::MenuButton> {
    let start = format!("jira:{name}:");
    tour::find(&dialog()?, &|w| w.widget_name().starts_with(&start) && w.is_sensitive()).and_downcast()
}

fn move_to(key: &'static str, column: &'static str) {
    screen(|s| {
        if !s.move_to(key, column) {
            eprintln!("tour: {key} can’t be moved to {column}");
        }
    });
}

fn open(key: &'static str) {
    screen(|s| {
        if !s.open_key(key) {
            eprintln!("tour: {key} is not on the board");
        }
    });
}

fn connect() {
    if tour::keyring_reachable() {
        eprintln!("tour: a keyring is reachable, so the demo Jira board was not connected.");
        return;
    }
    rt::spawn_local(async {
        if let Err(e) = jira::add(NAME, HOST, crate::demo::EMAIL, "demo").await {
            eprintln!("tour: could not connect the demo Jira board: {}", e.message);
        }
    });
}

fn home() -> PathBuf {
    std::env::temp_dir().join(format!("{}-tour-jira-{}", crate::brand::BIN_NAME, std::process::id()))
}

fn prepare_project() {
    let Some(issue) = issue("WEB-46") else { return };
    let folder = home().join("web-app");
    rt::spawn_local(async move {
        let path = folder.to_string_lossy().to_string();
        let made = path.clone();
        let ready = rt::blocking(move || std::fs::create_dir_all(&folder).is_ok() && Git::shared().run(&made, &["init", "--quiet"]).ok()).await;
        if !ready {
            eprintln!("tour: could not make a project for the Jira board");
            return;
        }
        settings::update(|s| {
            s.jira_implement.folders.insert(jira::folder_key(&issue), path);
        });
        open_implement(issue);
    });
}

fn clean_up() {
    jira::hold_fixture_writes(false);
    crate::ui::jira::close_open();
    for c in jira::connections().iter().filter(|c| c.name == NAME) {
        jira::remove(&c.id);
    }
    let _ = std::fs::remove_dir_all(home());
}

pub(crate) fn plan(p: &mut Plan) {
    let before = settings::read(|s| (s.jira_board.clone(), s.jira_implement.clone()));
    p.act(|| {
        jira::set_board_tab(BoardTab::Sprint);
        app::set_section(Section::Jira);
    })
    .until("the board without a connection", sees(&["Connect Jira"], &[]))
    .wait(1800)
    .shot("20e-jira-board-empty");
    p.act(connect)
        .until("the active sprint", sees(&["Web Sprint 11"], &[]))
        .act(|| screen(|s| s.show_everyone()))
        .until("the cards of the sprint", sees(&["WEB-47", "WEB-46", "WEB-51"], &[]))
        .wait(1200)
        .shot("20a-jira-board");
    p.act(|| {
        let view = jira::board_view();
        if let (Some(id), Some(me)) = (&view.connection, &view.page.me) {
            jira::save_people(id, vec![me.id().to_string()]);
        }
        screen(|s| s.set_search("search"));
    })
    .until("only my cards about search", sees(&["WEB-42"], &["WEB-47"]))
    .wait(1000)
    .shot("20b-jira-board-filter");
    p.act(|| screen(|s| s.show_everyone())).until("everyone again", sees(&["WEB-47"], &[]));
    p.act(|| {
        jira::hold_fixture_writes(true);
        move_to("WEB-44", "In Progress");
    })
    .until("WEB-44 on its way", || moving("WEB-44"))
    .wait(1000)
    .shot("20c-jira-board-moving");
    p.act(|| jira::hold_fixture_writes(false)).until("WEB-44 at its place", || !moving("WEB-44")).act(|| move_to("WEB-45", "Done"));
    p.until("the refused move", || jira::board_view().move_error.is_some() && !moving("WEB-45")).wait(1000).shot("20d-jira-board-refused");
    p.act(jira::dismiss_move_error)
        .act(|| open("WEB-46"))
        .until("the fields of WEB-46", || field("Assignee").is_some())
        .wait(600)
        .act(|| {
            if let Some(b) = field("Assignee") {
                b.popup();
            }
        })
        .until("the people for WEB-46", || field("Assignee").and_then(|b| b.popover()).is_some_and(|p| tour::shows(p.upcast_ref(), "Mia Chen")))
        .wait(1000)
        .shot("20f-jira-fields");
    p.act(|| {
        if let Some(b) = field("Assignee") {
            b.popdown();
        }
    })
    .wait(500)
    .act(edit_description)
    .until("the description editor", dialog_shows(&["Jira formatting"]))
    .wait(1000)
    .shot("20g-jira-description")
    .act(crate::ui::jira::close_open)
    .wait(800);
    p.act(|| move_to("WEB-46", "Done"))
        .until("the required fields of WEB-46", dialog_shows(&["Resolution"]))
        .wait(1000)
        .shot("20h-jira-required")
        .act(crate::ui::jira::close_open)
        .until("WEB-46 at rest", || !moving("WEB-46"))
        .wait(600);
    p.act(|| screen(|s| s.show_tab(BoardTab::Backlog)))
        .until("the backlog", sees(&["Web Sprint 12", "WEB-52"], &[]))
        .act(|| screen(|s| s.toggle_backlog_section(Some(12))))
        .until("the folded sprint", sees(&["Web Sprint 11", "Web Sprint 12"], &["WEB-52"]))
        .wait(1000)
        .shot("20i-jira-backlog");
    p.act(|| screen(|s| s.show_tab(BoardTab::Sprint)))
        .until("the sprint again", sees(&["WEB-46"], &[]))
        .act(prepare_project)
        .until("the agent form", dialog_shows(&["Work in a new git worktree", "Reads and plans first, then asks"]))
        .wait(1200)
        .shot("20j-jira-implement");
    p.act(move || {
        clean_up();
        settings::update(|s| (s.jira_board, s.jira_implement) = before);
    })
    .wait(800);
}
