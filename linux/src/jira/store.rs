use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::future::Future;
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::{LazyLock, Mutex};

use chrono::{DateTime, Duration, Utc};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use tokio::task::AbortHandle;

use crate::api::{ApiError, ApiResult};
use crate::signal::Signal;
use crate::{rt, settings};

use super::{apply, backlog, client, concerns, connection, connections, failure_text, group, missing_token, pick_board, plan_move, Board, Changes, Client, Column, Edit, JiraIssue, Operation, Paged, Person, Place, Plan, Rank, Sprint, StatusChange, BOARD_CAP, FIXTURE};

const CACHE_VERSION: u32 = 1;
const CACHE_DAYS: i64 = 7;
const FRESH_SECONDS: i64 = 60;

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct BoardPrefs {
    pub connection: Option<String>,
    pub selected: HashMap<String, i64>,
    pub tab: String,
    pub assignees: HashMap<String, Vec<String>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BoardTab {
    Sprint,
    Backlog,
}

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
pub struct BoardPage {
    pub boards: Vec<Board>,
    pub board: Option<Board>,
    pub columns: Vec<Column>,
    pub by_sprint: bool,
    pub sprints: Vec<Sprint>,
    pub sprint: Option<Sprint>,
    pub issues: Vec<JiraIssue>,
    pub me: Option<Person>,
    pub truncated: bool,
    pub fetched_at: Option<DateTime<Utc>>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum BoardState {
    NotConnected,
    NoToken(String),
    Loading,
    Failed(String),
    NoBoards,
    NoSprint,
    Empty,
    Ready,
}

#[derive(Clone, Debug, PartialEq)]
pub struct BoardView {
    pub connection: Option<String>,
    pub state: BoardState,
    pub page: BoardPage,
    pub loading: bool,
    pub load_error: Option<String>,
    pub move_error: Option<String>,
    pub unmapped: usize,
    pub done: usize,
}

pub(super) struct Head {
    boards: Vec<Board>,
    board: Option<Board>,
    me: Option<Person>,
}

pub(super) struct Sheet<T> {
    pub base: Option<T>,
    pub changes: Changes,
    pub load: Option<u64>,
    pub load_error: Option<String>,
    pub move_error: Option<String>,
    pub no_token: bool,
    pub stale: bool,
    pub task: Option<AbortHandle>,
}

impl<T> Default for Sheet<T> {
    fn default() -> Self {
        thread_local!(static SHEETS: Cell<u64> = const { Cell::new(0) });
        let number = SHEETS.with(|s| s.replace(s.get() + 1));
        Sheet { base: None, changes: Changes::starting_at(number << 32), load: None, load_error: None, move_error: None, no_token: false, stale: false, task: None }
    }
}

impl<T> Sheet<T> {
    pub fn cancel(&mut self) {
        self.load = None;
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }

    pub fn begin_load(&mut self) -> u64 {
        self.cancel();
        let id = self.changes.tick();
        self.load = Some(id);
        id
    }

    pub fn fail(&mut self, load: u64, text: String, no_token: bool) -> bool {
        if self.load != Some(load) {
            return false;
        }
        self.load = None;
        self.load_error = Some(text);
        self.no_token = no_token;
        true
    }

    pub fn finish<'a>(&mut self, load: u64, base: T, issues: impl Iterator<Item = &'a JiraIssue>) -> bool {
        if self.load != Some(load) {
            return false;
        }
        let updated: HashMap<&str, Option<DateTime<Utc>>> = issues.map(|i| (i.url.as_str(), i.updated)).collect();
        self.changes.loaded(load, |address| updated.get(address).copied().flatten());
        self.base = Some(base);
        self.load = None;
        self.load_error = None;
        self.no_token = false;
        self.stale = false;
        true
    }
}

pub(super) fn confirmed(operations: &[Operation]) -> Vec<Operation> {
    operations.iter().filter(|o| o.confirmed.is_some()).cloned().collect()
}

pub(super) fn is_old(fetched_at: Option<DateTime<Utc>>, now: DateTime<Utc>) -> bool {
    fetched_at.is_none_or(|at| now - at > Duration::seconds(FRESH_SECONDS))
}

#[derive(Default)]
struct BoardModel {
    sheet: Sheet<BoardPage>,
    picked: Option<i64>,
    columns: HashMap<i64, Vec<Column>>,
}

pub(super) struct MoveTicket {
    pub issue: JiraIssue,
    pub transition: bool,
    pub rank: Option<Rank>,
    connection: String,
    board: Option<i64>,
    status: Option<u64>,
    place: Option<u64>,
}

impl BoardModel {
    fn board(&self) -> Option<&Board> {
        self.sheet.base.as_ref()?.board.as_ref()
    }

    fn issues(&self) -> Vec<JiraIssue> {
        self.sheet.base.as_ref().map(|b| apply(&b.issues, self.sheet.changes.operations(), &b.columns)).unwrap_or_default()
    }

    fn forget_failure(&mut self) {
        if self.sheet.base.as_ref().is_none_or(|b| b.fetched_at.is_none()) {
            self.sheet.load_error = None;
        }
    }

    fn show(&mut self, boards: Vec<Board>, board: Option<Board>, me: Option<Person>) {
        self.sheet.changes.drop_places();
        let columns = board.as_ref().and_then(|b| self.columns.get(&b.id)).cloned().unwrap_or_default();
        let by_sprint = board.as_ref().is_some_and(Board::asks_for_sprints);
        self.sheet.base = Some(BoardPage { boards, board, columns, by_sprint, me, ..Default::default() });
    }

    fn adopt_head(&mut self, load: u64, head: Head) -> bool {
        if self.sheet.load != Some(load) {
            return false;
        }
        let me = head.me.or_else(|| self.sheet.base.as_ref().and_then(|b| b.me.clone()));
        let same = self.sheet.base.as_ref().is_some_and(|b| b.board.is_some() && b.board.as_ref().map(|b| b.id) == head.board.as_ref().map(|b| b.id));
        match self.sheet.base.as_mut().filter(|_| same) {
            Some(base) => {
                base.boards = head.boards;
                base.board = head.board;
                base.me = me;
            }
            None => self.show(head.boards, head.board, me),
        }
        true
    }

    fn finish_load(&mut self, load: u64, loaded: BoardPage) -> bool {
        let known = self.sheet.base.clone().unwrap_or_default();
        let page = BoardPage { boards: known.boards, me: known.me, ..loaded };
        if let Some(board) = page.board.as_ref().filter(|_| self.sheet.load == Some(load) && !page.columns.is_empty()) {
            self.columns.insert(board.id, page.columns.clone());
        }
        let issues = page.issues.clone();
        self.sheet.finish(load, page, issues.iter())
    }

    fn begin_move(&mut self, connection: &str, address: &str, column: &Column, before: Option<&str>) -> Option<MoveTicket> {
        let columns = self.sheet.base.as_ref()?.columns.clone();
        let issues = self.issues();
        let issue = issues.iter().find(|i| i.url == address)?.clone();
        let Plan::Move { transition, rank, .. } = plan_move(&issues, &columns, &issue.key, columns.iter().position(|c| c == column)?, before) else { return None };
        let status = transition.then(|| {
            let moved = JiraIssue { status: column.name.clone(), status_id: column.status_ids.first().cloned(), ..issue.clone() };
            self.sheet.changes.begin(address, Edit::Change(StatusChange { before: address.to_string(), issue: moved, complete: false }))
        });
        let place = rank.clone().map(|rank| {
            let place = match rank {
                Rank::Before(k) => Place::Before(k),
                Rank::After(k) => Place::After(k),
            };
            self.sheet.changes.begin(address, Edit::Place(place))
        });
        Some(MoveTicket { issue, transition, rank, connection: connection.to_string(), board: self.board().map(|b| b.id), status, place })
    }

    fn view(&self, connection: &str) -> BoardView {
        let mut page = self.sheet.base.clone().unwrap_or_default();
        page.issues = self.issues();
        let state = match (&page.fetched_at, &self.sheet.load_error) {
            (None, Some(text)) if self.sheet.no_token => BoardState::NoToken(text.clone()),
            (None, Some(text)) => BoardState::Failed(text.clone()),
            (None, _) => BoardState::Loading,
            _ if page.board.is_none() => BoardState::NoBoards,
            _ if page.by_sprint && page.sprint.is_none() => BoardState::NoSprint,
            _ if page.issues.is_empty() => BoardState::Empty,
            _ => BoardState::Ready,
        };
        BoardView {
            connection: Some(connection.to_string()),
            state,
            loading: self.sheet.load.is_some(),
            load_error: self.sheet.load_error.clone(),
            move_error: self.sheet.move_error.clone(),
            unmapped: group(&page.issues, &page.columns).unmapped,
            done: page.issues.iter().filter(|i| i.is_done()).count(),
            page,
        }
    }
}

pub(super) async fn discover(client: &Client, shown: Option<i64>, stored: Option<i64>, projects: &[String]) -> ApiResult<Head> {
    let (me, boards) = tokio::join!(client.me(), client.boards());
    let boards = boards?.items;
    Ok(Head { board: pick_board(&boards, shown, stored, projects), boards, me: me.ok() })
}

pub(super) async fn sprints_or_none(board: &Board, sprints: impl Future<Output = ApiResult<Vec<Sprint>>>) -> ApiResult<Option<Vec<Sprint>>> {
    if !board.asks_for_sprints() {
        return Ok(None);
    }
    match sprints.await {
        Ok(list) => Ok(Some(list)),
        Err(e) if e.status == 400 && board.kind == "simple" => Ok(None),
        Err(e) => Err(e),
    }
}

pub(super) async fn load_board(client: &Client, board: Board, picked: Option<i64>, known: Vec<Column>) -> ApiResult<BoardPage> {
    let (columns, sprints) = tokio::join!(client.columns(board.id), sprints_or_none(&board, client.active_sprints(board.id)));
    let sprints = sprints?;
    let by_sprint = sprints.is_some();
    let sprints = sprints.unwrap_or_default();
    let sprint = sprints.iter().find(|s| Some(s.id) == picked).or(sprints.first()).cloned();
    let found = match &sprint {
        Some(sprint) => client.sprint_issues(board.id, sprint.id, BOARD_CAP).await?,
        None if by_sprint => Paged { items: vec![], truncated: false },
        None => client.board_issues(board.id).await?,
    };
    Ok(BoardPage { columns: columns.ok().filter(|c| !c.is_empty()).unwrap_or(known), board: Some(board), by_sprint, sprints, sprint, issues: found.items, truncated: found.truncated, fetched_at: Some(Utc::now()), ..Default::default() })
}

#[derive(Default)]
struct Shelf {
    opened: bool,
    active: Option<String>,
    models: HashMap<String, BoardModel>,
    view: Option<Rc<BoardView>>,
}

thread_local! {
    static SHELF: RefCell<Shelf> = RefCell::new(Shelf::default());
    static BOARD_CHANGED: Signal<()> = const { Signal::new() };
}

pub fn board_prefs() -> BoardPrefs {
    settings::read(|s| s.jira_board.clone())
}

pub fn update_board_prefs(f: impl FnOnce(&mut BoardPrefs)) {
    settings::update(|s| f(&mut s.jira_board));
}

pub fn board_tab() -> BoardTab {
    if board_prefs().tab == "backlog" {
        BoardTab::Backlog
    } else {
        BoardTab::Sprint
    }
}

pub fn set_board_tab(tab: BoardTab) {
    update_board_prefs(|p| p.tab = if tab == BoardTab::Backlog { "backlog" } else { "sprint" }.to_string());
}

pub fn saved_people(connection: &str) -> Option<Vec<String>> {
    board_prefs().assignees.get(connection).cloned()
}

pub fn save_people(connection: &str, people: Vec<String>) {
    update_board_prefs(|p| {
        p.assignees.insert(connection.to_string(), people);
    });
}

pub fn board_address(connection_id: &str, board: i64) -> Option<String> {
    Some(format!("{}/secure/RapidBoard.jspa?rapidView={board}", connection(Some(connection_id))?.base()?))
}

pub fn on_board_change(f: impl Fn(&()) -> bool + 'static) {
    BOARD_CHANGED.with(|s| s.connect(f));
}

pub fn board_view() -> Rc<BoardView> {
    SHELF.with(|s| {
        let mut s = s.borrow_mut();
        if let Some(view) = &s.view {
            return view.clone();
        }
        let view = Rc::new(match s.active.as_ref() {
            Some(id) => s.models.get(id).unwrap_or(&BoardModel::default()).view(id),
            None => BoardView { connection: None, state: BoardState::NotConnected, page: BoardPage::default(), loading: false, load_error: None, move_error: None, unmapped: 0, done: 0 },
        });
        s.view = Some(view.clone());
        view
    })
}

pub(super) fn active_connection() -> Option<String> {
    SHELF.with(|s| s.borrow().active.clone())
}

fn touch() {
    SHELF.with(|s| s.borrow_mut().view = None);
    backlog::touch();
    BOARD_CHANGED.with(|s| s.emit(&()));
}

fn with_model<T>(id: &str, f: impl FnOnce(&mut BoardModel) -> T) -> Option<T> {
    SHELF.with(|s| s.borrow_mut().models.get_mut(id).map(f))
}

pub fn open_board() {
    SHELF.with(|s| s.borrow_mut().opened = true);
    if !sync_connections() {
        show_active();
    }
}

pub fn refresh_board() {
    if let Some(id) = active_connection() {
        with_model(&id, BoardModel::forget_failure);
        start_load(&id, true);
    }
}

pub fn close_board() {
    SHELF.with(|s| {
        let mut s = s.borrow_mut();
        s.models.values_mut().for_each(|m| m.sheet.cancel());
        *s = Shelf::default();
    });
    backlog::close();
    touch();
}

pub fn select_connection(id: &str) {
    if active_connection().as_deref() == Some(id) || connection(Some(id)).is_none() {
        return;
    }
    update_board_prefs(|p| p.connection = Some(id.to_string()));
    activate(Some(id.to_string()));
}

pub fn select_board(board: i64) {
    let Some(id) = active_connection() else { return };
    let chosen = with_model(&id, |m| {
        let page = m.sheet.base.clone()?;
        let next = page.boards.iter().find(|b| b.id == board && m.board().map(|b| b.id) != Some(board))?.clone();
        m.picked = None;
        m.sheet.move_error = None;
        m.sheet.load_error = None;
        m.show(page.boards, Some(next), page.me);
        Some(())
    });
    if chosen.flatten().is_some() {
        update_board_prefs(|p| {
            p.selected.insert(id.clone(), board);
        });
        start_load(&id, false);
    }
}

pub fn select_sprint(sprint: i64) {
    let Some(id) = active_connection() else { return };
    let changed = with_model(&id, |m| {
        let shown = m.sheet.base.as_ref().and_then(|b| b.sprint.as_ref()).map(|s| s.id);
        m.picked = Some(sprint);
        shown != Some(sprint)
    });
    if changed == Some(true) {
        start_load(&id, false);
    }
}

pub fn dismiss_move_error() {
    if let Some(id) = active_connection() {
        with_model(&id, |m| m.sheet.move_error = None);
        touch();
    }
}

pub(super) fn sync_connections() -> bool {
    let known: Vec<String> = connections().into_iter().map(|c| c.id).collect();
    backlog::keep_connections(&known);
    let (opened, active) = SHELF.with(|s| {
        let mut s = s.borrow_mut();
        s.models.retain(|id, _| known.contains(id));
        (s.opened, s.active.clone())
    });
    if !opened || active.as_ref().is_some_and(|id| known.contains(id) && with_model(id, |_| ()).is_some()) {
        return false;
    }
    let kept = active.into_iter().chain(board_prefs().connection).find(|id| known.contains(id));
    activate(kept.or_else(|| known.first().cloned()));
    true
}

fn activate(id: Option<String>) {
    SHELF.with(|s| {
        let mut s = s.borrow_mut();
        if let Some(old) = s.active.clone().filter(|old| Some(old) != id.as_ref()) {
            if let Some(model) = s.models.get_mut(&old) {
                model.picked = None;
                model.sheet.cancel();
            }
        }
        s.active = id;
    });
    show_active();
}

fn show_active() {
    let Some(id) = active_connection() else { return touch() };
    let new = SHELF.with(|s| {
        let mut s = s.borrow_mut();
        let new = !s.models.contains_key(&id);
        s.models.entry(id.clone()).or_default();
        new
    });
    if !new || !caches() {
        return load_if_old(&id);
    }
    touch();
    rt::spawn_local(async move {
        let file = cache_file(&id, None);
        let page = rt::blocking(move || read_cache::<BoardPage>(&cache_dir(), &file, Utc::now())).await;
        with_model(&id, |m| {
            if let Some(page) = page.filter(|_| m.sheet.base.is_none()) {
                if let Some(board) = &page.board {
                    m.columns.insert(board.id, page.columns.clone());
                }
                m.sheet.base = Some(page);
            }
        });
        if active_connection().as_deref() == Some(id.as_str()) {
            load_if_old(&id);
        }
    });
}

fn load_if_old(id: &str) {
    let old = with_model(id, |m| m.sheet.load.is_none() && (m.sheet.stale || is_old(m.sheet.base.as_ref().and_then(|b| b.fetched_at), Utc::now())));
    if old == Some(true) {
        start_load(id, true);
    } else {
        touch();
    }
}

pub(super) fn reload(id: &str) {
    if active_connection().as_deref() == Some(id) {
        start_load(id, true);
    } else {
        with_model(id, |m| m.sheet.stale = true);
    }
}

fn start_load(id: &str, full: bool) {
    let Some(load) = with_model(id, |m| m.sheet.begin_load()) else { return };
    touch();
    let id = id.to_string();
    rt::spawn_local(async move {
        load_now(&id, load, full).await;
        touch();
        backlog::board_loaded(&id);
    });
}

pub(super) async fn load_now(id: &str, load: u64, full: bool) {
    let Some(c) = connection(Some(id)) else { return };
    match client(Some(id)).await {
        Some(client) => {
            if load_with(&client, id, &c.host(), &c.project_keys, load, full).await {
                save(id);
            }
        }
        None => {
            with_model(id, |m| m.sheet.fail(load, missing_token(&c).message, true));
        }
    }
}

pub(super) async fn cancellable<T: Send + 'static>(keep: impl FnOnce(AbortHandle) -> bool, work: impl Future<Output = T> + Send + 'static) -> Option<T> {
    let task = rt::spawn(work);
    if !keep(task.abort_handle()) {
        task.abort();
        return None;
    }
    match task.await {
        Ok(value) => Some(value),
        Err(e) if e.is_panic() => std::panic::resume_unwind(e.into_panic()),
        Err(_) => None,
    }
}

