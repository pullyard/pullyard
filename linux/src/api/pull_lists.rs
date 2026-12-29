use serde::Deserialize;
use serde_json::{json, Map, Value};

use super::models::*;
use super::{ApiResult, GitHubApi};
use crate::all_prs::{is_repo, PrAuthor};

const ORGANIZATIONS: &str = "query Orgs { viewer { organizations(first: 50) { nodes { login avatarUrl } } } }";

const OWNER_REPOS: &str = "query OwnerRepos($login: String!, $after: String) { repositoryOwner(login: $login) { repositories(first: 50, after: $after, orderBy: {field: PUSHED_AT, direction: DESC}) { totalCount pageInfo { hasNextPage endCursor } nodes { nameWithOwner description isPrivate isFork isArchived stargazerCount pushedAt url primaryLanguage { name color } pullRequests(states: OPEN) { totalCount } issues(states: OPEN) { totalCount } } } } }";

const PULL_REQUEST_AUTHORS: &str = "query PullRequestAuthors($q: String!) { search(query: $q, type: ISSUE, first: 100) { nodes { ... on PullRequest { author { __typename login avatarUrl } } } } }";

const DEPARTED: &str = "query Departed($ids: [ID!]!) { nodes(ids: $ids) { ... on PullRequest { id merged mergedAt url title baseRefName } } }";

#[derive(Debug, Clone, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct DepartedPull {
    pub id: String,
    #[serde(default)]
    pub merged: bool,
    #[serde(default)]
    pub merged_at: Option<Date>,
    pub url: String,
    pub title: String,
    #[serde(default)]
    pub base_ref_name: String,
}

fn counts_request(repos: &[String]) -> Option<(String, Value, Vec<String>)> {
    let asked: Vec<String> = repos.iter().filter(|r| is_repo(r)).cloned().collect();
    if asked.is_empty() {
        return None;
    }
    let mut vars = Map::new();
    let (mut params, mut fields) = (vec![], String::new());
    for (i, repo) in asked.iter().enumerate() {
        let r = RepoRef::from_full(repo)?;
        vars.insert(format!("o{i}"), r.owner.into());
        vars.insert(format!("n{i}"), r.name.into());
        params.push(format!("$o{i}: String!, $n{i}: String!"));
        fields.push_str(&format!(" r{i}: repository(owner: $o{i}, name: $n{i}) {{ pullRequests(states: OPEN) {{ totalCount }} }}"));
    }
    Some((format!("query OpenCounts({}) {{{fields} }}", params.join(", ")), Value::Object(vars), asked))
}

fn read_counts(data: &Value, asked: &[String]) -> Vec<(String, i64)> {
    let count = |i: usize| data.get(format!("r{i}"))?.get("pullRequests")?.get("totalCount")?.as_i64();
    asked.iter().enumerate().filter_map(|(i, repo)| Some((repo.clone(), count(i)?))).collect()
}

fn read_authors(nodes: &[Value]) -> Vec<PrAuthor> {
    nodes
        .iter()
        .filter_map(|n| {
            let author = n.get("author")?;
            let login = author.get("login")?.as_str()?;
            let bot = author.get("__typename").and_then(Value::as_str) == Some("Bot") && !login.ends_with("[bot]");
            Some(PrAuthor::new(&if bot { format!("{login}[bot]") } else { login.to_string() }, author.get("avatarUrl").and_then(Value::as_str).map(str::to_string)))
        })
        .collect()
}

impl GitHubApi {
    pub async fn organizations(&self) -> ApiResult<Vec<String>> {
        #[derive(Deserialize)]
        struct Viewer {
            #[serde(default)]
            organizations: Nodes<Login>,
        }
        #[derive(Deserialize)]
        struct R {
            viewer: Viewer,
        }
        let r: R = self.graphql("organizations", ORGANIZATIONS, json!({}), false).await?;
        Ok(r.viewer.organizations.nodes.into_iter().map(|o| o.login).collect())
    }

    pub async fn owner_repos(&self, login: &str, after: Option<String>) -> ApiResult<Option<RepoConnection>> {
        #[derive(Deserialize)]
        struct Owner {
            repositories: Option<RepoConnection>,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct R {
            repository_owner: Option<Owner>,
        }
        let r: R = self.graphql("ownerRepos", OWNER_REPOS, json!({ "login": login, "after": after }), false).await?;
        Ok(r.repository_owner.and_then(|o| o.repositories))
    }

    pub async fn pull_request_authors(&self, repo: &str) -> ApiResult<Vec<PrAuthor>> {
        #[derive(Deserialize)]
        struct R {
            #[serde(default)]
            search: Nodes<Value>,
        }
        let r: R = self.graphql("pullRequestAuthors", PULL_REQUEST_AUTHORS, json!({ "q": format!("repo:{repo} is:pr archived:false sort:updated-desc") }), false).await?;
        Ok(read_authors(&r.search.nodes))
    }

    pub async fn open_pull_request_counts(&self, repos: &[String]) -> ApiResult<Vec<(String, i64)>> {
        let Some((query, vars, asked)) = counts_request(repos) else { return Ok(vec![]) };
        let data: Value = self.graphql("openCounts", &query, vars, false).await?;
        Ok(read_counts(&data, &asked))
    }

    pub async fn departed(&self, ids: &[String]) -> ApiResult<Vec<DepartedPull>> {
        #[derive(Deserialize)]
        struct R {
            #[serde(default)]
            nodes: Vec<Value>,
        }
        let r: R = self.graphql("departed", DEPARTED, json!({ "ids": ids }), false).await?;
        Ok(r.nodes.into_iter().filter_map(|n| serde_json::from_value(n).ok()).collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_request_counts_every_repository_and_skips_the_missing() {
        let (query, vars, asked) = counts_request(&["a/a".into(), "b/b".into(), "bad name".into()]).unwrap();
        assert_eq!(vars["n1"], "b");
        assert!(!vars.to_string().contains("bad name") && vars.as_object().unwrap().len() == 4);
        assert!(query.contains("r1: repository(owner: $o1, name: $n1)") && !query.contains("r2"));
        assert!(crate::api::is_graphql_read(&query));
        let data = json!({ "r0": { "pullRequests": { "totalCount": 4 } }, "r1": null });
        assert_eq!(read_counts(&data, &asked), [("a/a".to_string(), 4)]);
        assert!(counts_request(&["bad name".into()]).is_none());
    }

    #[test]
    fn bot_authors_carry_their_suffix() {
        let nodes = [json!({ "author": { "__typename": "Bot", "login": "renovate" } }), json!({ "author": null }), json!({}), json!({ "author": { "__typename": "User", "login": "sam", "avatarUrl": "u" } })];
        let found = read_authors(&nodes);
        assert_eq!(found, [PrAuthor::new("renovate[bot]", None), PrAuthor::new("sam", Some("u".into()))]);
    }
}
