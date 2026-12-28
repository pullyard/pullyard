use std::collections::{BTreeMap, BTreeSet, HashSet};

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{Map, Value};

pub const TOP: &str = "top";
const COLLAPSED_BY_DEFAULT: &str = "issues";

#[derive(Serialize, Clone, Debug, Default, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SidebarLayout {
    order: BTreeMap<String, Vec<String>>,
    names: BTreeMap<String, String>,
    group_order: Vec<String>,
    hidden: BTreeSet<String>,
    hidden_groups: BTreeSet<String>,
    collapsed: BTreeMap<String, bool>,
}

impl<'de> Deserialize<'de> for SidebarLayout {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        Ok(Self::from_value(&Value::deserialize(deserializer)?))
    }
}

fn strings(value: Option<&Value>) -> Vec<String> {
    let mut seen = HashSet::new();
    value.and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str).filter(|s| !s.is_empty() && seen.insert(s.to_string())).map(String::from).collect()
}

fn entries(value: Option<&Value>) -> impl Iterator<Item = (&String, &Value)> {
    value.and_then(Value::as_object).into_iter().flat_map(Map::iter)
}

fn arrange(saved: &[String], ids: &[String]) -> Vec<String> {
    let placed = saved.iter().filter(|id| ids.contains(id));
    placed.chain(ids.iter().filter(|id| !saved.contains(id))).cloned().collect()
}

fn place(saved: &[String], known: &[String], moved: &[String]) -> Vec<String> {
    let mut out = saved.to_vec();
    out.extend(known.iter().filter(|id| !saved.contains(id)).cloned());
    let mut next = moved.iter();
    for slot in out.iter_mut().filter(|id| moved.contains(id)) {
        if let Some(id) = next.next() {
            *slot = id.clone();
        }
    }
    out
}

fn stepped(shown: &[String], id: &str, delta: isize) -> Option<Vec<String>> {
    let from = shown.iter().position(|x| x == id)?;
    let to = from.checked_add_signed(delta).filter(|to| *to < shown.len())?;
    let mut out = shown.to_vec();
    out.swap(from, to);
    Some(out)
}

fn dropped(shown: &[String], id: &str, target: &str) -> Option<Vec<String>> {
    let from = shown.iter().position(|x| x == id)?;
    let to = shown.iter().position(|x| x == target)?;
    if from == to {
        return None;
    }
    let mut out = shown.to_vec();
    let moved = out.remove(from);
    out.insert(to, moved);
    Some(out)
}

impl SidebarLayout {
    pub fn from_value(value: &Value) -> Self {
        SidebarLayout {
            order: entries(value.get("order")).map(|(k, v)| (k.clone(), strings(Some(v)))).filter(|(_, ids)| !ids.is_empty()).collect(),
            names: entries(value.get("names")).filter_map(|(k, v)| Some((k.clone(), v.as_str()?.trim().to_string()))).filter(|(_, name)| !name.is_empty()).collect(),
            group_order: strings(value.get("groupOrder")),
            hidden: strings(value.get("hidden")).into_iter().collect(),
            hidden_groups: strings(value.get("hiddenGroups")).into_iter().filter(|key| key != TOP).collect(),
            collapsed: entries(value.get("collapsed")).filter_map(|(k, v)| Some((k.clone(), v.as_bool()?))).collect(),
        }
    }

    pub fn name(&self, id: &str) -> Option<&str> {
        self.names.get(id).map(String::as_str)
    }

    pub fn title(&self, id: &str, default: &str) -> String {
        self.name(id).unwrap_or(default).to_string()
    }

    pub fn rename(&mut self, id: &str, name: &str, default: &str) {
        let name = name.trim();
        if name.is_empty() || name == default {
            self.names.remove(id);
        } else {
            self.names.insert(id.into(), name.into());
        }
    }

    pub fn is_hidden(&self, id: &str) -> bool {
        self.hidden.contains(id)
    }

    pub fn set_hidden(&mut self, id: &str, hide: bool) {
        if hide {
            self.hidden.insert(id.into());
        } else {
            self.hidden.remove(id);
        }
    }

    pub fn is_group_hidden(&self, key: &str) -> bool {
        self.hidden_groups.contains(key)
    }

    pub fn set_group_hidden(&mut self, key: &str, hide: bool) {
        if hide && key != TOP {
            self.hidden_groups.insert(key.into());
        } else {
            self.hidden_groups.remove(key);
        }
    }

