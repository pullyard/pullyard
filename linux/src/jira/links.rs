use std::sync::LazyLock;

use regex::Regex;

use super::{base_url, JiraConnection, JiraIssue, LinkTarget};

static ISSUE_KEY: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\A[A-Z][A-Z0-9_]+-[0-9]+\z").expect("issue key regex"));

pub(super) fn is_issue_key(key: &str) -> bool {
    ISSUE_KEY.is_match(key)
}

pub fn link_target(url: &str, connections: &[JiraConnection]) -> Option<LinkTarget> {
    let url = url::Url::parse(url).ok()?;
    if !matches!(url.scheme(), "http" | "https") {
        return None;
    }
    let host = url.host_str()?;
    let connected = connections
        .iter()
        .filter_map(|c| {
            let site = c.base()?;
            let base = url::Url::parse(&site).ok()?;
            let prefix = base.path().trim_end_matches('/').to_string();
            let same = base.host_str() == Some(host) && base.port() == url.port() && url.path().starts_with(&format!("{prefix}/"));
            same.then_some((site, prefix))
        })
        .reduce(|best, next| if next.1.len() > best.1.len() { next } else { best });
    let (site, prefix) = match connected {
        Some(found) => found,
        None if url.port().is_none() && host.strip_suffix(".atlassian.net").is_some_and(|name| !name.is_empty()) => (format!("https://{host}"), String::new()),
        None => return None,
    };
    let path = percent_encoding::percent_decode_str(&url.path()[prefix.len()..]).decode_utf8().ok()?.into_owned();
    let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
    let first = *parts.first()?;
    if first == "wiki" {
        return None;
    }
    let selected = url.query_pairs().find(|(name, _)| name == "selectedIssue").map(|(_, value)| value.into_owned());
    let browsed = parts.get(1).filter(|_| first == "browse").map(|p| p.to_string());
    let listed = parts.iter().rposition(|p| *p == "issues").and_then(|i| parts.get(i + 1)).map(|p| p.to_string());
    let key = [selected, browsed, listed].into_iter().flatten().map(|k| k.to_ascii_uppercase()).find(|k| is_issue_key(k))?;
    Some(LinkTarget { site, key })
}

pub fn placeholder(target: &LinkTarget) -> JiraIssue {
    JiraIssue { key: target.key.clone(), url: format!("{}/browse/{}", target.site, target.key), ..Default::default() }
}

pub fn parent_of(issue: &JiraIssue) -> Option<JiraIssue> {
    if let Some(parent) = &issue.parent {
        return Some((**parent).clone());
    }
    let key = issue.parent_key.clone().filter(|k| !k.is_empty())?;
    Some(JiraIssue {
        url: format!("{}/browse/{key}", issue.site_base()),
        summary: issue.parent_summary.clone().unwrap_or_default(),
        connection_id: issue.connection_id.clone(),
        key,
        ..Default::default()
    })
}

pub fn on_site(connection: &JiraConnection, issue: &JiraIssue) -> bool {
    let site = base_url(&issue.site_base());
    site.is_some() && connection.base() == site
}