impl<T> Sheet<T> {
    pub fn hold(&mut self, load: u64, task: AbortHandle) -> bool {
        let current = self.load == Some(load);
        if current {
            self.task = Some(task);
        }
        current
    }
}

async fn load_with(client: &Client, id: &str, host: &str, projects: &[String], load: u64, full: bool) -> bool {
    let hold = |task: AbortHandle| with_model(id, |m| m.sheet.hold(load, task)).unwrap_or(false);
    let fail = |e: ApiError| {
        with_model(id, |m| m.sheet.fail(load, failure_text(&e, host), false));
        false
    };
    if full {
        let shown = with_model(id, |m| m.board().map(|b| b.id)).flatten();
        let stored = board_prefs().selected.get(id).copied();
        let (client, projects) = (client.clone(), projects.to_vec());
        match cancellable(hold, async move { discover(&client, shown, stored, &projects).await }).await {
            None => return false,
            Some(Err(e)) => return fail(e),
            Some(Ok(head)) => {
                if with_model(id, |m| m.adopt_head(load, head)) != Some(true) {
                    return false;
                }
                touch();
            }
        }
    }
    let Some((board, picked)) = with_model(id, |m| (m.board().cloned(), m.picked)) else { return false };
    let Some(board) = board else {
        return with_model(id, |m| m.finish_load(load, BoardPage { fetched_at: Some(Utc::now()), ..Default::default() })).unwrap_or(false);
    };
    let known = with_model(id, |m| m.columns.get(&board.id).cloned()).flatten().unwrap_or_default();
    let client = client.clone();
    match cancellable(hold, async move { load_board(&client, board, picked, known).await }).await {
        None => false,
        Some(Err(e)) => fail(e),
        Some(Ok(mut page)) => {
            page.issues = page.issues.into_iter().map(|i| i.with_connection(Some(id))).collect();
            with_model(id, |m| m.finish_load(load, page)).unwrap_or(false)
        }
    }
}

