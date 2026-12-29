use std::collections::HashSet;

use chrono::{DateTime, Utc};
use reqwest::Method;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::api::{ApiError, ApiResult};

use super::{escape, id_text, parse_date, parse_related, path_key, s, transition_accepted, transition_error, Client, JiraIssue, BAD_ANSWER, WEB_PAGE};

pub const BOARD_CAP: usize = 1000;
pub const BACKLOG_CAP: usize = 2000;
const SPRINT_CAP: usize = 500;
const LIST_PAGE: usize = 50;
const ISSUE_PAGE: usize = 100;
const NO_BOARDS_ACCESS: &str = "This Jira account can’t open boards. Jira Software may be off, or the account has no access.";
pub(super) const BOARD_FIELDS: &str = "summary,status,issuetype,priority,assignee,updated,labels,parent,subtasks";
const RECENT_WORK: &str = "statusCategory != Done OR updated >= -14d";

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
pub struct Board {
    pub id: i64,
    pub name: String,
    pub kind: String,
    pub project_key: Option<String>,
}

impl Board {
    pub fn asks_for_sprints(&self) -> bool {
        matches!(self.kind.as_str(), "scrum" | "simple")
    }
}

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
pub struct Column {
    pub name: String,
    pub status_ids: Vec<String>,
}

impl Column {
    pub fn holds(&self, status_id: Option<&str>) -> bool {
        status_id.is_some_and(|id| self.status_ids.iter().any(|s| s == id))
    }
}

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
pub struct Sprint {
    pub id: i64,
    pub name: String,
    pub state: String,
    pub start: Option<DateTime<Utc>>,
    pub end: Option<DateTime<Utc>>,
    pub goal: Option<String>,
}

impl Sprint {
    pub fn is_active(&self) -> bool {
        self.state.eq_ignore_ascii_case("active")
    }
}

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
pub struct Person {
    pub account_id: Option<String>,
    pub name: Option<String>,
    pub display_name: String,
    pub avatar: Option<String>,
    pub email: Option<String>,
    pub account_type: Option<String>,
}