pub fn candidates(issue: &JiraIssue, preferred: Option<&str>, all: &[JiraConnection]) -> Vec<JiraConnection> {
    let same_site: Vec<&JiraConnection> = all.iter().filter(|c| on_site(c, issue)).collect();
    let own = same_site.iter().copied().find(|c| issue.connection_id.as_deref() == Some(c.id.as_str()));
    let near = same_site.iter().copied().find(|c| preferred == Some(c.id.as_str()));
    let mut out: Vec<JiraConnection> = vec![];
    for c in own.into_iter().chain(near).chain(same_site.iter().copied()) {
        if !out.iter().any(|x| x.id == c.id) {
            out.push(c.clone());
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn connection(id: &str, site: &str) -> JiraConnection {
        JiraConnection { id: id.into(), name: id.into(), site: site.into(), ..Default::default() }
    }

    fn sites() -> Vec<JiraConnection> {
        vec![connection("acme", "https://acme.atlassian.net"), connection("self", "https://tools.example.com/jira")]
    }

    fn ids(list: &[JiraConnection]) -> Vec<&str> {
        list.iter().map(|c| c.id.as_str()).collect()
    }

    fn item(site: &str, key: &str) -> JiraIssue {
        placeholder(&LinkTarget { site: site.into(), key: key.into() })
    }

    #[test]
    fn recognizes_work_item_links() {
        let acme = "https://acme.atlassian.net";
        for (link, site, key) in [
            ("https://acme.atlassian.net/browse/KRIS-792", acme, "KRIS-792"),
            ("https://acme.atlassian.net/browse/KRIS-792?focusedCommentId=1", acme, "KRIS-792"),
            ("https://acme.atlassian.net/jira/software/c/projects/KRIS/boards/1?selectedIssue=KRIS-7", acme, "KRIS-7"),
            ("https://acme.atlassian.net/jira/software/projects/KRIS/issues/KRIS-8", acme, "KRIS-8"),
            ("https://tools.example.com/jira/browse/OPS-1", "https://tools.example.com/jira", "OPS-1"),
            ("https://other.atlassian.net/browse/X1-2", "https://other.atlassian.net", "X1-2"),
            ("https://ACME.atlassian.net/browse/kris-792/", acme, "KRIS-792"),
            ("http://acme.atlassian.net/browse/KRIS-1", acme, "KRIS-1"),
            ("https://acme.atlassian.net:443/browse/KRIS-1", acme, "KRIS-1"),
            ("https://acme.atlassian.net/browse/KRIS-1?selectedIssue=KRIS-7", acme, "KRIS-7"),
            ("https://acme.atlassian.net/browse/KRIS-1?selectedIssue=x", acme, "KRIS-1"),
        ] {
            assert_eq!(link_target(link, &sites()), Some(LinkTarget { site: site.into(), key: key.into() }), "{link}");
        }
    }

    #[test]
    fn rejects_other_links() {
        for link in [
            "https://acme.atlassian.net/browse/KRIS",
            "https://acme.atlassian.net/wiki/spaces/A/pages/1",
            "https://tools.example.com/other/browse/OPS-1",
            "https://github.com/browse/OPS-1",
            "mailto:a@acme.atlassian.net",
            "https://acme.atlassian.net.evil.example/browse/KRIS-1",
            "https://acme.atlassian.net@evil.example/browse/KRIS-1",
            "https://atlassian.net/browse/KRIS-1",
            "https://other.atlassian.net:8443/browse/X1-2",
            "https://acme.atlassian.net:8443/browse/KRIS-1",
            "https://acme.atlassian.net/browse/KRIS-1%0A",
            "https://acme.atlassian.net/?selectedIssue=KRIS-4",
            "https://acme.atlassian.net/jira/servicedesk/projects/HELP/queues/custom/1/HELP-5",
            "javascript:alert(1)",
            "file:///c:/x",
            "not a url",
        ] {
            assert_eq!(link_target(link, &sites()), None, "{link}");
        }
    }

    #[test]
    fn longest_base_path_wins() {
        let list = [connection("root", "https://t.example"), connection("path", "https://t.example/jira")];
        assert_eq!(link_target("https://t.example/jira/browse/AB-1", &list), Some(LinkTarget { site: "https://t.example/jira".into(), key: "AB-1".into() }));
        assert_eq!(link_target("https://t.example/browse/AB-1", &list), Some(LinkTarget { site: "https://t.example".into(), key: "AB-1".into() }));
    }

    #[test]
    fn tries_own_then_preferred_then_same_site() {
        let all = [connection("a", "acme.atlassian.net"), connection("b", "beta.atlassian.net"), connection("c", "https://acme.atlassian.net/")];
        let k1 = item("https://acme.atlassian.net", "K-1");
        assert_eq!(ids(&candidates(&k1, Some("c"), &all)), vec!["c", "a"]);
        assert_eq!(ids(&candidates(&k1, Some("b"), &all)), vec!["a", "c"]);
        assert_eq!(ids(&candidates(&k1.clone().with_connection(Some("c")), Some("a"), &all)), vec!["c", "a"]);
        assert_eq!(ids(&candidates(&k1.clone().with_connection(Some("b")), None, &all)), vec!["a", "c"]);
        assert!(candidates(&item("https://other.atlassian.net", "K-1"), Some("a"), &all).is_empty());
    }

    #[test]
    fn a_connection_moved_to_another_site_is_not_used() {
        let k1 = item("https://acme.atlassian.net", "K-1").with_connection(Some("a"));
        let moved = connection("a", "beta.atlassian.net");
        assert!(!on_site(&moved, &k1));
        assert!(on_site(&connection("a", "https://acme.atlassian.net/"), &k1));
        assert!(!on_site(&connection("a", "https://tools.example.com/jira"), &item("https://tools.example.com", "K-1")));
        assert_eq!(ids(&candidates(&k1, None, &[moved, connection("c", "acme.atlassian.net")])), vec!["c"]);
    }

    #[test]
    fn parent_falls_back_to_key_and_summary() {
        let mut child = item("https://acme.atlassian.net", "WEB-42").with_connection(Some("c1"));
        assert_eq!(parent_of(&child), None);
        child.parent_key = Some("WEB-1".into());
        child.parent_summary = Some("Faster search".into());
        let stub = parent_of(&child).expect("stub parent");
        assert_eq!((stub.key.as_str(), stub.summary.as_str(), stub.url.as_str(), stub.connection_id.as_deref()), ("WEB-1", "Faster search", "https://acme.atlassian.net/browse/WEB-1", Some("c1")));
        child.parent = Some(Box::new(JiraIssue { kind: Some("Epic".into()), ..stub }));
        assert_eq!(parent_of(&child).and_then(|p| p.kind).as_deref(), Some("Epic"));
    }

    #[test]
    fn same_key_on_two_sites_has_two_addresses() {
        assert_ne!(item("https://acme.atlassian.net", "K-1").url, item("https://beta.atlassian.net", "K-1").url);
    }
}
