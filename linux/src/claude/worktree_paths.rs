use std::path::Path;

use super::git_runner::Git;

const MARKER: &str = "/.claude/worktrees/";
const SIBLING: &str = "-worktrees/";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Place {
    pub root: String,
    pub path: String,
    pub name: String,
}

fn place(folder: &str, root_end: usize, name_start: usize) -> Option<Place> {
    let end = folder[name_start..].find('/').map(|i| name_start + i).unwrap_or(folder.len());
    (end > name_start).then(|| Place { root: folder[..root_end].to_string(), path: folder[..end].to_string(), name: folder[name_start..end].to_string() })
}

pub fn locate(folder: &str) -> Option<Place> {
    let mut places: Vec<Place> = vec![];
    let mut from = 0;
    while let Some(i) = folder[from..].find(MARKER).map(|i| from + i) {
        places.extend(place(folder, i, i + MARKER.len()));
        from = i + 1;
    }
    for (i, _) in folder.match_indices(SIBLING) {
        if i > 0 && !folder[..i].ends_with('/') && Path::new(&folder[..i]).join(".git").exists() {
            places.extend(place(folder, i, i + SIBLING.len()));
        }
    }
    let root = places.iter().map(|p| p.root.as_str()).min_by_key(|r| r.len())?.to_string();
    places.into_iter().max_by_key(|p| p.path.len()).map(|p| Place { root, ..p })
}

pub fn is_worktree(folder: &str) -> bool {
    locate(folder).is_some()
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Entry {
    pub path: String,
    pub head: Option<String>,
    pub branch: Option<String>,
    pub detached: bool,
    pub bare: bool,
    pub locked: Option<String>,
    pub prunable: bool,
}

pub fn parse_list(porcelain: &str) -> Vec<Entry> {
    let mut out: Vec<Entry> = vec![];
    for line in porcelain.lines() {
        let (key, value) = line.split_once(' ').unwrap_or((line, ""));
        if key == "worktree" {
            out.push(Entry { path: super::host_fs::clean(value), ..Entry::default() });
            continue;
        }
        let Some(entry) = out.last_mut() else {
            continue;
        };
        match key {
            "HEAD" => entry.head = Some(value.to_string()),
            "branch" => entry.branch = Some(value.strip_prefix("refs/heads/").unwrap_or(value).to_string()),
            "detached" => entry.detached = true,
            "bare" => entry.bare = true,
            "locked" => entry.locked = Some(value.to_string()),
            "prunable" => entry.prunable = true,
            _ => {}
        }
    }
    out
}

pub fn load_list(git: &Git, dir: &str) -> Result<Vec<Entry>, String> {
    let r = git.run(dir, &["worktree", "list", "--porcelain"]);
    if !r.ok() {
        return Err(format!("git worktree failed: {}", r.reason()));
    }
    let list = parse_list(&r.out);
    if list.is_empty() || r.unreadable {
        return Err("git worktree failed: no readable list of worktrees".into());
    }
    Ok(list)
}

pub fn find<'a>(git: &Git, list: &'a [Entry], path: &str) -> Result<Option<&'a Entry>, String> {
    let real = git.fs.real(path)?;
    for entry in list {
        if entry.path == path || git.fs.real(&entry.path)? == real {
            return Ok(Some(entry));
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::super::worktree_sandbox::Sandbox;
    use super::*;

    fn at(root: &str, path: &str, name: &str) -> Option<Place> {
        Some(Place { root: root.into(), path: path.into(), name: name.into() })
    }

    #[test]
    fn finds_the_innermost_worktree_and_the_outermost_project() {
        assert_eq!(locate("/code/r/.claude/worktrees/x/sub"), at("/code/r", "/code/r/.claude/worktrees/x", "x"));
        assert_eq!(locate("/code/r/.claude/worktrees"), None);
        assert_eq!(locate("/code/r/.claude/worktrees/"), None);
        let nested = "/code/r/.claude/worktrees/a/.claude/worktrees/b";
        assert_eq!(locate(&format!("{nested}/src")), at("/code/r", nested, "b"));
        assert!(!is_worktree("/code/r"));
    }

    #[test]
    fn legacy_siblings_need_their_repository() {
        let s = Sandbox::empty();
        let clone = format!("{}/r", s.root);
        let legacy = format!("{}/r-worktrees/pr-7", s.root);
        assert_eq!(locate(&legacy), None);
        std::fs::create_dir_all(format!("{clone}/.git")).unwrap();
        assert_eq!(locate(&format!("{legacy}/src")), at(&clone, &legacy, "pr-7"));
        assert_eq!(locate(&format!("{}/r-worktrees", s.root)), None);
        assert_eq!(locate(&format!("{legacy}/.claude/worktrees/x")), at(&clone, &format!("{legacy}/.claude/worktrees/x"), "x"));
    }

    #[test]
    fn parses_the_list() {
        let list = parse_list("worktree /r\nHEAD aa\nbranch refs/heads/main\n\nworktree /r/w one\nHEAD bb\ndetached\nlocked on a disk\n\nworktree /r/two\nHEAD cc\nbranch refs/heads/claude/two\nlocked\nprunable gitdir file points to non-existent location\n");
        assert_eq!(list.len(), 3);
        assert_eq!(list[0].branch.as_deref(), Some("main"));
        assert_eq!((list[1].path.as_str(), list[1].detached, list[1].locked.as_deref()), ("/r/w one", true, Some("on a disk")));
        assert_eq!((list[2].branch.as_deref(), list[2].locked.as_deref(), list[2].prunable), (Some("claude/two"), Some(""), true));
    }
}
