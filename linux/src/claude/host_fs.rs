use std::collections::{BTreeMap, HashSet, VecDeque};
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant};

use crate::host::HostCmd;

use super::git_runner::{run_bounded, Ran};

const BARE: [&str; 3] = ["HEAD", "objects", "refs"];
const SHORT: Duration = Duration::from_secs(10);
const LONG: Duration = Duration::from_secs(60);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Missing,
    File,
    Dir,
    Link,
    Other,
}

#[derive(Clone, Copy, Debug)]
pub struct HostFs {
    pub host: bool,
}

impl Default for HostFs {
    fn default() -> Self {
        HostFs { host: crate::util::is_flatpak() }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Mark {
    pub path: String,
    pub text: String,
}

pub fn clean(p: &str) -> String {
    let mut out = PathBuf::new();
    for c in Path::new(p).components() {
        match c {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out.to_string_lossy().to_string()
}

pub fn holds(root: &str, path: &str) -> bool {
    path == root || path.strip_prefix(root.trim_end_matches('/')).is_some_and(|rest| rest.starts_with('/'))
}

fn native_real(p: &str) -> Result<String, String> {
    let full = PathBuf::from(clean(p));
    let mut base = full.clone();
    let mut rest: Vec<std::ffi::OsString> = vec![];
    loop {
        match std::fs::canonicalize(&base) {
            Ok(real) => {
                let mut out = real;
                for part in rest.iter().rev() {
                    out.push(part);
                }
                return Ok(out.to_string_lossy().to_string());
            }
            Err(e) if matches!(e.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => {}
            Err(e) => return Err(format!("{p}: {e}")),
        }
        match (base.file_name().map(|n| n.to_os_string()), base.parent().map(Path::to_path_buf)) {
            (Some(name), Some(parent)) => {
                rest.push(name);
                base = parent;
            }
            _ => return Ok(full.to_string_lossy().to_string()),
        }
    }
}

fn native_kind(path: &str) -> Result<Kind, String> {
    match std::fs::symlink_metadata(path) {
        Ok(m) if m.file_type().is_symlink() => Ok(Kind::Link),
        Ok(m) if m.is_dir() => Ok(Kind::Dir),
        Ok(m) if m.is_file() => Ok(Kind::File),
        Ok(_) => Ok(Kind::Other),
        Err(e) if matches!(e.kind(), ErrorKind::NotFound | ErrorKind::NotADirectory) => Ok(Kind::Missing),
        Err(e) => Err(format!("{path}: {e}")),
    }
}

fn mark_text(kind: Kind, size: u64, seconds: i64, nanos: i64) -> String {
    format!("{kind:?} {size} {seconds}.{nanos:09}")
}

fn native_mark(root: &str, name: &str, limit: usize, out: &mut Vec<Mark>) -> Result<bool, String> {
    let mut queue = VecDeque::from([name.trim_end_matches('/').to_string()]);
    while let Some(name) = queue.pop_front() {
        if out.len() >= limit {
            return Ok(false);
        }
        let full = format!("{root}/{name}");
        let kind = native_kind(&full)?;
        if kind == Kind::Missing {
            out.push(Mark { path: name, text: "missing".into() });
            continue;
        }
        let m = std::fs::symlink_metadata(&full).map_err(|e| format!("{full}: {e}"))?;
        out.push(Mark { path: name.clone(), text: mark_text(kind, m.len(), m.mtime(), m.mtime_nsec()) });
        if kind == Kind::Dir {
            for child in std::fs::read_dir(&full).map_err(|e| format!("{full}: {e}"))? {
                let child = child.map_err(|e| format!("{full}: {e}"))?;
                queue.push_back(format!("{name}/{}", child.file_name().to_string_lossy()));
                if queue.len() + out.len() > limit {
                    return Ok(false);
                }
            }
        }
    }
    Ok(true)
}

fn is_missing(error: &str) -> bool {
    error.starts_with("stat: ") && (error.ends_with(": No such file or directory") || error.ends_with(": Not a directory"))
}

fn nested_in(root: &str, found: &str) -> Option<String> {
    let mut folders: BTreeMap<&str, HashSet<&str>> = BTreeMap::new();
    for path in found.split_terminator('\0') {
        let (folder, name) = path.rsplit_once('/').unwrap_or(("", path));
        folders.entry(folder).or_default().insert(name);
    }
    let nested = |folder: &str, names: &HashSet<&str>| BARE.iter().all(|n| names.contains(n)) || !folder.is_empty() && names.iter().any(|n| n.eq_ignore_ascii_case(".git"));
    let inside_git = |folder: &str| folder.split('/').any(|p| p.eq_ignore_ascii_case(".git"));
    let folder = folders.iter().find(|(folder, names)| !inside_git(folder) && nested(folder, names))?.0;
    Some(if folder.is_empty() { root.to_string() } else { format!("{root}/{folder}") })
}

fn native_nested(root: &str, limit: usize) -> Result<Option<String>, String> {
    let started = Instant::now();
    let mut folders = vec![PathBuf::from(root)];
    let mut count = 0;
    while let Some(folder) = folders.pop() {
        let at = |e: std::io::Error| format!("{}: {e}", folder.display());
        let mut parts = 0;
        for child in std::fs::read_dir(&folder).map_err(at)? {
            let child = child.map_err(at)?;
            count += 1;
            if count > limit {
                return Err("the folder has too many files".into());
            }
            if count % 256 == 0 && started.elapsed() > LONG {
                return Err("the folder is too large".into());
            }
            if child.file_name().eq_ignore_ascii_case(".git") {
                if folder == Path::new(root) {
                    continue;
                }
                return Ok(Some(folder.to_string_lossy().to_string()));
            }
            if BARE.iter().any(|n| child.file_name() == *n) {
                parts += 1;
            }
            if child.file_type().map_err(at)?.is_dir() {
                folders.push(child.path());
            }
        }
        if parts == BARE.len() {
            return Ok(Some(folder.to_string_lossy().to_string()));
        }
    }
    Ok(None)
}

const MARKS: &str = r#"limit=$1
{
  xargs -0 -r sh -c 'for f do if [ -e "$f" ] || [ -L "$f" ]; then find "$f" -printf "%y %s %T@ %p\0" || exit 255; else printf "missing %s\0" "$f"; fi; done' sh && printf 'done\0'
} | head -z -n "$limit""#;

const PROGRAMS: &str = "for p in /proc/[0-9]*; do readlink \"$p/cwd\" 2>/dev/null; done; echo done";

impl HostFs {
    fn ask(&self, cmd: HostCmd, input: Option<Vec<u8>>, timeout: Duration) -> Result<Vec<u8>, String> {
        match run_bounded(&cmd.env("LC_ALL", "C"), input, timeout) {
            Ran::Done { code: 0, out, .. } => Ok(out),
            Ran::Done { code, err, .. } => {
                let text = String::from_utf8_lossy(&err).trim().to_string();
                Err(if text.is_empty() { format!("exit {code}") } else { text })
            }
            Ran::Timeout => Err("timed out".into()),
            Ran::NotStarted(e) => Err(e),
        }
    }

    fn text(&self, cmd: HostCmd, timeout: Duration) -> Result<String, String> {
        let out = self.ask(cmd.cwd("/"), None, timeout)?;
        String::from_utf8(out).map(|s| s.trim_end_matches('\n').to_string()).map_err(|_| "a file name could not be read".into())
    }

    pub fn kind(&self, path: &str) -> Result<Kind, String> {
        if !self.host {
            return native_kind(path);
        }
        match self.text(HostCmd::new("stat").args(["-c", "%F", "--", path]), SHORT) {
            Ok(s) => Ok(match s.as_str() {
                "directory" => Kind::Dir,
                "symbolic link" => Kind::Link,
                s if s.starts_with("regular") => Kind::File,
                "" => return Err("empty answer".into()),
                _ => Kind::Other,
            }),
            Err(e) if is_missing(&e) => Ok(Kind::Missing),
            Err(e) => Err(e),
        }
    }

    pub fn exists(&self, path: &str) -> Result<bool, String> {
        Ok(self.kind(path)? != Kind::Missing)
    }

    pub fn real(&self, path: &str) -> Result<String, String> {
        if !self.host {
            return native_real(path);
        }
        let real = self.text(HostCmd::new("realpath").args(["-m", "--", &clean(path)]), SHORT)?;
        if real.starts_with('/') {
            Ok(real)
        } else {
            Err(format!("unexpected answer {real}"))
        }
    }

    pub fn real_all(&self, paths: &[String]) -> Result<Vec<String>, String> {
        if !self.host {
            return paths.iter().map(|p| native_real(p)).collect();
        }
        let mut out = vec![];
        for some in paths.chunks(500) {
            let cmd = HostCmd::new("realpath").args(["-m", "-z", "--"]).args(some.iter().map(|p| clean(p))).cwd("/");
            let raw = String::from_utf8(self.ask(cmd, None, SHORT)?).map_err(|_| "a file name could not be read".to_string())?;
            let real: Vec<String> = raw.split_terminator('\0').map(str::to_string).collect();
            if real.len() != some.len() {
                return Err("the folders could not be read".into());
            }
            out.extend(real);
        }
        Ok(out)
    }

    pub fn same(&self, a: &str, b: &str) -> Result<bool, String> {
        Ok(clean(a) == clean(b) || self.real(a)? == self.real(b)?)
    }

    pub fn inside(&self, root: &str, path: &str) -> Result<bool, String> {
        Ok(holds(&self.real(root)?, &self.real(path)?))
    }

    pub fn has_entries(&self, path: &str) -> Result<bool, String> {
        if self.kind(path)? != Kind::Dir {
            return Ok(false);
        }
        if self.host {
            return Ok(!self.text(HostCmd::new("find").args([path, "-mindepth", "1", "-maxdepth", "1", "-print", "-quit"]), SHORT)?.is_empty());
        }
        match std::fs::read_dir(path).map_err(|e| format!("{path}: {e}"))?.next() {
            None => Ok(false),
            Some(Ok(_)) => Ok(true),
            Some(Err(e)) => Err(format!("{path}: {e}")),
        }
    }

    pub fn nested_repository(&self, root: &str, limit: usize) -> Result<Option<String>, String> {
        if !self.host {
            return native_nested(root, limit);
        }
        let mut cmd = HostCmd::new("find").args([root, "-mindepth", "1", "(", "-iname", ".git"]);
        for name in BARE {
            cmd = cmd.args(["-o", "-name", name]);
        }
        let found = self.text(cmd.args([")", "-printf", "%P\\0"]), LONG)?;
        Ok(nested_in(root, &found))
    }

    pub fn marks(&self, root: &str, files: &[String], limit: usize) -> Result<(Vec<Mark>, bool), String> {
        let mut out = vec![];
        if files.is_empty() {
            return Ok((out, true));
        }
        if !self.host {
            for name in files {
                if !native_mark(root, name, limit, &mut out)? {
                    return Ok((out, false));
                }
            }
            return Ok((out, true));
        }
        let names: Vec<u8> = files.iter().flat_map(|f| format!("./{}\0", f.trim_end_matches('/')).into_bytes()).collect();
        let cmd = HostCmd::new("sh").args(["-c", MARKS, "sh", &(limit + 1).to_string()]).cwd(root);
        let raw = String::from_utf8(self.ask(cmd, Some(names), LONG)?).map_err(|_| "a file name could not be read".to_string())?;
        let mut records: Vec<&str> = raw.split_terminator('\0').collect();
        let complete = records.last() == Some(&"done");
        if !complete && records.len() <= limit {
            return Err("the files could not be read".into());
        }
        if complete {
            records.pop();
        }
        out.extend(records.into_iter().map(|r| Mark { path: r.split_once("./").map(|(_, p)| p.to_string()).unwrap_or_default(), text: r.to_string() }));
        Ok((out, complete))
    }

    pub fn program_inside(&self, folder: &str) -> Result<bool, String> {
        if !self.host && !Path::new("/proc/self/cwd").exists() {
            return Ok(false);
        }
        let root = self.real(folder)?;
        let raw = self.ask(HostCmd::new("sh").args(["-c", PROGRAMS]).cwd("/"), None, SHORT)?;
        let text = String::from_utf8_lossy(&raw);
        let mut lines: Vec<&str> = text.lines().collect();
        if lines.pop() != Some("done") || lines.is_empty() {
            return Err("the list of programs is incomplete".into());
        }
        Ok(lines.iter().any(|l| holds(&root, l)))
    }

    pub fn read(&self, file: &str) -> Result<Option<Vec<u8>>, String> {
        if self.kind(file)? == Kind::Missing {
            return Ok(None);
        }
        if self.host {
            return self.ask(HostCmd::new("cat").args(["--", file]).cwd("/"), None, SHORT).map(Some);
        }
        std::fs::read(file).map(Some).map_err(|e| format!("{file}: {e}"))
    }

    pub fn append(&self, folder: &str, file: &str, bytes: &[u8]) -> Result<(), String> {
        if self.host {
            let cmd = HostCmd::new("sh").args(["-c", "mkdir -p -- \"$1\" && cat >> \"$2\"", "sh", folder, file]).cwd("/");
            return self.ask(cmd, Some(bytes.to_vec()), SHORT).map(|_| ());
        }
        use std::io::Write;
        std::fs::create_dir_all(folder).map_err(|e| e.to_string())?;
        let mut f = std::fs::OpenOptions::new().create(true).append(true).open(file).map_err(|e| e.to_string())?;
        f.write_all(bytes).map_err(|e| e.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::super::worktree_sandbox::Sandbox;
    use super::*;

    fn variants() -> Vec<HostFs> {
        let mut all = vec![HostFs { host: false }];
        if cfg!(target_os = "linux") {
            all.push(HostFs { host: true });
        }
        all
    }

    #[test]
    fn both_ways_of_asking_agree() {
        let s = Sandbox::empty();
        let root = &s.root;
        std::fs::create_dir_all(format!("{root}/dir/with space/проект")).unwrap();
        std::fs::create_dir_all(format!("{root}/empty")).unwrap();
        std::fs::write(format!("{root}/dir/-f"), "x").unwrap();
        std::os::unix::fs::symlink(format!("{root}/dir"), format!("{root}/link")).unwrap();
        std::os::unix::fs::symlink(format!("{root}/nowhere"), format!("{root}/dangling")).unwrap();
        for fs in variants() {
            let kind = |p: &str| fs.kind(&format!("{root}/{p}")).unwrap();
            assert_eq!([kind("dir"), kind("dir/-f"), kind("link"), kind("dangling"), kind("no"), kind("dir/-f/x")], [Kind::Dir, Kind::File, Kind::Link, Kind::Link, Kind::Missing, Kind::Missing]);
            assert!(fs.has_entries(&format!("{root}/dir")).unwrap());
            assert!(!fs.has_entries(&format!("{root}/empty")).unwrap());
            assert!(!fs.has_entries(&format!("{root}/no")).unwrap());
            assert!(fs.same(&format!("{root}/link/later/x"), &format!("{root}/dir/later/x")).unwrap());
            assert_eq!(fs.real_all(&[format!("{root}/link/a b"), format!("{root}/no")]).unwrap(), [format!("{root}/dir/a b"), format!("{root}/no")]);
            assert!(fs.inside(&format!("{root}/dir"), &format!("{root}/link/with space")).unwrap());
            assert!(!fs.inside(&format!("{root}/dir"), &format!("{root}/dir2")).unwrap());
            assert_eq!(fs.nested_repository(root, 1000), Ok(None));
            let files = vec!["dir/".to_string(), "gone".to_string()];
            let (marks, complete) = fs.marks(root, &files, 100).unwrap();
            assert!(complete);
            let mut names: Vec<&str> = marks.iter().map(|m| m.path.as_str()).collect();
            names.sort();
            assert_eq!(names, ["dir", "dir/-f", "dir/with space", "dir/with space/проект", "gone"]);
            assert_eq!(fs.marks(root, &files, 100).unwrap().0, marks);
            assert!(!fs.marks(root, &files, 3).unwrap().1);
            let before = marks;
            std::fs::write(format!("{root}/dir/-f"), "longer").unwrap();
            assert_ne!(fs.marks(root, &files, 100).unwrap().0, before);
            std::fs::write(format!("{root}/dir/-f"), "x").unwrap();
        }
        std::fs::create_dir_all(format!("{root}/dir/with space/.git")).unwrap();
        for fs in variants() {
            assert_eq!(fs.nested_repository(root, 1000), Ok(Some(format!("{root}/dir/with space"))));
            assert_eq!(fs.nested_repository(&format!("{root}/dir/with space"), 1000), Ok(None));
        }
    }

    #[test]
    fn only_the_answer_of_stat_means_missing() {
        assert!(is_missing("stat: cannot statx '/x': No such file or directory"));
        assert!(is_missing("stat: cannot stat '/x/y': Not a directory"));
        for other in ["Portal call failed: /x: No such file or directory", "bwrap: Can't chdir to /x: No such file or directory", "flatpak-spawn: stat: No such file or directory", "stat: cannot statx '/x': Permission denied", "timed out", ""] {
            assert!(!is_missing(other), "{other}");
        }
    }

    #[test]
    fn bare_repositories_count_as_nested() {
        let s = Sandbox::empty();
        let root = &s.root;
        std::fs::write(format!("{root}/.git"), "gitdir: /x").unwrap();
        for part in BARE {
            assert!(variants().iter().all(|fs| fs.nested_repository(root, 1000) == Ok(None)));
            std::fs::create_dir_all(format!("{root}/data/store/{part}")).unwrap();
        }
        for fs in variants() {
            assert_eq!(fs.nested_repository(root, 1000), Ok(Some(format!("{root}/data/store"))));
        }
        let parts = |folder: &str| BARE.map(|n| format!("{folder}{n}\0")).concat();
        assert_eq!(nested_in("/w", &parts("a/b/")).as_deref(), Some("/w/a/b"));
        assert_eq!(nested_in("/w", &parts("")).as_deref(), Some("/w"));
        assert_eq!(nested_in("/w", ".git\0a/HEAD\0b/refs\0b/objects\0"), None);
        assert_eq!(nested_in("/w", "a/b/.git\0").as_deref(), Some("/w/a/b"));
    }

    #[test]
    fn appends_and_reads() {
        let s = Sandbox::empty();
        for (i, fs) in variants().into_iter().enumerate() {
            let folder = format!("{}/new {i}", s.root);
            let file = format!("{folder}/it's");
            assert_eq!(fs.read(&file), Ok(None));
            fs.append(&folder, &file, b"one\n").unwrap();
            fs.append(&folder, &file, b"two\n").unwrap();
            assert_eq!(fs.read(&file), Ok(Some(b"one\ntwo\n".to_vec())));
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn finds_a_program_that_works_in_the_folder() {
        let s = Sandbox::empty();
        let folder = format!("{}/used", s.root);
        std::fs::create_dir_all(&folder).unwrap();
        for fs in variants() {
            assert_eq!(fs.program_inside(&folder), Ok(false));
            let mut child = std::process::Command::new("sleep").arg("30").current_dir(&folder).spawn().unwrap();
            let found = fs.program_inside(&folder);
            let elsewhere = fs.program_inside(&format!("{}/use", s.root));
            child.kill().unwrap();
            child.wait().unwrap();
            assert_eq!((found, elsewhere), (Ok(true), Ok(false)));
        }
    }
}