    pub fn has_hidden(&self) -> bool {
        !self.hidden.is_empty() || !self.hidden_groups.is_empty()
    }

    pub fn show_all(&mut self) {
        self.hidden.clear();
        self.hidden_groups.clear();
    }

    pub fn is_customised(&self) -> bool {
        !self.order.is_empty() || !self.names.is_empty() || !self.group_order.is_empty() || self.has_hidden()
    }

    pub fn reset(&mut self) {
        *self = SidebarLayout { collapsed: std::mem::take(&mut self.collapsed), ..Default::default() };
    }

    pub fn is_collapsed(&self, key: &str, issues_collapsed: bool) -> bool {
        self.collapsed.get(key).copied().unwrap_or(key == COLLAPSED_BY_DEFAULT && issues_collapsed)
    }

    pub fn set_collapsed(&mut self, key: &str, collapsed: bool) {
        self.collapsed.insert(key.into(), collapsed);
    }

    fn saved(&self, group: &str) -> &[String] {
        self.order.get(group).map(Vec::as_slice).unwrap_or_default()
    }

    pub fn arranged(&self, group: &str, ids: &[String]) -> Vec<String> {
        arrange(self.saved(group), ids)
    }

    pub fn visible(&self, group: &str, ids: &[String]) -> Vec<String> {
        self.arranged(group, ids).into_iter().filter(|id| !self.is_hidden(id)).collect()
    }

    fn store(&mut self, group: &str, ids: &[String], moved: Option<Vec<String>>) -> bool {
        let Some(moved) = moved else { return false };
        let order = place(self.saved(group), ids, &moved);
        self.order.insert(group.into(), order);
        true
    }

    pub fn can_move(shown: &[String], id: &str, delta: isize) -> bool {
        stepped(shown, id, delta).is_some()
    }

    pub fn move_row(&mut self, group: &str, ids: &[String], shown: &[String], id: &str, delta: isize) -> bool {
        self.store(group, ids, stepped(shown, id, delta))
    }

    pub fn drop_row(&mut self, group: &str, ids: &[String], shown: &[String], id: &str, target: &str) -> bool {
        self.store(group, ids, dropped(shown, id, target))
    }

    pub fn arranged_groups(&self, keys: &[String]) -> Vec<String> {
        let movable: Vec<String> = keys.iter().filter(|key| *key != TOP).cloned().collect();
        let top = keys.iter().filter(|key| *key == TOP).cloned();
        top.chain(arrange(&self.group_order, &movable)).collect()
    }

    fn store_groups(&mut self, keys: &[String], moved: Option<Vec<String>>) -> bool {
        let Some(moved) = moved else { return false };
        let movable: Vec<String> = keys.iter().filter(|key| *key != TOP).cloned().collect();
        self.group_order = place(&self.group_order, &movable, &moved);
        true
    }

    pub fn move_group(&mut self, keys: &[String], shown: &[String], key: &str, delta: isize) -> bool {
        self.store_groups(keys, stepped(shown, key, delta))
    }

