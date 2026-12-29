use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::process::{ChildStdin, Stdio};
use std::rc::{Rc, Weak};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use base64::Engine;
use serde_json::{json, Map, Value};

use super::{accounts, payload, send_now, session_cost, sessions, ship, usage_ledger, ClaudeMode};
use crate::host;
use crate::signal::Signal;

pub struct ChatText {
    pub id: String,
    pub text: RefCell<String>,
    pub finalized: Cell<bool>,
}

#[derive(Clone)]
pub struct PermissionSuggestion {
    pub raw: Value,
    pub label: String,
}

pub struct PermissionRequest {
    pub id: String,
    pub tool_name: String,
    pub input: Map<String, Value>,
    pub description: Option<String>,
    pub blocked_path: Option<String>,
    pub suggestions: Vec<PermissionSuggestion>,
    pub tool_use_id: Option<String>,
    pub resolved: Cell<bool>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ToolStatus {
    Running,
    Done,
    Error,
    Denied,
}

pub struct ToolCall {
    pub id: String,
    pub name: String,
    pub input: RefCell<Map<String, Value>>,
    pub partial_input: RefCell<String>,
    pub status: Cell<ToolStatus>,
    pub result_text: RefCell<Option<String>>,
    pub structured: RefCell<Option<Map<String, Value>>>,
    pub permission: RefCell<Option<Rc<PermissionRequest>>>,
    pub parent: RefCell<Option<String>>,
    pub started_at: Cell<Option<Instant>>,
    pub finished_at: Cell<Option<Instant>>,
    pub task_id: RefCell<Option<String>>,
    pub backgrounded: Cell<bool>,
    pub task_status: RefCell<Option<String>>,
    pub task_summary: RefCell<Option<String>>,
    pub task_tokens: Cell<Option<i64>>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum TaskState {
    Running,
    Stopping,
    Done,
    Failed,
    Stopped,
}

pub const TASK_TOOLS: [&str; 3] = ["Bash", "Agent", "Task"];

impl ToolCall {
    pub(crate) fn new(id: &str, name: &str) -> Rc<Self> {
        Rc::new(ToolCall {
            id: id.into(),
            name: name.into(),
            input: RefCell::new(Map::new()),
            partial_input: RefCell::new(String::new()),
            status: Cell::new(ToolStatus::Running),
            result_text: RefCell::new(None),
            structured: RefCell::new(None),
            permission: RefCell::new(None),
            parent: RefCell::new(None),
            started_at: Cell::new(None),
            finished_at: Cell::new(None),
            task_id: RefCell::new(None),
            backgrounded: Cell::new(false),
            task_status: RefCell::new(None),
            task_summary: RefCell::new(None),
            task_tokens: Cell::new(None),
        })
    }

    pub fn is_task(&self) -> bool {
        self.parent.borrow().is_none() && TASK_TOOLS.contains(&self.name.as_str())
    }

    pub fn task_state(&self) -> TaskState {
        let from_status = match self.status.get() {
            ToolStatus::Running => TaskState::Running,
            ToolStatus::Done => TaskState::Done,
            ToolStatus::Error => TaskState::Failed,
            ToolStatus::Denied => TaskState::Stopped,
        };
        let status = self.task_status.borrow().clone();
        if !self.backgrounded.get() && status.is_none() {
            return from_status;
        }
        match status.as_deref() {
            None | Some("running") | Some("pending") => {
                if self.backgrounded.get() {
                    TaskState::Running
                } else {
                    from_status
                }
            }
            Some("stopping") => TaskState::Stopping,
            Some("completed") => TaskState::Done,
            Some("failed") => TaskState::Failed,
            Some(_) => TaskState::Stopped,
        }
    }

    pub fn string(&self, key: &str) -> Option<String> {
        self.input.borrow().get(key).and_then(|v| v.as_str()).map(|s| s.to_string())
    }

    pub fn can_stop(&self) -> bool {
        TASK_TOOLS.contains(&self.name.as_str()) && self.task_state() == TaskState::Running && (self.task_id.borrow().is_some() || self.status.get() == ToolStatus::Running)
    }

