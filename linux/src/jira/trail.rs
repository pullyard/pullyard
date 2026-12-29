use std::collections::HashMap;

use chrono::{DateTime, Utc};

use super::{replace_related, Children, Detail, JiraIssue, JiraTransition};

#[derive(Clone, Debug, PartialEq)]
pub struct StatusChange {
    pub before: String,
    pub issue: JiraIssue,
    pub complete: bool,
}

impl StatusChange {
    pub fn new(before: &JiraIssue, to: &JiraTransition, reread: Option<JiraIssue>) -> Self {
        let address = before.url.clone();
        match reread {
            Some(issue) => StatusChange { before: address, issue, complete: true },
            None => StatusChange { before: address, issue: JiraIssue { status: to.to.clone(), status_category: to.to_category.clone(), status_id: to.to_id.clone(), ..before.clone() }, complete: false },
        }
    }

    pub fn is_about(&self, address: &str) -> bool {
        address == self.issue.url || address == self.before
    }

    pub fn concerns(&self, keys: &[String], loaded: &[JiraIssue]) -> bool {
        keys.contains(&self.issue.key) || loaded.iter().any(|i| self.is_about(&i.url))
    }

    pub fn apply(&self, target: &mut JiraIssue) {
        if !self.complete {
            let related = target.parent.as_deref_mut().into_iter().chain(target.subtasks.iter_mut()).chain(target.links.iter_mut().map(|l| &mut l.issue));
            for issue in related {
                self.mark(issue);
            }
            self.mark(target);
        } else if self.is_about(&target.url) {
            *target = self.issue.clone();
        } else {
            let related = target.parent.as_deref_mut().into_iter().chain(target.subtasks.iter_mut()).chain(target.links.iter_mut().map(|l| &mut l.issue));
            for issue in related.filter(|i| i.url == self.before) {
                issue.url = self.issue.url.clone();
            }
            replace_related(target, &self.issue);
        }
    }

