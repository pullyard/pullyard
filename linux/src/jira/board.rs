use std::collections::{HashMap, HashSet};

use super::{Board, Column, Edit, JiraIssue, JiraTransition, Operation, Person, Place, Rank, StatusChange};

pub const UNASSIGNED: &str = "";
const TAG_LENGTH: usize = 24;

#[derive(Clone, Debug, PartialEq)]
pub struct Group {
    pub column: Column,
    pub issues: Vec<usize>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Grouping {
    pub groups: Vec<Group>,
    pub unmapped: usize,
    pub droppable: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Plan {
    Nothing,
    Move { transition: bool, rank: Option<Rank>, order: Vec<String> },
}

#[derive(Clone, Debug, PartialEq)]
pub enum Choice {
    Refused,
    Go(JiraTransition),
    Ask(Vec<JiraTransition>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct Progress {
    pub done: usize,
    pub total: usize,
}

pub fn pick_board(boards: &[Board], shown: Option<i64>, stored: Option<i64>, projects: &[String]) -> Option<Board> {
    let by_id = |id: Option<i64>| boards.iter().find(|b| Some(b.id) == id);
    let mine = |b: &&Board| b.kind == "scrum" && b.project_key.as_ref().is_some_and(|k| projects.contains(k));
    by_id(shown).or_else(|| by_id(stored)).or_else(|| boards.iter().find(mine)).or_else(|| boards.iter().find(|b| b.kind == "scrum")).or(boards.first()).cloned()
}

pub fn group(issues: &[JiraIssue], columns: &[Column]) -> Grouping {
    if columns.is_empty() {
        let mut groups: Vec<Group> = vec![];
        for (i, issue) in issues.iter().enumerate() {
            match groups.iter_mut().find(|g| g.column.name == issue.status) {
                Some(group) => group.issues.push(i),
                None => groups.push(Group { column: Column { name: issue.status.clone(), status_ids: vec![] }, issues: vec![i] }),
            }
        }
        return Grouping { groups, unmapped: 0, droppable: false };
    }
    let mut groups: Vec<Group> = columns.iter().map(|c| Group { column: c.clone(), issues: vec![] }).collect();
    let mut unmapped = 0;
    for (i, issue) in issues.iter().enumerate() {
        match groups.iter_mut().find(|g| g.column.holds(issue.status_id.as_deref())) {
            Some(group) => group.issues.push(i),
            None => unmapped += 1,
        }
    }
    Grouping { groups, unmapped, droppable: true }
}

pub fn column_category<'a>(categories: impl Iterator<Item = &'a str>, index: usize, count: usize) -> &'static str {
    let (mut todo, mut doing, mut done) = (0, 0, 0);
    for category in categories {
        match category {
            "indeterminate" => doing += 1,
            "done" => done += 1,
            _ => todo += 1,
        }
    }
    match (todo, doing, done) {
        (0, 0, 0) if index == 0 => "new",
        (0, 0, 0) if index + 1 == count => "done",
        (0, 0, 0) => "indeterminate",
        _ if doing >= todo && doing >= done => "indeterminate",
        _ if todo >= done => "new",
        _ => "done",
    }
}

pub fn plan_move(issues: &[JiraIssue], columns: &[Column], key: &str, target: usize, before: Option<&str>) -> Plan {
    let (Some(from), Some(column)) = (issues.iter().position(|i| i.key == key), columns.get(target)) else { return Plan::Nothing };
    if before == Some(key) || column.status_ids.is_empty() {
        return Plan::Nothing;
    }
    let inside = |i: &&JiraIssue| column.holds(i.status_id.as_deref());
    let transition = !inside(&&issues[from]);
    let others: Vec<&str> = issues.iter().filter(|i| i.key != key).filter(inside).map(|i| i.key.as_str()).collect();
    let before = before.filter(|b| others.contains(b));
    if !transition {
        let successor = issues[from + 1..].iter().find(inside).map(|i| i.key.as_str());
        if successor == before {
            return Plan::Nothing;
        }
    }
    let rank = match before {
        Some(b) => Some(Rank::Before(b.to_string())),
        None => others.last().map(|k| Rank::After(k.to_string())),
    };
    let mut order: Vec<String> = issues.iter().filter(|i| i.key != key).map(|i| i.key.clone()).collect();
    let at = match &rank {
        Some(Rank::Before(k)) => order.iter().position(|o| o == k),
        Some(Rank::After(k)) => order.iter().position(|o| o == k).map(|i| i + 1),
        None => None,
    };
    order.insert(at.unwrap_or(order.len()), key.to_string());
    Plan::Move { transition, rank, order }
}

pub fn column_keys(issues: &[JiraIssue], column: &Column) -> Vec<String> {
    issues.iter().filter(|i| column.holds(i.status_id.as_deref())).map(|i| i.key.clone()).collect()
}

pub fn neighbour_step(visible: &[String], whole: &[String], key: &str, down: bool) -> Option<Option<String>> {
    let at = visible.iter().position(|k| k == key)?;
    if !down {
        return at.checked_sub(1).map(|i| visible.get(i).cloned());
    }
    let next = visible.get(at + 1)?;
    let behind = || whole.iter().skip_while(|k| *k != next).skip(1).find(|k| *k != key);
    Some(visible.get(at + 2).or_else(behind).cloned())
}

pub fn choose_transition(transitions: &[JiraTransition], column: &Column) -> Choice {
    let mut options: Vec<JiraTransition> = vec![];
    for t in transitions.iter().filter(|t| column.holds(t.to_id.as_deref())) {
        if !options.iter().any(|o| o.to_id == t.to_id) {
            options.push(t.clone());
        }
    }
    match options.len() {
        0 => Choice::Refused,
        1 => Choice::Go(options.remove(0)),
        _ => Choice::Ask(options),
    }
}

pub fn refused_text(key: &str, status: &str, column: &str) -> String {
    format!("{key} can’t move from {status} to {column}. The Jira workflow doesn’t allow that step.")
}

fn touches(change: &StatusChange, issue: &JiraIssue) -> bool {
    change.is_about(&issue.url) || issue.parent.iter().any(|p| change.is_about(&p.url)) || issue.subtasks.iter().any(|i| change.is_about(&i.url)) || issue.links.iter().any(|l| change.is_about(&l.issue.url))
}

pub fn concerns(change: &StatusChange, issues: &[JiraIssue]) -> bool {
    issues.iter().any(|i| touches(change, i))
}

pub(super) fn apply_changes(issues: &mut [JiraIssue], operations: &[Operation]) {
    for operation in operations {
        if let Edit::Change(change) = &operation.edit {
            for issue in issues.iter_mut().filter(|i| touches(change, i)) {
                change.apply(issue);
            }
        }
    }
}

pub fn apply(base: &[JiraIssue], operations: &[Operation], columns: &[Column]) -> Vec<JiraIssue> {
    let mut issues = base.to_vec();
    apply_changes(&mut issues, operations);
    for operation in operations {
        if let Edit::Place(place) = &operation.edit {
            put(&mut issues, &operation.address, place, columns);
        }
    }
    issues
}

fn put(issues: &mut Vec<JiraIssue>, address: &str, place: &Place, columns: &[Column]) {
    let Some(from) = issues.iter().position(|i| i.url == address) else { return };
    let moved = issues.remove(from);
    let find = |key: &str| issues.iter().position(|i| i.key == key);
    let at = match place {
        Place::Before(key) => find(key),
        Place::After(key) => find(key).map(|i| i + 1),
    };
    let at = at.unwrap_or_else(|| {
        let column = columns.iter().find(|c| c.holds(moved.status_id.as_deref()));
        issues.iter().rposition(|i| column.is_some_and(|c| c.holds(i.status_id.as_deref()))).map_or(issues.len(), |i| i + 1)
    });
    issues.insert(at, moved);
}

pub fn assignee_key(issue: &JiraIssue) -> &str {
    issue.assignee_id.as_deref().or(issue.assignee.as_deref()).unwrap_or(UNASSIGNED)
}

pub fn passes(issue: &JiraIssue, people: &[String], query: &str) -> bool {
    let query = query.trim().to_lowercase();
    let person = people.is_empty() || people.iter().any(|p| p == assignee_key(issue));
    person && (query.is_empty() || [&issue.key, &issue.summary].into_iter().chain(&issue.labels).any(|t| t.to_lowercase().contains(&query)))
}

pub fn filter(issues: &[JiraIssue], people: &[String], query: &str) -> Vec<JiraIssue> {
    issues.iter().filter(|i| passes(i, people, query)).cloned().collect()
}

pub fn chosen_people(saved: Option<&[String]>, me: Option<&Person>) -> Vec<String> {
    match saved {
        Some(list) => list.to_vec(),
        None => me.map(|m| vec![m.id().to_string()]).unwrap_or_default(),
    }
}

pub fn board_people<'a>(issues: impl Iterator<Item = &'a JiraIssue>, me: Option<&Person>) -> (Vec<Person>, bool) {
    let mut seen: HashSet<String> = me.iter().map(|m| m.id().to_string()).collect();
    let mut others: Vec<Person> = vec![];
    let mut unassigned = false;
    for issue in issues {
        let key = assignee_key(issue);
        if key == UNASSIGNED {
            unassigned = true;
        } else if seen.insert(key.to_string()) {
            others.push(Person { name: issue.assignee_id.clone(), display_name: issue.assignee.clone().unwrap_or_else(|| key.to_string()), avatar: issue.assignee_avatar.clone(), ..Default::default() });
        }
    }
    others.sort_by_key(|p| p.display_name.to_lowercase());
    (me.cloned().into_iter().chain(others).collect(), unassigned)
}

pub fn child_progress<'a>(issues: impl Iterator<Item = &'a JiraIssue>) -> HashMap<String, Progress> {
    let mut children: HashMap<&str, HashMap<&str, bool>> = HashMap::new();
    for issue in issues {
        for subtask in &issue.subtasks {
            children.entry(&issue.key).or_default().entry(&subtask.key).or_insert(subtask.is_done());
        }
        if let Some(parent) = &issue.parent_key {
            children.entry(parent).or_default().insert(&issue.key, issue.is_done());
        }
    }
    children.into_iter().map(|(key, kids)| (key.to_string(), Progress { done: kids.values().filter(|d| **d).count(), total: kids.len() })).collect()
}

