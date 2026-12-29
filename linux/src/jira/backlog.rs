use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Mutex;

use chrono::{DateTime, Local, Utc};
use reqwest::Method;
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::task::AbortHandle;

use crate::api::{ApiError, ApiResult};
use crate::rt;
use crate::signal::Signal;

use super::board::apply_changes;
use super::moves::{nothing_moving, reread, write_failed};
use super::store::{self, active_connection, cache_dir, cache_file, caches, cancellable, confirmed, is_old, read_cache, save_page, sprints_or_none, Sheet};
use super::{board_tab, board_view, client, client_for, concerns, connection, escape, failure_text, is_moving, lock_item, missing_token, path_key, publish, transition_accepted, transition_error, Board, BoardState, BoardTab, Client, Edit, JiraIssue, Moved, Operation, Paged, Sprint, StatusChange, BACKLOG_CAP, TIMED_OUT};

pub const SUBTASK_STAYS: &str = "Subtasks move with their parent.";
const SPRINTS_AT_ONCE: usize = 4;

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
pub struct Section {
    pub sprint: Option<Sprint>,
    pub issues: Vec<JiraIssue>,
    pub truncated: bool,
}

impl Section {
    pub fn sprint_id(&self) -> Option<i64> {
        self.sprint.as_ref().map(|s| s.id)
    }
}

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
pub struct Backlog {
    pub sections: Vec<Section>,
    pub by_sprint: bool,
    pub missing: bool,
    pub fetched_at: Option<DateTime<Utc>>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum BacklogState {
    Board(BoardState),
    Loading,
    Failed(String),
    Missing,
    Ready,
}

#[derive(Clone, Debug, PartialEq)]
pub struct BacklogView {
    pub state: BacklogState,
    pub backlog: Backlog,
    pub loading: bool,
    pub load_error: Option<String>,
    pub move_error: Option<String>,
}

pub fn build_backlog(sprints: Vec<Sprint>, mut issues: HashMap<i64, Paged<JiraIssue>>, backlog: Paged<JiraIssue>) -> Vec<Section> {
    let (active, future): (Vec<Sprint>, Vec<Sprint>) = sprints.into_iter().partition(Sprint::is_active);
    let mut seen = HashSet::new();
    let mut section = |sprint: Option<Sprint>, found: Paged<JiraIssue>| Section { sprint, truncated: found.truncated, issues: found.items.into_iter().filter(|i| seen.insert(i.key.clone())).collect() };
    let mut sections = vec![];
    for sprint in active.into_iter().chain(future) {
        let found = issues.remove(&sprint.id).unwrap_or(Paged { items: vec![], truncated: false });
        sections.push(section(Some(sprint), found));
    }
    sections.push(section(None, backlog));
    sections
}

pub fn move_between(mut sections: Vec<Section>, key: &str, sprint: Option<i64>) -> Vec<Section> {
    let from = sections.iter().position(|s| s.issues.iter().any(|i| i.key == key));
    let to = sections.iter().position(|s| s.sprint_id() == sprint);
    if let (Some(from), Some(to)) = (from, to) {
        if from != to {
            if let Some(at) = sections[from].issues.iter().position(|i| i.key == key) {
                let issue = sections[from].issues.remove(at);
                sections[to].issues.push(issue);
            }
        }
    }
    sections
}

pub fn apply_backlog(sections: &[Section], operations: &[Operation]) -> Vec<Section> {
    let mut sections = sections.to_vec();
    for section in &mut sections {
        apply_changes(&mut section.issues, operations);
    }
    for operation in operations {
        if let Edit::Sprint(sprint) = &operation.edit {
            let key = sections.iter().flat_map(|s| &s.issues).find(|i| i.url == operation.address).map(|i| i.key.clone());
            if let Some(key) = key {
                sections = move_between(sections, &key, *sprint);
            }
        }
    }
    sections
}

pub fn category_counts(issues: &[JiraIssue]) -> (usize, usize, usize) {
    let doing = issues.iter().filter(|i| i.status_category == "indeterminate").count();
    let done = issues.iter().filter(|i| i.is_done()).count();
    (issues.len() - doing - done, doing, done)
}

pub fn sprint_dates(sprint: &Sprint) -> Option<String> {
    let day = |date: DateTime<Utc>| date.with_timezone(&Local).format("%-d %b").to_string();
    match (sprint.start, sprint.end) {
        (Some(start), Some(end)) => Some(format!("{} – {}", day(start), day(end))),
        (Some(start), None) => Some(format!("from {}", day(start))),
        (None, Some(end)) => Some(format!("until {}", day(end))),
        (None, None) => None,
    }
}

impl Client {
    pub async fn backlog_issues(&self, board: i64) -> ApiResult<Paged<JiraIssue>> {
        self.issue_pages(&format!("/rest/agile/1.0/board/{board}/backlog?fields={}", escape(super::agile::BOARD_FIELDS)), BACKLOG_CAP).await
    }

