use crate::api::models::{Actor, ReviewThread, TimelineItem};

const KNOWN: [&str; 11] = [
    "coderabbitai",
    "copilot",
    "copilot-pull-request-reviewer",
    "copilot-swe-agent",
    "github-actions",
    "dependabot",
    "renovate",
    "codecov",
    "sonarcloud",
    "vercel",
    "netlify",
];

pub fn is_bot_login(login: &str) -> bool {
    let login = login.to_lowercase();
    login.ends_with("[bot]") || KNOWN.contains(&login.strip_suffix("-bot").unwrap_or(&login))
}

pub fn is_bot(actor: Option<&Actor>) -> bool {
    actor.is_some_and(|a| a.typename.as_deref() == Some("Bot") || is_bot_login(&a.login))
}

fn has_person(thread: &ReviewThread) -> bool {
    thread.comments.nodes.iter().any(|c| !is_bot(c.author.as_ref()))
}

pub fn thread_collapses(thread: &ReviewThread) -> bool {
    !thread.comments.nodes.is_empty() && !has_person(thread)
}

pub fn item_collapses(item: &TimelineItem, threads: &[&ReviewThread]) -> bool {
    match item.typename.as_str() {
        "IssueComment" => is_bot(item.author.as_ref()),
        "PullRequestReview" => {
            let shown = !threads.is_empty() || !item.body_html.as_deref().unwrap_or("").trim().is_empty();
            is_bot(item.author.as_ref()) && shown && !threads.iter().any(|t| has_person(t))
        }
        _ => false,
    }
}

pub fn button(count: usize) -> String {
    if count == 0 {
        return String::new();
    }
    format!(
        "<div class=\"botbar\"><button data-bots class=\"bots-hide\" title=\"Collapse comments from CodeRabbit, Copilot, CI and other bots\">Hide bots ({count})</button><button data-bots class=\"bots-show\" title=\"Comments from bots are collapsed to one line\">Show bots ({count})</button></div>"
    )
}

pub const LATEST_ANCHOR: &str = "<div id=\"py-latest\"></div>";

pub const CSS: &str = ".botbar{display:flex;justify-content:flex-end;margin:0 0 16px}
.bots-show,.hide-bots .bots-hide{display:none}.hide-bots .bots-show{display:inline-block}
#py-latest{scroll-margin-top:12px}
.hide-bots .item[data-bot] .head{cursor:pointer}.hide-bots .item[data-bot] .head:focus-visible{outline:2px solid var(--link);outline-offset:-2px}
.hide-bots .item[data-bot]:not(.open) .head{border-bottom:0}.hide-bots .item[data-bot]:not(.open) .head~*{display:none}
";

