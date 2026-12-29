use std::io::{Read, Write};
use std::os::unix::process::CommandExt;
use std::process::{Child, Stdio};
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};

use crate::host::{self, HostCmd};

use super::host_fs::{HostFs, Kind};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    Ok,
    Exit(i32),
    Timeout,
    NotStarted,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GitResult {
    pub outcome: Outcome,
    pub out: String,
    pub err: String,
    pub unreadable: bool,
}

impl GitResult {
    fn new(outcome: Outcome, out: &str, err: &str) -> Self {
        GitResult { outcome, out: out.to_string(), err: err.to_string(), unreadable: false }
    }

    pub fn success(out: &str, err: &str) -> Self {
        Self::new(Outcome::Ok, out, err)
    }

    pub fn exited(code: i32, err: &str) -> Self {
        Self::new(Outcome::Exit(code), "", err)
    }

    pub fn timed_out() -> Self {
        Self::new(Outcome::Timeout, "", "")
    }

    pub fn not_started(reason: &str) -> Self {
        Self::new(Outcome::NotStarted, "", reason)
    }

    pub fn ok(&self) -> bool {
        self.outcome == Outcome::Ok
    }

    pub fn line(&self) -> &str {
        self.out.trim_end_matches(['\r', '\n'])
    }

    pub fn reason(&self) -> String {
        let err = self.err.trim();
        match self.outcome {
            Outcome::Ok => String::new(),
            Outcome::Timeout => "timed out".into(),
            Outcome::NotStarted if err.is_empty() => "git could not be started".into(),
            Outcome::Exit(code) if err.is_empty() => format!("exit {code}"),
            _ => err.to_string(),
        }
    }
}

#[derive(Debug)]
pub enum Ran {
    Done { code: i32, out: Vec<u8>, err: Vec<u8> },
    Timeout,
    NotStarted(String),
}

fn signal(child: &Child, signal: libc::c_int) {
    unsafe {
        libc::kill(-(child.id() as libc::pid_t), signal);
    }
}

fn wait_until(child: &mut Child, deadline: Instant) -> Option<i32> {
    let mut pause = Duration::from_millis(1);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return Some(if status.success() { 0 } else { status.code().filter(|c| *c != 0).unwrap_or(-1) }),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(pause),
            _ => return None,
        }
        pause = (pause * 2).min(Duration::from_millis(50));
    }
}

fn end(child: &mut Child) {
    signal(child, libc::SIGTERM);
    let gone = wait_until(child, Instant::now() + Duration::from_secs(2)).is_some();
    signal(child, libc::SIGKILL);
    if !gone {
        let _ = wait_until(child, Instant::now() + Duration::from_secs(2));
    }
}

pub fn run_bounded(cmd: &HostCmd, input: Option<Vec<u8>>, timeout: Duration) -> Ran {
    let deadline = Instant::now() + timeout;
    let mut c = cmd.command();
    c.stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() }).stdout(Stdio::piped()).stderr(Stdio::piped()).process_group(0);
    let mut child = match c.spawn() {
        Ok(child) => child,
        Err(e) => return Ran::NotStarted(e.to_string()),
    };
    if let (Some(bytes), Some(mut stdin)) = (input, child.stdin.take()) {
        std::thread::spawn(move || {
            let _ = stdin.write_all(&bytes);
        });
    }
    let (tx, rx) = mpsc::channel();
    let pipes: [(bool, Option<Box<dyn Read + Send>>); 2] = [
        (true, child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>)),
        (false, child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>)),
    ];
    for (is_out, pipe) in pipes {
        let tx = tx.clone();
        std::thread::spawn(move || {
            let mut bytes = vec![];
            let read = pipe.map(|mut p| p.read_to_end(&mut bytes).map(|_| ())).unwrap_or(Ok(()));
            let _ = tx.send((is_out, read.map(|_| bytes)));
        });
    }
    drop(tx);
    let (mut out, mut err) = (vec![], vec![]);
    for _ in 0..2 {
        match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            Ok((true, Ok(bytes))) => out = bytes,
            Ok((false, Ok(bytes))) => err = bytes,
            Ok((_, Err(e))) => {
                end(&mut child);
                return Ran::NotStarted(e.to_string());
            }
            Err(_) => {
                end(&mut child);
                return Ran::Timeout;
            }
        }
    }
    match wait_until(&mut child, deadline) {
        Some(code) => Ran::Done { code, out, err },
        None => {
            end(&mut child);
            Ran::Timeout
        }
    }
}

