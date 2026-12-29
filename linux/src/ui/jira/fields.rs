use std::cell::Cell;
use std::rc::Rc;

use adw::prelude::*;
use gtk::glib;

use super::pick::{closer, fill, long_list, Choice, Part};
use super::{flow, focus_name, meta_chip, priority_color};
use crate::jira::{self, EditInfo, FieldEdit, JiraIssue, Named, Person, Sprint};
use crate::ui::widgets::*;
use crate::{rt, util};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Field {
    Assignee,
    Reporter,
    Priority,
    Sprint,
}

impl Field {
    pub fn title(self) -> &'static str {
        match self {
            Field::Assignee => "Assignee",
            Field::Reporter => "Reporter",
            Field::Priority => "Priority",
            Field::Sprint => "Sprint",
        }
    }

    pub fn change_text(self) -> String {
        format!("Change {}", self.title().to_lowercase())
    }
}

#[derive(Clone, Debug, PartialEq)]
pub(super) enum Change {
    Edit(FieldEdit),
    Sprint(Option<Sprint>),
}

impl Change {
    pub fn field(&self) -> Field {
        match self {
            Change::Edit(FieldEdit::Reporter(_)) => Field::Reporter,
            Change::Edit(FieldEdit::Priority(_)) => Field::Priority,
            Change::Edit(_) => Field::Assignee,
            Change::Sprint(_) => Field::Sprint,
        }
    }

    pub fn note(&self, info: &EditInfo) -> EditInfo {
        let mut next = info.clone();
        match self.clone() {
            Change::Edit(FieldEdit::Assignee(person)) => next.assignee = person,
            Change::Edit(FieldEdit::Reporter(person)) => next.reporter = Some(person),
            Change::Edit(FieldEdit::Priority(priority)) => next.priority_id = Some(priority.id),
            Change::Edit(FieldEdit::Description(text)) => next.description = text,
            Change::Sprint(sprint) => next.sprint = sprint,
        }
        next
    }
}

#[derive(Clone)]
pub(super) struct Fields {
    pub issue: JiraIssue,
    pub info: Option<Rc<EditInfo>>,
    pub saving: Option<Field>,
    pub locked: bool,
    pub save: Rc<dyn Fn(Change)>,
}

fn same_person(a: Option<&Person>, b: Option<&Person>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => a.id() == b.id(),
        (None, None) => true,
        _ => false,
    }
}

fn sprint_note(sprint: &Sprint) -> Option<String> {
    super::board::ends(sprint).map(|date| format!("ends {date}"))
}

impl Fields {
    pub fn signature(&self) -> String {
        let i = &self.issue;
        format!("{:?}|{:?}|{}", (&i.url, &i.assignee, &i.assignee_avatar, &i.reporter, &i.priority, &i.updated, i.is_subtask), (&self.info, self.saving), self.locked)
    }

    fn chip<W: IsA<gtk::Widget>>(&self, field: Field, leading: &W, text: &str, list: Option<gtk::Popover>) -> gtk::Widget {
        let leading: gtk::Widget = if self.saving == Some(field) { spinner(12).upcast() } else { leading.clone().upcast() };
        let editable = list.is_some();
        let tip = if editable { field.change_text() } else { field.title().to_string() };
        let chip = meta_chip(&leading, text, &tip);
        let Some(list) = list else { return chip.upcast() };
        chip.append(&icon("pan-down-symbolic", 10));
        let b = gtk::MenuButton::new();
        b.add_css_class("flat");
        b.add_css_class("jira-field");
        b.set_always_show_arrow(false);
        b.set_child(Some(&chip));
        b.set_popover(Some(&list));
        b.set_sensitive(!self.locked && self.saving.is_none());
        b.set_tooltip_text(Some(&tip));
        b.set_widget_name(&focus_name(field.title(), &self.issue.url));
        set_label(&b, &format!("{}: {text}, {}", field.title(), field.change_text().to_lowercase()));
        b.upcast()
    }