pub(super) fn adopt(change: &StatusChange) {
    let mut written = vec![];
    SHELF.with(|s| {
        for (id, model) in s.borrow_mut().models.iter_mut() {
            let shown = model.sheet.base.as_ref().is_some_and(|b| concerns(change, &b.issues));
            if shown || change.issue.connection_id.as_ref() == Some(id) {
                model.sheet.changes.push(StatusChange { issue: change.issue.clone().with_connection(Some(id)), ..change.clone() });
                if shown {
                    written.push(id.clone());
                }
            }
        }
    });
    for id in written {
        save(&id);
    }
    touch();
}

pub(super) fn plan_card(address: &str, column: &Column, before: Option<&str>) -> Option<MoveTicket> {
    let id = active_connection()?;
    let ticket = with_model(&id, |m| m.begin_move(&id, address, column, before)).flatten()?;
    touch();
    Some(ticket)
}

pub(super) fn confirm_status(ticket: &mut MoveTicket, change: &StatusChange) {
    if let Some(operation) = ticket.status.take() {
        with_model(&ticket.connection, |m| {
            m.sheet.changes.refuse(operation);
            m.sheet.changes.push(change.clone());
        });
        touch();
    }
}

pub(super) fn drop_place(ticket: &mut MoveTicket) {
    if let Some(operation) = ticket.place.take() {
        with_model(&ticket.connection, |m| m.sheet.changes.refuse(operation));
    }
}

