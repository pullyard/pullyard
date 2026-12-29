use std::sync::Arc;

use super::git_runner::{Git, GitResult};

pub struct Sandbox {
    pub root: String,
}

impl Sandbox {
    pub fn empty() -> Sandbox {
        let root = std::env::temp_dir().join(format!("wts-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&root).unwrap();
        Sandbox { root: std::fs::canonicalize(&root).unwrap().to_string_lossy().to_string() }
    }

    pub fn new() -> Sandbox {
        let s = Self::empty();
        let origin = s.origin();
        std::fs::create_dir_all(format!("{origin}/sub")).unwrap();
        std::fs::create_dir_all(format!("{}/work", s.root)).unwrap();
        g(&origin, &["init", "--quiet", "-b", "main"]);
        std::fs::write(format!("{origin}/sub/s.txt"), "s").unwrap();
        std::fs::write(format!("{origin}/.gitignore"), ".env\nnode_modules/\ndata/\n").unwrap();
        g(&origin, &["add", "."]);
        commit(&origin, "a.txt", "a", "base");
        g(&origin, &["checkout", "--quiet", "-b", "feature"]);
        commit(&origin, "b.txt", "b", "pr");
        g(&origin, &["update-ref", "refs/pull/7/head", "feature"]);
        g(&origin, &["checkout", "--quiet", "main"]);
        g(&s.root, &["clone", "--quiet", &origin, &s.clone_dir()]);
        s
    }

    pub fn origin(&self) -> String {
        format!("{}/o/r", self.root)
    }

    pub fn clone_dir(&self) -> String {
        format!("{}/work/r", self.root)
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

pub fn try_g(dir: &str, args: &[&str]) -> Result<String, String> {
    let mut full = vec!["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"];
    full.extend_from_slice(args);
    let r = Git::shared().run(dir, &full);
    if r.ok() { Ok(r.line().to_string()) } else { Err(format!("git {}: {}", args.join(" "), r.reason())) }
}

pub fn g(dir: &str, args: &[&str]) -> String {
    try_g(dir, args).unwrap()
}

pub fn commit(dir: &str, file: &str, text: &str, message: &str) {
    std::fs::write(format!("{dir}/{file}"), text).unwrap();
    g(dir, &["add", "-f", "--", file]);
    g(dir, &["commit", "--quiet", "-m", message]);
}

pub fn has_branch(dir: &str, branch: &str) -> bool {
    super::session_worktree::ref_sha(&Git::shared(), dir, &format!("refs/heads/{branch}")).unwrap().is_some()
}

pub fn failing(hook: impl Fn(&[&str]) -> Option<GitResult> + Send + Sync + 'static) -> Git {
    Git { hook: Some(Arc::new(move |_, a| hook(a))), ..Git::default() }
}

pub fn script(path: &str, body: &str) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(std::path::Path::new(path).parent().unwrap()).unwrap();
    std::fs::write(path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}
