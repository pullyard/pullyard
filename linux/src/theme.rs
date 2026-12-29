use std::cell::{Cell, RefCell};
use std::collections::HashSet;


use crate::brand;
use crate::settings;
use crate::signal::Signal;

pub const ACCENTS: &[&str] = &["accent", "sky", "violet", "coral", "green", "red", "amber", "teal", "indigo", "slate", "orange", "muted"];

struct Palette {
    entries: &'static [(&'static str, &'static str)],
}

const BRAND_LIGHT: Palette = Palette {
    entries: &[
        ("window", "#F5F6F8"),
        ("sidebar", "#EEF0F3"),
        ("list", "#FAFBFC"),
        ("panel", "#FFFFFF"),
        ("raised", "#FFFFFF"),
        ("sunken", "#F0F2F5"),
        ("bar", "#F3F4F7"),
        ("line", "alpha(#14171F, 0.09)"),
        ("line_strong", "alpha(#14171F, 0.16)"),
        ("text", "#14171F"),
        ("muted", "#4E5563"),
        ("dim", "#5D6577"),
        ("accent", "#1F74AD"),
        ("sky", brand::SKY.0),
        ("violet", "#6A57C8"),
        ("coral", brand::CORAL.0),
        ("green", brand::GREEN.0),
        ("red", "#C2412F"),
        ("amber", brand::AMBER.0),
        ("teal", "#23877A"),
        ("indigo", "#4E5BC4"),
        ("slate", "#6B7280"),
        ("orange", "#C8691C"),
        ("selection", "#2F6FE0"),
        ("add_bg", "alpha(#2E8A57, 0.11)"),
        ("del_bg", "alpha(#C2412F, 0.10)"),
        ("hunk_bg", "alpha(#1F7FB8, 0.08)"),
        ("add_text", "#1E5A3A"),
        ("del_text", "#7A2A20"),
        ("hunk_text", "#1F6E9E"),
        ("gutter", "#666C7A"),
        ("link", "#1F6FA3"),
        ("accent_fill", "#1D70A6"),
        ("coral_ink", "#B8412F"),
        ("coral_fill", "#C24533"),
        ("on_coral", "#FFFFFF"),
        ("amber_ink", "#9A6416"),
        ("green_fill", "#2B7F50"),
        ("red_fill", "#B23A2A"),
        ("harbor_line", "alpha(#1F6FA3, 0.22)"),
        ("wake", "alpha(#1F6FA3, 0.55)"),
        ("add_word", "alpha(#2E8A57, 0.28)"),
        ("del_word", "alpha(#C2412F, 0.28)"),
        ("overlay", "#FFFFFF"),
        ("button", "#F3F4F7"),
        ("card_line", "alpha(#14171F, 0.06)"),
        ("hover", "alpha(#14171F, 0.04)"),
        ("selected", "alpha(#14171F, 0.065)"),
        ("ink_sky", "#1C6494"),
        ("ink_accent", "#1C6494"),
        ("ink_violet", "#6150B7"),
        ("ink_coral", "#A73B2B"),
        ("ink_green", "#246C44"),
        ("ink_red", "#A83829"),
        ("ink_amber", "#855613"),
        ("ink_teal", "#1C6B61"),
        ("ink_indigo", "#4A56BA"),
        ("ink_slate", "#5A606C"),
        ("ink_orange", "#934D15"),
        ("ink_muted", "#4E5563"),
        ("fill_violet", "#6A57C8"),
        ("fill_amber", "#A16A1B"),
        ("fill_teal", "#228478"),
        ("fill_indigo", "#4E5BC4"),
        ("fill_slate", "#6B7280"),
        ("fill_orange", "#B55F19"),
        ("fill_muted", "#4E5563"),
    ],
};

const BRAND_DARK: Palette = Palette {
    entries: &[
        ("window", "#0F1116"),
        ("sidebar", "#0B0C10"),
        ("list", "#0F1116"),
        ("panel", "#121419"),
        ("raised", "#191C22"),
        ("sunken", "#0B0C10"),
        ("bar", "#121419"),
        ("line", "alpha(#E8EAF0, 0.08)"),
        ("line_strong", "alpha(#E8EAF0, 0.15)"),
        ("text", "#ECEEF2"),
        ("muted", "#A3A8B4"),
        ("dim", "#8D92A4"),
        ("accent", "#5BB8EC"),
        ("sky", brand::SKY.1),
        ("violet", "#9C8FE0"),
        ("coral", brand::CORAL.1),
        ("green", brand::GREEN.1),
        ("red", "#E8746A"),
        ("amber", brand::AMBER.1),
        ("teal", "#56C2B0"),
        ("indigo", "#8C97E8"),
        ("slate", "#959AA8"),
        ("orange", "#F0904A"),
        ("selection", "#2457CF"),
        ("add_bg", "alpha(#5DBE8A, 0.10)"),
        ("del_bg", "alpha(#E8746A, 0.11)"),
        ("hunk_bg", "alpha(#5BB8EC, 0.08)"),
        ("add_text", "#C2E9D2"),
        ("del_text", "#F3C4BE"),
        ("hunk_text", "#8CCBEE"),
        ("gutter", "#848A9B"),
        ("link", "#5BB8EC"),
        ("accent_fill", "#1D70A6"),
        ("coral_ink", "#EE6F5F"),
        ("coral_fill", "#EE6F5F"),
        ("on_coral", "#1A0B09"),
        ("amber_ink", "#E8B44C"),
        ("green_fill", "#2B7F50"),
        ("red_fill", "#B23A2A"),
        ("harbor_line", "alpha(#7DD3FC, 0.20)"),
        ("wake", "alpha(#7DD3FC, 0.75)"),
        ("add_word", "alpha(#5DBE8A, 0.30)"),
        ("del_word", "alpha(#E8746A, 0.30)"),
        ("overlay", "#191C22"),
        ("button", "#22262E"),
        ("card_line", "alpha(#E8EAF0, 0.06)"),
        ("hover", "alpha(#ECEEF2, 0.045)"),
        ("selected", "alpha(#ECEEF2, 0.075)"),
        ("ink_sky", "#5BB8EC"),
        ("ink_accent", "#5BB8EC"),
        ("ink_violet", "#9D91E0"),
        ("ink_coral", "#EF7667"),
        ("ink_green", "#5DBE8A"),
        ("ink_red", "#E97A70"),
        ("ink_amber", "#E8B44C"),
        ("ink_teal", "#56C2B0"),
        ("ink_indigo", "#8C97E8"),
        ("ink_slate", "#979CA9"),
        ("ink_orange", "#F0904A"),
        ("ink_muted", "#A3A8B4"),
        ("fill_violet", "#6A57C8"),
        ("fill_amber", "#A16A1B"),
        ("fill_teal", "#228478"),
        ("fill_indigo", "#4E5BC4"),
        ("fill_slate", "#6B7280"),
        ("fill_orange", "#B55F19"),
        ("fill_muted", "#4E5563"),
    ],
};

