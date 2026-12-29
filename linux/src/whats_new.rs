use std::cmp::Ordering;
use std::sync::LazyLock;
use std::time::Duration;

use regex::Regex;

use crate::jira::entities::decode_entities;
use crate::settings;
use crate::updater::compare;

pub const URL: &str = "https://pullyard.app/changelog.html";
const BUNDLED: &str = include_str!("../../docs/changelog.html");
const PLATFORM: &str = "linux";
const MAX_BYTES: usize = 2 * 1024 * 1024;
const TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    New,
    Improved,
    Fixed,
    Security,
    Note,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Item {
    pub headline: Option<String>,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Group {
    pub kind: Kind,
    pub title: String,
    pub items: Vec<Item>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Release {
    pub version: String,
    pub date: Option<String>,
    pub title: String,
    pub lede: String,
    pub groups: Vec<Group>,
}

impl Release {
    pub fn count(&self) -> usize {
        self.groups.iter().map(|g| g.items.len()).sum()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Load {
    pub release: Option<Release>,
    pub loaded: bool,
}

fn rx(pattern: &str) -> Regex {
    Regex::new(&format!("(?is){pattern}")).expect("changelog pattern")
}

static OPEN_RX: LazyLock<Regex> = LazyLock::new(|| rx(r#"<article\s+class="release"\s+id="v([^"]+)"\s*>"#));
static EDGE_RX: LazyLock<Regex> = LazyLock::new(|| rx(r"<article\b|</article>"));
static HEADING_RX: LazyLock<Regex> = LazyLock::new(|| rx("<h2[^>]*>(.*?)</h2>"));
static LEDE_RX: LazyLock<Regex> = LazyLock::new(|| rx(r#"<p\s+class="lede"[^>]*>(.*?)</p>"#));
static TIME_RX: LazyLock<Regex> = LazyLock::new(|| rx("<time[^>]*>(.*?)</time>"));
static GROUP_RX: LazyLock<Regex> = LazyLock::new(|| rx(r#"<div\s+class="group(?:\s+([^"]*))?"[^>]*>\s*<h3[^>]*>(.*?)</h3>(.*?)</div>"#));
static ITEM_RX: LazyLock<Regex> = LazyLock::new(|| rx(r"<li\b([^>]*)>(.*?)</li>"));
static OS_RX: LazyLock<Regex> = LazyLock::new(|| rx(r#"\bdata-os="([^"]*)""#));
static HEADLINE_RX: LazyLock<Regex> = LazyLock::new(|| rx(r"^\s*<b>(.*?)</b>(.*)$"));
static BADGE_RX: LazyLock<Regex> = LazyLock::new(|| rx(r#"<span\s+class="os"[^>]*>.*?</span>"#));
static BREAK_RX: LazyLock<Regex> = LazyLock::new(|| rx(r"<br\s*/?>"));
static TAG_RX: LazyLock<Regex> = LazyLock::new(|| rx("<[^>]+>"));

pub fn link_to(version: &str) -> String {
    format!("{URL}#v{version}")
}

fn articles(html: &str) -> Vec<(&str, &str)> {
    OPEN_RX
        .captures_iter(html)
        .filter_map(|c| {
            let rest = &html[c.get(0)?.end()..];
            let edge = EDGE_RX.find(rest).filter(|e| e.as_str().starts_with("</"))?;
            Some((c.get(1)?.as_str(), &rest[..edge.start()]))
        })
        .collect()
}

fn versions(html: &str) -> Vec<&str> {
    articles(html).into_iter().map(|(v, _)| v).collect()
}

pub fn exact(html: &str, version: &str, platform: &str) -> Option<Release> {
    articles(html).into_iter().find(|(v, _)| *v == version).and_then(|(v, body)| read(v, body, platform))
}

pub fn latest(html: &str, version: &str, platform: &str) -> Option<Release> {
    let mut found: Vec<(&str, &str)> = articles(html).into_iter().filter(|(v, _)| compare(v, version) != Ordering::Greater).collect();
    found.sort_by(|(a, _), (b, _)| compare(b, a));
    found.into_iter().find_map(|(v, body)| read(v, body, platform))
}

fn read(version: &str, body: &str, platform: &str) -> Option<Release> {
    let first = |rx: &Regex| rx.captures(body).map(|c| plain(&c[1])).filter(|t| !t.is_empty());
    let groups: Vec<Group> = GROUP_RX
        .captures_iter(body)
        .map(|g| Group {
            kind: kind(g.get(1).map_or("", |m| m.as_str())),
            title: plain(&g[2]),
            items: ITEM_RX.captures_iter(&g[3]).filter(|li| is_for(&li[1], platform)).map(|li| item(&li[2])).filter(|i| !i.text.is_empty()).collect(),
        })
        .filter(|g| !g.items.is_empty())
        .collect();
    (!groups.is_empty()).then(|| Release {
        version: version.to_string(),
        date: first(&TIME_RX),
        title: first(&HEADING_RX).unwrap_or_else(|| format!("{} {version}", crate::brand::APP_NAME)),
        lede: first(&LEDE_RX).unwrap_or_default(),
        groups,
    })
}

fn is_for(attributes: &str, platform: &str) -> bool {
    let Some(os) = OS_RX.captures(attributes) else { return true };
    os[1].split_whitespace().any(|n| n.eq_ignore_ascii_case(platform) || n.eq_ignore_ascii_case("all"))
}

fn kind(classes: &str) -> Kind {
    match classes.split_whitespace().next() {
        Some("g-new") => Kind::New,
        Some("g-improved") => Kind::Improved,
        Some("g-fixed") => Kind::Fixed,
        Some("g-security") => Kind::Security,
        _ => Kind::Note,
    }
}

fn item(html: &str) -> Item {
    let html = BADGE_RX.replace_all(html, "");
    if let Some(split) = HEADLINE_RX.captures(&html) {
        let (head, rest) = (plain(&split[1]), plain(&split[2]));
        if !rest.is_empty() && head.ends_with(['.', ':', '!', '?']) {
            return Item { headline: Some(head.strip_suffix('.').unwrap_or(&head).to_string()), text: rest };
        }
    }
    Item { headline: None, text: plain(&html) }
}

fn plain(html: &str) -> String {
    let text = BREAK_RX.replace_all(html, " ");
    let text = decode_entities(&TAG_RX.replace_all(&text, ""));
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn bundled_exact(html: &str, version: &str) -> Option<Load> {
    versions(html).contains(&version).then(|| Load { release: exact(html, version, PLATFORM), loaded: true })
}

fn answer(page: Option<String>, read: impl FnOnce(&str) -> Option<Release>) -> Load {
    match page.filter(|html| html.len() <= MAX_BYTES && !versions(html).is_empty()) {
        Some(html) => Load { release: read(&html), loaded: true },
        None => Load { release: None, loaded: false },
    }
}

async fn remote() -> Option<String> {
    let mut probe = crate::diagnostics::begin_rest("GET", URL);
    let request = crate::api::http_client().get(URL).header("Cache-Control", "no-cache, no-store").timeout(TIMEOUT);
    let mut response = request.send().await.ok()?;
    probe.response(response.status().as_u16(), response.headers());
    if response.status().as_u16() != 200 {
        return None;
    }
    let mut bytes = vec![];
    while let Some(chunk) = response.chunk().await.ok()? {
        bytes.extend_from_slice(&chunk);
        if bytes.len() > MAX_BYTES {
            return None;
        }
    }
    probe.body(bytes.len());
    String::from_utf8(bytes).ok()
}

pub async fn load_exact(version: &'static str) -> Load {
    match bundled_exact(BUNDLED, version) {
        Some(load) => load,
        None => answer(crate::rt::run(remote()).await, |html| exact(html, version, PLATFORM)),
    }
}

pub async fn load_latest(version: &'static str) -> Load {
    match latest(BUNDLED, version, PLATFORM) {
        Some(release) => Load { release: Some(release), loaded: true },
        None => answer(crate::rt::run(remote()).await, |html| latest(html, version, PLATFORM)),
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
    Nothing,
    Store,
    Load,
}

pub fn decide(current: &str, stored: Option<&str>, development: bool, had_settings: bool) -> Step {
    if development {
        return Step::Nothing;
    }
    match stored.filter(|s| !s.trim().is_empty()) {
        None if had_settings => Step::Load,
        Some(s) if compare(s, current) == Ordering::Less => Step::Load,
        _ => Step::Store,
    }
}

pub fn is_development(version: &str) -> bool {
    cfg!(debug_assertions) || version.contains('-')
}

pub fn store(current: &str) {
    if settings::read(|s| s.whats_new_version.as_deref() != Some(current)) {
        settings::update(|s| s.whats_new_version = Some(current.to_string()));
    }
}

pub async fn check(current: &'static str) -> Option<Release> {
    let had_settings = settings::existed();
    let stored = settings::read(|s| s.whats_new_version.clone());
    match decide(current, stored.as_deref(), is_development(current), had_settings) {
        Step::Nothing => None,
        Step::Store => {
            store(current);
            None
        }
        Step::Load => {
            let load = load_exact(current).await;
            if load.loaded && load.release.is_none() {
                store(current);
            }
            load.release
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const HEAD: &str = "<time class=\"date\">May 1, 2026</time><h2>Big &amp; new</h2><p class=\"lede\">All\n  of it.</p>";

    fn article(version: &str, groups: &str, extra: &str) -> String {
        format!("<article class=\"release\" id=\"v{version}\">{extra}{groups}</article>")
    }

    fn group(kind: &str, title: &str, items: &[&str]) -> String {
        format!("<div class=\"group {kind}\">\n<h3><i></i>{title}</h3><ul>{}</ul></div>", items.join("\n"))
    }

    fn one(version: &str) -> String {
        article(version, &group("g-new", "New", &["<li>a</li>"]), "")
    }

    #[test]
    fn reads_every_group_in_order() {
        let groups = [("g-new", "New"), ("g-improved", "Improved"), ("g-fixed", "Fixed"), ("g-security", "Security"), ("g-note", "Note")].map(|(k, t)| group(k, t, &["<li>a</li>"])).concat() + &group("other", "Something", &["<li>f</li><li>g</li>"]);
        let r = exact(&article("1.2.0", &groups, HEAD), "1.2.0", PLATFORM).unwrap();
        assert_eq!(r.groups.iter().map(|g| g.kind).collect::<Vec<_>>(), [Kind::New, Kind::Improved, Kind::Fixed, Kind::Security, Kind::Note, Kind::Note]);
        assert_eq!(r.groups[5].title, "Something");
        assert_eq!(r.count(), 7);
        assert_eq!((r.version.as_str(), r.date.as_deref(), r.title.as_str(), r.lede.as_str()), ("1.2.0", Some("May 1, 2026"), "Big & new", "All of it."));
    }

    #[test]
    fn keeps_only_items_for_this_platform() {
        let items = ["<li data-os=\"mac\">mac</li>", "<li data-os=\"mac windows linux\">three</li>", "<li data-os=\"windows\">win</li>", "<li data-os=\"all\">all</li>", "<li>none</li>"];
        let html = article("1.0", &(group("g-new", "New", &items) + &group("g-fixed", "Fixed", &["<li data-os=\"mac\">x</li>"])), "");
        let r = exact(&html, "1.0", PLATFORM).unwrap();
        assert_eq!(r.groups.len(), 1);
        assert_eq!(r.groups[0].items.iter().map(|i| i.text.as_str()).collect::<Vec<_>>(), ["three", "all", "none"]);
        assert_eq!(exact(&html, "1.0", "windows").unwrap().count(), 4);
        assert!(exact(&article("1.0", &group("g-new", "New", &["<li data-os=\"mac\">x</li>"]), ""), "1.0", PLATFORM).is_none());
    }

    #[test]
    fn splits_the_headline() {
        for (html, headline, text) in [
            ("<b>Drafts are kept.</b> They come back.", Some("Drafts are kept"), "They come back."),
            ("<b>Really?</b> Yes.", Some("Really?"), "Yes."),
            ("<b>Now:</b> this", Some("Now:"), "this"),
            ("<b>Search in chat</b> finds text.", None, "Search in chat finds text."),
            ("<b>Only a headline.</b>", None, "Only a headline."),
            ("Uses <code>a &lt;b&gt;</code> &#8984;K&hellip; and\n   <a href=\"x\">more</a>&nbsp;", None, "Uses a <b> ⌘K… and more"),
            ("<span class=\"os\">Linux</span><b>Tray.</b> Closes to the tray.", Some("Tray"), "Closes to the tray."),
            ("<span class=\"os\">Linux</span>Faster start", None, "Faster start"),
        ] {
            assert_eq!(item(html), Item { headline: headline.map(str::to_string), text: text.into() }, "{html}");
        }
    }

    #[test]
    fn broken_pages_give_nothing() {
        for html in [
            "",
            "<html><body>Sign in to the hotel network</body></html>",
            "<article class=\"release\" id=\"v1.0\"><div class=\"group g-new\"><h3>New</h3><ul><li>a</li>",
            "<article class=\"release\" id=\"v1.0\"><h2>x</h2></article>",
            "<article class=\"release\" id=\"v1.0\"><div class=\"group g-new\"><h3>New</h3><ul><li>a</ul></div></article>",
        ] {
            assert!(exact(html, "1.0", PLATFORM).is_none() && latest(html, "1.0", PLATFORM).is_none(), "{html}");
        }
    }

    #[test]
    fn an_unclosed_release_does_not_swallow_the_next_one() {
        let html = format!("<article class=\"release\" id=\"v2.0\"><h2>Broken</h2>{}", one("1.0"));
        assert!(exact(&html, "2.0", PLATFORM).is_none());
        assert_eq!(latest(&html, "2.0", PLATFORM).unwrap().version, "1.0");
    }

    #[test]
    fn picks_the_exact_or_the_newest_version_at_or_below() {
        let html = one("2.9.0") + &one("2.16.0") + &one("2.15.0") + &article("2.15.1", &group("g-new", "New", &["<li data-os=\"mac\">x</li>"]), "");
        let newest = |v: &str| latest(&html, v, PLATFORM).map(|r| r.version);
        assert!(exact(&html, "2.15", PLATFORM).is_none());
        assert_eq!(newest("2.15.2").as_deref(), Some("2.15.0"));
        assert_eq!(newest("2.10.0").as_deref(), Some("2.9.0"));
        assert_eq!(newest("2.8.0"), None);
        let r = exact(&html, "2.15.0", PLATFORM).unwrap();
        assert_eq!((r.title.as_str(), r.date), ("PullYard 2.15.0", None));
    }

    #[test]
    fn decides_at_start() {
        for (stored, development, had_settings, expected) in [
            (None, true, true, Step::Nothing),
            (Some("2.0.0"), true, true, Step::Nothing),
            (None, false, false, Step::Store),
            (None, false, true, Step::Load),
            (Some("2.9.0"), false, true, Step::Load),
            (Some("2.15.0"), false, true, Step::Store),
            (Some("2.16.0"), false, true, Step::Store),
        ] {
            assert_eq!(decide("2.15.0", stored, development, had_settings), expected, "{stored:?}");
        }
        assert!(is_development("2.16.0-dev"));
    }

    #[test]
    fn asks_the_site_only_when_the_bundled_page_lacks_the_version() {
        let bundled = one("1.0") + &article("1.1", &group("g-new", "New", &["<li data-os=\"mac\">a</li>"]), "");
        assert_eq!(bundled_exact(&bundled, "1.0").unwrap().release.unwrap().version, "1.0");
        assert_eq!(bundled_exact(&bundled, "1.1"), Some(Load { release: None, loaded: true }));
        assert_eq!(bundled_exact(&bundled, "2.0"), None);
        let site = |page: Option<String>, v: &str| answer(page, |html| exact(html, v, PLATFORM));
        assert_eq!(site(Some(one("2.0")), "2.0").release.unwrap().version, "2.0");
        assert_eq!(site(Some(one("2.0")), "2.1"), Load { release: None, loaded: true });
        assert!(!site(None, "2.0").loaded);
        assert!(!site(Some("<html>Sign in to the hotel network</html>".into()), "2.0").loaded);
        assert!(!site(Some(one("2.0") + &" ".repeat(MAX_BYTES)), "2.0").loaded);
    }

    #[test]
    fn the_real_changelog_has_items_for_linux() {
        let all = versions(BUNDLED);
        assert_eq!(all.len(), BUNDLED.matches("<article class=\"release\"").count());
        assert!(latest(BUNDLED, all[0], PLATFORM).is_some_and(|r| r.count() > 0 && r.date.is_some()));
        for r in all.iter().filter_map(|v| exact(BUNDLED, v, PLATFORM)) {
            assert!(r.groups.iter().flat_map(|g| &g.items).all(|i| !i.text.contains('<')), "{}", r.version);
        }
        let r = exact(BUNDLED, "2.15.0", PLATFORM).unwrap();
        assert_eq!(r.groups.iter().map(|g| g.kind).collect::<Vec<_>>(), [Kind::New, Kind::Improved, Kind::Fixed]);
        assert!(r.groups[0].items.iter().any(|i| i.headline.as_deref() == Some("Drafts are kept")));
        assert!(exact(BUNDLED, "2.11.0", PLATFORM).is_none() && exact(BUNDLED, "2.11.0", "mac").is_some());
        assert_eq!(link_to("2.15.0"), "https://pullyard.app/changelog.html#v2.15.0");
    }
}
