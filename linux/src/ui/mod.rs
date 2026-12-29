pub mod accounts;
pub mod all_prs;
pub mod claude;
pub mod code_view;
pub mod commit;
pub mod composer;
pub mod diagnostics;
pub mod conversation_order;
pub mod dialogs;
pub mod empty_state;
pub mod empty_copy;
pub mod fix_claude;
pub mod fix_session;
pub mod fix_worktree;
pub mod forge_inbox;
pub mod forge_list;
pub mod forge_view;
pub mod html;
pub mod inbox;
pub mod issue;
pub mod item_row;
pub mod jira;
pub mod lists;
pub mod login;
pub mod logo;
pub mod main_view;
pub mod markdown;
pub mod menu;
pub mod notifications;
pub mod overview;
pub mod palette;
pub mod pr;
pub mod projects;
pub mod repos;
pub mod sections;
pub mod settings;
pub mod shortcuts;
pub mod sidebar;
pub mod sidebar_customize;
pub mod splash;
pub mod stacks;
pub mod tabstrip;
pub mod unlock;
pub mod update;
pub mod welcome;
pub mod whats_new;
pub mod widgets;
pub mod worktree_dialogs;

use crate::api::models::Route;

pub fn route_page(route: &Route) -> adw::NavigationPage {
    match route {
        Route::Pr(r) => pr::page(r),
        Route::Issue(r) => issue::page(r),
        Route::Repo(r) => repos::detail_page(r),
        Route::Project(p) => projects::board_page(p),
        Route::Commit(r, sha) => commit::page(r, sha),
        Route::Forge(url) => forge_view::page(url),
    }
}
