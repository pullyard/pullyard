use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::brand;
use crate::claude::endpoint::AgentEndpoint;
use crate::git_accounts::GitAccount;
use crate::sidebar_layout::SidebarLayout;

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ClaudeProfile {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub config_dir: Option<String>,
    #[serde(default)]
    pub email: Option<String>,
    #[serde(default)]
    pub plan: Option<String>,
    #[serde(default)]
    pub owner: Option<String>,
    #[serde(default)]
    pub endpoint: Option<AgentEndpoint>,
}

impl ClaudeProfile {
    pub fn is_default(&self) -> bool {
        self.config_dir.is_none()
    }

    pub fn initial(&self) -> String {
        let base = if self.label.is_empty() { self.email.clone().unwrap_or_else(|| "C".into()) } else { self.label.clone() };
        base.chars().next().map(|c| c.to_uppercase().collect()).unwrap_or_else(|| "C".into())
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct LastAccount {
    pub login: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub avatar_url: Option<String>,
    pub fingerprint: String,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(default)]
pub struct Settings {
    pub poll_interval: f64,
    pub oauth_client_id: String,
    pub oauth_client_ids: HashMap<String, String>,
    pub login_provider: String,
    pub theme_style: String,
    pub appearance: String,
    pub link_browser: String,
    pub update_auto_check: bool,
    pub update_last_check: Option<i64>,
    pub update_skipped: Option<String>,
    pub update_announced: Option<String>,
    pub claude_model: String,
    pub claude_effort: String,
    pub claude_mode: String,
    pub claude_idle_minutes: i64,
    pub claude_remember_composer: bool,
    pub claude_ui: String,
    pub claude_target: String,
    pub claude_launch_mode: String,
    pub agent_fix_isolated_worktree: bool,
    pub agent_session_budget: f64,
    pub claude_profiles: Vec<ClaudeProfile>,
    pub claude_active_profile: String,
    pub claude_active_by_owner: HashMap<String, String>,
    pub local_repo_paths: HashMap<String, String>,
    pub run_in_background: bool,
    pub notify_review_requests: bool,
    pub diagnostics_enabled: bool,
    pub last_account: Option<LastAccount>,
    pub git_accounts: Vec<GitAccount>,
    pub git_active_account: Option<String>,
    pub window_width: i32,
    pub window_height: i32,
    pub window_maximized: bool,
    pub stack_view: String,
    pub stack_support_asked: bool,
    pub text_zoom: f64,
    pub jira_site: String,
    pub jira_email: String,
    pub jira_name: Option<String>,
    pub jira_has_token: bool,
    pub jira_links: HashMap<String, Vec<String>>,
    pub jira_hidden: HashMap<String, Vec<String>>,
    pub jira_connections: Vec<crate::jira::JiraConnection>,
    pub jira_connections_saved: bool,
    pub jira_overrides_org: HashMap<String, String>,
    pub jira_overrides_repo: HashMap<String, String>,
    pub jira_learned: HashMap<String, String>,
    pub jira_follow_up_dismissed: Vec<String>,
    pub jira_board: crate::jira::BoardPrefs,
    pub jira_implement: crate::jira::ImplementPrefs,
    pub agents_use_worktree: bool,
    pub agents_auto_send_now: bool,
    pub agents_notify: bool,
    pub agents_open_in: String,
    pub notify_ci_failed: bool,
    pub notify_review_decision: bool,
    pub notify_agent_input: Option<bool>,
    pub notify_agent_finished: Option<bool>,
    pub notify_recent: Vec<String>,
    pub inspector_width: Option<i32>,
    pub diff_wrap: bool,
    pub diff_split: bool,
    pub nav_section: String,
    pub nav_route: Option<String>,
    pub list_state: HashMap<String, String>,
    pub list_sort: HashMap<String, String>,
    pub files_show_list: bool,
    pub sidebar_width: i32,
    pub clipboard_watch: bool,
    pub recent_routes: Vec<String>,
    pub welcome_tour_seen: bool,
    pub checklist_dismissed: bool,
    pub issues_collapsed: bool,
    pub sidebar: SidebarLayout,
    pub sidebar_rail: bool,
    pub queue_seen: HashMap<String, i64>,
    pub queue_snoozed: HashMap<String, i64>,
    pub agents_account_filter: Option<String>,
    #[serde(deserialize_with = "crate::all_prs::read_states")]
    pub all_prs: HashMap<String, crate::all_prs::AllPrsState>,
    pub notify_ready_to_merge: bool,
    pub notify_merged: bool,
    pub conversation_newest_first: bool,
    pub conversation_hide_bots: bool,
    pub whats_new_version: Option<String>,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            poll_interval: 30.0,
            oauth_client_id: String::new(),
            oauth_client_ids: HashMap::new(),
            login_provider: "github".into(),
            theme_style: "pullyard".into(),
            appearance: "auto".into(),
            link_browser: "system".into(),
            update_auto_check: true,
            update_last_check: None,
            update_skipped: None,
            update_announced: None,
            claude_model: String::new(),
            claude_effort: String::new(),
            claude_mode: "default".into(),
            claude_idle_minutes: 15,
            claude_remember_composer: false,
            claude_ui: "chat".into(),
            claude_target: "app".into(),
            claude_launch_mode: "default".into(),
            agent_fix_isolated_worktree: true,
            agent_session_budget: 0.0,
            claude_profiles: Vec::new(),
            claude_active_profile: "default".into(),
            claude_active_by_owner: HashMap::new(),
            local_repo_paths: HashMap::new(),
            run_in_background: false,
            notify_review_requests: true,
            diagnostics_enabled: false,
            last_account: None,
            git_accounts: Vec::new(),
            git_active_account: None,
            window_width: 1380,
            window_height: 860,
            window_maximized: false,
            stack_view: "list".into(),
            stack_support_asked: false,
            text_zoom: 1.0,
            jira_site: String::new(),
            jira_email: String::new(),
            jira_name: None,
            jira_has_token: false,
            jira_links: HashMap::new(),
            jira_hidden: HashMap::new(),
            jira_connections: Vec::new(),
            jira_connections_saved: false,
            jira_overrides_org: HashMap::new(),
            jira_overrides_repo: HashMap::new(),
            jira_learned: HashMap::new(),
            jira_follow_up_dismissed: Vec::new(),
            jira_board: Default::default(),
            jira_implement: Default::default(),
            agents_use_worktree: true,
            agents_auto_send_now: false,
            agents_notify: true,
            agents_open_in: String::new(),
            notify_ci_failed: true,
            notify_review_decision: true,
            notify_agent_input: None,
            notify_agent_finished: None,
            notify_recent: Vec::new(),
            inspector_width: None,
            diff_wrap: true,
            diff_split: false,
            nav_section: String::new(),
            nav_route: None,
            list_state: HashMap::new(),
            list_sort: HashMap::new(),
            files_show_list: true,
            sidebar_width: 0,
            clipboard_watch: true,
            recent_routes: Vec::new(),
            welcome_tour_seen: false,
            checklist_dismissed: false,
            issues_collapsed: true,
            sidebar: SidebarLayout::default(),
            sidebar_rail: false,
            queue_seen: HashMap::new(),
            queue_snoozed: HashMap::new(),
            agents_account_filter: None,
            all_prs: HashMap::new(),
            notify_ready_to_merge: true,
            notify_merged: true,
            conversation_newest_first: true,
            conversation_hide_bots: false,
            whats_new_version: None,
        }
    }
}

