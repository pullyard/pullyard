use std::cell::RefCell;

use gtk::gio;
use gtk::glib;
use gtk::prelude::*;

use crate::activity::{self, ActivityEvent, ActivityItem, ActivityTracker, MergedWatch, NotifyKind, RecentEvents, Target};
use crate::api::models::{Route, SearchItem};
use crate::{app, settings, util};

pub const OPEN_ACTION: &str = "open-activity";
const MERGE_ACTION: &str = "merge-activity";
const PREFIX: &str = "activity-";

#[derive(Default)]
struct Session {
    tracker: ActivityTracker,
    watch: MergedWatch,
    account: Option<String>,
    generation: u64,
}

impl Session {
    fn restart(&mut self, account: Option<String>) {
        *self = Session { account, generation: self.generation + 1, ..Default::default() };
    }
}

thread_local! {
    static SESSION: RefCell<Session> = RefCell::new(Session::default());
    static RECENT: RefCell<Option<RecentEvents>> = const { RefCell::new(None) };
}

pub fn enabled(kind: NotifyKind) -> bool {
    settings::read(|s| match kind {
        NotifyKind::ReviewRequest => s.notify_review_requests,
        NotifyKind::ReadyToMerge => s.notify_ready_to_merge,
        NotifyKind::Merged => s.notify_merged,
        NotifyKind::CiFailed => s.notify_ci_failed,
        NotifyKind::ReviewDecision => s.notify_review_decision,
        NotifyKind::AgentInput => s.notify_agent_input.unwrap_or(s.agents_notify),
        NotifyKind::AgentFinished => s.notify_agent_finished.unwrap_or(s.agents_notify),
    })
}

pub fn set_enabled(kind: NotifyKind, on: bool) {
    settings::update(|s| match kind {
        NotifyKind::ReviewRequest => s.notify_review_requests = on,
        NotifyKind::ReadyToMerge => s.notify_ready_to_merge = on,
        NotifyKind::Merged => s.notify_merged = on,
        NotifyKind::CiFailed => s.notify_ci_failed = on,
        NotifyKind::ReviewDecision => s.notify_review_decision = on,
        NotifyKind::AgentInput => s.notify_agent_input = Some(on),
        NotifyKind::AgentFinished => s.notify_agent_finished = Some(on),
    });
}

pub fn reset() {
    SESSION.with(|s| s.borrow_mut().restart(None));
}

fn activity_item(item: &SearchItem) -> ActivityItem {
    ActivityItem {
        id: item.url.clone(),
        repo: item.repository.name_with_owner.clone(),
        number: item.number,
        title: item.title.clone(),
        updated_at: item.updated_at.timestamp(),
        ci_state: item.ci_state(),
        review_decision: item.review_decision.clone(),
        node_id: item.node_id.clone(),
        mergeable: item.mergeable.clone(),
        is_draft: item.is_draft.unwrap_or(false),
        approver: item.last_approval.as_ref().and_then(|l| l.nodes.first()).and_then(|a| a.author.as_ref()).map(|a| a.login.clone()),
        base: item.base_ref_name.clone(),
    }
}

fn prs(items: Option<&[SearchItem]>) -> Option<Vec<ActivityItem>> {
    items.map(|list| list.iter().filter(|i| i.is_pr()).map(activity_item).collect())
}

pub fn observe(account: &str, reviews: Option<&[SearchItem]>, review_total: i64, mine: Option<&[SearchItem]>, mine_total: i64) {
    let reviews = prs(reviews);
    let mine = prs(mine);
    let events = SESSION.with(|s| {
        let mut s = s.borrow_mut();
        if s.account.as_deref() != Some(account) {
            s.restart(Some(account.to_string()));
        }
        let events = s.tracker.update(reviews.as_deref(), review_total, mine.as_deref(), mine_total);
        if enabled(NotifyKind::Merged) {
            let Session { tracker, watch, .. } = &mut *s;
            watch.add(&tracker.departed);
        }
        events
    });
    deliver(events, account);
    if mine.is_some() {
        crate::rt::spawn_local(check_merged(account.to_string()));
    }
}

