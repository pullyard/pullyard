use std::path::Path;

use crate::claude::worktree_paths::Entry;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Matcher {
    pub clone: Option<String>,
    pub name: String,
}

impl Matcher {
    pub fn contains(&self, folder: &str) -> bool {
        let folder = Path::new(folder);
        match &self.clone {
            Some(clone) => {
                let siblings = format!("{}-worktrees", clone.trim_end_matches('/'));
                folder.starts_with(clone) || (folder.starts_with(&siblings) && folder != Path::new(&siblings))
            }
            None => !self.name.is_empty() && folder.file_name().is_some_and(|n| n.to_string_lossy().to_lowercase() == self.name.to_lowercase()),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Pick {
    Open(u64),
    Past(String),
}

pub struct OpenChat {
    pub id: u64,
    pub matches: bool,
}

pub fn preselect(current: Option<Pick>, open: &[OpenChat], past: &[String]) -> Option<Pick> {
    let valid = match &current {
        Some(Pick::Open(id)) => open.iter().any(|t| t.id == *id),
        Some(Pick::Past(id)) => past.contains(id),
        None => false,
    };
    if valid {
        return current;
    }
    let matching = open.iter().find(|t| t.matches).map(|t| Pick::Open(t.id));
    matching.or_else(|| past.first().cloned().map(Pick::Past)).or_else(|| open.first().map(|t| Pick::Open(t.id)))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Place {
    pub path: String,
    pub branch: Option<String>,
}

impl Place {
    pub fn name(&self) -> String {
        crate::util::last_component(&self.path)
    }

    pub fn branch_text(&self) -> &str {
        self.branch.as_deref().unwrap_or("detached HEAD")
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Choice {
    Isolated,
    Main,
    Existing(Place),
}

pub struct Setting<'a> {
    pub number: i64,
    pub folder: &'a str,
    pub isolated: &'a str,
    pub isolated_exists: bool,
    pub branch: &'a str,
}

impl Choice {
    pub fn title(&self, at: &Setting) -> String {
        match self {
            Choice::Isolated if at.isolated_exists => format!("PR #{} worktree", at.number),
            Choice::Isolated => format!("New worktree for PR #{}", at.number),
            Choice::Main => "Main checkout".into(),
            Choice::Existing(p) => p.name(),
        }
    }

    pub fn detail(&self, at: &Setting) -> String {
        match self {
            Choice::Isolated => format!("{} · your checkout stays untouched", at.branch),
            Choice::Main => crate::util::tilde(at.folder),
            Choice::Existing(p) => format!("{} · {}", p.branch_text(), crate::util::tilde(&p.path)),
        }
    }

    pub fn explanation(&self, at: &Setting) -> String {
        match self {
            Choice::Isolated => format!(
                "{} {} on branch {} at the pull request head. The checkout step in the prompt is replaced when it starts.",
                if at.isolated_exists { "Reuses" } else { "Creates" },
                crate::util::tilde(at.isolated),
                at.branch
            ),
            Choice::Main => format!("The agent works right in {} and checks out the pull request branch there.", crate::util::tilde(at.folder)),
            Choice::Existing(p) => format!("The agent works in {} ({}) and checks out the pull request branch there.", crate::util::tilde(&p.path), p.branch_text()),
        }
    }
}

pub fn others(list: Vec<Entry>, taken: &[&str]) -> Vec<Place> {
    list.into_iter().skip(1).filter(|e| !e.bare && !e.prunable && !taken.contains(&e.path.as_str())).map(|e| Place { path: e.path, branch: e.branch }).collect()
}

pub fn in_worktree(prompt: &str, path: &str) -> String {
    format!("You are working in the git worktree `{path}`. Run commands and edit files there.\n\n{prompt}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::claude::worktree_paths::parse_list;

    fn at(exists: bool) -> Setting<'static> {
        Setting { number: 7, folder: "/code/web", isolated: "/code/web/.claude/worktrees/pr-7", isolated_exists: exists, branch: "pullyard/pr-7" }
    }

    #[test]
    fn a_session_matches_by_whole_path_parts() {
        let m = Matcher { clone: Some("/code/web".into()), name: "web".into() };
        for inside in ["/code/web", "/code/web/", "/code/web/packages/ui", "/code/web/.claude/worktrees/x", "/code/web-worktrees/pr-7"] {
            assert!(m.contains(inside), "{inside}");
        }
        for outside in ["/code/web2", "/code/web-worktrees", "/code/web-worktrees-old/pr-7", "/code", "/other/web"] {
            assert!(!m.contains(outside), "{outside}");
        }
        let m = Matcher { clone: None, name: "Web".into() };
        assert!(m.contains("/anywhere/web"));
        assert!(!m.contains("/anywhere/web/src"));
        assert!(!Matcher { clone: None, name: String::new() }.contains("/"));
    }

    #[test]
    fn preselects_in_order() {
        let open = [OpenChat { id: 1, matches: false }, OpenChat { id: 2, matches: true }];
        let past = ["a".to_string(), "b".to_string()];
        assert_eq!(preselect(Some(Pick::Open(1)), &open, &past), Some(Pick::Open(1)));
        assert_eq!(preselect(Some(Pick::Past("b".into())), &open, &past), Some(Pick::Past("b".into())));
        assert_eq!(preselect(Some(Pick::Open(9)), &open, &past), Some(Pick::Open(2)));
        assert_eq!(preselect(None, &open[..1], &past), Some(Pick::Past("a".into())));
        assert_eq!(preselect(None, &open[..1], &[]), Some(Pick::Open(1)));
        assert_eq!(preselect(Some(Pick::Past("gone".into())), &[], &[]), None);
    }

    #[test]
    fn lists_only_other_usable_worktrees() {
        let list = parse_list(
            "worktree /code/web\nHEAD aa\nbranch refs/heads/main\n\nworktree /code/web/.claude/worktrees/pr-7\nHEAD bb\nbranch refs/heads/pullyard/pr-7\n\nworktree /code/fix\nHEAD cc\nbranch refs/heads/feat/fix\n\nworktree /code/loose\nHEAD dd\ndetached\n\nworktree /code/gone\nHEAD ee\ndetached\nprunable missing\n\nworktree /code/store\nbare\n",
        );
        let found = others(list, &["/code/web", "/code/web/.claude/worktrees/pr-7"]);
        assert_eq!(found, [Place { path: "/code/fix".into(), branch: Some("feat/fix".into()) }, Place { path: "/code/loose".into(), branch: None }]);
        assert_eq!(Choice::Existing(found[1].clone()).detail(&at(false)), "detached HEAD · /code/loose");
    }

    #[test]
    fn choices_explain_themselves() {
        assert_eq!(Choice::Isolated.title(&at(false)), "New worktree for PR #7");
        assert_eq!(Choice::Isolated.title(&at(true)), "PR #7 worktree");
        assert_eq!(Choice::Isolated.detail(&at(true)), "pullyard/pr-7 · your checkout stays untouched");
        assert!(Choice::Isolated.explanation(&at(true)).starts_with("Reuses /code/web/.claude/worktrees/pr-7 on branch pullyard/pr-7 at"));
        assert!(Choice::Isolated.explanation(&at(false)).starts_with("Creates "));
        assert_eq!(Choice::Main.explanation(&at(false)), "The agent works right in /code/web and checks out the pull request branch there.");
        assert_eq!(in_worktree("Do it", "/code/fix"), "You are working in the git worktree `/code/fix`. Run commands and edit files there.\n\nDo it");
    }
}