type Hook = Arc<dyn Fn(&str, &[&str]) -> Option<GitResult> + Send + Sync>;

#[derive(Clone, Default)]
pub struct Git {
    pub hook: Option<Hook>,
    pub program: Option<String>,
    pub hooks_path: Option<String>,
    pub fs: HostFs,
}

const OWN_VARS: [(&str, &str); 3] = [("GIT_TERMINAL_PROMPT", "0"), ("GIT_PAGER", "cat"), ("LC_ALL", "C")];
const FOREIGN_VARS: [&str; 6] = ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_NAMESPACE"];
const WRITES: [&str; 14] = ["add", "branch", "checkout", "clone", "commit", "fetch", "init", "merge", "push", "rebase", "reset", "stash", "update-ref", "worktree"];

fn command_index(args: &[&str]) -> usize {
    let mut i = 0;
    while i + 1 < args.len() && args[i] == "-c" {
        i += 2;
    }
    i
}

pub fn command_name<'a>(args: &[&'a str]) -> &'a str {
    args.get(command_index(args)).copied().unwrap_or("")
}

pub fn default_timeout(args: &[&str]) -> Duration {
    let next = args.get(command_index(args) + 1).copied().unwrap_or("");
    Duration::from_secs(match command_name(args) {
        "rev-parse" => 10,
        "status" | "fetch" => 60,
        "checkout" => 120,
        "worktree" if matches!(next, "add" | "remove") => 120,
        _ => 30,
    })
}

pub fn empty_folder(path: &str) -> Result<String, String> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(path).map_err(|e| format!("{path}: {e}"))?;
    let native = HostFs { host: false };
    if native.kind(path)? != Kind::Dir || native.has_entries(path)? {
        return Err(format!("{path} must be an empty folder."));
    }
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).map_err(|e| format!("{path}: {e}"))?;
    Ok(path.to_string())
}

pub fn helper_folder() -> Result<String, String> {
    empty_folder(&crate::settings::data_dir().join("helper-runs").to_string_lossy())
}

impl Git {
    pub fn shared() -> Git {
        Git::default()
    }

    pub fn without_hooks(&self) -> Result<Git, String> {
        if self.hooks_path.is_some() {
            return Ok(self.clone());
        }
        let folder = empty_folder(&crate::settings::data_dir().join("no-hooks").to_string_lossy())?;
        Ok(Git { hooks_path: Some(folder), ..self.clone() })
    }

    pub fn command(&self, dir: &str, args: &[&str]) -> HostCmd {
        let mut cmd = HostCmd::new(&self.program.clone().unwrap_or_else(host::git_binary)).cwd("/");
        cmd = cmd.args(["-C", dir, "-c", "core.quotepath=off", "-c", "core.fsmonitor=false"]);
        if let Some(hooks) = &self.hooks_path {
            cmd = cmd.arg("-c").arg(format!("core.hooksPath={hooks}"));
        }
        cmd = cmd.arg("--no-pager").args(args.iter().copied());
        let inherited = std::env::vars_os().filter_map(|(k, _)| k.into_string().ok()).filter(|k| k.starts_with("GIT_"));
        let mut unset: Vec<String> = FOREIGN_VARS.iter().map(|k| k.to_string()).chain(inherited).filter(|k| OWN_VARS.iter().all(|(own, _)| own != k)).collect();
        unset.push("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS".into());
        unset.sort();
        unset.dedup();
        let read_only = !WRITES.contains(&command_name(args));
        for key in unset.iter().filter(|k| !(read_only && *k == "GIT_OPTIONAL_LOCKS")) {
            cmd = cmd.unset(key);
        }
        for (key, value) in OWN_VARS {
            cmd = cmd.env(key, value);
        }
        if read_only {
            cmd = cmd.env("GIT_OPTIONAL_LOCKS", "0");
        }
        cmd
    }

    pub fn run(&self, dir: &str, args: &[&str]) -> GitResult {
        self.run_within(dir, args, default_timeout(args))
    }

