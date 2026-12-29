mod bitbucket;
pub mod bitbucket_review;
mod gitea;
mod gitlab;
pub mod gitlab_review;

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use reqwest::header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE, LOCATION};
use reqwest::{Client, Method, StatusCode};
use serde::de::{DeserializeOwned, Deserializer};
use serde::Deserialize;
use serde_json::Value;

use crate::api::merge_readiness::CapabilityState;
use crate::api::models::{Actor, Count, Date, LabelInfo, Nodes, RepoName, SearchItem};
use crate::api::{http_client, ApiError, ApiResult};
use crate::app::{IssueFilter, PrFilter};
use crate::auth::{self, Endpoint};
use crate::git_accounts::{GitAccount, GitCredential, GitProvider};
use crate::secret;
use crate::ui::lists::StateFilter;

pub type Query = Vec<(&'static str, String)>;

#[derive(Debug, Clone)]
pub struct ForgeUser {
    pub login: String,
    pub name: Option<String>,
    pub avatar_url: Option<String>,
    pub id: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ForgeCapabilities {
    pub pull_filters: Vec<PrFilter>,
    pub issue_filters: Vec<IssueFilter>,
    pub inbox_title: Option<&'static str>,
    pub repositories: bool,
    pub pull_request_review: CapabilityState,
    pub merge_requirements: CapabilityState,
}

impl Default for ForgeCapabilities {
    fn default() -> Self {
        ForgeCapabilities {
            pull_filters: vec![PrFilter::ReviewRequested, PrFilter::Mine],
            issue_filters: vec![],
            inbox_title: None,
            repositories: false,
            pull_request_review: CapabilityState::Unsupported,
            merge_requirements: CapabilityState::Unsupported,
        }
    }
}

impl ForgeCapabilities {
    pub fn has_inbox(&self) -> bool {
        self.inbox_title.is_some()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct ForgeNotification {
    pub id: String,
    pub title: String,
    pub repo: String,
    pub kind: String,
    pub reason: String,
    pub url: String,
    pub updated_at: Date,
    pub author: Option<Actor>,
    pub unread: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ForgeRepo {
    pub full_name: String,
    pub description: Option<String>,
    pub url: String,
    pub is_private: bool,
    pub updated_at: Option<Date>,
    pub default_branch: Option<String>,
    pub stars: Option<i64>,
}

#[derive(Deserialize)]
#[serde(untagged)]
pub enum FlexLabel {
    Detailed {
        name: String,
        #[serde(default)]
        color: Option<String>,
    },
    Name(String),
}

impl FlexLabel {
    pub fn info(self) -> LabelInfo {
        match self {
            FlexLabel::Detailed { name, color } => label(name, color),
            FlexLabel::Name(name) => label(name, None),
        }
    }
}

pub fn lenient<'de, D: Deserializer<'de>, T: DeserializeOwned>(d: D) -> Result<Option<T>, D::Error> {
    let v = Option::<Value>::deserialize(d)?;
    Ok(v.and_then(|v| serde_json::from_value(v).ok()))
}

#[derive(Clone)]
struct Refresher {
    client_id: String,
    refresh_token: String,
    endpoint: Endpoint,
    secret_key: String,
    config_dir: PathBuf,
}

pub struct ForgeHttp {
    base: String,
    service: String,
    authorization: Mutex<String>,
    refresher: Mutex<Option<Refresher>>,
    #[cfg(test)]
    stub: Option<Arc<stub::Stub>>,
}

static NO_REDIRECT: std::sync::LazyLock<Client> = std::sync::LazyLock::new(|| {
    Client::builder()
        .user_agent(crate::brand::user_agent())
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(15))
        .timeout(Duration::from_secs(60))
        .build()
        .expect("http client")
});

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn error_message(body: &[u8]) -> Option<String> {
    let obj: Value = serde_json::from_slice(body).ok()?;
    let s = |v: Option<&Value>| v.and_then(|v| v.as_str()).map(|s| s.to_string());
    s(obj.get("message"))
        .or_else(|| structured_message(obj.get("message")?))
        .or_else(|| s(obj.get("error").and_then(|e| e.get("message"))))
        .or_else(|| s(obj.get("error_description")))
        .or_else(|| s(obj.get("error")))
}

fn joined(v: &Value) -> String {
    match v {
        Value::Array(items) => items.iter().map(joined).collect::<Vec<_>>().join(", "),
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

fn structured_message(m: &Value) -> Option<String> {
    match m {
        Value::Array(items) if !items.is_empty() => Some(items.iter().map(joined).collect::<Vec<_>>().join("; ")),
        Value::Object(map) if !map.is_empty() => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            Some(
                keys.into_iter()
                    .map(|k| {
                        let value = joined(&map[k]);
                        if k == "base" {
                            value
                        } else {
                            format!("{k} {value}")
                        }
                    })
                    .collect::<Vec<_>>()
                    .join("; "),
            )
        }
        _ => None,
    }
}

impl ForgeHttp {
    fn new(base: String, service: String, authorization: String) -> Self {
        ForgeHttp {
            base,
            service,
            authorization: Mutex::new(authorization),
            refresher: Mutex::new(None),
            #[cfg(test)]
            stub: None,
        }
    }

    pub fn url(&self, path: &str, query: &[(&'static str, String)]) -> ApiResult<url::Url> {
        let raw = if path.starts_with("http") { path.to_string() } else { format!("{}{path}", self.base) };
        let mut u = url::Url::parse(&raw).map_err(|_| ApiError::new(format!("Invalid address: {raw}")))?;
        if !query.is_empty() {
            let mut pairs = u.query_pairs_mut();
            for (k, v) in query {
                pairs.append_pair(k, v);
            }
        }
        Ok(u)
    }

    async fn send(&self, method: &Method, url: &url::Url, body: Option<&[u8]>, accept: &str) -> ApiResult<(StatusCode, Vec<u8>)> {
        #[cfg(test)]
        if let Some(stub) = &self.stub {
            return Ok(stub.respond(method, url, body, accept, true));
        }
        let authorization = lock(&self.authorization).clone();
        let mut req = http_client().request(method.clone(), url.clone()).header(AUTHORIZATION, authorization).header(ACCEPT, accept);
        if let Some(body) = body {
            req = req.header(CONTENT_TYPE, "application/json").body(body.to_vec());
        }
        let resp = req.send().await.map_err(|e| self.network_error(e))?;
        let status = resp.status();
        let bytes = resp.bytes().await.map_err(|e| self.network_error(e))?;
        Ok((status, bytes.to_vec()))
    }

    fn network_error(&self, e: reqwest::Error) -> ApiError {
        if e.is_connect() {
            return ApiError::new(format!("Could not connect to {}", self.service)).with_kind(crate::api::ErrorKind::Network);
        }
        ApiError::from(crate::api::scrub(e))
    }

    async fn refresh(&self) -> ApiResult<bool> {
        let Some(r) = lock(&self.refresher).clone() else { return Ok(false) };
        let fresh = auth::refresh(&r.client_id, &r.refresh_token, &r.endpoint).await?;
        *lock(&self.authorization) = format!("Bearer {}", fresh.access_token);
        if let Some(stored) = lock(&self.refresher).as_mut() {
            stored.refresh_token = fresh.refresh_token.clone().unwrap_or_else(|| r.refresh_token.clone());
        }
        let credential = fresh.credential(Some(r.client_id.clone()));
        secret::save(r.config_dir.clone(), r.secret_key.clone(), credential.encode()).await;
        Ok(true)
    }

    pub async fn get<T: DeserializeOwned>(&self, path: &str, query: &[(&'static str, String)]) -> ApiResult<T> {
        let body = self.call(Method::GET, path, query, None).await?;
        serde_json::from_slice(&body).map_err(|e| ApiError::unreadable(&self.service, &e))
    }

    pub async fn text(&self, path: &str, query: &[(&'static str, String)]) -> ApiResult<String> {
        let body = self.call_as(Method::GET, path, query, None, "text/plain").await?;
        Ok(String::from_utf8_lossy(&body).into_owned())
    }

    async fn fetch(&self, url: &url::Url, credentials: bool) -> ApiResult<(StatusCode, Option<String>, Vec<u8>)> {
        #[cfg(test)]
        if let Some(stub) = &self.stub {
            let (status, body) = stub.respond(&Method::GET, url, None, "*/*", credentials);
            let location = status.is_redirection().then(|| String::from_utf8_lossy(&body).into_owned());
            return Ok((status, location, body));
        }
        let req = if credentials {
            NO_REDIRECT.get(url.clone()).header(AUTHORIZATION, lock(&self.authorization).clone())
        } else {
            http_client().get(url.clone())
        };
        let resp = req.header(ACCEPT, "*/*").send().await.map_err(|e| self.network_error(e))?;
        let status = resp.status();
        let location = resp.headers().get(LOCATION).and_then(|v| v.to_str().ok()).map(str::to_string);
        let bytes = resp.bytes().await.map_err(|e| self.network_error(e))?;
        Ok((status, location, bytes.to_vec()))
    }

    pub async fn download(&self, path: &str) -> ApiResult<String> {
        let mut target = self.url(path, &[])?;
        let mut hops = 3;
        loop {
            let (status, location, body) = self.fetch(&target, true).await?;
            if status.is_redirection() && hops > 0 {
                if let Some(next) = location.and_then(|l| target.join(&l).ok()) {
                    let same_host = next.host_str().map(str::to_ascii_lowercase) == target.host_str().map(str::to_ascii_lowercase);
                    if same_host {
                        target = next;
                        hops -= 1;
                        continue;
                    }
                    if next.scheme() != "https" {
                        return Err(ApiError::new(format!("{} sent an insecure log address", self.service)));
                    }
                    let (code, _, blob) = self.fetch(&next, false).await?;
                    if !code.is_success() {
                        return Err(ApiError::with_status(format!("{} {}: {}", self.service, code.as_u16(), code.canonical_reason().unwrap_or("error")), code.as_u16()));
                    }
                    return Ok(String::from_utf8_lossy(&blob).into_owned());
                }
            }
            if !status.is_success() {
                if status == StatusCode::UNAUTHORIZED {
                    return Err(ApiError::with_status("Token is invalid or revoked (401)", 401));
                }
                let reason = error_message(&body).unwrap_or_else(|| status.canonical_reason().unwrap_or("error").to_string());
                return Err(ApiError::with_status(format!("{} {}: {reason}", self.service, status.as_u16()), status.as_u16()));
            }
            return Ok(String::from_utf8_lossy(&body).into_owned());
        }
    }

    pub async fn post(&self, method: Method, path: &str, query: &[(&'static str, String)]) -> ApiResult<()> {
        self.call(method, path, query, None).await.map(|_| ())
    }

    pub async fn send_json(&self, method: Method, path: &str, json: Value) -> ApiResult<()> {
        self.call(method, path, &[], Some(&json)).await.map(|_| ())
    }

    async fn call(&self, method: Method, path: &str, query: &[(&'static str, String)], json: Option<&Value>) -> ApiResult<Vec<u8>> {
        self.call_as(method, path, query, json, "application/json").await
    }

    async fn call_as(&self, method: Method, path: &str, query: &[(&'static str, String)], json: Option<&Value>, accept: &str) -> ApiResult<Vec<u8>> {
        let target = self.url(path, query)?;
        let payload = json.map(|j| serde_json::to_vec(j).unwrap_or_default());
        let (mut status, mut body) = self.send(&method, &target, payload.as_deref(), accept).await?;
        if status == StatusCode::UNAUTHORIZED && self.refresh().await? {
            (status, body) = self.send(&method, &target, payload.as_deref(), accept).await?;
        }
        if !status.is_success() {
            if status == StatusCode::UNAUTHORIZED {
                return Err(ApiError::with_status("Token is invalid or revoked (401)", 401));
            }
            let reason = error_message(&body).unwrap_or_else(|| status.canonical_reason().unwrap_or("error").to_string());
            return Err(ApiError::with_status(format!("{} {}: {reason}", self.service, status.as_u16()), status.as_u16()));
        }
        Ok(body)
    }
}

#[derive(Default)]
struct ClientState {
    login: Option<String>,
    user_id: Option<String>,
    workspaces: Option<Vec<String>>,
    cache: HashMap<String, (Instant, Vec<SearchItem>)>,
    approval_filter: Option<bool>,
    participant_filter_broken: bool,
    review_cache: HashMap<String, (Instant, Vec<bitbucket::PullRequest>)>,
    repo_cache: Option<(Instant, Vec<bitbucket::Repo>)>,
}

struct Inner {
    provider: GitProvider,
    http: ForgeHttp,
    state: Mutex<ClientState>,
}

#[derive(Clone)]
pub struct ForgeClient {
    inner: Arc<Inner>,
}

impl ForgeClient {
    pub fn new(account: &GitAccount, credential: &GitCredential, config_dir: PathBuf) -> Option<ForgeClient> {
        let (base, service, authorization) = match account.provider {
            GitProvider::Github | GitProvider::GithubEnterprise => return None,
            GitProvider::Gitlab => (format!("https://{}/api/v4", account.host), "GitLab".to_string(), format!("Bearer {}", credential.token)),
            GitProvider::Bitbucket => ("https://api.bitbucket.org/2.0".to_string(), "Bitbucket".to_string(), bitbucket::authorization(account.email.as_deref(), &credential.token)),
            GitProvider::Gitea => (format!("https://{}/api/v1", account.host), account.host.clone(), format!("token {}", credential.token)),
        };
        let http = ForgeHttp::new(base, service, authorization);
        if account.provider == GitProvider::Gitlab {
            if let (Some(refresh_token), Some(client_id)) = (credential.refresh_token.clone(), credential.client_id.clone()) {
                *lock(&http.refresher) = Some(Refresher { client_id, refresh_token, endpoint: Endpoint::gitlab(&account.host), secret_key: account.secret_key.clone(), config_dir });
            }
        }
        let state = ClientState { login: Some(account.login.clone()).filter(|l| !l.is_empty()), user_id: account.user_id.clone(), ..Default::default() };
        Some(ForgeClient { inner: Arc::new(Inner { provider: account.provider, http, state: Mutex::new(state) }) })
    }

    pub fn provider(&self) -> GitProvider {
        self.inner.provider
    }

    pub fn reviews(&self) -> bool {
        matches!(self.inner.provider, GitProvider::Gitlab | GitProvider::Bitbucket)
    }

    pub fn host(&self) -> String {
        url::Url::parse(&self.inner.http.base).ok().and_then(|u| u.host_str().map(str::to_string)).unwrap_or_default()
    }

    #[cfg(test)]
    pub(crate) fn stubbed(provider: GitProvider, host: &str, login: &str, stub: Arc<stub::Stub>) -> ForgeClient {
        let mut http = ForgeHttp::new(format!("https://{host}/api/v4"), provider.title().to_string(), "Bearer test".into());
        http.stub = Some(stub);
        let state = ClientState { login: Some(login.to_string()).filter(|l| !l.is_empty()), ..Default::default() };
        ForgeClient { inner: Arc::new(Inner { provider, http, state: Mutex::new(state) }) }
    }

    pub fn same(&self, other: &ForgeClient) -> bool {
        Arc::ptr_eq(&self.inner, &other.inner)
    }

    fn http(&self) -> &ForgeHttp {
        &self.inner.http
    }

    fn state(&self) -> MutexGuard<'_, ClientState> {
        lock(&self.inner.state)
    }

    pub async fn current_user(&self) -> ApiResult<ForgeUser> {
        let user = match self.inner.provider {
            GitProvider::Gitlab => gitlab::current_user(self).await?,
            GitProvider::Bitbucket => bitbucket::current_user(self).await?,
            GitProvider::Gitea => gitea::current_user(self).await?,
            GitProvider::Github | GitProvider::GithubEnterprise => return Err(ApiError::new("Not a forge account")),
        };
        let mut s = self.state();
        s.login = Some(user.login.clone());
        if user.id.is_some() {
            s.user_id = user.id.clone();
        }
        Ok(user)
    }

    async fn login(&self) -> ApiResult<String> {
        let known = self.state().login.clone();
        match known {
            Some(l) => Ok(l),
            None => Ok(self.current_user().await?.login),
        }
    }

    async fn user_id(&self) -> ApiResult<String> {
        let known = self.state().user_id.clone();
        match known {
            Some(id) => Ok(id),
            None => Ok(self.current_user().await?.id.unwrap_or_default()),
        }
    }

    pub async fn capabilities(&self) -> ForgeCapabilities {
        match self.inner.provider {
            GitProvider::Gitlab => gitlab::capabilities(self).await,
            GitProvider::Bitbucket => bitbucket::capabilities(),
            GitProvider::Gitea => gitea::capabilities(),
            GitProvider::Github | GitProvider::GithubEnterprise => ForgeCapabilities::default(),
        }
    }

    pub async fn issues(&self, filter: IssueFilter, state: StateFilter) -> ApiResult<Vec<SearchItem>> {
        match self.inner.provider {
            GitProvider::Gitlab => gitlab::issues(self, filter, state).await,
            GitProvider::Gitea => gitea::issues(self, filter, state).await,
            _ => Ok(vec![]),
        }
    }

    pub async fn notifications(&self) -> ApiResult<Vec<ForgeNotification>> {
        match self.inner.provider {
            GitProvider::Gitlab => gitlab::notifications(self).await,
            GitProvider::Gitea => gitea::notifications(self).await,
            _ => Ok(vec![]),
        }
    }

    pub async fn mark_done(&self, n: &ForgeNotification) -> ApiResult<()> {
        match self.inner.provider {
            GitProvider::Gitlab => self.http().post(Method::POST, &format!("/todos/{}/mark_as_done", n.id), &[]).await,
            GitProvider::Gitea => self.http().post(Method::PATCH, &format!("/notifications/threads/{}", n.id), &[("to-status", "read".into())]).await,
            _ => Ok(()),
        }
    }

    pub async fn repositories(&self) -> ApiResult<Vec<ForgeRepo>> {
        match self.inner.provider {
            GitProvider::Gitlab => gitlab::repositories(self).await,
            GitProvider::Bitbucket => bitbucket::repositories(self).await,
            GitProvider::Gitea => gitea::repositories(self).await,
            _ => Ok(vec![]),
        }
    }

    pub async fn pull_requests(&self, filter: PrFilter, state: StateFilter) -> ApiResult<Vec<SearchItem>> {
        match self.inner.provider {
            GitProvider::Gitlab => gitlab::pull_requests(self, filter, state).await,
            GitProvider::Bitbucket => bitbucket::pull_requests(self, filter, state).await,
            GitProvider::Gitea => gitea::pull_requests(self, filter, state).await,
            GitProvider::Github | GitProvider::GithubEnterprise => Ok(vec![]),
        }
    }
}

#[cfg(test)]
pub(crate) mod stub {
    use std::collections::HashMap;
    use std::sync::Mutex;

    use reqwest::{Method, StatusCode};
    use serde_json::Value;

    #[derive(Debug, Clone)]
    pub struct Request {
        pub method: String,
        pub url: String,
        pub path: String,
        pub body: Option<Value>,
        pub accept: String,
        pub authorized: bool,
    }

    impl Request {
        pub fn json(&self) -> Value {
            self.body.clone().unwrap_or(Value::Null)
        }

        pub fn last_segment(&self) -> String {
            self.path.rsplit('/').next().unwrap_or("").to_string()
        }
    }

    #[derive(Default)]
    pub struct Stub {
        routes: Mutex<HashMap<String, (u16, String)>>,
        requests: Mutex<Vec<Request>>,
    }

    impl Stub {
        pub fn route(&self, suffix: &str, status: u16, body: &str) {
            super::lock(&self.routes).insert(suffix.to_string(), (status, body.to_string()));
        }

        pub fn remove(&self, suffix: &str) {
            super::lock(&self.routes).remove(suffix);
        }

        pub fn clear_requests(&self) {
            super::lock(&self.requests).clear();
        }

        pub fn all(&self) -> Vec<Request> {
            super::lock(&self.requests).clone()
        }

        pub fn requests(&self, method: &str, suffix: &str) -> Vec<Request> {
            self.all().into_iter().filter(|r| r.method == method && r.path.ends_with(suffix)).collect()
        }

        pub(super) fn respond(&self, method: &Method, url: &url::Url, body: Option<&[u8]>, accept: &str, authorized: bool) -> (StatusCode, Vec<u8>) {
            let path = percent_encoding::percent_decode_str(url.path()).decode_utf8_lossy().to_string();
            super::lock(&self.requests).push(Request {
                method: method.to_string(),
                url: url.to_string(),
                path: path.clone(),
                body: body.and_then(|b| serde_json::from_slice(b).ok()),
                accept: accept.to_string(),
                authorized,
            });
            let routes = super::lock(&self.routes);
            let hit = routes.iter().filter(|(k, _)| path.ends_with(k.as_str())).max_by_key(|(k, _)| k.len()).map(|(_, v)| v.clone());
            match hit {
                Some((status, body)) => (StatusCode::from_u16(status).unwrap_or(StatusCode::OK), body.into_bytes()),
                None => (StatusCode::NOT_FOUND, br#"{"message":"404 Not Found"}"#.to_vec()),
            }
        }
    }
}

pub struct ForgeItem {
    pub number: i64,
    pub title: String,
    pub url: String,
    pub state: &'static str,
    pub draft: bool,
    pub created: Date,
    pub updated: Date,
    pub base: Option<String>,
    pub author: Option<String>,
    pub avatar: Option<String>,
    pub repo: String,
    pub comments: Option<i64>,
    pub labels: Vec<LabelInfo>,
    pub review: Option<String>,
}

impl From<ForgeItem> for SearchItem {
    fn from(f: ForgeItem) -> SearchItem {
        SearchItem {
            typename: "PullRequest".into(),
            number: f.number,
            title: f.title,
            url: f.url,
            pr_state: Some(f.state.into()),
            issue_state: None,
            state_reason: None,
            is_draft: Some(f.draft),
            created_at: f.created,
            updated_at: f.updated,
            base_ref_name: f.base,
            author: f.author.map(|login| Actor { login, avatar_url: f.avatar, ..Default::default() }),
            repository: RepoName { name_with_owner: f.repo, default_branch_ref: None },
            review_decision: f.review,
            additions: None,
            deletions: None,
            comments: Count { total_count: f.comments.unwrap_or(0) },
            labels: if f.labels.is_empty() { None } else { Some(Nodes { nodes: f.labels, total_count: None }) },
            commits: None,
            node_id: None,
            mergeable: None,
            last_approval: None,
            forge: true,
        }
    }
}

pub fn issue(f: ForgeItem) -> SearchItem {
    let open = f.state == "OPEN";
    let completed = f.state != "NOT_PLANNED";
    let mut item: SearchItem = f.into();
    item.typename = "Issue".into();
    item.pr_state = None;
    item.is_draft = None;
    item.base_ref_name = None;
    item.review_decision = None;
    item.issue_state = Some(if open { "OPEN" } else { "CLOSED" }.into());
    item.state_reason = if open { None } else { Some(if completed { "COMPLETED" } else { "NOT_PLANNED" }.into()) };
    item
}

pub fn state_matches(state: StateFilter, item: &SearchItem) -> bool {
    let open = if item.is_pr() { item.pr_state.as_deref() == Some("OPEN") } else { item.issue_state.as_deref() == Some("OPEN") };
    match state {
        StateFilter::Open => open,
        StateFilter::Closed => !open,
        StateFilter::All => true,
    }
}

pub fn label(name: String, color: Option<String>) -> LabelInfo {
    LabelInfo { name, color: color.unwrap_or_else(|| "888888".into()).trim_start_matches('#').to_string() }
}

pub const LIST_CAP: usize = 100;

pub fn newest_first(items: Vec<SearchItem>) -> Vec<SearchItem> {
    let mut seen = HashSet::new();
    let mut unique: Vec<SearchItem> = items.into_iter().filter(|i| seen.insert(i.url.clone())).collect();
    unique.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    unique.truncate(LIST_CAP);
    unique
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(url: &str, updated: &str) -> SearchItem {
        ForgeItem {
            number: 1,
            title: "t".into(),
            url: url.into(),
            state: "OPEN",
            draft: false,
            created: "2026-01-01T00:00:00Z".parse().unwrap(),
            updated: updated.parse().unwrap(),
            base: None,
            author: None,
            avatar: None,
            repo: "a/b".into(),
            comments: None,
            labels: vec![],
            review: None,
        }
        .into()
    }

    #[test]
    fn newest_first_dedupes_and_sorts() {
        let out = newest_first(vec![item("u1", "2026-01-02T00:00:00Z"), item("u2", "2026-01-05T00:00:00Z"), item("u1", "2026-01-09T00:00:00Z")]);
        assert_eq!(out.iter().map(|i| i.url.as_str()).collect::<Vec<_>>(), ["u2", "u1"]);
        assert!(out.iter().all(|i| i.forge && i.is_pr()));
    }

    #[test]
    fn issues_and_state_filter() {
        let mut f = ForgeItem {
            number: 3,
            title: "bug".into(),
            url: "u3".into(),
            state: "CLOSED",
            draft: false,
            created: "2026-01-01T00:00:00Z".parse().unwrap(),
            updated: "2026-01-01T00:00:00Z".parse().unwrap(),
            base: None,
            author: None,
            avatar: None,
            repo: "a/b".into(),
            comments: None,
            labels: vec![],
            review: None,
        };
        let closed = issue(ForgeItem { url: "u4".into(), ..clone_item(&f) });
        assert!(!closed.is_pr());
        assert_eq!(closed.issue_state.as_deref(), Some("CLOSED"));
        assert_eq!(closed.state_reason.as_deref(), Some("COMPLETED"));
        assert!(state_matches(StateFilter::Closed, &closed));
        f.state = "OPEN";
        let open = issue(f);
        assert!(state_matches(StateFilter::Open, &open));
        assert!(!state_matches(StateFilter::Closed, &open));
        assert!(state_matches(StateFilter::Open, &item("u5", "2026-01-01T00:00:00Z")));
    }

    fn clone_item(f: &ForgeItem) -> ForgeItem {
        ForgeItem { number: f.number, title: f.title.clone(), url: f.url.clone(), state: f.state, draft: f.draft, created: f.created, updated: f.updated, base: None, author: None, avatar: None, repo: f.repo.clone(), comments: None, labels: vec![], review: None }
    }

    #[test]
    fn flexible_labels() {
        let labels: Vec<FlexLabel> = serde_json::from_str(r##"["docs", {"name": "bug", "color": "#ff0000"}]"##).unwrap();
        let infos: Vec<LabelInfo> = labels.into_iter().map(FlexLabel::info).collect();
        assert_eq!(infos[0].color, "888888");
        assert_eq!(infos[1].color, "ff0000");
    }

    #[test]
    fn labels_drop_hash() {
        assert_eq!(label("bug".into(), Some("#ff0000".into())).color, "ff0000");
        assert_eq!(label("x".into(), None).color, "888888");
    }

    #[test]
    fn query_is_encoded() {
        let http = ForgeHttp::new("https://api.bitbucket.org/2.0".into(), "Bitbucket".into(), String::new());
        let u = http.url("/repositories/ws/repo/pullrequests", &[("q", "reviewers.uuid=\"{abc}\"".into()), ("state", "OPEN".into()), ("state", "MERGED".into())]).unwrap();
        assert_eq!(u.path(), "/2.0/repositories/ws/repo/pullrequests");
        let pairs: Vec<(String, String)> = u.query_pairs().map(|(k, v)| (k.into(), v.into())).collect();
        assert_eq!(pairs[0], ("q".to_string(), "reviewers.uuid=\"{abc}\"".to_string()));
        assert_eq!(pairs.iter().filter(|(k, _)| k == "state").count(), 2);
    }
}