const SYSTEM_LIGHT: Palette = Palette {
    entries: &[
        ("window", "@window_bg_color"),
        ("sidebar", "@window_bg_color"),
        ("list", "@view_bg_color"),
        ("panel", "@view_bg_color"),
        ("raised", "@card_bg_color"),
        ("sunken", "alpha(@window_fg_color, 0.04)"),
        ("bar", "@headerbar_bg_color"),
        ("line", "alpha(@window_fg_color, 0.10)"),
        ("line_strong", "alpha(@window_fg_color, 0.18)"),
        ("text", "@window_fg_color"),
        ("muted", "alpha(@window_fg_color, 0.65)"),
        ("dim", "alpha(@window_fg_color, 0.45)"),
        ("accent", "@accent_color"),
        ("sky", "@blue_4"),
        ("violet", "@purple_4"),
        ("coral", "@red_3"),
        ("green", "@success_color"),
        ("red", "@error_color"),
        ("amber", "@warning_color"),
        ("teal", "mix(@blue_5, @green_5, 0.55)"),
        ("indigo", "mix(@blue_5, @purple_4, 0.4)"),
        ("slate", "@dark_1"),
        ("orange", "@orange_4"),
        ("selection", "@accent_bg_color"),
        ("add_bg", "alpha(@success_color, 0.14)"),
        ("del_bg", "alpha(@error_color, 0.14)"),
        ("hunk_bg", "alpha(@accent_color, 0.08)"),
        ("add_text", "@window_fg_color"),
        ("del_text", "@window_fg_color"),
        ("hunk_text", "alpha(@window_fg_color, 0.65)"),
        ("gutter", "alpha(@window_fg_color, 0.4)"),
        ("link", "@accent_color"),
        ("accent_fill", "@accent_bg_color"),
        ("coral_ink", "@red_4"),
        ("coral_fill", "@red_4"),
        ("on_coral", "#FFFFFF"),
        ("amber_ink", "mix(@warning_color, @window_fg_color, 0.35)"),
        ("green_fill", "@success_bg_color"),
        ("red_fill", "@destructive_bg_color"),
        ("harbor_line", "alpha(@accent_color, 0.22)"),
        ("wake", "alpha(@accent_color, 0.55)"),
        ("add_word", "alpha(@success_color, 0.30)"),
        ("del_word", "alpha(@error_color, 0.30)"),
    ],
};

const SYSTEM_DARK: Palette = Palette {
    entries: &[
        ("window", "@window_bg_color"),
        ("sidebar", "@window_bg_color"),
        ("list", "@view_bg_color"),
        ("panel", "@view_bg_color"),
        ("raised", "@card_bg_color"),
        ("sunken", "alpha(@window_fg_color, 0.04)"),
        ("bar", "@headerbar_bg_color"),
        ("line", "alpha(@window_fg_color, 0.10)"),
        ("line_strong", "alpha(@window_fg_color, 0.18)"),
        ("text", "@window_fg_color"),
        ("muted", "alpha(@window_fg_color, 0.65)"),
        ("dim", "alpha(@window_fg_color, 0.45)"),
        ("accent", "@accent_color"),
        ("sky", "@blue_2"),
        ("violet", "@purple_2"),
        ("coral", "@red_1"),
        ("green", "@success_color"),
        ("red", "@error_color"),
        ("amber", "@warning_color"),
        ("teal", "mix(@blue_2, @green_2, 0.55)"),
        ("indigo", "mix(@blue_2, @purple_1, 0.4)"),
        ("slate", "@light_5"),
        ("orange", "@orange_2"),
        ("selection", "@accent_bg_color"),
        ("add_bg", "alpha(@success_color, 0.14)"),
        ("del_bg", "alpha(@error_color, 0.14)"),
        ("hunk_bg", "alpha(@accent_color, 0.08)"),
        ("add_text", "@window_fg_color"),
        ("del_text", "@window_fg_color"),
        ("hunk_text", "alpha(@window_fg_color, 0.65)"),
        ("gutter", "alpha(@window_fg_color, 0.4)"),
        ("link", "@accent_color"),
        ("accent_fill", "@accent_bg_color"),
        ("coral_ink", "@red_1"),
        ("coral_fill", "@red_2"),
        ("on_coral", "#1A0B09"),
        ("amber_ink", "mix(@warning_color, @window_fg_color, 0.15)"),
        ("green_fill", "@success_bg_color"),
        ("red_fill", "@destructive_bg_color"),
        ("harbor_line", "alpha(@accent_color, 0.22)"),
        ("wake", "alpha(@accent_color, 0.55)"),
        ("add_word", "alpha(@success_color, 0.30)"),
        ("del_word", "alpha(@error_color, 0.30)"),
    ],
};

thread_local! {
    static PALETTE_PROVIDER: gtk::CssProvider = gtk::CssProvider::new();
    static APP_PROVIDER: gtk::CssProvider = gtk::CssProvider::new();
    static DYNAMIC_PROVIDER: gtk::CssProvider = gtk::CssProvider::new();
    static DYNAMIC: RefCell<(HashSet<String>, String)> = RefCell::new((HashSet::new(), String::new()));
    static DYNAMIC_PENDING: Cell<bool> = const { Cell::new(false) };
    static CHANGED: Signal<()> = Signal::new();
}

pub fn is_brand() -> bool {
    settings::read(|s| s.theme_style != "system")
}

pub fn is_dark() -> bool {
    adw::StyleManager::default().is_dark()
}

pub fn is_high_contrast() -> bool {
    adw::StyleManager::default().is_high_contrast()
}

pub fn brand_active() -> bool {
    is_brand() && !is_high_contrast()
}

pub fn on_change(f: impl Fn(&()) -> bool + 'static) {
    CHANGED.with(|s| s.connect(f));
}

fn libadwaita_has_css_vars() -> bool {
    adw::major_version() > 1 || adw::minor_version() >= 6
}

fn current_palette() -> &'static Palette {
    match (brand_active(), is_dark()) {
        (true, false) => &BRAND_LIGHT,
        (true, true) => &BRAND_DARK,
        (false, false) => &SYSTEM_LIGHT,
        (false, true) => &SYSTEM_DARK,
    }
}

fn entry(palette: &'static Palette, name: &str) -> Option<&'static str> {
    palette.entries.iter().find(|(k, _)| *k == name).map(|(_, v)| *v)
}

pub fn token_hex(name: &str) -> Option<&'static str> {
    entry(current_palette(), name).filter(|v| v.starts_with('#'))
}

fn brand_palette(dark: bool) -> &'static Palette {
    if dark {
        &BRAND_DARK
    } else {
        &BRAND_LIGHT
    }
}

pub fn brand_hex(name: &str, dark: bool) -> &'static str {
    entry(brand_palette(dark), name).filter(|v| v.starts_with('#')).unwrap_or("#808080")
}

pub fn brand_web(name: &str, dark: bool) -> String {
    web_color(entry(brand_palette(dark), name).unwrap_or("#808080"))
}

fn web_color(value: &str) -> String {
    let Some((hex, opacity)) = value.strip_prefix("alpha(").and_then(|v| v.strip_suffix(')')).and_then(|v| v.split_once(", ")) else { return value.to_string() };
    let (r, g, b) = brand::rgb(hex);
    let byte = |v: f64| (v * 255.0).round() as u8;
    format!("rgba({},{},{},{opacity})", byte(r), byte(g), byte(b))
}

fn role_css(brand: bool) -> String {
    let mut css = String::new();
    for name in ACCENTS {
        let (fill, on) = fill_token(name);
        let (ink, fg, fill, on) = if brand {
            let ink = format!("ink_{name}");
            let own = format!("fill_{name}");
            if entry(&BRAND_LIGHT, &own).is_some() {
                (ink.clone(), ink, own, "on_fill")
            } else {
                (ink.clone(), ink, fill.to_string(), on)
            }
        } else {
            (ink_token(name).to_string(), name.to_string(), fill.to_string(), on)
        };
        css.push_str(&format!("@define-color sy_as_ink_{name} @sy_{ink};\n@define-color sy_as_text_{name} @sy_{fg};\n@define-color sy_as_fill_{name} @sy_{fill};\n@define-color sy_as_on_{name} @sy_{on};\n"));
        let (decor, decor_ink) = if brand { ("muted", "muted") } else { (*name, ink_token(name)) };
        css.push_str(&format!("@define-color sy_decor_{name} @sy_{decor};\n@define-color sy_decor_ink_{name} @sy_{decor_ink};\n"));
    }
    css
}

