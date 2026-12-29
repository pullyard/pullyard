use std::rc::Rc;

use adw::prelude::*;
use chrono::{Duration, Utc};
use gtk::{gdk, graphene};
use serde_json::json;

use crate::all_prs::{summary, PrAuthor};
use crate::api::models::{PrDetailResponse, PullRequestDetail, Route, SearchItem};
use crate::app::{self, PrFilter, Section};
use crate::conversation_html::{self, Look};
use crate::fix_destination::Place;
use crate::tour::{self, Plan};
use crate::ui::pr::model::{Change, PrModel, PrTab};
use crate::ui::{all_prs, html, lists, settings as preferences, whats_new as news};
use crate::whats_new::{Group, Item, Kind, Release};

const MERGE_ROW: &str = "ready to merge";

fn window() -> Option<gtk::Widget> {
    app::main_window().map(|w| w.upcast())
}

fn sees(texts: &'static [&'static str]) -> impl Fn() -> bool {
    move || window().is_some_and(|w| texts.iter().all(|t| tour::shows(&w, t)))
}

fn popovers(within: &gtk::Widget, found: &mut Vec<gtk::Popover>) {
    let mut child = within.first_child();
    while let Some(c) = child {
        if c.is_mapped() {
            if let Some(p) = c.downcast_ref::<gtk::Popover>() {
                found.push(p.clone());
            }
            popovers(&c, found);
        }
        child = c.next_sibling();
    }
}

pub(crate) fn draw_popovers(window: &gtk::Window, snapshot: &gtk::Snapshot) -> bool {
    let mut open = vec![];
    popovers(window.upcast_ref(), &mut open);
    let (left, top) = window.surface_transform();
    let mut complete = true;
    for p in open {
        let Some(popup) = p.surface().and_downcast::<gdk::Popup>() else { continue };
        let (x, y) = p.surface_transform();
        let at = graphene::Point::new((popup.position_x() as f64 + x - left) as f32, (popup.position_y() as f64 + y - top) as f32);
        let own = gtk::Snapshot::new();
        gtk::WidgetPaintable::new(Some(&p)).snapshot(&own, p.width() as f64, p.height() as f64);
        let Some(node) = own.to_node() else {
            complete = false;
            continue;
        };
        snapshot.save();
        snapshot.translate(&at);
        snapshot.append_node(&node);
        snapshot.restore();
    }
    complete
}

pub(crate) fn projects() -> all_prs::Fixture {
    let repos = [("acme/web", 3), ("acme/api", 5), ("acme/design-system", 0), ("northwind/web", 2), ("sam-lee/dotfiles", 0)];
    all_prs::Fixture {
        repos: repos.iter().map(|(name, open)| summary(name, *open, false)).collect(),
        organizations: vec!["acme".into(), "northwind".into()],
        authors: ["sam-lee", "sam-lee", "kim-park", "dependabot[bot]"].iter().map(|l| PrAuthor::new(l, None)).collect(),
        counts: vec![("acme/web".into(), 3), ("acme/api".into(), 5), ("northwind/web".into(), 3)],
    }
}

pub(crate) fn pulls() -> Vec<SearchItem> {
    let rows = [
        (12, "Search screen keeps its filters", "sam-lee", Some("APPROVED"), "SUCCESS", false),
        (25, "Cancel stale requests", "kim-park", Some("REVIEW_REQUIRED"), "PENDING", false),
        (31, "Bump the image library", "dependabot[bot]", None, "FAILURE", true),
    ];
    let items = rows.map(|(number, title, author, review, checks, draft)| {
        json!({
            "__typename": "PullRequest", "number": number, "title": title, "url": format!("https://github.com/acme/web/pull/{number}"),
            "prState": "OPEN", "isDraft": draft, "createdAt": Utc::now() - Duration::days(3), "updatedAt": Utc::now() - Duration::minutes(number),
            "author": { "login": author }, "repository": { "nameWithOwner": "acme/web" }, "reviewDecision": review,
            "additions": number * 3, "deletions": number, "comments": { "totalCount": 0 },
            "commits": { "nodes": [ { "commit": { "statusCheckRollup": { "state": checks } } } ] }
        })
    });
    items.into_iter().filter_map(|v| serde_json::from_value(v).map_err(|e| eprintln!("tour: pull request fixture: {e}")).ok()).collect()
}