pub fn split_title(summary: &str) -> (Vec<String>, String) {
    let separator = |c: char| "_-:|–—/ ".contains(c);
    let mut rest = summary;
    let mut tags = vec![];
    loop {
        rest = rest.trim_start_matches(separator);
        let Some((tag, after)) = rest.strip_prefix('[').and_then(|r| r.split_once(']')) else { break };
        let tag = tag.trim();
        if tag.is_empty() || tag.chars().count() > TAG_LENGTH {
            break;
        }
        tags.push(tag.to_string());
        rest = after;
    }
    let title = unwrap_brackets(rest.trim());
    if title.is_empty() {
        (vec![], unwrap_brackets(summary.trim()).to_string())
    } else {
        (tags, title.to_string())
    }
}

fn unwrap_brackets(text: &str) -> &str {
    let Some(inner) = text.strip_prefix('[').and_then(|t| t.strip_suffix(']')) else { return text };
    let mut depth = 1;
    for c in inner.chars() {
        match c {
            '[' => depth += 1,
            ']' => depth -= 1,
            _ => {}
        }
        if depth == 0 {
            return text;
        }
    }
    if depth != 1 || inner.trim().is_empty() {
        text
    } else {
        inner.trim()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jira::{parse_issue, Changes};
    use serde_json::json;

    const ACME: &str = "https://acme.atlassian.net";

    fn card(key: &str, status: &str) -> JiraIssue {
        let category = match status {
            "1" => "new",
            "5" => "done",
            _ => "indeterminate",
        };
        JiraIssue { key: key.into(), status: status.into(), status_id: Some(status.into()), status_category: category.into(), url: format!("{ACME}/browse/{key}"), ..Default::default() }
    }

    fn columns() -> Vec<Column> {
        [("To Do", vec!["1"]), ("In Progress", vec!["3", "4"]), ("Done", vec!["5"])].into_iter().map(|(name, ids)| Column { name: name.into(), status_ids: ids.into_iter().map(str::to_string).collect() }).collect()
    }

    fn keys(list: &[JiraIssue]) -> Vec<&str> {
        list.iter().map(|i| i.key.as_str()).collect()
    }

    fn strings(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    fn transition(id: &str, to: &str) -> JiraTransition {
        JiraTransition { id: id.into(), name: format!("Step {id}"), to: to.into(), to_category: String::new(), to_id: Some(to.into()), ..Default::default() }
    }

    #[test]
    fn board_is_picked_in_order() {
        let board = |id: i64, kind: &str, project: &str| Board { id, name: format!("B{id}"), kind: kind.into(), project_key: Some(project.into()) };
        let all = [board(1, "kanban", "OPS"), board(2, "scrum", "OPS"), board(3, "scrum", "WEB"), board(4, "simple", "WEB")];
        let pick = |boards: &[Board], shown, stored, projects: &[&str]| pick_board(boards, shown, stored, &strings(projects)).map(|b| b.id);
        assert_eq!(pick(&all, Some(4), Some(1), &["WEB"]), Some(4));
        assert_eq!(pick(&all, Some(9), Some(1), &["WEB"]), Some(1));
        assert_eq!(pick(&all, None, Some(9), &["WEB"]), Some(3));
        assert_eq!(pick(&all, None, None, &["OTHER"]), Some(2));
        assert_eq!(pick(&all[..1], None, None, &[]), Some(1));
        assert_eq!(pick(&[], Some(1), Some(1), &["WEB"]), None);
    }

    #[test]
    fn status_ids_group_as_numbers_and_strings() {
        let issue = |key: &str, id: serde_json::Value| parse_issue(&json!({ "key": key, "fields": { "status": { "id": id, "name": "x" } } }), ACME);
        let found = group(&[issue("K-1", json!(1)), issue("K-2", json!("4")), issue("K-3", json!("99"))], &columns());
        assert_eq!(found.groups.iter().map(|g| g.issues.clone()).collect::<Vec<_>>(), vec![vec![0], vec![1], vec![]]);
        assert!(found.unmapped == 1 && found.droppable);
    }

    #[test]
    fn without_columns_cards_are_grouped_by_status() {
        let issues = [card("K-1", "3"), card("K-2", "1"), card("K-3", "3")];
        let found = group(&issues, &[]);
        assert_eq!(found.groups.iter().map(|g| (g.column.name.as_str(), g.issues.clone())).collect::<Vec<_>>(), vec![("3", vec![0, 2]), ("1", vec![1])]);
        assert!(!found.droppable && found.unmapped == 0);
        assert_eq!(plan_move(&issues, &[found.groups[1].column.clone()], "K-1", 0, None), Plan::Nothing);
    }

    #[test]
    fn dot_follows_most_cards() {
        let tone = |list: &[&str], index| column_category(list.iter().copied(), index, 3);
        assert_eq!([tone(&[], 0), tone(&[], 1), tone(&[], 2)], ["new", "indeterminate", "done"]);
        assert_eq!(tone(&["done", "done", "new"], 0), "done");
        assert_eq!(tone(&["done", "new"], 2), "new");
        assert_eq!(tone(&["done", "new", "indeterminate"], 2), "indeterminate");
    }

    #[test]
    fn move_to_another_column_ranks_next_to_a_neighbour() {
        let issues = [card("K-1", "1"), card("K-2", "3"), card("K-3", "4"), card("K-4", "1")];
        let plan = |key: &str, target, before| plan_move(&issues, &columns(), key, target, before);
        assert_eq!(plan("K-1", 1, Some("K-3")), Plan::Move { transition: true, rank: Some(Rank::Before("K-3".into())), order: strings(&["K-2", "K-1", "K-3", "K-4"]) });
        assert_eq!(plan("K-1", 1, None), Plan::Move { transition: true, rank: Some(Rank::After("K-3".into())), order: strings(&["K-2", "K-3", "K-1", "K-4"]) });
        assert_eq!(plan("K-1", 2, None), Plan::Move { transition: true, rank: None, order: strings(&["K-2", "K-3", "K-4", "K-1"]) });
        assert_eq!(plan("K-1", 0, None), Plan::Move { transition: false, rank: Some(Rank::After("K-4".into())), order: strings(&["K-2", "K-3", "K-4", "K-1"]) });
        assert_eq!((plan("K-9", 1, None), plan("K-1", 9, None)), (Plan::Nothing, Plan::Nothing));
    }

    #[test]
    fn a_move_to_the_same_place_is_nothing() {
        let issues = [card("K-1", "1"), card("K-2", "3"), card("K-3", "1")];
        let plan = |key: &str, target, before| plan_move(&issues, &columns(), key, target, before);
        assert_eq!(plan("K-1", 0, Some("K-1")), Plan::Nothing);
        assert_eq!(plan("K-1", 0, Some("K-3")), Plan::Nothing);
        assert_eq!(plan("K-3", 0, None), Plan::Nothing);
        assert_eq!(plan("K-2", 1, None), Plan::Nothing);
    }

    #[test]
    fn steps_go_among_visible_cards() {
        let visible = strings(&["K-1", "K-2", "K-3"]);
        let step = |key: &str, down: bool| neighbour_step(&visible, &visible, key, down);
        assert_eq!(step("K-2", false), Some(Some("K-1".into())));
        assert_eq!(step("K-1", true), Some(Some("K-3".into())));
        assert_eq!(step("K-2", true), Some(None));
        assert_eq!((step("K-1", false), step("K-3", true), step("K-9", true)), (None, None, None));
    }

    #[test]
    fn the_last_step_down_stops_before_hidden_cards() {
        let issues = [card("K-1", "1"), card("K-2", "1"), card("K-3", "3"), card("K-4", "1"), card("K-5", "1")];
        let whole = column_keys(&issues, &columns()[0]);
        assert_eq!(whole, strings(&["K-1", "K-2", "K-4", "K-5"]));
        let before = neighbour_step(&strings(&["K-1", "K-2"]), &whole, "K-1", true).expect("step");
        assert_eq!(before.as_deref(), Some("K-4"));
        let Plan::Move { transition, rank, order } = plan_move(&issues, &columns(), "K-1", 0, before.as_deref()) else { panic!("a move") };
        assert_eq!((transition, rank), (false, Some(Rank::Before("K-4".into()))));
        assert_eq!(order, strings(&["K-2", "K-3", "K-1", "K-4", "K-5"]));
        assert_eq!(neighbour_step(&strings(&["K-1", "K-5"]), &whole, "K-1", true), Some(None));
    }

    #[test]
    fn transitions_are_chosen_by_the_target_status() {
        let column = &columns()[1];
        assert_eq!(choose_transition(&[transition("1", "5")], column), Choice::Refused);
        assert_eq!(refused_text("K-1", "To Do", "Done"), "K-1 can’t move from To Do to Done. The Jira workflow doesn’t allow that step.");
        assert_eq!(choose_transition(&[transition("1", "5"), transition("2", "3"), transition("3", "3")], column), Choice::Go(transition("2", "3")));
        assert_eq!(choose_transition(&[transition("2", "3"), transition("3", "4"), transition("4", "4")], column), Choice::Ask(vec![transition("2", "3"), transition("3", "4")]));
    }

    #[test]
    fn a_missing_neighbour_puts_the_card_at_the_end_of_its_column() {
        let base = [card("K-1", "1"), card("K-2", "3"), card("K-3", "1"), card("K-4", "3")];
        let mut changes = Changes::default();
        changes.begin(&base[0].url, Edit::Place(Place::Before("K-9".into())));
        assert_eq!(keys(&apply(&base, changes.operations(), &columns())), vec!["K-2", "K-3", "K-1", "K-4"]);
        let mut changes = Changes::default();
        changes.begin(&format!("{ACME}/browse/K-9"), Edit::Place(Place::Before("K-1".into())));
        assert_eq!(apply(&base, changes.operations(), &columns()), base.to_vec());
    }

    #[test]
    fn items_of_another_site_with_the_same_key_are_not_changed() {
        let base = [card("K-1", "1")];
        let other = JiraIssue { url: "https://beta.atlassian.net/browse/K-1".into(), ..card("K-1", "1") };
        let mut changes = Changes::default();
        changes.push(StatusChange::new(&other, &transition("1", "5"), None));
        assert_eq!(apply(&base, changes.operations(), &columns()), base.to_vec());
    }

    #[test]
    fn filters_by_person_and_text() {
        let a = JiraIssue { assignee: Some("Rafael".into()), summary: "View integration button".into(), labels: vec!["Meetings".into()], ..card("KRIS-721", "1") };
        let b = JiraIssue { summary: "Typography".into(), ..card("KRIS-5", "1") };
        let rafael = strings(&["Rafael"]);
        assert!(passes(&a, &[], "") && passes(&a, &rafael, "integration") && passes(&a, &[], "meet") && passes(&a, &[], "kris-72"));
        assert!(!passes(&b, &rafael, "") && passes(&b, &strings(&[UNASSIGNED]), " typo "));
        let c = JiraIssue { assignee_id: Some("712:x".into()), ..a.clone() };
        assert!(!passes(&c, &rafael, "") && passes(&c, &strings(&["712:x"]), "VIEW"));
        assert_eq!(keys(&filter(&[a, b], &rafael, "")), vec!["KRIS-721"]);
    }

    #[test]
    fn saved_people_win_over_me() {
        let me = Person { account_id: Some("712:me".into()), display_name: "Alex".into(), ..Default::default() };
        assert_eq!(chosen_people(None, Some(&me)), strings(&["712:me"]));
        assert!(chosen_people(None, None).is_empty());
        assert!(chosen_people(Some(&[]), Some(&me)).is_empty());
        assert_eq!(chosen_people(Some(&strings(&["a", UNASSIGNED])), Some(&me)), strings(&["a", UNASSIGNED]));
    }

    #[test]
    fn people_start_with_me_and_go_on_by_name() {
        let me = Person { account_id: Some("me".into()), display_name: "Zoe".into(), ..Default::default() };
        let of = |key: &str, id: &str, name: &str| JiraIssue { assignee: Some(name.into()), assignee_id: Some(id.into()), ..card(key, "1") };
        let issues = [of("K-1", "s", "sam"), of("K-2", "a", "Ann"), of("K-3", "me", "Zoe"), of("K-4", "s", "sam"), card("K-5", "1")];
        let (people, unassigned) = board_people(issues.iter(), Some(&me));
        assert_eq!(people.iter().map(Person::id).collect::<Vec<_>>(), vec!["me", "a", "s"]);
        assert!(unassigned && !board_people(issues[..1].iter(), None).1);
    }

    #[test]
    fn child_progress_combines_subtasks_and_board_children() {
        let child = |key: &str, status: &str| JiraIssue { parent_key: Some("A-1".into()), ..card(key, status) };
        let story = JiraIssue { subtasks: vec![card("A-5", "5")], ..card("A-1", "3") };
        let progress = child_progress([story, child("A-2", "5"), child("A-3", "1"), child("A-5", "5")].iter());
        assert_eq!(progress.get("A-1"), Some(&Progress { done: 2, total: 3 }));
        assert_eq!(progress.get("A-2"), None);
    }

    #[test]
    fn titles_give_up_their_tags() {
        let split = |text: &str| split_title(text);
        assert_eq!(split("[Mobile] [Bug] - Fix x"), (strings(&["Mobile", "Bug"]), "Fix x".into()));
        assert_eq!(split("[Fix x]"), (vec![], "Fix x".into()));
        assert_eq!(split("[]x"), (vec![], "[]x".into()));
        assert_eq!(split("[abcdefghijklmnopqrstuvwxy] z"), (vec![], "[abcdefghijklmnopqrstuvwxy] z".into()));
        assert_eq!(split("[A] [B]"), (vec![], "[A] [B]".into()));
        assert_eq!(split("Plain [x] title"), (vec![], "Plain [x] title".into()));
    }
}