fn palette_css() -> String {
    let brand = brand_active();
    let palette = current_palette();
    let mut css = String::new();
    for (k, v) in palette.entries {
        css.push_str(&format!("@define-color sy_{k} {v};\n"));
    }
    let dark = is_dark();
    let status_inks = if brand {
        [("green", "#23703F"), ("sky", "@sy_link"), ("muted", "@sy_muted")]
    } else {
        [("green", "mix(@success_color, @window_fg_color, 0.35)"), ("sky", "mix(@accent_color, @window_fg_color, 0.2)"), ("muted", "alpha(@window_fg_color, 0.8)")]
    };
    for (name, ink) in status_inks {
        css.push_str(&if dark {
            format!("@define-color sy_status_{name} @sy_{name};\n@define-color sy_status_{name}_bg alpha(@sy_{name}, 0.14);\n")
        } else {
            format!("@define-color sy_status_{name} {ink};\n@define-color sy_status_{name}_bg mix(@sy_raised, @sy_status_{name}, 0.08);\n")
        });
    }
    for (name, pair) in [("sky", brand::SKY), ("violet", brand::VIOLET), ("coral", brand::CORAL), ("green", brand::GREEN), ("amber", brand::AMBER)] {
        css.push_str(&format!("@define-color sy_brand_{name} {};\n", brand::pick(pair, dark)));
    }
    let (mark_violet, mark_sky, mark_coral) = (brand::MARK_VIOLET, brand::MARK_SKY, brand::MARK_CORAL);
    css.push_str(&format!("@define-color sy_mark_violet {mark_violet};\n@define-color sy_mark_sky {mark_sky};\n@define-color sy_mark_coral {mark_coral};\n"));
    if is_high_contrast() {
        css.push_str("@define-color sy_line alpha(@sy_text, 0.45);\n@define-color sy_line_strong alpha(@sy_text, 0.65);\n@define-color sy_muted alpha(@sy_text, 0.85);\n@define-color sy_dim @sy_muted;\n@define-color sy_gutter @sy_muted;\n@define-color sy_harbor_line alpha(@sy_accent, 0.45);\n");
        css.push_str(".chip, .status-chip { border: 1px solid alpha(currentColor, 0.6); }\n.refresh-pill { border: 1px solid @sy_line_strong; }\n");
    }
    css.push_str("@define-color sy_ring @sy_line_strong;\n@define-color sy_on_accent @accent_fg_color;\n@define-color sy_on_fill #FFFFFF;\n");
    css.push_str(&role_css(brand));
    for (name, mark) in [("violet", mark_violet), ("sky", mark_sky), ("coral", mark_coral)] {
        css.push_str(&format!("@define-color sy_glow_{name} {};\n", if brand { "transparent" } else { mark }));
    }
    if brand {
        css.push_str("@define-color sy_sidebar_selected @sy_selected;\n@define-color sy_badge @sy_accent_fill;\n@define-color sy_on_badge @sy_on_fill;\nlist.boxed-list, .card { box-shadow: 0 0 0 1px @sy_card_line; }\n@define-color sy_welcome @sy_raised;\n");
        css.push_str(BRAND_CSS);
    } else {
        css.push_str("@define-color sy_hover alpha(@sy_text, 0.05);\n@define-color sy_selected alpha(@sy_text, 0.10);\n@define-color sy_sidebar_selected alpha(@sy_text, 0.07);\n@define-color sy_card_line transparent;\n@define-color sy_welcome alpha(@sy_coral, 0.06);\n@define-color sy_badge @sy_accent;\n@define-color sy_on_badge @sy_on_accent;\n");
    }
    if brand {
        let overrides = [
            ("window_bg_color", "@sy_window", "--window-bg-color"),
            ("window_fg_color", "@sy_text", "--window-fg-color"),
            ("view_bg_color", "@sy_panel", "--view-bg-color"),
            ("view_fg_color", "@sy_text", "--view-fg-color"),
            ("headerbar_bg_color", "@sy_bar", "--headerbar-bg-color"),
            ("headerbar_fg_color", "@sy_text", "--headerbar-fg-color"),
            ("sidebar_bg_color", "@sy_sidebar", "--sidebar-bg-color"),
            ("sidebar_fg_color", "@sy_text", "--sidebar-fg-color"),
            ("secondary_sidebar_bg_color", "@sy_list", "--secondary-sidebar-bg-color"),
            ("card_bg_color", if dark { "alpha(@sy_text, 0.045)" } else { "@sy_raised" }, "--card-bg-color"),
            ("card_fg_color", "@sy_text", "--card-fg-color"),
            ("popover_bg_color", "@sy_overlay", "--popover-bg-color"),
            ("popover_fg_color", "@sy_text", "--popover-fg-color"),
            ("dialog_bg_color", "@sy_overlay", "--dialog-bg-color"),
            ("dialog_fg_color", "@sy_text", "--dialog-fg-color"),
            ("accent_bg_color", "@sy_accent_fill", "--accent-bg-color"),
            ("accent_color", "@sy_link", "--accent-color"),
            ("destructive_bg_color", "@sy_red_fill", "--destructive-bg-color"),
            ("success_color", "@sy_green", "--success-color"),
            ("warning_color", "@sy_amber", "--warning-color"),
            ("error_color", "@sy_red", "--error-color"),
        ];
        for (name, value, _) in overrides {
            css.push_str(&format!("@define-color {name} {value};\n"));
        }
        if libadwaita_has_css_vars() {
            css.push_str(":root {\n");
            for (_, value, var) in overrides {
                css.push_str(&format!("  {var}: {value};\n"));
            }
            css.push_str("}\n");
        }
    }
    css
}

const BRAND_CSS: &str = r#"
.chat-user, .chat-tool, .chat-permission, .chat-error, .chat-welcome, .chat-composer, .inline-card { box-shadow: 0 0 0 1px @sy_line; }
.chat-tool.error, .chat-tool.denied, .inline-card.pending, .inline-card.composer { box-shadow: none; }
button.thread-next { background-color: @sy_raised; color: @sy_text; border: 1px solid @sy_line_strong; box-shadow: 0 2px 6px alpha(black, 0.18); }
button.thread-next:hover { background-color: mix(@sy_raised, @sy_text, 0.06); }
button.thread-next:active { background-color: mix(@sy_raised, @sy_text, 0.12); }
"#;