fn conversation() -> Option<PullRequestDetail> {
    let start = Utc::now() - Duration::hours(9);
    let item = |kind: &str, id: &str, login: &str, hour: i64, body: &str, state: Option<&str>| {
        json!({ "__typename": kind, "id": id, "author": { "login": login }, "createdAt": start + Duration::hours(hour), "body": body, "bodyHTML": format!("<p>{body}</p>"), "state": state, "url": "https://github.com/acme/web/pull/128" })
    };
    let thread = |id: &str, review: &str, comments: &[(&str, &str)]| {
        let comments: Vec<_> = comments
            .iter()
            .enumerate()
            .map(|(i, (login, body))| {
                json!({ "id": format!("{id}-{i}"), "author": { "login": login }, "body": body, "bodyHTML": format!("<p>{body}</p>"), "createdAt": start + Duration::hours(4 + i as i64), "diffHunk": null, "pullRequestReview": { "id": review } })
            })
            .collect();
        json!({ "id": id, "isResolved": false, "isOutdated": false, "path": "src/session/store.ts", "line": 48, "originalLine": 48, "diffSide": "RIGHT", "viewerCanResolve": true, "viewerCanUnresolve": false, "viewerCanReply": true, "comments": { "nodes": comments } })
    };
    let mut detail: serde_json::Value = serde_json::from_str(crate::fixtures::PR_DETAIL).ok()?;
    let pr = detail.pointer_mut("/repository/pullRequest")?;
    pr["number"] = json!(128);
    pr["title"] = json!("Keep the session when the network drops");
    pr["author"] = json!({ "login": "alex-rivera" });
    pr["createdAt"] = json!(start);
    pr["bodyHTML"] = json!("<p>Retries the refresh once and keeps the last good token.</p>");
    pr["timelineItems"] = json!({ "totalCount": 5, "nodes": [
        item("IssueComment", "c1", "codecov[bot]", 1, "Coverage is 86.2%, up 0.4% from main.", None),
        item("PullRequestReview", "r1", "coderabbitai", 2, "Two suggestions on the retry path.", Some("COMMENTED")),
        item("PullRequestReview", "r2", "copilot-pull-request-reviewer", 3, "One question about the timeout.", Some("COMMENTED")),
        item("IssueComment", "c2", "sam-lee", 6, "Tested on a slow connection, works well.", None),
        item("PullRequestReview", "r3", "kim-park", 8, "Good to go.", Some("APPROVED")),
    ] });
    pr["reviewThreads"] = json!({ "nodes": [
        thread("t1", "r1", &[("coderabbitai", "This can retry forever.")]),
        thread("t2", "r2", &[("copilot-pull-request-reviewer", "Is 30 seconds enough here?"), ("alex-rivera", "Yes, the server closes after 20.")]),
    ] });
    let response: PrDetailResponse = serde_json::from_value(detail).map_err(|e| eprintln!("tour: conversation fixture: {e}")).ok()?;
    response.repository?.pull_request
}

pub(crate) fn worktrees() -> Vec<Place> {
    let place = |path: &str, branch: Option<&str>| Place { path: path.into(), branch: branch.map(str::to_string) };
    vec![place("/home/alex/code/web-app-review", Some("feat/search-debounce")), place("/home/alex/code/web-app-hotfix", None)]
}

pub(crate) fn release() -> Release {
    let item = |headline: Option<&str>, text: &str| Item { headline: headline.map(str::to_string), text: text.to_string() };
    Release {
        version: "2.15.0".into(),
        date: Some("November 20, 2026".into()),
        title: "Pick up where you left off".into(),
        lede: "Drafts that survive a restart and a window that reopens where you were.".into(),
        groups: vec![
            Group {
                kind: Kind::New,
                title: "New".into(),
                items: vec![
                    item(Some("Drafts are kept"), "Pending review comments and replies come back after a restart."),
                    item(Some("Back to where you were"), "PullYard reopens the section and the pull request you had open."),
                    item(None, "The sidebar can be resized, and text size is a setting."),
                ],
            },
            Group { kind: Kind::Fixed, title: "Fixed".into(), items: vec![item(None, "Signing out of one account switches to the next one.")] },
        ],
    }
}

fn page(f: impl FnOnce(&all_prs::Page)) {
    match all_prs::last() {
        Some(p) => f(&p),
        None => eprintln!("tour: the All pull requests page is not open"),
    }
}

fn hide_bots(hide: bool) {
    crate::settings::preview(|s| s.conversation_hide_bots = hide);
    html::set_hide_bots(hide);
}

fn show_conversation(m: &Rc<PrModel>) {
    m.set_tab(PrTab::Conversation);
    let Some(pr) = conversation() else { return };
    *m.html.borrow_mut() = conversation_html::render_pr(&pr, Look { newest_first: true, ..Look::current() });
    m.emit(Change::Pr);
}