pub(super) fn finish_move(ticket: MoveTicket, updated: Option<DateTime<Utc>>) {
    with_model(&ticket.connection, |m| {
        if let Some(operation) = ticket.place {
            m.sheet.changes.confirm(operation, updated);
        }
        if m.board().map(|b| b.id) == ticket.board {
            m.sheet.move_error = None;
        }
    });
    save(&ticket.connection);
    touch();
}

pub(super) fn refuse_move(ticket: MoveTicket, error: Option<String>) {
    with_model(&ticket.connection, |m| {
        for operation in ticket.status.into_iter().chain(ticket.place) {
            m.sheet.changes.refuse(operation);
        }
        if m.board().map(|b| b.id) == ticket.board && error.is_some() {
            m.sheet.move_error = error;
        }
    });
    touch();
}

impl MoveTicket {
    pub fn connection(&self) -> String {
        self.connection.clone()
    }
}

static DISK: LazyLock<Mutex<Disk>> = LazyLock::new(|| Mutex::new(Disk::default()));

#[derive(Default)]
struct Disk {
    clock: u64,
    written: HashMap<String, u64>,
    forgotten: HashMap<String, u64>,
}

#[derive(Serialize, Deserialize)]
struct Envelope<T> {
    version: u32,
    saved_at: DateTime<Utc>,
    page: T,
}