    pub fn command_hint(&self) -> Option<String> {
        if self.name != "Bash" || self.string("description").filter(|d| !d.is_empty()).is_none() {
            return None;
        }
        self.string("command")?.lines().next().map(|l| l.trim().to_string()).filter(|l| !l.is_empty())
    }
}

#[derive(Clone)]
pub struct ChatImage {
    pub data: Vec<u8>,
    pub media_type: String,
}

#[derive(Clone)]
pub enum ChatItem {
    User { id: String, text: String, images: Vec<ChatImage> },
    Text(Rc<ChatText>),
    Thinking(Rc<ChatText>),
    Tool(Rc<ToolCall>),
    Notice { id: String, text: String, is_error: bool },
}

impl ChatItem {
    pub fn id(&self) -> String {
        match self {
            ChatItem::User { id, .. } => format!("u{id}"),
            ChatItem::Text(t) => format!("t{}", t.id),
            ChatItem::Thinking(t) => format!("k{}", t.id),
            ChatItem::Tool(c) => format!("c{}", c.id),
            ChatItem::Notice { id, .. } => format!("n{id}"),
        }
    }
}

#[derive(Clone)]
pub struct ModelOption {
    pub value: String,
    pub display_name: String,
    pub description: String,
    pub efforts: Vec<String>,
}

#[derive(Clone)]
pub struct ContextCategory {
    pub name: String,
    pub tokens: i64,
    pub color: String,
    pub kind: String,
}

#[derive(Clone)]
pub struct ContextUsage {
    pub total: i64,
    pub max: i64,
    pub percentage: i64,
    pub auto_compact_threshold: Option<i64>,
    pub auto_compact_enabled: bool,
    pub categories: Vec<ContextCategory>,
}

#[derive(Clone)]
pub struct RateWindow {
    pub key: String,
    pub utilization: f64,
    pub resets_at: Option<chrono::DateTime<chrono::Utc>>,
}

#[derive(Default, Clone)]
pub struct UsageStore {
    pub windows: Vec<RateWindow>,
    pub subscription: Option<String>,
    pub overage_note: Option<String>,
    pub updated_at: Option<chrono::DateTime<chrono::Utc>>,
}

thread_local! {
    pub static USAGE: RefCell<std::collections::HashMap<String, UsageStore>> = RefCell::new(std::collections::HashMap::new());
}

pub fn usage_key(config_dir: Option<&str>) -> String {
    config_dir.unwrap_or("default").to_string()
}

pub fn usage_for(config_dir: Option<&str>) -> UsageStore {
    USAGE.with(|u| u.borrow().get(&usage_key(config_dir)).cloned().unwrap_or_default())
}

#[derive(Clone)]
pub struct Command {
    pub name: String,
    pub description: String,
}

#[derive(Clone, Debug)]
pub enum Event {
    Appended,
    Updated(String),
    Reset,
    State,
}

enum Incoming {
    Values(Vec<Value>),
    Stderr(String),
    Exit(i32),
}

enum Raw {
    Value(Value),
    Exit(i32),
}

const BATCH_WINDOW: Duration = Duration::from_millis(50);
const MAX_ITEMS: usize = 2000;
const NEW_TURN_WAIT: Duration = Duration::from_secs(20);

type Timer = Box<dyn Fn(Duration, Box<dyn FnOnce()>)>;
const UNDELIVERED: &str = "Message wasn’t delivered — the Claude process isn’t responding. Reconnect and send it again.";

struct QueuedPrompt {
    id: String,
    text: String,
    images: Vec<ChatImage>,
}

fn auto_send_now() -> bool {
    crate::settings::read(|s| s.agents_auto_send_now)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Setting {
    Model,
    PermissionMode,
    Effort,
}

impl Setting {
    fn label(&self) -> &'static str {
        match self {
            Setting::Model => "model",
            Setting::PermissionMode => "permission mode",
            Setting::Effort => "effort",
        }
    }
}

struct Rollback {
    setting: Setting,
    previous: String,
}
const EXIT_DRAIN_WAIT: Duration = Duration::from_secs(2);

fn parse_line(buf: &[u8]) -> Option<Value> {
    let line = String::from_utf8_lossy(buf);
    let line = line.trim_end();
    if line.is_empty() {
        return None;
    }
    serde_json::from_str::<Value>(line).ok()
}

fn flush<F: FnMut(Incoming) -> bool>(batch: &mut Vec<Value>, emit: &mut F) -> bool {
    batch.is_empty() || emit(Incoming::Values(std::mem::take(batch)))
}

fn pump(raw: mpsc::Receiver<Raw>, window: Duration, mut emit: impl FnMut(Incoming) -> bool) {
    let mut batch: Vec<Value> = Vec::new();
    let mut deadline: Option<Instant> = None;
    loop {
        let next = match deadline {
            None => raw.recv().map_err(|_| mpsc::RecvTimeoutError::Disconnected),
            Some(d) => raw.recv_timeout(d.saturating_duration_since(Instant::now())),
        };
        match next {
            Ok(Raw::Value(v)) => {
                if batch.is_empty() {
                    deadline = Some(Instant::now() + window);
                }
                batch.push(v);
                if deadline.is_some_and(|d| Instant::now() >= d) {
                    deadline = None;
                    if !flush(&mut batch, &mut emit) {
                        return;
                    }
                }
            }
            Ok(Raw::Exit(code)) => {
                if flush(&mut batch, &mut emit) {
                    emit(Incoming::Exit(code));
                }
                return;
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                deadline = None;
                if !flush(&mut batch, &mut emit) {
                    return;
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                flush(&mut batch, &mut emit);
                return;
            }
        }
    }
}

struct Launch {
    resume: Option<String>,
    fork: bool,
    model: Option<String>,
    effort: Option<String>,
    prompt: Option<String>,
}

fn preferred_mode() -> String {
    ClaudeMode::from_key(&crate::settings::read(|s| s.claude_mode.clone())).unwrap_or(ClaudeMode::Standard).key().to_string()
}

fn launch_args(resume: Option<&str>, fork: bool, model: Option<&str>, effort: Option<&str>, mode: Option<&str>) -> Vec<String> {
    let mut args = vec!["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--permission-prompts", "host", "--permission-prompt-tool", "stdio"];
    for (name, value) in [("--model", model), ("--effort", effort), ("--permission-mode", mode), ("--resume", resume)] {
        if let Some(value) = value {
            args.extend([name, value]);
        }
    }
    if fork && resume.is_some() {
        args.push("--fork-session");
    }
    args.into_iter().map(str::to_string).collect()
}

pub struct ChatSession {
    pub folder: String,
    pub config_dir: Option<String>,
    pub session_id: RefCell<Option<String>>,
    pub items: RefCell<Vec<ChatItem>>,
    pub running: Cell<bool>,
    pub busy: Cell<bool>,
    pub status: RefCell<Option<String>>,
    pub model: RefCell<String>,
    pub model_value: RefCell<String>,
    pub permission_mode: RefCell<String>,
    pub effort: RefCell<String>,
    pub models: RefCell<Vec<ModelOption>>,
    pub commands: RefCell<Vec<Command>>,
    pub pending: RefCell<Vec<Rc<PermissionRequest>>>,
    pub total_cost: Cell<f64>,
    pub budget_paused: Cell<bool>,
    cost_base: Cell<f64>,
    budget_allowance: Cell<f64>,
    held: RefCell<Vec<QueuedPrompt>>,
    budget_source: Cell<fn() -> f64>,
    pub context_percent: Cell<Option<i64>>,
    pub context: RefCell<Option<ContextUsage>>,
    pub last_error: RefCell<Option<String>>,
    pub turn_started: Cell<Option<Instant>>,
    pub sleeping: Cell<bool>,
    pub last_activity: Cell<Instant>,
    pub memory_bytes: Cell<i64>,
    pub created_pr: RefCell<Option<String>>,
    pub draft: RefCell<Option<String>>,
    pub draft_images: RefCell<Vec<ChatImage>>,
    pub expanded: RefCell<HashMap<String, bool>>,
    pid: Cell<u32>,
    stdin: RefCell<Option<ChildStdin>>,
    stderr_tail: RefCell<String>,
    tools: RefCell<HashMap<String, Rc<ToolCall>>>,
    stream_texts: RefCell<HashMap<String, Rc<ChatText>>>,
    tool_streams: RefCell<HashMap<String, String>>,
    message_texts: RefCell<HashMap<String, Vec<Rc<ChatText>>>>,
    queued: RefCell<Vec<QueuedPrompt>>,
    me: Weak<ChatSession>,
    injected: Cell<u32>,
    settling: Cell<bool>,
    settle_turn: Cell<u64>,
    timer: RefCell<Option<Timer>>,
    auto_send_now: Cell<fn() -> bool>,
    rollbacks: RefCell<HashMap<String, Rollback>>,
    pub(crate) transport: RefCell<Option<Box<dyn Fn(&Value) -> bool>>>,
    request_counter: Cell<u64>,
    intentional_stop: Cell<bool>,
    generation: Cell<u64>,
    mode_chosen: Cell<bool>,
    finding_mode: Cell<bool>,
    waiting: RefCell<Option<Launch>>,
    preferred_mode: Cell<fn() -> String>,
    #[cfg(test)]
    launched: RefCell<Option<Box<dyn Fn(Vec<String>)>>>,
    pub on_session_id: RefCell<Option<Rc<dyn Fn(String)>>>,
    pub on_turn_finished: RefCell<Option<Rc<dyn Fn()>>>,
    pub on_attention: RefCell<Option<Rc<dyn Fn()>>>,
    pub changed: Signal<Event>,
}

fn s(v: &Value, k: &str) -> Option<String> {
    v.get(k).and_then(|x| x.as_str()).map(|x| x.to_string())
}

fn decode_entities(s: &str) -> String {
    s.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&#39;", "'").replace("&amp;", "&")
}

fn xml_tag(text: &str, name: &str) -> Option<String> {
    let re = regex::Regex::new(&format!(r"(?s)<{name}>(.*?)</{name}>")).ok()?;
    let inner = re.captures(text)?.get(1)?.as_str();
    Some(decode_entities(inner).trim().to_string())
}

fn user_message(text: &str, images: &[ChatImage]) -> Value {
    let mut content: Vec<Value> = images
        .iter()
        .map(|i| json!({ "type": "image", "source": { "type": "base64", "media_type": i.media_type, "data": base64::engine::general_purpose::STANDARD.encode(&i.data) } }))
        .collect();
    if !text.is_empty() {
        content.push(json!({ "type": "text", "text": text }));
    }
    json!({ "type": "user", "message": { "role": "user", "content": content } })
}

pub fn clean_user_text(raw: &str) -> String {
    let mut text = raw.to_string();
    if let Ok(re) = regex::Regex::new(r"(?s)<system-reminder>.*?</system-reminder>") {
        text = re.replace_all(&text, "").to_string();
    }
    if let Ok(re) = regex::Regex::new(r"</?pasted_content[^>]*>") {
        text = re.replace_all(&text, "").to_string();
    }
    send_now::strip(&text).trim().to_string()
}

pub fn is_hidden_prompt(text: &str) -> bool {
    text.is_empty() || text.starts_with("<command-name>") || text.starts_with("<local-command") || text.starts_with("<command-message>") || text.starts_with("Caveat:")
}

pub fn task_notification_item(id: &str, text: &str) -> ChatItem {
    let status = xml_tag(text, "status").unwrap_or_default();
    let summary = xml_tag(text, "summary").unwrap_or_default();
    let nonzero_exit = regex::Regex::new(r"exit code [1-9]").map(|re| re.is_match(&summary)).unwrap_or(false);
    let failed = status == "failed" || nonzero_exit;
    let verb = match status.as_str() {
        "completed" => if failed { "failed".to_string() } else { "finished".to_string() },
        "failed" => "failed".to_string(),
        "killed" | "stopped" => "stopped".to_string(),
        "" => "updated".to_string(),
        other => other.to_string(),
    };
    let mut subject = summary.clone();
    if let (Some(open), Some(close)) = (summary.find('"'), summary.rfind('"')) {
        if open < close {
            subject = summary[open + 1..close].to_string();
        }
    }
    subject = subject.split_whitespace().collect::<Vec<_>>().join(" ");
    if subject.chars().count() > 60 {
        subject = format!("{}…", subject.chars().take(59).collect::<String>());
    }
    let label = if summary.starts_with("Agent") { "Agent" } else { "Background task" };
    let text = if subject.is_empty() { format!("{label} {verb}") } else { format!("{label} {verb} · {subject}") };
    ChatItem::Notice { id: id.to_string(), text, is_error: failed }
}

pub fn history_user_item(id: &str, raw: &str) -> Option<ChatItem> {
    let text = clean_user_text(raw);
    if text.starts_with("<task-notification>") {
        return Some(task_notification_item(id, &text));
    }
    if text.starts_with("[Request interrupted by user") {
        return Some(ChatItem::Notice { id: id.to_string(), text: "Interrupted".into(), is_error: false });
    }
    if is_hidden_prompt(&text) {
        return None;
    }
    Some(ChatItem::User { id: id.to_string(), text, images: vec![] })
}

pub fn result_text(content: Option<&Value>) -> Option<String> {
    let c = content?;
    if let Some(t) = c.as_str() {
        return Some(t.to_string());
    }
    let arr = c.as_array()?;
    Some(arr.iter().filter_map(|b| if b.get("type").and_then(|t| t.as_str()) == Some("text") { b.get("text").and_then(|t| t.as_str()) } else { None }).collect::<Vec<_>>().join("\n"))
}

impl ChatSession {
    pub fn new(folder: &str, config_dir: Option<String>) -> Rc<Self> {
        Rc::new_cyclic(|me| ChatSession {
            folder: folder.to_string(),
            config_dir,
            session_id: RefCell::new(None),
            items: RefCell::new(vec![]),
            running: Cell::new(false),
            busy: Cell::new(false),
            status: RefCell::new(None),
            model: RefCell::new(String::new()),
            model_value: RefCell::new("default".into()),
            permission_mode: RefCell::new("default".into()),
            effort: RefCell::new(String::new()),
            models: RefCell::new(vec![]),
            commands: RefCell::new(vec![]),
            pending: RefCell::new(vec![]),
            total_cost: Cell::new(0.0),
            budget_paused: Cell::new(false),
            cost_base: Cell::new(0.0),
            budget_allowance: Cell::new(0.0),
            held: RefCell::new(vec![]),
            budget_source: Cell::new(session_cost::budget),
            context_percent: Cell::new(None),
            context: RefCell::new(None),
            last_error: RefCell::new(None),
            turn_started: Cell::new(None),
            sleeping: Cell::new(false),
            last_activity: Cell::new(Instant::now()),
            memory_bytes: Cell::new(0),
            created_pr: RefCell::new(None),
            draft: RefCell::new(None),
            draft_images: RefCell::new(vec![]),
            expanded: RefCell::new(HashMap::new()),
            pid: Cell::new(0),
            stdin: RefCell::new(None),
            stderr_tail: RefCell::new(String::new()),
            tools: RefCell::new(HashMap::new()),
            stream_texts: RefCell::new(HashMap::new()),
            tool_streams: RefCell::new(HashMap::new()),
            message_texts: RefCell::new(HashMap::new()),
            queued: RefCell::new(vec![]),
            me: me.clone(),
            injected: Cell::new(0),
            settling: Cell::new(false),
            settle_turn: Cell::new(0),
            timer: RefCell::new(None),
            auto_send_now: Cell::new(auto_send_now),
            rollbacks: RefCell::new(HashMap::new()),
            transport: RefCell::new(None),
            request_counter: Cell::new(0),
            intentional_stop: Cell::new(false),
            generation: Cell::new(0),
            mode_chosen: Cell::new(false),
            finding_mode: Cell::new(false),
            waiting: RefCell::new(None),
            preferred_mode: Cell::new(preferred_mode),
            #[cfg(test)]
            launched: RefCell::new(None),
            on_session_id: RefCell::new(None),
            on_turn_finished: RefCell::new(None),
            on_attention: RefCell::new(None),
            changed: Signal::new(),
        })
    }

    fn emit(&self, e: Event) {
        self.changed.emit(&e);
    }

    pub fn pending_count(&self) -> usize {
        self.pending.borrow().iter().filter(|p| !p.resolved.get()).count()
    }

    pub fn pid(&self) -> i32 {
        if self.running.get() {
            self.pid.get() as i32
        } else {
            0
        }
    }

    pub fn can_sleep(&self) -> bool {
        self.running.get() && !self.busy.get() && self.pending_count() == 0
    }

    pub fn sleep(&self) {
        if !self.can_sleep() {
            return;
        }
        self.intentional_stop.set(true);
        self.kill();
    }

    pub fn cancel_start(&self) {
        if self.waiting.take().is_some() {
            self.sleeping.set(self.session_id.borrow().is_some());
        }
    }

    pub fn stop(&self) {
        self.cancel_start();
        self.intentional_stop.set(true);
        self.kill();
    }

    fn kill(&self) {
        self.stop_settling();
        let pid = self.pid.get();
        if pid > 0 && self.running.get() {
            let group = -(pid as i32);
            unsafe {
                libc::kill(group, libc::SIGTERM);
            }
            gtk::glib::timeout_add_local_once(std::time::Duration::from_secs(3), move || unsafe {
                if libc::kill(group, 0) == 0 {
                    libc::kill(group, libc::SIGKILL);
                }
            });
        }
    }

    pub fn wake(self: &Rc<Self>) {
        let sid = self.session_id.borrow().clone();
        let Some(sid) = sid.filter(|s| !s.is_empty()) else { return };
        if self.running.get() {
            return;
        }
        let model = self.model_value.borrow().clone();
        let effort = self.effort.borrow().clone();
        let shown = self.permission_mode.borrow().clone();
        let mode = if self.mode_chosen.get() { shown } else { sessions::stricter_mode(&shown, &(self.preferred_mode.get())()) };
        self.start(
            Some(sid),
            false,
            if model == "default" || model.is_empty() { None } else { Some(model) },
            if effort.is_empty() { None } else { Some(effort) },
            Some(mode),
            None,
        );
    }

    pub fn known_mode(&self) -> Option<String> {
        (self.mode_chosen.get() || !self.finding_mode.get()).then(|| self.permission_mode.borrow().clone())
    }

    pub fn chosen_mode(&self) -> Option<String> {
        self.mode_chosen.get().then(|| self.permission_mode.borrow().clone())
    }

    pub fn keep_mode(&self) {
        self.mode_chosen.set(true);
    }

    pub fn find_mode(self: &Rc<Self>, file: &std::path::Path) {
        if !self.expect_mode() {
            return;
        }
        let (weak, file) = (Rc::downgrade(self), file.to_path_buf());
        crate::rt::spawn_local(async move {
            let own = crate::rt::blocking(move || sessions::last_mode(&file)).await;
            if let Some(me) = weak.upgrade() {
                me.found_mode(own);
            }
        });
    }

    fn expect_mode(&self) -> bool {
        if self.running.get() || self.finding_mode.replace(true) {
            return false;
        }
        if !self.mode_chosen.get() {
            *self.permission_mode.borrow_mut() = (self.preferred_mode.get())();
        }
        true
    }

    fn found_mode(self: &Rc<Self>, own: Option<String>) {
        self.finding_mode.set(false);
        if !self.mode_chosen.get() {
            let preferred = (self.preferred_mode.get())();
            *self.permission_mode.borrow_mut() = own.map_or(preferred.clone(), |own| sessions::stricter_mode(&own, &preferred));
        }
        let mode = self.permission_mode.borrow().clone();
        if let Some(next) = self.waiting.take() {
            self.start(next.resume, next.fork, next.model, next.effort, Some(mode), next.prompt);
        }
        self.emit(Event::State);
    }

    pub fn start(self: &Rc<Self>, resume: Option<String>, fork: bool, model: Option<String>, effort: Option<String>, mode: Option<String>, initial_prompt: Option<String>) {
        if self.running.get() {
            return;
        }
        let (model, effort) = (model.filter(|m| !m.is_empty()), effort.filter(|e| !e.is_empty()));
        if self.finding_mode.get() {
            if self.waiting.borrow().is_none() {
                if let Some(sid) = resume.clone().filter(|_| !fork) {
                    *self.session_id.borrow_mut() = Some(sid);
                }
                if let Some(m) = &model {
                    *self.model_value.borrow_mut() = m.clone();
                }
                if let Some(e) = &effort {
                    *self.effort.borrow_mut() = e.clone();
                }
                self.sleeping.set(false);
                *self.waiting.borrow_mut() = Some(Launch { resume, fork, model, effort, prompt: initial_prompt });
            }
            return;
        }
        let mode = mode.filter(|m| !m.is_empty() && (resume.is_some() || m != ClaudeMode::Standard.key()));
        #[cfg(test)]
        if let Some(launched) = self.launched.borrow().as_ref() {
            launched(launch_args(resume.as_deref(), fork, model.as_deref(), effort.as_deref(), mode.as_deref()));
            self.running.set(true);
            return;
        }
        let Some(bin) = host::claude_binary() else {
            *self.last_error.borrow_mut() = Some("claude CLI not found".into());
            self.emit(Event::State);
            return;
        };
        self.stop_settling();
        self.cost_base.set(self.total_cost.get());
        let mut args = launch_args(resume.as_deref(), fork, model.as_deref(), effort.as_deref(), mode.as_deref());
        if let Some(m) = model {
            *self.model_value.borrow_mut() = m;
        }
        if let Some(e) = effort {
            *self.effort.borrow_mut() = e;
        }
        if let Some(m) = mode {
            *self.permission_mode.borrow_mut() = m;
        }
        if let Some(r) = resume.filter(|_| !fork) {
            *self.session_id.borrow_mut() = Some(r);
        }
        args.extend(crate::stack::mcp::chat_args());
        let cmd = accounts::command(&bin, self.config_dir.as_deref()).args(args).cwd(&self.folder);
        let mut c = cmd.command();
        std::os::unix::process::CommandExt::process_group(&mut c, 0);
        c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let mut child = match c.spawn() {
            Ok(ch) => ch,
            Err(e) => {
                *self.last_error.borrow_mut() = Some(e.to_string());
                self.emit(Event::State);
                return;
            }
        };
        let gen = self.generation.get() + 1;
        self.generation.set(gen);
        self.pid.set(child.id());
        *self.stdin.borrow_mut() = child.stdin.take();
        let (tx, rx) = async_channel::unbounded::<Incoming>();
        let (raw_tx, raw_rx) = mpsc::channel::<Raw>();
        let (eof_tx, eof_rx) = mpsc::channel::<()>();
        if let Some(out) = child.stdout.take() {
            let raw_tx = raw_tx.clone();
            std::thread::spawn(move || {
                let _eof = eof_tx;
                let mut reader = BufReader::with_capacity(1 << 16, out);
                let mut buf = Vec::new();
                loop {
                    buf.clear();
                    match reader.read_until(b'\n', &mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(_) => {
                            if let Some(v) = parse_line(&buf) {
                                if raw_tx.send(Raw::Value(v)).is_err() {
                                    break;
                                }
                            }
                        }
                    }
                }
            });
        } else {
            drop(eof_tx);
        }
        {
            let tx = tx.clone();
            std::thread::spawn(move || pump(raw_rx, BATCH_WINDOW, |msg| tx.send_blocking(msg).is_ok()));
        }
        if let Some(mut err) = child.stderr.take() {
            let tx = tx.clone();
            std::thread::spawn(move || {
                let mut chunk = [0u8; 4096];
                while let Ok(n) = err.read(&mut chunk) {
                    if n == 0 {
                        break;
                    }
                    let _ = tx.send_blocking(Incoming::Stderr(String::from_utf8_lossy(&chunk[..n]).to_string()));
                }
            });
        }
        drop(tx);
        std::thread::spawn(move || {
            let code = child.wait().map(|s| s.code().unwrap_or(15)).unwrap_or(-1);
            let _ = eof_rx.recv_timeout(EXIT_DRAIN_WAIT);
            let _ = raw_tx.send(Raw::Exit(code));
        });
        self.running.set(true);
        self.sleeping.set(false);
        self.intentional_stop.set(false);
        self.last_activity.set(Instant::now());
        *self.last_error.borrow_mut() = None;
        let weak = Rc::downgrade(self);
        crate::rt::spawn_local(async move {
            while let Ok(msg) = rx.recv().await {
                let Some(me) = weak.upgrade() else { return };
                if me.generation.get() != gen {
                    return;
                }
                match msg {
                    Incoming::Values(values) => {
                        for v in &values {
                            if me.generation.get() != gen {
                                return;
                            }
                            me.handle(v);
                        }
                    }
                    Incoming::Stderr(s) => {
                        let mut t = me.stderr_tail.borrow_mut();
                        t.push_str(&s);
                        let len = t.chars().count();
                        if len > 2000 {
                            *t = t.chars().skip(len - 2000).collect();
                        }
                    }
                    Incoming::Exit(code) => {
                        me.terminated(code);
                        return;
                    }
                }
            }
        });
        self.control("initialize", Map::new());
        self.emit(Event::State);
        if let Some(p) = initial_prompt.filter(|p| !p.is_empty()) {
            self.send(&p, vec![]);
        }
    }

    fn terminated(&self, code: i32) {
        self.stop_settling();
        self.cost_base.set(self.total_cost.get());
        let intentional = self.intentional_stop.replace(false);
        self.running.set(false);
        self.busy.set(false);
        *self.stdin.borrow_mut() = None;
        self.memory_bytes.set(0);
        self.rollbacks.borrow_mut().clear();
        let stuck: Vec<Rc<ToolCall>> = self.tools.borrow().values().filter(|t| t.status.get() == ToolStatus::Running).cloned().collect();
        for t in stuck {
            t.status.set(if intentional { ToolStatus::Done } else { ToolStatus::Error });
            self.emit(Event::Updated(format!("c{}", t.id)));
        }
        if intentional {
            self.sleeping.set(self.session_id.borrow().is_some());
            self.pending.borrow_mut().clear();
            self.emit(Event::State);
            return;
        }
        for p in self.pending.borrow().iter() {
            p.resolved.set(true);
        }
        self.pending.borrow_mut().clear();
        if code != 0 && code != 15 && code != 143 {
            let tail = self.stderr_tail.borrow().trim().to_string();
            let short: String = tail.chars().rev().take(600).collect::<Vec<_>>().into_iter().rev().collect();
            *self.last_error.borrow_mut() = Some(format!("Claude exited with code {code}{}", if short.is_empty() { String::new() } else { format!("\n{short}") }));
        }
        self.emit(Event::State);
    }

    fn write(&self, obj: Value) -> bool {
        if let Some(transport) = self.transport.borrow().as_ref() {
            return transport(&obj);
        }
        let Ok(mut line) = serde_json::to_vec(&obj) else { return false };
        line.push(b'\n');
        let mut guard = self.stdin.borrow_mut();
        let Some(stdin) = guard.as_mut() else { return false };
        stdin.write_all(&line).is_ok() && stdin.flush().is_ok()
    }

    fn control(&self, subtype: &str, extra: Map<String, Value>) -> bool {
        self.control_with(subtype, extra, None)
    }

    fn control_with(&self, subtype: &str, mut extra: Map<String, Value>, rollback: Option<Rollback>) -> bool {
        let n = self.request_counter.get() + 1;
        self.request_counter.set(n);
        extra.insert("subtype".into(), Value::String(subtype.into()));
        let id = format!("gl-{n}-{subtype}");
        if !self.write(json!({ "type": "control_request", "request_id": id, "request": Value::Object(extra) })) {
            return false;
        }
        if let Some(rollback) = rollback {
            self.rollbacks.borrow_mut().insert(id, rollback);
        }
        true
    }

    pub fn send(&self, text: &str, images: Vec<ChatImage>) {
        let trimmed = text.trim().to_string();
        if trimmed.is_empty() && images.is_empty() {
            return;
        }
        self.last_activity.set(Instant::now());
        let id = uuid::Uuid::new_v4().to_string();
        self.items.borrow_mut().push(ChatItem::User { id: id.clone(), text: trimmed.clone(), images: images.clone() });
        if self.budget_paused.get() {
            self.held.borrow_mut().push(QueuedPrompt { id, text: trimmed, images });
        } else if !self.running.get() || self.busy.get() {
            let now = self.running.get() && (self.auto_send_now.get())() && !send_now::is_command(&trimmed);
            self.queued.borrow_mut().push(QueuedPrompt { id: id.clone(), text: trimmed, images });
            if now {
                self.send_queued_now(&id);
            }
        } else {
            self.deliver(QueuedPrompt { id, text: trimmed, images });
        }
        self.emit(Event::Appended);
        self.emit(Event::State);
    }

    pub fn held_count(&self) -> usize {
        self.held.borrow().len()
    }

    pub fn budget(&self) -> f64 {
        (self.budget_source.get())()
    }

    pub fn continue_past_budget(&self) {
        self.budget_allowance.set(session_cost::next_allowance(self.total_cost.get(), self.budget()));
        self.budget_paused.set(false);
        let held = std::mem::take(&mut *self.held.borrow_mut());
        self.queued.borrow_mut().extend(held);
        if !self.flush_queue() {
            self.emit(Event::State);
        }
    }

    pub fn queued_count(&self) -> usize {
        self.queued.borrow().len()
    }

    pub fn is_queued(&self, id: &str) -> bool {
        self.queued.borrow().iter().chain(self.held.borrow().iter()).any(|q| q.id == id)
    }

    fn take_queued(&self, id: &str) -> Option<QueuedPrompt> {
        [&self.queued, &self.held].into_iter().find_map(|list| {
            let mut list = list.borrow_mut();
            let index = list.iter().position(|q| q.id == id)?;
            Some(list.remove(index))
        })
    }

    pub fn has_conversation(&self) -> bool {
        self.items.borrow().iter().any(|i| !matches!(i, ChatItem::Notice { .. }))
    }

    pub fn can_send_now(&self, id: &str) -> bool {
        self.queued.borrow().iter().chain(self.held.borrow().iter()).any(|q| q.id == id && !send_now::is_command(&q.text))
    }

    pub fn send_queued_now(&self, id: &str) {
        if self.running.get() && self.busy.get() && !self.settling.get() {
            if self.can_send_now(id) {
                self.inject(id);
            }
            return;
        }
        let Some(prompt) = self.take_queued(id) else { return };
        self.queued.borrow_mut().insert(0, prompt);
        if self.settling.get() {
            self.stop_settling();
            self.busy.set(false);
        }
        if self.running.get() && self.budget_paused.get() {
            self.continue_past_budget();
        } else if !self.flush_queue() {
            self.emit(Event::State);
        }
    }

    fn inject(&self, id: &str) {
        let Some(index) = self.queued.borrow().iter().position(|q| q.id == id) else { return };
        let prompt = self.queued.borrow_mut().remove(index);
        if self.write(user_message(&send_now::wrap(&prompt.text), &prompt.images)) {
            self.injected.set(self.injected.get() + 1);
            self.last_activity.set(Instant::now());
            self.move_to_end(id);
        } else {
            self.queued.borrow_mut().insert(index, prompt);
            self.push_notice(UNDELIVERED, true);
        }
        self.emit(Event::Appended);
        self.emit(Event::Updated(format!("u{id}")));
        self.emit(Event::State);
    }

    fn stop_settling(&self) {
        self.injected.set(0);
        self.settling.set(false);
        self.settle_turn.set(self.settle_turn.get() + 1);
    }

    fn settle(&self, delay: Duration) {
        self.stop_settling();
        self.settling.set(true);
        let (turn, weak) = (self.settle_turn.get(), self.me.clone());
        let fire: Box<dyn FnOnce()> = Box::new(move || {
            if let Some(me) = weak.upgrade().filter(|me| me.settling.get() && me.settle_turn.get() == turn) {
                me.finish_turn();
            }
        });
        match self.timer.borrow().as_ref() {
            Some(timer) => timer(delay, fire),
            None => {
                gtk::glib::timeout_add_local_once(delay, fire);
            }
        }
    }

    fn turn_continues(&self, o: &Value) {
        if !self.settling.get() || o.get("parent_tool_use_id").is_some_and(|p| !p.is_null()) {
            return;
        }
        match s(o, "type").as_deref() {
            Some("stream_event" | "assistant") => {
                self.stop_settling();
                self.turn_started.set(Some(Instant::now()));
            }
            Some("system") if s(o, "subtype").as_deref() == Some("init") => self.settle(NEW_TURN_WAIT),
            _ => {}
        }
    }

    fn finish_turn(&self) {
        self.stop_settling();
        self.busy.set(false);
        self.emit(Event::State);
        if self.flush_queue() {
            return;
        }
        let cb = self.on_turn_finished.borrow().clone();
        if let Some(cb) = cb {
            cb();
        }
    }

    fn move_to_end(&self, id: &str) {
        let item_id = format!("u{id}");
        let mut items = self.items.borrow_mut();
        if let Some(index) = items.iter().position(|i| i.id() == item_id) {
            let item = items.remove(index);
            items.push(item);
        }
    }

    fn push_notice(&self, text: &str, is_error: bool) {
        self.items.borrow_mut().push(ChatItem::Notice { id: uuid::Uuid::new_v4().to_string(), text: text.into(), is_error });
    }

    pub fn notice(&self, text: &str, is_error: bool) {
        self.push_notice(text, is_error);
        self.emit(Event::Appended);
        self.emit(Event::State);
    }

    pub fn cancel_queued(&self, id: &str) -> Option<(String, Vec<ChatImage>)> {
        let prompt = self.take_queued(id)?;
        let item_id = format!("u{id}");
        self.items.borrow_mut().retain(|i| i.id() != item_id);
        self.emit(Event::Appended);
        self.emit(Event::State);
        Some((prompt.text, prompt.images))
    }

    fn flush_queue(&self) -> bool {
        if !self.running.get() || self.busy.get() || self.budget_paused.get() {
            return false;
        }
        let next = {
            let mut queued = self.queued.borrow_mut();
            if queued.is_empty() {
                return false;
            }
            queued.remove(0)
        };
        let item_id = format!("u{}", next.id);
        self.move_to_end(&next.id);
        let delivered = self.deliver(next);
        self.emit(Event::Appended);
        self.emit(Event::Updated(item_id));
        self.emit(Event::State);
        delivered
    }

    fn deliver(&self, prompt: QueuedPrompt) -> bool {
        self.stop_settling();
        if !self.write(user_message(&prompt.text, &prompt.images)) {
            self.queued.borrow_mut().insert(0, prompt);
            self.push_notice(UNDELIVERED, true);
            self.busy.set(false);
            return false;
        }
        self.busy.set(true);
        *self.status.borrow_mut() = None;
        self.turn_started.set(Some(Instant::now()));
        true
    }

    pub fn trim_items(&self, limit: usize) {
        let dropped: Vec<ChatItem> = {
            let mut items = self.items.borrow_mut();
            if items.len() <= limit {
                return;
            }
            let drop = items.len() - limit * 4 / 5;
            let dropped: Vec<ChatItem> = items.drain(..drop).collect();
            items.retain(|i| i.id() != "nolder");
            items.insert(0, ChatItem::Notice { id: "older".into(), text: "Showing the latest messages".into(), is_error: false });
            dropped
        };
        {
            let mut tools = self.tools.borrow_mut();
            for item in &dropped {
                if let ChatItem::Tool(c) = item {
                    tools.remove(&c.id);
                }
            }
        }
        self.emit(Event::Reset);
    }

    pub fn interrupt(&self) {
        self.control("interrupt", Map::new());
        if self.settling.get() {
            self.finish_turn();
        } else {
            self.injected.set(0);
        }
    }

    pub fn stop_task(&self, call: &ToolCall) {
        let task_id = call.task_id.borrow().clone();
        match task_id {
            Some(id) => {
                let mut m = Map::new();
                m.insert("task_id".into(), Value::String(id));
                self.control("stop_task", m);
                *call.task_status.borrow_mut() = Some("stopping".into());
                self.emit(Event::Updated(format!("c{}", call.id)));
                self.emit(Event::State);
            }
            None => {
                if call.status.get() == ToolStatus::Running {
                    self.interrupt();
                }
            }
        }
    }

    pub fn set_model(&self, value: &str) {
        let previous = self.model_value.replace(value.to_string());
        let mut m = Map::new();
        m.insert("model".into(), Value::String(value.into()));
        self.control_with("set_model", m, Some(Rollback { setting: Setting::Model, previous }));
        self.emit(Event::State);
    }

    pub fn set_permission_mode(&self, mode: &str) {
        self.mode_chosen.set(true);
        let previous = self.permission_mode.replace(mode.to_string());
        let mut m = Map::new();
        m.insert("mode".into(), Value::String(mode.into()));
        self.control_with("set_permission_mode", m, Some(Rollback { setting: Setting::PermissionMode, previous }));
        self.emit(Event::State);
    }

    pub fn set_effort(&self, level: &str) {
        let previous = self.effort.replace(level.to_string());
        let mut m = Map::new();
        m.insert("settings".into(), json!({ "effortLevel": if level.is_empty() { Value::Null } else { Value::String(level.into()) } }));
        self.control_with("apply_flag_settings", m, Some(Rollback { setting: Setting::Effort, previous }));
        self.emit(Event::State);
    }

    pub fn respond(&self, req: &Rc<PermissionRequest>, allow: bool, always: Option<PermissionSuggestion>, message: Option<String>, updated_input: Option<Map<String, Value>>) {
        if req.resolved.get() {
            return;
        }
        req.resolved.set(true);
        self.last_activity.set(Instant::now());
        let response = if allow {
            let mut r = json!({ "behavior": "allow", "updatedInput": Value::Object(updated_input.unwrap_or_else(|| req.input.clone())) });
            if let Some(a) = always {
                r["updatedPermissions"] = json!([a.raw]);
            }
            r
        } else {
            json!({ "behavior": "deny", "message": message.filter(|m| !m.is_empty()).unwrap_or_else(|| "The user declined this action".into()) })
        };
        self.write(json!({ "type": "control_response", "response": { "subtype": "success", "request_id": req.id, "response": response } }));
        self.pending.borrow_mut().retain(|p| !p.resolved.get());
        if !allow {
            if let Some(tid) = &req.tool_use_id {
                if let Some(t) = self.tools.borrow().get(tid) {
                    t.status.set(ToolStatus::Denied);
                }
            }
        }
        if let Some(tid) = &req.tool_use_id {
            self.emit(Event::Updated(format!("c{tid}")));
        }
        self.emit(Event::State);
    }

    pub fn feed(&self, line: &str) {
        if let Ok(v) = serde_json::from_str::<Value>(line) {
            self.handle(&v);
        }
    }

    fn handle(&self, o: &Value) {
        self.last_activity.set(Instant::now());
        self.turn_continues(o);
        match o.get("type").and_then(|t| t.as_str()) {
            Some("system") => self.handle_system(o),
            Some("stream_event") => self.handle_stream(o),
            Some("assistant") => self.handle_assistant(o),
            Some("user") => self.handle_user(o),
            Some("result") => self.handle_result(o),
            Some("control_request") => self.handle_control_request(o),
            Some("rate_limit_event") => self.handle_rate_limit(o),
            Some("control_response") => self.handle_control_response(o),
            _ => {}
        }
    }

    fn handle_system(&self, o: &Value) {
        match o.get("subtype").and_then(|t| t.as_str()) {
            Some("init") => {
                if let Some(sid) = s(o, "session_id") {
                    if self.session_id.borrow().as_deref() != Some(sid.as_str()) {
                        *self.session_id.borrow_mut() = Some(sid.clone());
                        let cb = self.on_session_id.borrow().clone();
                        if let Some(cb) = cb {
                            cb(sid);
                        }
                    }
                }
                if let Some(m) = s(o, "model") {
                    *self.model.borrow_mut() = m;
                }
                if let Some(pm) = s(o, "permissionMode") {
                    *self.permission_mode.borrow_mut() = pm;
                }
                self.flush_queue();
                self.emit(Event::State);
            }
            Some("status") => {
                let st = s(o, "status");
                *self.status.borrow_mut() = match st.as_deref() {
                    Some("compacting") => Some("Compacting context…".into()),
                    Some("requesting") | None => None,
                    Some(x) => Some(x.to_string()),
                };
                self.emit(Event::State);
            }
            Some("compact_boundary") => {
                self.items.borrow_mut().push(ChatItem::Notice { id: uuid::Uuid::new_v4().to_string(), text: "Context compacted".into(), is_error: false });
                self.emit(Event::Appended);
            }
            Some("permission_denied") => {
                if let Some(id) = s(o, "tool_use_id") {
                    if let Some(t) = self.tools.borrow().get(&id) {
                        t.status.set(ToolStatus::Denied);
                        *t.result_text.borrow_mut() = s(o, "message");
                    }
                    self.emit(Event::Updated(format!("c{id}")));
                }
            }
            Some("task_started") => {
                let Some(tool) = self.task_tool(o) else { return };
                if let Some(id) = s(o, "task_id") {
                    *tool.task_id.borrow_mut() = Some(id);
                }
                if o.get("is_backgrounded").and_then(|v| v.as_bool()) == Some(true) {
                    tool.backgrounded.set(true);
                }
                self.emit_task(&tool);
            }
            Some("task_progress") => {
                let Some(tool) = self.task_tool(o) else { return };
                if let Some(tokens) = o.get("usage").and_then(|u| u.get("total_tokens")).and_then(|v| v.as_i64()) {
                    tool.task_tokens.set(Some(tokens));
                    self.emit_task(&tool);
                }
            }
            Some("task_updated") => {
                let Some(tool) = self.task_tool(o) else { return };
                let Some(patch) = o.get("patch") else { return };
                if patch.get("is_backgrounded").and_then(|v| v.as_bool()) == Some(true) {
                    tool.backgrounded.set(true);
                }
                if let Some(st) = s(patch, "status") {
                    if st != "running" && st != "pending" && tool.finished_at.get().is_none() {
                        tool.finished_at.set(Some(Instant::now()));
                    }
                    *tool.task_status.borrow_mut() = Some(st);
                }
                self.emit_task(&tool);
            }
            Some("task_notification") => {
                let Some(tool) = self.task_tool(o) else { return };
                *tool.task_status.borrow_mut() = Some(s(o, "status").unwrap_or_else(|| "completed".into()));
                if let Some(summary) = s(o, "summary").filter(|v| !v.is_empty()) {
                    *tool.task_summary.borrow_mut() = Some(summary);
                }
                if tool.backgrounded.get() || tool.finished_at.get().is_none() {
                    tool.finished_at.set(Some(Instant::now()));
                }
                self.emit_task(&tool);
            }
            _ => {}
        }
    }

    fn task_tool(&self, o: &Value) -> Option<Rc<ToolCall>> {
        let tools = self.tools.borrow();
        if let Some(t) = s(o, "tool_use_id").and_then(|id| tools.get(&id)) {
            return Some(t.clone());
        }
        let task_id = s(o, "task_id")?;
        tools.values().find(|t| t.task_id.borrow().as_deref() == Some(task_id.as_str())).cloned()
    }

    fn emit_task(&self, tool: &ToolCall) {
        if tool.parent.borrow().is_none() {
            self.emit(Event::Updated(format!("c{}", tool.id)));
        }
    }

    fn stream_key(o: &Value, index: i64) -> String {
        format!("{}:{index}", s(o, "api_message_id").unwrap_or_else(|| "m".into()))
    }

    fn handle_stream(&self, o: &Value) {
        let Some(ev) = o.get("event") else { return };
        let Some(kind) = ev.get("type").and_then(|t| t.as_str()) else { return };
        let parent = s(o, "parent_tool_use_id");
        match kind {
            "content_block_start" => {
                let (Some(index), Some(block)) = (ev.get("index").and_then(|i| i.as_i64()), ev.get("content_block")) else { return };
                let key = Self::stream_key(o, index);
                match block.get("type").and_then(|t| t.as_str()) {
                    Some("text") => {
                        if parent.is_some() {
                            return;
                        }
                        let t = Rc::new(ChatText { id: key.clone(), text: RefCell::new(String::new()), finalized: Cell::new(false) });
                        self.stream_texts.borrow_mut().insert(key, t.clone());
                        self.message_texts.borrow_mut().entry(s(o, "api_message_id").unwrap_or_else(|| "m".into())).or_default().push(t.clone());
                        self.items.borrow_mut().push(ChatItem::Text(t));
                        self.emit(Event::Appended);
                    }
                    Some("thinking") => {
                        if parent.is_some() {
                            return;
                        }
                        let t = Rc::new(ChatText { id: key.clone(), text: RefCell::new(String::new()), finalized: Cell::new(false) });
                        self.stream_texts.borrow_mut().insert(key, t.clone());
                        self.items.borrow_mut().push(ChatItem::Thinking(t));
                        self.emit(Event::Appended);
                    }
                    Some("tool_use") => {
                        let (Some(id), Some(name)) = (s(block, "id"), s(block, "name")) else { return };
                        if self.tools.borrow().contains_key(&id) {
                            return;
                        }
                        let call = ToolCall::new(&id, &name);
                        *call.parent.borrow_mut() = parent.clone();
                        call.started_at.set(Some(Instant::now()));
                        self.tools.borrow_mut().insert(id.clone(), call.clone());
                        self.tool_streams.borrow_mut().insert(key, id);
                        if parent.is_none() {
                            self.items.borrow_mut().push(ChatItem::Tool(call));
                            self.emit(Event::Appended);
                        }
                    }
                    _ => {}
                }
            }
            "content_block_delta" => {
                let (Some(index), Some(delta)) = (ev.get("index").and_then(|i| i.as_i64()), ev.get("delta")) else { return };
                let key = Self::stream_key(o, index);
                match delta.get("type").and_then(|t| t.as_str()) {
                    Some("text_delta") | Some("thinking_delta") => {
                        let piece = s(delta, "text").or_else(|| s(delta, "thinking")).unwrap_or_default();
                        let t = self.stream_texts.borrow().get(&key).cloned();
                        if let Some(t) = t {
                            t.text.borrow_mut().push_str(&piece);
                            self.emit(Event::Updated(key));
                        }
                    }
                    Some("input_json_delta") => {
                        let id = self.tool_streams.borrow().get(&key).cloned();
                        if let Some(id) = id {
                            if let Some(t) = self.tools.borrow().get(&id) {
                                t.partial_input.borrow_mut().push_str(&s(delta, "partial_json").unwrap_or_default());
                            }
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }

    fn handle_assistant(&self, o: &Value) {
        let Some(msg) = o.get("message") else { return };
        let Some(content) = msg.get("content").and_then(|c| c.as_array()) else { return };
        let parent = s(o, "parent_tool_use_id");
        let mid = s(msg, "id").unwrap_or_else(|| "m".into());
        if parent.is_none() {
            if let Some(m) = s(msg, "model") {
                *self.model.borrow_mut() = m;
            }
        }
        for block in content {
            match block.get("type").and_then(|t| t.as_str()) {
                Some("text") => {
                    if parent.is_some() {
                        continue;
                    }
                    let full = s(block, "text").unwrap_or_default();
                    let existing = self.message_texts.borrow().get(&mid).and_then(|v| v.iter().find(|t| !t.finalized.get()).cloned());
                    match existing {
                        Some(t) => {
                            *t.text.borrow_mut() = full;
                            t.finalized.set(true);
                            self.emit(Event::Updated(t.id.clone()));
                        }
                        None => {
                            if !full.is_empty() {
                                let t = Rc::new(ChatText { id: format!("{mid}:{}", uuid::Uuid::new_v4()), text: RefCell::new(full), finalized: Cell::new(true) });
                                self.message_texts.borrow_mut().entry(mid.clone()).or_default().push(t.clone());
                                self.items.borrow_mut().push(ChatItem::Text(t));
                                self.emit(Event::Appended);
                            }
                        }
                    }
                }
                Some("tool_use") => {
                    let (Some(id), Some(name)) = (s(block, "id"), s(block, "name")) else { continue };
                    let existing = self.tools.borrow().get(&id).cloned();
                    let call = match existing {
                        Some(c) => c,
                        None => {
                            let c = ToolCall::new(&id, &name);
                            *c.parent.borrow_mut() = parent.clone();
                            c.started_at.set(Some(Instant::now()));
                            self.tools.borrow_mut().insert(id.clone(), c.clone());
                            if parent.is_none() {
                                self.items.borrow_mut().push(ChatItem::Tool(c.clone()));
                                self.emit(Event::Appended);
                            }
                            c
                        }
                    };
                    *call.input.borrow_mut() = block.get("input").and_then(|i| i.as_object()).cloned().unwrap_or_default();
                    call.partial_input.borrow_mut().clear();
                    self.emit(Event::Updated(format!("c{id}")));
                }
                _ => {}
            }
        }
    }

    fn handle_user(&self, o: &Value) {
        let Some(content) = o.get("message").and_then(|m| m.get("content")).and_then(|c| c.as_array()) else { return };
        for block in content {
            if block.get("type").and_then(|t| t.as_str()) != Some("tool_result") {
                continue;
            }
            let Some(id) = s(block, "tool_use_id") else { continue };
            let tool = self.tools.borrow().get(&id).cloned();
            let Some(tool) = tool else { continue };
            if tool.status.get() != ToolStatus::Denied {
                tool.status.set(if block.get("is_error").and_then(|v| v.as_bool()) == Some(true) { ToolStatus::Error } else { ToolStatus::Done });
            }
            *tool.result_text.borrow_mut() = result_text(block.get("content")).map(payload::cap_text);
            *tool.structured.borrow_mut() = payload::trimmed(o.get("tool_use_result").and_then(|v| v.as_object()).cloned());
            let background = tool.structured.borrow().as_ref().and_then(|m| m.get("backgroundTaskId")).and_then(|v| v.as_str()).map(|v| v.to_string());
            if let Some(bg) = background {
                *tool.task_id.borrow_mut() = Some(bg);
                tool.backgrounded.set(true);
            }
            if !tool.backgrounded.get() {
                tool.finished_at.set(Some(Instant::now()));
            }
            if tool.name == "Bash" && tool.string("command").map(|c| ship::is_pr_create(&c)).unwrap_or(false) {
                if let Some(url) = tool.result_text.borrow().as_deref().and_then(ship::pull_request_url) {
                    *self.created_pr.borrow_mut() = Some(url);
                    self.emit(Event::State);
                }
            }
            self.emit(Event::Updated(format!("c{id}")));
        }
    }

    fn handle_result(&self, o: &Value) {
        let mut waits = self.injected.replace(0) > 0;
        *self.status.borrow_mut() = None;
        let before = self.total_cost.get();
        if let Some(c) = o.get("total_cost_usd").and_then(|v| v.as_f64()) {
            self.total_cost.set(session_cost::total(self.cost_base.get(), c));
            if session_cost::over_budget(self.total_cost.get(), self.budget(), self.budget_allowance.get()) {
                self.budget_paused.set(true);
            }
        }
        if self.running.get() {
            usage_ledger::record(self.total_cost.get() - before);
        }
        let running: Vec<Rc<ToolCall>> = self.tools.borrow().values().filter(|t| t.status.get() == ToolStatus::Running && t.parent.borrow().is_none()).cloned().collect();
        for t in running {
            t.status.set(ToolStatus::Done);
            self.emit(Event::Updated(format!("c{}", t.id)));
        }
        if o.get("is_error").and_then(|v| v.as_bool()) == Some(true) {
            let sub = s(o, "subtype").unwrap_or_default();
            let text = if sub == "error_during_execution" { "Stopped".to_string() } else { s(o, "result").unwrap_or(sub.clone()) };
            if sub != "error_during_execution" && payload::is_auth_error(&text) {
                *self.last_error.borrow_mut() = Some(text);
                waits = false;
            } else {
                self.items.borrow_mut().push(ChatItem::Notice { id: uuid::Uuid::new_v4().to_string(), text, is_error: sub != "error_during_execution" });
                self.emit(Event::Appended);
            }
        }
        self.control("get_context_usage", Map::new());
        self.trim_items(MAX_ITEMS);
        if waits && self.busy.get() && !self.budget_paused.get() {
            self.settle(send_now::SETTLE_DELAY);
            self.emit(Event::State);
        } else {
            self.finish_turn();
        }
    }

    fn handle_control_request(&self, o: &Value) {
        let (Some(id), Some(req)) = (s(o, "request_id"), o.get("request")) else { return };
        if req.get("subtype").and_then(|t| t.as_str()) != Some("can_use_tool") {
            self.write(json!({ "type": "control_response", "response": { "subtype": "error", "request_id": id, "error": "Unsupported" } }));
            return;
        }
        let suggestions: Vec<PermissionSuggestion> = req
            .get("permission_suggestions")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default()
            .into_iter()
            .filter_map(|sug| match sug.get("type").and_then(|t| t.as_str()) {
                Some("addRules") => {
                    let rules: Vec<String> = sug
                        .get("rules")
                        .and_then(|r| r.as_array())
                        .cloned()
                        .unwrap_or_default()
                        .iter()
                        .map(|r| {
                            let tool = s(r, "toolName").unwrap_or_default();
                            match s(r, "ruleContent") {
                                Some(c) => format!("{tool}({c})"),
                                None => tool,
                            }
                        })
                        .collect();
                    Some(PermissionSuggestion { raw: sug.clone(), label: rules.join(", ") })
                }
                Some("addDirectories") => {
                    let dirs: Vec<String> = sug.get("directories").and_then(|d| d.as_array()).cloned().unwrap_or_default().iter().filter_map(|d| d.as_str().map(crate::util::last_component)).collect();
                    Some(PermissionSuggestion { raw: sug.clone(), label: format!("access to {}", dirs.join(", ")) })
                }
                Some("setMode") => Some(PermissionSuggestion { raw: sug.clone(), label: format!("mode {}", s(&sug, "mode").unwrap_or_default()) }),
                _ => None,
            })
            .collect();
        let p = Rc::new(PermissionRequest {
            id: id.clone(),
            tool_name: s(req, "tool_name").unwrap_or_else(|| "?".into()),
            input: req.get("input").and_then(|i| i.as_object()).cloned().unwrap_or_default(),
            description: s(req, "description"),
            blocked_path: s(req, "blocked_path"),
            suggestions,
            tool_use_id: s(req, "tool_use_id"),
            resolved: Cell::new(false),
        });
        let existing = p.tool_use_id.as_ref().and_then(|t| self.tools.borrow().get(t).cloned());
        match existing {
            Some(tool) => {
                *tool.permission.borrow_mut() = Some(p.clone());
                if tool.input.borrow().is_empty() {
                    *tool.input.borrow_mut() = p.input.clone();
                }
                self.emit(Event::Updated(format!("c{}", tool.id)));
            }
            None => {
                let cid = p.tool_use_id.clone().unwrap_or_else(|| id.clone());
                let call = ToolCall::new(&cid, &p.tool_name);
                *call.input.borrow_mut() = p.input.clone();
                *call.permission.borrow_mut() = Some(p.clone());
                self.tools.borrow_mut().insert(cid, call.clone());
                self.items.borrow_mut().push(ChatItem::Tool(call));
                self.emit(Event::Appended);
            }
        }
        self.pending.borrow_mut().push(p);
        self.emit(Event::State);
        let cb = self.on_attention.borrow().clone();
        if let Some(cb) = cb {
            cb();
        }
    }

    fn handle_rate_limit(&self, o: &Value) {
        let Some(info) = o.get("rate_limit_info") else { return };
        let key = usage_key(self.config_dir.as_deref());
        USAGE.with(|u| {
            let mut map = u.borrow_mut();
            let u = map.entry(key).or_default();
            if let Some(windows) = info.get("unifiedWindows").and_then(|w| w.as_object()) {
                let order = |k: &str| match k {
                    "five_hour" => 0,
                    "seven_day" => 1,
                    _ => 9,
                };
                let mut list: Vec<RateWindow> = windows
                    .iter()
                    .map(|(k, w)| RateWindow {
                        key: k.clone(),
                        utilization: w.get("utilization").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        resets_at: w.get("resetsAt").and_then(|v| v.as_f64()).and_then(|t| chrono::DateTime::from_timestamp(t as i64, 0)),
                    })
                    .collect();
                list.sort_by(|a, b| (order(&a.key), a.key.clone()).cmp(&(order(&b.key), b.key.clone())));
                u.windows = list;
            }
            u.overage_note = match info.get("status").and_then(|v| v.as_str()) {
                Some("rejected") => Some("Limit reached".into()),
                Some("allowed_warning") => Some("Close to the limit".into()),
                _ => None,
            };
            u.updated_at = Some(chrono::Utc::now());
        });
        self.emit(Event::State);
    }

    pub fn refresh_context(&self) {
        if self.running.get() {
            self.control("get_context_usage", Map::new());
        }
    }

    pub fn compact(&self) {
        self.send("/compact", vec![]);
    }

    fn handle_control_response(&self, o: &Value) {
        let Some(r) = o.get("response") else { return };
        let Some(rid) = s(r, "request_id") else { return };
        let rollback = self.rollbacks.borrow_mut().remove(&rid);
        if r.get("subtype").and_then(|t| t.as_str()) == Some("error") {
            let Some(rollback) = rollback else { return };
            let label = rollback.setting.label();
            match rollback.setting {
                Setting::Model => *self.model_value.borrow_mut() = rollback.previous,
                Setting::PermissionMode => *self.permission_mode.borrow_mut() = rollback.previous,
                Setting::Effort => *self.effort.borrow_mut() = rollback.previous,
            }
            let reason = s(r, "error").map(|e| format!(": {e}")).unwrap_or_default();
            self.items.borrow_mut().push(ChatItem::Notice { id: uuid::Uuid::new_v4().to_string(), text: format!("Couldn't change {label}{reason}"), is_error: true });
            self.emit(Event::Appended);
            self.emit(Event::State);
            return;
        }
        let Some(body) = r.get("response") else { return };
        if rid.ends_with("-initialize") {
            *self.models.borrow_mut() = body
                .get("models")
                .and_then(|m| m.as_array())
                .cloned()
                .unwrap_or_default()
                .iter()
                .filter_map(|m| {
                    let v = s(m, "value")?;
                    Some(ModelOption {
                        display_name: s(m, "displayName").unwrap_or_else(|| v.clone()),
                        description: s(m, "description").unwrap_or_default(),
                        efforts: m.get("supportedEffortLevels").and_then(|e| e.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(|s| s.to_string())).collect()).unwrap_or_default(),
                        value: v,
                    })
                })
                .collect();
            if let Some(sub) = body.get("account").and_then(|a| a.get("subscriptionType")).and_then(|v| v.as_str()) {
                let key = usage_key(self.config_dir.as_deref());
                USAGE.with(|u| u.borrow_mut().entry(key).or_default().subscription = Some(sub.replace("Claude ", "")));
            }
            *self.commands.borrow_mut() = body
                .get("commands")
                .and_then(|c| c.as_array())
                .cloned()
                .unwrap_or_default()
                .iter()
                .filter_map(|c| Some(Command { name: s(c, "name")?, description: s(c, "description").unwrap_or_default() }))
                .collect();
            self.emit(Event::State);
        } else if rid.ends_with("-get_context_usage") {
            let num = |k: &str| body.get(k).and_then(|v| v.as_f64()).map(|f| f as i64);
            let total = num("totalTokens").unwrap_or(0);
            let max = num("maxTokens").unwrap_or(0);
            let pct = num("percentage").unwrap_or(if max > 0 { total * 100 / max } else { 0 });
            self.context_percent.set(Some(pct));
            let cats = body
                .get("categories")
                .and_then(|c| c.as_array())
                .cloned()
                .unwrap_or_default()
                .iter()
                .filter_map(|c| {
                    Some(ContextCategory {
                        name: s(c, "name")?,
                        tokens: c.get("tokens").and_then(|v| v.as_f64()).unwrap_or(0.0) as i64,
                        color: s(c, "color").unwrap_or_default(),
                        kind: s(c, "kind").unwrap_or_else(|| "used".into()),
                    })
                })
                .collect();
            *self.context.borrow_mut() = Some(ContextUsage {
                total,
                max,
                percentage: pct,
                auto_compact_threshold: num("autoCompactThreshold"),
                auto_compact_enabled: body.get("isAutoCompactEnabled").and_then(|v| v.as_bool()).unwrap_or(true),
                categories: cats,
            });
            self.emit(Event::State);
        }
    }

    pub fn load_history(&self, file: &std::path::Path, limit: usize) {
        let Ok(data) = std::fs::read(file) else { return };
        let mut loaded: Vec<ChatItem> = vec![];
        let mut map: HashMap<String, Rc<ToolCall>> = HashMap::new();
        for line in data.split(|b| *b == b'\n') {
            let Ok(mut o) = serde_json::from_slice::<Value>(line) else { continue };
            if let Some(sent_now) = send_now::attached(&o) {
                o = sent_now;
            }
            if o.get("isSidechain").and_then(|v| v.as_bool()) == Some(true) || o.get("isMeta").and_then(|v| v.as_bool()) == Some(true) {
                continue;
            }
            let Some(msg) = o.get("message") else { continue };
            let uuid = s(&o, "uuid").unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
            match o.get("type").and_then(|t| t.as_str()) {
                Some("user") => {
                    if let Some(text) = msg.get("content").and_then(|c| c.as_str()) {
                        if o.get("isCompactSummary").and_then(|v| v.as_bool()) == Some(true) {
                            continue;
                        }
                        if let Some(item) = history_user_item(&uuid, text) {
                            loaded.push(item);
                        }
                    } else if let Some(blocks) = msg.get("content").and_then(|c| c.as_array()) {
                        let mut texts = vec![];
                        for b in blocks {
                            match b.get("type").and_then(|t| t.as_str()) {
                                Some("tool_result") => {
                                    if let Some(tool) = s(b, "tool_use_id").and_then(|id| map.get(&id).cloned()) {
                                        tool.status.set(if b.get("is_error").and_then(|v| v.as_bool()) == Some(true) { ToolStatus::Error } else { ToolStatus::Done });
                                        *tool.result_text.borrow_mut() = result_text(b.get("content")).map(payload::cap_text);
                                        *tool.structured.borrow_mut() = payload::trimmed(o.get("toolUseResult").and_then(|v| v.as_object()).cloned());
                                    }
                                }
                                Some("text") => {
                                    if let Some(t) = s(b, "text").filter(|t| !t.starts_with('<')) {
                                        texts.push(t);
                                    }
                                }
                                _ => {}
                            }
                        }
                        if !texts.is_empty() {
                            if let Some(item) = history_user_item(&uuid, &texts.join("\n")) {
                                loaded.push(item);
                            }
                        }
                    }
                }
                Some("assistant") => {
                    if let Some(blocks) = msg.get("content").and_then(|c| c.as_array()) {
                        for (i, b) in blocks.iter().enumerate() {
                            match b.get("type").and_then(|t| t.as_str()) {
                                Some("text") => {
                                    if let Some(t) = s(b, "text").filter(|t| !t.is_empty()) {
                                        loaded.push(ChatItem::Text(Rc::new(ChatText { id: format!("h{uuid}:{i}"), text: RefCell::new(t), finalized: Cell::new(true) })));
                                    }
                                }
                                Some("tool_use") => {
                                    let (Some(id), Some(name)) = (s(b, "id"), s(b, "name")) else { continue };
                                    let c = ToolCall::new(&id, &name);
                                    *c.input.borrow_mut() = b.get("input").and_then(|i| i.as_object()).cloned().unwrap_or_default();
                                    c.status.set(ToolStatus::Done);
                                    map.insert(id, c.clone());
                                    loaded.push(ChatItem::Tool(c));
                                }
                                _ => {}
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        let start = loaded.len().saturating_sub(limit);
        let tail: Vec<ChatItem> = loaded[start..].to_vec();
        for item in &tail {
            if let ChatItem::Tool(c) = item {
                self.tools.borrow_mut().insert(c.id.clone(), c.clone());
            }
        }
        let mut items = vec![];
        if loaded.len() > limit {
            items.push(ChatItem::Notice { id: "older".into(), text: format!("Showing the last {limit} messages"), is_error: false });
        }
        items.extend(tail);
        if !items.is_empty() {
            items.push(ChatItem::Notice { id: "resumed".into(), text: "Session resumed".into(), is_error: false });
        }
        *self.items.borrow_mut() = items;
        self.emit(Event::Reset);
    }
}

#[cfg(test)]
#[path = "send_now_tests.rs"]
mod send_now_tests;

#[cfg(test)]
mod tests {
    use super::*;

    fn collect(raw: mpsc::Receiver<Raw>, window: Duration) -> Vec<Incoming> {
        let mut out = Vec::new();
        pump(raw, window, |m| {
            out.push(m);
            true
        });
        out
    }

    #[test]
    fn parses_lines_like_before() {
        assert_eq!(parse_line(b"{\"type\":\"system\"}\r\n"), Some(json!({ "type": "system" })));
        assert_eq!(parse_line(b"   \n"), None);
        assert_eq!(parse_line(b"not json\n"), None);
    }

    #[test]
    fn batches_values_and_flushes_before_exit() {
        let (tx, rx) = mpsc::channel();
        for i in 0..5 {
            tx.send(Raw::Value(json!(i))).unwrap();
        }
        tx.send(Raw::Exit(3)).unwrap();
        let out = collect(rx, Duration::from_secs(5));
        assert_eq!(out.len(), 2);
        match &out[0] {
            Incoming::Values(v) => assert_eq!(v, &(0..5).map(|i| json!(i)).collect::<Vec<_>>()),
            _ => panic!("expected values"),
        }
        assert!(matches!(out[1], Incoming::Exit(3)));
    }

    #[test]
    fn flushes_when_the_window_passes() {
        let (tx, rx) = mpsc::channel();
        let handle = std::thread::spawn(move || {
            tx.send(Raw::Value(json!(1))).unwrap();
            std::thread::sleep(Duration::from_millis(120));
            tx.send(Raw::Value(json!(2))).unwrap();
        });
        let out = collect(rx, Duration::from_millis(20));
        handle.join().unwrap();
        let batches: Vec<Vec<Value>> = out
            .into_iter()
            .map(|m| match m {
                Incoming::Values(v) => v,
                _ => panic!("expected values"),
            })
            .collect();
        assert_eq!(batches, vec![vec![json!(1)], vec![json!(2)]]);
    }

    #[test]
    fn task_notification_becomes_notice() {
        let raw = "<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n<summary>Background command \"pnpm run ship &amp;&amp; echo ok\" completed (exit code 0)</summary>\n</task-notification>";
        match history_user_item("1", raw) {
            Some(ChatItem::Notice { text, is_error, .. }) => {
                assert_eq!(text, "Background task finished · pnpm run ship && echo ok");
                assert!(!is_error);
            }
            _ => panic!("expected notice"),
        }
        match history_user_item("2", &raw.replace("exit code 0", "exit code 2")) {
            Some(ChatItem::Notice { is_error, .. }) => assert!(is_error),
            _ => panic!("expected notice"),
        }
        match history_user_item("3", &raw.replace("completed</status>", "killed</status>")) {
            Some(ChatItem::Notice { text, is_error, .. }) => {
                assert!(text.starts_with("Background task stopped"));
                assert!(!is_error);
            }
            _ => panic!("expected notice"),
        }
    }

    #[test]
    fn history_strips_pasted_content_tags() {
        match history_user_item("1", "<pasted_content id=\"1\">big log</pasted_content>\nwhy?") {
            Some(ChatItem::User { text, .. }) => assert_eq!(text, "big log\nwhy?"),
            _ => panic!("expected user message"),
        }
        assert!(history_user_item("2", "<command-name>/clear</command-name>").is_none());
    }

    fn session(delivers: bool) -> (Rc<ChatSession>, Rc<RefCell<Vec<Value>>>) {
        let chat = ChatSession::new("/tmp", None);
        chat.budget_source.set(no_budget);
        chat.auto_send_now.set(|| false);
        chat.running.set(true);
        let sent: Rc<RefCell<Vec<Value>>> = Rc::new(RefCell::new(Vec::new()));
        let log = sent.clone();
        *chat.transport.borrow_mut() = Some(Box::new(move |v: &Value| {
            log.borrow_mut().push(v.clone());
            delivers
        }));
        (chat, sent)
    }

    fn last_request_id(sent: &Rc<RefCell<Vec<Value>>>) -> String {
        sent.borrow().last().and_then(|v| s(v, "request_id")).unwrap_or_default()
    }

    fn delivered(sent: &Rc<RefCell<Vec<Value>>>) -> Vec<String> {
        sent.borrow()
            .iter()
            .filter(|v| v.get("type").and_then(|t| t.as_str()) == Some("user"))
            .filter_map(|v| v["message"]["content"].as_array().and_then(|c| c.last()).and_then(|b| s(b, "text")))
            .collect()
    }

    fn user_ids(chat: &ChatSession) -> Vec<String> {
        chat.items
            .borrow()
            .iter()
            .filter_map(|i| match i {
                ChatItem::User { id, .. } => Some(id.clone()),
                _ => None,
            })
            .collect()
    }

    fn result(cost: f64) -> Value {
        json!({ "type": "result", "total_cost_usd": cost })
    }

    #[test]
    fn rejected_model_change_rolls_back() {
        let (chat, sent) = session(true);
        *chat.model_value.borrow_mut() = "sonnet".into();
        chat.set_model("nope");
        assert_eq!(chat.model_value.borrow().as_str(), "nope");
        let rid = last_request_id(&sent);
        assert!(rid.ends_with("-set_model"));
        chat.handle(&json!({ "type": "control_response", "response": { "subtype": "error", "request_id": rid, "error": "Unknown model" } }));
        assert_eq!(chat.model_value.borrow().as_str(), "sonnet");
        match chat.items.borrow().last() {
            Some(ChatItem::Notice { text, is_error, .. }) => {
                assert!(*is_error);
                assert_eq!(text, "Couldn't change model: Unknown model");
            }
            _ => panic!("expected a notice"),
        };
    }

    #[test]
    fn rejected_mode_and_effort_roll_back() {
        let (chat, sent) = session(true);
        chat.set_permission_mode("auto");
        let rid = last_request_id(&sent);
        chat.handle(&json!({ "type": "control_response", "response": { "subtype": "error", "request_id": rid } }));
        assert_eq!(chat.permission_mode.borrow().as_str(), "default");
        chat.set_effort("max");
        let rid = last_request_id(&sent);
        chat.handle(&json!({ "type": "control_response", "response": { "subtype": "error", "request_id": rid, "error": "Not supported" } }));
        assert_eq!(chat.effort.borrow().as_str(), "");
        let notices: Vec<String> = chat
            .items
            .borrow()
            .iter()
            .filter_map(|i| match i {
                ChatItem::Notice { text, .. } => Some(text.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(notices, vec!["Couldn't change permission mode".to_string(), "Couldn't change effort: Not supported".to_string()]);
    }

    fn past(preferred: fn() -> String) -> (Rc<ChatSession>, Rc<RefCell<Vec<Vec<String>>>>) {
        let chat = ChatSession::new("/tmp", None);
        chat.preferred_mode.set(preferred);
        *chat.transport.borrow_mut() = Some(Box::new(|_| false));
        let started: Rc<RefCell<Vec<Vec<String>>>> = Rc::default();
        let log = started.clone();
        *chat.launched.borrow_mut() = Some(Box::new(move |args| log.borrow_mut().push(args)));
        (chat, started)
    }

    fn resume(chat: &Rc<ChatSession>) {
        chat.start(Some("s-1".into()), false, Some("opus".into()), None, Some("auto".into()), None);
    }

    fn mode_of(args: &[String]) -> Option<&str> {
        args.iter().position(|a| a == "--permission-mode").map(|i| args[i + 1].as_str())
    }

    #[test]
    fn a_past_session_waits_for_its_mode_and_starts_once() {
        let (chat, started) = past(|| "auto".into());
        assert!(chat.expect_mode() && !chat.expect_mode());
        resume(&chat);
        chat.wake();
        resume(&chat);
        assert!(started.borrow().is_empty() && chat.known_mode().is_none());
        chat.found_mode(Some("plan".into()));
        chat.wake();
        assert_eq!(started.borrow().len(), 1);
        assert_eq!(started.borrow()[0][11..], ["--model", "opus", "--permission-mode", "plan", "--resume", "s-1"]);
        assert_eq!(chat.known_mode().as_deref(), Some("plan"));
    }

    #[test]
    fn a_past_session_is_never_looser_than_the_settings() {
        for (preferred, own, mode) in [
            ((|| "plan".to_string()) as fn() -> String, Some("auto"), "plan"),
            (|| "default".to_string(), Some("bypassPermissions"), "default"),
            (|| "auto".to_string(), Some("default"), "default"),
            (|| "auto".to_string(), None, "auto"),
        ] {
            let (chat, started) = past(preferred);
            chat.expect_mode();
            resume(&chat);
            chat.found_mode(own.map(str::to_string));
            assert_eq!(mode_of(&started.borrow()[0]), Some(mode));
        }
    }

    #[test]
    fn a_stopped_chat_does_not_start_when_its_mode_is_found() {
        let (chat, started) = past(|| "auto".into());
        chat.expect_mode();
        resume(&chat);
        chat.stop();
        chat.found_mode(Some("plan".into()));
        assert!(started.borrow().is_empty() && chat.sleeping.get());
        chat.wake();
        assert_eq!(started.borrow().len(), 1);
        assert_eq!(started.borrow()[0][11..], ["--model", "opus", "--permission-mode", "plan", "--resume", "s-1"]);
    }

    #[test]
    fn a_mode_picked_by_hand_wins() {
        let (chat, started) = past(|| "default".into());
        chat.expect_mode();
        resume(&chat);
        chat.set_permission_mode("auto");
        chat.found_mode(Some("plan".into()));
        assert_eq!(mode_of(&started.borrow()[0]), Some("auto"));
        chat.running.set(false);
        chat.wake();
        assert_eq!(mode_of(&started.borrow()[1]), Some("auto"));
    }

    #[test]
    fn a_wake_follows_stricter_settings() {
        let (chat, started) = past(|| "default".into());
        *chat.session_id.borrow_mut() = Some("s-1".into());
        *chat.permission_mode.borrow_mut() = "auto".into();
        chat.wake();
        assert_eq!(mode_of(&started.borrow()[0]), Some("default"));
    }

    #[test]
    fn only_a_resumed_chat_names_the_ask_mode() {
        let (chat, started) = past(|| "auto".into());
        let ask = || Some("default".to_string());
        chat.start(None, false, None, None, ask(), None);
        chat.running.set(false);
        chat.start(Some("s-1".into()), true, None, None, ask(), None);
        assert_eq!(mode_of(&started.borrow()[0]), None);
        assert_eq!(started.borrow()[1][11..], ["--permission-mode", "default", "--resume", "s-1", "--fork-session"]);
    }

    #[test]
    fn accepted_mode_change_sticks() {
        let (chat, sent) = session(true);
        chat.set_permission_mode("auto");
        let rid = last_request_id(&sent);
        chat.handle(&json!({ "type": "control_response", "response": { "subtype": "success", "request_id": rid, "response": {} } }));
        assert_eq!(chat.permission_mode.borrow().as_str(), "auto");
        assert!(chat.items.borrow().is_empty());
        chat.handle(&json!({ "type": "control_response", "response": { "subtype": "error", "request_id": rid, "error": "late" } }));
        assert_eq!(chat.permission_mode.borrow().as_str(), "auto");
        assert!(chat.items.borrow().is_empty());
    }

    #[test]
    fn undelivered_message_is_reported() {
        let (chat, _sent) = session(false);
        chat.send("hello", vec![]);
        assert!(!chat.busy.get());
        match chat.items.borrow().last() {
            Some(ChatItem::Notice { is_error, .. }) => assert!(*is_error),
            _ => panic!("expected a notice"),
        };
    }

    #[test]
    fn result_ends_turn_and_notifies() {
        let (chat, _sent) = session(true);
        let finished = Rc::new(Cell::new(0));
        let counter = finished.clone();
        *chat.on_turn_finished.borrow_mut() = Some(Rc::new(move || counter.set(counter.get() + 1)));
        chat.send("hello", vec![]);
        assert!(chat.busy.get());
        chat.handle(&result(0.01));
        assert!(!chat.busy.get());
        assert_eq!(finished.get(), 1);
    }

    #[test]
    fn messages_sent_while_busy_wait_for_the_turn_to_end() {
        let (chat, sent) = session(true);
        chat.send("first", vec![]);
        chat.send("second", vec![]);
        chat.send("third", vec![]);
        assert_eq!(delivered(&sent), vec!["first".to_string()]);
        assert_eq!(chat.queued_count(), 2);
        chat.handle(&result(0.01));
        assert_eq!(delivered(&sent), vec!["first".to_string(), "second".to_string()]);
        assert!(chat.busy.get());
        chat.handle(&result(0.02));
        assert_eq!(delivered(&sent), vec!["first".to_string(), "second".to_string(), "third".to_string()]);
        assert_eq!(chat.queued_count(), 0);
    }

    #[test]
    fn queued_message_moves_below_the_reply_when_delivered() {
        let (chat, _sent) = session(true);
        chat.send("first", vec![]);
        chat.send("second", vec![]);
        let second = user_ids(&chat)[1].clone();
        assert!(chat.is_queued(&second));
        chat.items.borrow_mut().push(ChatItem::Notice { id: "reply".into(), text: "reply".into(), is_error: false });
        chat.handle(&result(0.01));
        assert!(!chat.is_queued(&second));
        assert_eq!(chat.items.borrow().last().map(|i| i.id()), Some(format!("u{second}")));
    }

    #[test]
    fn cancelling_a_queued_message_removes_it_and_returns_its_text() {
        let (chat, sent) = session(true);
        chat.send("first", vec![]);
        chat.send("second", vec![]);
        let second = user_ids(&chat)[1].clone();
        assert_eq!(chat.cancel_queued(&second).map(|(text, _)| text).as_deref(), Some("second"));
        assert!(chat.cancel_queued(&second).is_none());
        assert_eq!(chat.queued_count(), 0);
        assert_eq!(chat.items.borrow().len(), 1);
        let finished = Rc::new(Cell::new(0));
        let counter = finished.clone();
        *chat.on_turn_finished.borrow_mut() = Some(Rc::new(move || counter.set(counter.get() + 1)));
        chat.handle(&result(0.01));
        assert_eq!(delivered(&sent), vec!["first".to_string()]);
        assert_eq!(finished.get(), 1);
    }

    #[test]
    fn queue_waits_for_init_when_not_running() {
        let (chat, sent) = session(true);
        chat.running.set(false);
        chat.send("one", vec![]);
        chat.send("two", vec![]);
        assert!(delivered(&sent).is_empty());
        chat.running.set(true);
        chat.handle(&json!({ "type": "system", "subtype": "init", "session_id": "s1" }));
        assert_eq!(delivered(&sent), vec!["one".to_string()]);
        assert_eq!(chat.queued_count(), 1);
    }

    #[test]
    fn trim_drops_oldest_items() {
        let chat = ChatSession::new("/tmp", None);
        *chat.items.borrow_mut() = (0..50).map(|i| ChatItem::Notice { id: format!("i{i}"), text: i.to_string(), is_error: false }).collect();
        chat.trim_items(40);
        let items = chat.items.borrow();
        assert_eq!(items.len(), 33);
        assert_eq!(items.first().map(|i| i.id()).as_deref(), Some("nolder"));
        assert_eq!(items.last().map(|i| i.id()).as_deref(), Some("ni49"));
    }

    #[test]
    fn trim_forgets_dropped_tools_and_keeps_one_marker() {
        let chat = ChatSession::new("/tmp", None);
        let old = ToolCall::new("old", "Bash");
        let kept = ToolCall::new("kept", "Bash");
        chat.tools.borrow_mut().insert("old".into(), old.clone());
        chat.tools.borrow_mut().insert("kept".into(), kept.clone());
        let mut items = vec![ChatItem::Notice { id: "older".into(), text: "x".into(), is_error: false }, ChatItem::Tool(old)];
        items.extend((0..20).map(|i| ChatItem::Notice { id: format!("i{i}"), text: i.to_string(), is_error: false }));
        items.push(ChatItem::Tool(kept));
        *chat.items.borrow_mut() = items;
        chat.trim_items(10);
        assert!(!chat.tools.borrow().contains_key("old"));
        assert!(chat.tools.borrow().contains_key("kept"));
        assert_eq!(chat.items.borrow().iter().filter(|i| i.id() == "nolder").count(), 1);
        chat.trim_items(10);
        assert_eq!(chat.items.borrow().len(), 9);
    }

    #[test]
    fn records_cost_delta_per_turn() {
        let (chat, _sent) = session(true);
        chat.handle(&result(0.01));
        chat.handle(&result(0.03));
        let today = usage_ledger::total(1);
        assert_eq!(today.turns, 2);
        assert!((today.cost - 0.03).abs() < 0.0001);
        let idle = ChatSession::new("/tmp", None);
        idle.handle(&result(5.0));
        assert_eq!(usage_ledger::total(1).turns, 2);
    }

    #[test]
    fn stops_when_the_receiver_is_gone() {
        let (tx, rx) = mpsc::channel();
        tx.send(Raw::Value(json!(1))).unwrap();
        tx.send(Raw::Exit(0)).unwrap();
        let mut calls = 0;
        pump(rx, Duration::from_secs(5), |_| {
            calls += 1;
            false
        });
        assert_eq!(calls, 1);
    }

    fn budget_four_cents() -> f64 {
        0.04
    }

    fn no_budget() -> f64 {
        0.0
    }

    #[test]
    fn reported_cost_is_cumulative_per_process() {
        let chat = ChatSession::new("/tmp", None);
        chat.budget_source.set(no_budget);
        chat.feed(r#"{"type":"result","total_cost_usd":0.0302}"#);
        chat.feed(r#"{"type":"result","total_cost_usd":0.0432}"#);
        assert!((chat.total_cost.get() - 0.0432).abs() < 1e-9);
        assert!(!chat.budget_paused.get());
    }

    #[test]
    fn new_process_adds_to_the_earlier_total() {
        let chat = ChatSession::new("/tmp", None);
        chat.budget_source.set(no_budget);
        chat.feed(r#"{"type":"result","total_cost_usd":0.05}"#);
        chat.cost_base.set(chat.total_cost.get());
        chat.feed(r#"{"type":"result","total_cost_usd":0.02}"#);
        chat.feed(r#"{"type":"result","total_cost_usd":-1}"#);
        assert!((chat.total_cost.get() - 0.05).abs() < 1e-9);
        chat.feed(r#"{"type":"result","total_cost_usd":0.03}"#);
        assert!((chat.total_cost.get() - 0.08).abs() < 1e-9);
    }

    #[test]
    fn budget_pauses_and_continues() {
        let chat = ChatSession::new("/tmp", None);
        chat.budget_source.set(budget_four_cents);
        chat.feed(r#"{"type":"result","total_cost_usd":0.03}"#);
        assert!(!chat.budget_paused.get());
        chat.feed(r#"{"type":"result","total_cost_usd":0.045}"#);
        assert!(chat.budget_paused.get());
        let before = chat.items.borrow().len();
        chat.send("next step", vec![]);
        assert_eq!(chat.items.borrow().len(), before + 1);
        assert!(!chat.busy.get());
        assert_eq!(chat.held_count(), 1);
        assert_eq!(chat.queued_count(), 0);
        chat.continue_past_budget();
        assert!(!chat.budget_paused.get());
        assert_eq!(chat.held_count(), 0);
        assert_eq!(chat.queued_count(), 1);
        chat.feed(r#"{"type":"result","total_cost_usd":0.07}"#);
        assert!(!chat.budget_paused.get());
        chat.feed(r#"{"type":"result","total_cost_usd":0.09}"#);
        assert!(chat.budget_paused.get());
    }
}
