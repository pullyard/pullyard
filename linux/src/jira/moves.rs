use std::cell::RefCell;
use std::collections::HashSet;
use std::future::Future;
use std::pin::Pin;
use std::rc::Rc;

use serde_json::{Map, Value};

use crate::api::{ApiError, ApiResult};
use crate::signal::Signal;

use super::store::{self, MoveTicket};
use super::{choose_transition, client_for, failure_text, missing_form, publish, refused_text, Choice, Client, Column, JiraIssue, JiraTransition, StatusChange, TIMED_OUT};

thread_local! {
    static RUNNING: RefCell<HashSet<String>> = RefCell::new(HashSet::new());
    static LOCKS: Signal<String> = const { Signal::new() };
}

pub type Answer<T> = Pin<Box<dyn Future<Output = Option<T>>>>;

pub trait Guide {
    fn choose_status(&self, key: &str, options: Vec<JiraTransition>) -> Answer<JiraTransition>;
    fn fill_fields(&self, question: FieldsQuestion) -> Answer<Map<String, Value>>;
    fn fields_done(&self);
}

#[derive(Clone, Debug, PartialEq)]
pub struct FieldsQuestion {
    pub key: String,
    pub transition: JiraTransition,
    pub error: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Moved {
    Nothing,
    Busy,
    Cancelled,
    Done(String),
    Refused(String),
}

pub struct ItemLock(String);

impl Drop for ItemLock {
    fn drop(&mut self) {
        end_move(&self.0);
    }
}

pub fn lock_item(address: &str) -> Option<ItemLock> {
    begin_move(address).then(|| ItemLock(address.to_string()))
}

pub fn on_lock_change(f: impl Fn(&String) -> bool + 'static) {
    LOCKS.with(|s| s.connect(f));
}

pub fn is_moving(address: &str) -> bool {
    RUNNING.with(|r| r.borrow().contains(address))
}

pub(super) fn nothing_moving() -> bool {
    RUNNING.with(|r| r.borrow().is_empty())
}

pub fn begin_move(address: &str) -> bool {
    let begun = RUNNING.with(|r| r.borrow_mut().insert(address.to_string()));
    if begun {
        LOCKS.with(|s| s.emit(&address.to_string()));
    }
    begun
}

pub fn end_move(address: &str) {
    if RUNNING.with(|r| r.borrow_mut().remove(address)) {
        LOCKS.with(|s| s.emit(&address.to_string()));
    }
}

pub(super) async fn reread(client: &Client, issue: &JiraIssue) -> Option<JiraIssue> {
    let (client, key) = (client.clone(), issue.key.clone());
    crate::rt::run(async move { client.issue(&key).await }).await.ok().map(|fresh| fresh.with_connection(issue.connection_id.as_deref()))
}

pub(super) async fn write_failed(client: &Client, issue: &JiraIssue, error: &ApiError) -> String {
    if error.message == TIMED_OUT {
        if let Some(fresh) = reread(client, issue).await {
            publish(&StatusChange { before: issue.url.clone(), issue: fresh, complete: true });
        }
    }
    failure_text(error, &issue.host())
}

pub async fn change_status(issue: &JiraIssue, to: &JiraTransition) -> Result<StatusChange, String> {
    change_status_with(issue, to, None).await.and_then(|change| change.ok_or_else(|| "Cancelled".to_string()))
}

pub async fn change_status_with(issue: &JiraIssue, to: &JiraTransition, guide: Option<&dyn Guide>) -> Result<Option<StatusChange>, String> {
    let client = client_for(issue).await.map_err(|e| failure_text(&e, &issue.host()))?;
    run_status_change(&client, issue, to, guide).await
}

async fn run_status_change(client: &Client, issue: &JiraIssue, to: &JiraTransition, guide: Option<&dyn Guide>) -> Result<Option<StatusChange>, String> {
    match perform(client, issue, to, guide).await {
        Ok(true) => {}
        Ok(false) => return Ok(None),
        Err(e) => return Err(write_failed(client, issue, &e).await),
    }
    let change = StatusChange::new(issue, to, reread(client, issue).await);
    publish(&change);
    Ok(Some(change))
}

async fn send_transition(client: &Client, issue: &JiraIssue, to: &JiraTransition, fields: Option<Map<String, Value>>) -> ApiResult<()> {
    let (client, key, id) = (client.clone(), issue.key.clone(), to.id.clone());
    crate::rt::run(async move {
        match fields {
            Some(fields) => client.transition_with(&key, &id, fields).await,
            None => client.transition(&key, &id).await,
        }
    })
    .await
}

async fn perform(client: &Client, issue: &JiraIssue, to: &JiraTransition, guide: Option<&dyn Guide>) -> ApiResult<bool> {
    let Some(guide) = guide.filter(|_| !to.fields.is_empty()) else { return send_transition(client, issue, to, None).await.map(|_| true) };
    if let Some(text) = missing_form(&to.fields) {
        return Err(ApiError::new(text));
    }
    let mut error = None;
    let result = loop {
        let Some(fields) = guide.fill_fields(FieldsQuestion { key: issue.key.clone(), transition: to.clone(), error: error.take() }).await else { break Ok(false) };
        match send_transition(client, issue, to, Some(fields)).await {
            Ok(()) => break Ok(true),
            Err(e) if e.status == 400 => error = Some(failure_text(&e, &issue.host())),
            Err(e) => break Err(e),
        }
    };
    guide.fields_done();
    result
}

pub async fn move_card(address: &str, column: &Column, before: Option<&str>, guide: Rc<dyn Guide>) -> Moved {
    if is_moving(address) {
        return Moved::Busy;
    }
    let Some(ticket) = store::plan_card(address, column, before) else { return Moved::Nothing };
    let lock = lock_item(address);
    let connection = ticket.connection();
    let client = client_for(&ticket.issue).await;
    let (moved, reload) = run_move(client, ticket, column, guide.as_ref()).await;
    drop(lock);
    if reload {
        store::reload(&connection);
    }
    moved
}

async fn find_transition(client: &Client, issue: &JiraIssue, column: &Column, guide: &dyn Guide) -> ApiResult<Option<JiraTransition>> {
    let (sender, key) = (client.clone(), issue.key.clone());
    let transitions = crate::rt::run(async move { sender.transitions(&key).await }).await?;
    match choose_transition(&transitions, column) {
        Choice::Refused => Err(ApiError::new(refused_text(&issue.key, &issue.status, &column.name))),
        Choice::Go(to) => Ok(Some(to)),
        Choice::Ask(options) => Ok(guide.choose_status(&issue.key, options).await),
    }
}

async fn take_step(client: &Client, issue: &JiraIssue, column: &Column, guide: &dyn Guide) -> ApiResult<Option<JiraTransition>> {
    let Some(to) = find_transition(client, issue, column, guide).await? else { return Ok(None) };
    Ok(perform(client, issue, &to, Some(guide)).await?.then_some(to))
}

async fn run_move(client: ApiResult<Client>, mut ticket: MoveTicket, column: &Column, guide: &dyn Guide) -> (Moved, bool) {
    let issue = ticket.issue.clone();
    let client = match client {
        Ok(client) => client,
        Err(e) => {
            let text = failure_text(&e, &issue.host());
            store::refuse_move(ticket, Some(text.clone()));
            return (Moved::Refused(text), false);
        }
    };
    let mut step = None;
    if ticket.transition {
        match take_step(&client, &issue, column, guide).await {
            Ok(Some(to)) => {
                store::confirm_status(&mut ticket, &StatusChange::new(&issue, &to, None));
                step = Some(to);
            }
            Ok(None) => {
                store::refuse_move(ticket, None);
                return (Moved::Cancelled, false);
            }
            Err(e) => {
                let text = write_failed(&client, &issue, &e).await;
                store::refuse_move(ticket, Some(text.clone()));
                return (Moved::Refused(text), false);
            }
        }
    }
    let mut reload = false;
    if let Some(rank) = ticket.rank.clone() {
        let (sender, key) = (client.clone(), issue.key.clone());
        if let Err(e) = crate::rt::run(async move { sender.rank(&key, &rank).await }).await {
            if step.is_none() {
                let text = write_failed(&client, &issue, &e).await;
                store::refuse_move(ticket, Some(text.clone()));
                return (Moved::Refused(text), e.message == TIMED_OUT);
            }
            store::drop_place(&mut ticket);
            reload = true;
        }
    }
    let fresh = reread(&client, &issue).await;
    let updated = fresh.as_ref().and_then(|f| f.updated);
    let change = match (step, fresh) {
        (Some(to), fresh) => Some(StatusChange::new(&issue, &to, fresh)),
        (None, Some(fresh)) => Some(StatusChange { before: issue.url.clone(), issue: fresh, complete: true }),
        (None, None) => None,
    };
    store::finish_move(ticket, updated);
    if let Some(change) = change {
        publish(&change);
    }
    (Moved::Done(format!("{} moved to {}", issue.key, column.name)), reload)
}

#[cfg(test)]
mod tests {
    use super::*;