    pub fn mark(&self, issue: &mut JiraIssue) {
        if self.is_about(&issue.url) {
            issue.status = self.issue.status.clone();
            issue.status_category = self.issue.status_category.clone();
            issue.status_id = self.issue.status_id.clone();
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Place {
    Before(String),
    After(String),
}

#[derive(Clone, Debug, PartialEq)]
pub enum Edit {
    Change(StatusChange),
    Place(Place),
    Sprint(Option<i64>),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Operation {
    pub id: u64,
    pub address: String,
    pub edit: Edit,
    pub confirmed: Option<u64>,
    pub updated: Option<DateTime<Utc>>,
}

#[derive(Default)]
pub struct Changes {
    clock: u64,
    list: Vec<Operation>,
}

impl Changes {
    pub fn starting_at(clock: u64) -> Self {
        Changes { clock, list: vec![] }
    }

    pub fn tick(&mut self) -> u64 {
        self.clock += 1;
        self.clock
    }

    pub fn operations(&self) -> &[Operation] {
        &self.list
    }

    pub fn push(&mut self, change: StatusChange) {
        if change.complete {
            self.list.retain(|o| o.confirmed.is_none() || !matches!(&o.edit, Edit::Change(c) if c.issue.url == change.issue.url));
        }
        let id = self.tick();
        let updated = change.issue.updated.filter(|_| change.complete);
        self.list.push(Operation { id, address: change.issue.url.clone(), edit: Edit::Change(change), confirmed: Some(id), updated });
    }

    pub fn begin(&mut self, address: &str, edit: Edit) -> u64 {
        let id = self.tick();
        self.list.push(Operation { id, address: address.to_string(), edit, confirmed: None, updated: None });
        id
    }

    pub fn confirm(&mut self, id: u64, updated: Option<DateTime<Utc>>) {
        let at = self.tick();
        if let Some(operation) = self.list.iter_mut().find(|o| o.id == id) {
            operation.confirmed = Some(at);
            operation.updated = updated;
        }
    }

    pub fn refuse(&mut self, id: u64) {
        self.list.retain(|o| o.id != id);
    }

    pub fn drop_places(&mut self) {
        self.list.retain(|o| !matches!(o.edit, Edit::Place(_)));
    }

    pub fn loaded(&mut self, started: u64, updated: impl Fn(&str) -> Option<DateTime<Utc>>) {
        self.list.retain(|o| {
            let newer = o.confirmed.is_none_or(|at| at > started);
            newer || o.updated.is_some_and(|mine| updated(&o.address).is_some_and(|theirs| theirs < mine))
        });
    }

    pub fn apply_since(&self, started: u64, target: &mut JiraIssue) {
        for operation in self.list.iter().filter(|o| o.confirmed.is_some_and(|at| at > started)) {
            if let Edit::Change(change) = &operation.edit {
                change.apply(target);
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum Phase {
    Loading,
    Loaded,
    NoAccess { site_connected: bool },
    Failed(String),
}

#[derive(Clone)]
pub struct TrailItem {
    pub issue: JiraIssue,
    pub complete: bool,
    pub phase: Phase,
    pub children: Option<Children>,
    preferred: Option<String>,
    load: u64,
    children_load: u64,
}

pub struct Load {
    pub id: u64,
    pub issue: JiraIssue,
    pub preferred: Option<String>,
}

#[derive(Default)]
pub struct Trail {
    items: HashMap<String, TrailItem>,
    renamed: HashMap<String, String>,
    steps: Vec<(u64, String)>,
    changes: Changes,
}

impl Trail {
    pub fn resolve(&self, address: &str) -> String {
        let mut address = address;
        while let Some(next) = self.renamed.get(address) {
            address = next;
        }
        address.to_string()
    }

    pub fn item(&self, step: u64) -> Option<&TrailItem> {
        self.items.get(self.address(step)?)
    }

    pub fn address(&self, step: u64) -> Option<&str> {
        self.steps.iter().find(|(id, _)| *id == step).map(|(_, address)| address.as_str())
    }

    pub fn current(&self) -> Option<&TrailItem> {
        self.steps.last().and_then(|(_, address)| self.items.get(address))
    }

    pub fn shows(&self, address: &str) -> bool {
        self.steps.last().is_some_and(|(_, current)| *current == self.resolve(address))
    }

    pub fn open(&mut self, issue: JiraIssue, preferred: Option<String>, complete: bool) -> (u64, bool) {
        let address = self.resolve(&issue.url);
        let start = match self.items.get_mut(&address) {
            Some(item) if item.phase == Phase::Loaded => false,
            Some(item) => {
                if issue.url == address && (complete || item.issue.summary.is_empty()) {
                    item.issue = issue;
                    item.complete |= complete;
                }
                let start = item.phase != Phase::Loading;
                if start {
                    item.preferred = preferred;
                }
                start
            }
            None => {
                self.items.insert(address.clone(), TrailItem { issue, complete, phase: Phase::Loading, children: None, preferred, load: 0, children_load: 0 });
                true
            }
        };
        let step = self.changes.tick();
        self.steps.push((step, address));
        (step, start)
    }

    pub fn leave(&mut self, step: u64) {
        self.steps.retain(|(id, _)| *id != step);
    }

    pub fn begin(&mut self, address: &str) -> Option<Load> {
        let address = self.resolve(address);
        let id = self.changes.tick();
        let item = self.items.get_mut(&address)?;
        item.phase = Phase::Loading;
        item.load = id;
        Some(Load { id, issue: item.issue.clone(), preferred: item.preferred.clone() })
    }

    pub fn finish(&mut self, address: &str, load: u64, detail: Detail) -> Option<Phase> {
        let address = self.resolve(address);
        let item = self.items.get_mut(&address).filter(|i| i.load == load)?;
        match detail {
            Detail::Loaded(issue) => {
                item.issue = *issue;
                item.complete = true;
                item.phase = Phase::Loaded;
                self.changes.apply_since(load, &mut item.issue);
            }
            Detail::NoAccess { site_connected } => item.phase = Phase::NoAccess { site_connected },
            Detail::Failed(message) => item.phase = Phase::Failed(message),
        }
        let phase = item.phase.clone();
        self.settle(&address);
        Some(phase)
    }

    pub fn begin_children(&mut self, address: &str) -> Option<Load> {
        let address = self.resolve(address);
        let id = self.changes.tick();
        let item = self.items.get_mut(&address)?;
        item.children = None;
        item.children_load = id;
        Some(Load { id, issue: item.issue.clone(), preferred: None })
    }

    pub fn finish_children(&mut self, address: &str, load: u64, mut children: Children) -> bool {
        let address = self.resolve(address);
        let Some(item) = self.items.get_mut(&address).filter(|i| i.children_load == load) else { return false };
        for child in children.issues.iter_mut() {
            self.changes.apply_since(load, child);
        }
        item.children = Some(children);
        true
    }

    pub fn status_changed(&mut self, address: &str, change: &StatusChange) -> bool {
        let address = self.resolve(address);
        self.changes.push(change.clone());
        let load = self.changes.tick();
        let mut first = false;
        if let Some(item) = self.items.get_mut(&address).filter(|_| change.complete) {
            first = item.phase != Phase::Loaded;
            item.issue = change.issue.clone();
            item.complete = true;
            item.phase = Phase::Loaded;
            item.load = load;
        }
        for item in self.items.values_mut() {
            change.apply(&mut item.issue);
            for child in item.children.iter_mut().flat_map(|c| c.issues.iter_mut()) {
                change.apply(child);
            }
        }
        self.settle(&address);
        first
    }

    fn settle(&mut self, from: &str) {
        let Some(to) = self.items.get(from).map(|i| i.issue.url.clone()).filter(|to| to != from) else { return };
        if let Some(item) = self.items.remove(from) {
            self.items.insert(to.clone(), item);
        }
        for (_, address) in self.steps.iter_mut().filter(|(_, address)| address == from) {
            *address = to.clone();
        }
        self.renamed.remove(&to);
        self.renamed.insert(from.to_string(), to);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jira::JiraIssueLink;

    const ACME: &str = "https://acme.atlassian.net";
    const BETA: &str = "https://beta.atlassian.net";

    fn item(site: &str, key: &str, status: &str) -> JiraIssue {
        JiraIssue { key: key.into(), summary: format!("Summary of {key}"), status: status.into(), status_category: if status == "Done" { "done".into() } else { "new".into() }, url: format!("{site}/browse/{key}"), ..Default::default() }
    }

    fn bare(key: &str) -> JiraIssue {
        JiraIssue { key: key.into(), url: format!("{ACME}/browse/{key}"), ..Default::default() }
    }

    fn done() -> JiraTransition {
        JiraTransition { id: "31".into(), name: "Finish".into(), to: "Done".into(), to_category: "done".into(), ..Default::default() }
    }

    fn family(issues: Vec<JiraIssue>) -> Children {
        Children { issues, truncated: false, failed: false }
    }

    fn load(trail: &mut Trail, issue: JiraIssue) -> u64 {
        let address = issue.url.clone();
        let (step, start) = trail.open(issue.clone(), None, false);
        assert!(start);
        let begun = trail.begin(&address).expect("load");
        assert_eq!(trail.finish(&address, begun.id, Detail::Loaded(Box::new(issue))), Some(Phase::Loaded));
        step
    }

    #[test]
    fn change_of_a_renamed_item_is_matched_by_address() {
        let old = item(ACME, "OLD-1", "To Do");
        let change = StatusChange::new(&old, &done(), Some(item(ACME, "NEW-9", "Done")));
        assert!(change.concerns(&["OLD-2".into()], &[old.clone()]));
        assert!(change.concerns(&["NEW-9".into()], &[]));
        assert!(!change.concerns(&["OLD-2".into()], &[item(BETA, "OLD-1", "To Do")]));
        let mut known = old.clone();
        change.apply(&mut known);
        assert_eq!((known.key.as_str(), known.status.as_str()), ("NEW-9", "Done"));
        let mut owner = item(ACME, "A-1", "To Do");
        owner.subtasks = vec![old];
        change.apply(&mut owner);
        assert_eq!((owner.subtasks[0].key.as_str(), owner.subtasks[0].is_done()), ("NEW-9", true));
    }

    #[test]
    fn change_without_a_reread_closes_the_follow_up_row() {
        let mut listed = item(ACME, "A-1", "In Progress");
        StatusChange::new(&listed.clone(), &done(), None).apply(&mut listed);
        assert!(crate::jira::open_issues(&[listed]).is_empty());
    }

    #[test]
    fn late_reply_does_not_replace_a_newer_one() {
        let mut trail = Trail::default();
        let a = item(ACME, "A-1", "To Do");
        let (step, _) = trail.open(a.clone(), None, false);
        let old = trail.begin(&a.url).expect("first load");
        let new = trail.begin(&a.url).expect("second load");
        assert_eq!(trail.finish(&a.url, old.id, Detail::Failed("late".into())), None);
        assert_eq!(trail.item(step).map(|i| i.phase.clone()), Some(Phase::Loading));
        assert_eq!(trail.finish(&a.url, new.id, Detail::Loaded(Box::new(item(ACME, "A-1", "Done")))), Some(Phase::Loaded));
        assert_eq!(trail.finish(&a.url, old.id, Detail::Loaded(Box::new(a.clone()))), None);
        assert_eq!(trail.item(step).map(|i| i.issue.status.clone()), Some("Done".into()));
    }

    #[test]
    fn late_reply_updates_its_own_item_only() {
        let mut trail = Trail::default();
        let (first, _) = trail.open(bare("A-1"), None, false);
        let begun = trail.begin(&bare("A-1").url).expect("load");
        let second = load(&mut trail, item(ACME, "A-2", "To Do"));
        trail.finish(&bare("A-1").url, begun.id, Detail::Loaded(Box::new(item(ACME, "A-1", "Done"))));
        assert_eq!(trail.current().map(|i| i.issue.key.as_str()), Some("A-2"));
        assert_eq!(trail.item(second).map(|i| i.issue.status.as_str()), Some("To Do"));
        trail.leave(second);
        assert_eq!(trail.item(first).map(|i| i.issue.status.as_str()), Some("Done"));
        assert!(trail.shows(&bare("A-1").url));
    }

    #[test]
    fn renamed_key_keeps_one_item_for_both_addresses() {
        let mut trail = Trail::default();
        let old = bare("OLD-1");
        let (step, _) = trail.open(old.clone(), None, false);
        let begun = trail.begin(&old.url).expect("load");
        trail.finish(&old.url, begun.id, Detail::Loaded(Box::new(item(ACME, "NEW-9", "To Do"))));
        assert_eq!(trail.item(step).map(|i| i.issue.key.as_str()), Some("NEW-9"));
        assert_eq!(trail.address(step), Some("https://acme.atlassian.net/browse/NEW-9"));
        assert!(trail.shows(&old.url) && trail.shows(&item(ACME, "NEW-9", "").url));
        assert!(!trail.open(old.clone(), None, false).1);
        let children = trail.begin_children(&old.url).expect("children");
        assert_eq!(children.issue.key, "NEW-9");
        assert!(trail.finish_children(&old.url, children.id, family(vec![item(ACME, "NEW-10", "To Do")])));
        assert_eq!(trail.item(step).and_then(|i| i.children.as_ref()).map(|c| c.issues.len()), Some(1));
    }

    #[test]
    fn renaming_back_does_not_loop() {
        let mut trail = Trail::default();
        for (from, to) in [("A-1", "B-1"), ("B-1", "A-1")] {
            trail.items.insert(bare(from).url, TrailItem { issue: bare(to), complete: true, phase: Phase::Loaded, children: None, preferred: None, load: 0, children_load: 0 });
            trail.settle(&bare(from).url);
        }
        assert_eq!(trail.resolve(&bare("B-1").url), bare("A-1").url);
        assert_eq!(trail.resolve(&bare("A-1").url), bare("A-1").url);
    }

    #[test]
    fn status_change_reaches_every_remembered_list() {
        for complete in [true, false] {
            let mut trail = Trail::default();
            let child = item(ACME, "A-2", "To Do");
            let mut owner = item(ACME, "A-1", "To Do");
            owner.subtasks = vec![child.clone(), item(ACME, "A-3", "To Do")];
            owner.links = vec![JiraIssueLink { relation: "blocks".into(), issue: child.clone() }];
            let mut below = item(ACME, "A-4", "To Do");
            below.parent = Some(Box::new(child.clone()));
            let first = load(&mut trail, owner.clone());
            let children = trail.begin_children(&owner.url).expect("children");
            trail.finish_children(&owner.url, children.id, family(vec![child.clone()]));
            let last = load(&mut trail, below);
            let own = load(&mut trail, child.clone());
            let change = StatusChange::new(&child, &done(), complete.then(|| item(ACME, "A-2", "Done")));
            assert!(!trail.status_changed(&child.url, &change));
            let owner = trail.item(first).expect("owner");
            assert!(owner.issue.subtasks[0].is_done() && owner.issue.links[0].issue.is_done());
            assert!(!owner.issue.subtasks[1].is_done() && !owner.issue.is_done());
            assert!(owner.children.as_ref().is_some_and(|c| c.issues[0].is_done()));
            assert!(trail.item(last).and_then(|i| i.issue.parent.as_ref()).is_some_and(|p| p.is_done()));
            assert!(trail.item(own).is_some_and(|i| i.issue.is_done()));
        }
    }

    #[test]
    fn same_key_on_two_sites_stays_apart() {
        let mut trail = Trail::default();
        let first = load(&mut trail, item(ACME, "K-1", "To Do"));
        let second = load(&mut trail, item(BETA, "K-1", "To Do"));
        let change = StatusChange::new(&item(BETA, "K-1", "To Do"), &done(), None);
        trail.status_changed(&item(BETA, "K-1", "").url, &change);
        assert_eq!(trail.item(first).map(|i| i.issue.status.as_str()), Some("To Do"));
        assert_eq!(trail.item(second).map(|i| i.issue.status.as_str()), Some("Done"));
    }

    #[test]
    fn older_children_reply_keeps_the_new_status() {
        for complete in [true, false] {
            let mut trail = Trail::default();
            let (owner, child) = (item(ACME, "A-1", "To Do"), item(ACME, "A-2", "To Do"));
            let first = load(&mut trail, owner.clone());
            let children = trail.begin_children(&owner.url).expect("children");
            load(&mut trail, child.clone());
            trail.status_changed(&child.url, &StatusChange::new(&child, &done(), complete.then(|| item(ACME, "A-2", "Done"))));
            assert!(trail.finish_children(&owner.url, children.id, family(vec![child])));
            assert!(trail.item(first).and_then(|i| i.children.as_ref()).is_some_and(|c| c.issues[0].is_done()));
        }
    }

    #[test]
    fn newer_children_reply_wins_over_an_older_change() {
        let mut trail = Trail::default();
        let (owner, child) = (item(ACME, "A-1", "To Do"), item(ACME, "A-2", "To Do"));
        let first = load(&mut trail, owner.clone());
        load(&mut trail, child.clone());
        trail.status_changed(&child.url, &StatusChange::new(&child, &done(), None));
        let children = trail.begin_children(&owner.url).expect("children");
        assert!(trail.finish_children(&owner.url, children.id, family(vec![child])));
        assert!(trail.item(first).and_then(|i| i.children.as_ref()).is_some_and(|c| !c.issues[0].is_done()));
    }

    #[test]
    fn older_details_reply_keeps_the_new_status() {
        let mut trail = Trail::default();
        let a = item(ACME, "A-1", "To Do");
        let (step, _) = trail.open(a.clone(), None, false);
        let begun = trail.begin(&a.url).expect("load");
        assert!(!trail.status_changed(&a.url, &StatusChange::new(&a, &done(), None)));
        assert_eq!(trail.item(step).map(|i| i.phase.clone()), Some(Phase::Loading));
        trail.finish(&a.url, begun.id, Detail::Loaded(Box::new(a.clone())));
        assert!(trail.item(step).is_some_and(|i| i.issue.is_done()));
        let begun = trail.begin(&a.url).expect("load");
        trail.finish(&a.url, begun.id, Detail::Loaded(Box::new(a.clone())));
        assert!(!trail.item(step).is_some_and(|i| i.issue.is_done()));
    }

    #[test]
    fn full_reread_replaces_a_pending_load() {
        let mut trail = Trail::default();
        let a = item(ACME, "A-1", "To Do");
        let (step, _) = trail.open(a.clone(), None, false);
        let begun = trail.begin(&a.url).expect("load");
        assert!(trail.status_changed(&a.url, &StatusChange::new(&a, &done(), Some(item(ACME, "A-1", "Done")))));
        assert_eq!(trail.finish(&a.url, begun.id, Detail::Failed("late".into())), None);
        assert_eq!(trail.item(step).map(|i| i.phase.clone()), Some(Phase::Loaded));
    }

    #[test]
    fn bare_link_takes_facts_from_a_later_row() {
        let mut trail = Trail::default();
        let (step, start) = trail.open(bare("A-1"), None, false);
        assert!(start);
        let begun = trail.begin(&bare("A-1").url).expect("load");
        trail.finish(&bare("A-1").url, begun.id, Detail::Failed("offline".into()));
        assert!(trail.open(item(ACME, "A-1", "To Do"), None, false).1);
        assert_eq!(trail.item(step).map(|i| i.issue.summary.as_str()), Some("Summary of A-1"));
        assert!(trail.open(bare("A-1"), None, false).1);
        assert_eq!(trail.item(step).map(|i| i.issue.status.as_str()), Some("To Do"));
    }

    #[test]
    fn failed_reload_keeps_what_was_fully_known() {
        let mut trail = Trail::default();
        let a = item(ACME, "A-1", "To Do");
        let (step, _) = trail.open(a.clone(), None, true);
        let begun = trail.begin(&a.url).expect("load");
        trail.finish(&a.url, begun.id, Detail::Failed("offline".into()));
        assert!(trail.item(step).is_some_and(|i| i.complete && i.issue == a));
        let (other, _) = trail.open(bare("A-2"), None, false);
        assert!(trail.item(other).is_some_and(|i| !i.complete));
    }
}
