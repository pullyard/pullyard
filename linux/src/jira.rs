use std::cell::RefCell;
use std::collections::HashMap;
use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, OnceLock};
use std::time::{Duration, Instant};

use base64::Engine;
use chrono::{DateTime, Utc};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::api::models::RepoRef;
use crate::api::{http_client, probed_get, ApiError, ApiResult, ErrorKind};
use crate::signal::Signal;
use crate::{secret, settings};

mod agile;
mod backlog;
mod board;
mod editing;
pub(crate) mod entities;
mod family;
mod implement;
mod links;
mod moves;
mod store;
mod trail;

use entities::decode_entities;
pub use agile::*;
pub use backlog::*;
pub use board::*;
pub use editing::*;
pub use family::*;
pub use implement::*;
pub use links::*;
pub use moves::*;
pub use store::*;
pub use trail::*;

pub const LEGACY_TOKEN_KEY: &str = "jira-token";
pub const TOKEN_URL: &str = "https://id.atlassian.com/manage-profile/security/api-tokens";
const CACHE_TTL: Duration = Duration::from_secs(60);
const WEB_PAGE: &str = "Jira sent a web page instead of data. Check the address: it should be just your site, like acme.atlassian.net.";
const BAD_ANSWER: &str = "Jira isn’t responding properly right now. Try again in a minute.";
const REQUEST_TIMEOUT: &str = "The request timed out";
const TIMED_OUT: &str = "Jira didn’t answer in time. The change may have been saved.";
const CHILDREN_PAGE: usize = 100;
const CHILDREN_PAGES: usize = 5;
const ISSUE_FIELDS: &str = "summary,status,issuetype,priority,assignee,reporter,description,updated,labels,parent,subtasks,issuelinks";
const CHILD_FIELDS: &str = "summary,status,issuetype,priority,assignee,updated,parent";
const CHILD_SEARCH: &str = "/rest/api/3/search/jql";
const CHILD_SEARCH_LEGACY: &str = "/rest/api/2/search";
const ESCAPED: &percent_encoding::AsciiSet = &percent_encoding::NON_ALPHANUMERIC.remove(b'-').remove(b'.').remove(b'_').remove(b'~');

static FIXTURE: OnceLock<Value> = OnceLock::new();
static FIXTURE_HELD: AtomicBool = AtomicBool::new(false);

pub fn set_fixture(json: &str) {
    let _ = FIXTURE.set(serde_json::from_str(json).unwrap_or(Value::Null));
}