    pub async fn put_in_sprint(&self, key: &str, sprint: Option<i64>) -> ApiResult<()> {
        path_key(key)?;
        let path = match sprint {
            Some(sprint) => format!("/rest/agile/1.0/sprint/{sprint}/issue"),
            None => "/rest/agile/1.0/backlog/issue".to_string(),
        };
        let (status, body) = self.write(&path, Method::POST, json!({ "issues": [key] }), transition_error).await?;
        transition_accepted(status, &body)
    }
}

async fn all_sprint_issues(client: &Client, board: i64, sprints: &[Sprint]) -> ApiResult<HashMap<i64, Paged<JiraIssue>>> {
    let waiting = Mutex::new(sprints.iter().map(|s| s.id).collect::<Vec<_>>().into_iter());
    let worker = || async {
        let mut found = vec![];
        loop {
            let next = waiting.lock().unwrap_or_else(|e| e.into_inner()).next();
            let Some(id) = next else { return Ok::<_, ApiError>(found) };
            found.push((id, client.sprint_issues(board, id, BACKLOG_CAP).await?));
        }
    };
    let workers: [_; SPRINTS_AT_ONCE] = [worker(), worker(), worker(), worker()];
    let [a, b, c, d] = workers;
    let (a, b, c, d) = tokio::try_join!(a, b, c, d)?;
    Ok([a, b, c, d].into_iter().flatten().collect())
}

async fn load_backlog(client: &Client, board: &Board) -> ApiResult<Backlog> {
    let (sprints, backlog) = tokio::join!(sprints_or_none(board, client.open_sprints(board.id)), client.backlog_issues(board.id));
    let fetched_at = Some(Utc::now());
    let backlog = match backlog {
        Err(e) if board.kind == "kanban" && matches!(e.status, 400 | 404) => return Ok(Backlog { missing: true, fetched_at, ..Default::default() }),
        found => found?,
    };
    let sprints = sprints?;
    let by_sprint = sprints.is_some();
    let sprints = sprints.unwrap_or_default();
    let issues = all_sprint_issues(client, board.id, &sprints).await?;
    Ok(Backlog { sections: build_backlog(sprints, issues, backlog), by_sprint, missing: false, fetched_at })
}

type Shown = (String, i64);

thread_local! {
    static SHEETS: RefCell<HashMap<Shown, Sheet<Backlog>>> = RefCell::new(HashMap::new());
    static VIEW: RefCell<Option<Rc<BacklogView>>> = const { RefCell::new(None) };
    static BACKLOG_CHANGED: Signal<()> = const { Signal::new() };
}

pub fn on_backlog_change(f: impl Fn(&()) -> bool + 'static) {
    BACKLOG_CHANGED.with(|s| s.connect(f));
}

fn with_sheet<T>(shown: &Shown, f: impl FnOnce(&mut Sheet<Backlog>) -> T) -> Option<T> {
    SHEETS.with(|s| s.borrow_mut().get_mut(shown).map(f))
}

pub(super) fn touch() {
    VIEW.with(|v| *v.borrow_mut() = None);
    BACKLOG_CHANGED.with(|s| s.emit(&()));
}

fn shown() -> Option<Shown> {
    Some((active_connection()?, board_view().page.board.as_ref()?.id))
}

pub fn backlog_view() -> Rc<BacklogView> {
    if let Some(view) = VIEW.with(|v| v.borrow().clone()) {
        return view;
    }
    let view = Rc::new(match shown() {
        Some(shown) => with_sheet(&shown, |sheet| view_of(sheet)).unwrap_or(BacklogView { state: BacklogState::Loading, ..empty_view() }),
        None => BacklogView { state: BacklogState::Board(board_view().state.clone()), ..empty_view() },
    });
    VIEW.with(|v| *v.borrow_mut() = Some(view.clone()));
    view
}

fn empty_view() -> BacklogView {
    BacklogView { state: BacklogState::Loading, backlog: Backlog::default(), loading: false, load_error: None, move_error: None }
}

fn view_of(sheet: &Sheet<Backlog>) -> BacklogView {
    let mut backlog = sheet.base.clone().unwrap_or_default();
    backlog.sections = apply_backlog(&backlog.sections, sheet.changes.operations());
    let state = match (&sheet.base, &sheet.load_error) {
        (None, Some(text)) => BacklogState::Failed(text.clone()),
        (None, _) => BacklogState::Loading,
        (Some(base), _) if base.missing => BacklogState::Missing,
        _ => BacklogState::Ready,
    };
    BacklogView { state, backlog, loading: sheet.load.is_some(), load_error: sheet.load_error.clone(), move_error: sheet.move_error.clone() }
}

pub fn open_backlog() {
    let Some(shown) = shown() else {
        touch();
        return store::open_board();
    };
    let new = SHEETS.with(|s| {
        let mut s = s.borrow_mut();
        let new = !s.contains_key(&shown);
        s.entry(shown.clone()).or_default();
        new
    });
    if !new || !caches() {
        return load_if_old(&shown);
    }
    touch();
    rt::spawn_local(async move {
        let file = cache_file(&shown.0, Some(shown.1));
        let page = rt::blocking(move || read_cache::<Backlog>(&cache_dir(), &file, Utc::now())).await;
        with_sheet(&shown, |s| s.base = s.base.take().or(page));
        load_if_old(&shown);
    });
}

pub fn refresh_backlog() {
    match shown() {
        Some(shown) => {
            SHEETS.with(|s| {
                let mut s = s.borrow_mut();
                let sheet = s.entry(shown.clone()).or_default();
                if sheet.base.is_none() {
                    sheet.load_error = None;
                }
            });
            start_load(&shown);
        }
        None => store::refresh_board(),
    }
}

pub fn dismiss_backlog_error() {
    if let Some(shown) = shown() {
        with_sheet(&shown, |s| s.move_error = None);
        touch();
    }
}

pub(super) fn board_loaded(connection: &str) {
    if board_tab() == BoardTab::Backlog && shown().is_some_and(|(id, _)| id == connection) {
        open_backlog();
    } else {
        touch();
    }
}

pub(super) fn close() {
    SHEETS.with(|s| s.borrow_mut().drain().for_each(|(_, mut sheet)| sheet.cancel()));
    touch();
}

pub(super) fn keep_connections(known: &[String]) {
    SHEETS.with(|s| {
        s.borrow_mut().retain(|(id, _), sheet| {
            let kept = known.contains(id);
            if !kept {
                sheet.cancel();
            }
            kept
        })
    });
}

pub(super) fn forget_connection(id: &str) {
    SHEETS.with(|s| {
        s.borrow_mut().retain(|(known, _), sheet| {
            let kept = known != id;
            if !kept {
                sheet.cancel();
            }
            kept
        })
    });
}

fn load_if_old(shown: &Shown) {
    let old = with_sheet(shown, |s| s.load.is_none() && (s.stale || is_old(s.base.as_ref().and_then(|b| b.fetched_at), Utc::now())));
    if old == Some(true) {
        start_load(shown);
    } else {
        touch();
    }
}

fn begin_load(wanted: &Shown) -> Option<(Board, u64)> {
    let board = board_view().page.board.clone().filter(|_| shown().as_ref() == Some(wanted))?;
    Some((board, with_sheet(wanted, |s| s.begin_load())?))
}

fn start_load(shown: &Shown) {
    let Some((board, load)) = begin_load(shown) else { return };
    touch();
    let shown = shown.clone();
    rt::spawn_local(async move {
        let Some(c) = connection(Some(&shown.0)) else { return };
        match client(Some(&shown.0)).await {
            Some(client) => {
                if load_with(&client, &shown, &c.host(), board, load).await {
                    save(&shown);
                }
            }
            None => {
                with_sheet(&shown, |s| s.fail(load, missing_token(&c).message, true));
            }
        }
        touch();
    });
}

async fn load_with(client: &Client, shown: &Shown, host: &str, board: Board, load: u64) -> bool {
    let hold = |task: AbortHandle| with_sheet(shown, |s| s.hold(load, task)).unwrap_or(false);
    let client = client.clone();
    match cancellable(hold, async move { load_backlog(&client, &board).await }).await {
        None => false,
        Some(Err(e)) => {
            with_sheet(shown, |s| s.fail(load, failure_text(&e, host), false));
            false
        }
        Some(Ok(mut backlog)) => {
            for section in &mut backlog.sections {
                section.issues = std::mem::take(&mut section.issues).into_iter().map(|i| i.with_connection(Some(&shown.0))).collect();
            }
            finish_load(shown, load, backlog)
        }
    }
}

fn finish_load(shown: &Shown, load: u64, backlog: Backlog) -> bool {
    let issues: Vec<JiraIssue> = backlog.sections.iter().flat_map(|s| s.issues.clone()).collect();
    with_sheet(shown, |s| s.finish(load, backlog, issues.iter())).unwrap_or(false)
}

fn save(shown: &Shown) {
    let page = with_sheet(shown, |s| {
        let base = s.base.clone()?;
        Some(Backlog { sections: apply_backlog(&base.sections, &confirmed(s.changes.operations())), ..base })
    });
    if let Some(page) = page.flatten() {
        let saved_at = page.fetched_at.unwrap_or_else(Utc::now);
        save_page(&shown.0, cache_file(&shown.0, Some(shown.1)), page, saved_at);
    }
}

pub(super) fn adopt(change: &StatusChange) {
    let mut written = vec![];
    SHEETS.with(|s| {
        for (shown, sheet) in s.borrow_mut().iter_mut() {
            let known = sheet.base.as_ref().is_some_and(|b| b.sections.iter().any(|s| concerns(change, &s.issues)));
            if known || change.issue.connection_id.as_ref() == Some(&shown.0) {
                sheet.changes.push(StatusChange { issue: change.issue.clone().with_connection(Some(&shown.0)), ..change.clone() });
                if known {
                    written.push(shown.clone());
                }
            }
        }
    });
    for shown in written {
        save(&shown);
    }
    touch();
}

pub async fn move_in_backlog(address: &str, target: Option<Sprint>) -> Moved {
    let view = backlog_view();
    let Some(section) = view.backlog.sections.iter().find(|s| s.issues.iter().any(|i| i.url == address)) else { return Moved::Nothing };
    if !view.backlog.by_sprint || section.sprint_id() == target.as_ref().map(|s| s.id) {
        return Moved::Nothing;
    }
    let Some(issue) = section.issues.iter().find(|i| i.url == address) else { return Moved::Nothing };
    move_to_sprint(issue, target, true).await
}

pub(super) async fn move_to_sprint(issue: &JiraIssue, target: Option<Sprint>, tell: bool) -> Moved {
    if issue.is_subtask {
        return Moved::Refused(SUBTASK_STAYS.into());
    }
    if is_moving(&issue.url) {
        return Moved::Busy;
    }
    let lock = lock_item(&issue.url);
    let shown = shown().filter(|(id, _)| issue.connection_id.as_ref() == Some(id));
    let ticket = begin(shown.as_ref(), issue, target.as_ref());
    let client = client_for(issue).await;
    let (moved, reload) = run_sprint_move(client, issue, target, ticket, tell).await;
    drop(lock);
    if reload {
        if let Some(id) = &issue.connection_id {
            store::reload(id);
        }
    }
    if let Some(shown) = shown.filter(|s| nothing_moving() && with_sheet(s, |s| s.stale) == Some(true)) {
        if board_tab() == BoardTab::Backlog {
            start_load(&shown);
        }
    }
    moved
}

type Ticket = Option<(Shown, u64)>;

fn begin(shown: Option<&Shown>, issue: &JiraIssue, target: Option<&Sprint>) -> Ticket {
    let shown = shown?;
    let operation = with_sheet(shown, |s| s.changes.begin(&issue.url, Edit::Sprint(target.map(|t| t.id))))?;
    touch();
    Some((shown.clone(), operation))
}

fn settle(ticket: &Ticket, f: impl FnOnce(&mut Sheet<Backlog>, u64)) {
    if let Some((shown, operation)) = ticket {
        with_sheet(shown, |s| f(s, *operation));
        touch();
    }
}

async fn run_sprint_move(client: ApiResult<Client>, issue: &JiraIssue, target: Option<Sprint>, ticket: Ticket, tell: bool) -> (Moved, bool) {
    let refuse = |text: String, reload: bool| {
        settle(&ticket, |sheet, operation| {
            sheet.changes.refuse(operation);
            sheet.stale |= reload;
            if tell {
                sheet.move_error = Some(text.clone());
            }
        });
        (Moved::Refused(text), reload)
    };
    let client = match client {
        Ok(client) => client,
        Err(e) => return refuse(failure_text(&e, &issue.host()), false),
    };
    let (sender, key, sprint) = (client.clone(), issue.key.clone(), target.as_ref().map(|t| t.id));
    if let Err(e) = rt::run(async move { sender.put_in_sprint(&key, sprint).await }).await {
        let text = write_failed(&client, issue, &e).await;
        return refuse(text, e.message == TIMED_OUT);
    }
    let fresh = reread(&client, issue).await;
    settle(&ticket, |sheet, operation| {
        sheet.changes.confirm(operation, fresh.as_ref().and_then(|f| f.updated));
        sheet.stale = true;
        if tell {
            sheet.move_error = None;
        }
    });
    if let Some((shown, _)) = &ticket {
        save(shown);
    }
    if let Some(fresh) = fresh {
        publish(&StatusChange { before: issue.url.clone(), issue: fresh, complete: true });
    }
    (Moved::Done(format!("{} moved to {}", issue.key, target.map_or_else(|| "Backlog".to_string(), |t| t.name))), true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jira::script::{block_on, ok, Reply};
    use crate::jira::store::tests::{card, page, stage};
    use serde_json::Value;

    fn sprint(id: i64, state: &str) -> Sprint {
        Sprint { id, name: format!("Sprint {id}"), state: state.into(), ..Default::default() }
    }

    fn found(keys: &[&str]) -> Paged<JiraIssue> {
        Paged { items: keys.iter().map(|k| card(k, "1", 0)).collect(), truncated: false }
    }

    fn keys(sections: &[Section]) -> Vec<(Option<i64>, Vec<&str>)> {
        sections.iter().map(|s| (s.sprint_id(), s.issues.iter().map(|i| i.key.as_str()).collect())).collect()
    }

    fn sections() -> Vec<Section> {
        build_backlog(vec![sprint(1, "active")], HashMap::from([(1, found(&["KR-1", "KR-2"]))]), found(&["KR-3"]))
    }

    fn shelve(sections: Vec<Section>) -> Shown {
        stage("a", page(vec![]));
        let shown = ("a".to_string(), 1);
        let base = Backlog { sections, by_sprint: true, missing: false, fetched_at: Some(Utc::now()) };
        SHEETS.with(|s| s.borrow_mut().insert(shown.clone(), Sheet { base: Some(base), ..Default::default() }));
        touch();
        shown
    }

    fn board(kind: &str) -> Board {
        Board { id: 1, name: "Web".into(), kind: kind.into(), project_key: None }
    }

    fn agile(answer: impl Fn(&str) -> Option<Reply> + Send + Sync + 'static) -> Client {
        Client::scripted(move |_, path, _| {
            if let Some(reply) = answer(path) {
                return reply;
            }
            let issue = |key: &str| ok(json!({ "issues": [{ "key": key, "fields": {} }], "total": 1 }));
            let values: Vec<Value> = [(2, "future"), (1, "active"), (3, "future")].iter().map(|(id, state)| json!({ "id": id, "name": format!("Sprint {id}"), "state": state })).collect();
            match path.split('?').next().unwrap_or_default().rsplit_once("/board/1/").map(|(_, rest)| rest) {
                Some("sprint") => ok(json!({ "values": values, "isLast": true })),
                Some("backlog") => issue("KR-9"),
                Some(rest) => issue(&format!("KR-{}", rest.split('/').nth(1).unwrap_or_default())),
                None => ok(json!({ "key": "KR-1", "fields": { "summary": "Fresh", "updated": "2026-12-20T10:00:00.000+0000" } })),
            }
        })
    }

    #[test]
    fn active_sprints_come_first_and_an_item_shows_once() {
        let built = build_backlog(vec![sprint(2, "future"), sprint(1, "active")], HashMap::from([(1, found(&["KR-1"])), (2, found(&["KR-2", "KR-1"]))]), found(&["KR-3", "KR-2"]));
        assert_eq!(keys(&built), vec![(Some(1), vec!["KR-1"]), (Some(2), vec!["KR-2"]), (None, vec!["KR-3"])]);
    }

    #[test]
    fn items_move_to_the_backlog_and_back() {
        let there = move_between(sections(), "KR-1", None);
        assert_eq!(keys(&there), vec![(Some(1), vec!["KR-2"]), (None, vec!["KR-3", "KR-1"])]);
        assert_eq!(keys(&move_between(there, "KR-1", Some(1))), vec![(Some(1), vec!["KR-2", "KR-1"]), (None, vec!["KR-3"])]);
        for (key, target) in [("KR-1", Some(1)), ("KR-9", None), ("KR-1", Some(42))] {
            assert_eq!(move_between(sections(), key, target), sections());
        }
    }

    #[test]
    fn a_backlog_loads_every_sprint_in_order() {
        let client = agile(|_| None);
        let loaded = block_on(load_backlog(&client, &board("scrum"))).expect("backlog");
        assert_eq!(keys(&loaded.sections), vec![(Some(1), vec!["KR-1"]), (Some(2), vec!["KR-2"]), (Some(3), vec!["KR-3"]), (None, vec!["KR-9"])]);
        assert!(loaded.by_sprint && client.asked().iter().any(|a| a.contains("sprint?state=active%2Cfuture&startAt=0&maxResults=50")));
    }

    #[test]
    fn one_failed_request_fails_the_whole_load() {
        for part in ["/sprint/2/issue", "/backlog?", "/sprint?"] {
            let shown = shelve(sections());
            let load = with_sheet(&shown, |s| s.begin_load()).expect("sheet");
            let client = agile(move |path| path.contains(part).then(|| Ok((500, vec![]))));
            assert!(!block_on(load_with(&client, &shown, "acme.atlassian.net", board("scrum"), load)));
            touch();
            let view = backlog_view();
            assert_eq!(view.load_error.as_deref(), Some("Jira isn’t responding properly right now. Try again in a minute."), "{part}");
            assert_eq!((view.state.clone(), view.backlog.sections.clone()), (BacklogState::Ready, sections()));
        }
    }

    #[test]
    fn only_a_kanban_board_may_have_no_backlog() {
        for status in [400, 404] {
            let client = agile(move |path| path.contains("/backlog?").then(|| Ok((status, vec![]))));
            assert_eq!(block_on(load_backlog(&client, &board("kanban"))).map(|b| b.missing).ok(), Some(true));
            assert!(!client.asked().iter().any(|a| a.contains("/sprint")));
            assert!(block_on(load_backlog(&client, &board("scrum"))).is_err());
        }
        let client = agile(|path| path.contains("/backlog?").then(|| Ok((403, vec![]))));
        assert!(block_on(load_backlog(&client, &board("kanban"))).is_err());
        let client = agile(|path| path.contains("/sprint?").then(|| Ok((400, vec![]))));
        let simple = block_on(load_backlog(&client, &board("simple"))).expect("backlog");
        assert!(!simple.by_sprint && simple.sections.len() == 1);
    }

    #[test]
    fn every_sprint_is_asked_once() {
        let client = Client::scripted(|_, _, _| ok(json!({ "issues": [], "total": 0 })));
        let sprints: Vec<Sprint> = (1..=9).map(|id| sprint(id, "future")).collect();
        assert_eq!(block_on(all_sprint_issues(&client, 1, &sprints)).map(|f| f.len()).ok(), Some(9));
        assert_eq!(client.asked().len(), 9);
    }

    #[test]
    fn only_the_backlog_of_the_open_board_starts_loading() {
        let here = shelve(sections());
        for other in [("a".to_string(), 2), ("b".to_string(), 1)] {
            SHEETS.with(|s| s.borrow_mut().insert(other.clone(), Sheet::default()));
            assert!(begin_load(&other).is_none());
            assert_eq!(with_sheet(&other, |s| s.load), Some(None));
        }
        assert_eq!(begin_load(&here).map(|(board, _)| board.id), Some(1));
        assert_eq!(with_sheet(&here, |s| s.load.is_some()), Some(true));
    }

    #[test]
    fn a_quiet_retry_keeps_the_error_of_an_empty_backlog() {
        let shown = shelve(sections());
        let load = with_sheet(&shown, |s| {
            s.base = None;
            s.begin_load()
        })
        .expect("sheet");
        with_sheet(&shown, |s| s.fail(load, "down".into(), false));
        assert!(begin_load(&shown).is_some());
        touch();
        assert_eq!((backlog_view().state.clone(), backlog_view().loading), (BacklogState::Failed("down".into()), true));
    }

    #[test]
    fn a_sprint_move_is_shown_at_once_and_kept() {
        let shown = shelve(sections());
        let issue = card("KR-1", "1", 0);
        let client = agile(|path| (path.contains("/backlog/issue")).then(|| Ok((204, vec![]))));
        let ticket = begin(Some(&shown), &issue, None);
        assert_eq!(keys(&backlog_view().backlog.sections), vec![(Some(1), vec!["KR-2"]), (None, vec!["KR-3", "KR-1"])]);
        let load = with_sheet(&shown, |s| s.begin_load()).expect("sheet");
        assert_eq!(block_on(run_sprint_move(Ok(client.clone()), &issue, None, ticket, true)), (Moved::Done("KR-1 moved to Backlog".into()), true));
        assert_eq!(client.asked()[0], r#"POST /rest/agile/1.0/backlog/issue {"issues":["KR-1"]}"#);
        assert!(finish_load(&shown, load, Backlog { sections: sections(), by_sprint: true, ..Default::default() }));
        touch();
        let view = backlog_view();
        assert_eq!(keys(&view.backlog.sections)[1], (None, vec!["KR-3", "KR-1"]));
        assert_eq!(view.backlog.sections[1].issues[1].summary, "Fresh");
    }

    #[test]
    fn a_refused_sprint_move_goes_back() {
        let shown = shelve(sections());
        let issue = card("KR-3", "1", 0);
        let client = agile(|path| path.contains("/sprint/1/issue").then(|| Ok((400, br#"{"errorMessages":["Sprint is closed"]}"#.to_vec()))));
        for (tell, error) in [(false, None), (true, Some("Jira 400: Sprint is closed".to_string()))] {
            let ticket = begin(Some(&shown), &issue, Some(&sprint(1, "active")));
            assert!(matches!(block_on(run_sprint_move(Ok(client.clone()), &issue, Some(sprint(1, "active")), ticket, tell)), (Moved::Refused(_), false)));
            assert_eq!((backlog_view().backlog.sections.clone(), backlog_view().move_error.clone(), board_view().move_error.clone()), (sections(), error, None));
        }
    }

    #[test]
    fn subtasks_and_unchanged_items_send_nothing() {
        shelve(sections());
        let subtask = JiraIssue { is_subtask: true, ..card("KR-1", "1", 0) };
        assert_eq!(block_on(move_to_sprint(&subtask, None, true)), Moved::Refused(SUBTASK_STAYS.into()));
        assert_eq!(block_on(move_in_backlog(&card("KR-3", "1", 0).url, None)), Moved::Nothing);
        assert_eq!(block_on(move_in_backlog(&card("KR-8", "1", 0).url, None)), Moved::Nothing);
    }

    #[test]
    fn without_a_board_the_tab_shows_the_state_of_the_board() {
        assert_eq!(backlog_view().state, BacklogState::Board(BoardState::NotConnected));
        shelve(sections());
        assert_eq!(backlog_view().state, BacklogState::Ready);
        close();
        assert_eq!(backlog_view().state, BacklogState::Loading);
    }

    #[test]
    fn headers_have_dates_and_counts() {
        let day = |text: &str| DateTime::parse_from_rfc3339(text).ok().map(|d| d.with_timezone(&Utc));
        let (start, end) = (day("2026-11-19T12:00:00Z"), day("2026-11-30T12:00:00Z"));
        let dates = |start, end| sprint_dates(&Sprint { start, end, ..Default::default() });
        assert_eq!([dates(start, end), dates(start, None), dates(None, end), dates(None, None)], [Some("19 Nov – 30 Nov".into()), Some("from 19 Nov".into()), Some("until 30 Nov".into()), None]);
        let doing = JiraIssue { status_category: "indeterminate".into(), ..card("KR-2", "3", 0) };
        assert_eq!(category_counts(&[card("KR-1", "1", 0), doing, card("KR-3", "5", 0), card("KR-4", "5", 0)]), (1, 1, 2));
    }
}
