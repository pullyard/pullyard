use std::cell::RefCell;
use std::collections::HashSet;

use super::{client_for, failure_text, remember_status, JiraIssue, JiraTransition, StatusChange};

thread_local! {
    static RUNNING: RefCell<HashSet<String>> = RefCell::new(HashSet::new());
}

pub fn is_moving(address: &str) -> bool {
    RUNNING.with(|r| r.borrow().contains(address))
}

pub fn begin_move(address: &str) -> bool {
    RUNNING.with(|r| r.borrow_mut().insert(address.to_string()))
}

pub fn end_move(address: &str) {
    RUNNING.with(|r| r.borrow_mut().remove(address));
}

pub async fn change_status(issue: &JiraIssue, to: &JiraTransition) -> Result<StatusChange, String> {
    let result = match client_for(issue).await {
        Ok(client) => {
            let (key, id) = (issue.key.clone(), to.id.clone());
            crate::rt::run(async move {
                client.transition(&key, &id).await?;
                Ok(client.issue(&key).await.ok())
            })
            .await
        }
        Err(e) => Err(e),
    };
    let reread = result.map_err(|e| failure_text(&e, &issue.host()))?;
    let change = StatusChange::new(issue, to, reread.map(|fresh| fresh.with_connection(issue.connection_id.as_deref())));
    remember_status(&change);
    Ok(change)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_change_at_a_time_per_address() {
        let (a, b) = ("https://acme.atlassian.net/browse/A-1", "https://beta.atlassian.net/browse/A-1");
        assert!(begin_move(a) && !begin_move(a) && begin_move(b));
        assert!(is_moving(a) && is_moving(b));
        end_move(a);
        assert!(!is_moving(a) && is_moving(b) && begin_move(a));
        end_move(a);
        end_move(b);
    }
}