    use crate::jira::script::{block_on, ok, Reply};
    use crate::jira::store::tests::{card, columns, page, placed, places, stage};
    use crate::jira::{board_view, Client};
    use serde_json::json;

    const K1: &str = "https://acme.atlassian.net/browse/KR-1";

    struct Pick(Option<usize>);

    impl Guide for Pick {
        fn choose_status(&self, _: &str, options: Vec<JiraTransition>) -> Answer<JiraTransition> {
            let chosen = self.0.and_then(|i| options.get(i).cloned());
            Box::pin(async move { chosen })
        }

        fn fill_fields(&self, _: FieldsQuestion) -> Answer<Map<String, Value>> {
            Box::pin(async { None })
        }

        fn fields_done(&self) {}
    }

    struct Form {
        answers: RefCell<Vec<Option<Value>>>,
        asked: RefCell<Vec<Option<String>>>,
        done: RefCell<usize>,
    }

    impl Form {
        fn new(answers: Vec<Option<Value>>) -> Self {
            Form { answers: RefCell::new(answers), asked: RefCell::default(), done: RefCell::default() }
        }
    }

    impl Guide for Form {
        fn choose_status(&self, _: &str, _: Vec<JiraTransition>) -> Answer<JiraTransition> {
            Box::pin(async { None })
        }