pub(super) fn caches() -> bool {
    FIXTURE.get().is_none() && !crate::demo::is_on()
}

pub(super) fn cache_dir() -> PathBuf {
    settings::cache_dir().join("jira")
}

fn cache_name(connection: &str) -> String {
    connection.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').collect()
}

pub(super) fn cache_file(connection: &str, board: Option<i64>) -> String {
    let name = cache_name(connection);
    match board {
        Some(board) => format!("{name}-{board}-backlog.json"),
        None => format!("{name}.json"),
    }
}

fn disk() -> std::sync::MutexGuard<'static, Disk> {
    DISK.lock().unwrap_or_else(|e| e.into_inner())
}

fn disk_turn() -> u64 {
    let mut disk = disk();
    disk.clock += 1;
    disk.clock
}

pub(super) fn read_cache<T: DeserializeOwned>(dir: &Path, file: &str, now: DateTime<Utc>) -> Option<T> {
    let path = dir.join(file);
    let data = std::fs::read(&path).ok()?;
    let found = serde_json::from_slice::<Envelope<serde_json::Value>>(&data).ok().filter(|e| e.version == CACHE_VERSION && now - e.saved_at <= Duration::days(CACHE_DAYS)).and_then(|e| serde_json::from_value(e.page).ok());
    if found.is_none() {
        let _ = std::fs::remove_file(path);
    }
    found
}

fn write_cache<T: Serialize>(dir: &Path, connection: &str, file: &str, page: &T, saved_at: DateTime<Utc>, turn: u64) -> std::io::Result<bool> {
    let mut disk = disk();
    if disk.written.get(file).is_some_and(|t| *t > turn) || disk.forgotten.get(connection).is_some_and(|t| *t > turn) {
        return Ok(false);
    }
    let data = serde_json::to_vec(&Envelope { version: CACHE_VERSION, saved_at, page }).map_err(std::io::Error::other)?;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    let tmp = dir.join(format!(".{file}.{}.tmp", uuid::Uuid::new_v4().simple()));
    let written = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp).and_then(|mut f| {
        f.write_all(&data)?;
        f.sync_all()
    });
    if let Err(e) = written.and_then(|_| std::fs::rename(&tmp, dir.join(file))) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    disk.written.insert(file.to_string(), turn);
    Ok(true)
}

