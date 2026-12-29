use crate::api::{ApiError, ErrorKind};

use super::{Children, Detail, JiraConnection, JiraIssue, JiraIssueLink, LinkGroup};

pub fn merge_children(children: Vec<JiraIssue>, subtasks: &[JiraIssue]) -> Vec<JiraIssue> {
    let mut out = children;
    for subtask in subtasks {
        if !out.iter().any(|c| c.key == subtask.key) {
            out.push(subtask.clone());
        }
    }
    out
}

pub fn only_subtasks(children: &[JiraIssue]) -> bool {
    children.iter().all(|c| c.is_subtask)
}

pub fn done_count(children: &[JiraIssue]) -> usize {
    children.iter().filter(|c| c.is_done()).count()
}

pub fn link_groups(links: &[JiraIssueLink]) -> Vec<LinkGroup> {
    let mut out: Vec<LinkGroup> = vec![];
    for link in links {
        let mut c = link.relation.chars();
        let title = c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default();
        match out.iter_mut().find(|g| g.title == title) {
            Some(group) => group.issues.push(link.issue.clone()),
            None => out.push(LinkGroup { title, issues: vec![link.issue.clone()] }),
        }
    }
    out
}

pub fn replace_related(owner: &mut JiraIssue, updated: &JiraIssue) {
    let row = JiraIssue { parent: None, subtasks: vec![], links: vec![], ..updated.clone() };
    if let Some(parent) = owner.parent.as_deref_mut().filter(|p| p.url == updated.url) {
        *parent = row.clone();
        owner.parent_summary = Some(updated.summary.clone());
    }
    for issue in owner.subtasks.iter_mut().chain(owner.links.iter_mut().map(|l| &mut l.issue)).filter(|i| i.url == updated.url) {
        *issue = row.clone();
    }
}

pub fn detail_outcome(failures: &[ApiError], host: &str, site_connected: bool) -> Detail {
    match failures.iter().find(|e| !matches!(e.status, 403 | 404)) {
        Some(e) if site_connected => Detail::Failed(failure_text(e, host)),
        _ => Detail::NoAccess { site_connected },
    }
}

pub fn failure_text(e: &ApiError, host: &str) -> String {
    match e.status {
        _ if e.kind == ErrorKind::Network => format!("Couldn’t reach {host}. Check your connection and try again."),
        429 => "Jira rate limit reached. Try again in a minute.".into(),
        500..=599 => "Jira isn’t responding properly right now. Try again in a minute.".into(),
        _ => e.message.clone(),
    }
}

pub(super) fn missing_token(connection: &JiraConnection) -> ApiError {
    ApiError::new(format!("{} has no token. Reconnect it in Settings → Jira.", connection.name))
}