        fn fill_fields(&self, question: FieldsQuestion) -> Answer<Map<String, Value>> {
            self.asked.borrow_mut().push(question.error);
            let answer = self.answers.borrow_mut().remove(0).and_then(|v| v.as_object().cloned());
            Box::pin(async move { answer })
        }

        fn fields_done(&self) {
            *self.done.borrow_mut() += 1;
        }
    }

    fn done_step(kind: &str) -> JiraTransition {
        let answer = json!({ "transitions": [{ "id": "51", "name": "Done", "to": { "id": "5", "name": "Done" }, "fields": { "resolution": { "required": true, "name": "Resolution", "schema": { "type": kind }, "allowedValues": [{ "id": "1", "name": "Fixed" }] } } }] });
        crate::jira::parse_transitions(&answer).remove(0)
    }

    #[test]
    fn a_required_field_is_asked_until_jira_accepts_it() {
        let issue = card("KR-1", "1", 0);
        let client = Client::scripted(|method, _, body| match body.map(|b| b["fields"]["resolution"]["id"] == "1") {
            Some(false) => Ok((400, br#"{"errorMessages":[],"errors":{"resolution":"Resolution is required."}}"#.to_vec())),
            _ if method == "POST" => Ok((204, vec![])),
            _ => Ok((500, vec![])),
        });
        let form = Form::new(vec![Some(json!({ "resolution": { "id": "9" } })), Some(json!({ "resolution": { "id": "1" } }))]);
        let change = block_on(run_status_change(&client, &issue, &done_step("resolution"), Some(&form))).expect("done").expect("change");
        assert_eq!((change.issue.status_id.as_deref(), change.complete), (Some("5"), false));
        assert_eq!((form.asked.borrow().clone(), *form.done.borrow()), (vec![None, Some("Resolution is required.".to_string())], 1));
        assert_eq!(client.asked()[1], r#"POST /rest/api/2/issue/KR-1/transitions {"fields":{"resolution":{"id":"1"}},"transition":{"id":"51"}}"#);
    }

    #[test]
    fn a_closed_form_or_an_unknown_field_sends_nothing() {
        let issue = card("KR-1", "1", 0);
        let client = jira(|_, _| None);
        let form = Form::new(vec![None]);
        assert_eq!(block_on(run_status_change(&client, &issue, &done_step("resolution"), Some(&form))), Ok(None));
        assert_eq!(block_on(run_status_change(&client, &issue, &done_step("array"), Some(&form))), Err("Jira needs Resolution for this step.".to_string()));
        assert!(client.asked().is_empty());
    }

    #[test]
    fn without_a_form_jira_names_the_missing_field() {
        let issue = card("KR-1", "1", 0);
        let client = jira(|method, _| (method == "POST").then(|| Ok((400, br#"{"errorMessages":[],"errors":{"resolution":"Resolution is required."}}"#.to_vec()))));
        assert_eq!(block_on(run_status_change(&client, &issue, &done_step("resolution"), None)), Err("Resolution is required. Finish this change in Jira.".to_string()));
    }

    fn jira(answer: impl Fn(&str, &str) -> Option<Reply> + Send + Sync + 'static) -> Client {
        Client::scripted(move |method, path, _| {
            if let Some(reply) = answer(method, path) {
                return reply;
            }
            match (method, path.contains("/transitions")) {
                ("GET", true) => ok(json!({ "transitions": [{ "id": "31", "name": "Start", "to": { "id": "3", "name": "Doing", "statusCategory": { "key": "indeterminate" } } }] })),
                ("GET", false) => ok(json!({ "key": "KR-1", "fields": { "summary": "Fresh", "status": { "id": "3", "name": "Doing", "statusCategory": { "key": "indeterminate" } }, "updated": "2026-12-20T09:30:00.000+0000" } })),
                _ => Ok((204, vec![])),
            }
        })
    }

    fn run(client: &Client, address: &str, column: usize, before: Option<&str>, guide: Pick) -> (Moved, bool) {
        let column = columns()[column].clone();
        let ticket = store::plan_card(address, &column, before).expect("move");
        block_on(run_move(Ok(client.clone()), ticket, &column, &guide))
    }

    fn board() {
        stage("a", page(vec![card("KR-1", "1", 0), card("KR-2", "3", 0), card("KR-3", "1", 0)]));
    }

    #[test]
    fn a_move_runs_in_order_and_keeps_the_fresh_item() {
        board();
        let client = jira(|_, _| None);
        assert_eq!(run(&client, K1, 1, None, Pick(None)), (Moved::Done("KR-1 moved to In Progress".into()), false));
        let asked = client.asked();
        assert_eq!(asked[..3], ["GET /rest/api/2/issue/KR-1/transitions?expand=transitions.fields", r#"POST /rest/api/2/issue/KR-1/transitions {"transition":{"id":"31"}}"#, r#"PUT /rest/agile/1.0/issue/rank {"issues":["KR-1"],"rankAfterIssue":"KR-2"}"#].map(String::from));
        assert!(asked.len() == 4 && asked[3].starts_with("GET /rest/api/2/issue/KR-1?fields="));
        assert_eq!(places(), placed(&[("KR-2", "3"), ("KR-1", "3"), ("KR-3", "1")]));
        assert_eq!(board_view().page.issues[1].summary, "Fresh");
    }

    #[test]
    fn a_step_the_workflow_forbids_puts_the_card_back() {
        board();
        let client = jira(|_, _| None);
        let text = "KR-1 can’t move from 1 to Done. The Jira workflow doesn’t allow that step.";
        assert_eq!(run(&client, K1, 2, None, Pick(None)), (Moved::Refused(text.into()), false));
        assert_eq!((places()[0].clone(), board_view().move_error.as_deref()), (("KR-1".to_string(), "1".to_string()), Some(text)));
        assert_eq!(client.asked().len(), 1);
    }

    #[test]
    fn a_web_page_is_not_a_done_transition() {
        board();
        let client = jira(|method, _| (method == "POST").then(|| Ok((200, b"<html>".to_vec()))));
        assert!(matches!(run(&client, K1, 1, None, Pick(None)).0, Moved::Refused(text) if text.starts_with("Jira sent a web page")));
        assert_eq!(places()[0].1, "1");
    }

    #[test]
    fn a_failed_rank_after_a_transition_is_a_done_move() {
        board();
        let client = jira(|method, _| (method == "PUT").then(|| Ok((403, vec![]))));
        assert_eq!(run(&client, K1, 1, None, Pick(None)), (Moved::Done("KR-1 moved to In Progress".into()), true));
        assert_eq!((places(), board_view().move_error.clone()), (placed(&[("KR-1", "3"), ("KR-2", "3"), ("KR-3", "1")]), None));
    }

    #[test]
    fn a_failed_rank_in_the_same_column_puts_the_card_back() {
        board();
        let client = jira(|method, _| (method == "PUT").then(|| Ok((403, vec![]))));
        assert_eq!(run(&client, K1, 0, None, Pick(None)), (Moved::Refused("No permission in Jira (403)".into()), false));
        assert_eq!(places(), placed(&[("KR-1", "1"), ("KR-2", "3"), ("KR-3", "1")]));
        assert_eq!(client.asked().len(), 1);
    }

    #[test]
    fn several_statuses_are_a_question() {
        let several = || {
            jira(|method, path| {
                (method == "GET" && path.contains("/transitions")).then(|| ok(json!({ "transitions": [{ "id": "1", "name": "A", "to": { "id": 3, "name": "Doing" } }, { "id": "2", "name": "B", "to": { "id": "4", "name": "Review" } }] })))
            })
        };
        let mut wide = page(vec![card("KR-1", "1", 0)]);
        wide.columns[1].status_ids.push("4".into());
        let column = wide.columns[1].clone();
        for (guide, moved, status) in [(Pick(None), Moved::Cancelled, "1"), (Pick(Some(1)), Moved::Done("KR-1 moved to In Progress".into()), "3")] {
            stage("a", wide.clone());
            let ticket = store::plan_card(K1, &column, None).expect("move");
            let client = several();
            let chosen = guide.0.is_some();
            assert_eq!(block_on(run_move(Ok(client.clone()), ticket, &column, &guide)), (moved, false));
            assert_eq!(places(), placed(&[("KR-1", status)]));
            assert_eq!(client.asked().iter().any(|a| a.contains(r#"{"transition":{"id":"2"}}"#)), chosen);
        }
    }

    #[test]
    fn a_step_that_timed_out_shows_what_jira_has() {
        board();
        let client = jira(|method, _| (method == "POST").then(|| Err(ApiError::new("The request timed out").with_kind(crate::api::ErrorKind::Network))));
        assert_eq!(run(&client, K1, 1, None, Pick(None)).0, Moved::Refused("Jira didn’t answer in time. The change may have been saved.".into()));
        assert_eq!(places()[0], ("KR-1".to_string(), "3".to_string()));
        assert_eq!(client.asked().iter().filter(|a| a.starts_with("POST")).count(), 1);
    }

    #[test]
    fn a_locked_item_is_released_with_its_guard() {
        let seen = Rc::new(RefCell::new(vec![]));
        let log = seen.clone();
        on_lock_change(move |address| {
            log.borrow_mut().push((address.clone(), is_moving(address)));
            true
        });
        let lock = lock_item("x");
        assert!(lock.is_some() && lock_item("x").is_none());
        drop(lock);
        assert_eq!(*seen.borrow(), vec![("x".to_string(), true), ("x".to_string(), false)]);
    }

    #[test]
    fn one_change_at_a_time_per_address() {
        let (a, b) = ("https://acme.atlassian.net/browse/A-1", "https://beta.atlassian.net/browse/A-1");
        assert!(begin_move(a) && !begin_move(a) && begin_move(b));
        assert!(is_moving(a) && is_moving(b));
        end_move(a);
        assert!(!is_moving(a) && is_moving(b) && begin_move(a));
        end_move(a);
        end_move(b);
    }
}
