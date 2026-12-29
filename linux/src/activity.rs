use std::collections::{HashMap, HashSet};

use chrono::{DateTime, Duration, Utc};

use crate::api::pull_lists::DepartedPull;

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum NotifyKind {
    ReviewRequest,
    ReadyToMerge,
    CiFailed,
    ReviewDecision,
    Merged,
    AgentInput,
    AgentFinished,
}

impl NotifyKind {
    pub const ALL: [NotifyKind; 7] =
        [NotifyKind::ReviewRequest, NotifyKind::ReadyToMerge, NotifyKind::CiFailed, NotifyKind::ReviewDecision, NotifyKind::Merged, NotifyKind::AgentInput, NotifyKind::AgentFinished];

    pub fn title(&self) -> &'static str {
        match self {
            NotifyKind::ReviewRequest => "New review requests",
            NotifyKind::ReadyToMerge => "My pull requests ready to merge",
            NotifyKind::CiFailed => "Checks on my pull requests failed, and green again",
            NotifyKind::ReviewDecision => "My pull requests approved or changes requested",
            NotifyKind::Merged => "My pull requests merged",
            NotifyKind::AgentInput => "Agent needs permission or an answer",
            NotifyKind::AgentFinished => "Agent finished",
        }
    }

    pub fn is_agent(&self) -> bool {
        matches!(self, NotifyKind::AgentInput | NotifyKind::AgentFinished)
    }
}

#[derive(Clone, Default, PartialEq, Eq, Debug)]
pub struct ActivityItem {
    pub id: String,
    pub repo: String,
    pub number: i64,
    pub title: String,
    pub updated_at: i64,
    pub ci_state: Option<String>,
    pub review_decision: Option<String>,
    pub node_id: Option<String>,
    pub mergeable: Option<String>,
    pub is_draft: bool,
    pub approver: Option<String>,
    pub base: Option<String>,
}

impl ActivityItem {
    pub fn is_ready(&self) -> bool {
        !self.is_draft && self.review_decision.as_deref() == Some("APPROVED") && self.ci_state.as_deref() == Some("SUCCESS") && self.mergeable.as_deref() != Some("CONFLICTING")
    }

    fn is_failing(&self) -> bool {
        matches!(self.ci_state.as_deref(), Some("FAILURE" | "ERROR"))
    }
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub enum ActivityEvent {
    ReviewRequested(ActivityItem),
    CiFailed(ActivityItem),
    CiGreen(ActivityItem),
    Approved(ActivityItem),
    ChangesRequested(ActivityItem),
    ReadyToMerge(ActivityItem),
    Merged(ActivityItem),
}

pub fn merged_key(url: &str) -> String {
    format!("merged|{url}")
}

impl ActivityEvent {
    pub fn item(&self) -> &ActivityItem {
        match self {
            ActivityEvent::ReviewRequested(i)
            | ActivityEvent::CiFailed(i)
            | ActivityEvent::CiGreen(i)
            | ActivityEvent::Approved(i)
            | ActivityEvent::ChangesRequested(i)
            | ActivityEvent::ReadyToMerge(i)
            | ActivityEvent::Merged(i) => i,
        }
    }

    pub fn kind(&self) -> NotifyKind {
        match self {
            ActivityEvent::ReviewRequested(_) => NotifyKind::ReviewRequest,
            ActivityEvent::CiFailed(_) | ActivityEvent::CiGreen(_) => NotifyKind::CiFailed,
            ActivityEvent::Approved(_) | ActivityEvent::ChangesRequested(_) => NotifyKind::ReviewDecision,
            ActivityEvent::ReadyToMerge(_) => NotifyKind::ReadyToMerge,
            ActivityEvent::Merged(_) => NotifyKind::Merged,
        }
    }

    pub fn is_quiet(&self) -> bool {
        matches!(self, ActivityEvent::CiGreen(_))
    }

    pub fn has_buttons(&self) -> bool {
        matches!(self, ActivityEvent::ReadyToMerge(_) | ActivityEvent::Merged(_) | ActivityEvent::CiGreen(_))
    }

    pub fn key(&self) -> String {
        let item = self.item();
        let tag = match self {
            ActivityEvent::ReviewRequested(_) => "rr",
            ActivityEvent::CiFailed(_) => "ci",
            ActivityEvent::CiGreen(_) => "green",
            ActivityEvent::Approved(_) => "approved",
            ActivityEvent::ChangesRequested(_) => "changes",
            ActivityEvent::ReadyToMerge(_) => "ready",
            ActivityEvent::Merged(_) => return merged_key(&item.id),
        };
        format!("{tag}|{}|{}", item.id, item.updated_at)
    }