async fn check_merged(account: String) {
    let Some(api) = app::api() else { return };
    let taken = SESSION.with(|s| {
        let mut s = s.borrow_mut();
        let batch = s.watch.take()?;
        Some((s.generation, batch))
    });
    let Some((generation, batch)) = taken else { return };
    let ids = MergedWatch::ids(&batch);
    let answer = crate::rt::run(async move { api.departed(&ids).await }).await;
    if SESSION.with(|s| s.borrow().generation) != generation || app::cache_account() != account {
        return;
    }
    match answer {
        Ok(answer) => deliver(MergedWatch::answer(&batch, &answer, chrono::Utc::now()), &account),
        Err(_) => SESSION.with(|s| s.borrow_mut().watch.failed(batch)),
    }
}

fn remember(key: &str) -> bool {
    RECENT.with(|r| {
        let mut r = r.borrow_mut();
        let recent = r.get_or_insert_with(|| RecentEvents::new(settings::read(|s| s.notify_recent.clone()), RecentEvents::DEFAULT_LIMIT));
        recent.insert(key)
    })
}

fn save_recent() {
    let keys = RECENT.with(|r| r.borrow().as_ref().map(|r| r.keys().to_vec()).unwrap_or_default());
    settings::update(|s| s.notify_recent = keys);
}

pub fn merged_here(url: &str) {
    if remember(&activity::merged_key(url)) {
        save_recent();
    }
}

fn deliver(events: Vec<ActivityEvent>, account: &str) {
    let mut changed = false;
    for event in events.into_iter().filter(|e| enabled(e.kind())) {
        if remember(&event.key()) {
            changed = true;
            post(&event, account);
        }
    }
    if changed {
        save_recent();
    }
}

fn post(event: &ActivityEvent, account: &str) {
    let Some(app) = gio::Application::default() else { return };
    let n = gio::Notification::new(&event.title(app::number_prefix()));
    n.set_body(Some(&event.body()));
    let target = activity::target_value(account, &event.item().id).to_variant();
    let open = format!("app.{OPEN_ACTION}");
    n.set_default_action_and_target_value(&open, Some(&target));
    if matches!(event, ActivityEvent::ReadyToMerge(_)) {
        n.add_button_with_target_value("Merge…", &format!("app.{MERGE_ACTION}"), Some(&target));
    }
    if event.has_buttons() {
        n.add_button_with_target_value("Open", &open, Some(&target));
    }
    if event.is_quiet() {
        n.set_priority(gio::NotificationPriority::Low);
    }
    app.send_notification(Some(&format!("{PREFIX}{}", event.key())), &n);
}

pub fn install(app: &adw::Application) {
    for (name, merge) in [(OPEN_ACTION, false), (MERGE_ACTION, true)] {
        let action = gio::SimpleAction::new(name, Some(glib::VariantTy::STRING));
        action.connect_activate(move |_, v| {
            let Some((account, url)) = v.and_then(|v| v.get::<String>()).and_then(|s| activity::parse_target(&s)) else { return };
            open(Target { account, url, merge });
        });
        app.add_action(&action);
    }
}

pub fn open(target: Target) {
    let Some(a) = app::try_get() else { return };
    a.present();
    if a.state.borrow().phase != app::Phase::LoggedIn {
        a.queue_activity(target);
        return;
    }
    let Target { account, url, merge } = target;
    if !account.is_empty() && account != app::cache_account() {
        util::open_url(&url);
        return;
    }
    let known = {
        let s = a.state.borrow();
        s.review_requests.iter().chain(s.my_prs.iter()).find(|i| i.url == url).map(|i| i.route())
    };
    let route = known.or_else(|| util::parse_github_url(&url, false).filter(|_| a.state.borrow().forge.is_none()));
    let Some(route) = route else {
        util::open_url(&url);
        return;
    };
    let pull = match &route {
        Route::Pr(r) if merge => Some(r.clone()),
        _ => None,
    };
    app::open(route, false);
    if let Some(r) = pull {
        crate::ui::pr::wanted_merge::request(r);
    }
}