    pub fn drop_group(&mut self, keys: &[String], shown: &[String], key: &str, target: &str) -> bool {
        self.store_groups(keys, dropped(shown, key, target))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn ids(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    fn github() -> Vec<String> {
        ids(&["prs/reviewRequested", "prs/mine", "prs/assigned", "stacks"])
    }

    fn stored(layout: &SidebarLayout) -> SidebarLayout {
        serde_json::from_str(&serde_json::to_string(layout).unwrap()).unwrap()
    }

    #[test]
    fn default_layout_changes_nothing() {
        let l = SidebarLayout::default();
        assert_eq!(l.visible("prs", &github()), github());
        assert_eq!(l.title("prs/mine", "Created by me"), "Created by me");
        assert!(!l.is_customised() && !l.has_hidden());
        assert!(l.is_collapsed("issues", true));
        assert!(!l.is_collapsed("issues", false));
        assert!(!l.is_collapsed("prs", true) && !l.is_collapsed("code", true));
    }

    #[test]
    fn dropping_down_lands_after_and_up_before_the_target() {
        let mut l = SidebarLayout::default();
        let all = github();
        assert!(l.drop_row("prs", &all, &all, "prs/reviewRequested", "prs/assigned"));
        let after = l.arranged("prs", &all);
        assert_eq!(after, ids(&["prs/mine", "prs/assigned", "prs/reviewRequested", "stacks"]));
        assert!(l.drop_row("prs", &all, &after, "stacks", "prs/assigned"));
        assert_eq!(l.arranged("prs", &all), ids(&["prs/mine", "stacks", "prs/assigned", "prs/reviewRequested"]));
    }

    #[test]
    fn dropping_on_itself_or_from_another_section_is_refused() {
        let mut l = SidebarLayout::default();
        let all = github();
        assert!(!l.drop_row("prs", &all, &all, "stacks", "stacks"));
        assert!(!l.drop_row("prs", &all, &all, "repos", "stacks"));
        assert!(!l.drop_row("prs", &all, &all, "stacks", "repos"));
        assert!(!l.is_customised());
    }

    #[test]
    fn moving_stops_at_the_edges() {
        let mut l = SidebarLayout::default();
        let all = github();
        assert!(!SidebarLayout::can_move(&all, "prs/reviewRequested", -1));
        assert!(!SidebarLayout::can_move(&all, "stacks", 1));
        assert!(!SidebarLayout::can_move(&all, "repos", 1));
        assert!(!l.move_row("prs", &all, &all, "prs/reviewRequested", -1));
        assert!(!l.move_row("prs", &all, &all, "stacks", 1));
        assert!(!l.is_customised());
        assert!(l.move_row("prs", &all, &all, "stacks", -1));
        assert_eq!(l.arranged("prs", &all), ids(&["prs/reviewRequested", "prs/mine", "stacks", "prs/assigned"]));
    }

    #[test]
    fn a_move_skips_hidden_rows_and_keeps_their_place() {
        let mut l = SidebarLayout::default();
        let all = github();
        l.set_hidden("prs/mine", true);
        let shown = l.visible("prs", &all);
        assert!(l.move_row("prs", &all, &shown, "prs/assigned", -1));
        assert_eq!(l.visible("prs", &all), ids(&["prs/assigned", "prs/reviewRequested", "stacks"]));
        l.set_hidden("prs/mine", false);
        assert_eq!(l.arranged("prs", &all), ids(&["prs/assigned", "prs/mine", "prs/reviewRequested", "stacks"]));
    }

    #[test]
    fn unknown_ids_keep_their_order_and_are_stored() {
        let mut l = SidebarLayout::from_value(&json!({"order": {"prs": ["prs/all", "stacks", "prs/future", "prs/mine"]}, "hidden": ["focus"], "names": {"jira": "Board"}, "groupOrder": ["jira", "code"]}));
        let all = github();
        assert_eq!(l.arranged("prs", &all), ids(&["stacks", "prs/mine", "prs/reviewRequested", "prs/assigned"]));
        let shown = l.visible("prs", &all);
        assert!(l.move_row("prs", &all, &shown, "prs/mine", -1));
        assert_eq!(l.order["prs"], ids(&["prs/all", "prs/mine", "prs/future", "stacks", "prs/reviewRequested", "prs/assigned"]));
        let keys = ids(&["top", "prs", "issues", "code"]);
        let sections = l.arranged_groups(&keys)[1..].to_vec();
        assert!(l.move_group(&keys, &sections, "code", 1));
        assert_eq!(l.group_order, ids(&["jira", "prs", "code", "issues"]));
        let l = stored(&l);
        assert!(l.is_hidden("focus"));
        assert_eq!(l.name("jira"), Some("Board"));
        assert_eq!(l.order["prs"][0], "prs/all");
    }

    #[test]
    fn switching_provider_and_back_keeps_the_order() {
        let mut l = SidebarLayout::default();
        let all = github();
        assert!(l.drop_row("prs", &all, &all, "stacks", "prs/reviewRequested"));
        let gitlab = ids(&["prs/reviewRequested", "prs/mine", "prs/byProject"]);
        let shown = l.visible("prs", &gitlab);
        assert_eq!(shown, gitlab);
        assert!(l.move_row("prs", &gitlab, &shown, "prs/mine", -1));
        assert_eq!(l.arranged("prs", &gitlab), ids(&["prs/mine", "prs/reviewRequested", "prs/byProject"]));
        assert_eq!(l.arranged("prs", &all), ids(&["stacks", "prs/mine", "prs/reviewRequested", "prs/assigned"]));
    }

    #[test]
    fn a_row_added_later_comes_after_the_placed_ones() {
        let mut l = SidebarLayout::default();
        let all = github();
        assert!(l.move_row("prs", &all, &all, "stacks", -1));
        let mut newer = all.clone();
        newer.insert(1, "prs/all".into());
        assert_eq!(l.arranged("prs", &newer).last().map(String::as_str), Some("prs/all"));
        assert_eq!(SidebarLayout::default().arranged("prs", &newer), newer);
        let keys = ids(&["top", "prs", "issues", "code"]);
        let sections = keys[1..].to_vec();
        assert!(l.move_group(&keys, &sections, "code", -1));
        let newer = ids(&["top", "prs", "jira", "issues", "code"]);
        assert_eq!(l.arranged_groups(&newer), ids(&["top", "prs", "code", "issues", "jira"]));
    }

    #[test]
    fn renaming_to_nothing_or_the_default_removes_the_name() {
        let mut l = SidebarLayout::default();
        l.rename("prs/mine", "  My work ", "Created by me");
        assert_eq!(l.title("prs/mine", "Created by me"), "My work");
        assert!(l.is_customised());
        l.rename("prs/mine", "   ", "Created by me");
        assert_eq!(l.name("prs/mine"), None);
        l.rename("prs/mine", "My work", "Created by me");
        l.rename("prs/mine", "Created by me", "Created by me");
        assert_eq!(l.name("prs/mine"), None);
        assert!(!l.is_customised());
    }

    #[test]
    fn everything_can_be_hidden_and_shown_again() {
        let mut l = SidebarLayout::default();
        let all = github();
        all.iter().for_each(|id| l.set_hidden(id, true));
        l.set_group_hidden("code", true);
        l.set_group_hidden(TOP, true);
        assert!(l.visible("prs", &all).is_empty());
        assert!(l.is_group_hidden("code") && !l.is_group_hidden(TOP));
        assert!(l.has_hidden());
        l.show_all();
        assert_eq!(l.visible("prs", &all), all);
        assert!(!l.has_hidden() && !l.is_customised());
    }

    #[test]
    fn sections_move_but_top_stays_first() {
        let mut l = SidebarLayout::default();
        let keys = ids(&["top", "prs", "issues", "code"]);
        let shown = keys[1..].to_vec();
        assert!(!l.move_group(&keys, &shown, "prs", -1));
        assert!(!l.move_group(&keys, &shown, TOP, 1));
        assert!(!l.drop_group(&keys, &shown, "code", TOP));
        assert!(l.drop_group(&keys, &shown, "prs", "code"));
        assert_eq!(l.arranged_groups(&keys), ids(&["top", "issues", "code", "prs"]));
        let l = SidebarLayout::from_value(&json!({"groupOrder": ["code", "top"], "hiddenGroups": ["top"]}));
        assert_eq!(l.arranged_groups(&keys), ids(&["top", "code", "prs", "issues"]));
        assert!(!l.is_group_hidden(TOP));
    }

    #[test]
    fn reset_keeps_only_the_collapsed_sections() {
        let mut l = SidebarLayout::default();
        let all = github();
        l.move_row("prs", &all, &all, "stacks", -1);
        l.rename("repos", "Code", "Repositories");
        l.set_hidden("projects", true);
        l.set_collapsed("prs", true);
        l.set_collapsed("issues", false);
        l.reset();
        assert!(!l.is_customised());
        assert_eq!(l.arranged("prs", &all), all);
        assert!(l.is_collapsed("prs", false) && !l.is_collapsed("issues", true));
    }

    #[test]
    fn broken_storage_gives_the_default_sidebar() {
        for bad in ["null", "3", "[]", "\"x\"", r#"{"order": [1], "names": 5, "groupOrder": {}, "hidden": "prs", "hiddenGroups": null, "collapsed": [true]}"#, r#"{"order": {"prs": "stacks"}, "names": {"repos": 4, "stacks": " "}, "hidden": [1, null, ""], "collapsed": {"issues": "yes"}}"#] {
            assert_eq!(serde_json::from_str::<SidebarLayout>(bad).unwrap(), SidebarLayout::default(), "{bad}");
        }
        let l: SidebarLayout = serde_json::from_str(r#"{"order": {"prs": ["stacks", "stacks", 7, "prs/mine"]}}"#).unwrap();
        assert_eq!(l.arranged("prs", &github())[..2], ids(&["stacks", "prs/mine"]));
    }

    #[test]
    fn storage_round_trips() {
        let mut l = SidebarLayout::default();
        let all = github();
        l.move_row("prs", &all, &all, "stacks", -1);
        l.rename("repos", "Code", "Repositories");
        l.set_hidden("projects", true);
        l.set_group_hidden("issues", true);
        l.set_collapsed("prs", true);
        assert_eq!(stored(&l), l);
    }
}
