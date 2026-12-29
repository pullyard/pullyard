use std::cell::RefCell;
use std::collections::HashMap;

use chrono::{DateTime, NaiveDate, Utc};
use reqwest::Method;
use serde_json::{json, Map, Value};

use crate::api::{ApiError, ApiResult};
use crate::rt;

use super::moves::{reread, write_failed};
use super::{backlog, board_view, client_for, error_message, escape, failure_text, field_texts, id_text, is_moving, lock_item, parse_date, parse_person, parse_sprint, path_key, project_key, publish, s, transition_accepted, Client, JiraIssue, Moved, Person, Sprint, StatusChange, WEB_PAGE};

const PEOPLE_PAGE: usize = 40;

#[derive(Clone, Debug, PartialEq)]
pub struct Named {
    pub id: String,
    pub name: String,
}

#[derive(Clone, Debug, PartialEq)]
pub enum FieldKind {
    Choice(Vec<Named>),
    Text,
    Number,
    Date,
    Other,
}

#[derive(Clone, Debug, PartialEq)]
pub struct RequiredField {
    pub id: String,
    pub name: String,
    pub kind: FieldKind,
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct EditRules {
    pub assignee: bool,
    pub reporter: bool,
    pub priorities: Vec<Named>,
    pub description: bool,
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct EditInfo {
    pub rules: EditRules,
    pub me: Option<Person>,
    pub cloud: bool,
    pub assignee: Option<Person>,
    pub reporter: Option<Person>,
    pub priority_id: Option<String>,
    pub description: String,
    pub updated: Option<DateTime<Utc>>,
    pub sprint: Option<Sprint>,
    pub sprint_board: Option<i64>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum FieldEdit {
    Assignee(Option<Person>),
    Reporter(Person),
    Priority(Named),
    Description(String),
}

#[derive(Clone, Debug, PartialEq)]
pub enum Saved {
    Done(Box<JiraIssue>),
    Busy,
    Conflict(String),
    Failed(String),
}

fn allowed(field: &Value) -> Option<Vec<Named>> {
    let list = field.get("allowedValues")?.as_array()?;
    let options: Vec<Named> = list.iter().filter_map(|v| Some(Named { id: v.get("id").and_then(id_text)?, name: s(v, &["name"]).or_else(|| s(v, &["value"]))? })).collect();
    (!options.is_empty()).then_some(options)
}

pub fn parse_required(transition: &Value) -> Vec<RequiredField> {
    let Some(fields) = transition.get("fields").and_then(|f| f.as_object()) else { return vec![] };
    let flag = |field: &Value, name: &str| field.get(name).and_then(|v| v.as_bool()) == Some(true);
    let kind = |field: &Value| match (s(field, &["schema", "type"]).unwrap_or_default().as_str(), allowed(field)) {
        ("array" | "option-with-child", _) => FieldKind::Other,
        (_, Some(options)) => FieldKind::Choice(options),
        ("string", _) => FieldKind::Text,
        ("number", _) => FieldKind::Number,
        ("date", _) => FieldKind::Date,
        _ => FieldKind::Other,
    };
    fields.iter().filter(|(_, f)| flag(f, "required") && !flag(f, "hasDefaultValue")).map(|(id, f)| RequiredField { id: id.clone(), name: s(f, &["name"]).unwrap_or_else(|| id.clone()), kind: kind(f) }).collect()
}

pub fn missing_form(fields: &[RequiredField]) -> Option<String> {
    let names: Vec<&str> = fields.iter().map(|f| f.name.as_str()).collect();
    fields.iter().any(|f| f.kind == FieldKind::Other).then(|| needs(&names))
}

fn needs(names: &[&str]) -> String {
    format!("Jira needs {} for this step.", names.join(", "))
}

fn field_value(field: &RequiredField, raw: &str) -> Option<Value> {
    let raw = raw.trim();
    if raw.is_empty() {
        return None;
    }
    match &field.kind {
        FieldKind::Choice(options) => options.iter().find(|o| o.id == raw).map(|o| json!({ "id": o.id })),
        FieldKind::Text => Some(json!(raw)),
        FieldKind::Number => raw.parse::<i64>().map(|n| json!(n)).ok().or_else(|| raw.parse::<f64>().ok().filter(|n| n.is_finite()).map(|n| json!(n))),
        FieldKind::Date => NaiveDate::parse_from_str(raw, "%Y-%m-%d").ok().map(|d| json!(d.format("%Y-%m-%d").to_string())),
        FieldKind::Other => None,
    }
}

pub fn field_values(fields: &[RequiredField], inputs: &HashMap<String, String>) -> Result<Map<String, Value>, String> {
    let mut values = Map::new();
    let mut wrong = vec![];
    for field in fields {
        match inputs.get(&field.id).and_then(|raw| field_value(field, raw)) {
            Some(value) => {
                values.insert(field.id.clone(), value);
            }
            None => wrong.push(field.name.as_str()),
        }
    }
    if wrong.is_empty() {
        Ok(values)
    } else {
        Err(needs(&wrong))
    }
}

pub fn edit_rules(meta: Option<&Value>) -> EditRules {
    let Some(fields) = meta.and_then(|m| m.get("fields")).and_then(|f| f.as_object()) else { return EditRules::default() };
    EditRules {
        assignee: fields.contains_key("assignee"),
        reporter: fields.contains_key("reporter"),
        priorities: fields.get("priority").and_then(allowed).unwrap_or_default(),
        description: fields.contains_key("description"),
    }
}

pub fn is_cloud(me: Option<&Person>, seen: Option<&Person>, host: &str) -> bool {
    match me.or(seen) {
        Some(person) => person.account_id.is_some(),
        None => host.to_lowercase().ends_with(".atlassian.net"),
    }
}

pub fn person_ref(person: &Person) -> Value {
    match &person.account_id {
        Some(id) => json!({ "accountId": id }),
        None => json!({ "name": person.id() }),
    }
}

pub fn unassign_body(cloud: bool) -> Value {
    if cloud {
        json!({ "accountId": null })
    } else {
        json!({ "name": null })
    }
}

pub fn people(answer: &Value) -> Option<Vec<Person>> {
    Some(answer.as_array()?.iter().filter_map(parse_person).filter(|p| p.account_type.as_deref().is_none_or(|t| t == "atlassian")).collect())
}

pub fn people_choices(found: Vec<Person>, query: &str, me: Option<&Person>, current: Option<&Person>) -> Vec<Person> {
    let me = me.filter(|m| found.iter().any(|p| p.id() == m.id()));
    let current = current.filter(|c| query.trim().is_empty() || found.iter().any(|p| p.id() == c.id()));
    let mut out: Vec<Person> = vec![];
    for person in me.into_iter().chain(current).chain(&found) {
        if !out.iter().any(|p| p.id() == person.id()) {
            out.push(person.clone());
        }
    }
    out
}

pub fn sprint_of(fields: &Value, open_board: Option<i64>) -> (Option<Sprint>, Option<i64>) {
    let origin = |sprint: &Value| sprint.get("originBoardId").and_then(super::agile::id_number);
    let sprint = fields.get("sprint").filter(|v| v.is_object());
    let closed = || fields.get("closedSprints").and_then(|v| v.as_array()).and_then(|list| list.last()).and_then(origin);
    (sprint.and_then(parse_sprint), sprint.and_then(origin).or_else(closed).or(open_board))
}

pub fn same_text(a: &str, b: &str) -> bool {
    a.replace("\r\n", "\n") == b.replace("\r\n", "\n")
}

impl FieldEdit {
    fn request(&self, key: &str, cloud: bool) -> (String, Value) {
        let field = |name: &str, value: Value| (format!("/rest/api/2/issue/{key}"), json!({ "fields": { name: value } }));
        match self {
            FieldEdit::Assignee(person) => (format!("/rest/api/2/issue/{key}/assignee"), person.as_ref().map_or_else(|| unassign_body(cloud), person_ref)),
            FieldEdit::Reporter(person) => field("reporter", person_ref(person)),
            FieldEdit::Priority(priority) => field("priority", json!({ "id": priority.id })),
            FieldEdit::Description(text) => field("description", json!(text)),
        }
    }

    fn mark(&self, issue: &JiraIssue) -> JiraIssue {
        let mut issue = issue.clone();
        match self {
            FieldEdit::Assignee(person) => {
                issue.assignee = person.as_ref().map(|p| p.display_name.clone());
                issue.assignee_id = person.as_ref().map(|p| p.id().to_string());
                issue.assignee_avatar = person.as_ref().and_then(|p| p.avatar.clone());
            }
            FieldEdit::Reporter(person) => issue.reporter = Some(person.display_name.clone()),
            FieldEdit::Priority(priority) => issue.priority = Some(priority.name.clone()),
            FieldEdit::Description(text) => issue.description = text.clone(),
        }
        issue
    }
}

fn edit_error(status: u16, body: &[u8]) -> String {
    field_texts(status, body).unwrap_or_else(|| error_message(status, body))
}

struct Raw {
    assignee: Option<Person>,
    reporter: Option<Person>,
    priority_id: Option<String>,
    description: String,
    updated: Option<DateTime<Utc>>,
}

impl Client {
    async fn raw_values(&self, key: &str) -> ApiResult<Raw> {
        let answer = self.json(&format!("/rest/api/2/issue/{}?fields={}", path_key(key)?, escape("priority,assignee,reporter,description,updated"))).await?;
        let fields = answer.get("fields").filter(|f| f.is_object()).ok_or_else(|| ApiError::new(super::BAD_ANSWER))?;
        Ok(Raw {
            assignee: fields.get("assignee").and_then(parse_person),
            reporter: fields.get("reporter").and_then(parse_person),
            priority_id: fields.get("priority").and_then(|p| p.get("id")).and_then(id_text),
            description: s(fields, &["description"]).unwrap_or_default(),
            updated: s(fields, &["updated"]).and_then(|d| parse_date(&d)),
        })
    }

    async fn edit_info(&self, key: &str, known: Option<Person>, open_board: Option<i64>) -> ApiResult<EditInfo> {
        let key_part = path_key(key)?;
        let meta_path = format!("/rest/api/2/issue/{key_part}/editmeta");
        let who = async {
            match known {
                Some(me) => Some(me),
                None => self.me().await.ok(),
            }
        };
        let (meta, raw, me) = tokio::join!(self.json(&meta_path), self.raw_values(key), who);
        let raw = raw?;
        let agile = self.json(&format!("/rest/agile/1.0/issue/{key_part}?fields={}", escape("sprint,closedSprints"))).await.ok();
        let (sprint, sprint_board) = agile.as_ref().and_then(|a| a.get("fields")).map(|f| sprint_of(f, open_board)).unwrap_or_default();
        let host = url::Url::parse(&self.base).ok().and_then(|u| u.host_str().map(str::to_string)).unwrap_or_default();
        let cloud = is_cloud(me.as_ref(), raw.assignee.as_ref().or(raw.reporter.as_ref()), &host);
        Ok(EditInfo { rules: edit_rules(meta.ok().as_ref()), me, cloud, assignee: raw.assignee, reporter: raw.reporter, priority_id: raw.priority_id, description: raw.description, updated: raw.updated, sprint, sprint_board })
    }

    async fn find_people(&self, key: &str, query: &str, everyone: bool, cloud: bool) -> ApiResult<Vec<Person>> {
        let name = if cloud { "query" } else { "username" };
        let query = escape(query.trim());
        let path = if everyone && !query.is_empty() {
            format!("/rest/api/2/user/search?{name}={query}&maxResults={PEOPLE_PAGE}")
        } else {
            format!("/rest/api/2/user/assignable/search?issueKey={}&{name}={query}&maxResults={PEOPLE_PAGE}", path_key(key)?)
        };
        let (_, body) = self.request(&path, Method::GET, None).await?;
        serde_json::from_slice(&body).ok().as_ref().and_then(people).ok_or_else(|| ApiError::new(WEB_PAGE))
    }

    async fn save_edit(&self, key: &str, edit: &FieldEdit, cloud: bool) -> ApiResult<()> {
        let (path, body) = edit.request(&path_key(key)?, cloud);
        let (status, answer) = self.write(&path, Method::PUT, body, edit_error).await?;
        transition_accepted(status, &answer)
    }

    pub(super) async fn transition_with(&self, key: &str, id: &str, fields: Map<String, Value>) -> ApiResult<()> {
        let body = json!({ "transition": { "id": id }, "fields": fields });
        let (status, answer) = self.write(&format!("/rest/api/2/issue/{}/transitions", path_key(key)?), Method::POST, body, edit_error).await?;
        transition_accepted(status, &answer)
    }
}

thread_local! {
    static ME: RefCell<HashMap<String, Person>> = RefCell::new(HashMap::new());
}

pub(super) fn forget_me(connection: &str) {
    ME.with(|m| m.borrow_mut().remove(connection));
}

fn open_board(issue: &JiraIssue) -> Option<i64> {
    let view = board_view();
    let board = view.page.board.as_ref().filter(|_| view.page.by_sprint && view.connection.is_some() && view.connection == issue.connection_id)?;
    (board.project_key.as_deref() == Some(project_key(&issue.key).as_str())).then_some(board.id)
}

pub fn can_plan(issue: &JiraIssue, info: &EditInfo) -> bool {
    info.sprint_board.is_some() && !issue.is_subtask
}

pub async fn edit_info(issue: &JiraIssue) -> Result<EditInfo, String> {
    let explain = |e: ApiError| failure_text(&e, &issue.host());
    let client = client_for(issue).await.map_err(explain)?;
    let connection = issue.connection_id.clone().unwrap_or_default();
    let known = ME.with(|m| m.borrow().get(&connection).cloned());
    let (key, board) = (issue.key.clone(), open_board(issue));
    let info = rt::run(async move { client.edit_info(&key, known, board).await }).await.map_err(explain)?;
    if let Some(me) = &info.me {
        ME.with(|m| m.borrow_mut().insert(connection, me.clone()));
    }
    Ok(info)
}

pub async fn search_people(issue: &JiraIssue, query: &str, everyone: bool, info: &EditInfo) -> Result<Vec<Person>, String> {
    let explain = |e: ApiError| failure_text(&e, &issue.host());
    let client = client_for(issue).await.map_err(explain)?;
    let (key, text, cloud) = (issue.key.clone(), query.to_string(), info.cloud);
    let found = rt::run(async move { client.find_people(&key, &text, everyone, cloud).await }).await.map_err(explain)?;
    let current = if everyone { &info.reporter } else { &info.assignee };
    Ok(people_choices(found, query, info.me.as_ref(), current.as_ref()))
}

pub async fn sprint_choices(issue: &JiraIssue, board: i64) -> Result<Vec<Sprint>, String> {
    let explain = |e: ApiError| failure_text(&e, &issue.host());
    let client = client_for(issue).await.map_err(explain)?;
    let (active, future): (Vec<Sprint>, Vec<Sprint>) = rt::run(async move { client.open_sprints(board).await }).await.map_err(explain)?.into_iter().partition(Sprint::is_active);
    Ok(active.into_iter().chain(future).collect())
}

pub async fn set_sprint(issue: &JiraIssue, target: Option<Sprint>) -> Moved {
    backlog::move_to_sprint(issue, target, false).await
}

pub async fn save_field(issue: &JiraIssue, edit: FieldEdit, info: &EditInfo) -> Saved {
    save(issue, edit, info.cloud, None).await
}

pub async fn save_description(issue: &JiraIssue, started_with: &str, text: &str, info: &EditInfo, overwrite: bool) -> Saved {
    save(issue, FieldEdit::Description(text.to_string()), info.cloud, (!overwrite).then_some(started_with)).await
}

async fn save(issue: &JiraIssue, edit: FieldEdit, cloud: bool, started_with: Option<&str>) -> Saved {
    if is_moving(&issue.url) {
        return Saved::Busy;
    }
    let _lock = lock_item(&issue.url);
    match client_for(issue).await {
        Ok(client) => run_save(&client, issue, edit, cloud, started_with).await,
        Err(e) => Saved::Failed(failure_text(&e, &issue.host())),
    }
}

async fn run_save(client: &Client, issue: &JiraIssue, edit: FieldEdit, cloud: bool, started_with: Option<&str>) -> Saved {
    if let Some(started_with) = started_with {
        let (reader, key) = (client.clone(), issue.key.clone());
        match rt::run(async move { reader.raw_values(&key).await }).await {
            Ok(raw) if !same_text(&raw.description, started_with) => return Saved::Conflict(raw.description),
            Ok(_) => {}
            Err(e) => return Saved::Failed(failure_text(&e, &issue.host())),
        }
    }
    let (writer, key, sent) = (client.clone(), issue.key.clone(), edit.clone());
    if let Err(e) = rt::run(async move { writer.save_edit(&key, &sent, cloud).await }).await {
        return Saved::Failed(write_failed(client, issue, &e).await);
    }
    let shown = reread(client, issue).await.unwrap_or_else(|| edit.mark(issue));
    publish(&StatusChange { before: issue.url.clone(), issue: shown.clone(), complete: true });
    Saved::Done(Box::new(shown))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jira::script::{block_on, ok, Reply};
    use crate::jira::store::tests::{card, page, stage};
    use crate::jira::{on_publish, parse_transitions};
    use std::rc::Rc;

    fn person(account_id: Option<&str>, name: Option<&str>, display_name: &str) -> Person {
        Person { account_id: account_id.map(str::to_string), name: name.map(str::to_string), display_name: display_name.into(), ..Default::default() }
    }

    fn inputs(list: &[(&str, &str)]) -> HashMap<String, String> {
        list.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
    }

    fn jira(answer: impl Fn(&str, &str) -> Option<Reply> + Send + Sync + 'static) -> Client {
        Client::scripted(move |method, path, _| match answer(method, path) {
            Some(reply) => reply,
            None if method != "GET" => Ok((204, vec![])),
            None if path.contains("renderedFields") => ok(json!({ "key": "KR-1", "fields": { "summary": "Fresh" } })),
            None => ok(json!({ "key": "KR-1", "fields": { "description": "Old text", "assignee": { "accountId": "712:a", "displayName": "Ann" }, "priority": { "id": 3 } } })),
        })
    }

    #[test]
    fn only_listed_fields_are_editable() {
        assert_eq!(edit_rules(None), EditRules::default());
        assert_eq!(edit_rules(Some(&json!({ "fields": {} }))), EditRules::default());
        assert_eq!(edit_rules(Some(&json!({}))), EditRules::default());
        let rules = edit_rules(Some(&json!({ "fields": { "priority": { "allowedValues": [] }, "assignee": {} } })));
        assert!(rules.priorities.is_empty() && rules.assignee && !rules.reporter && !rules.description);
        let rules = edit_rules(Some(&json!({ "fields": { "priority": { "allowedValues": [{ "id": "2", "name": "High" }, { "id": 1, "name": "Low" }] } } })));
        assert_eq!(rules.priorities, vec![Named { id: "2".into(), name: "High".into() }, Named { id: "1".into(), name: "Low".into() }]);
    }

    #[test]
    fn a_failed_editmeta_leaves_everything_readable() {
        let client = jira(|_, path| (path.contains("/editmeta") || path.contains("/agile/")).then(|| Ok((500, vec![]))));
        let info = block_on(client.edit_info("KR-1", None, Some(4))).expect("info");
        assert_eq!((info.rules.clone(), info.sprint_board, info.description.as_str(), info.priority_id.as_deref()), (EditRules::default(), None, "Old text", Some("3")));
        let client = jira(|_, path| path.contains("fields=priority").then(|| Ok((500, vec![]))));
        assert!(block_on(client.edit_info("KR-1", None, None)).is_err());
    }

    #[test]
    fn people_are_written_the_way_the_site_knows_them() {
        assert_eq!((unassign_body(true), unassign_body(false)), (json!({ "accountId": null }), json!({ "name": null })));
        assert_eq!(person_ref(&person(Some("712:a"), Some("ann"), "Ann")), json!({ "accountId": "712:a" }));
        assert_eq!(person_ref(&person(None, Some("ann"), "Ann")), json!({ "name": "ann" }));
        let (cloud, server) = (person(Some("712:a"), None, "Ann"), person(None, Some("ann"), "Ann"));
        assert!(is_cloud(Some(&cloud), None, "jira.corp") && !is_cloud(Some(&server), Some(&cloud), "acme.atlassian.net"));
        assert!(is_cloud(None, Some(&cloud), "jira.corp") && !is_cloud(None, Some(&server), "acme.atlassian.net"));
        assert!(is_cloud(None, None, "acme.atlassian.net") && !is_cloud(None, None, "jira.corp"));
    }

    #[test]
    fn nobody_is_an_answer_and_apps_are_hidden() {
        let client = Client::scripted(|_, _, _| ok(json!([])));
        assert_eq!(block_on(client.find_people("KR-1", "zoe x", false, true)).ok(), Some(vec![]));
        assert_eq!(client.asked(), vec!["GET /rest/api/2/user/assignable/search?issueKey=KR-1&query=zoe%20x&maxResults=40"]);
        let client = Client::scripted(|_, _, _| ok(json!([{ "accountId": "1", "displayName": "Bot", "accountType": "app" }, { "accountId": "2", "displayName": "Ann", "accountType": "atlassian" }, { "name": "sam", "displayName": "Sam" }])));
        let found = block_on(client.find_people("KR-1", "a", true, false)).expect("people");
        assert_eq!(found.iter().map(Person::id).collect::<Vec<_>>(), vec!["2", "sam"]);
        assert!(block_on(client.find_people("KR-1", " ", true, false)).is_ok());
        assert_eq!(client.asked(), vec!["GET /rest/api/2/user/search?username=a&maxResults=40", "GET /rest/api/2/user/assignable/search?issueKey=KR-1&username=&maxResults=40"]);
        assert!(block_on(Client::scripted(|_, _, _| Ok((200, b"<html>".to_vec()))).find_people("KR-1", "", false, true)).is_err());
    }

    #[test]
    fn me_and_the_current_person_come_first() {
        let (me, current, other) = (person(Some("me"), None, "Zoe"), person(Some("c"), None, "Cat"), person(Some("o"), None, "Bob"));
        let ids = |found: &[&Person], query: &str| people_choices(found.iter().map(|p| (*p).clone()).collect(), query, Some(&me), Some(&current)).iter().map(|p| p.id().to_string()).collect::<Vec<_>>();
        assert_eq!(ids(&[&other], ""), vec!["c", "o"]);
        assert_eq!(ids(&[&other, &current, &me], ""), vec!["me", "c", "o"]);
        assert_eq!(ids(&[&other], "bo"), vec!["o"]);
        assert_eq!(ids(&[&other, &me], "o"), vec!["me", "o"]);
    }

    #[test]
    fn edits_have_their_own_requests() {
        let priority = Named { id: "2".into(), name: "High".into() };
        for (edit, request) in [
            (FieldEdit::Assignee(None), r#"PUT /rest/api/2/issue/KR-1/assignee {"accountId":null}"#),
            (FieldEdit::Assignee(Some(person(Some("712:a"), None, "Ann"))), r#"PUT /rest/api/2/issue/KR-1/assignee {"accountId":"712:a"}"#),
            (FieldEdit::Reporter(person(None, Some("ann"), "Ann")), r#"PUT /rest/api/2/issue/KR-1 {"fields":{"reporter":{"name":"ann"}}}"#),
            (FieldEdit::Priority(priority), r#"PUT /rest/api/2/issue/KR-1 {"fields":{"priority":{"id":"2"}}}"#),
            (FieldEdit::Description("*New*".into()), r#"PUT /rest/api/2/issue/KR-1 {"fields":{"description":"*New*"}}"#),
        ] {
            let client = jira(|_, _| None);
            block_on(client.save_edit("KR-1", &edit, true)).expect("saved");
            assert_eq!(client.asked(), vec![request]);
        }
        let refused = jira(|method, _| (method == "PUT").then(|| Ok((400, br#"{"errors":{"priority":"Priority is invalid."}}"#.to_vec()))));
        assert_eq!(block_on(refused.save_edit("KR-1", &FieldEdit::Assignee(None), true)).map_err(|e| e.message), Err("Priority is invalid.".to_string()));
        let page = jira(|method, _| (method == "PUT").then(|| Ok((200, b"<html>".to_vec()))));
        assert_eq!(block_on(page.save_edit("KR-1", &FieldEdit::Assignee(None), true)).map_err(|e| e.message), Err(WEB_PAGE.to_string()));
    }

    #[test]
    fn a_description_changed_in_jira_is_a_conflict() {
        let issue = card("KR-1", "1", 0);
        let edit = || FieldEdit::Description("Mine".into());
        let client = jira(|_, _| None);
        assert_eq!(block_on(run_save(&client, &issue, edit(), true, Some("Older text"))), Saved::Conflict("Old text".into()));
        assert!(!client.asked().iter().any(|a| a.starts_with("PUT")));
        assert!(matches!(block_on(run_save(&client, &issue, edit(), true, Some("Old text"))), Saved::Done(shown) if shown.summary == "Fresh"));
        assert!(matches!(block_on(run_save(&client, &issue, edit(), true, None)), Saved::Done(_)));
        let broken = jira(|method, _| (method == "GET").then(|| Ok((500, vec![]))));
        assert!(matches!(block_on(run_save(&broken, &issue, edit(), true, Some("Old text"))), Saved::Failed(_)));
        assert!(!broken.asked().iter().any(|a| a.starts_with("PUT")));
        assert!(same_text("a\r\nb", "a\nb") && !same_text("a", "b"));
    }

    #[test]
    fn a_saved_field_is_shown_without_a_reread() {
        let issue = card("KR-1", "1", 0);
        stage("a", page(vec![issue.clone()]));
        let published = Rc::new(RefCell::new(0));
        let count = published.clone();
        on_publish(move |_| {
            *count.borrow_mut() += 1;
            true
        });
        let client = jira(|method, _| (method == "GET").then(|| Ok((500, vec![]))));
        let ann = person(Some("712:a"), None, "Ann");
        assert!(matches!(block_on(run_save(&client, &issue, FieldEdit::Assignee(Some(ann)), true, None)), Saved::Done(shown) if shown.assignee.as_deref() == Some("Ann")));
        assert_eq!((board_view().page.issues[0].assignee_id.as_deref(), *published.borrow()), (Some("712:a"), 1));
    }

    #[test]
    fn the_sprint_board_comes_from_the_item_first() {
        let sprint = json!({ "id": 11, "name": "Now", "state": "active", "originBoardId": 3 });
        let closed = json!([{ "id": 9, "name": "Old", "originBoardId": 5 }, { "id": 10, "name": "Last", "originBoardId": 6 }]);
        let of = |fields: Value| {
            let (sprint, board) = sprint_of(&fields, Some(1));
            (sprint.map(|s| s.id), board)
        };
        assert_eq!(of(json!({ "sprint": sprint, "closedSprints": closed })), (Some(11), Some(3)));
        assert_eq!(of(json!({ "sprint": null, "closedSprints": closed })), (None, Some(6)));
        assert_eq!(of(json!({})), (None, Some(1)));
        stage("a", page(vec![]));
        let issue = card("WEB-1", "1", 0);
        assert_eq!(open_board(&issue), Some(1));
        assert_eq!(open_board(&card("OPS-1", "1", 0)), None);
        assert_eq!(open_board(&JiraIssue { connection_id: Some("b".into()), ..issue.clone() }), None);
        let info = EditInfo { sprint_board: Some(1), ..Default::default() };
        assert!(can_plan(&issue, &info) && !can_plan(&JiraIssue { is_subtask: true, ..issue }, &info));
    }

    #[test]
    fn required_fields_are_read_from_the_transition() {
        let transitions = parse_transitions(&json!({ "transitions": [{ "id": "31", "name": "Done", "to": { "id": "5", "name": "Done" }, "fields": {
            "a": { "required": true, "name": "Resolution", "schema": { "type": "resolution" }, "allowedValues": [{ "id": "1", "name": "Fixed" }] },
            "b": { "required": true, "hasDefaultValue": true, "name": "Priority", "schema": { "type": "priority" } },
            "c": { "required": false, "name": "Note", "schema": { "type": "string" } },
            "d": { "required": true, "hasDefaultValue": false, "name": "Points", "schema": { "type": "number" } },
            "e": { "required": true, "name": "Team", "schema": { "type": "option" }, "allowedValues": [{ "id": "7", "value": "Red" }] },
            "f": { "required": true, "name": "Due", "schema": { "type": "date" } },
            "g": { "required": true, "name": "Why", "schema": { "type": "string" } }
        } }] }));
        let fields = &transitions[0].fields;
        let choice = |id: &str, name: &str| FieldKind::Choice(vec![Named { id: id.into(), name: name.into() }]);
        assert_eq!(fields.iter().map(|f| (f.name.as_str(), f.kind.clone())).collect::<Vec<_>>(), vec![("Resolution", choice("1", "Fixed")), ("Points", FieldKind::Number), ("Team", choice("7", "Red")), ("Due", FieldKind::Date), ("Why", FieldKind::Text)]);
        assert_eq!(missing_form(fields), None);
        let filled = field_values(fields, &inputs(&[("a", "1"), ("d", "2.5"), ("e", "7"), ("f", "2026-12-31"), ("g", " Because ")])).map(Value::Object);
        assert_eq!(filled, Ok(json!({ "a": { "id": "1" }, "d": 2.5, "e": { "id": "7" }, "f": "2026-12-31", "g": "Because" })));
        for (id, value, name) in [("a", "9", "Resolution"), ("d", "two", "Points"), ("f", "31.12.2026", "Due"), ("g", "  ", "Why")] {
            let mut wrong = inputs(&[("a", "1"), ("d", "2"), ("e", "7"), ("f", "2026-12-31"), ("g", "x")]);
            wrong.insert(id.into(), value.into());
            assert_eq!(field_values(fields, &wrong), Err(format!("Jira needs {name} for this step.")));
        }
    }

    #[test]
    fn fields_without_a_control_are_named() {
        let fields = parse_required(&json!({ "fields": { "a": { "required": true, "name": "Reviewers", "schema": { "type": "array" }, "allowedValues": [{ "id": "1", "name": "x" }] }, "b": { "required": true, "name": "Why", "schema": { "type": "string" } } } }));
        assert_eq!(missing_form(&fields).as_deref(), Some("Jira needs Reviewers, Why for this step."));
        assert_eq!(field_values(&fields, &inputs(&[("a", "1"), ("b", "x")])), Err("Jira needs Reviewers for this step.".to_string()));
    }
}