    pub fn headline(&self) -> &'static str {
        match self {
            ActivityEvent::ReviewRequested(_) => "Review requested",
            ActivityEvent::CiFailed(_) => "Checks failed",
            ActivityEvent::CiGreen(_) => "Checks green again",
            ActivityEvent::Approved(_) => "Approved",
            ActivityEvent::ChangesRequested(_) => "Changes requested",
            ActivityEvent::ReadyToMerge(_) => "Ready to merge",
            ActivityEvent::Merged(_) => "Merged",
        }
    }

    pub fn title(&self, prefix: &str) -> String {
        let item = self.item();
        let repo = item.repo.rsplit('/').next().unwrap_or_default();
        format!("{} · {repo}{prefix}{}", self.headline(), item.number)
    }

    pub fn body(&self) -> String {
        let some = |v: &Option<String>| v.clone().filter(|v| !v.is_empty());
        let item = self.item();
        match self {
            ActivityEvent::ReadyToMerge(_) => match some(&item.approver) {
                Some(login) => format!("Approved by @{login} · checks green"),
                None => "Approved · checks green".into(),
            },
            ActivityEvent::Merged(_) => match some(&item.base) {
                Some(base) => format!("{} into {base}", item.title),
                None => item.title.clone(),
            },
            _ => item.title.clone(),
        }
    }
}

#[derive(Default)]
pub struct ActivityTracker {
    reviews_primed: bool,
    mine_primed: bool,
    mine_complete: bool,
    review_ids: HashSet<String>,
    review_total: i64,
    known: HashMap<String, ActivityItem>,
    held: HashSet<String>,
    pub departed: Vec<ActivityItem>,
}

impl ActivityTracker {
    pub fn update(&mut self, reviews: Option<&[ActivityItem]>, review_total: i64, mine: Option<&[ActivityItem]>, mine_total: i64) -> Vec<ActivityEvent> {
        let mut events = vec![];
        self.departed.clear();
        if let Some(reviews) = reviews {
            if self.reviews_primed {
                let fresh: Vec<&ActivityItem> = reviews.iter().filter(|i| !self.review_ids.contains(&i.id)).collect();
                let take = if review_total > reviews.len() as i64 { (review_total - self.review_total).max(0) as usize } else { fresh.len() };
                events.extend(fresh.into_iter().take(take).cloned().map(ActivityEvent::ReviewRequested));
            }
            self.review_ids = reviews.iter().map(|i| i.id.clone()).collect();
            self.review_total = review_total;
            self.reviews_primed = true;
        }
        if let Some(mine) = mine {
            self.update_mine(mine, mine_total <= mine.len() as i64, &mut events);
        }
        events
    }

    fn update_mine(&mut self, mine: &[ActivityItem], complete: bool, events: &mut Vec<ActivityEvent>) {
        let mut next: HashMap<String, ActivityItem> = HashMap::new();
        let mut waiting = HashSet::new();
        for item in mine {
            let mut current = item;
            if let Some(before) = self.known.get(&item.id).filter(|_| self.mine_primed) {
                let unsure = item.is_ready() && !before.is_ready() && item.mergeable.as_deref() == Some("UNKNOWN");
                if unsure && !self.held.contains(&item.id) {
                    waiting.insert(item.id.clone());
                    current = before;
                } else {
                    changes(before, item, events);
                }
            }
            next.entry(item.id.clone()).or_insert_with(|| current.clone());
        }
        if self.mine_primed && self.mine_complete && complete {
            self.departed = self.known.values().filter(|i| !next.contains_key(&i.id)).cloned().collect();
            self.departed.sort_by(|a, b| a.id.cmp(&b.id));
        }
        self.known = next;
        self.held = waiting;
        self.mine_complete = complete;
        self.mine_primed = true;
    }
}

fn changes(before: &ActivityItem, item: &ActivityItem, events: &mut Vec<ActivityEvent>) {
    if item.is_ready() && !before.is_ready() {
        events.push(ActivityEvent::ReadyToMerge(item.clone()));
        return;
    }
    if item.is_failing() && !before.is_failing() {
        events.push(ActivityEvent::CiFailed(item.clone()));
    } else if item.ci_state.as_deref() == Some("SUCCESS") && before.is_failing() {
        events.push(ActivityEvent::CiGreen(item.clone()));
    }
    if item.review_decision == before.review_decision {
        return;
    }
    match item.review_decision.as_deref() {
        Some("APPROVED") => events.push(ActivityEvent::Approved(item.clone())),
        Some("CHANGES_REQUESTED") => events.push(ActivityEvent::ChangesRequested(item.clone())),
        _ => {}
    }
}