pub const SCRIPT: &str = "
function pyHides(){return document.body.classList.contains('hide-bots')}
function pyHead(e){return pyHides()?e.closest('.item[data-bot]>.box>.head'):null}
function pyToggle(i,open){i.classList.toggle('open',open);var h=i.querySelector('.head');if(h)h.setAttribute('aria-expanded',i.classList.contains('open')?'true':'false')}
function pyReveal(e){var i=e.closest('.item[data-bot]');if(i&&pyHides())pyToggle(i,true);for(var d=e.closest('details');d;d=d.parentElement&&d.parentElement.closest('details'))d.open=true}
function pyOpen(){return pyHides()?[].map.call(document.querySelectorAll('.item[data-bot].open,details[data-bot][open]'),function(e){return e.getAttribute('data-key')}):[]}
function pyBots(hide,keep){keep=keep||[];document.body.classList.toggle('hide-bots',hide);
document.querySelectorAll('.item[data-bot]').forEach(function(i){var h=i.querySelector('.head');pyToggle(i,hide&&keep.indexOf(i.getAttribute('data-key'))>=0);if(!h)return;if(hide){h.setAttribute('tabindex','0');h.setAttribute('role','button')}else{h.removeAttribute('tabindex');h.removeAttribute('role');h.removeAttribute('aria-expanded')}});
document.querySelectorAll('details[data-bot]').forEach(function(d){d.open=hide?keep.indexOf(d.getAttribute('data-key'))>=0:d.hasAttribute('data-unresolved')})}
document.addEventListener('DOMContentLoaded',function(){if(pyHides())pyBots(true)});
document.addEventListener('click',function(e){var t=e.target;if(!(t instanceof Element))return;if(t.closest('button[data-bots]')){var hide=!pyHides();pyBots(hide);post('hideBots',hide?'1':'0');return}var h=pyHead(t);if(h&&!t.closest('a[href]'))pyToggle(h.closest('.item'))});
document.addEventListener('keydown',function(e){if((e.key==='Enter'||e.key===' ')&&e.target instanceof Element&&e.target===pyHead(e.target)){e.preventDefault();pyToggle(e.target.closest('.item'))}});
";

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::models::{Nodes, ThreadComment};

    fn actor(login: &str, typename: Option<&str>) -> Actor {
        Actor { login: login.into(), typename: typename.map(str::to_string), ..Default::default() }
    }

    fn thread(authors: &[&str]) -> ReviewThread {
        let comment = |login: &&str| ThreadComment { id: "c".into(), author: Some(actor(login, None)), body: String::new(), body_html: String::new(), created_at: chrono::Utc::now(), diff_hunk: None, pull_request_review: None };
        ReviewThread {
            id: "t".into(),
            is_resolved: false,
            is_outdated: false,
            path: "a.rs".into(),
            line: None,
            original_line: None,
            diff_side: "RIGHT".into(),
            viewer_can_resolve: false,
            viewer_can_unresolve: false,
            viewer_can_reply: false,
            comments: Nodes { nodes: authors.iter().map(comment).collect(), total_count: None },
        }
    }

    fn item(typename: &str, login: &str, body: &str) -> TimelineItem {
        serde_json::from_value(serde_json::json!({ "__typename": typename, "id": "i", "author": { "login": login }, "bodyHTML": body })).unwrap()
    }

    #[test]
    fn bots_are_known_by_type_suffix_or_name() {
        assert!(is_bot(Some(&actor("acme-helper", Some("Bot")))));
        for login in ["anything[bot]", "CodeRabbitAI", "coderabbitai", "Copilot", "copilot-pull-request-reviewer", "github-actions", "renovate-bot", "sonarcloud", "vercel", "netlify"] {
            assert!(is_bot_login(login), "{login}");
        }
        for login in ["sam", "abbot", "robot", "copilot-fan", "my-bot", "dependabot2", ""] {
            assert!(!is_bot_login(login), "{login}");
        }
        assert!(!is_bot(None) && !is_bot(Some(&actor("sam", Some("User")))));
    }

    #[test]
    fn a_thread_with_a_person_stays_open() {
        let (bots, mixed, empty) = (thread(&["coderabbitai"]), thread(&["copilot", "sam"]), thread(&[]));
        assert!(thread_collapses(&bots) && !thread_collapses(&mixed) && !thread_collapses(&empty));
        assert!(item_collapses(&item("PullRequestReview", "coderabbitai", ""), &[&bots]));
        assert!(!item_collapses(&item("PullRequestReview", "coderabbitai", "<p>x</p>"), &[&bots, &mixed]));
        assert!(!item_collapses(&item("PullRequestReview", "coderabbitai", " "), &[]));
        assert!(item_collapses(&item("IssueComment", "codecov[bot]", "<p>x</p>"), &[]));
        assert!(!item_collapses(&item("IssueComment", "sam", "<p>x</p>"), &[]));
        assert!(!item_collapses(&item("LabeledEvent", "codecov[bot]", ""), &[]));
    }

    #[test]
    fn no_button_without_bots() {
        assert_eq!(button(0), "");
        let html = button(3);
        assert!(html.contains("Hide bots (3)") && html.contains("Show bots (3)"));
    }
}
