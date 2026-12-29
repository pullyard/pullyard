use super::git_runner::{Git, Outcome};
use super::host_fs::{clean, holds, HostFs};
use super::session_worktree::common_dir;
use super::worktree_paths::Entry;

const QUERY: &str = r"^filter\..*\.(clean|smudge|process)$";
const INTERPRETERS: &[&str] = &[
    "sh", "bash", "dash", "zsh", "ksh", "fish", "busybox", "env", "xargs", "nice", "nohup", "timeout", "sudo", "exec", "eval", "source", "perl", "ruby", "node", "deno", "bun", "npm", "npx", "php", "lua", "awk",
    "gawk", "sed", "make", "java", "tclsh", "Rscript", "dotnet", "go", "cargo", "ts-node", "tsx", "uv", "uvx", "pipx", "poetry", "pnpm", "yarn", "python", "pypy",
];

fn is_interpreter(name: &str) -> bool {
    INTERPRETERS.contains(&name.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.' || c == '-'))
}

pub fn words(command: &str) -> Option<Vec<String>> {
    let mut out = vec![];
    let mut word: Option<String> = None;
    let mut chars = command.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            ' ' | '\t' => out.extend(word.take()),
            '\'' => {
                let word = word.get_or_insert_default();
                loop {
                    match chars.next()? {
                        '\'' => break,
                        c => word.push(c),
                    }
                }
            }
            '"' => {
                let word = word.get_or_insert_default();
                loop {
                    match chars.next()? {
                        '"' => break,
                        '$' | '`' | '\\' => return None,
                        c => word.push(c),
                    }
                }
            }
            '~' if word.is_none() && chars.peek() == Some(&'/') => word = Some(crate::host::home()),
            c if c.is_control() || "\\$`;|&<>(){}[]*?!#~".contains(c) => return None,
            c => word.get_or_insert_default().push(c),
        }
    }
    out.extend(word);
    Some(out)
}

fn is_outside(fs: HostFs, path: &str, roots: &[String]) -> Result<bool, String> {
    if !path.starts_with('/') || path.split('/').any(|p| p == "..") {
        return Ok(false);
    }
    let (plain, real) = (clean(path), fs.real(path)?);
    Ok(!roots.iter().any(|r| holds(r, &plain) || holds(r, &real)))
}

fn is_bare_name(word: &str) -> bool {
    word.starts_with(|c: char| c.is_ascii_alphanumeric()) && word.chars().all(|c| c.is_ascii_alphanumeric() || "._+-".contains(c))
}

fn is_harmless(fs: HostFs, word: &str, roots: &[String]) -> Result<bool, String> {
    let value = if word.starts_with('-') { word.split_once('=').map_or(word, |(_, v)| v) } else { word };
    if value.starts_with('/') {
        return is_outside(fs, value, roots);
    }
    let names_a_file = value.contains('/') || !value.starts_with('-') && value.contains('.');
    Ok(!names_a_file)
}

pub fn is_safe(fs: HostFs, command: &str, roots: &[String]) -> Result<bool, String> {
    let Some(words) = words(command) else {
        return Ok(false);
    };
    let Some((program, rest)) = words.split_first() else {
        return Ok(command.trim().is_empty());
    };
    if !is_bare_name(program) && !is_outside(fs, program, roots)? {
        return Ok(false);
    }
    if is_interpreter(&crate::util::last_component(program)) && !rest.first().map_or(Ok(false), |script| is_outside(fs, script, roots))? {
        return Ok(false);
    }
    for word in rest {
        if !is_harmless(fs, word, roots)? {
            return Ok(false);
        }
    }
    Ok(true)
}