#[derive(Default)]
pub struct MergedWatch {
    waiting: Vec<Departure>,
}

#[derive(Clone)]
pub struct Departure {
    item: ActivityItem,
    node_id: String,
    failures: usize,
}

impl MergedWatch {
    pub const BATCH: usize = 50;
    pub const RETRIES: usize = 3;
    pub const WINDOW_HOURS: i64 = 6;

    pub fn add(&mut self, departed: &[ActivityItem]) {
        for item in departed {
            let Some(node_id) = item.node_id.clone().filter(|id| !id.is_empty()) else { continue };
            if self.waiting.iter().all(|w| w.node_id != node_id) {
                self.waiting.push(Departure { item: item.clone(), node_id, failures: 0 });
            }
        }
    }

    pub fn take(&mut self) -> Option<Vec<Departure>> {
        let count = self.waiting.len().min(Self::BATCH);
        (count > 0).then(|| self.waiting.drain(..count).collect())
    }

    pub fn failed(&mut self, batch: Vec<Departure>) {
        self.waiting.extend(batch.into_iter().filter(|d| d.failures < Self::RETRIES).map(|d| Departure { failures: d.failures + 1, ..d }));
    }

    pub fn ids(batch: &[Departure]) -> Vec<String> {
        batch.iter().map(|d| d.node_id.clone()).collect()
    }

    pub fn answer(batch: &[Departure], answer: &[DepartedPull], now: DateTime<Utc>) -> Vec<ActivityEvent> {
        batch
            .iter()
            .filter_map(|d| {
                let pr = answer.iter().find(|a| a.id == d.node_id && a.merged)?;
                if now - pr.merged_at? > Duration::hours(Self::WINDOW_HOURS) {
                    return None;
                }
                let mut item = d.item.clone();
                if !pr.title.is_empty() {
                    item.title = pr.title.clone();
                }
                if !pr.base_ref_name.is_empty() {
                    item.base = Some(pr.base_ref_name.clone());
                }
                Some(ActivityEvent::Merged(item))
            })
            .collect()
    }
}

pub struct RecentEvents {
    keys: Vec<String>,
    limit: usize,
}

impl RecentEvents {
    pub const DEFAULT_LIMIT: usize = 300;

    pub fn new(keys: Vec<String>, limit: usize) -> Self {
        let skip = keys.len().saturating_sub(limit);
        RecentEvents { keys: keys.into_iter().skip(skip).collect(), limit }
    }

    pub fn keys(&self) -> &[String] {
        &self.keys
    }

    pub fn contains(&self, key: &str) -> bool {
        self.keys.iter().any(|k| k == key)
    }

    pub fn insert(&mut self, key: &str) -> bool {
        if self.contains(key) {
            return false;
        }
        self.keys.push(key.to_string());
        if self.keys.len() > self.limit {
            let extra = self.keys.len() - self.limit;
            self.keys.drain(..extra);
        }
        true
    }
}

pub fn target_value(account: &str, url: &str) -> String {
    format!("{account}\n{url}")
}

#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Target {
    pub account: String,
    pub url: String,
    pub merge: bool,
}