impl Person {
    pub fn id(&self) -> &str {
        self.account_id.as_deref().or(self.name.as_deref()).unwrap_or(&self.display_name)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Rank {
    Before(String),
    After(String),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Paged<T> {
    pub items: Vec<T>,
    pub truncated: bool,
}

pub(super) fn id_number(v: &Value) -> Option<i64> {
    v.as_i64().or_else(|| v.as_str().and_then(|s| s.trim().parse().ok()))
}

fn text(o: &Value, path: &[&str]) -> Option<String> {
    s(o, path).map(|t| t.trim().to_string()).filter(|t| !t.is_empty())
}

pub fn parse_board(o: &Value) -> Option<Board> {
    Some(Board {
        id: id_number(o.get("id")?)?,
        name: text(o, &["name"])?,
        kind: text(o, &["type"]).unwrap_or_default().to_lowercase(),
        project_key: text(o, &["location", "projectKey"]).map(|k| k.to_uppercase()),
    })
}

pub fn parse_columns(o: &Value) -> Option<Vec<Column>> {
    let list = o.get("columnConfig")?.get("columns")?.as_array()?;
    let statuses = |c: &Value| c.get("statuses").and_then(|v| v.as_array()).map(|list| list.iter().filter_map(|x| x.get("id").and_then(id_text)).collect::<Vec<_>>()).unwrap_or_default();
    Some(list.iter().map(|c| Column { name: text(c, &["name"]).unwrap_or_default(), status_ids: statuses(c) }).filter(|c| !c.status_ids.is_empty()).collect())
}

pub fn parse_sprint(o: &Value) -> Option<Sprint> {
    let date = |field: &str| s(o, &[field]).and_then(|d| parse_date(&d));
    Some(Sprint { id: id_number(o.get("id")?)?, name: text(o, &["name"])?, state: text(o, &["state"]).unwrap_or_default(), start: date("startDate"), end: date("endDate"), goal: text(o, &["goal"]) })
}

pub fn parse_person(o: &Value) -> Option<Person> {
    let (account_id, name) = (text(o, &["accountId"]), text(o, &["name"]));
    let display_name = text(o, &["displayName"]).or_else(|| name.clone())?;
    Some(Person { account_id, name, display_name, avatar: text(o, &["avatarUrls", "48x48"]), email: text(o, &["emailAddress"]), account_type: text(o, &["accountType"]) })
}

fn is_last_page(page: &Value, received: usize, start: usize, asked: usize) -> bool {
    let number = |field: &str| page.get(field).and_then(id_number).and_then(|n| usize::try_from(n).ok());
    let last = page.get("isLast").and_then(|l| l.as_bool());
    match (last, number("total")) {
        (Some(true), _) => true,
        (_, Some(total)) => start >= total,
        (Some(false), None) => false,
        (None, None) => received < number("maxResults").unwrap_or(asked),
    }
}

fn rank_accepted(status: u16, body: &[u8]) -> ApiResult<()> {
    if status != 207 {
        return transition_accepted(status, body);
    }
    let answer: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
    let entries = answer.get("entries").and_then(|e| e.as_array()).ok_or_else(|| ApiError::new(WEB_PAGE))?;
    let errors: Vec<&str> = entries.iter().filter_map(|e| e.get("errors")?.as_array()).flatten().filter_map(|e| e.as_str()).map(str::trim).filter(|e| !e.is_empty()).collect();
    let refused = entries.iter().any(|e| e.get("errors").and_then(|x| x.as_array()).is_some_and(|x| !x.is_empty()) || e.get("status").and_then(id_number).is_some_and(|code| code >= 400));
    match (refused, errors.is_empty()) {
        (false, _) => Ok(()),
        (true, false) => Err(ApiError::new(errors.join(" "))),
        (true, true) => Err(ApiError::with_status(format!("Jira {status}: error"), status)),
    }
}

impl Client {
    async fn pages(&self, path: &str, list: &str, asked: usize, cap: usize) -> ApiResult<Paged<Value>> {
        let joint = if path.contains('?') { '&' } else { '?' };
        let mut items = vec![];
        loop {
            let page = self.json(&format!("{path}{joint}startAt={}&maxResults={asked}", items.len())).await?;
            let found = page.get(list).and_then(|v| v.as_array()).ok_or_else(|| ApiError::new(BAD_ANSWER))?;
            items.extend(found.iter().cloned());
            let last = found.is_empty() || is_last_page(&page, found.len(), items.len(), asked);
            if last || items.len() >= cap {
                let truncated = !last || items.len() > cap;
                items.truncate(cap);
                return Ok(Paged { items, truncated });
            }
        }
    }

    pub(super) async fn issue_pages(&self, path: &str, cap: usize) -> ApiResult<Paged<JiraIssue>> {
        let found = self.pages(path, "issues", ISSUE_PAGE, cap).await?;
        let mut seen = HashSet::new();
        let items = found.items.iter().filter_map(|i| parse_related(i, &self.base)).filter(|i| seen.insert(i.key.clone())).collect();
        Ok(Paged { items, truncated: found.truncated })
    }

    pub async fn me(&self) -> ApiResult<Person> {
        parse_person(&self.json("/rest/api/2/myself").await?).ok_or_else(|| ApiError::new(BAD_ANSWER))
    }

    pub async fn boards(&self) -> ApiResult<Paged<Board>> {
        let found = self.pages("/rest/agile/1.0/board", "values", LIST_PAGE, BOARD_CAP).await.map_err(|e| if matches!(e.status, 403 | 404) { ApiError::with_status(NO_BOARDS_ACCESS, e.status) } else { e })?;
        let mut seen = HashSet::new();
        let mut items: Vec<Board> = found.items.iter().filter_map(parse_board).filter(|b| seen.insert(b.id)).collect();
        items.sort_by_key(|b| b.name.to_lowercase());
        Ok(Paged { items, truncated: found.truncated })
    }

    pub async fn columns(&self, board: i64) -> ApiResult<Vec<Column>> {
        parse_columns(&self.json(&format!("/rest/agile/1.0/board/{board}/configuration")).await?).ok_or_else(|| ApiError::new(BAD_ANSWER))
    }

    pub async fn active_sprints(&self, board: i64) -> ApiResult<Vec<Sprint>> {
        let page = self.json(&format!("/rest/agile/1.0/board/{board}/sprint?state=active")).await?;
        let list = page.get("values").and_then(|v| v.as_array()).ok_or_else(|| ApiError::new(BAD_ANSWER))?;
        Ok(list.iter().filter_map(parse_sprint).collect())
    }

    pub async fn open_sprints(&self, board: i64) -> ApiResult<Vec<Sprint>> {
        let found = self.pages(&format!("/rest/agile/1.0/board/{board}/sprint?state={}", escape("active,future")), "values", LIST_PAGE, SPRINT_CAP).await?;
        let mut seen = HashSet::new();
        Ok(found.items.iter().filter_map(parse_sprint).filter(|x| seen.insert(x.id)).collect())
    }

    pub async fn sprint_issues(&self, board: i64, sprint: i64, cap: usize) -> ApiResult<Paged<JiraIssue>> {
        self.issue_pages(&format!("/rest/agile/1.0/board/{board}/sprint/{sprint}/issue?fields={}", escape(BOARD_FIELDS)), cap).await
    }

    pub async fn board_issues(&self, board: i64) -> ApiResult<Paged<JiraIssue>> {
        self.issue_pages(&format!("/rest/agile/1.0/board/{board}/issue?fields={}&jql={}", escape(BOARD_FIELDS), escape(RECENT_WORK)), BOARD_CAP).await
    }

    pub async fn rank(&self, key: &str, rank: &Rank) -> ApiResult<()> {
        path_key(key)?;
        let (side, neighbour) = match rank {
            Rank::Before(k) => ("rankBeforeIssue", k),
            Rank::After(k) => ("rankAfterIssue", k),
        };
        path_key(neighbour)?;
        let (status, body) = self.write("/rest/agile/1.0/issue/rank", Method::PUT, json!({ "issues": [key], side: neighbour }), transition_error).await?;
        rank_accepted(status, &body)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::ErrorKind;
    use crate::jira::script::{block_on, ok};
    use crate::jira::TIMED_OUT;

    fn start_of(path: &str) -> usize {
        path.split("startAt=").nth(1).and_then(|r| r.split('&').next()).and_then(|n| n.parse().ok()).unwrap_or(0)
    }

    fn boards(from: usize, count: usize) -> Vec<Value> {
        (from..from + count).map(|i| json!({ "id": i, "name": format!("Board {i:04}"), "type": "scrum" })).collect()
    }

    fn issues(from: usize, count: usize) -> Vec<Value> {
        (from..from + count).map(|i| json!({ "key": format!("KR-{}", i + 1), "fields": {} })).collect()
    }

    #[test]
    fn boards_are_paged_until_the_last_page() {
        let client = Client::scripted(|_, path, _| if start_of(path) == 0 { ok(json!({ "values": boards(0, 50), "isLast": false, "maxResults": 50 })) } else { ok(json!({ "values": boards(50, 10), "isLast": true })) });
        let found = block_on(client.boards()).expect("boards");
        assert_eq!((found.items.len(), found.truncated), (60, false));
        assert_eq!(client.asked(), vec!["GET /rest/agile/1.0/board?startAt=0&maxResults=50", "GET /rest/agile/1.0/board?startAt=50&maxResults=50"]);
        let endless = Client::scripted(|_, path, _| ok(json!({ "values": boards(start_of(path), 50), "isLast": false })));
        let found = block_on(endless.boards()).expect("boards");
        assert_eq!((found.items.len(), found.truncated, endless.asked().len()), (1000, true, 20));
    }

    #[test]
    fn a_short_page_that_is_not_the_last_goes_on() {
        let client = Client::scripted(|_, path, _| if start_of(path) == 0 { ok(json!({ "values": boards(0, 30), "isLast": false })) } else { ok(json!({ "values": boards(30, 5), "isLast": true })) });
        assert_eq!(block_on(client.boards()).map(|p| p.items.len()).ok(), Some(35));
        assert_eq!(client.asked()[1], "GET /rest/agile/1.0/board?startAt=30&maxResults=50");
    }

    #[test]
    fn issues_without_a_total_go_on_until_a_short_page() {
        let client = Client::scripted(|_, path, _| ok(json!({ "issues": if start_of(path) == 0 { issues(0, 100) } else { issues(100, 20) } })));
        let found = block_on(client.board_issues(1)).expect("issues");
        assert_eq!((found.items.len(), found.truncated, client.asked().len()), (120, false, 2));
        let url = url::Url::parse(&format!("https://acme.atlassian.net{}", client.asked()[0].trim_start_matches("GET "))).expect("address");
        let query = |name: &str| url.query_pairs().find(|(k, _)| k == name).map(|(_, v)| v.into_owned());
        assert_eq!(query("jql").as_deref(), Some("statusCategory != Done OR updated >= -14d"));
        assert_eq!(query("fields").as_deref(), Some(BOARD_FIELDS));
    }

    #[test]
    fn a_smaller_server_page_does_not_end_the_list() {
        let client = Client::scripted(|_, path, _| {
            let start = start_of(path);
            ok(json!({ "issues": issues(start, 50.min(120 - start)), "maxResults": 50, "total": 120 }))
        });
        let found = block_on(client.sprint_issues(1, 11, BOARD_CAP)).expect("issues");
        assert_eq!((found.items.len(), found.truncated, client.asked().len()), (120, false, 3));
        let capped = Client::scripted(|_, path, _| ok(json!({ "issues": issues(start_of(path), 50), "maxResults": 50 })));
        assert_eq!(block_on(capped.sprint_issues(1, 11, 100)).map(|p| (p.items.len(), p.truncated)).ok(), Some((100, true)));
    }

    #[test]
    fn repeated_keys_are_dropped_and_wrong_answers_fail() {
        let client = Client::scripted(|_, _, _| ok(json!({ "issues": [{ "key": "KR-1", "fields": {} }, { "key": "KR-1", "fields": {} }, { "key": "KR-2", "fields": {} }], "total": 3 })));
        assert_eq!(block_on(client.board_issues(1)).map(|p| p.items.len()).ok(), Some(2));
        let broken = Client::scripted(|_, _, _| ok(json!({})));
        assert_eq!(block_on(broken.board_issues(1)).map_err(|e| e.message).err().as_deref(), Some(BAD_ANSWER));
        assert!(block_on(broken.boards()).is_err() && block_on(broken.active_sprints(1)).is_err() && block_on(broken.columns(1)).is_err());
    }

    #[test]
    fn boards_that_cannot_be_opened_are_explained() {
        for status in [403, 404] {
            let client = Client::scripted(move |_, _, _| Ok((status, b"{}".to_vec())));
            assert_eq!(block_on(client.boards()).map_err(|e| e.message).err().as_deref(), Some(NO_BOARDS_ACCESS));
        }
    }

    #[test]
    fn ids_come_as_numbers_or_strings() {
        assert_eq!(parse_board(&json!({ "id": "7", "name": "A", "type": "Simple", "location": { "projectKey": "web" } })), Some(Board { id: 7, name: "A".into(), kind: "simple".into(), project_key: Some("WEB".into()) }));
        let columns = parse_columns(&json!({ "columnConfig": { "columns": [{ "name": "To Do", "statuses": [{ "id": 1 }, { "id": "2" }] }, { "name": "Hidden", "statuses": [] }] } }));
        assert_eq!(columns, Some(vec![Column { name: "To Do".into(), status_ids: vec!["1".into(), "2".into()] }]));
    }

    #[test]
    fn sprints_have_dates_in_both_formats() {
        let sprint = parse_sprint(&json!({ "id": 24, "name": "KRISP Sprint 24", "state": "active", "startDate": "2026-11-19T09:00:00.000Z", "endDate": "2026-11-30T18:00:00+02:00", "goal": "  " })).expect("sprint");
        assert!(sprint.is_active() && sprint.goal.is_none());
        assert_eq!(sprint.start.map(|d| d.to_rfc3339()).as_deref(), Some("2026-11-19T09:00:00+00:00"));
        assert_eq!(sprint.end.map(|d| d.to_rfc3339()).as_deref(), Some("2026-11-30T16:00:00+00:00"));
        assert_eq!(parse_date("2026-11-30T18:00:00+0200"), sprint.end);
        assert_eq!(parse_sprint(&json!({ "name": "no id" })), None);
    }

    #[test]
    fn writes_need_an_empty_answer() {
        let rank = |status: u16, body: &'static str| block_on(Client::scripted(move |_, _, _| Ok((status, body.as_bytes().to_vec()))).rank("KR-1", &Rank::Before("KR-2".into()))).map_err(|e| e.message);
        assert_eq!(rank(200, "<html>Log in</html>"), Err(WEB_PAGE.to_string()));
        assert_eq!(rank(204, ""), Ok(()));
        assert_eq!(rank(207, r#"{"entries":[{"issueKey":"KR-1","status":400,"errors":["Not ranked."]}]}"#), Err("Not ranked.".to_string()));
        assert_eq!(rank(207, r#"{"entries":[{"issueKey":"KR-1","status":200}]}"#), Ok(()));
        assert_eq!(rank(207, r#"{"entries":[{"issueKey":"KR-1","status":403}]}"#), Err("Jira 207: error".to_string()));
        assert_eq!(rank(400, r#"{"errorMessages":[],"errors":{"resolution":"Resolution is required."}}"#), Err("Resolution is required. Finish this change in Jira.".to_string()));
    }

    #[test]
    fn rank_names_one_neighbour() {
        let client = Client::scripted(|_, _, _| Ok((204, vec![])));
        block_on(client.rank("KR-1", &Rank::Before("KR-2".into()))).expect("before");
        block_on(client.rank("KR-1", &Rank::After("KR-3".into()))).expect("after");
        assert_eq!(client.asked(), vec![r#"PUT /rest/agile/1.0/issue/rank {"issues":["KR-1"],"rankBeforeIssue":"KR-2"}"#, r#"PUT /rest/agile/1.0/issue/rank {"issues":["KR-1"],"rankAfterIssue":"KR-3"}"#]);
        assert!(block_on(client.rank("KR-1/..", &Rank::After("KR-3".into()))).is_err());
    }

    #[test]
    fn a_write_that_times_out_may_have_been_saved() {
        let client = Client::scripted(|_, _, _| Err(ApiError::new("The request timed out").with_kind(ErrorKind::Network)));
        assert_eq!(block_on(client.transition("KR-1", "31")).map_err(|e| crate::jira::failure_text(&e, "acme.atlassian.net")), Err(TIMED_OUT.to_string()));
        assert_eq!(block_on(client.boards()).map_err(|e| crate::jira::failure_text(&e, "acme.atlassian.net")).err().as_deref(), Some("Couldn’t reach acme.atlassian.net. Check your connection and try again."));
    }
}