pub fn check(git: &Git, dir: &str, list: &[Entry]) -> Result<(), String> {
    let r = git.run(dir, &["config", "--null", "--get-regexp", QUERY]);
    match r.outcome {
        Outcome::Ok if !r.unreadable => {}
        Outcome::Exit(1) if r.err.trim().is_empty() && r.out.is_empty() => return Ok(()),
        Outcome::Ok => return Err("git config failed: the filters could not be read".into()),
        _ => return Err(format!("git config failed: {}", r.reason())),
    }
    let mut roots = vec![];
    for root in list.iter().map(|e| e.path.clone()).chain([dir.to_string(), common_dir(git, dir)?]) {
        roots.push(git.fs.real(&root)?);
        roots.push(clean(&root));
    }
    for entry in r.out.split_terminator('\0') {
        let (key, command) = entry.split_once('\n').ok_or("git config failed: unexpected answer")?;
        if !is_safe(git.fs, command, &roots)? {
            let name = key.strip_prefix("filter.").and_then(|k| k.rsplit_once('.')).map_or(key, |(name, _)| name);
            return Err(format!("the git filter “{name}” runs “{command}”. A pull request could change what that does, so PullYard does not touch its worktree. Change or remove the filter in the git settings first"));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::super::session_worktree::changed;
    use super::super::git_runner::GitResult;
    use super::super::worktree::{prepare, PrWorktree};
    use super::super::worktree_paths::load_list;
    use super::super::worktree_removal::{remove, Removal};
    use super::super::worktree_safety::{inspect, WorktreeUse};
    use super::super::worktree_sandbox::{commit, failing, g, script, Sandbox};
    use super::*;
    use crate::api::models::RepoRef;

    fn open(git: &Git, s: &Sandbox) -> Result<PrWorktree, String> {
        prepare(git, &s.clone_dir(), &RepoRef::new("o", "r"), 7, "")
    }

    fn has_command(dir: &str, command: &str) {
        g(dir, &["config", "filter.fmt.clean", command]);
    }

    #[test]
    fn tells_safe_commands_from_unsafe_ones() {
        let s = Sandbox::empty();
        let root = format!("{}/r", s.root);
        std::fs::create_dir_all(&root).unwrap();
        std::os::unix::fs::symlink(&root, format!("{}/link", s.root)).unwrap();
        let roots = [root.clone()];
        let (inside, linked, outside) = (format!("{root}/x"), format!("{}/link/x", s.root), format!("{}/tool", s.root));
        for (command, safe) in [
            ("git-lfs clean -- %f", true),
            ("git-lfs filter-process", true),
            ("\"git-crypt\" smudge --key-name=work", true),
            (&outside, true),
            (&format!("'{outside}' -q --config={outside}.toml"), true),
            (&format!("python3 {outside}"), true),
            ("cat", true),
            ("", true),
            ("./x", false),
            ("scripts/x", false),
            ("../x", false),
            (&inside, false),
            (&linked, false),
            (&format!("{}/other/../r/x", s.root), false),
            (&format!("tool --config={inside}"), false),
            ("tool --config=conf/x", false),
            ("tool -cconf/x", false),
            ("tool rules.txt", false),
            ("sh x", false),
            ("bash -c x", false),
            ("python3 -m nbstripout", false),
            ("env x", false),
            ("X=1 git-lfs clean", false),
            ("git-lfs clean; ./x", false),
            ("git-lfs clean | ./x", false),
            ("$(git rev-parse --show-toplevel)/x", false),
            ("\"$PWD/x\"", false),
            ("tool 'open", false),
        ] {
            assert_eq!(is_safe(HostFs { host: false }, command, &roots), Ok(safe), "{command}");
        }
    }

    #[test]
    fn script_from_a_pull_request_never_runs() {
        let s = Sandbox::new();
        let (clone, origin) = (s.clone_dir(), s.origin());
        let marker = format!("{}/ran", s.root);
        g(&origin, &["checkout", "--quiet", "feature"]);
        script(&format!("{origin}/fmt.sh"), &format!("echo x >> '{marker}'\ncat"));
        std::fs::write(format!("{origin}/.gitattributes"), "*.txt filter=fmt\n").unwrap();
        g(&origin, &["add", "."]);
        commit(&origin, "z.txt", "z", "filter");
        g(&origin, &["update-ref", "refs/pull/7/head", "feature"]);
        g(&origin, &["checkout", "--quiet", "main"]);
        let git = Git::shared();
        let wt = open(&git, &s).unwrap();
        let used = WorktreeUse::default();
        let seen = inspect(&git, &wt.path, &used).unwrap();
        for command in ["./fmt.sh", "sh fmt.sh", &format!("{}/fmt.sh", wt.path)] {
            has_command(&clone, command);
            std::fs::write(format!("{}/z.txt", wt.path), "edited").unwrap();
            assert!(open(&git, &s).unwrap_err().contains("“fmt”"));
            assert!(changed(&git, &wt.path).unwrap_err().contains("“fmt”"));
            assert!(inspect(&git, &wt.path, &used).unwrap_err().error.contains("“fmt”"));
            assert_eq!(remove(&git, &seen, true, &used).outcome, Removal::CheckFailed);
        }
        assert!(!std::path::Path::new(&marker).exists());
        assert_eq!(std::fs::read_to_string(format!("{}/z.txt", wt.path)).unwrap(), "edited");
        has_command(&clone, "cat");
        assert!(open(&git, &s).unwrap().dirty);
        assert!(remove(&git, &inspect(&git, &wt.path, &used).unwrap(), true, &used).removed());
    }

    #[test]
    fn no_filters_is_an_answer_and_a_failure_is_not() {
        let s = Sandbox::new();
        let clone = s.clone_dir();
        let list = load_list(&Git::shared(), &clone).unwrap();
        let answering = |r: GitResult| failing(move |a| (a[0] == "config").then(|| r.clone()));
        assert_eq!(check(&answering(GitResult::exited(1, "")), &clone, &list), Ok(()));
        for failure in [GitResult::exited(1, "Portal call failed"), GitResult::exited(128, "fatal: bad config"), GitResult::timed_out(), GitResult::not_started("no git"), GitResult::success("filter.x.clean\0", "")] {
            assert!(check(&answering(failure.clone()), &clone, &list).is_err());
            assert!(open(&answering(failure), &s).is_err());
        }
        assert!(!std::path::Path::new(&format!("{clone}/.claude")).exists());
    }
}