    pub fn build(&self) -> gtk::Box {
        let f = flow();
        let issue = &self.issue;
        let info = self.info.clone();
        let nobody = icon("sy-person-symbolic", 12);
        let assign = info.as_ref().filter(|i| i.rules.assignee).map(|_| self.people_list(false));
        match &issue.assignee {
            Some(a) => f.append(&self.chip(Field::Assignee, &avatar(issue.assignee_avatar.as_deref(), 16, Some(a)), a, assign)),
            None => f.append(&self.chip(Field::Assignee, &nobody, "Unassigned", assign)),
        }
        let priorities = info.as_ref().filter(|i| !i.rules.priorities.is_empty()).map(|_| self.priority_list());
        if issue.priority.is_some() || priorities.is_some() {
            let text = issue.priority.as_deref().unwrap_or("No priority");
            f.append(&self.chip(Field::Priority, &colored_icon("sy-flag-symbolic", 12, priority_color(text)), text, priorities));
        }
        let report = info.as_ref().filter(|i| i.rules.reporter).map(|_| self.people_list(true));
        let other = issue.reporter.as_ref().filter(|r| report.is_some() || Some(*r) != issue.assignee.as_ref());
        if other.is_some() || report.is_some() {
            f.append(&self.chip(Field::Reporter, &icon("sy-comment-symbolic", 12), other.map_or("No reporter", |r| r.as_str()), report));
        }
        if let Some(info) = info.as_ref().filter(|i| jira::can_plan(issue, i)) {
            let text = info.sprint.as_ref().map_or("Backlog", |s| s.name.as_str());
            f.append(&self.chip(Field::Sprint, &icon("sy-bolt-symbolic", 12), text, Some(self.sprint_list())));
        }
        if issue.updated.is_some() {
            f.append(&meta_chip(&icon("sy-clock-symbolic", 12), &util::rel(issue.updated), "Updated"));
        }
        f
    }

    fn row(&self, text: &str, current: bool, change: Change) -> Choice {
        let save = self.save.clone();
        Choice::new(text, move || {
            if !current {
                save(change.clone());
            }
        })
        .on(current)
    }

    fn people_list(&self, reporter: bool) -> gtk::Popover {
        let popover = gtk::Popover::new();
        let column = vbox(8);
        pad(&column, 6);
        let search = gtk::SearchEntry::new();
        search.set_placeholder_text(Some("Search people"));
        search.set_search_delay(250);
        set_label(&search, "Search people");
        column.append(&search);
        let list = vbox(2);
        column.append(&long_list(&list));
        popover.set_child(Some(&column));
        let turn = Rc::new(Cell::new(0u64));
        let close = closer(&popover);
        let (me, entry, open) = (self.clone(), search.downgrade(), popover.downgrade());
        let find: Rc<dyn Fn()> = Rc::new(move || {
            let (Some(info), Some(entry)) = (me.info.clone(), entry.upgrade()) else { return };
            if !open.upgrade().is_some_and(|p| p.is_visible()) {
                return;
            }
            let mine = turn.get() + 1;
            turn.set(mine);
            let query = entry.text().trim().to_string();
            if list.first_child().is_none() {
                fill(&list, vec![Part::Note("Loading…".into())], &close);
            }
            let (me, list, close, turn) = (me.clone(), list.clone(), close.clone(), turn.clone());
            rt::spawn_local(async move {
                let found = jira::search_people(&me.issue, &query, reporter, &info).await;
                if turn.get() == mine {
                    fill(&list, me.people_parts(found, &info, reporter, query.is_empty()), &close);
                }
            });
        });
        let look = find.clone();
        search.connect_search_changed(move |_| look());
        popover.connect_show(move |_| {
            search.set_text("");
            search.grab_focus();
            let find = find.clone();
            glib::idle_add_local_once(move || find());
        });
        popover
    }