pub(super) fn family_of(found: Option<Children>, issue: &JiraIssue) -> Children {
    let failed = found.is_none();
    let (children, truncated) = found.map(|c| (c.issues, c.truncated)).unwrap_or_default();
    let children = children.into_iter().map(|c| c.with_connection(issue.connection_id.as_deref())).collect();
    Children { issues: merge_children(children, &issue.subtasks), truncated, failed }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(key: &str, summary: &str, category: &str) -> JiraIssue {
        JiraIssue { key: key.into(), summary: summary.into(), status_category: category.into(), url: format!("https://acme.atlassian.net/browse/{key}"), ..Default::default() }
    }

    fn keys(list: &[JiraIssue]) -> Vec<&str> {
        list.iter().map(|i| i.key.as_str()).collect()
    }

    fn failed(text: &str) -> Detail {
        Detail::Failed(text.into())
    }

    #[test]
    fn children_come_before_missing_subtasks() {
        let merged = merge_children(vec![item("A-2", "child", ""), item("A-3", "child", "")], &[item("A-3", "subtask", ""), item("A-4", "subtask", "")]);
        assert_eq!(keys(&merged), vec!["A-2", "A-3", "A-4"]);
        assert_eq!(merged[1].summary, "child");
    }

    #[test]
    fn counts_done_and_recognizes_subtasks() {
        let mut list = vec![item("A-1", "", "done"), item("A-2", "", "new"), item("A-3", "", "done")];
        assert_eq!(done_count(&list), 2);
        assert!(!only_subtasks(&list));
        list.iter_mut().for_each(|i| i.is_subtask = true);
        assert!(only_subtasks(&list));
    }

    #[test]
    fn groups_links_by_relation() {
        let link = |relation: &str, key: &str| JiraIssueLink { relation: relation.into(), issue: item(key, "", "") };
        let groups = link_groups(&[link("blocks", "A-1"), link("relates to", "A-2"), link("blocks", "A-3")]);
        assert_eq!(groups.iter().map(|g| (g.title.as_str(), keys(&g.issues))).collect::<Vec<_>>(), vec![("Blocks", vec!["A-1", "A-3"]), ("Relates to", vec!["A-2"])]);
    }

    #[test]
    fn replaces_parent_subtask_and_link_rows() {
        let mut owner = item("A-1", "", "new");
        owner.parent = Some(Box::new(item("A-9", "old", "new")));
        owner.subtasks = vec![item("A-2", "", "new"), item("A-3", "", "new")];
        owner.links = vec![JiraIssueLink { relation: "blocks".into(), issue: item("A-2", "", "new") }];
        let before = owner.clone();
        let mut elsewhere = item("A-2", "", "done");
        elsewhere.url = "https://beta.atlassian.net/browse/A-2".into();
        replace_related(&mut owner, &elsewhere);
        assert_eq!(owner, before);
        let mut updated = item("A-2", "", "done");
        updated.parent = Some(Box::new(before.clone()));
        replace_related(&mut owner, &updated);
        assert!(owner.subtasks[0].is_done() && owner.links[0].issue.is_done());
        assert_eq!(owner.subtasks[0].parent, None);
        assert_eq!(owner.subtasks[1], before.subtasks[1]);
        replace_related(&mut owner, &item("A-9", "new", "done"));
        assert_eq!(owner.parent_summary.as_deref(), Some("new"));
        assert!(owner.parent.is_some_and(|p| p.is_done()));
    }

    #[test]
    fn missing_everywhere_is_no_access() {
        let failures = [ApiError::with_status("no", 403), ApiError::with_status("no", 404)];
        assert_eq!(detail_outcome(&failures, "acme.atlassian.net", true), Detail::NoAccess { site_connected: true });
        assert_eq!(detail_outcome(&[], "", false), Detail::NoAccess { site_connected: false });
    }

    #[test]
    fn other_failures_win_over_no_access() {
        let rejected = crate::jira::error_message(401, b"{}");
        let missing = || ApiError::with_status("no", 404);
        let show = |e: ApiError| detail_outcome(&[missing(), e, missing()], "acme.atlassian.net", true);
        assert_eq!(show(ApiError::with_status(rejected, 401)), failed("Jira rejected the credentials (401). Check the email and API token."));
        assert_eq!(show(ApiError::with_status("raw", 429)), failed("Jira rate limit reached. Try again in a minute."));
        assert_eq!(show(ApiError::with_status("raw", 503)), failed("Jira isn’t responding properly right now. Try again in a minute."));
        assert_eq!(show(ApiError::new("raw").with_kind(ErrorKind::Network)), failed("Couldn’t reach acme.atlassian.net. Check your connection and try again."));
        assert_eq!(show(missing_token(&JiraConnection { name: "A".into(), ..Default::default() })), failed("A has no token. Reconnect it in Settings → Jira."));
        assert_eq!(show(ApiError::new("Jira sent a web page instead of data.")), failed("Jira sent a web page instead of data."));
    }

    #[test]
    fn failed_children_keep_the_subtasks() {
        let mut owner = item("A-1", "", "").with_connection(Some("c1"));
        owner.subtasks = vec![item("A-2", "", "")];
        let family = family_of(None, &owner);
        assert!(family.failed && !family.truncated);
        assert_eq!(keys(&family.issues), vec!["A-2"]);
        let family = family_of(Some(Children { issues: vec![item("A-3", "", "")], truncated: true, failed: false }), &owner);
        assert!(!family.failed && family.truncated);
        assert_eq!(keys(&family.issues), vec!["A-3", "A-2"]);
        assert_eq!(family.issues[0].connection_id.as_deref(), Some("c1"));
    }
}
