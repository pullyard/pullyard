use std::cell::RefCell;
use std::rc::Rc;
use std::time::{Duration, Instant};

use super::model::PrModel;
use crate::api::models::ItemRef;
use crate::app;

const VALID: Duration = Duration::from_secs(60);

thread_local! {
    static WANTED: RefCell<Option<(ItemRef, Instant)>> = const { RefCell::new(None) };
}

fn take(wanted: &mut Option<(ItemRef, Instant)>, r: &ItemRef, now: Instant) -> bool {
    if wanted.as_ref().is_none_or(|(w, _)| w != r) {
        return false;
    }
    wanted.take().is_some_and(|(_, at)| now.duration_since(at) < VALID)
}

pub fn request(r: ItemRef) {
    WANTED.with(|w| *w.borrow_mut() = Some((r.clone(), Instant::now())));
    if let Some(m) = app::existing_pr_model(&r) {
        open(&m);
    }
}

pub fn open(model: &Rc<PrModel>) {
    let ready = {
        let pr = model.pr.borrow();
        let Some(pr) = pr.as_ref() else { return };
        pr.is_open() && !pr.is_draft && model.can_write()
    };
    if WANTED.with(|w| take(&mut w.borrow_mut(), &model.r, Instant::now())) && ready {
        super::sheets::merge(model.clone());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::models::RepoRef;

    #[test]
    fn a_wanted_merge_is_taken_once_for_its_pull_request_within_a_minute() {
        let r = |n| ItemRef { repo: RepoRef::new("o", "r"), number: n };
        let now = Instant::now();
        let mut wanted = Some((r(1), now));
        assert!(!take(&mut wanted, &r(2), now));
        assert!(take(&mut wanted, &r(1), now) && wanted.is_none());
        assert!(!take(&mut wanted, &r(1), now));
        wanted = Some((r(1), now));
        assert!(!take(&mut wanted, &r(1), now + VALID) && wanted.is_none());
    }
}