fn delete_cache(dir: &Path, connection: &str, turn: u64) {
    let mut disk = disk();
    disk.forgotten.insert(connection.to_string(), turn);
    let name = cache_name(connection);
    let Ok(read) = std::fs::read_dir(dir) else { return };
    for entry in read.flatten() {
        let file = entry.file_name().to_string_lossy().into_owned();
        let backlog = file.strip_prefix(&format!("{name}-")).and_then(|f| f.strip_suffix("-backlog.json")).is_some_and(|b| b.parse::<i64>().is_ok());
        if backlog || file == format!("{name}.json") {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

pub(super) fn save_page<T: Serialize + Send + 'static>(connection_id: &str, file: String, page: T, saved_at: DateTime<Utc>) {
    if !caches() || connection(Some(connection_id)).is_none() {
        return;
    }
    let (turn, id) = (disk_turn(), connection_id.to_string());
    rt::runtime().spawn_blocking(move || {
        if let Err(e) = write_cache(&cache_dir(), &id, &file, &page, saved_at, turn) {
            eprintln!("jira: can't save the board: {e}");
        }
    });
}

fn save(id: &str) {
    let page = with_model(id, |m| {
        let base = m.sheet.base.clone().filter(|b| b.fetched_at.is_some())?;
        Some(BoardPage { issues: apply(&base.issues, &confirmed(m.sheet.changes.operations()), &base.columns), ..base })
    });
    if let Some(page) = page.flatten() {
        let saved_at = page.fetched_at.unwrap_or_else(Utc::now);
        save_page(id, cache_file(id, None), page, saved_at);
    }
}

pub(super) fn forget_connection(id: &str) {
    SHELF.with(|s| {
        if let Some(mut model) = s.borrow_mut().models.remove(id) {
            model.sheet.cancel();
        }
    });
    backlog::forget_connection(id);
    let (turn, id) = (disk_turn(), id.to_string());
    rt::runtime().spawn_blocking(move || delete_cache(&cache_dir(), &id, turn));
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::jira::script::{block_on, ok, Reply};
    use crate::jira::JiraTransition;
    use serde_json::json;

    const ACME: &str = "https://acme.atlassian.net";

    pub fn card(key: &str, status: &str, minute: u32) -> JiraIssue {
        JiraIssue {
            key: key.into(),
            status: status.into(),
            status_id: Some(status.into()),
            status_category: if status == "5" { "done" } else { "new" }.into(),
            url: format!("{ACME}/browse/{key}"),
            updated: DateTime::parse_from_rfc3339(&format!("2026-12-20T09:{minute:02}:00Z")).ok().map(|d| d.with_timezone(&Utc)),
            connection_id: Some("a".into()),
            ..Default::default()
        }
    }

    pub fn columns() -> Vec<Column> {
        [("To Do", "1"), ("In Progress", "3"), ("Done", "5")].map(|(name, id)| Column { name: name.into(), status_ids: vec![id.into()] }).to_vec()
    }

    pub fn page(issues: Vec<JiraIssue>) -> BoardPage {
        let board = Board { id: 1, name: "Web".into(), kind: "scrum".into(), project_key: Some("WEB".into()) };
        let sprint = Sprint { id: 11, name: "Sprint 11".into(), state: "active".into(), ..Default::default() };
        BoardPage { boards: vec![board.clone()], board: Some(board), columns: columns(), by_sprint: true, sprints: vec![sprint.clone()], sprint: Some(sprint), issues, fetched_at: Some(Utc::now()), ..Default::default() }
    }

    pub fn stage(id: &str, page: BoardPage) {
        SHELF.with(|s| {
            let mut s = s.borrow_mut();
            let model = BoardModel { sheet: Sheet { base: Some(page), ..Default::default() }, ..Default::default() };
            s.models.insert(id.to_string(), model);
            s.active = Some(id.to_string());
            s.view = None;
        });
    }

    pub fn show(id: &str) {
        SHELF.with(|s| s.borrow_mut().active = Some(id.to_string()));
        touch();
    }

    pub fn places() -> Vec<(String, String)> {
        board_view().page.issues.iter().map(|i| (i.key.clone(), i.status_id.clone().unwrap_or_default())).collect()
    }

    pub fn placed(list: &[(&str, &str)]) -> Vec<(String, String)> {
        list.iter().map(|(k, s)| (k.to_string(), s.to_string())).collect()
    }

    pub fn begin_board_load(id: &str) -> u64 {
        with_model(id, |m| m.sheet.begin_load()).expect("model")
    }

    pub fn end_board_load(id: &str, load: u64, issues: Vec<JiraIssue>) -> bool {
        let done = with_model(id, |m| m.finish_load(load, page(issues))).expect("model");
        touch();
        done
    }

    fn to_status(id: &str) -> JiraTransition {
        JiraTransition { id: format!("t{id}"), name: "Step".into(), to: id.into(), to_category: "new".into(), to_id: Some(id.into()), ..Default::default() }
    }

    fn start(key: &str, column: usize) -> MoveTicket {
        plan_card(&format!("{ACME}/browse/{key}"), &columns()[column], None).expect("move")
    }

    fn confirm(mut ticket: MoveTicket, fresh: Option<JiraIssue>) {
        let updated = fresh.as_ref().and_then(|f| f.updated);
        let status = ticket.issue.clone();
        confirm_status(&mut ticket, &StatusChange::new(&status, &to_status("3"), None));
        finish_move(ticket, updated);
        adopt(&StatusChange::new(&status, &to_status("3"), fresh));
    }

    fn agile(board: &'static str, answer: impl Fn(&str) -> Option<Reply> + Send + Sync + 'static) -> Client {
        Client::scripted(move |_, path, _| {
            if let Some(reply) = answer(path) {
                return reply;
            }
            let route = path.split('?').next().unwrap_or_default();
            match route {
                "/rest/api/2/myself" => ok(json!({ "displayName": "Alex", "accountId": "712:a" })),
                "/rest/agile/1.0/board" => ok(json!({ "values": [{ "id": 1, "name": "Web", "type": board }], "isLast": true })),
                "/rest/agile/1.0/board/1/configuration" => ok(json!({ "columnConfig": { "columns": [{ "name": "To Do", "statuses": [{ "id": "1" }] }] } })),
                "/rest/agile/1.0/board/1/sprint" => ok(json!({ "values": [{ "id": 11, "name": "One", "state": "active" }, { "id": 12, "name": "Two", "state": "active" }] })),
                _ => ok(json!({ "issues": [{ "key": "KR-7", "fields": { "status": { "id": 1, "name": "To Do" } } }], "total": 1 })),
            }
        })
    }

    fn load(client: &Client) -> bool {
        let id = begin_board_load("a");
        let done = block_on(load_with(client, "a", "acme.atlassian.net", &[], id, true));
        touch();
        done
    }

    fn asked_issues(client: &Client) -> Vec<String> {
        client.asked().into_iter().filter(|a| a.contains("/issue?")).collect()
    }

    #[test]
    fn a_failed_sprint_request_keeps_the_old_board() {
        stage("a", page(vec![card("KR-1", "1", 0)]));
        let client = agile("scrum", |path| path.contains("/sprint?").then(|| Ok((500, vec![]))));
        assert!(!load(&client) && asked_issues(&client).is_empty());
        let view = board_view();
        assert_eq!((places(), view.state.clone(), view.loading), (placed(&[("KR-1", "1")]), BoardState::Ready, false));
        assert_eq!(view.load_error.as_deref(), Some("Jira isn’t responding properly right now. Try again in a minute."));
        stage("a", BoardPage::default());
        assert!(!load(&client));
        assert_eq!(board_view().state, BoardState::Failed("Jira isn’t responding properly right now. Try again in a minute.".into()));
    }

    #[test]
    fn a_quiet_retry_keeps_the_error_page_and_try_again_shows_loading() {
        stage("a", BoardPage::default());
        let failed = begin_board_load("a");
        with_model("a", |m| m.sheet.fail(failed, "down".into(), false));
        let quiet = begin_board_load("a");
        touch();
        assert_eq!((board_view().state.clone(), board_view().loading), (BoardState::Failed("down".into()), true));
        with_model("a", |m| m.sheet.fail(quiet, "no token".into(), true));
        begin_board_load("a");
        touch();
        assert_eq!(board_view().state, BoardState::NoToken("no token".into()));
        with_model("a", BoardModel::forget_failure);
        touch();
        assert_eq!(board_view().state, BoardState::Loading);
        stage("a", page(vec![card("KR-1", "1", 0)]));
        let failed = begin_board_load("a");
        with_model("a", |m| {
            m.sheet.fail(failed, "down".into(), false);
            m.forget_failure();
        });
        touch();
        assert_eq!((board_view().state.clone(), board_view().load_error.as_deref()), (BoardState::Ready, Some("down")));
    }

    #[test]
    fn a_simple_board_without_sprints_uses_its_issues() {
        stage("a", BoardPage::default());
        let client = agile("simple", |path| path.contains("/sprint?").then(|| Ok((400, vec![]))));
        assert!(load(&client));
        let asked = asked_issues(&client);
        assert!(asked.len() == 1 && asked[0].contains("/board/1/issue?") && asked[0].contains("jql=statusCategory%20%21%3D%20Done%20OR%20updated%20%3E%3D%20-14d"));
        let view = board_view();
        assert!(!view.page.by_sprint && view.state == BoardState::Ready);
        assert_eq!(view.page.issues[0].connection_id.as_deref(), Some("a"));
        assert_eq!(view.page.me.as_ref().map(Person::id), Some("712:a"));
    }

    #[test]
    fn kanban_boards_are_not_asked_for_sprints() {
        stage("a", BoardPage::default());
        let client = agile("kanban", |_| None);
        assert!(load(&client) && !client.asked().iter().any(|a| a.contains("/sprint")));
        assert_eq!(asked_issues(&client).len(), 1);
    }

    #[test]
    fn no_active_sprint_asks_for_no_issues() {
        stage("a", page(vec![card("KR-1", "1", 0)]));
        let client = agile("scrum", |path| path.contains("/sprint?").then(|| ok(json!({ "values": [] }))));
        assert!(load(&client) && asked_issues(&client).is_empty());
        assert_eq!((board_view().state.clone(), places().len()), (BoardState::NoSprint, 0));
    }

    #[test]
    fn a_picked_sprint_is_loaded_and_the_person_is_optional() {
        stage("a", BoardPage::default());
        with_model("a", |m| m.picked = Some(12));
        let client = agile("scrum", |path| path.contains("/myself").then(|| Ok((500, vec![]))));
        assert!(load(&client));
        assert!(asked_issues(&client)[0].contains("/sprint/12/issue?"));
        assert_eq!(board_view().page.me, None);
        with_model("a", |m| m.picked = Some(99));
        let client = agile("scrum", |_| None);
        assert!(load(&client) && asked_issues(&client)[0].contains("/sprint/11/issue?"));
    }

    #[test]
    fn columns_that_fail_keep_the_known_ones() {
        stage("a", BoardPage::default());
        let broken = || agile("scrum", |path| path.contains("/configuration").then(|| Ok((500, vec![]))));
        assert!(load(&broken()) && board_view().page.columns.is_empty());
        assert!(load(&agile("scrum", |_| None)) && board_view().page.columns.len() == 1);
        assert!(load(&broken()) && board_view().page.columns.len() == 1);
    }

    #[test]
    fn no_boards_is_a_state() {
        stage("a", BoardPage::default());
        assert!(load(&agile("scrum", |path| path.contains("/board?").then(|| ok(json!({ "values": [], "isLast": true }))))));
        assert_eq!(board_view().state, BoardState::NoBoards);
    }

    #[test]
    fn a_pending_move_survives_a_load() {
        stage("a", page(vec![card("KR-1", "1", 0), card("KR-2", "3", 0)]));
        let load = begin_board_load("a");
        let ticket = start("KR-1", 1);
        assert!(end_board_load("a", load, vec![card("KR-1", "1", 0), card("KR-2", "3", 0)]));
        assert_eq!(places(), placed(&[("KR-2", "3"), ("KR-1", "3")]));
        refuse_move(ticket, Some("no".into()));
        assert_eq!(places(), placed(&[("KR-1", "1"), ("KR-2", "3")]));
        assert_eq!(board_view().move_error.as_deref(), Some("no"));
    }

    #[test]
    fn a_refused_move_undoes_only_itself() {
        stage("a", page(vec![card("KR-1", "1", 0), card("KR-2", "1", 0)]));
        let (a, b) = (start("KR-1", 1), start("KR-2", 1));
        let load = begin_board_load("a");
        assert!(end_board_load("a", load, vec![card("KR-1", "1", 0), card("KR-2", "1", 0), card("KR-3", "1", 0)]));
        refuse_move(a, Some("no".into()));
        assert_eq!(places(), placed(&[("KR-1", "1"), ("KR-2", "3"), ("KR-3", "1")]));
        confirm(b, None);
        assert_eq!(places(), placed(&[("KR-1", "1"), ("KR-2", "3"), ("KR-3", "1")]));
        assert_eq!(board_view().move_error, None);
    }

    #[test]
    fn a_load_that_started_before_the_confirmation_does_not_undo_it() {
        stage("a", page(vec![card("KR-1", "1", 0)]));
        let ticket = start("KR-1", 1);
        let load = begin_board_load("a");
        confirm(ticket, Some(card("KR-1", "3", 5)));
        assert!(end_board_load("a", load, vec![card("KR-1", "1", 0)]));
        assert_eq!(places(), placed(&[("KR-1", "3")]));
        let load = begin_board_load("a");
        assert!(end_board_load("a", load, vec![card("KR-1", "1", 0)]));
        assert_eq!(places(), placed(&[("KR-1", "3")]));
        let load = begin_board_load("a");
        assert!(end_board_load("a", load, vec![card("KR-1", "5", 9)]));
        assert_eq!(places(), placed(&[("KR-1", "5")]));
    }

    #[test]
    fn an_older_load_never_wins() {
        stage("a", page(vec![card("KR-1", "1", 0)]));
        let (old, new) = (begin_board_load("a"), begin_board_load("a"));
        assert!(end_board_load("a", new, vec![card("KR-1", "3", 0)]));
        assert!(!end_board_load("a", old, vec![card("KR-1", "1", 0)]));
        assert!(with_model("a", |m| !m.sheet.fail(old, "late".into(), false)).expect("model"));
        assert_eq!((places(), board_view().load_error.clone()), (placed(&[("KR-1", "3")]), None));
    }

    #[test]
    fn a_refusal_from_another_connection_is_not_shown() {
        stage("a", page(vec![card("KR-1", "1", 0)]));
        let ticket = start("KR-1", 1);
        let elsewhere = JiraIssue { url: "https://beta.atlassian.net/browse/KR-1".into(), connection_id: Some("b".into()), ..card("KR-1", "1", 0) };
        stage("b", page(vec![elsewhere]));
        let before = board_view();
        refuse_move(ticket, Some("no".into()));
        assert_eq!(*board_view(), *before);
        show("a");
        assert_eq!(places(), placed(&[("KR-1", "1")]));
    }

    #[test]
    fn a_refusal_after_the_board_changed_leaves_no_error() {
        stage("a", page(vec![card("KR-1", "1", 0)]));
        let ticket = start("KR-1", 1);
        with_model("a", |m| m.show(vec![], Some(Board { id: 2, ..Default::default() }), None));
        refuse_move(ticket, Some("no".into()));
        assert_eq!((board_view().move_error.clone(), board_view().state.clone()), (None, BoardState::Loading));
    }

    #[test]
    fn a_change_elsewhere_moves_the_card() {
        stage("a", page(vec![card("KR-1", "1", 0), card("KR-2", "1", 0)]));
        adopt(&StatusChange { before: format!("{ACME}/browse/KR-1"), issue: JiraIssue { summary: "New".into(), connection_id: Some("other".into()), ..card("KR-1", "5", 3) }, complete: true });
        assert_eq!(places(), placed(&[("KR-1", "5"), ("KR-2", "1")]));
        let view = board_view();
        assert_eq!((view.page.issues[0].summary.as_str(), view.page.issues[0].connection_id.as_deref(), view.done), ("New", Some("a"), 1));
    }

    #[test]
    fn a_closed_page_ignores_late_answers() {
        stage("a", page(vec![card("KR-1", "1", 0)]));
        let (load, ticket) = (begin_board_load("a"), start("KR-1", 1));
        close_board();
        assert_eq!(board_view().state, BoardState::NotConnected);
        stage("a", page(vec![card("KR-1", "1", 0)]));
        assert!(!end_board_load("a", load, vec![]));
        refuse_move(ticket, None);
        assert_eq!(places(), placed(&[("KR-1", "1")]));
    }

    #[test]
    fn old_boards_are_loaded_again() {
        let now = Utc::now();
        assert!(is_old(None, now) && is_old(Some(now - Duration::seconds(61)), now) && !is_old(Some(now - Duration::seconds(59)), now));
    }

    #[test]
    fn only_backlog_opens_the_backlog_tab() {
        for (saved, tab) in [("", BoardTab::Sprint), ("list", BoardTab::Sprint), ("backlog", BoardTab::Backlog), ("sprint", BoardTab::Sprint)] {
            update_board_prefs(|p| p.tab = saved.into());
            assert_eq!(board_tab(), tab);
        }
        assert_eq!(saved_people("a"), None);
        save_people("a", vec![]);
        assert_eq!(saved_people("a"), Some(vec![]));
    }

    #[test]
    fn cache_keeps_a_board_for_a_week() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("pullyard-jira-{}", uuid::Uuid::new_v4().simple()));
        let (now, file) = (Utc::now(), cache_file("c-1", None));
        let saved = page(vec![card("KR-1", "1", 0)]);
        let write = |saved_at: DateTime<Utc>| write_cache(&dir, "c-1", &file, &saved, saved_at, disk_turn()).expect("write");
        let read = || read_cache::<BoardPage>(&dir, &file, now);
        assert!(read().is_none() && write(now));
        assert_eq!(read().as_ref(), Some(&saved));
        assert_eq!(std::fs::metadata(dir.join(&file)).expect("file").permissions().mode() & 0o777, 0o600);
        assert!(write(now - Duration::days(8)) && read().is_none() && !dir.join(&file).exists());
        std::fs::write(dir.join(&file), "{").expect("broken");
        assert!(read().is_none());
        std::fs::write(dir.join(&file), json!({ "version": 99, "saved_at": now, "page": saved }).to_string()).expect("other version");
        assert!(read().is_none());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_removed_connection_leaves_no_files() {
        let dir = std::env::temp_dir().join(format!("pullyard-jira-{}", uuid::Uuid::new_v4().simple()));
        let (now, late) = (Utc::now(), disk_turn());
        for (id, file) in [("gone", cache_file("gone", None)), ("gone", cache_file("gone", Some(7))), ("gone-2", cache_file("gone-2", None))] {
            assert!(write_cache(&dir, id, &file, &BoardPage::default(), now, disk_turn()).expect("write"));
        }
        delete_cache(&dir, "gone", disk_turn());
        assert!(!write_cache(&dir, "gone", &cache_file("gone", None), &BoardPage::default(), now, late).expect("late write"));
        let left: Vec<String> = std::fs::read_dir(&dir).expect("dir").flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
        assert_eq!(left, vec!["gone-2.json"]);
        assert_eq!(cache_file("../a b", Some(3)), "ab-3-backlog.json");
        let _ = std::fs::remove_dir_all(dir);
    }
}