    pub fn run_within(&self, dir: &str, args: &[&str], timeout: Duration) -> GitResult {
        if let Some(canned) = self.hook.as_ref().and_then(|h| h(dir, args)) {
            return canned;
        }
        match run_bounded(&self.command(dir, args), None, timeout) {
            Ran::Timeout => GitResult::timed_out(),
            Ran::NotStarted(reason) => GitResult::not_started(&reason),
            Ran::Done { code, out, err } => {
                let unreadable = std::str::from_utf8(&out).is_err();
                let outcome = if code == 0 { Outcome::Ok } else { Outcome::Exit(code) };
                GitResult { outcome, out: String::from_utf8_lossy(&out).to_string(), err: String::from_utf8_lossy(&err).to_string(), unreadable }
            }
        }
    }

    pub fn ask(&self, dir: &str, args: &[&str]) -> Result<String, String> {
        let r = self.run(dir, args);
        if r.ok() {
            return Ok(r.out.trim().to_string());
        }
        Err(format!("git {} failed: {}", command_name(args), r.reason()))
    }
}

#[cfg(test)]
mod tests {
    use super::super::worktree_sandbox::Sandbox;
    use super::*;

    #[test]
    fn tells_failures_apart() {
        let s = Sandbox::empty();
        let git = Git::shared();
        assert!(matches!(git.run(&s.root, &["rev-parse", "HEAD"]).outcome, Outcome::Exit(_)));
        let missing = Git { program: Some(format!("{}/nothing", s.root)), ..Git::default() };
        assert_eq!(missing.run(&s.root, &["status"]).outcome, Outcome::NotStarted);
        let started = Instant::now();
        let slow = git.run_within(&s.root, &["-c", "alias.nap=!sleep 20", "nap"], Duration::from_millis(400));
        assert_eq!((slow.outcome, slow.reason().as_str()), (Outcome::Timeout, "timed out"));
        assert!(started.elapsed() < Duration::from_secs(8));
    }

    #[test]
    fn long_output_on_both_pipes_does_not_hang() {
        let cmd = HostCmd::new("sh").args(["-c", "i=0; while [ $i -lt 20000 ]; do echo out-line-$i; echo err-line-$i >&2; i=$((i+1)); done; exit 3"]);
        let Ran::Done { code, out, err } = run_bounded(&cmd, None, Duration::from_secs(60)) else {
            panic!("no answer");
        };
        assert_eq!(code, 3);
        assert!(out.len() > 200_000 && err.len() > 200_000);
    }

    #[test]
    fn input_reaches_the_program() {
        let Ran::Done { code, out, .. } = run_bounded(&HostCmd::new("cat"), Some(b"text".to_vec()), Duration::from_secs(10)) else {
            panic!("no answer");
        };
        assert_eq!((code, out.as_slice()), (0, b"text".as_slice()));
    }

    #[test]
    fn limits_by_command() {
        assert_eq!(default_timeout(&["-c", "a=b", "worktree", "remove", "x"]).as_secs(), 120);
        assert_eq!(default_timeout(&["checkout"]).as_secs(), 120);
        assert_eq!(default_timeout(&["fetch"]).as_secs(), 60);
        assert_eq!(default_timeout(&["status"]).as_secs(), 60);
        assert_eq!(default_timeout(&["rev-parse"]).as_secs(), 10);
        assert_eq!(default_timeout(&["worktree", "list"]).as_secs(), 30);
    }

    #[test]
    fn only_reads_skip_optional_locks() {
        let git = Git::shared();
        let locks = |args: &[&str]| git.command("/", args).env.iter().any(|(k, v)| k == "GIT_OPTIONAL_LOCKS" && v == "0");
        assert!(locks(&["status"]));
        assert!(!locks(&["-c", "a=b", "worktree", "remove"]));
        let cmd = git.command("/r", &["status"]);
        for key in FOREIGN_VARS {
            assert!(cmd.unset.iter().any(|k| k == key));
        }
        assert!(cmd.env.iter().all(|(k, _)| !cmd.unset.contains(k)));
    }

    #[test]
    fn hook_folder_must_be_empty_and_real() {
        let s = Sandbox::empty();
        let folder = format!("{}/hooks", s.root);
        assert_eq!(empty_folder(&folder), Ok(folder.clone()));
        let link = format!("{}/link", s.root);
        std::os::unix::fs::symlink(&folder, &link).unwrap();
        assert!(empty_folder(&link).is_err());
        std::fs::write(format!("{folder}/post-checkout"), "x").unwrap();
        assert!(empty_folder(&folder).is_err());
    }
}