    fn people_parts(&self, found: Result<Vec<Person>, String>, info: &EditInfo, reporter: bool, whole: bool) -> Vec<Part> {
        let people = match found {
            Ok(people) => people,
            Err(text) => return vec![Part::Note(text)],
        };
        let current = if reporter { info.reporter.as_ref() } else { info.assignee.as_ref() };
        let mut parts = vec![];
        if people.is_empty() {
            parts.push(Part::Note("Nobody matches".into()));
        }
        for person in people {
            let you = same_person(Some(&person), info.me.as_ref()) && info.me.is_some();
            let face = avatar(person.avatar.as_deref(), 20, Some(&person.display_name));
            let on = same_person(Some(&person), current);
            let name = person.display_name.clone();
            let change = if reporter { FieldEdit::Reporter(person) } else { FieldEdit::Assignee(Some(person)) };
            parts.push(self.row(&name, on, Change::Edit(change)).note(you.then(|| "You".to_string())).face(&face).part());
        }
        if !reporter && whole {
            let on = current.is_none();
            parts.push(self.row("Unassigned", on, Change::Edit(FieldEdit::Assignee(None))).face(&icon("sy-person-symbolic", 14)).part());
        }
        parts
    }

    fn priority_list(&self) -> gtk::Popover {
        let popover = gtk::Popover::new();
        let list = vbox(2);
        popover.set_child(Some(&long_list(&list)));
        let info = self.info.clone();
        let current = info.as_ref().and_then(|i| i.priority_id.clone());
        let choices: Vec<Named> = info.map(|i| i.rules.priorities.clone()).unwrap_or_default();
        let parts = choices.into_iter().map(|p| self.row(&p.name.clone(), Some(&p.id) == current.as_ref(), Change::Edit(FieldEdit::Priority(p.clone()))).face(&colored_icon("sy-flag-symbolic", 12, priority_color(&p.name))).part()).collect();
        let picked = fill(&list, parts, &closer(&popover));
        popover.connect_show(move |_| {
            if let Some(b) = picked.clone() {
                glib::idle_add_local_once(move || {
                    b.grab_focus();
                });
            }
        });
        popover
    }

    fn sprint_list(&self) -> gtk::Popover {
        let popover = gtk::Popover::new();
        let list = vbox(2);
        popover.set_child(Some(&long_list(&list)));
        let (me, close) = (self.clone(), closer(&popover));
        popover.connect_show(move |_| {
            let Some(info) = me.info.clone() else { return };
            let Some(board) = info.sprint_board else { return };
            fill(&list, vec![Part::Note("Loading…".into())], &close);
            let (me, list, close) = (me.clone(), list.clone(), close.clone());
            rt::spawn_local(async move {
                let parts = match jira::sprint_choices(&me.issue, board).await {
                    Ok(sprints) => me.sprint_parts(sprints, &info),
                    Err(text) => vec![Part::Note(text)],
                };
                if let Some(current) = fill(&list, parts, &close) {
                    current.grab_focus();
                }
            });
        });
        popover
    }

    fn sprint_parts(&self, sprints: Vec<Sprint>, info: &EditInfo) -> Vec<Part> {
        let current = info.sprint.as_ref().map(|s| s.id);
        let mut parts: Vec<Part> = sprints.into_iter().map(|s| self.row(&s.name.clone(), current == Some(s.id), Change::Sprint(Some(s.clone()))).note(sprint_note(&s)).part()).collect();
        parts.push(self.row("Backlog", current.is_none(), Change::Sprint(None)).note("out of any sprint".to_string()).part());
        parts
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_saved_change_is_known_at_once() {
        let info = EditInfo::default();
        let sam = Person { account_id: Some("a-sam".into()), display_name: "Sam Lee".into(), ..Default::default() };
        let change = Change::Edit(FieldEdit::Assignee(Some(sam.clone())));
        assert_eq!(change.field(), Field::Assignee);
        assert_eq!(change.note(&info).assignee, Some(sam.clone()));
        assert!(same_person(Some(&sam), change.note(&info).assignee.as_ref()));
        assert!(!same_person(Some(&sam), None));
        let priority = Change::Edit(FieldEdit::Priority(Named { id: "2".into(), name: "High".into() }));
        assert_eq!((priority.field(), priority.note(&info).priority_id.as_deref()), (Field::Priority, Some("2")));
        let sprint = Change::Sprint(Some(Sprint { id: 9, ..Default::default() }));
        assert_eq!(sprint.note(&info).sprint.map(|s| s.id), Some(9));
    }

    #[test]
    fn fields_have_their_own_tooltip() {
        assert_eq!(Field::Assignee.change_text(), "Change assignee");
        assert_eq!(Field::Sprint.change_text(), "Change sprint");
    }
}