const APP_CSS: &str = r#"
.sy-text { color: @sy_text; }
.sy-muted { color: @sy_muted; }
.sy-dim { color: @sy_dim; }
.sy-mono { font-family: monospace; }
.sy-small { font-size: 0.85em; }
.sy-tiny { font-size: 0.78em; }
.sy-bold { font-weight: 600; }
.sy-title { font-size: 1.45em; font-weight: 700; }
.sy-title-num { font-size: 1.45em; color: @sy_dim; }
.sy-heading { font-weight: 600; }
.sy-sidebar-pane { background-color: @sy_sidebar; }
.sy-list-pane { background-color: @sy_list; }
.sy-panel-pane { background-color: @sy_panel; }
.sy-bar { background-color: @sy_bar; border-bottom: 1px solid @sy_line; }
.sy-bar-top { background-color: @sy_bar; border-top: 1px solid @sy_line; }
.sy-sunken { background-color: @sy_sunken; border-radius: 8px; }
.sy-raised { background-color: @sy_raised; border-radius: 10px; }
.sy-line { background-color: @sy_line; min-height: 1px; min-width: 1px; }
.sy-card { background-color: @sy_raised; border-radius: 12px; padding: 14px; box-shadow: 0 0 0 1px @sy_card_line; }
.sy-card-flat { background-color: @sy_raised; border-radius: 10px; box-shadow: 0 0 0 1px @sy_card_line; }
dialog .sy-card, dialog .sy-card-flat, dialog .sy-raised { background-color: @card_bg_color; }
list.sy-list, listview.sy-list { background-color: transparent; }
list.sy-list > row { padding: 8px 12px; margin: 0 8px; border-bottom: 1px solid @sy_line; }
list.sy-list > row:selected { background-color: @sy_selected; border-radius: 10px; border-bottom-color: transparent; }
list.sy-list:focus-within > row:selected { background-color: @sy_selection; color: @sy_on_accent; }
list.sy-list:focus-within > row:selected .sy-muted, list.sy-list:focus-within > row:selected .sy-dim { color: alpha(@sy_on_accent, 0.75); }
list.sy-list:focus-within > row:selected .sy-text { color: @sy_on_accent; }
list.sy-plain > row { padding: 4px 10px; }
list.sy-sidebar-list { background-color: transparent; }
list.sy-sidebar-list > row { padding: 5px 8px; margin: 1px 6px; border-radius: 7px; }
list.sy-sidebar-list > row:selected { background-color: @sy_sidebar_selected; box-shadow: inset 3px 0 @sy_accent; }
.sy-section-title { font-size: 0.86em; font-weight: 600; color: @sy_dim; margin: 12px 14px 4px 16px; }
.sy-count { color: @sy_muted; font-feature-settings: "tnum"; }
.chip { padding: 1px 7px; border-radius: 999px; font-size: 0.82em; font-weight: 500; }
.chip.mono { font-family: monospace; font-weight: 400; }
.chip.account-chip { padding: 0 6px; font-size: 0.74em; font-weight: 600; }
.chip.account-chip.compact { padding: 0 5px; }
.account-filter button { padding: 2px 9px; min-height: 0; border-radius: 999px; font-size: 0.85em; border: 1px solid @sy_line; background: transparent; color: @sy_muted; }
.account-filter button:checked { background-color: @sy_raised; border-color: @sy_line_strong; color: @sy_text; font-weight: 600; }
.account-filter .account-dot { min-width: 6px; min-height: 6px; border-radius: 999px; }
button.chip-button { padding: 0; min-height: 0; min-width: 0; border-radius: 999px; }
.state-dot { min-width: 22px; min-height: 22px; border-radius: 999px; }
.state-pill { padding: 3px 10px; border-radius: 999px; font-weight: 600; color: @sy_on_accent; }
.icon-tile { border-radius: 6px; }
.banner-box { border-radius: 10px; padding: 6px 10px; min-height: 28px; }
.banner-button { min-height: 24px; padding: 2px 12px; border-radius: 6px; font-size: 0.92em; font-weight: 600; }
.diff-view { background-color: @sy_panel; }
.diff-line { font-family: monospace; font-size: 12px; padding: 0; }
.diff-line.add { background-color: @sy_add_bg; }
.diff-line.del { background-color: @sy_del_bg; }
.diff-line.hunk { background-color: @sy_hunk_bg; color: @sy_muted; }
.diff-line.meta { color: @sy_muted; }
.diff-gutter { color: @sy_gutter; font-family: monospace; font-size: 12px; }
.diff-gutter.commentable:hover { color: @sy_coral; }
.diff-file-header { background-color: @sy_raised; border-top: 1px solid @sy_line; border-bottom: 1px solid @sy_line; padding: 6px 12px; margin-top: 8px; }
.diff-note { color: @sy_muted; font-size: 0.85em; padding: 8px 12px; }
.inline-card { background-color: @sy_raised; border-radius: 10px; margin: 6px 12px 6px 108px; }
.inline-card.pending { background-color: alpha(@sy_amber, 0.08); border: 1px solid alpha(@sy_amber, 0.4); }
.inline-card.composer { border: 1px solid alpha(@sy_accent, 0.5); padding: 10px; }
.composer-box { background-color: @sy_sunken; border-radius: 8px; padding: 4px; }
.composer-box textview, .composer-box textview text { background-color: transparent; }
.code-view, .code-view text { background-color: @sy_sunken; font-family: monospace; font-size: 12px; }
.blame-gutter { font-family: monospace; font-size: 11px; color: @sy_muted; background-color: alpha(@sy_text, 0.03); border-right: 1px solid @sy_line; }
.log-view text { font-family: monospace; font-size: 11px; }
.refresh-footer { border-top: 1px solid @sy_line; padding: 3px; font-size: 0.82em; color: @sy_muted; }
.tab-strip { padding: 4px 12px 0 12px; }
.tab-strip button { border-radius: 0; padding: 6px 10px; border-bottom: 2px solid transparent; background: none; box-shadow: none; }
.tab-strip button.active { border-bottom-color: @sy_accent; color: @sy_text; }
.tab-strip button:not(.active) { color: @sy_muted; }
.tab-badge { font-size: 0.78em; padding: 0 6px; border-radius: 999px; background-color: alpha(@sy_text, 0.08); }
.stack-strip { background-color: alpha(@sy_indigo, 0.06); border-radius: 9px; padding: 1px 4px; }
.stack-canvas { background-color: @sy_sunken; }
.stack-card { background-color: @sy_raised; border-radius: 10px; border: 1px solid @sy_line_strong; padding: 7px 10px; }
.stack-card.current { border: 2px solid @sy_indigo; padding: 6px 9px; }
.stack-card.compact { padding: 0; border-width: 3px; border-radius: 12px; }
.stack-card.compact.current { border-width: 8px; }
.stack-card .stack-status-bar { border-radius: 0; min-width: 14px; }
.stack-compact-num { font-size: 40px; font-weight: 700; }
.stack-compact-status { font-size: 26px; font-weight: 600; }
.stack-commit { background-color: @sy_sunken; border-radius: 5px; padding: 3px 6px; font-family: monospace; font-size: 0.82em; color: @sy_muted; }
.stack-pill { font-size: 0.74em; padding: 1px 7px; }
.stack-base-pill { background-color: @sy_raised; border: 1px solid @sy_line_strong; border-radius: 999px; padding: 0 12px; }
.stack-zoom-bar { background-color: @sy_raised; border: 1px solid @sy_line_strong; border-radius: 8px; padding: 2px 4px; }
.stack-zoom-bar button { min-height: 22px; min-width: 22px; padding: 2px 4px; }
.stack-sticky { background-color: alpha(@sy_amber, 0.16); border: 1px solid alpha(@sy_amber, 0.45); border-radius: 5px; padding: 6px 9px; }
.stack-sticky:hover { background-color: alpha(@sy_amber, 0.22); border-color: alpha(@sy_amber, 0.8); }
.stack-sticky .stack-dot { border-radius: 999px; min-width: 6px; min-height: 6px; }
.stack-note-btn { padding: 1px 3px; border-radius: 5px; }
.stack-note-btn:hover { background-color: alpha(@sy_text, 0.06); }
.stack-notes-panel { background-color: @sy_raised; border: 1px solid @sy_line_strong; border-radius: 10px; padding: 14px; box-shadow: 0 4px 12px alpha(black, 0.18); }
.stack-note-text { border: 1px solid @sy_line_strong; border-radius: 6px; padding: 6px; }
.stack-note-text, .stack-note-text text { background-color: alpha(@sy_amber, 0.10); }
listview.stack-list { background-color: transparent; padding: 12px; }
listview.stack-list > row { padding: 0; margin: 1px 0; background: none; }
.stack-row { border-radius: 7px; padding: 7px 10px; }
.stack-row:hover { background-color: @sy_line; }
.stack-row.current { background-color: alpha(@sy_indigo, 0.12); box-shadow: inset 0 0 0 1px alpha(@sy_indigo, 0.5); }
.stack-row.opening { box-shadow: inset 0 0 0 1px alpha(@sy_indigo, 0.5); }
.stack-base-row { padding: 6px 10px; }
.stack-entry .stack-entry-capsule { min-width: 12px; min-height: 5px; border-radius: 3px; }
.shimmer { background-color: alpha(@sy_text, 0.08); border-radius: 6px; animation: sy-shimmer 1.1s ease-in-out infinite alternate; }
.shimmer.wide { border-radius: 9px; }
@keyframes sy-shimmer { from { opacity: 0.45; } to { opacity: 1; } }
.chat-scroller { background-color: @sy_panel; }
.chat-user { background-color: @sy_raised; border-radius: 10px; padding: 12px; }
.chat-tool { background-color: @sy_raised; border-radius: 10px; }
.chat-tool.error { border: 1px solid alpha(@sy_red, 0.5); }
.chat-tool.denied { border: 1px solid alpha(@sy_amber, 0.5); }
.chat-permission { background-color: @sy_raised; border-left: 3px solid @sy_amber; border-radius: 8px; padding: 12px; }
.chat-error { background-color: @sy_raised; border-left: 3px solid @sy_amber; border-radius: 8px; padding: 12px; }
.chat-welcome { background-color: @sy_welcome; border-radius: 12px; padding: 16px; }
.chat-composer { background-color: @sy_raised; border-radius: 12px; padding: 10px; margin: 12px; }
.chat-composer textview, .chat-composer textview text { background-color: transparent; }
.chat-code { background-color: @sy_sunken; border-radius: 8px; padding: 8px; font-family: monospace; font-size: 12px; }
.chat-notice { color: @sy_dim; font-size: 0.82em; }
.chat-output-scroll { background-color: @sy_sunken; border-radius: 8px; }
.chat-output, .chat-output text { background-color: transparent; color: inherit; font-size: 12px; }
.chat-tool-summary { color: alpha(@sy_text, 0.72); }
.chat-step-title { color: alpha(@sy_text, 0.86); }
.chat-command-hint { color: @sy_muted; font-family: monospace; font-size: 0.9em; }
.chat-stop { min-width: 20px; min-height: 20px; padding: 0; border-radius: 999px; color: @sy_red; background-color: alpha(@sy_red, 0.14); transition: background-color 200ms ease-out, color 200ms ease-out; }
.chat-stop:hover { color: white; background-color: alpha(@sy_red, 0.9); }
.chat-user-edit { box-shadow: inset 0 0 0 1px alpha(@sy_violet, 0.45); }
.chat-user-edit textview, .chat-user-edit textview text { background-color: transparent; }
.chat-actions { opacity: 0; transition: opacity 200ms ease-out; min-height: 22px; }
.chat-actions.shown { opacity: 1; }
.chat-actions button { min-height: 22px; min-width: 24px; padding: 0 4px; border-radius: 6px; color: @sy_muted; }
.chat-actions button:hover { color: @sy_text; background-color: alpha(@sy_text, 0.08); }
.chat-group-head, .chat-step-head { padding: 4px 8px; min-height: 26px; }
.chat-group-steps { border: 1px solid @sy_line; border-radius: 10px; }
.chat-jump { min-width: 40px; min-height: 40px; padding: 0; border-radius: 999px; background-color: @sy_raised; border: 1.5px solid alpha(@sy_violet, 0.45); box-shadow: 0 3px 9px alpha(black, 0.2); transition: transform 200ms ease-out, box-shadow 200ms ease-out, border-color 200ms ease-out; }
.chat-jump:hover { transform: translateY(-2px) scale(1.06); box-shadow: 0 6px 14px alpha(black, 0.32); border-color: @sy_sky; }
.chat-jump:active { transform: scale(0.92); }
.chat-jump.fresh { animation: sy-jump-pulse 1.6s ease-in-out infinite; }
@keyframes sy-jump-pulse { 0% { border-color: alpha(@sy_violet, 0.45); } 50% { border-color: @sy_sky; } 100% { border-color: alpha(@sy_violet, 0.45); } }
.chat-jump-badge { background-color: @sy_as_fill_violet; color: @sy_as_on_violet; border-radius: 9px; min-width: 18px; min-height: 18px; padding: 0 5px; font-size: 10px; font-weight: 700; border: 2px solid @sy_panel; }
.chat-pr-card { background-color: alpha(@sy_violet, 0.08); border: 1px solid alpha(@sy_violet, 0.25); border-radius: 10px; padding: 12px; }
.chat-todo { background-color: alpha(@sy_text, 0.03); border: 1px solid @sy_line; border-radius: 10px; }
.chat-todo-head { padding: 6px 10px; border-radius: 10px; }
.chat-todo-progress trough, .chat-todo-progress progress { min-height: 4px; border-radius: 2px; }
.chat-suggestion { padding: 10px 12px; border-radius: 10px; background-color: alpha(@sy_text, 0.035); border: 1px solid @sy_line; min-height: 24px; }
.chat-suggestion:hover { background-color: alpha(@sy_text, 0.07); border-color: alpha(@sy_violet, 0.45); }
.claude-tab { padding: 4px 10px; border-radius: 8px; background-color: alpha(@sy_text, 0.04); border: 1px solid @sy_line; }
.claude-tab.selected { background-color: alpha(@sy_accent, 0.14); border-color: alpha(@sy_accent, 0.45); }
.project-column { background-color: @sy_sunken; border-radius: 12px; }
.chat-drop-zone:drop(active) { box-shadow: inset 0 0 0 2px @sy_accent; background-color: alpha(@sy_accent, 0.06); }
.project-column.drop-target { background-color: alpha(@sy_accent, 0.10); border: 2px solid @sy_accent; }
.project-card { background-color: @sy_raised; border-radius: 8px; padding: 10px; }
.splash-title { font-size: 32px; font-weight: 700; }
.login-title { font-size: 28px; font-weight: 700; }
.user-code { font-family: monospace; font-size: 22px; font-weight: 700; padding: 4px 10px; background-color: @sy_sunken; border-radius: 8px; }
.update-row { background-color: alpha(@sy_sky, 0.12); border-radius: 8px; padding: 8px 10px; margin: 0 8px 8px 8px; }
.user-footer { border-top: 1px solid @sy_line; padding: 10px; }
.new-row { background-color: alpha(@sy_accent, 0.10); }
.jira-panel { background-color: @sy_raised; border: 1px solid @sy_line; border-radius: 12px; padding: 16px; }
.jira-card { background-color: @sy_raised; border: 1px solid @sy_line; border-radius: 14px; padding: 18px; }
.jira-link-panel { background-color: alpha(@sy_text, 0.04); border-radius: 10px; padding: 12px; }
.jira-empty { padding: 36px 0; }
.jira-summary { font-size: 1.2em; font-weight: 600; }
.jira-desc { background-color: @sy_sunken; border-radius: 10px; padding: 12px; }
button.jira-more { padding: 2px 8px; margin-left: -8px; min-height: 0; }
.jira-chip { background-color: alpha(@sy_text, 0.05); border-radius: 999px; padding: 4px 8px; }
.jira-status { padding: 4px 10px; border-radius: 999px; font-size: 0.82em; font-weight: 700; }
.jira-dot { border-radius: 999px; min-width: 6px; min-height: 6px; }
button.jira-row { padding: 11px 14px; border-radius: 10px; background-color: alpha(@sy_text, 0.03); border: 1px solid @sy_line; box-shadow: none; }
button.jira-row:hover { background-color: alpha(@sy_text, 0.06); }
button.jira-parent { padding: 3px 10px; min-height: 0; border-radius: 999px; background-color: alpha(@sy_text, 0.05); box-shadow: none; font-weight: normal; }
button.jira-parent:hover { background-color: alpha(@sy_text, 0.10); }
menubutton.jira-status-menu > button { padding: 0; min-height: 0; background: none; box-shadow: none; }
.jira-family { background-color: @sy_sunken; border-radius: 10px; padding: 12px 4px; }
.jira-window .jira-desc, .jira-window .jira-family { background-color: @sy_raised; border: 1px solid @sy_line; }
button.jira-child { padding: 7px 8px; border-radius: 8px; background: none; box-shadow: none; font-weight: normal; }
button.jira-child:hover { background-color: alpha(@sy_text, 0.06); }
.jira-progress trough, .jira-progress progress { min-height: 5px; border-radius: 3px; }
.jira-progress trough { min-width: 120px; }
.jira-progress progress { background-color: @sy_green; }
.jira-column { background-color: @sy_sunken; border-radius: 12px; border: 1px solid transparent; }
.jira-column.drop-target { border-color: alpha(@sy_accent, 0.55); }
.jira-column-dot { border-radius: 999px; min-width: 8px; min-height: 8px; background-color: @sy_muted; }
.jira-column-dot.sky { background-color: @sy_sky; }
.jira-column-dot.green { background-color: @sy_green; }
listview.jira-cards, listview.jira-backlog { background: none; }
listview.jira-cards > row { padding: 0 8px 8px 8px; background: none; border-radius: 0; }
listview.jira-cards > row:focus-visible { outline: none; }
.jira-board-card { background-color: @sy_raised; border: 1px solid @sy_line; border-radius: 10px; padding: 10px 11px; }
listview.jira-cards > row:hover .jira-board-card { border-color: alpha(@sy_text, 0.22); }
listview.jira-cards > row:focus-visible .jira-board-card { outline: 2px solid @sy_accent; outline-offset: -1px; }
.jira-board-card.drop-before { box-shadow: 0 -3px 0 0 @sy_accent; }
.jira-board-card.drop-after { box-shadow: 0 3px 0 0 @sy_accent; }
.jira-board-card.moving, .jira-backlog-row.moving { opacity: 0.55; }
.jira-tag { background-color: alpha(@sy_text, 0.06); border-radius: 5px; padding: 1px 6px; }
.jira-label { color: @sy_muted; }
.jira-board-name { font-size: 1.2em; font-weight: 700; }
button.jira-face { padding: 2px; min-width: 24px; min-height: 24px; }
button.jira-face.selected { box-shadow: 0 0 0 2px @sy_accent; }
button.jira-face.dim { opacity: 0.45; }
button.jira-choice { padding: 6px 10px; font-weight: normal; }
listview.jira-backlog { padding: 0 18px 18px 18px; }
listview.jira-backlog > row { padding: 0; border-radius: 8px; }
.jira-backlog-head { padding: 12px 10px 8px 10px; }
.jira-backlog-row { padding: 0 12px; min-height: 40px; }
.jira-backlog-note { padding: 10px 14px; }
.jira-backlog-head.drop-target, .jira-backlog-row.drop-target, .jira-backlog-note.drop-target { background-color: alpha(@sy_accent, 0.10); }
menubutton.jira-field > button { padding: 0; min-height: 0; border-radius: 999px; font-weight: normal; }
.jira-editor { background-color: @sy_raised; border: 1px solid @sy_line; border-radius: 10px; }
.jira-editor textview, .jira-editor text { background: none; }
.sy-status { min-width: 220px; }
.sy-unread-dot { background-color: @sy_sky; border-radius: 999px; min-width: 7px; min-height: 7px; }
.sy-status-title { font-weight: 600; color: @sy_text; }
.sy-status-message { color: @sy_muted; }
.sy-avatar-ring { border-radius: 999px; box-shadow: 0 0 0 1px @sy_ring; }
list.sy-list > row:hover:not(:selected) { background-color: @sy_hover; border-radius: 10px; }
.sy-row-title { font-weight: 500; color: @sy_text; }
.sy-row-meta { color: @sy_muted; font-size: 0.85em; }
.sy-row-meta .sy-dim { color: @sy_dim; }
.sy-sidebar-glyph { color: @sy_muted; }
list.sy-sidebar-list > row:selected .sy-sidebar-glyph { color: @sy_text; }
.sy-sidebar-badge { padding: 0 7px; min-width: 10px; border-radius: 999px; background-color: alpha(@sy_text, 0.07); color: @sy_muted; font-size: 0.8em; font-weight: 600; font-feature-settings: "tnum"; }
.sy-sidebar-badge.attention { background-color: @sy_badge; color: @sy_on_badge; }
list.sy-sidebar-list.rail > row { padding: 5px 0; margin: 1px 2px; }
.sy-sidebar-badge.rail { padding: 0 3px; min-width: 8px; font-size: 0.68em; }
.sy-sidebar-badge.rail.quiet { padding: 0; min-width: 7px; min-height: 7px; font-size: 1px; background-color: @sy_muted; }
.sy-rail-separator { margin: 8px 16px; }
.sy-rail-toggle { padding: 4px 8px; margin: 0 6px 6px 6px; min-height: 24px; font-weight: normal; }
.user-footer.rail { padding: 8px 4px; }
.user-footer.rail button { padding: 4px; min-width: 26px; min-height: 26px; }
.sy-reorder:drop(active) { box-shadow: inset 0 2px @sy_accent; }
.sy-customize-row { padding: 6px 12px; }
.sy-customize-off { opacity: 0.45; }
button.comment-send:disabled { background-color: alpha(@sy_text, 0.08); color: @sy_dim; }
.onboarding { background-color: @sy_window; background-image: linear-gradient(135deg, alpha(@sy_glow_violet, 0.12), alpha(@sy_glow_sky, 0.08) 45%, alpha(@sy_glow_coral, 0.10)); background-size: 260% 260%; animation: sy-drift 24s ease-in-out infinite alternate; }
@keyframes sy-drift { from { background-position: 0% 30%; } to { background-position: 100% 70%; } }
.onboarding-title { font-size: 32px; font-weight: 700; color: @sy_text; }
.onboarding-tagline { font-size: 1.05em; color: @sy_muted; }
.onboarding-card { background-color: alpha(@sy_raised, 0.86); border: 1px solid @sy_line; border-radius: 12px; padding: 12px 14px; }
.onboarding-card .sy-status-message { font-size: 0.88em; }
.sy-link { color: @sy_link; }
.sy-display { font-family: "Noto Serif", "DejaVu Serif", serif; font-size: 26px; font-weight: 600; color: @sy_text; }
.sy-eyebrow { font-size: 0.74em; font-weight: 700; letter-spacing: 0.06em; color: @sy_muted; }
.sy-meta-num { font-feature-settings: "tnum"; }
.refresh-pill { padding: 2px 8px; min-height: 24px; border-radius: 999px; color: @sy_muted; font-size: 0.85em; font-feature-settings: "tnum"; background: none; box-shadow: none; }
.refresh-pill:hover { background-color: @sy_hover; }
.refresh-pill.stale, .refresh-status.stale { color: @sy_amber_ink; }
.refresh-pill.failed { color: @sy_amber_ink; }
.status-chip { padding: 1px 7px; min-height: 18px; border-radius: 999px; font-size: 0.8em; font-weight: 600; }
.status-chip.outline { background: none; border: 1px solid currentColor; }
button.status-chip-button { padding: 0; min-height: 0; min-width: 0; border-radius: 999px; background: none; box-shadow: none; }
.keycap { font-family: monospace; font-size: 0.82em; font-weight: 500; padding: 1px 6px; border-radius: 5px; background-color: @sy_raised; border: 1px solid @sy_line_strong; color: @sy_muted; }
.harbor-water { min-height: 2px; border-radius: 2px; background-color: @sy_harbor_line; }
.empty-hero { background-image: radial-gradient(circle at 30% 20%, alpha(@sy_glow_violet, 0.07), transparent 45%), radial-gradient(circle at 75% 35%, alpha(@sy_glow_sky, 0.07), transparent 45%), radial-gradient(circle at 50% 85%, alpha(@sy_glow_coral, 0.05), transparent 50%); }
.wake-bar { min-height: 2px; background-image: linear-gradient(90deg, transparent, @sy_wake, transparent); background-size: 40% 100%; background-repeat: no-repeat; animation: sy-wake 1.4s ease-in-out infinite; }
@keyframes sy-wake { from { background-position: -40% 0; } to { background-position: 140% 0; } }
.next-card { background-color: @sy_raised; border: 1px solid @sy_line; border-radius: 10px; padding: 12px 14px; }
button.next-card:hover { background-color: shade(@sy_raised, 0.98); border-color: @sy_line_strong; }
.news-dot { background-color: @sy_coral; border-radius: 999px; min-width: 6px; min-height: 6px; }
splitbutton.tint-coral > button, splitbutton.tint-coral > menubutton > button { background-color: @sy_coral_fill; color: @sy_on_coral; }
splitbutton.tint-coral > button:hover, splitbutton.tint-coral > menubutton > button:hover { background-color: shade(@sy_coral_fill, 1.06); }
splitbutton.tint-coral > separator { background-color: alpha(@sy_on_coral, 0.35); }
button.merge-blocked { color: @sy_muted; }
button.check-group-head { padding: 4px 6px; }
.timeline-rail { color: @sy_line_strong; }
.review-panel { background-color: @sy_panel; border-left: 1px solid @sy_line; }
progressbar.viewed-progress trough, progressbar.viewed-progress progress { min-height: 4px; border-radius: 2px; }
progressbar.viewed-progress progress { background-color: @sy_coral; }
list.sy-list > row.timeline-day { border-bottom: none; padding-bottom: 2px; }
button.notif-done { opacity: 0; transition: opacity 120ms ease-out; }
list.sy-list > row:hover button.notif-done, list.sy-list > row:selected button.notif-done, button.notif-done:focus { opacity: 1; }
button.merge-anyway { box-shadow: inset 0 0 0 1px @sy_red; color: @sy_red; }
button.sy-section-toggle { padding: 0; min-height: 0; margin: 0; background: none; box-shadow: none; }
button.sy-section-toggle .sy-section-title { margin-right: 0; }
button.sy-today { padding: 10px 12px; }
.welcome-tour { color: white; }
.welcome-eyebrow { color: #F07563; font-size: 12px; font-weight: 700; letter-spacing: 0.1em; }
.welcome-title { font-family: "Noto Serif", "DejaVu Serif", serif; font-size: 38px; font-weight: 600; color: white; }
.welcome-subtitle { font-size: 15px; color: alpha(white, 0.78); }
.welcome-card { background-color: alpha(white, 0.07); border: 1px solid alpha(white, 0.14); border-radius: 14px; padding: 16px; }
.welcome-number { font-size: 28px; font-weight: 700; color: white; font-feature-settings: "tnum"; }
.welcome-muted { color: alpha(white, 0.65); font-size: 0.85em; }
.welcome-text { color: alpha(white, 0.9); }
.welcome-coral { color: #F8A59A; font-weight: 600; }
.welcome-log { font-family: monospace; font-size: 12px; color: alpha(white, 0.8); }
.welcome-dot { border-radius: 999px; background-color: alpha(white, 0.3); transition: background-color 240ms ease-out; }
.welcome-dot.active { background-color: white; }
button.welcome-link { color: alpha(white, 0.85); font-weight: 600; }
.welcome-tour .keycap { background-color: alpha(white, 0.08); border-color: alpha(white, 0.25); color: white; }
button.welcome-cta { background-color: @sy_coral_fill; color: @sy_on_coral; animation: sy-cta-glow 1.8s ease-in-out infinite alternate; }
@keyframes sy-cta-glow { from { box-shadow: 0 0 0 0 alpha(#F07563, 0.0); } to { box-shadow: 0 0 18px 2px alpha(#F07563, 0.55); } }
"#;

fn ink_token(name: &str) -> &str {
    match name {
        "coral" => "coral_ink",
        "amber" => "amber_ink",
        "accent" | "sky" => "link",
        other => other,
    }
}

fn fill_token(name: &str) -> (&str, &str) {
    match name {
        "coral" => ("coral_fill", "on_coral"),
        "green" => ("green_fill", "on_fill"),
        "red" => ("red_fill", "on_fill"),
        "accent" | "sky" => ("accent_fill", "on_fill"),
        other => (other, "on_accent"),
    }
}

fn color_css() -> String {
    let mut css = String::new();
    for name in ACCENTS {
        css.push_str(&format!(
            ".fg-{name} {{ color: @sy_{name}; }}\nlabel.fg-{name} {{ color: @sy_as_text_{name}; }}\n.ink-{name} {{ color: @sy_as_ink_{name}; }}\n.bg-{name} {{ background-color: alpha(@sy_{name}, 0.12); }}\n.tile-{name} {{ background-color: alpha(@sy_{name}, 0.14); color: @sy_as_text_{name}; }}\n.chip.{name}, .status-chip.{name} {{ background-color: alpha(@sy_as_ink_{name}, 0.12); color: @sy_as_ink_{name}; }}\n.status-chip.{name}:hover {{ background-color: alpha(@sy_as_ink_{name}, 0.20); }}\n.state-dot.{name} {{ background-color: alpha(@sy_{name}, 0.15); color: @sy_as_text_{name}; }}\n.state-pill.{name} {{ background-color: @sy_as_fill_{name}; color: @sy_as_on_{name}; }}\n.banner-box.{name} {{ background-color: alpha(@sy_{name}, 0.08); }}\nbutton.tint-{name} {{ background-color: @sy_as_fill_{name}; color: @sy_as_on_{name}; }}\nbutton.tint-{name}:hover {{ background-color: shade(@sy_as_fill_{name}, 1.06); }}\nbutton.tint-{name}:active {{ background-color: shade(@sy_as_fill_{name}, 0.92); }}\nbutton.tint-{name}:disabled {{ opacity: 0.4; }}\n.decor.fg-{name} {{ color: @sy_decor_{name}; }}\nlabel.decor.fg-{name} {{ color: @sy_decor_{name}; }}\n.decor.tile-{name} {{ background-color: alpha(@sy_decor_{name}, 0.14); color: @sy_decor_{name}; }}\n.decor.chip.{name}, .decor.status-chip.{name} {{ background-color: alpha(@sy_decor_ink_{name}, 0.12); color: @sy_decor_ink_{name}; }}\n.edge-{name} {{ background-color: @sy_{name}; min-width: 3px; border-radius: 2px; }}\n"
        ));
    }
    for name in ["green", "sky", "muted"] {
        css.push_str(&format!(".jira-status.{name} {{ background-color: @sy_status_{name}_bg; color: @sy_status_{name}; }}\n.jira-status.{name} .jira-dot {{ background-color: @sy_{name}; }}\n"));
    }
    css
}

pub fn apply() {
    let manager = adw::StyleManager::default();
    let scheme = match settings::read(|s| s.appearance.clone()).as_str() {
        "light" => adw::ColorScheme::ForceLight,
        "dark" => adw::ColorScheme::ForceDark,
        _ => adw::ColorScheme::Default,
    };
    manager.set_color_scheme(scheme);
    reload_palette();
}

fn reload_palette() {
    PALETTE_PROVIDER.with(|p| p.load_from_string(&palette_css()));
    CHANGED.with(|s| s.emit(&()));
}

pub fn install() {
    let Some(display) = gtk::gdk::Display::default() else { return };
    PALETTE_PROVIDER.with(|p| gtk::style_context_add_provider_for_display(&display, p, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION));
    APP_PROVIDER.with(|p| {
        p.load_from_string(&format!("{APP_CSS}\n{}", color_css()));
        gtk::style_context_add_provider_for_display(&display, p, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION + 1);
    });
    DYNAMIC_PROVIDER.with(|p| gtk::style_context_add_provider_for_display(&display, p, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION + 2));
    adw::StyleManager::default().connect_dark_notify(|_| reload_palette());
    adw::StyleManager::default().connect_high_contrast_notify(|_| reload_palette());
    apply();
}

pub fn hex_class(hex: &str) -> String {
    let h = crate::util::clean_hex(hex).to_lowercase();
    let h = if h.len() == 3 { h.chars().flat_map(|c| [c, c]).collect() } else { h };
    let class = format!("hex-{h}");
    let schedule = DYNAMIC.with(|d| {
        let mut d = d.borrow_mut();
        if !d.0.insert(h.clone()) {
            return false;
        }
        d.1.push_str(&format!(
            ".{class}.label-chip {{ background-color: alpha(#{h}, 0.22); border: 1px solid alpha(#{h}, 0.7); border-radius: 999px; padding: 0 7px; font-size: 0.78em; font-weight: 500; }}\n.{class}.dot {{ background-color: #{h}; border-radius: 999px; min-width: 8px; min-height: 8px; }}\n.{class}.fg {{ color: #{h}; }}\n"
        ));
        !DYNAMIC_PENDING.replace(true)
    });
    if schedule {
        gtk::glib::idle_add_local_full(gtk::glib::Priority::HIGH_IDLE, || {
            flush_dynamic();
            gtk::glib::ControlFlow::Break
        });
    }
    class
}

fn flush_dynamic() {
    DYNAMIC_PENDING.set(false);
    DYNAMIC.with(|d| {
        let d = d.borrow();
        DYNAMIC_PROVIDER.with(|p| p.load_from_string(&d.1));
    });
}

const PROJECT_COLORS: &[&str] = &["sky", "violet", "coral", "orange", "teal", "green", "indigo", "amber"];

pub fn palette_for(path: &str) -> &'static str {
    let mut h: u64 = 1469598103934665603;
    for b in path.bytes() {
        h = (h ^ b as u64).wrapping_mul(1099511628211);
    }
    PROJECT_COLORS[(h % PROJECT_COLORS.len() as u64) as usize]
}

pub fn branch_color(branch: &str) -> &'static str {
    let b = branch.to_lowercase();
    if ["main", "master", "develop", "dev", "staging", "release"].contains(&b.as_str()) {
        return "slate";
    }
    if b.starts_with("feat") || b.starts_with("feature") {
        return "green";
    }
    if b.starts_with("fix") || b.starts_with("hotfix") || b.starts_with("bug") {
        return "amber";
    }
    if b.starts_with("chore") || b.starts_with("refactor") || b.starts_with("docs") {
        return "teal";
    }
    let re = regex::Regex::new("^[a-z]+-[0-9]+").expect("regex");
    if re.is_match(&b) {
        return "violet";
    }
    "muted"
}

pub fn project_color(name: &str) -> &'static str {
    match name {
        "BLUE" => "sky",
        "GREEN" => "green",
        "YELLOW" => "amber",
        "ORANGE" => "coral",
        "RED" => "red",
        "PINK" => "coral",
        "PURPLE" => "violet",
        _ => "slate",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    type Rgb = (f64, f64, f64);

    fn solid(name: &str, dark: bool) -> Rgb {
        brand::rgb(brand_hex(name, dark))
    }

    fn over(top: Rgb, under: Rgb, opacity: f64) -> Rgb {
        let mix = |a: f64, b: f64| a * opacity + b * (1.0 - opacity);
        (mix(top.0, under.0), mix(top.1, under.1), mix(top.2, under.2))
    }

    fn layered(name: &str, under: Rgb, dark: bool) -> Rgb {
        let value = entry(brand_palette(dark), name).unwrap();
        let (hex, opacity) = value.strip_prefix("alpha(").and_then(|v| v.strip_suffix(')')).and_then(|v| v.split_once(", ")).unwrap();
        over(brand::rgb(hex), under, opacity.parse().unwrap())
    }

    fn contrast(a: Rgb, b: Rgb) -> f64 {
        let linear = |v: f64| if v <= 0.03928 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) };
        let light = |c: Rgb| 0.2126 * linear(c.0) + 0.7152 * linear(c.1) + 0.0722 * linear(c.2);
        let (a, b) = (light(a), light(b));
        (a.max(b) + 0.05) / (a.min(b) + 0.05)
    }

    fn surfaces(dark: bool) -> Vec<Rgb> {
        let mut out = vec![];
        for name in ["window", "list", "panel", "raised", "overlay"] {
            let base = solid(name, dark);
            out.extend([base, layered("hover", base, dark)]);
        }
        out.push(layered("selected", solid("list", dark), dark));
        out
    }

    #[test]
    fn body_text_is_readable_on_every_surface() {
        for dark in [false, true] {
            let sidebar = solid("sidebar", dark);
            let mut all = surfaces(dark);
            all.extend([solid("sunken", dark), solid("bar", dark), sidebar, layered("hover", sidebar, dark)]);
            for name in ["text", "muted", "dim"] {
                for s in &all {
                    let ratio = contrast(solid(name, dark), *s);
                    assert!(ratio >= 4.5, "{name} dark={dark} {ratio:.2}");
                }
            }
            for name in ["text", "muted"] {
                assert!(contrast(solid(name, dark), layered("selected", sidebar, dark)) >= 4.5);
            }
        }
    }

    #[test]
    fn inks_are_readable_on_their_own_tint() {
        for dark in [false, true] {
            for name in ACCENTS {
                let ink = solid(&format!("ink_{name}"), dark);
                for s in surfaces(dark) {
                    let ratio = contrast(ink, over(ink, s, 0.12)).min(contrast(ink, s));
                    assert!(ratio >= 4.5, "{name} dark={dark} {ratio:.2}");
                }
            }
        }
    }

    #[test]
    fn diff_gutter_is_readable_on_changed_lines() {
        for dark in [false, true] {
            let panel = solid("panel", dark);
            for line in ["add_bg", "del_bg", "hunk_bg"] {
                assert!(contrast(solid("gutter", dark), layered(line, panel, dark)) >= 4.5, "{line} dark={dark}");
            }
        }
    }

    #[test]
    fn fills_carry_their_label() {
        for dark in [false, true] {
            for name in ACCENTS {
                let own = format!("fill_{name}");
                let (fill, on) = if entry(brand_palette(dark), &own).is_some() { (own.as_str(), "on_fill") } else { fill_token(name) };
                let label = if on == "on_fill" { (1.0, 1.0, 1.0) } else { solid(on, dark) };
                assert!(contrast(label, solid(fill, dark)) >= 4.5, "{name} dark={dark}");
            }
        }
    }

    #[test]
    fn code_and_blame_columns_are_readable() {
        for dark in [false, true] {
            let code = solid("sunken", dark);
            let blame = over(solid("text", dark), code, 0.03);
            for (name, surface) in [("gutter", code), ("muted", code), ("text", code), ("muted", blame), ("dim", blame)] {
                let ratio = contrast(solid(name, dark), surface);
                assert!(ratio >= 4.5, "{name} dark={dark} {ratio:.2}");
            }
        }
    }

    #[test]
    fn floating_button_is_readable_in_every_state() {
        for dark in [false, true] {
            for pressed in [0.0, 0.06, 0.12] {
                let surface = over(solid("text", dark), solid("raised", dark), pressed);
                assert!(contrast(solid("text", dark), surface) >= 4.5);
            }
        }
    }

    #[test]
    fn palettes_define_the_same_tokens() {
        let names = |p: &Palette| p.entries.iter().map(|(k, _)| *k).collect::<Vec<_>>();
        assert_eq!(names(&BRAND_LIGHT), names(&BRAND_DARK));
        assert_eq!(names(&SYSTEM_LIGHT), names(&SYSTEM_DARK));
    }

    #[test]
    fn colours_are_written_for_the_web_view() {
        assert_eq!(web_color("#14171F"), "#14171F");
        assert_eq!(web_color("alpha(#14171F, 0.09)"), "rgba(20,23,31,0.09)");
    }
}