thread_local! {
    static EXISTED: Cell<bool> = const { Cell::new(false) };
    static SETTINGS: RefCell<Settings> = RefCell::new(if cfg!(test) { Settings::default() } else { load() });
}

pub fn config_dir() -> PathBuf {
    gtk::glib::user_config_dir().join(brand::BIN_NAME)
}

pub fn data_dir() -> PathBuf {
    gtk::glib::user_data_dir().join(brand::BIN_NAME)
}

pub fn cache_dir() -> PathBuf {
    gtk::glib::user_cache_dir().join(brand::BIN_NAME)
}

fn path() -> PathBuf {
    config_dir().join("settings.json")
}

fn load() -> Settings {
    let Ok(data) = std::fs::read(path()) else {
        return Settings::default();
    };
    EXISTED.set(true);
    match serde_json::from_slice::<Settings>(&data) {
        Ok(settings) => settings,
        Err(_) => {
            let _ = std::fs::rename(path(), config_dir().join("settings.json.corrupt"));
            Settings::default()
        }
    }
}

fn save(s: &Settings) {
    if cfg!(test) {
        return;
    }
    let dir = config_dir();
    let _ = std::fs::create_dir_all(&dir);
    if let Ok(data) = serde_json::to_vec_pretty(s) {
        let tmp = dir.join("settings.json.tmp");
        let written = std::fs::File::create(&tmp).and_then(|mut f| {
            std::io::Write::write_all(&mut f, &data)?;
            f.sync_all()
        });
        if written.is_ok() {
            let _ = std::fs::rename(&tmp, path());
        }
    }
}

pub fn read<T>(f: impl FnOnce(&Settings) -> T) -> T {
    SETTINGS.with(|s| f(&s.borrow()))
}

pub fn existed() -> bool {
    read(|_| EXISTED.get())
}

pub fn preview(f: impl FnOnce(&mut Settings)) {
    SETTINGS.with(|s| f(&mut s.borrow_mut()));
}

pub fn update(f: impl FnOnce(&mut Settings)) {
    SETTINGS.with(|s| {
        let mut s = s.borrow_mut();
        f(&mut s);
        save(&s);
    });
}

pub fn refresh_interval() -> f64 {
    read(|s| s.poll_interval).max(15.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn board_and_sidebar_choices_survive_a_restart() {
        let mut s = Settings { sidebar_rail: true, ..Default::default() };
        s.jira_board.tab = "backlog".into();
        s.jira_board.selected.insert("c-1".into(), 7);
        s.sidebar.rename("prs/mine", "My work", "Created by me");
        let back: Settings = serde_json::from_slice(&serde_json::to_vec_pretty(&s).unwrap()).unwrap();
        assert!(back.sidebar_rail);
        assert_eq!(back.jira_board, s.jira_board);
        assert_eq!(back.sidebar, s.sidebar);
    }

    #[test]
    fn settings_of_an_older_version_and_a_broken_sidebar_still_load() {
        let old: Settings = serde_json::from_str(r#"{"theme_style": "system", "issues_collapsed": false}"#).unwrap();
        assert_eq!(old.theme_style, "system");
        assert!(!old.issues_collapsed && !old.sidebar_rail && !old.sidebar.is_customised());
        assert!(serde_json::from_str::<Settings>("{}").unwrap().issues_collapsed);
        let broken: Settings = serde_json::from_str(r#"{"theme_style": "system", "sidebar": 3}"#).unwrap();
        assert_eq!(broken.theme_style, "system");
        assert!(!broken.sidebar.is_customised());
    }
}
