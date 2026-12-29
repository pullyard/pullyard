use std::collections::{BTreeMap, HashMap, HashSet};
use std::future::Future;
use std::rc::Rc;
use std::sync::LazyLock;
use std::time::Duration;

use chrono::{DateTime, Utc};
use regex::Regex;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

use crate::api::models::{RepoConnection, RepoInfo, RepoRef, RepoSummary};

pub const PAGE_LIMIT: usize = 4;
pub const OTHER_OWNERS: usize = 6;
pub const COUNTS_MAX_AGE: Duration = Duration::from_secs(60);
const BOT: &str = "[bot]";

static OWNER_RX: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[A-Za-z0-9-]+$").expect("owner"));
static NAME_RX: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[A-Za-z0-9._-]+$").expect("name"));
static AUTHOR_RX: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[A-Za-z0-9-]+(\[bot\])?$").expect("author"));
static HOST_RX: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^(?:[A-Za-z][A-Za-z0-9+.-]*://)?(?:[^@/\s]+@)?([^/:\s]+)(?::\d+)?[:/](.*)$").expect("host"));

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PrAuthor {
    pub login: String,
    pub avatar: Option<String>,
    pub is_me: bool,
}

impl PrAuthor {
    pub fn new(login: &str, avatar: Option<String>) -> Self {
        PrAuthor { login: login.to_string(), avatar, is_me: false }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PickRow {
    pub name: String,
    pub open: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AddResult {
    Added,
    BadName,
    NotSignedIn,
    NotFound,
    Failed(String),
    Dropped,
}

pub fn same(a: &str, b: &str) -> bool {
    a.eq_ignore_ascii_case(b)
}

pub fn is_repo(repo: &str) -> bool {
    RepoRef::from_full(repo).is_some_and(|r| OWNER_RX.is_match(&r.owner) && NAME_RX.is_match(&r.name) && r.name != "." && r.name != "..")
}

pub fn is_author(author: &str) -> bool {
    AUTHOR_RX.is_match(author)
}

fn is_host(found: &str, host: &str) -> bool {
    same(found, host) || same(found, &format!("www.{host}"))
}

pub fn parse_repo(text: &str, host: &str) -> Option<RepoRef> {
    let mut t = text.trim();
    if t.is_empty() || t.chars().any(char::is_whitespace) {
        return None;
    }
    if let Some(cut) = t.find(['?', '#']) {
        t = &t[..cut];
    }
    match HOST_RX.captures(t).filter(|c| is_host(&c[1], host)) {
        Some(c) => t = c.get(2).map_or("", |m| m.as_str()),
        None if t.contains("://") => return None,
        None => {}
    }
    let mut parts = t.split('/').filter(|p| !p.is_empty());
    let (owner, name) = (parts.next()?, parts.next()?);
    let name = match name.len().checked_sub(4).filter(|at| name.is_char_boundary(*at)) {
        Some(at) if same(&name[at..], ".git") => &name[..at],
        _ => name,
    };
    let repo = RepoRef::new(owner, name);
    is_repo(&repo.full()).then_some(repo)
}

pub fn query(repo: Option<&str>, author: Option<&str>) -> String {
    let Some(repo) = repo.filter(|r| is_repo(r)) else { return String::new() };
    match author.filter(|a| is_author(a)) {
        None => format!("repo:{repo}"),
        Some(a) => match a.strip_suffix(BOT) {
            Some(app) => format!("repo:{repo} author:app/{app}"),
            None => format!("repo:{repo} author:{a}"),
        },
    }
}

pub fn owner_of(repo: &str) -> String {
    RepoRef::from_full(repo).map(|r| r.owner).unwrap_or_default()
}

pub fn short_name(repo: &str) -> String {
    RepoRef::from_full(repo).map(|r| r.name).unwrap_or_else(|| repo.to_string())
}

pub fn chip_name(repo: &str, chosen: &[String]) -> String {
    let short = short_name(repo);
    if chosen.iter().filter(|r| same(&short_name(r), &short)).count() > 1 {
        repo.to_string()
    } else {
        short
    }
}

pub fn order_authors(found: Vec<PrAuthor>, me: Option<PrAuthor>) -> Vec<PrAuthor> {
    let mut known: Vec<(PrAuthor, usize)> = vec![];
    for a in found.into_iter().filter(|a| is_author(&a.login)) {
        match known.iter_mut().find(|(k, _)| same(&k.login, &a.login)) {
            Some((_, n)) => *n += 1,
            None => known.push((a, 1)),
        }
    }
    known.retain(|(a, _)| me.as_ref().is_none_or(|m| !same(&m.login, &a.login)));
    known.sort_by(|(a, x), (b, y)| y.cmp(x).then_with(|| a.login.to_lowercase().cmp(&b.login.to_lowercase())));
    let mut out: Vec<PrAuthor> = me.into_iter().map(|m| PrAuthor { is_me: true, ..m }).collect();
    out.extend(known.into_iter().map(|(a, _)| PrAuthor { is_me: false, ..a }));
    out
}

pub fn owners(me: Option<&str>, organizations: &[String], repos: &[RepoSummary]) -> Vec<String> {
    let mut out: Vec<String> = vec![];
    let add = |out: &mut Vec<String>, name: &str| {
        let fresh = !name.is_empty() && !out.iter().any(|o| same(o, name));
        if fresh {
            out.push(name.to_string());
        }
        fresh
    };
    if let Some(me) = me {
        add(&mut out, me);
    }
    for o in organizations {
        add(&mut out, o);
    }
    let mut others = 0;
    for r in repos {
        if others == OTHER_OWNERS {
            break;
        }
        if add(&mut out, &owner_of(&r.name_with_owner)) {
            others += 1;
        }
    }
    out
}

#[derive(Serialize, Clone, Debug, Default, PartialEq)]
pub struct AllPrsState {
    pub projects: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repo: Option<String>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub authors: BTreeMap<String, String>,
}

impl AllPrsState {
    fn from_value(v: &Value) -> Self {
        let mut projects: Vec<String> = vec![];
        for p in v.get("projects").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str) {
            if is_repo(p) && !projects.iter().any(|k| same(k, p)) {
                projects.push(p.to_string());
            }
        }
        let authors = v.get("authors").and_then(Value::as_object).into_iter().flatten();
        AllPrsState {
            projects,
            repo: v.get("repo").and_then(Value::as_str).map(str::to_string),
            authors: authors.filter_map(|(k, a)| Some((k.clone(), a.as_str().filter(|a| is_author(a))?.to_string()))).collect(),
        }
    }
}

impl<'de> Deserialize<'de> for AllPrsState {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        Ok(Self::from_value(&Value::deserialize(d)?))
    }
}

pub fn read_states<'de, D: Deserializer<'de>>(d: D) -> Result<HashMap<String, AllPrsState>, D::Error> {
    let v = Value::deserialize(d)?;
    Ok(v.as_object().into_iter().flatten().map(|(k, s)| (k.clone(), AllPrsState::from_value(s))).collect())
}

pub trait Store {
    fn load(&self, account: &str) -> AllPrsState;
    fn save(&self, account: &str, state: &AllPrsState);
}

pub struct SettingsStore;

impl Store for SettingsStore {
    fn load(&self, account: &str) -> AllPrsState {
        crate::settings::read(|s| s.all_prs.get(account).cloned()).unwrap_or_default()
    }

    fn save(&self, account: &str, state: &AllPrsState) {
        crate::settings::update(|s| {
            if *state == AllPrsState::default() {
                s.all_prs.remove(account);
            } else {
                s.all_prs.insert(account.to_string(), state.clone());
            }
        });
    }
}

#[derive(Default)]
pub struct MemoryStore(std::cell::RefCell<HashMap<String, AllPrsState>>);

impl Store for MemoryStore {
    fn load(&self, account: &str) -> AllPrsState {
        self.0.borrow().get(account).cloned().unwrap_or_default()
    }

    fn save(&self, account: &str, state: &AllPrsState) {
        self.0.borrow_mut().insert(account.to_string(), state.clone());
    }
}

pub struct AllPrsModel {
    store: Rc<dyn Store>,
    pub account: String,
    state: AllPrsState,
    pub repo: Option<String>,
    pub repos: Vec<RepoSummary>,
    pub organizations: Vec<String>,
    pub authors: Vec<PrAuthor>,
    pub repos_loaded: bool,
    pub loading_repos: bool,
    pub loading_authors: bool,
    pub repos_error: Option<String>,
    owner_repos: HashMap<String, Vec<RepoSummary>>,
    owner_errors: HashMap<String, String>,
    loading_owners: HashSet<String>,
    counts: HashMap<String, i64>,
    counts_at: Option<DateTime<Utc>>,
    account_generation: u64,
    catalog_generation: u64,
    authors_generation: u64,
}

impl AllPrsModel {
    pub fn new(store: Rc<dyn Store>) -> Self {
        AllPrsModel {
            store,
            account: String::new(),
            state: AllPrsState::default(),
            repo: None,
            repos: vec![],
            organizations: vec![],
            authors: vec![],
            repos_loaded: false,
            loading_repos: false,
            loading_authors: false,
            repos_error: None,
            owner_repos: HashMap::new(),
            owner_errors: HashMap::new(),
            loading_owners: HashSet::new(),
            counts: HashMap::new(),
            counts_at: None,
            account_generation: 0,
            catalog_generation: 0,
            authors_generation: 0,
        }
    }

    pub fn projects(&self) -> &[String] {
        &self.state.projects
    }

    pub fn author(&self) -> Option<&str> {
        self.state.authors.get(self.repo.as_ref()?).map(String::as_str)
    }

    pub fn query(&self) -> String {
        query(self.repo.as_deref(), self.author())
    }

    pub fn is_loading_owner(&self, login: &str) -> bool {
        self.loading_owners.contains(&login.to_lowercase())
    }

    pub fn owner_error(&self, login: &str) -> Option<&str> {
        self.owner_errors.get(&login.to_lowercase()).map(String::as_str)
    }

    pub fn is_owner_empty(&self, login: &str) -> bool {
        self.owner_repos.get(&login.to_lowercase()).is_some_and(Vec::is_empty)
    }

    pub fn is_chosen(&self, repo: &str) -> bool {
        self.state.projects.iter().any(|p| same(p, repo))
    }

    pub fn open(&self, repo: &str) -> Option<i64> {
        self.counts.get(&repo.to_lowercase()).copied().or_else(|| self.repos.iter().find(|r| same(&r.name_with_owner, repo)).map(|r| r.pull_requests.total_count))
    }

    fn save(&self) {
        self.store.save(&self.account, &self.state);
    }

    pub fn use_account(&mut self, account: &str) -> bool {
        if account == self.account {
            return false;
        }
        self.account = account.to_string();
        self.account_generation += 1;
        self.authors_generation += 1;
        self.forget();
        self.repos = vec![];
        self.organizations = vec![];
        self.counts.clear();
        self.counts_at = None;
        self.authors = vec![];
        self.loading_authors = false;
        self.state = self.store.load(account);
        let saved = self.state.repo.clone().unwrap_or_default();
        self.repo = self.state.projects.iter().find(|p| same(p, &saved)).or(self.state.projects.first()).cloned();
        true
    }

    fn forget(&mut self) {
        self.catalog_generation += 1;
        self.repos_loaded = false;
        self.loading_repos = false;
        self.repos_error = None;
        self.owner_repos.clear();
        self.owner_errors.clear();
        self.loading_owners.clear();
    }

    fn show(&mut self, repo: Option<String>) {
        self.repo = repo.clone();
        self.state.repo = repo;
        self.authors = vec![];
        self.loading_authors = false;
        self.authors_generation += 1;
    }

    pub fn select(&mut self, repo: &str) -> bool {
        let Some(known) = self.state.projects.iter().find(|p| same(p, repo)).cloned() else { return false };
        if self.repo.as_ref() == Some(&known) {
            return false;
        }
        self.show(Some(known));
        self.save();
        true
    }

    pub fn add(&mut self, repo: &str) -> bool {
        if !is_repo(repo) || self.is_chosen(repo) {
            return false;
        }
        self.state.projects.push(repo.to_string());
        if self.repo.is_none() {
            self.show(Some(repo.to_string()));
        }
        self.save();
        true
    }

    pub fn remove(&mut self, repo: &str) -> bool {
        if !self.is_chosen(repo) {
            return false;
        }
        self.state.projects.retain(|p| !same(p, repo));
        if self.repo.as_deref().is_some_and(|r| same(r, repo)) {
            let next = self.state.projects.first().cloned();
            self.show(next);
        }
        self.save();
        true
    }

    pub fn toggle(&mut self, repo: &str) -> bool {
        if self.is_chosen(repo) {
            self.remove(repo)
        } else {
            self.add(repo)
        }
    }

    pub fn set_author(&mut self, author: Option<&str>) -> bool {
        let Some(repo) = self.repo.clone() else { return false };
        if author.is_some_and(|a| !is_author(a)) || author == self.author() {
            return false;
        }
        match author {
            Some(a) => self.state.authors.insert(repo, a.to_string()),
            None => self.state.authors.remove(&repo),
        };
        self.save();
        true
    }

    pub fn account_generation(&self) -> u64 {
        self.account_generation
    }

    pub fn finish_add(&mut self, generation: u64, found: Result<Option<RepoInfo>, String>) -> AddResult {
        if generation != self.account_generation {
            return AddResult::Dropped;
        }
        let info = match found {
            Err(e) => return AddResult::Failed(e),
            Ok(info) => info.filter(|i| is_repo(&i.name_with_owner)),
        };
        let Some(info) = info else { return AddResult::NotFound };
        self.counts.insert(info.name_with_owner.to_lowercase(), info.pull_requests.total_count);
        self.add(&info.name_with_owner);
        self.select(&info.name_with_owner);
        AddResult::Added
    }

    pub fn begin_catalog(&mut self, refresh: bool) -> Option<u64> {
        if !refresh && (self.loading_repos || self.repos_loaded) {
            return None;
        }
        self.forget();
        self.loading_repos = true;
        Some(self.catalog_generation)
    }

    pub fn finish_catalog(&mut self, generation: u64, found: Result<Vec<RepoSummary>, String>) -> bool {
        if generation != self.catalog_generation {
            return false;
        }
        self.loading_repos = false;
        match found {
            Ok(repos) => {
                self.repos = repos;
                self.repos_loaded = true;
            }
            Err(e) => self.repos_error = Some(e),
        }
        true
    }

    pub fn finish_organizations(&mut self, generation: u64, found: Vec<String>) -> bool {
        if generation != self.catalog_generation {
            return false;
        }
        self.organizations = found;
        true
    }

    pub fn begin_owner(&mut self, login: &str) -> Option<u64> {
        let key = login.to_lowercase();
        if self.owner_repos.contains_key(&key) || !self.loading_owners.insert(key.clone()) {
            return None;
        }
        self.owner_errors.remove(&key);
        Some(self.catalog_generation)
    }

    pub fn finish_owner(&mut self, generation: u64, login: &str, found: Result<Vec<RepoSummary>, String>) -> bool {
        if generation != self.catalog_generation {
            return false;
        }
        let key = login.to_lowercase();
        self.loading_owners.remove(&key);
        match found {
            Ok(repos) => {
                self.owner_repos.insert(key, repos);
            }
            Err(e) => {
                self.owner_errors.insert(key, e);
            }
        }
        true
    }

    pub fn begin_authors(&mut self) -> Option<(u64, String)> {
        let repo = self.repo.clone()?;
        self.authors_generation += 1;
        self.loading_authors = true;
        Some((self.authors_generation, repo))
    }

    pub fn finish_authors(&mut self, generation: u64, found: Option<Vec<PrAuthor>>, me: Option<PrAuthor>) -> bool {
        if generation != self.authors_generation {
            return false;
        }
        self.loading_authors = false;
        if let Some(found) = found {
            self.authors = order_authors(found, me);
        }
        true
    }

    pub fn begin_counts(&mut self, now: DateTime<Utc>) -> Option<(u64, Vec<String>)> {
        let fresh = self.counts_at.is_some_and(|at| (now - at).to_std().is_ok_and(|age| age < COUNTS_MAX_AGE));
        if self.state.projects.is_empty() || fresh {
            return None;
        }
        self.counts_at = Some(now);
        Some((self.account_generation, self.state.projects.clone()))
    }

    pub fn finish_counts(&mut self, generation: u64, found: Vec<(String, i64)>) -> bool {
        if generation != self.account_generation {
            return false;
        }
        self.counts.extend(found.into_iter().map(|(repo, n)| (repo.to_lowercase(), n)));
        true
    }

    pub fn rows(&self, owner: Option<&str>) -> Vec<PickRow> {
        let row = |r: &RepoSummary| PickRow { name: r.name_with_owner.clone(), open: Some(r.pull_requests.total_count) };
        if let Some(owner) = owner {
            return match self.owner_repos.get(&owner.to_lowercase()) {
                Some(loaded) => loaded.iter().map(row).collect(),
                None => self.repos.iter().filter(|r| same(&owner_of(&r.name_with_owner), owner)).map(row).collect(),
            };
        }
        let extra = self.state.projects.iter().filter(|p| !self.repos.iter().any(|r| same(&r.name_with_owner, p)));
        extra.map(|p| PickRow { name: p.clone(), open: self.open(p) }).chain(self.repos.iter().map(row)).collect()
    }
}

pub async fn pages<E, Fut>(mut fetch: impl FnMut(Option<String>) -> Fut) -> Result<Vec<RepoSummary>, E>
where
    Fut: Future<Output = Result<Option<RepoConnection>, E>>,
{
    let mut all: Vec<RepoSummary> = vec![];
    let mut seen = HashSet::new();
    let mut after = None;
    for _ in 0..PAGE_LIMIT {
        let Some(page) = fetch(after).await? else { break };
        all.extend(page.nodes.into_iter().filter(|r| !r.is_archived && is_repo(&r.name_with_owner) && seen.insert(r.name_with_owner.to_lowercase())));
        after = page.page_info.end_cursor.filter(|_| page.page_info.has_next_page);
        if after.is_none() {
            break;
        }
    }
    Ok(all)
}

pub fn summary(name: &str, open: i64, archived: bool) -> RepoSummary {
    RepoSummary {
        name_with_owner: name.into(),
        description: None,
        is_private: false,
        is_fork: false,
        is_archived: archived,
        stargazer_count: 0,
        pushed_at: None,
        url: format!("https://github.com/{name}"),
        primary_language: None,
        pull_requests: crate::api::models::Count { total_count: open },
        issues: Default::default(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::models::PageInfo;

    const ACCOUNT: &str = "me@github.com";

    fn model(store: &Rc<MemoryStore>) -> AllPrsModel {
        let mut m = AllPrsModel::new(store.clone());
        m.use_account(ACCOUNT);
        m
    }

    fn info(name: &str, open: i64) -> RepoInfo {
        serde_json::from_value(serde_json::json!({ "nameWithOwner": name, "url": "", "isPrivate": false, "stargazerCount": 0, "forkCount": 0, "pullRequests": { "totalCount": open } })).unwrap()
    }

    fn logins(list: &[PrAuthor]) -> Vec<&str> {
        list.iter().map(|a| a.login.as_str()).collect()
    }

    #[test]
    fn reads_a_repository_from_text() {
        for (text, expected) in [
            ("owner/repo", Some("owner/repo")),
            ("  owner/repo ", Some("owner/repo")),
            ("https://github.com/owner/repo/pulls", Some("owner/repo")),
            ("https://github.com/owner/repo?tab=readme#top", Some("owner/repo")),
            ("https://www.github.com/owner/repo", Some("owner/repo")),
            ("git@github.com:x/y.git", Some("x/y")),
            ("ssh://git@github.com/x/y.git", Some("x/y")),
            ("github.com/x/y.git", Some("x/y")),
            ("me/my.github.io", Some("me/my.github.io")),
            ("me/my.github.io.git", Some("me/my.github.io")),
            ("client_app", None),
            ("a/b c", None),
            ("", None),
            ("owner/", None),
            ("a/..", None),
            ("a/é", None),
            ("a/b\"", None),
            ("a/b(c", None),
            ("https://gitlab.com/x/y", None),
            ("gitlab.com/x/y", None),
        ] {
            assert_eq!(parse_repo(text, "github.com").map(|r| r.full()).as_deref(), expected, "{text}");
        }
    }

    #[test]
    fn reads_the_enterprise_host_of_the_account_only() {
        let parsed = |text: &str, host: &str| parse_repo(text, host).map(|r| r.full());
        assert_eq!(parsed("https://git.acme.com/x/y/pulls", "git.acme.com").as_deref(), Some("x/y"));
        assert_eq!(parsed("git@git.acme.com:x/y.git", "git.acme.com").as_deref(), Some("x/y"));
        assert_eq!(parsed("https://git.acme.com/x/y", "github.com"), None);
        assert_eq!(parsed("https://github.com/x/y", "git.acme.com"), None);
    }

    #[test]
    fn builds_the_query_from_checked_parts() {
        assert_eq!(query(Some("acme/web"), None), "repo:acme/web");
        assert_eq!(query(Some("acme/web"), Some("sam-lee")), "repo:acme/web author:sam-lee");
        assert_eq!(query(Some("acme/web"), Some("dependabot[bot]")), "repo:acme/web author:app/dependabot");
        assert_eq!(query(Some("acme/web"), Some("sam is:closed")), "repo:acme/web");
        assert_eq!(query(Some("acme/web"), Some("sam\n")), "repo:acme/web");
        assert_eq!(query(Some("acme/web is:issue"), None), "");
        assert_eq!(query(Some("acme/web\n"), None), "");
        assert_eq!(query(None, Some("sam")), "");
    }

    #[test]
    fn short_names_grow_only_when_two_are_equal() {
        let chosen: Vec<String> = ["acme/web", "other/Web", "acme/api"].map(String::from).to_vec();
        assert_eq!(chosen.iter().map(|r| chip_name(r, &chosen)).collect::<Vec<_>>(), ["acme/web", "other/Web", "api"]);
        assert_eq!(chip_name("acme/web", &["acme/web".into(), "acme/api".into()]), "web");
    }

    #[test]
    fn authors_start_with_me_then_the_busiest() {
        let found = ["zoe", "bob", "amy", "bob", "me", "Zoe", "bad login"].map(|l| PrAuthor::new(l, None)).to_vec();
        let list = order_authors(found, Some(PrAuthor::new("Me", None)));
        assert_eq!(logins(&list), ["Me", "bob", "zoe", "amy"]);
        assert_eq!(list.iter().map(|a| a.is_me).collect::<Vec<_>>(), [true, false, false, false]);
        assert_eq!(logins(&order_authors(["bob", "amy"].map(|l| PrAuthor::new(l, None)).to_vec(), None)), ["amy", "bob"]);
    }

    #[test]
    fn owners_are_me_organizations_and_six_others() {
        let mut repos = vec![summary("me/a", 0, false), summary("acme/b", 0, false)];
        repos.extend((1..=9).map(|i| summary(&format!("other{i}/x"), 0, false)));
        repos.push(summary("other1/y", 0, false));
        let found = owners(Some("me"), &["Acme".into(), "ME".into()], &repos);
        assert_eq!(found, ["me", "Acme", "other1", "other2", "other3", "other4", "other5", "other6"]);
    }

    #[test]
    fn keeps_order_and_selection_across_a_restart() {
        let store = Rc::new(MemoryStore::default());
        let mut m = model(&store);
        for repo in ["z/last", "a/first", "m/mid", "A/First", "not a repo"] {
            m.add(repo);
        }
        assert_eq!(m.repo.as_deref(), Some("z/last"));
        m.select("m/mid");
        assert!(m.set_author(Some("sam")));
        assert!(!m.set_author(Some("sam is:closed")));
        let mut again = model(&store);
        assert_eq!(again.projects(), ["z/last", "a/first", "m/mid"]);
        assert_eq!(again.repo.as_deref(), Some("m/mid"));
        assert_eq!(again.query(), "repo:m/mid author:sam");
        again.select("a/first");
        assert_eq!(again.author(), None);
        again.select("m/mid");
        assert_eq!(again.author(), Some("sam"));
        again.set_author(None);
        assert_eq!(model(&store).author(), None);
    }

    #[test]
    fn removing_the_selected_project_shows_the_first_one_left() {
        let store = Rc::new(MemoryStore::default());
        let mut m = model(&store);
        for repo in ["a/a", "b/b", "c/c"] {
            m.add(repo);
        }
        m.select("c/c");
        m.remove("b/b");
        assert_eq!(m.repo.as_deref(), Some("c/c"));
        m.remove("c/c");
        assert_eq!(m.repo.as_deref(), Some("a/a"));
        m.remove("a/a");
        assert_eq!((m.repo.clone(), m.query()), (None, String::new()));
        assert!(model(&store).projects().is_empty());
    }

    #[test]
    fn broken_data_is_empty_and_a_missing_selection_falls_back() {
        for stored in ["5", "\"text\"", "{\"projects\": \"text\"}", "{\"projects\": [1, 2]}", "{\"projects\": {\"a\": 1}, \"repo\": 5}", "{\"projects\": [null, \"no slash\", \"a/b is:closed\"], \"authors\": 3}"] {
            let s: crate::settings::Settings = serde_json::from_str(&format!("{{\"theme_style\": \"system\", \"all_prs\": {{\"{ACCOUNT}\": {stored}}}}}")).unwrap();
            assert_eq!(s.theme_style, "system");
            assert_eq!(s.all_prs[ACCOUNT], AllPrsState::default(), "{stored}");
        }
        let s: crate::settings::Settings = serde_json::from_str("{\"all_prs\": []}").unwrap();
        assert!(s.all_prs.is_empty());
        let store = Rc::new(MemoryStore::default());
        store.save(ACCOUNT, &AllPrsState { projects: vec!["a/a".into(), "b/b".into()], repo: Some("gone/repo".into()), ..Default::default() });
        assert_eq!(model(&store).repo.as_deref(), Some("a/a"));
    }

    #[test]
    fn state_survives_the_settings_file() {
        let mut state = AllPrsState { projects: vec!["a/a".into()], repo: Some("a/a".into()), ..Default::default() };
        state.authors.insert("a/a".into(), "dependabot[bot]".into());
        let mut s = crate::settings::Settings::default();
        s.all_prs.insert(ACCOUNT.into(), state.clone());
        let back: crate::settings::Settings = serde_json::from_slice(&serde_json::to_vec(&s).unwrap()).unwrap();
        assert_eq!(back.all_prs[ACCOUNT], state);
    }

    #[test]
    fn accounts_do_not_share_their_choice() {
        let mut m = model(&Rc::new(MemoryStore::default()));
        m.add("a/a");
        m.use_account("me@git.acme.com");
        assert!(m.projects().is_empty());
        m.add("b/b");
        m.use_account(ACCOUNT);
        assert_eq!(m.projects(), ["a/a"]);
        assert_eq!(m.repo.as_deref(), Some("a/a"));
    }

    #[test]
    fn loads_four_pages_at_most_and_leaves_archived_out() {
        let mut asked: Vec<Option<String>> = vec![];
        let all = crate::rt::block_on(pages::<String, _>(|after| {
            asked.push(after);
            let n = asked.len();
            let nodes = vec![summary(&format!("me/r{n}"), n as i64, false), summary(&format!("me/old{n}"), 1, true)];
            std::future::ready(Ok(Some(RepoConnection { total_count: 99, page_info: PageInfo { has_next_page: true, end_cursor: Some(format!("c{n}")) }, nodes })))
        }))
        .unwrap();
        assert_eq!(asked, [None, Some("c1".into()), Some("c2".into()), Some("c3".into())]);
        let mut m = model(&Rc::new(MemoryStore::default()));
        m.add("else/where");
        let generation = m.begin_catalog(false).unwrap();
        assert!(m.begin_catalog(false).is_none());
        m.finish_catalog(generation, Ok(all));
        assert!(m.begin_catalog(false).is_none());
        assert_eq!(m.rows(None).iter().map(|r| r.name.as_str()).collect::<Vec<_>>(), ["else/where", "me/r1", "me/r2", "me/r3", "me/r4"]);
        assert_eq!(m.rows(Some("ME")).len(), 4);
        assert!(m.begin_catalog(true).is_some());
        assert_eq!(m.repos.len(), 4);
    }

    #[test]
    fn owner_pages_are_kept_until_refresh_and_a_failure_is_asked_again() {
        let mut m = model(&Rc::new(MemoryStore::default()));
        let g = m.begin_owner("acme").unwrap();
        assert!(m.begin_owner("Acme").is_none() && m.is_loading_owner("acme"));
        m.finish_owner(g, "acme", Err("no access".into()));
        assert_eq!(m.owner_error("acme"), Some("no access"));
        let g = m.begin_owner("acme").unwrap();
        assert_eq!(m.owner_error("acme"), None);
        m.finish_owner(g, "acme", Ok(vec![summary("acme/web", 0, false)]));
        assert!(m.begin_owner("acme").is_none());
        assert_eq!(m.rows(Some("acme")).len(), 1);
        let g = m.begin_owner("empty").unwrap();
        m.finish_owner(g, "empty", Ok(vec![]));
        assert!(m.is_owner_empty("empty") && !m.is_owner_empty("acme"));
        m.begin_catalog(true);
        assert!(m.begin_owner("acme").is_some());
    }

    #[test]
    fn a_late_answer_for_another_project_or_account_is_dropped() {
        let mut m = model(&Rc::new(MemoryStore::default()));
        m.add("a/a");
        m.add("b/b");
        let (slow, _) = m.begin_authors().unwrap();
        m.select("b/b");
        let (fast, repo) = m.begin_authors().unwrap();
        assert_eq!(repo, "b/b");
        assert!(m.finish_authors(fast, Some(vec![PrAuthor::new("bea", None)]), None));
        assert!(!m.finish_authors(slow, Some(vec![PrAuthor::new("al", None)]), None));
        assert_eq!(logins(&m.authors), ["bea"]);
        let catalog = m.begin_catalog(false).unwrap();
        let adding = m.account_generation();
        let (counting, _) = m.begin_counts(Utc::now()).unwrap();
        m.use_account("other@github.com");
        assert!(!m.finish_catalog(catalog, Ok(vec![summary("me/private", 0, false)])));
        assert!(!m.finish_organizations(catalog, vec!["acme".into()]));
        assert!(!m.finish_counts(counting, vec![("a/a".into(), 9)]));
        assert_eq!(m.finish_add(adding, Ok(Some(info("c/c", 0)))), AddResult::Dropped);
        assert!(m.repos.is_empty() && m.projects().is_empty() && !m.loading_repos);
        assert_eq!(m.open("a/a"), None);
    }

    #[test]
    fn adding_checks_the_repository_first() {
        let mut m = model(&Rc::new(MemoryStore::default()));
        let g = m.account_generation();
        assert_eq!(m.finish_add(g, Ok(None)), AddResult::NotFound);
        assert_eq!(m.finish_add(g, Err("offline".into())), AddResult::Failed("offline".into()));
        assert!(m.projects().is_empty());
        m.add("first/one");
        assert_eq!(m.finish_add(g, Ok(Some(info("Acme/Web", 3)))), AddResult::Added);
        assert_eq!(m.repo.as_deref(), Some("Acme/Web"));
        assert_eq!(m.open("acme/web"), Some(3));
    }

    #[test]
    fn open_counts_are_asked_once_a_minute_for_all_chips() {
        let mut m = model(&Rc::new(MemoryStore::default()));
        let start = Utc::now();
        assert!(m.begin_counts(start).is_none());
        m.add("a/a");
        m.add("b/b");
        let (g, asked) = m.begin_counts(start).unwrap();
        assert_eq!(asked, ["a/a", "b/b"]);
        m.finish_counts(g, vec![("a/a".into(), 2)]);
        assert!(m.begin_counts(start + chrono::Duration::seconds(59)).is_none());
        assert!(m.begin_counts(start + chrono::Duration::seconds(60)).is_some());
        assert_eq!((m.open("A/a"), m.open("b/b")), (Some(2), None));
    }
}