fn scroll_to(text: &str) {
    let Some(label) = window().and_then(|w| tour::find(&w, &|w| w.downcast_ref::<gtk::Label>().is_some_and(|l| l.text().contains(text)))) else { return };
    let Some(scroller) = label.ancestor(gtk::ScrolledWindow::static_type()).and_downcast::<gtk::ScrolledWindow>() else { return };
    let Some(at) = label.compute_point(&scroller, &graphene::Point::zero()) else { return };
    let v = scroller.vadjustment();
    v.set_value(v.value() + at.y() as f64 - scroller.height() as f64 / 2.0);
}

pub(crate) fn plan(p: &mut Plan) {
    p.act(|| {
        all_prs::begin_preview(projects(), &[]);
        app::set_section(Section::AllPrs);
    })
    .until("the project picker", || all_prs::last().is_some_and(|p| p.picker_shown()))
    .act(|| page(|p| p.hide_panels()))
    .wait(800)
    .shot("23c-all-prs-empty");
    p.act(|| {
        lists::set_preview(Some(pulls()));
        all_prs::begin_preview(projects(), &["acme/web", "acme/api", "northwind/web"]);
    })
    .until("the list of all pull requests", sees(&["3 projects", "northwind/web", "Cancel stale requests"]))
    .until("the open counts of the projects", || app::main_window().is_some_and(|w| tour::find(w.upcast_ref(), &|w| w.tooltip_text().is_some_and(|t| t == "acme/api · 5 open")).is_some()))
    .wait(800)
    .shot("23a-all-prs");
    p.act(|| page(|p| p.show_projects()))
        .until("the project picker", || all_prs::last().is_some_and(|p| p.picker_shown()) && sees(&["design-system"])())
        .wait(600)
        .shot("23b-all-prs-picker")
        .act(|| page(|p| p.hide_panels()))
        .wait(600);
    p.act(|| page(|p| p.show_authors()))
        .until("the author filter", || all_prs::last().is_some_and(|p| p.authors_shown()) && sees(&["kim-park"])())
        .wait(600)
        .shot("23d-all-prs-author")
        .act(|| {
            page(|p| p.hide_panels());
            app::set_section(Section::Prs(PrFilter::ReviewRequested));
            all_prs::end_preview();
            lists::set_preview(None);
        })
        .wait(800);

    let r = tour::item_ref("TOUR_PR", 753);
    let hidden = crate::settings::read(|s| s.conversation_hide_bots);
    let to = r.clone();
    p.act(move || {
        hide_bots(false);
        app::select(Some(Route::Pr(to)));
    })
    .wait(2000);
    let to = r.clone();
    p.act(move || {
        if let Some(m) = app::existing_pr_model(&to) {
            show_conversation(&m);
        }
    });
    let to = r.clone();
    p.until("the example conversation", move || app::existing_pr_model(&to).is_some_and(|m| m.html.borrow().contains("codecov")) && sees(&["Newest"])())
        .wait(1500)
        .shot("24c-pr-newest-first")
        .act(|| hide_bots(true))
        .wait(1500)
        .shot("24d-pr-bots-hidden")
        .act(move || {
            hide_bots(hidden);
            if let Some(m) = app::existing_pr_model(&r) {
                m.rerender_html();
            }
        });

    let r = tour::item_ref("TOUR_PR", 753);
    p.wait(800)
        .act(move || {
            if let Some(m) = app::existing_pr_model(&r) {
                crate::ui::fix_claude::show(m);
            }
        })
        .wait(2000)
        .act(crate::ui::fix_claude::preview_sessions)
        .until("the list of sessions", sees(&["Send to", "Cancel stale searches"]))
        .wait(1200)
        .shot("24a-fix-existing-session")
        .act(tour::close_dialog)
        .wait(800);
    let r = tour::item_ref("TOUR_PR", 753);
    p.act(move || {
        if let Some(m) = app::existing_pr_model(&r) {
            crate::ui::fix_claude::show(m);
        }
    })
    .wait(2000)
    .act(|| crate::ui::fix_claude::preview_worktrees(&crate::demo::folder().unwrap_or_else(|| "/tmp/web-app".into()), worktrees()))
    .until("the worktree choices", sees(&["Main checkout", "Existing worktrees", "detached HEAD"]))
    .wait(800)
    .shot("24b-fix-worktree-picker")
    .act(tour::close_dialog)
    .wait(800);

    p.act(preferences::show)
        .until("the notification settings", sees(&[MERGE_ROW]))
        .wait(800)
        .act(|| scroll_to(MERGE_ROW))
        .wait(800)
        .shot("24e-notification-settings")
        .act(tour::close_dialog)
        .wait(800);
    p.act(|| news::preview(release()))
        .until("what's new", sees(&["Drafts are kept", "4 changes", "Full changelog"]))
        .wait(800)
        .shot("25a-whats-new")
        .act(tour::close_dialog)
        .wait(800);
}