pub fn hold_fixture_writes(held: bool) {
    FIXTURE_HELD.store(held, Ordering::SeqCst);
}

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct JiraIssue {
    pub key: String,
    pub summary: String,
    pub status: String,
    pub status_category: String,
    pub status_id: Option<String>,
    pub kind: Option<String>,
    pub priority: Option<String>,
    pub assignee: Option<String>,
    pub assignee_id: Option<String>,
    pub assignee_avatar: Option<String>,
    pub reporter: Option<String>,
    pub description: String,
    pub url: String,
    pub updated: Option<DateTime<Utc>>,
    pub parent_key: Option<String>,
    pub parent_summary: Option<String>,
    pub connection_id: Option<String>,
    pub parent: Option<Box<JiraIssue>>,
    pub subtasks: Vec<JiraIssue>,
    pub links: Vec<JiraIssueLink>,
    pub is_subtask: bool,
    pub labels: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct JiraIssueLink {
    pub relation: String,
    pub issue: JiraIssue,
}

#[derive(Clone, Debug, PartialEq)]
pub struct LinkTarget {
    pub site: String,
    pub key: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct LinkGroup {
    pub title: String,
    pub issues: Vec<JiraIssue>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Children {
    pub issues: Vec<JiraIssue>,
    pub truncated: bool,
    pub failed: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct TextPart {
    pub text: String,
    pub url: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Detail {
    Loaded(Box<JiraIssue>),
    NoAccess { site_connected: bool },
    Failed(String),
}

impl JiraIssue {
    pub fn is_done(&self) -> bool {
        self.status_category.eq_ignore_ascii_case("done")
    }

    pub fn with_connection(mut self, id: Option<&str>) -> JiraIssue {
        self.connection_id = id.map(str::to_string);
        self.parent = self.parent.map(|p| Box::new(p.with_connection(id)));
        self.subtasks = self.subtasks.into_iter().map(|i| i.with_connection(id)).collect();
        self.links = self.links.into_iter().map(|l| JiraIssueLink { relation: l.relation, issue: l.issue.with_connection(id) }).collect();
        self
    }

    pub fn site_base(&self) -> String {
        match self.url.find("/browse/") {
            Some(i) => self.url[..i].to_string(),
            None => self.url.clone(),
        }
    }

    pub fn host(&self) -> String {
        url::Url::parse(&self.url).ok().and_then(|u| u.host_str().map(str::to_string)).unwrap_or_else(|| self.site_base())
    }
}

#[derive(Clone, Debug, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct JiraConnection {
    pub id: String,
    pub name: String,
    pub site: String,
    pub email: String,
    pub display_name: Option<String>,
    pub project_keys: Vec<String>,
    pub projects_updated: Option<i64>,
}

impl JiraConnection {
    pub fn base(&self) -> Option<String> {
        base_url(&self.site)
    }

    pub fn host(&self) -> String {
        self.base().and_then(|b| url::Url::parse(&b).ok()).and_then(|u| u.host_str().map(str::to_string)).unwrap_or_else(|| self.site.clone())
    }

    pub fn subtitle(&self) -> String {
        let mut parts = vec![self.host()];
        if !self.project_keys.is_empty() {
            let shown = self.project_keys.iter().take(5).cloned().collect::<Vec<_>>().join(", ");
            parts.push(if self.project_keys.len() > 5 { format!("{shown} +{}", self.project_keys.len() - 5) } else { shown });
        }
        parts.join(" · ")
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RouteSource {
    RepoOverride,
    OrgOverride,
    Project,
    Learned,
    Only,
}

pub fn token_account(id: &str) -> String {
    format!("jira-token.{id}")
}

pub fn short_name(host: &str) -> String {
    let first = host.split('.').next().unwrap_or(host);
    let mut c = first.chars();
    c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_else(|| "Jira".into())
}

pub fn project_key(issue_key: &str) -> String {
    issue_key.split('-').next().unwrap_or(issue_key).to_uppercase()
}

pub fn route(issue_key: &str, repo: Option<&RepoRef>, connections: &[JiraConnection], org: &HashMap<String, String>, repos: &HashMap<String, String>, learned: &HashMap<String, String>) -> Option<(String, RouteSource)> {
    let exists = |id: &String| connections.iter().any(|c| c.id == *id);
    if let Some(repo) = repo {
        if let Some(id) = repos.get(&repo.full().to_lowercase()).filter(|id| exists(id)) {
            return Some((id.clone(), RouteSource::RepoOverride));
        }
        if let Some(id) = org.get(&repo.owner.to_lowercase()).filter(|id| exists(id)) {
            return Some((id.clone(), RouteSource::OrgOverride));
        }
    }
    let project = project_key(issue_key);
    let owners: Vec<&JiraConnection> = connections.iter().filter(|c| c.project_keys.contains(&project)).collect();
    if owners.len() == 1 {
        return Some((owners[0].id.clone(), RouteSource::Project));
    }
    if let Some(id) = learned.get(&project).filter(|id| exists(id) && (owners.is_empty() || owners.iter().any(|o| o.id == **id))) {
        return Some((id.clone(), RouteSource::Learned));
    }
    if connections.len() == 1 {
        return Some((connections[0].id.clone(), RouteSource::Only));
    }
    None
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct JiraTransition {
    pub id: String,
    pub name: String,
    pub to: String,
    pub to_category: String,
    pub to_id: Option<String>,
    pub fields: Vec<RequiredField>,
}

impl JiraTransition {
    pub fn title(&self) -> String {
        if self.name == self.to {
            self.name.clone()
        } else {
            format!("{} → {}", self.name, self.to)
        }
    }
}

const IGNORED: [&str; 16] = ["UTF", "SHA", "ISO", "RFC", "CVE", "GPT", "TLS", "SSL", "HTTP", "MD", "X", "COVID", "ES", "IPV", "AES", "RSA"];

static KEY: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^([A-Z][A-Z0-9_]{1,9})-([1-9][0-9]{0,6})").expect("jira key regex"));

pub fn extract(texts: &[&str]) -> Vec<String> {
    let mut seen: Vec<String> = vec![];
    for text in texts {
        let mut prev: Option<char> = None;
        for (i, c) in text.char_indices() {
            let boundary = prev.is_none_or(|p| !p.is_ascii_alphanumeric());
            prev = Some(c);
            if !boundary || !c.is_ascii_uppercase() {
                continue;
            }
            let Some(m) = KEY.captures(&text[i..]) else { continue };
            let whole = m.get(0).map(|x| x.as_str()).unwrap_or_default();
            if text[i + whole.len()..].chars().next().is_some_and(|n| n.is_ascii_alphanumeric()) {
                continue;
            }
            let project = m.get(1).map(|x| x.as_str()).unwrap_or_default();
            if IGNORED.contains(&project) {
                continue;
            }
            if !seen.iter().any(|k| k == whole) {
                seen.push(whole.to_string());
            }
        }
    }
    seen
}

pub fn detected(title: &str, branch: &str, body: &str) -> Vec<String> {
    let branch = branch.to_uppercase();
    let mut out: Vec<String> = vec![];
    for k in extract(&[title]).into_iter().chain(extract(&[&branch])).chain(extract(&[body])) {
        if !out.contains(&k) {
            out.push(k);
        }
    }
    out
}

pub fn authorization(email: &str, token: &str) -> String {
    if email.is_empty() {
        format!("Bearer {token}")
    } else {
        format!("Basic {}", base64::engine::general_purpose::STANDARD.encode(format!("{email}:{token}")))
    }
}

pub fn base_url(site: &str) -> Option<String> {
    let mut s = site.trim().to_string();
    if s.is_empty() {
        return None;
    }
    if !s.to_lowercase().starts_with("http") {
        s = format!("https://{s}");
    }
    let url = url::Url::parse(&s).ok()?;
    let host = url.host_str().filter(|h| !h.is_empty())?;
    if url.scheme() != "https" {
        return None;
    }
    let mut path = url.path().to_string();
    if host.to_lowercase().ends_with(".atlassian.net") {
        path.clear();
    } else {
        for marker in ["/browse/", "/secure/", "/projects/", "/issues/", "/rest/", "/plugins/", "/servicedesk/"] {
            if let Some(i) = path.find(marker) {
                path.truncate(i);
            }
        }
    }
    while path.ends_with('/') {
        path.pop();
    }
    let authority = match url.port() {
        Some(p) => format!("{host}:{p}"),
        None => host.to_string(),
    };
    Some(format!("https://{authority}{path}"))
}

pub fn plain_text(html: &str) -> String {
    static RULES: LazyLock<Vec<(Regex, &'static str)>> = LazyLock::new(|| {
        [(r"(?i)<br\s*/?>", "\n"), (r"(?i)</[uo]l>(\s*</li>)", "$1"), (r"(?i)</[uo]l>", "\n"), (r"(?i)</(p|div|h[1-6]|tr|table|blockquote|pre)>", "\n"), (r"(?i)<li[^>]*>", "\n• "), (r"(?i)</t[dh]>", " · "), (r"(?i)<[^>]+>", "")]
            .into_iter()
            .map(|(p, r)| (Regex::new(p).expect("jira html regex"), r))
            .collect()
    });
    static SPACES: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"[ \t\x{00A0}]+").expect("spaces regex"));
    let mut s = collapse_whitespace(html);
    for (re, with) in RULES.iter() {
        s = re.replace_all(&s, *with).into_owned();
    }
    s = decode_entities(&s);
    let mut out: Vec<String> = vec![];
    for line in s.split('\n') {
        let mut l = SPACES.replace_all(line, " ").trim_matches(is_inline_space).to_string();
        while let Some(rest) = l.strip_suffix('·') {
            l = rest.trim_matches(is_inline_space).to_string();
        }
        while let Some(rest) = l.strip_prefix('·') {
            l = rest.trim_matches(is_inline_space).to_string();
        }
        if l.is_empty() && out.last().is_none_or(|p| p.is_empty()) {
            continue;
        }
        out.push(l);
    }
    out.join("\n").replace('\u{1}', "\n").trim().to_string()
}

pub fn rich_text(html: &str, base: &str) -> String {
    static ANCHOR: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?is)<a(\s(?:[^>"']|"[^"]*"|'[^']*')*)?>(.*?)</a\s*>"#).expect("anchor regex"));
    let mut links: Vec<String> = vec![];
    let clean = html.replace(['\u{2}', '\u{3}'], "");
    let marked = ANCHOR.replace_all(&clean, |c: &regex::Captures| {
        let inner = c.get(2).map(|m| m.as_str()).unwrap_or_default();
        let Some(url) = c.get(1).and_then(|m| href(m.as_str())).and_then(|raw| link_address(&raw, base)) else { return inner.to_string() };
        let title = plain_text(inner).replace('\n', " ");
        let title = if title.is_empty() { url.clone() } else { title };
        links.push(format!("[{}]({url})", title.replace('[', "(").replace(']', ")")));
        let space = |edge: bool| if edge { " " } else { "" };
        format!("{}\u{2}{}\u{3}{}", space(inner.starts_with(char::is_whitespace)), links.len() - 1, space(inner.ends_with(char::is_whitespace)))
    });
    let mut out = plain_text(&marked);
    for (i, link) in links.iter().enumerate() {
        out = out.replace(&format!("\u{2}{i}\u{3}"), link);
    }
    out
}

fn href(attributes: &str) -> Option<String> {
    static ATTRIBUTE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"([^\s=/"']+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"']+)))?"#).expect("attribute regex"));
    let found = ATTRIBUTE.captures_iter(attributes).find(|c| c[1].eq_ignore_ascii_case("href"))?;
    let raw = found.get(2).or(found.get(3)).or(found.get(4))?.as_str().trim();
    Some(decode_entities(raw)).filter(|r| !r.is_empty())
}

fn link_address(raw: &str, base: &str) -> Option<String> {
    let (url, text) = match url::Url::parse(raw) {
        Ok(url) => {
            let text = if raw.contains("://") || url.scheme() == "mailto" { raw.to_string() } else { url.to_string() };
            (url, text)
        }
        Err(url::ParseError::RelativeUrlWithoutBase) => {
            let url = url::Url::parse(base).ok()?.join("/").ok()?.join(raw).ok()?;
            let text = url.to_string();
            (url, text)
        }
        Err(_) => return None,
    };
    if !matches!(url.scheme(), "http" | "https" | "mailto") {
        return None;
    }
    let text: String = text.chars().filter(|c| !c.is_control()).collect();
    Some(text.replace(char::is_whitespace, "%20").replace('(', "%28").replace(')', "%29"))
}

pub fn text_parts(text: &str) -> Vec<TextPart> {
    static LINK: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?i)\[([^\[\]\n]+)\]\(((?:https?://|mailto:)[^\s()]+)\)|https?://[^\s<>"]+"#).expect("link regex"));
    let plain = |s: &str| TextPart { text: s.to_string(), url: None };
    let mut out: Vec<TextPart> = vec![];
    let mut last = 0;
    for c in LINK.captures_iter(text) {
        let whole = c.get(0).expect("whole match");
        let (title, address, end) = match (c.get(1), c.get(2)) {
            (Some(t), Some(u)) => (t.as_str(), u.as_str(), whole.end()),
            _ => {
                let bare = trim_address(whole.as_str());
                (bare, bare, whole.start() + bare.len())
            }
        };
        if url::Url::parse(address).is_err() {
            continue;
        }
        if whole.start() > last {
            out.push(plain(&text[last..whole.start()]));
        }
        out.push(TextPart { text: title.to_string(), url: Some(address.to_string()) });
        last = end;
    }
    if last < text.len() {
        out.push(plain(&text[last..]));
    }
    out
}

fn trim_address(raw: &str) -> &str {
    let mut s = raw;
    loop {
        let next = s.trim_end_matches(['.', ',', ';', ':', '!', '?']);
        let next = if next.contains('(') { next } else { next.trim_end_matches(')') };
        if next.len() == s.len() {
            return s;
        }
        s = next;
    }
}

fn is_inline_space(c: char) -> bool {
    c == '\t' || (c.is_whitespace() && !matches!(c, '\n' | '\r' | '\u{b}' | '\u{c}' | '\u{85}' | '\u{2028}' | '\u{2029}'))
}

fn collapse_whitespace(html: &str) -> String {
    static PRE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?is)<pre[^>]*>.*?</pre>").expect("pre regex"));
    static WS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\s+").expect("whitespace regex"));
    let mut out = String::new();
    let mut last = 0;
    for m in PRE.find_iter(html) {
        out.push_str(&WS.replace_all(&html[last..m.start()], " "));
        out.push_str(&m.as_str().replace('\n', "\u{1}"));
        last = m.end();
    }
    out.push_str(&WS.replace_all(&html[last..], " "));
    out
}

fn s(v: &Value, path: &[&str]) -> Option<String> {
    let mut cur = v;
    for p in path {
        cur = cur.get(p)?;
    }
    cur.as_str().map(str::to_string)
}

fn id_text(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.trim().to_string()).filter(|s| !s.is_empty()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

fn parse_date(raw: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_str(raw, "%Y-%m-%dT%H:%M:%S%.f%z").or_else(|_| DateTime::parse_from_rfc3339(raw)).ok().map(|d| d.with_timezone(&Utc))
}

pub fn parse_issue(o: &Value, base: &str) -> JiraIssue {
    let key = s(o, &["key"]).unwrap_or_default();
    let f = o.get("fields").cloned().unwrap_or(Value::Null);
    let rendered = s(o, &["renderedFields", "description"]);
    let kind = s(&f, &["issuetype", "name"]);
    let parent = f.get("parent").and_then(|p| parse_related(p, base));
    JiraIssue {
        summary: s(&f, &["summary"]).unwrap_or_default(),
        status: s(&f, &["status", "name"]).unwrap_or_default(),
        status_category: s(&f, &["status", "statusCategory", "key"]).unwrap_or_default(),
        status_id: f.get("status").and_then(|v| v.get("id")).and_then(id_text),
        is_subtask: f.get("issuetype").and_then(|t| t.get("subtask")).and_then(|v| v.as_bool()).unwrap_or_else(|| kind.as_deref().is_some_and(|k| k.to_lowercase().contains("sub"))),
        kind,
        priority: s(&f, &["priority", "name"]),
        assignee: s(&f, &["assignee", "displayName"]),
        assignee_id: s(&f, &["assignee", "accountId"]).or_else(|| s(&f, &["assignee", "name"])).filter(|id| !id.is_empty()),
        assignee_avatar: s(&f, &["assignee", "avatarUrls", "48x48"]),
        reporter: s(&f, &["reporter", "displayName"]),
        description: rendered.map(|h| rich_text(&h, base)).unwrap_or_else(|| s(&f, &["description"]).unwrap_or_default()),
        url: format!("{base}/browse/{key}"),
        updated: s(&f, &["updated"]).and_then(|u| parse_date(&u)),
        parent_key: s(&f, &["parent", "key"]),
        parent_summary: s(&f, &["parent", "fields", "summary"]),
        connection_id: None,
        parent: parent.map(Box::new),
        subtasks: f.get("subtasks").and_then(|v| v.as_array()).map(|list| list.iter().filter_map(|i| parse_related(i, base)).collect()).unwrap_or_default(),
        links: f.get("issuelinks").and_then(|v| v.as_array()).map(|list| list.iter().filter_map(|l| parse_link(l, base)).collect()).unwrap_or_default(),
        labels: f.get("labels").and_then(|v| v.as_array()).map(|list| list.iter().filter_map(|l| l.as_str()).map(str::to_string).collect()).unwrap_or_default(),
        key,
    }
}

fn issue_answer(o: &Value, base: &str) -> ApiResult<JiraIssue> {
    let known = s(o, &["key"]).is_some_and(|k| !k.trim().is_empty()) && o.get("fields").is_some_and(Value::is_object);
    if known {
        Ok(parse_issue(o, base))
    } else {
        Err(ApiError::new(BAD_ANSWER))
    }
}

fn parse_related(o: &Value, base: &str) -> Option<JiraIssue> {
    s(o, &["key"]).filter(|k| !k.is_empty())?;
    Some(parse_issue(o, base))
}

fn parse_link(o: &Value, base: &str) -> Option<JiraIssueLink> {
    let related = |field: &str| o.get(field).and_then(|i| parse_related(i, base));
    let (issue, direction) = match related("outwardIssue") {
        Some(issue) => (issue, "outward"),
        None => (related("inwardIssue")?, "inward"),
    };
    let text = |field: &str| s(o, &["type", field]).map(|t| t.trim().to_string()).filter(|t| !t.is_empty());
    Some(JiraIssueLink { relation: text(direction).or_else(|| text("name")).unwrap_or_else(|| "relates to".into()), issue })
}

pub fn parse_children(page: &Value, base: &str) -> (Vec<JiraIssue>, Option<String>) {
    let issues = page.get("issues").and_then(|v| v.as_array()).map(|list| list.iter().filter_map(|i| parse_related(i, base)).collect()).unwrap_or_default();
    let last = page.get("isLast").and_then(|l| l.as_bool()) == Some(true);
    (issues, s(page, &["nextPageToken"]).filter(|t| !last && !t.is_empty()))
}

fn escape(raw: &str) -> String {
    percent_encoding::utf8_percent_encode(raw, ESCAPED).to_string()
}

fn path_key(key: &str) -> ApiResult<String> {
    if is_issue_key(key) {
        Ok(escape(key))
    } else {
        Err(ApiError::new("Invalid Jira work item key"))
    }
}

fn children_path(endpoint: &str, key: &str) -> String {
    format!("{endpoint}?jql={}&fields={CHILD_FIELDS}&maxResults={CHILDREN_PAGE}", escape(&format!("parent = \"{key}\" ORDER BY created ASC")))
}

async fn collect_children<F, R>(key: &str, base: &str, get: F) -> ApiResult<Children>
where
    F: Fn(String) -> R,
    R: Future<Output = ApiResult<Value>>,
{
    path_key(key)?;
    let first = children_path(CHILD_SEARCH, key);
    let mut page = match get(first.clone()).await {
        Ok(page) => page,
        Err(e) if matches!(e.status, 404 | 405 | 410) => return collect_children_legacy(key, base, get).await,
        Err(e) => return Err(e),
    };
    let mut issues = vec![];
    let mut pages = 1;
    loop {
        let (found, next) = parse_children(&page, base);
        issues.extend(found);
        let Some(token) = next else { return Ok(Children { issues, truncated: false, failed: false }) };
        if pages == CHILDREN_PAGES {
            return Ok(Children { issues, truncated: true, failed: false });
        }
        page = get(format!("{first}&nextPageToken={}", escape(&token))).await?;
        pages += 1;
    }
}

async fn collect_children_legacy<F, R>(key: &str, base: &str, get: F) -> ApiResult<Children>
where
    F: Fn(String) -> R,
    R: Future<Output = ApiResult<Value>>,
{
    let path = children_path(CHILD_SEARCH_LEGACY, key);
    let mut issues = vec![];
    let mut start = 0;
    let mut more = true;
    for _ in 0..CHILDREN_PAGES {
        let page = get(if start == 0 { path.clone() } else { format!("{path}&startAt={start}") }).await?;
        issues.extend(parse_children(&page, base).0);
        let count = page.get("issues").and_then(|v| v.as_array()).map_or(0, Vec::len);
        start += count;
        more = count > 0 && page.get("total").and_then(|t| t.as_u64()).is_some_and(|total| (start as u64) < total);
        if !more {
            break;
        }
    }
    Ok(Children { issues, truncated: more, failed: false })
}

async fn until_free(held: &AtomicBool) {
    while held.load(Ordering::SeqCst) {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn fixture_answer(fixture: &Value, method: &str, path: &str) -> (u16, Vec<u8>) {
    if method == "GET" {
        return fixture_reply(fixture, path);
    }
    let route = path.split('?').next().unwrap_or(path);
    fixture.get(format!("{method} {route}")).map_or_else(|| (404, b"{}".to_vec()), fixture_entry)
}

fn fixture_reply(fixture: &Value, path: &str) -> (u16, Vec<u8>) {
    let (route, query) = path.split_once('?').unwrap_or((path, ""));
    let state = url::form_urlencoded::parse(query.as_bytes()).find(|(k, _)| k == "state").map(|(_, v)| format!("{route}?state={v}"));
    if let Some(entry) = state.and_then(|name| fixture.get(name)) {
        return fixture_entry(entry);
    }
    let name = if route == CHILD_SEARCH || route == CHILD_SEARCH_LEGACY {
        let jql = url::form_urlencoded::parse(query.as_bytes()).find(|(k, _)| k == "jql").map(|(_, v)| v.into_owned()).unwrap_or_default();
        format!("children:{}", jql.split('"').nth(1).unwrap_or_default())
    } else {
        route.to_string()
    };
    fixture.get(&name).or_else(|| fixture.get(format!("GET {name}"))).map_or_else(|| (404, b"{}".to_vec()), fixture_entry)
}

fn fixture_entry(entry: &Value) -> (u16, Vec<u8>) {
    let status = entry.get("status").and_then(|v| v.as_u64()).and_then(|v| u16::try_from(v).ok()).unwrap_or(200);
    (status, entry.get("body").filter(|b| !b.is_null()).map(|b| b.to_string().into_bytes()).unwrap_or_default())
}

pub fn parse_transitions(o: &Value) -> Vec<JiraTransition> {
    o.get("transitions")
        .and_then(|t| t.as_array())
        .map(|list| {
            list.iter()
                .filter_map(|t| {
                    let id = s(t, &["id"])?;
                    let name = s(t, &["name"])?;
                    Some(JiraTransition { to: s(t, &["to", "name"]).unwrap_or_else(|| name.clone()), to_category: s(t, &["to", "statusCategory", "key"]).unwrap_or_default(), to_id: t.get("to").and_then(|to| to.get("id")).and_then(id_text), fields: parse_required(t), id, name })
                })
                .collect()
        })
        .unwrap_or_default()
}

pub fn error_message(status: u16, body: &[u8]) -> String {
    let obj: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
    let message = obj.get("errorMessages").and_then(|m| m.as_array()).and_then(|m| m.first()).and_then(|m| m.as_str()).map(str::to_string).or_else(|| s(&obj, &["message"]));
    match status {
        401 => "Jira rejected the credentials (401). Check the email and API token.".into(),
        403 => message.unwrap_or_else(|| "No permission in Jira (403)".into()),
        404 => message.unwrap_or_else(|| "Not found in Jira (404)".into()),
        _ => format!("Jira {status}: {}", message.unwrap_or_else(|| reqwest::StatusCode::from_u16(status).ok().and_then(|c| c.canonical_reason()).unwrap_or("error").to_string())),
    }
}

fn field_texts(status: u16, body: &[u8]) -> Option<String> {
    let obj: Value = serde_json::from_slice(body).unwrap_or(Value::Null);
    let explained = obj.get("errorMessages").and_then(|m| m.as_array()).is_some_and(|m| m.iter().any(|m| m.as_str().is_some_and(|m| !m.trim().is_empty())));
    let fields: Vec<&str> = obj.get("errors").and_then(|e| e.as_object()).map(|e| e.values().filter_map(|v| v.as_str()).map(str::trim).filter(|v| !v.is_empty()).collect()).unwrap_or_default();
    (status != 401 && !explained && !fields.is_empty()).then(|| fields.join(" "))
}

fn transition_error(status: u16, body: &[u8]) -> String {
    field_texts(status, body).map(|texts| format!("{texts} Finish this change in Jira.")).unwrap_or_else(|| error_message(status, body))
}

fn transition_accepted(status: u16, body: &[u8]) -> ApiResult<()> {
    if status == 204 || body.is_empty() {
        Ok(())
    } else {
        Err(ApiError::new(WEB_PAGE))
    }
}

#[derive(Clone, Debug)]
pub struct Client {
    pub base: String,
    authorization: String,
    #[cfg(test)]
    script: Option<script::Script>,
}

impl Client {
    pub fn new(base: String, authorization: String) -> Self {
        Client {
            base,
            authorization,
            #[cfg(test)]
            script: None,
        }
    }

    async fn request(&self, path: &str, method: reqwest::Method, body: Option<Value>) -> ApiResult<(u16, Vec<u8>)> {
        let explain = if method == reqwest::Method::GET { error_message } else { transition_error };
        self.send(path, method, body, explain).await
    }

    async fn send(&self, path: &str, method: reqwest::Method, body: Option<Value>, explain: fn(u16, &[u8]) -> String) -> ApiResult<(u16, Vec<u8>)> {
        let full = format!("{}{path}", self.base);
        let base_host = url::Url::parse(&self.base).ok().and_then(|u| u.host_str().map(str::to_string));
        let parsed = url::Url::parse(&full).map_err(|_| ApiError::new("Invalid Jira address"))?;
        if parsed.scheme() != "https" || parsed.host_str().map(str::to_string) != base_host {
            return Err(ApiError::new("Invalid Jira address"));
        }
        #[cfg(test)]
        if let Some(script) = &self.script {
            let (status, bytes) = script.answer(method.as_str(), path, body.as_ref())?;
            return if (200..300).contains(&status) { Ok((status, bytes)) } else { Err(ApiError::with_status(explain(status, &bytes), status)) };
        }
        if let Some(fixture) = FIXTURE.get() {
            if method != reqwest::Method::GET {
                until_free(&FIXTURE_HELD).await;
            }
            let (status, bytes) = fixture_answer(fixture, method.as_str(), path);
            if !(200..300).contains(&status) {
                return Err(ApiError::with_status(explain(status, &bytes), status));
            }
            return Ok((status, bytes));
        }
        let mut probe = crate::diagnostics::begin_rest(method.as_str(), &full);
        let mut req = http_client()
            .request(method, parsed)
            .timeout(Duration::from_secs(30))
            .header("Authorization", &self.authorization)
            .header("Accept", "application/json")
            .header("X-Atlassian-Token", "no-check");
        if let Some(body) = body {
            req = req.json(&body);
        }
        let (status, bytes) = probed_get(&mut probe, req).await.map_err(|e| e.with_kind(ErrorKind::Network))?;
        if !status.is_success() {
            return probe.track(Err(ApiError::with_status(explain(status.as_u16(), &bytes), status.as_u16())));
        }
        Ok((status.as_u16(), bytes))
    }

    async fn write(&self, path: &str, method: reqwest::Method, body: Value, explain: fn(u16, &[u8]) -> String) -> ApiResult<(u16, Vec<u8>)> {
        self.send(path, method, Some(body), explain).await.map_err(|e| if e.kind == ErrorKind::Network && e.message == REQUEST_TIMEOUT { ApiError::new(TIMED_OUT) } else { e })
    }

    async fn json(&self, path: &str) -> ApiResult<Value> {
        let (_, bytes) = self.request(path, reqwest::Method::GET, None).await?;
        serde_json::from_slice::<Value>(&bytes).ok().filter(|v| v.is_object()).ok_or_else(|| ApiError::new(WEB_PAGE))
    }

    pub async fn project_keys(&self) -> ApiResult<Vec<String>> {
        let mut keys: Vec<String> = vec![];
        let mut start = 0usize;
        loop {
            let o = match self.json(&format!("/rest/api/3/project/search?startAt={start}&maxResults=50")).await {
                Ok(o) => o,
                Err(e) if e.status == 404 => {
                    let (_, bytes) = self.request("/rest/api/2/project", reqwest::Method::GET, None).await?;
                    let list: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
                    return Ok(list.as_array().map(|a| a.iter().filter_map(|p| s(p, &["key"])).collect()).unwrap_or_default());
                }
                Err(e) => return Err(e),
            };
            let values = o.get("values").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            keys.extend(values.iter().filter_map(|p| s(p, &["key"])));
            start += values.len();
            let total = o.get("total").and_then(|t| t.as_u64()).map(|t| t as usize).unwrap_or(keys.len());
            if values.is_empty() || o.get("isLast").and_then(|l| l.as_bool()) == Some(true) || start >= total || start > 5000 {
                break;
            }
        }
        Ok(keys)
    }

    pub async fn myself(&self) -> ApiResult<String> {
        let o = self.json("/rest/api/2/myself").await?;
        Ok(s(&o, &["displayName"]).or_else(|| s(&o, &["name"])).unwrap_or_else(|| "Jira".into()))
    }

    pub async fn issue(&self, key: &str) -> ApiResult<JiraIssue> {
        let o = self.json(&format!("/rest/api/2/issue/{}?fields={ISSUE_FIELDS}&expand=renderedFields", path_key(key)?)).await?;
        issue_answer(&o, &self.base)
    }

    pub async fn children(&self, key: &str) -> ApiResult<Children> {
        collect_children(key, &self.base, |path| {
            let client = self.clone();
            async move { client.json(&path).await }
        })
        .await
    }

    pub async fn transitions(&self, key: &str) -> ApiResult<Vec<JiraTransition>> {
        let o = self.json(&format!("/rest/api/2/issue/{}/transitions?expand=transitions.fields", path_key(key)?)).await?;
        Ok(parse_transitions(&o))
    }

    pub async fn transition(&self, key: &str, id: &str) -> ApiResult<()> {
        let (status, body) = self.write(&format!("/rest/api/2/issue/{}/transitions", path_key(key)?), reqwest::Method::POST, json!({ "transition": { "id": id } }), transition_error).await?;
        transition_accepted(status, &body)
    }
}

thread_local! {
    static TOKENS: RefCell<HashMap<String, Option<String>>> = RefCell::new(HashMap::new());
    static CACHE: RefCell<HashMap<String, HashMap<String, (JiraIssue, Instant)>>> = RefCell::new(HashMap::new());
    static CHANGED: Signal<()> = const { Signal::new() };
    static PUBLISHED: Signal<StatusChange> = const { Signal::new() };
}

pub fn on_publish(f: impl Fn(&StatusChange) -> bool + 'static) {
    PUBLISHED.with(|s| s.connect(f));
}

pub fn publish(change: &StatusChange) {
    remember_status(change);
    store::adopt(change);
    backlog::adopt(change);
    PUBLISHED.with(|s| s.emit(change));
}

pub fn on_change(f: impl Fn(&()) -> bool + 'static) {
    CHANGED.with(|s| s.connect(f));
}

pub fn changed() {
    store::sync_connections();
    CHANGED.with(|s| s.emit(&()));
}

pub fn connections() -> Vec<JiraConnection> {
    settings::read(|s| s.jira_connections.clone())
}

pub fn connection(id: Option<&str>) -> Option<JiraConnection> {
    let id = id?;
    connections().into_iter().find(|c| c.id == id)
}

pub fn is_configured() -> bool {
    settings::read(|s| !s.jira_connections.is_empty())
}

pub fn has_several() -> bool {
    settings::read(|s| s.jira_connections.len() > 1)
}

pub fn org_overrides() -> HashMap<String, String> {
    settings::read(|s| s.jira_overrides_org.clone())
}

pub fn repo_overrides() -> HashMap<String, String> {
    settings::read(|s| s.jira_overrides_repo.clone())
}

pub fn resolve(issue_key: &str, repo: Option<&RepoRef>) -> Option<String> {
    settings::read(|s| route(issue_key, repo, &s.jira_connections, &s.jira_overrides_org, &s.jira_overrides_repo, &s.jira_learned)).map(|(id, _)| id)
}

pub fn override_for(repo: &RepoRef) -> (Option<String>, Option<String>) {
    settings::read(|s| (s.jira_overrides_repo.get(&repo.full().to_lowercase()).cloned(), s.jira_overrides_org.get(&repo.owner.to_lowercase()).cloned()))
}

pub fn set_repo_override(id: Option<String>, repo: &RepoRef) {
    let key = repo.full().to_lowercase();
    settings::update(|s| match id {
        Some(id) => {
            s.jira_overrides_repo.insert(key, id);
        }
        None => {
            s.jira_overrides_repo.remove(&key);
        }
    });
    changed();
}

pub fn set_org_override(id: Option<String>, org: &str) {
    let key = org.to_lowercase();
    settings::update(|s| match id {
        Some(id) => {
            s.jira_overrides_org.insert(key, id);
        }
        None => {
            s.jira_overrides_org.remove(&key);
        }
    });
    changed();
}

pub fn connection_for_repo(repo: &RepoRef) -> Option<String> {
    let (by_repo, by_org) = override_for(repo);
    by_repo.or(by_org).or_else(|| {
        let list = connections();
        if list.len() == 1 {
            list.first().map(|c| c.id.clone())
        } else {
            None
        }
    })
}

pub fn known_token(id: &str) -> Option<bool> {
    TOKENS.with(|t| t.borrow().get(id).map(|v| v.is_some()))
}

pub async fn token(id: &str) -> Option<String> {
    if let Some(hit) = TOKENS.with(|t| t.borrow().get(id).cloned()) {
        return hit;
    }
    let value = crate::rt::run(secret::load(settings::config_dir(), token_account(id))).await;
    TOKENS.with(|t| t.borrow_mut().insert(id.to_string(), value.clone()));
    value
}

pub async fn client(id: Option<&str>) -> Option<Client> {
    let c = connection(id)?;
    let base = c.base()?;
    let token = token(&c.id).await?;
    Some(Client::new(base, authorization(&c.email, &token)))
}

pub async fn client_for(issue: &JiraIssue) -> ApiResult<Client> {
    let missing = || ApiError::new("Jira isn't connected");
    let c = connection(issue.connection_id.as_deref()).filter(|c| on_site(c, issue)).ok_or_else(missing)?;
    client(Some(&c.id)).await.ok_or_else(|| missing_token(&c)).and_then(|client| if c.base().as_ref() == Some(&client.base) { Ok(client) } else { Err(missing()) })
}

async fn validated(id: &str, name: &str, site: &str, email: &str, token: &str) -> ApiResult<JiraConnection> {
    let site = site.trim().to_string();
    let email = email.trim().to_string();
    let secret_value = token.trim().to_string();
    let Some(base) = base_url(&site) else { return Err(ApiError::new("Enter your Jira address, for example acme.atlassian.net")) };
    if secret_value.is_empty() {
        return Err(ApiError::new("Enter an API token"));
    }
    let client = Client::new(base.clone(), authorization(&email, &secret_value));
    let me = crate::rt::run(async move { client.myself().await }).await?;
    if crate::rt::run(secret::save(settings::config_dir(), token_account(id), secret_value.clone())).await == secret::Saved::Failed {
        return Err(ApiError::new("Couldn't store the Jira token"));
    }
    TOKENS.with(|t| t.borrow_mut().insert(id.to_string(), Some(secret_value)));
    let label = name.trim();
    let host = url::Url::parse(&base).ok().and_then(|u| u.host_str().map(str::to_string)).unwrap_or_else(|| "Jira".into());
    Ok(JiraConnection { id: id.to_string(), name: if label.is_empty() { short_name(&host) } else { label.to_string() }, site: base, email, display_name: Some(me), project_keys: vec![], projects_updated: None })
}

fn save_connections(list: Vec<JiraConnection>) {
    settings::update(|s| {
        s.jira_connections = list;
        s.jira_connections_saved = true;
    });
}

pub async fn add(name: &str, site: &str, email: &str, token: &str) -> ApiResult<JiraConnection> {
    let id = uuid::Uuid::new_v4().to_string().to_lowercase();
    let c = validated(&id, name, site, email, token).await?;
    let mut list = connections();
    list.push(c.clone());
    save_connections(list);
    changed();
    refresh_projects(&id).await;
    Ok(connection(Some(&id)).unwrap_or(c))
}

pub async fn update(id: &str, name: &str, site: &str, email: &str, new_token: Option<String>) -> ApiResult<()> {
    let Some(old) = connection(Some(id)) else { return Ok(()) };
    let fresh = new_token.map(|t| t.trim().to_string()).filter(|t| !t.is_empty());
    let secret_value = match fresh {
        Some(t) => t,
        None => token(id).await.unwrap_or_default(),
    };
    let mut c = validated(id, name, site, email, &secret_value).await?;
    let moved = old.base() != base_url(site) || old.email != email.trim();
    c.project_keys = old.project_keys;
    c.projects_updated = old.projects_updated;
    let list = connections().into_iter().map(|x| if x.id == id { c.clone() } else { x }).collect();
    save_connections(list);
    CACHE.with(|cache| cache.borrow_mut().remove(id));
    if moved {
        store::forget_connection(id);
        editing::forget_me(id);
    }
    changed();
    refresh_projects(id).await;
    Ok(())
}

pub fn remove(id: &str) {
    TOKENS.with(|t| t.borrow_mut().remove(id));
    CACHE.with(|c| c.borrow_mut().remove(id));
    store::forget_connection(id);
    editing::forget_me(id);
    let list = connections().into_iter().filter(|c| c.id != id).collect();
    save_connections(list);
    settings::update(|s| {
        s.jira_overrides_org.retain(|_, v| v != id);
        s.jira_overrides_repo.retain(|_, v| v != id);
        s.jira_learned.retain(|_, v| v != id);
    });
    let account = token_account(id);
    crate::rt::spawn_local(async move { crate::rt::run(secret::delete(settings::config_dir(), account)).await });
    changed();
}

pub async fn refresh_projects(id: &str) {
    let Some(client) = client(Some(id)).await else { return };
    let Ok(mut keys) = crate::rt::run(async move { client.project_keys().await }).await else { return };
    keys.sort();
    keys.dedup();
    let now = Utc::now().timestamp();
    let mut list = connections();
    let Some(c) = list.iter_mut().find(|c| c.id == id) else { return };
    c.project_keys = keys;
    c.projects_updated = Some(now);
    save_connections(list);
    changed();
}

pub async fn refresh_all(older_than_secs: i64) {
    let now = Utc::now().timestamp();
    for c in connections() {
        if now - c.projects_updated.unwrap_or(0) >= older_than_secs {
            refresh_projects(&c.id).await;
        }
    }
}

pub async fn fetch_issue(key: &str, repo: Option<&RepoRef>) -> ApiResult<JiraIssue> {
    let started = Instant::now();
    if let Some(id) = resolve(key, repo) {
        if let Some(client) = client(Some(&id)).await {
            let k = key.to_string();
            let issue = crate::rt::run(async move { client.issue(&k).await }).await?.with_connection(Some(&id));
            remember_reply(&issue, started);
            return Ok(issue);
        }
    }
    let mut last = ApiError::new(format!("No Jira connection has {key}"));
    for c in connections() {
        let Some(client) = client(Some(&c.id)).await else { continue };
        let k = key.to_string();
        match crate::rt::run(async move { client.issue(&k).await }).await {
            Ok(issue) => {
                let issue = issue.with_connection(Some(&c.id));
                let project = project_key(key);
                settings::update(|s| {
                    s.jira_learned.insert(project, c.id.clone());
                });
                remember_reply(&issue, started);
                return Ok(issue);
            }
            Err(e) => last = e,
        }
    }
    Err(last)
}

pub async fn load_detail(target: JiraIssue, preferred: Option<String>) -> Detail {
    let started = Instant::now();
    let tried = candidates(&target, preferred.as_deref(), &connections());
    let host = tried.first().map(JiraConnection::host).unwrap_or_default();
    let mut failures = vec![];
    for c in &tried {
        let Some(client) = client(Some(&c.id)).await else {
            failures.push(missing_token(c));
            continue;
        };
        let key = target.key.clone();
        match crate::rt::run(async move { client.issue(&key).await }).await {
            Ok(issue) => {
                let issue = issue.with_connection(Some(&c.id));
                remember_reply(&issue, started);
                return Detail::Loaded(Box::new(issue));
            }
            Err(e) => failures.push(e),
        }
    }
    detail_outcome(&failures, &host, !tried.is_empty())
}

pub async fn load_children(issue: JiraIssue) -> Children {
    let found = match client_for(&issue).await {
        Ok(client) => {
            let key = issue.key.clone();
            crate::rt::run(async move { client.children(&key).await }).await.ok()
        }
        Err(_) => None,
    };
    family_of(found, &issue)
}

pub fn cached(key: &str, repo: Option<&RepoRef>) -> Option<JiraIssue> {
    let ids = match resolve(key, repo) {
        Some(id) => vec![id],
        None => connections().into_iter().map(|c| c.id).collect(),
    };
    CACHE.with(|c| {
        let c = c.borrow();
        ids.iter().find_map(|id| c.get(id).and_then(|m| m.get(key)).filter(|(_, at)| at.elapsed() < CACHE_TTL).map(|(i, _)| i.clone()))
    })
}

pub fn clear_cache() {
    CACHE.with(|c| c.borrow_mut().clear());
}

pub fn remember(issue: &JiraIssue) {
    let Some(id) = issue.connection_id.clone() else { return };
    CACHE.with(|c| c.borrow_mut().entry(id).or_default().insert(issue.key.clone(), (issue.clone(), Instant::now())));
}

fn remember_reply(issue: &JiraIssue, started: Instant) {
    let Some(id) = issue.connection_id.clone() else { return };
    if !connection(Some(&id)).is_some_and(|c| on_site(&c, issue)) {
        return;
    }
    CACHE.with(|c| {
        let mut c = c.borrow_mut();
        let known = c.entry(id).or_default();
        if !known.get(&issue.key).is_some_and(|(_, at)| *at > started) {
            known.insert(issue.key.clone(), (issue.clone(), started));
        }
    });
}

pub fn remember_status(change: &StatusChange) {
    let Some(id) = &change.issue.connection_id else { return };
    if change.complete {
        if change.before != change.issue.url {
            CACHE.with(|c| c.borrow_mut().values_mut().for_each(|known| known.retain(|_, (i, _)| i.url != change.before)));
        }
        return remember(&change.issue);
    }
    CACHE.with(|c| {
        if let Some((issue, at)) = c.borrow_mut().get_mut(id).and_then(|m| m.get_mut(&change.issue.key)) {
            change.mark(issue);
            *at = Instant::now();
        }
    });
}

pub fn header_subtitle(issues: &[JiraIssue]) -> String {
    let mut names: Vec<String> = vec![];
    for i in issues {
        if let Some(c) = connection(i.connection_id.as_deref()) {
            if !names.contains(&c.name) {
                names.push(c.name);
            }
        }
    }
    let list = connections();
    if names.is_empty() && list.len() == 1 {
        return list[0].host();
    }
    names.join(" · ")
}

async fn migrate_legacy() {
    let (site, email, name, empty, saved) = settings::read(|s| (s.jira_site.clone(), s.jira_email.clone(), s.jira_name.clone(), s.jira_connections.is_empty(), s.jira_connections_saved));
    if !empty || saved || site.trim().is_empty() {
        return;
    }
    let Some(token) = crate::rt::run(secret::load(settings::config_dir(), LEGACY_TOKEN_KEY.into())).await else { return };
    let id = uuid::Uuid::new_v4().to_string().to_lowercase();
    if crate::rt::run(secret::save(settings::config_dir(), token_account(&id), token.clone())).await == secret::Saved::Failed {
        return;
    }
    TOKENS.with(|t| t.borrow_mut().insert(id.clone(), Some(token)));
    let host = base_url(&site).and_then(|b| url::Url::parse(&b).ok()).and_then(|u| u.host_str().map(str::to_string));
    let c = JiraConnection { id: id.clone(), name: host.as_deref().map(short_name).unwrap_or_else(|| "Jira".into()), site, email, display_name: name, project_keys: vec![], projects_updated: None };
    save_connections(vec![c]);
    settings::update(|s| s.jira_has_token = false);
    crate::rt::run(secret::delete(settings::config_dir(), LEGACY_TOKEN_KEY.into())).await;
    changed();
    refresh_projects(&id).await;
}

pub fn start() {
    crate::rt::spawn_local(async {
        migrate_legacy().await;
        refresh_all(600).await;
    });
    crate::app::on_refresh(|_| {
        crate::rt::spawn_local(async { refresh_all(600).await });
        true
    });
}

pub fn linked(pr_url: &str) -> Vec<String> {
    settings::read(|s| s.jira_links.get(pr_url).cloned().unwrap_or_default())
}

pub fn set_linked(pr_url: &str, keys: Vec<String>) {
    settings::update(|s| {
        if keys.is_empty() {
            s.jira_links.remove(pr_url);
        } else {
            s.jira_links.insert(pr_url.to_string(), keys);
        }
    });
}

pub fn hidden(pr_url: &str) -> Vec<String> {
    settings::read(|s| s.jira_hidden.get(pr_url).cloned().unwrap_or_default())
}

pub fn set_hidden(pr_url: &str, keys: Vec<String>) {
    settings::update(|s| {
        if keys.is_empty() {
            s.jira_hidden.remove(pr_url);
        } else {
            s.jira_hidden.insert(pr_url.to_string(), keys);
        }
    });
}

pub fn hide(pr_url: &str, key: &str) {
    let mut keys = hidden(pr_url);
    if !keys.iter().any(|k| k == key) {
        keys.push(key.to_string());
    }
    set_hidden(pr_url, keys);
}

pub fn parse_key(raw: &str) -> Option<String> {
    extract(&[&raw.trim().to_uppercase()]).into_iter().next()
}

pub fn link(pr_url: &str, raw: &str) -> Option<String> {
    let key = parse_key(raw)?;
    let mut keys = linked(pr_url);
    if !keys.contains(&key) {
        keys.insert(0, key.clone());
    }
    set_linked(pr_url, keys);
    set_hidden(pr_url, hidden(pr_url).into_iter().filter(|k| *k != key).collect());
    Some(key)
}

pub fn unlink(pr_url: &str, key: &str) {
    set_linked(pr_url, linked(pr_url).into_iter().filter(|k| k != key).collect());
}

pub fn keys_for(pr_url: &str, title: &str, branch: &str, body: &str) -> Vec<String> {
    merge_keys(linked(pr_url), detected(title, branch, body), &hidden(pr_url))
}

fn merge_keys(linked: Vec<String>, detected: Vec<String>, hidden: &[String]) -> Vec<String> {
    let mut out = linked;
    for k in detected {
        if !out.contains(&k) && !hidden.contains(&k) {
            out.push(k);
        }
    }
    out
}

pub const FOLLOW_UP_LIMIT: usize = 500;
const DONE_NAMES: [&str; 5] = ["done", "closed", "resolved", "complete", "completed"];

pub fn open_issues(issues: &[JiraIssue]) -> Vec<JiraIssue> {
    issues.iter().filter(|i| i.status_category.to_lowercase() != "done").cloned().collect()
}

pub fn done_transition(transitions: &[JiraTransition]) -> Option<JiraTransition> {
    let done: Vec<&JiraTransition> = transitions.iter().filter(|t| t.to_category.to_lowercase() == "done").collect();
    done.iter().find(|t| DONE_NAMES.contains(&t.to.to_lowercase().as_str())).or(done.first()).map(|t| (*t).clone())
}

pub fn with_dismissed(mut list: Vec<String>, pr_url: &str) -> Vec<String> {
    if !list.iter().any(|u| u == pr_url) {
        list.push(pr_url.to_string());
    }
    let extra = list.len().saturating_sub(FOLLOW_UP_LIMIT);
    list.drain(..extra);
    list
}

pub fn is_follow_up_dismissed(pr_url: &str) -> bool {
    settings::read(|s| s.jira_follow_up_dismissed.iter().any(|u| u == pr_url))
}

pub fn dismiss_follow_up(pr_url: &str) {
    settings::update(|s| s.jira_follow_up_dismissed = with_dismissed(std::mem::take(&mut s.jira_follow_up_dismissed), pr_url));
}

pub fn ship_step(branch: &str) -> Option<String> {
    let keys = extract(&[&branch.to_uppercase()]);
    let first = keys.first()?;
    let list = keys.join(", ");
    let noun = if keys.len() == 1 { "issue" } else { "issues" };
    Some(format!("The branch refers to Jira {noun} {list}. Start the title with {first} and mention {list} in the description."))
}

#[cfg(test)]
mod script {
    use std::sync::{Arc, Mutex};

    use serde_json::Value;

    use super::{ApiResult, Client};

    pub type Reply = ApiResult<(u16, Vec<u8>)>;
    type Handler = dyn Fn(&str, &str, Option<&Value>) -> Reply + Send + Sync;

    #[derive(Clone)]
    pub struct Script {
        handler: Arc<Handler>,
        asked: Arc<Mutex<Vec<String>>>,
    }

    impl std::fmt::Debug for Script {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("Script")
        }
    }

    impl Script {
        pub fn answer(&self, method: &str, path: &str, body: Option<&Value>) -> Reply {
            self.asked.lock().expect("script").push(match body {
                Some(body) => format!("{method} {path} {body}"),
                None => format!("{method} {path}"),
            });
            (self.handler)(method, path, body)
        }
    }

    impl Client {
        pub fn scripted(handler: impl Fn(&str, &str, Option<&Value>) -> Reply + Send + Sync + 'static) -> Client {
            Client { base: "https://acme.atlassian.net".into(), authorization: String::new(), script: Some(Script { handler: Arc::new(handler), asked: Arc::default() }) }
        }

        pub fn asked(&self) -> Vec<String> {
            self.script.as_ref().map(|s| s.asked.lock().expect("script").clone()).unwrap_or_default()
        }
    }

    pub fn ok(body: Value) -> Reply {
        Ok((200, body.to_string().into_bytes()))
    }

    pub fn block_on<T>(future: impl std::future::Future<Output = T>) -> T {
        tokio::runtime::Builder::new_current_thread().build().expect("runtime").block_on(future)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn follow_up_issue(key: &str, status: &str, category: &str) -> JiraIssue {
        JiraIssue {
            key: key.into(),
            summary: "s".into(),
            status: status.into(),
            status_category: category.into(),
            kind: None,
            priority: None,
            assignee: None,
            assignee_avatar: None,
            reporter: None,
            description: String::new(),
            url: format!("https://x.atlassian.net/browse/{key}"),
            updated: None,
            parent_key: None,
            parent_summary: None,
            connection_id: None,
            ..Default::default()
        }
    }

    fn follow_up_transition(id: &str, name: &str, to: &str, category: &str) -> JiraTransition {
        JiraTransition { id: id.into(), name: name.into(), to: to.into(), to_category: category.into(), ..Default::default() }
    }

    #[test]
    fn follow_up_keeps_issues_that_are_not_done() {
        let issues = [follow_up_issue("A-1", "In Review", "indeterminate"), follow_up_issue("A-2", "Done", "DONE"), follow_up_issue("A-3", "To Do", "new")];
        assert_eq!(open_issues(&issues).iter().map(|i| i.key.as_str()).collect::<Vec<_>>(), vec!["A-1", "A-3"]);
    }

    #[test]
    fn follow_up_prefers_done_named_transition() {
        let transitions = [
            follow_up_transition("1", "Back to progress", "In Progress", "indeterminate"),
            follow_up_transition("2", "Ship it", "Released", "done"),
            follow_up_transition("3", "Finish", "Done", "done"),
        ];
        assert_eq!(done_transition(&transitions).map(|t| t.id), Some("3".into()));
        assert_eq!(done_transition(&transitions[..2]).map(|t| t.id), Some("2".into()));
        assert_eq!(done_transition(&transitions[..1]), None);
        assert_eq!(done_transition(&[follow_up_transition("4", "Close", "Closed", "Done"), follow_up_transition("5", "Finish", "Done", "done")]).map(|t| t.id), Some("4".into()));
    }

    #[test]
    fn follow_up_dismissals_are_deduped_and_capped() {
        let once = with_dismissed(vec![], "https://github.com/o/r/pull/1");
        let twice = with_dismissed(once.clone(), "https://github.com/o/r/pull/1");
        assert_eq!(twice, vec!["https://github.com/o/r/pull/1".to_string()]);
        let full: Vec<String> = (0..FOLLOW_UP_LIMIT).map(|i| format!("u{i}")).collect();
        let capped = with_dismissed(full, "new");
        assert_eq!(capped.len(), FOLLOW_UP_LIMIT);
        assert_eq!(capped.first().map(String::as_str), Some("u1"));
        assert_eq!(capped.last().map(String::as_str), Some("new"));
    }

    #[test]
    fn ship_step_mentions_branch_keys() {
        assert_eq!(ship_step("fix/soc-1235-public-search").as_deref(), Some("The branch refers to Jira issue SOC-1235. Start the title with SOC-1235 and mention SOC-1235 in the description."));
        assert_eq!(ship_step("feat/web-1-and-ops-2").as_deref(), Some("The branch refers to Jira issues WEB-1, OPS-2. Start the title with WEB-1 and mention WEB-1, OPS-2 in the description."));
        assert_eq!(ship_step("feature/login"), None);
    }

    #[test]
    fn extracts_keys_with_boundaries_and_ignore_list() {
        assert_eq!(extract(&["Fix ABC-123 and XY-9, again ABC-123"]), vec!["ABC-123", "XY-9"]);
        assert!(extract(&["UTF-8 SHA-256 RFC-2119 COVID-19 HTTP-2"]).is_empty());
        assert!(extract(&["aABC-12 ABC-12x ABC-0 A-1"]).is_empty());
        assert_eq!(extract(&["xAB_CD-12"]), vec!["CD-12"]);
        assert_eq!(extract(&["(PROJ_2-45)"]), vec!["PROJ_2-45"]);
        assert_eq!(extract(&["ABC-1234567 ABC-12345678"]), vec!["ABC-1234567"]);
    }

    #[test]
    fn detects_title_then_branch_then_body() {
        assert_eq!(detected("Add login", "feature/web-42-login", "Closes OPS-7 and WEB-42"), vec!["WEB-42", "OPS-7"]);
    }

    #[test]
    fn hidden_keys_drop_detected_tickets_but_keep_linked_ones() {
        let v = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(merge_keys(v(&["OPS-1"]), v(&["WEB-2", "OPS-1", "WEB-3"]), &v(&["WEB-2", "OPS-1"])), v(&["OPS-1", "WEB-3"]));
    }

    #[test]
    fn authorization_uses_basic_with_email_and_bearer_without() {
        assert_eq!(authorization("", "tok"), "Bearer tok");
        assert_eq!(authorization("a@b.c", "tok"), format!("Basic {}", base64::engine::general_purpose::STANDARD.encode("a@b.c:tok")));
    }

    #[test]
    fn base_urls_are_https_only() {
        assert_eq!(base_url(" acme.atlassian.net/ ").as_deref(), Some("https://acme.atlassian.net"));
        assert_eq!(base_url("https://jira.corp/").as_deref(), Some("https://jira.corp"));
        assert_eq!(base_url("http://jira.corp"), None);
        assert_eq!(base_url("https://minitok.atlassian.net/jira/software/c/projects/COM/list?jql=project%20%3D%20COM").as_deref(), Some("https://minitok.atlassian.net"));
        assert_eq!(base_url("https://jira.corp/jira/browse/PAY-1").as_deref(), Some("https://jira.corp/jira"));
        assert_eq!(base_url(""), None);
    }

    #[test]
    fn html_descriptions_become_plain_text() {
        assert_eq!(plain_text("<p>Hello&nbsp;<b>world</b></p><ul><li>one</li><li>two &amp; three</li></ul><br/><br/><br/>"), "Hello world\n\n• one\n• two & three");
        assert_eq!(plain_text("<p>Webhooks fail &amp; never retry.</p><ul><li>Add backoff</li></ul>"), "Webhooks fail & never retry.\n\n• Add backoff");
    }

    #[test]
    fn tables_and_panels_become_readable_text() {
        let html = "<p>PR 2 of 2 for</p><div class=\"table-wrap\"><table><tbody><tr><td>\n  <a href=\"x\">COM-1563</a>\n</td><td>\n\n DONE \n</td></tr></tbody></table></div><p>&nbsp;</p><p>Next</p>";
        assert_eq!(plain_text(html), "PR 2 of 2 for\nCOM-1563 · DONE\n\nNext");
    }

    #[test]
    fn preformatted_blocks_keep_their_lines() {
        assert_eq!(plain_text("<p>Run   this:</p><pre>cargo   build\ncargo test</pre><p>Done</p>"), "Run this:\ncargo build\ncargo test\nDone");
    }

    #[test]
    fn parses_issue_and_transitions() {
        let o = json!({
            "key": "WEB-42",
            "fields": {
                "summary": "Login page",
                "status": { "name": "In Progress", "statusCategory": { "key": "indeterminate" } },
                "issuetype": { "name": "Story" },
                "priority": { "name": "High" },
                "assignee": { "displayName": "Ann", "avatarUrls": { "48x48": "https://a/48.png" } },
                "description": "raw",
                "updated": "2024-05-01T10:20:30.000+0200",
                "parent": { "key": "WEB-1", "fields": { "summary": "Accounts epic" } }
            },
            "renderedFields": { "description": "<p>Rendered</p>" }
        });
        let i = parse_issue(&o, "https://acme.atlassian.net");
        assert_eq!(i.url, "https://acme.atlassian.net/browse/WEB-42");
        assert_eq!(i.status_category, "indeterminate");
        assert_eq!(i.description, "Rendered");
        assert_eq!(i.parent_key.as_deref(), Some("WEB-1"));
        assert_eq!(i.parent_summary.as_deref(), Some("Accounts epic"));
        assert_eq!(parse_issue(&json!({ "key": "WEB-2", "fields": { "summary": "x" } }), "https://acme.atlassian.net").parent_key, None);
        assert_eq!(i.assignee_avatar.as_deref(), Some("https://a/48.png"));
        assert_eq!(i.updated.map(|d| d.to_rfc3339()), Some("2024-05-01T08:20:30+00:00".into()));
        let t = parse_transitions(&json!({ "transitions": [{ "id": "31", "name": "Done", "to": { "name": "Done", "statusCategory": { "key": "done" } } }, { "id": "21", "name": "Start", "to": { "name": "In Progress" } }] }));
        assert_eq!(t.len(), 2);
        assert_eq!(t[0].title(), "Done");
        assert_eq!(t[1].title(), "Start → In Progress");
        assert_eq!(t[0].to_category, "done");
    }

    #[test]
    fn routes_by_override_then_project_key_then_learned() {
        let conn = |id: &str, name: &str, keys: &[&str]| JiraConnection { id: id.into(), name: name.into(), site: format!("{id}.atlassian.net"), email: String::new(), display_name: None, project_keys: keys.iter().map(|k| k.to_string()).collect(), projects_updated: None };
        let a = conn("a", "Work A", &["COM", "PAY"]);
        let b = conn("b", "Work B", &["OPS", "PAY"]);
        let both = vec![a.clone(), b];
        let repo = RepoRef::new("Mabrook", "App");
        let map = |pairs: &[(&str, &str)]| pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect::<HashMap<String, String>>();
        let route_in = |key: &str, repo: Option<&RepoRef>, org: &[(&str, &str)], repos: &[(&str, &str)], learned: &[(&str, &str)], list: &[JiraConnection]| route(key, repo, list, &map(org), &map(repos), &map(learned)).map(|(id, _)| id);
        let r = |key: &str, repo: Option<&RepoRef>, org: &[(&str, &str)], repos: &[(&str, &str)], learned: &[(&str, &str)]| route_in(key, repo, org, repos, learned, &both);
        assert_eq!(r("COM-1", None, &[], &[], &[]).as_deref(), Some("a"));
        assert_eq!(r("OPS-12", None, &[], &[], &[]).as_deref(), Some("b"));
        assert_eq!(r("PAY-3", None, &[], &[], &[]), None);
        assert_eq!(r("PAY-3", None, &[], &[], &[("PAY", "b")]).as_deref(), Some("b"));
        assert_eq!(r("NEW-1", None, &[], &[], &[]), None);
        assert_eq!(r("NEW-1", None, &[], &[], &[("NEW", "a")]).as_deref(), Some("a"));
        assert_eq!(r("OPS-1", Some(&repo), &[("mabrook", "a")], &[], &[]).as_deref(), Some("a"));
        assert_eq!(r("OPS-1", Some(&repo), &[("mabrook", "a")], &[("mabrook/app", "b")], &[]).as_deref(), Some("b"));
        assert_eq!(r("OPS-1", Some(&repo), &[("mabrook", "gone")], &[], &[]).as_deref(), Some("b"));
        assert_eq!(route_in("XYZ-9", None, &[], &[], &[], &[a]).as_deref(), Some("a"));
        assert_eq!(project_key("com-12"), "COM");
    }

    #[test]
    fn connection_names_and_subtitles() {
        assert_eq!(short_name("acme.atlassian.net"), "Acme");
        let c = JiraConnection { id: "x".into(), name: "Acme".into(), site: "https://acme.atlassian.net".into(), project_keys: ["A", "B", "C", "D", "E", "F", "G"].iter().map(|k| k.to_string()).collect(), ..Default::default() };
        assert_eq!(c.subtitle(), "acme.atlassian.net · A, B, C, D, E +2");
        assert_eq!(token_account("x"), "jira-token.x");
    }

    #[test]
    fn errors_prefer_jira_messages() {
        assert!(error_message(401, b"{}").contains("credentials"));
        assert_eq!(error_message(404, br#"{"errorMessages":["Issue does not exist"]}"#), "Issue does not exist");
        assert_eq!(error_message(500, b""), "Jira 500: Internal Server Error");
    }

    #[test]
    fn transition_needs_an_empty_answer() {
        assert!(transition_accepted(204, b"").is_ok() && transition_accepted(204, b"<html>").is_ok() && transition_accepted(200, b"").is_ok());
        for body in ["<html><title>Log in</title></html>", "{}", "ok"] {
            let error = transition_accepted(200, body.as_bytes()).expect_err(body);
            assert_eq!(failure_text(&error, "acme.atlassian.net"), "Jira sent a web page instead of data. Check the address: it should be just your site, like acme.atlassian.net.");
        }
    }

    #[test]
    fn transition_errors_name_the_missing_fields() {
        assert_eq!(transition_error(400, br#"{"errorMessages":[],"errors":{"customfield_1":"Team is required.","resolution":"Resolution is required."}}"#), "Team is required. Resolution is required. Finish this change in Jira.");
        assert_eq!(transition_error(400, br#"{"errors":{"resolution":"Resolution is required."}}"#), "Resolution is required. Finish this change in Jira.");
        for (status, body) in [(400, r#"{"errorMessages":["Not allowed"],"errors":{"a":"b"}}"#), (401, r#"{"errors":{"a":"b"}}"#), (404, r#"{"errorMessages":["Issue does not exist"]}"#), (400, r#"{"errorMessages":[],"errors":{}}"#), (500, "")] {
            assert_eq!(transition_error(status, body.as_bytes()), error_message(status, body.as_bytes()));
        }
    }

    #[test]
    fn answers_without_a_key_or_fields_are_failures() {
        for answer in [json!({}), json!({ "fields": { "summary": "x" } }), json!({ "key": " ", "fields": {} }), json!({ "key": 4, "fields": {} }), json!({ "key": "A-1" }), json!({ "key": "A-1", "fields": null }), json!({ "key": "A-1", "fields": [] })] {
            let error = issue_answer(&answer, ACME).expect_err(&answer.to_string());
            assert_eq!(detail_outcome(&[error], "acme.atlassian.net", true), Detail::Failed("Jira isn’t responding properly right now. Try again in a minute.".into()));
        }
        assert_eq!(issue_answer(&json!({ "key": "A-1", "fields": {} }), ACME).map(|i| i.url).ok().as_deref(), Some("https://acme.atlassian.net/browse/A-1"));
    }

    #[test]
    fn entities_are_decoded_after_the_tags_are_removed() {
        assert_eq!(plain_text("<p>It&#8217;s a caf&eacute;: &lt;div&gt; &amp;lt;</p>"), "It’s a café: <div> &lt;");
        assert_eq!(rich_text(r#"<a href="https://a.example/?q=caf&eacute;&amp;amp;x">&lt;b&gt; &amp;amp;</a> &rarr;"#, ACME), "[<b> &amp;](https://a.example/?q=café&amp;x) →");
        assert_eq!(rich_text(r#"<a href="https://a.example">x</a> &#2;0&#3;"#, ACME), "[x](https://a.example) 0");
    }

    const ACME: &str = "https://acme.atlassian.net";

    const FA: &str = r#"{"key":"WEB-42","fields":{
        "summary":"Search shows results for an older query",
        "status":{"name":"In Progress","id":"3","statusCategory":{"key":"indeterminate"}},
        "issuetype":{"name":"Story","subtask":false},
        "priority":{"name":"High"},
        "assignee":{"displayName":"Alex Rivera"},
        "reporter":{"displayName":"Sam Lee"},
        "updated":"2026-12-20T09:15:00.000+0200",
        "parent":{"key":"WEB-1","fields":{"summary":"Faster search","status":{"name":"In Progress","statusCategory":{"key":"indeterminate"}},"issuetype":{"name":"Epic","subtask":false}}},
        "subtasks":[
            {"key":"WEB-43","fields":{"summary":"Cancel stale requests","status":{"name":"Done","statusCategory":{"key":"done"}},"issuetype":{"name":"Sub-task","subtask":true}}},
            {"key":"WEB-44","fields":{"summary":"Debounce typing","status":{"name":"To Do","statusCategory":{"key":"new"}},"issuetype":{"name":"Sub-task","subtask":true}}}],
        "issuelinks":[
            {"type":{"name":"Blocks","inward":"is blocked by","outward":"blocks"},"outwardIssue":{"key":"WEB-50","fields":{"summary":"Release notes","status":{"name":"To Do","statusCategory":{"key":"new"}},"issuetype":{"name":"Task","subtask":false}}}},
            {"type":{"name":"Blocks","inward":"is blocked by","outward":"blocks"},"inwardIssue":{"key":"OPS-7","fields":{"summary":"Index rebuild","status":{"name":"Done","statusCategory":{"key":"done"}},"issuetype":{"name":"Task","subtask":false}}}}]},
        "renderedFields":{"description":"<p>Typing fast shows old results. See <a href=\"https://acme.atlassian.net/browse/WEB-60\">WEB-60</a> and <a href=\"https://other.atlassian.net/browse/X1-2\">the partner report</a>.</p>"}}"#;

    fn full_issue() -> JiraIssue {
        parse_issue(&serde_json::from_str(FA).expect("fixture"), ACME)
    }

    fn with_fields(fields: Value) -> JiraIssue {
        parse_issue(&json!({ "key": "A-1", "fields": fields }), ACME)
    }

    fn relations(issue: &JiraIssue) -> Vec<(&str, &str)> {
        issue.links.iter().map(|l| (l.relation.as_str(), l.issue.key.as_str())).collect()
    }

    fn issue_keys(list: &[JiraIssue]) -> Vec<&str> {
        list.iter().map(|i| i.key.as_str()).collect()
    }

    fn block_on<T>(future: impl Future<Output = T>) -> T {
        tokio::runtime::Builder::new_current_thread().build().expect("runtime").block_on(future)
    }

    fn collect(reply: impl Fn(&str, usize) -> ApiResult<Value>) -> (ApiResult<Children>, Vec<String>) {
        let asked = RefCell::new(vec![]);
        let result = block_on(collect_children("WEB-42", ACME, |path| {
            let n = asked.borrow().len();
            let answer = reply(&path, n);
            asked.borrow_mut().push(path);
            async move { answer }
        }));
        (result, asked.into_inner())
    }

    #[test]
    fn parses_parent_subtasks_and_links() {
        let i = full_issue();
        let parent = i.parent.as_deref().expect("parent");
        assert_eq!((parent.key.as_str(), parent.summary.as_str(), parent.kind.as_deref()), ("WEB-1", "Faster search", Some("Epic")));
        assert_eq!(issue_keys(&i.subtasks), vec!["WEB-43", "WEB-44"]);
        assert!(i.subtasks[0].is_done() && !i.subtasks[1].is_done());
        assert!(i.subtasks[0].is_subtask && !i.is_subtask);
        assert_eq!(relations(&i), vec![("blocks", "WEB-50"), ("is blocked by", "OPS-7")]);
        assert_eq!(i.description, "Typing fast shows old results. See [WEB-60](https://acme.atlassian.net/browse/WEB-60) and [the partner report](https://other.atlassian.net/browse/X1-2).");
    }

    #[test]
    fn links_use_the_direction_and_skip_empty_entries() {
        let kind = json!({ "inward": "is blocked by", "outward": "blocks" });
        let i = with_fields(json!({ "issuelinks": [{ "type": kind, "outwardIssue": { "key": "A-101" } }, { "type": kind, "inwardIssue": { "key": "A-102" } }, { "type": { "outward": "blocks" } }] }));
        assert_eq!(relations(&i), vec![("blocks", "A-101"), ("is blocked by", "A-102")]);
        assert_eq!(i.links[0].issue.url, "https://acme.atlassian.net/browse/A-101");
        let i = with_fields(json!({ "issuelinks": [{ "type": { "name": "Relates" }, "outwardIssue": { "key": "A-2" } }, { "inwardIssue": { "key": "A-3" } }] }));
        assert_eq!(relations(&i), vec![("Relates", "A-2"), ("relates to", "A-3")]);
    }

    #[test]
    fn missing_or_bad_family_fields_are_absent() {
        for fields in [json!({ "summary": "x" }), json!({ "summary": "x", "subtasks": null, "issuelinks": {}, "parent": "A-1" })] {
            let i = with_fields(fields);
            assert_eq!(i.summary, "x");
            assert!(i.parent.is_none() && i.parent_key.is_none() && i.subtasks.is_empty() && i.links.is_empty());
        }
    }

    #[test]
    fn subtask_flag_wins_over_the_type_name() {
        let flag = |kind: Value| with_fields(json!({ "issuetype": kind })).is_subtask;
        assert!(flag(json!({ "name": "Подзадача", "subtask": true })));
        assert!(flag(json!({ "name": "Sub-task" })));
        assert!(!flag(json!({ "name": "Submission", "subtask": false })));
    }

    #[test]
    fn related_items_carry_the_connection() {
        let i = full_issue().with_connection(Some("c1"));
        let related = i.parent.as_deref().into_iter().chain(&i.subtasks).chain(i.links.iter().map(|l| &l.issue));
        assert_eq!(related.map(|r| (r.key.as_str(), r.connection_id.as_deref())).collect::<Vec<_>>(), ["WEB-1", "WEB-43", "WEB-44", "WEB-50", "OPS-7"].map(|k| (k, Some("c1"))));
        assert_eq!(i.connection_id.as_deref(), Some("c1"));
    }

    #[test]
    fn updated_subtask_changes_only_its_row() {
        let mut owner = full_issue();
        let before = owner.clone();
        let updated = JiraIssue { status: "Done".into(), status_category: "done".into(), ..owner.subtasks[1].clone() };
        replace_related(&mut owner, &updated);
        assert_eq!(owner.subtasks[1], updated);
        assert_eq!((&owner.subtasks[0], &owner.links, &owner.parent), (&before.subtasks[0], &before.links, &before.parent));
    }

    #[test]
    fn children_follow_page_tokens() {
        let page = json!({ "issues": [{ "key": "A-2" }], "nextPageToken": "t2", "isLast": false });
        assert_eq!(parse_children(&page, ACME).1.as_deref(), Some("t2"));
        assert_eq!(parse_children(&json!({ "issues": [], "nextPageToken": "t2", "isLast": true }), ACME).1, None);
        let (result, asked) = collect(|_, n| Ok(if n == 0 { page.clone() } else { json!({ "issues": [{ "key": "A-3" }], "isLast": true }) }));
        let found = result.expect("children");
        assert_eq!(issue_keys(&found.issues), vec!["A-2", "A-3"]);
        assert!(!found.truncated);
        assert_eq!(asked.len(), 2);
        assert!(!asked[0].contains("nextPageToken") && asked[1].ends_with("&nextPageToken=t2"));
        let url = url::Url::parse(&format!("{ACME}{}", asked[0])).expect("address");
        assert_eq!(url.path(), "/rest/api/3/search/jql");
        assert_eq!(url.query_pairs().find(|(k, _)| k == "jql").map(|(_, v)| v.into_owned()).as_deref(), Some("parent = \"WEB-42\" ORDER BY created ASC"));
    }

    #[test]
    fn children_stop_after_five_pages() {
        let (result, asked) = collect(|_, n| Ok(json!({ "issues": [{ "key": format!("A-{n}") }], "nextPageToken": format!("t{n}") })));
        let found = result.expect("children");
        assert_eq!((asked.len(), found.issues.len(), found.truncated), (5, 5, true));
    }

    #[test]
    fn children_use_the_old_search_only_when_the_new_one_is_missing() {
        let (result, asked) = collect(|path, _| if path.starts_with(CHILD_SEARCH) { Err(ApiError::with_status("gone", 404)) } else { Ok(json!({ "issues": [{ "key": "A-2" }], "total": 1 })) });
        assert_eq!(result.map(|c| (issue_keys(&c.issues).join(","), c.truncated)).expect("children"), ("A-2".to_string(), false));
        assert_eq!(asked.iter().map(|p| p.split('?').next().unwrap_or_default()).collect::<Vec<_>>(), vec![CHILD_SEARCH, CHILD_SEARCH_LEGACY]);
        let (result, asked) = collect(|_, _| Err(ApiError::with_status("no", 401)));
        assert_eq!((result.map_err(|e| e.status).err(), asked.len()), (Some(401), 1));
    }

    #[test]
    fn old_search_pages_by_offset() {
        let (result, asked) = collect(|path, n| if path.starts_with(CHILD_SEARCH) { Err(ApiError::with_status("gone", 410)) } else { Ok(json!({ "issues": [{ "key": format!("A-{n}") }], "total": 2 })) });
        let found = result.expect("children");
        assert_eq!((issue_keys(&found.issues), found.truncated), (vec!["A-1", "A-2"], false));
        assert!(asked[2].ends_with("&startAt=1"));
        let (result, asked) = collect(|path, _| if path.starts_with(CHILD_SEARCH) { Err(ApiError::with_status("gone", 405)) } else { Ok(json!({ "issues": [{ "key": "A-1" }], "total": 9 })) });
        assert_eq!((result.expect("children").truncated, asked.len()), (true, 6));
    }

    #[test]
    fn only_real_keys_reach_a_request() {
        assert_eq!(path_key("WEB-42").ok().as_deref(), Some("WEB-42"));
        for key in ["", "WEB", "WEB-1/..", "WEB-1\n", "WEB-1\" OR key = \"X-1", "web-1"] {
            assert!(path_key(key).is_err(), "{key}");
        }
    }

    #[test]
    fn moved_items_use_the_returned_key() {
        let i = parse_issue(&json!({ "key": "NEW-9", "fields": {} }), ACME);
        assert_eq!((i.key.as_str(), i.url.as_str()), ("NEW-9", "https://acme.atlassian.net/browse/NEW-9"));
    }

    #[test]
    fn fixture_answers_by_path_and_children_key() {
        let fixture = json!({ "/rest/api/2/issue/WEB-42": { "status": 200, "body": { "key": "WEB-42" } }, "children:WEB-42": { "status": 200, "body": { "issues": [] } }, "/rest/api/2/issue/WEB-60": { "status": 503, "body": {} } });
        assert_eq!(fixture_reply(&fixture, "/rest/api/2/issue/WEB-42?fields=summary"), (200, br#"{"key":"WEB-42"}"#.to_vec()));
        assert_eq!(fixture_reply(&fixture, &children_path(CHILD_SEARCH, "WEB-42")), (200, br#"{"issues":[]}"#.to_vec()));
        assert_eq!(fixture_reply(&fixture, "/rest/api/2/issue/WEB-60").0, 503);
        assert_eq!(fixture_reply(&fixture, "/rest/api/2/issue/WEB-61").0, 404);
        assert_eq!(fixture_reply(&Value::Null, "/rest/api/2/myself").0, 404);
    }

    #[test]
    fn text_after_a_list_starts_on_its_own_line() {
        assert_eq!(plain_text("<ol><li>One</li><li>Two</li></ol><p>Design</p>"), "• One\n• Two\nDesign");
        assert_eq!(plain_text("<ul><li>One<ul><li>Inner</li></ul></li><li>Two</li></ul>"), "• One\n• Inner\n• Two");
    }

    #[test]
    fn a_held_write_waits_until_it_is_released() {
        let held = AtomicBool::new(true);
        let runtime = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
        runtime.block_on(async {
            assert!(tokio::time::timeout(Duration::from_millis(20), until_free(&held)).await.is_err());
            held.store(false, Ordering::SeqCst);
            assert!(tokio::time::timeout(Duration::from_secs(5), until_free(&held)).await.is_ok());
        });
    }

    #[test]
    fn fixture_answers_writes_and_sprint_states() {
        let fixture = json!({
            "/rest/agile/1.0/board/1/sprint": { "body": { "values": [1] } },
            "/rest/agile/1.0/board/1/sprint?state=active": { "body": { "values": [2] } },
            "GET /rest/api/2/myself": { "body": { "name": "a" } },
            "POST /rest/api/2/issue/WEB-44/transitions": { "status": 204, "body": null }
        });
        assert_eq!(fixture_answer(&fixture, "GET", "/rest/agile/1.0/board/1/sprint?state=active").1, br#"{"values":[2]}"#.to_vec());
        assert_eq!(fixture_answer(&fixture, "GET", "/rest/agile/1.0/board/1/sprint?state=active%2Cfuture&startAt=0").1, br#"{"values":[1]}"#.to_vec());
        assert_eq!(fixture_answer(&fixture, "GET", "/rest/api/2/myself").0, 200);
        assert_eq!(fixture_answer(&fixture, "POST", "/rest/api/2/issue/WEB-44/transitions"), (204, vec![]));
        assert_eq!(fixture_answer(&fixture, "PUT", "/rest/agile/1.0/issue/rank").0, 404);
    }

    #[test]
    fn description_links_keep_their_address() {
        for (html, base, expected) in [
            (r#"<a href="https://a.example/x?a=1&amp;b=2">Docs</a>"#, ACME, "[Docs](https://a.example/x?a=1&b=2)"),
            (r#"<a href="/browse/A-1">A-1</a>"#, ACME, "[A-1](https://acme.atlassian.net/browse/A-1)"),
            (r#"<a href="/jira/browse/A-1">A-1</a>"#, "https://tools.example.com/jira", "[A-1](https://tools.example.com/jira/browse/A-1)"),
            (r#"<a href="javascript:alert(1)">x</a>"#, ACME, "x"),
            (r#"<a href="https://a.example/w_(x)">[a]</a>"#, ACME, "[(a)](https://a.example/w_%28x%29)"),
            (r#"<a href="https://a.example"><img src="i"></a>"#, ACME, "[https://a.example](https://a.example)"),
            (r#"<a href="/browse/A-1">A-1</a>"#, "", "A-1"),
            (r#"<a name="top"></a>Title"#, ACME, "Title"),
            (r#"<a title="a > b href='https://evil.example'" href='https://a.example/a b'>one<b> two</b></a>"#, ACME, "[one two](https://a.example/a%20b)"),
            (r#"see<a href="https://a.example"> this </a>now"#, ACME, "see [this](https://a.example) now"),
            ("<abbr>AB</abbr> <address>x</address>", ACME, "AB x"),
        ] {
            assert_eq!(rich_text(html, base), expected, "{html}");
        }
    }

    #[test]
    fn rich_text_matches_plain_text_without_links() {
        for html in ["<p>Webhooks fail &amp; never retry.</p><ul><li>Add backoff</li></ul>", "<p>Run   this:</p><pre>cargo   build\ncargo test</pre><p>Done</p>", "<table><tr><td>a</td><td>b</td></tr></table>"] {
            assert_eq!(rich_text(html, ACME), plain_text(html));
        }
    }

    #[test]
    fn splits_text_into_plain_parts_and_links() {
        let parts = |text: &str| text_parts(text).into_iter().map(|p| (p.text, p.url.unwrap_or_default())).collect::<Vec<_>>();
        let v = |list: &[(&str, &str)]| list.iter().map(|(t, u)| (t.to_string(), u.to_string())).collect::<Vec<_>>();
        assert_eq!(parts("See [A](https://a.example) or https://b.example."), v(&[("See ", ""), ("A", "https://a.example"), (" or ", ""), ("https://b.example", "https://b.example"), (".", "")]));
        assert_eq!(parts("a <b> & snake_case *x*"), v(&[("a <b> & snake_case *x*", "")]));
        assert_eq!(parts("[x](javascript:alert(1)) https://"), v(&[("[x](javascript:alert(1)) https://", "")]));
        assert_eq!(parts("(https://b.example/w_(x)) (https://b.example)."), v(&[("(", ""), ("https://b.example/w_(x))", "https://b.example/w_(x))"), (" (", ""), ("https://b.example", "https://b.example"), (").", "")]));
        assert!(parts("").is_empty());
    }
}