pub fn parse_target(value: &str) -> Option<(String, String)> {
    let (account, url) = value.split_once('\n')?;
    if url.is_empty() {
        return None;
    }
    Some((account.to_string(), url.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(n: i64, ci: Option<&str>, decision: Option<&str>, updated: i64) -> ActivityItem {
        ActivityItem {
            id: format!("https://github.com/o/r/pull/{n}"),
            repo: "o/r".into(),
            number: n,
            title: format!("PR {n}"),
            updated_at: updated,
            ci_state: ci.map(String::from),
            review_decision: decision.map(String::from),
            ..Default::default()
        }
    }

    fn plain(n: i64) -> ActivityItem {
        item(n, None, None, 1000)
    }

    fn ci(n: i64, state: &str) -> ActivityItem {
        item(n, Some(state), None, 1000)
    }

    fn decided(n: i64, decision: &str) -> ActivityItem {
        item(n, None, Some(decision), 1000)
    }

    #[test]
    fn first_load_is_silent() {
        let mut t = ActivityTracker::default();
        assert_eq!(t.update(Some(&[plain(1), plain(2)]), 2, Some(&[item(3, Some("FAILURE"), Some("APPROVED"), 1000)]), 0), vec![]);
    }

    #[test]
    fn new_review_request() {
        let mut t = ActivityTracker::default();
        t.update(Some(&[plain(1)]), 1, None, 0);
        assert_eq!(t.update(Some(&[plain(2), plain(1)]), 2, None, 0), vec![ActivityEvent::ReviewRequested(plain(2))]);
        assert_eq!(t.update(Some(&[plain(2), plain(1)]), 2, None, 0), vec![]);
    }

    #[test]
    fn failed_fetch_does_not_prime() {
        let mut t = ActivityTracker::default();
        t.update(None, 0, None, 0);
        assert_eq!(t.update(Some(&[plain(1)]), 1, None, 0), vec![]);
        t.update(None, 0, None, 0);
        assert_eq!(t.update(Some(&[plain(1), plain(2)]), 2, None, 0), vec![ActivityEvent::ReviewRequested(plain(2))]);
    }

    #[test]
    fn truncated_list_only_counts_growth() {
        let mut t = ActivityTracker::default();
        t.update(Some(&[plain(1), plain(2)]), 15, None, 0);
        assert_eq!(t.update(Some(&[plain(3), plain(1)]), 15, None, 0), vec![]);
        assert_eq!(t.update(Some(&[plain(4), plain(5), plain(3)]), 16, None, 0), vec![ActivityEvent::ReviewRequested(plain(4))]);
    }

    #[test]
    fn ci_failure_transition() {
        let mut t = ActivityTracker::default();
        t.update(None, 0, Some(&[ci(1, "PENDING"), ci(2, "FAILURE")]), 0);
        let events = t.update(None, 0, Some(&[ci(1, "FAILURE"), ci(2, "ERROR")]), 0);
        assert_eq!(events, vec![ActivityEvent::CiFailed(ci(1, "FAILURE"))]);
        assert_eq!(t.update(None, 0, Some(&[ci(1, "FAILURE")]), 0), vec![]);
    }

    #[test]
    fn ci_failure_ignores_newly_seen_pr() {
        let mut t = ActivityTracker::default();
        t.update(None, 0, Some(&[]), 0);
        assert_eq!(t.update(None, 0, Some(&[ci(1, "FAILURE")]), 0), vec![]);
    }

    #[test]
    fn review_decision_transitions() {
        let mut t = ActivityTracker::default();
        t.update(None, 0, Some(&[decided(1, "REVIEW_REQUIRED"), plain(2)]), 0);
        let events = t.update(None, 0, Some(&[decided(1, "APPROVED"), decided(2, "CHANGES_REQUESTED")]), 0);
        assert_eq!(events, vec![ActivityEvent::Approved(decided(1, "APPROVED")), ActivityEvent::ChangesRequested(decided(2, "CHANGES_REQUESTED"))]);
        assert_eq!(t.update(None, 0, Some(&[decided(1, "APPROVED")]), 0), vec![]);
    }

    #[test]
    fn event_keys_and_kinds() {
        let a = ActivityEvent::CiFailed(item(1, None, None, 10));
        assert_eq!(a.kind(), NotifyKind::CiFailed);
        assert_ne!(a.key(), ActivityEvent::CiFailed(item(1, None, None, 20)).key());
        assert_ne!(a.key(), ActivityEvent::ReviewRequested(item(1, None, None, 10)).key());
        assert_eq!(ActivityEvent::Approved(plain(1)).kind(), NotifyKind::ReviewDecision);
        assert!(NotifyKind::AgentInput.is_agent());
        assert!(!NotifyKind::CiFailed.is_agent());
    }

    #[test]
    fn recent_events_dedupes_and_caps() {
        let mut r = RecentEvents::new(vec![], 2);
        assert!(r.insert("a"));
        assert!(!r.insert("a"));
        assert!(r.insert("b"));
        assert!(r.insert("c"));
        assert_eq!(r.keys(), ["b".to_string(), "c".to_string()]);
        assert!(r.insert("a"));
        let r = RecentEvents::new(vec!["x".into(), "y".into(), "z".into()], 2);
        assert_eq!(r.keys(), ["y".to_string(), "z".to_string()]);
    }

    #[test]
    fn target_round_trip() {
        let v = target_value("acct", "https://github.com/o/r/pull/1");
        assert_eq!(parse_target(&v), Some(("acct".to_string(), "https://github.com/o/r/pull/1".to_string())));
        assert_eq!(parse_target(&target_value("", "https://x")), Some((String::new(), "https://x".to_string())));
        assert_eq!(parse_target("nothing"), None);
        assert_eq!(parse_target("acct\n"), None);
    }

    fn mine(n: i64, ci: &str, decision: &str, mergeable: &str, draft: bool, updated: i64) -> ActivityItem {
        let some = |s: &str| Some(s.to_string()).filter(|s| !s.is_empty());
        ActivityItem {
            node_id: Some(format!("node{n}")),
            mergeable: some(mergeable),
            is_draft: draft,
            base: Some("main".into()),
            ..item(n, some(ci).as_deref(), some(decision).as_deref(), updated)
        }
    }

    fn ready(n: i64) -> ActivityItem {
        mine(n, "SUCCESS", "APPROVED", "MERGEABLE", false, 1000)
    }

    fn unsure(n: i64) -> ActivityItem {
        mine(n, "SUCCESS", "APPROVED", "UNKNOWN", false, 1000)
    }

    fn tick(t: &mut ActivityTracker, list: &[ActivityItem]) -> Vec<&'static str> {
        t.update(None, 0, Some(list), list.len() as i64).iter().map(|e| e.headline()).collect()
    }

    #[test]
    fn ready_on_first_load_is_silent() {
        let mut t = ActivityTracker::default();
        assert!(tick(&mut t, &[ready(1)]).is_empty());
        assert!(tick(&mut t, &[ready(1)]).is_empty());
    }

    #[test]
    fn each_missing_condition_blocks_ready() {
        for (ci, decision, mergeable, draft) in [
            ("PENDING", "APPROVED", "MERGEABLE", false),
            ("", "APPROVED", "MERGEABLE", false),
            ("SUCCESS", "REVIEW_REQUIRED", "MERGEABLE", false),
            ("SUCCESS", "", "MERGEABLE", false),
            ("SUCCESS", "APPROVED", "CONFLICTING", false),
            ("SUCCESS", "APPROVED", "MERGEABLE", true),
        ] {
            let missing = mine(1, ci, decision, mergeable, draft, 1000);
            assert!(!missing.is_ready());
            let mut t = ActivityTracker::default();
            tick(&mut t, &[mine(1, "PENDING", "REVIEW_REQUIRED", "CONFLICTING", true, 1000)]);
            assert!(!tick(&mut t, &[missing]).contains(&"Ready to merge"));
            assert_eq!(tick(&mut t, &[ready(1)]), ["Ready to merge"]);
        }
    }

    #[test]
    fn ready_beats_approved_and_green() {
        let mut t = ActivityTracker::default();
        tick(&mut t, &[mine(1, "FAILURE", "REVIEW_REQUIRED", "MERGEABLE", false, 1000)]);
        assert_eq!(tick(&mut t, &[ready(1)]), ["Ready to merge"]);
        assert!(tick(&mut t, &[ready(1)]).is_empty());
    }

    #[test]
    fn unknown_mergeable_is_held_for_one_poll() {
        let mut t = ActivityTracker::default();
        tick(&mut t, &[mine(1, "PENDING", "APPROVED", "MERGEABLE", false, 1000)]);
        assert!(tick(&mut t, &[unsure(1)]).is_empty());
        assert_eq!(tick(&mut t, &[unsure(1)]), ["Ready to merge"]);
        assert!(tick(&mut t, &[ready(1)]).is_empty());
    }

    #[test]
    fn held_ready_that_conflicts_reports_what_changed() {
        let mut t = ActivityTracker::default();
        tick(&mut t, &[mine(1, "FAILURE", "REVIEW_REQUIRED", "MERGEABLE", false, 1000)]);
        assert!(tick(&mut t, &[unsure(1)]).is_empty());
        assert_eq!(tick(&mut t, &[mine(1, "SUCCESS", "APPROVED", "CONFLICTING", false, 1000)]), ["Checks green again", "Approved"]);
    }

    #[test]
    fn green_only_after_failure() {
        let mut t = ActivityTracker::default();
        t.update(None, 0, Some(&[ci(1, "PENDING"), ci(2, "FAILURE")]), 2);
        let events = t.update(None, 0, Some(&[ci(1, "SUCCESS"), ci(2, "SUCCESS")]), 2);
        assert_eq!(events, [ActivityEvent::CiGreen(ci(2, "SUCCESS"))]);
        assert!(events[0].is_quiet() && events[0].kind() == NotifyKind::CiFailed);
    }

    #[test]
    fn ready_again_after_a_new_push() {
        let mut t = ActivityTracker::default();
        let mut push = |ci: &str, at: i64| t.update(None, 0, Some(&[mine(1, ci, "APPROVED", "MERGEABLE", false, at)]), 1);
        push("PENDING", 1);
        let first = push("SUCCESS", 2);
        push("PENDING", 3);
        let second = push("SUCCESS", 4);
        assert_eq!(first[0].key(), "ready|https://github.com/o/r/pull/1|2");
        assert_eq!(second[0].key(), "ready|https://github.com/o/r/pull/1|4");
    }

    #[test]
    fn departed_needs_two_good_and_complete_fetches() {
        let gone = |t: &ActivityTracker| t.departed.iter().map(|i| i.number).collect::<Vec<_>>();
        let mut t = ActivityTracker::default();
        tick(&mut t, &[ready(1), ready(2)]);
        assert!(gone(&t).is_empty());
        t.update(None, 0, None, 0);
        assert!(gone(&t).is_empty());
        tick(&mut t, &[ready(2)]);
        assert_eq!(gone(&t), [1]);
        tick(&mut t, &[ready(2)]);
        assert!(gone(&t).is_empty());
        t.update(None, 0, Some(&[ready(3)]), 3);
        assert!(gone(&t).is_empty());
        t.update(None, 0, Some(&[ready(2)]), 1);
        assert!(gone(&t).is_empty());
        t.update(None, 0, Some(&[]), 0);
        assert_eq!(gone(&t), [2]);
    }

    fn merged(n: i64, minutes_ago: i64, merged: bool, now: DateTime<Utc>) -> DepartedPull {
        DepartedPull { id: format!("node{n}"), merged, merged_at: merged.then(|| now - Duration::minutes(minutes_ago)), url: String::new(), title: format!("Title {n}"), base_ref_name: "release".into() }
    }

    #[test]
    fn merged_answer_leaves_out_old_and_closed() {
        let now = Utc::now();
        let mut watch = MergedWatch::default();
        watch.add(&[ready(1), ready(2), ready(3), ready(4)]);
        let batch = watch.take().unwrap();
        assert_eq!(MergedWatch::ids(&batch), ["node1", "node2", "node3", "node4"]);
        let events = MergedWatch::answer(&batch, &[merged(1, 60, true, now), merged(2, 390, true, now), merged(3, 0, false, now)], now);
        assert_eq!(events.len(), 1);
        assert_eq!((events[0].key().as_str(), events[0].body().as_str()), ("merged|https://github.com/o/r/pull/1", "Title 1 into release"));
        assert!(watch.take().is_none());
    }

    #[test]
    fn merged_lookup_retries_three_times_and_asks_for_fifty_at_most() {
        let mut watch = MergedWatch::default();
        watch.add(&[ready(1)]);
        for _ in 0..=MergedWatch::RETRIES {
            let batch = watch.take().unwrap();
            watch.failed(batch);
        }
        assert!(watch.take().is_none());
        watch.add(&(1..=60).map(ready).collect::<Vec<_>>());
        watch.add(&[ready(60), plain(61)]);
        assert_eq!(watch.take().unwrap().len(), 50);
        assert_eq!(watch.take().unwrap().len(), 10);
    }

    #[test]
    fn titles_and_bodies() {
        let e = ActivityEvent::ReadyToMerge(ready(4));
        assert_eq!((e.title("#").as_str(), e.body().as_str()), ("Ready to merge · r#4", "Approved · checks green"));
        let e = ActivityEvent::ReadyToMerge(ActivityItem { approver: Some("sam".into()), ..ready(4) });
        assert_eq!(e.body(), "Approved by @sam · checks green");
        assert_eq!(ActivityEvent::Merged(plain(4)).body(), "PR 4");
        assert_eq!(ActivityEvent::CiFailed(plain(4)).title("!"), "Checks failed · r!4");
    }

    #[test]
    fn badge_query_asks_for_what_ready_needs() {
        for field in ["nodeId: id", "mergeable", "reviewDecision", "isDraft", "statusCheckRollup", "baseRefName", "lastApproval"] {
            assert!(crate::api::queries::BADGE_ITEM_FRAGMENT.contains(field), "{field}");
        }
    }
}
