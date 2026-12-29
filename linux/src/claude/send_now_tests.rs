use super::*;

use super::super::send_now::{wrap, NOTE, SETTLE_DELAY};

type Fired = Rc<RefCell<Vec<(Duration, Option<Box<dyn FnOnce()>>)>>>;

struct Bench {
    chat: Rc<ChatSession>,
    sent: Rc<RefCell<Vec<Value>>>,
    delivers: Rc<Cell<bool>>,
    timers: Fired,
    finished: Rc<Cell<u32>>,
}

fn half_a_cent() -> f64 {
    0.005
}

impl Bench {
    fn new() -> Bench {
        let chat = ChatSession::new("/tmp", None);
        chat.budget_source.set(|| 0.0);
        chat.auto_send_now.set(|| false);
        chat.running.set(true);
        let b = Bench { chat, sent: Rc::default(), delivers: Rc::new(Cell::new(true)), timers: Rc::default(), finished: Rc::default() };
        let (sent, delivers) = (b.sent.clone(), b.delivers.clone());
        *b.chat.transport.borrow_mut() = Some(Box::new(move |v| {
            if delivers.get() && v["type"] == "user" {
                sent.borrow_mut().push(v.clone());
            }
            delivers.get()
        }));
        let timers = b.timers.clone();
        *b.chat.timer.borrow_mut() = Some(Box::new(move |delay, fire| timers.borrow_mut().push((delay, Some(fire)))));
        let finished = b.finished.clone();
        *b.chat.on_turn_finished.borrow_mut() = Some(Rc::new(move || finished.set(finished.get() + 1)));
        b
    }

    fn busy(queued: &[&str]) -> Bench {
        let b = Bench::new();
        b.chat.send("first", vec![]);
        for text in queued {
            b.chat.send(text, vec![]);
        }
        b
    }

    fn queued(&self) -> Vec<String> {
        self.chat.queued.borrow().iter().chain(self.chat.held.borrow().iter()).map(|q| q.id.clone()).collect()
    }

    fn send_now(&self, index: usize) {
        self.chat.send_queued_now(&self.queued()[index]);
    }

    fn result(&self) {
        self.chat.handle(&json!({ "type": "result", "total_cost_usd": 0.01 }));
    }

    fn stream(&self) {
        self.chat.handle(&json!({ "type": "stream_event", "event": { "type": "message_start" } }));
    }

    fn fire(&self, index: usize) {
        let fire = self.timers.borrow_mut()[index].1.take();
        if let Some(fire) = fire {
            fire();
        }
    }

    fn texts(&self) -> Vec<String> {
        self.sent.borrow().iter().filter_map(|v| s(v["message"]["content"].as_array()?.last()?, "text")).collect()
    }

    fn state(&self) -> (bool, u32, usize) {
        (self.chat.busy.get(), self.finished.get(), self.timers.borrow().len())
    }
}

#[test]
fn sends_the_chosen_message_once_with_the_note() {
    let b = Bench::busy(&["a", "b"]);
    let id = b.queued()[1].clone();
    b.chat.send_queued_now(&id);
    b.chat.send_queued_now(&id);
    assert_eq!(b.texts(), ["first".to_string(), format!("{NOTE}\n\nb")]);
    assert_eq!(b.chat.queued_count(), 1);
    assert_eq!(b.chat.items.borrow().last().map(|i| i.id()), Some(format!("u{id}")));
    assert!(!b.chat.is_queued(&id) && b.chat.busy.get());
}

#[test]
fn result_without_injection_finishes_at_once() {
    let b = Bench::busy(&[]);
    b.result();
    assert_eq!(b.state(), (false, 1, 0));
}

#[test]
fn result_after_injection_settles_then_flushes() {
    let b = Bench::busy(&["a", "b"]);
    b.send_now(0);
    b.result();
    assert_eq!(b.state(), (true, 0, 1));
    assert_eq!(b.timers.borrow()[0].0, SETTLE_DELAY);
    assert!(!b.chat.can_sleep());
    b.fire(0);
    assert_eq!(b.texts().last().map(String::as_str), Some("b"));
    assert_eq!(b.state(), (true, 0, 1));
    b.result();
    assert_eq!(b.state(), (false, 1, 1));
}

#[test]
fn answer_in_a_new_turn_keeps_the_session_busy() {
    let b = Bench::busy(&["a"]);
    b.send_now(0);
    b.result();
    b.chat.handle(&json!({ "type": "assistant", "parent_tool_use_id": "t", "message": { "id": "x", "content": [] } }));
    assert!(b.chat.settling.get());
    b.stream();
    b.fire(0);
    assert_eq!(b.state(), (true, 0, 1));
    b.result();
    assert_eq!(b.state(), (false, 1, 1));
}

#[test]
fn background_agent_does_not_keep_the_session_busy() {
    let b = Bench::busy(&["a"]);
    b.send_now(0);
    b.result();
    b.chat.handle(&json!({ "type": "stream_event", "parent_tool_use_id": "t", "event": { "type": "message_start" } }));
    b.fire(0);
    assert_eq!(b.state(), (false, 1, 1));
}

#[test]
fn announced_turn_gets_more_time() {
    let b = Bench::busy(&["a"]);
    b.send_now(0);
    b.result();
    b.chat.handle(&json!({ "type": "system", "subtype": "init", "session_id": "s" }));
    assert_eq!(b.timers.borrow()[1].0, NEW_TURN_WAIT);
    b.fire(0);
    assert_eq!(b.state(), (true, 0, 2));
    b.fire(1);
    assert_eq!(b.state(), (false, 1, 2));
}

#[test]
fn send_now_while_settling_is_a_normal_message() {
    let b = Bench::busy(&["a", "b", "c"]);
    b.send_now(0);
    b.result();
    b.send_now(1);
    assert_eq!(b.texts().last().map(String::as_str), Some("c"));
    assert_eq!(b.chat.queued_count(), 1);
    b.fire(0);
    assert_eq!(b.state(), (true, 0, 1));
}

#[test]
fn stop_while_settling_finishes() {
    let b = Bench::busy(&["a"]);
    b.send_now(0);
    b.result();
    b.chat.interrupt();
    assert_eq!(b.state(), (false, 1, 1));
    b.fire(0);
    assert_eq!((b.finished.get(), b.texts().len()), (1, 2));
}

#[test]
fn stop_before_the_result_does_not_settle() {
    let b = Bench::busy(&["a"]);
    b.send_now(0);
    b.chat.interrupt();
    b.chat.handle(&json!({ "type": "result", "subtype": "error_during_execution", "is_error": true }));
    assert_eq!(b.state(), (false, 1, 0));
}

#[test]
fn exit_while_settling_cancels_the_timer() {
    let b = Bench::busy(&["a"]);
    b.send_now(0);
    b.result();
    b.chat.terminated(1);
    b.fire(0);
    assert_eq!(b.state(), (false, 0, 1));
    let closed = Bench::busy(&["a"]);
    closed.send_now(0);
    closed.result();
    closed.chat.stop();
    closed.fire(0);
    assert_eq!(closed.finished.get(), 0);
}

#[test]
fn failed_write_keeps_the_message_queued() {
    let b = Bench::busy(&["a", "b"]);
    let ids = b.queued();
    b.delivers.set(false);
    b.send_now(1);
    assert_eq!(b.queued(), ids);
    match b.chat.items.borrow().last() {
        Some(ChatItem::Notice { text, is_error: true, .. }) => assert_eq!(text, "Message wasn’t delivered — the Claude process isn’t responding. Reconnect and send it again."),
        _ => panic!("expected a notice"),
    }
    b.result();
    assert_eq!((b.queued(), b.chat.busy.get(), b.timers.borrow().len()), (ids, false, 0));
    b.delivers.set(true);
    b.send_now(1);
    assert_eq!(b.texts(), ["first", "b"]);
}

#[test]
fn undelivered_first_message_waits_for_the_next_connection() {
    let b = Bench::new();
    b.delivers.set(false);
    b.chat.send("hello", vec![]);
    assert_eq!(b.chat.queued_count(), 1);
    b.delivers.set(true);
    b.chat.handle(&json!({ "type": "system", "subtype": "init", "session_id": "s" }));
    assert_eq!(b.texts(), ["hello"]);
}

#[test]
fn budget_pause_is_cleared_and_the_chosen_message_goes_first() {
    let b = Bench::busy(&["a", "b"]);
    b.chat.budget_source.set(half_a_cent);
    b.result();
    assert!(b.chat.budget_paused.get());
    b.chat.send("c", vec![]);
    assert_eq!(b.queued().len(), 3);
    b.send_now(2);
    assert!(!b.chat.budget_paused.get());
    assert_eq!(b.texts(), ["first", "c"]);
    assert_eq!(b.queued().len(), 2);
}

#[test]
fn budget_and_sign_in_errors_finish_at_once() {
    let b = Bench::busy(&["a"]);
    b.chat.budget_source.set(half_a_cent);
    b.send_now(0);
    b.result();
    assert_eq!(b.state(), (false, 1, 0));
    let other = Bench::busy(&["a"]);
    other.send_now(0);
    other.chat.handle(&json!({ "type": "result", "is_error": true, "subtype": "x", "result": "Please run /login" }));
    assert_eq!(other.state(), (false, 1, 0));
}

#[test]
fn not_connected_yet_keeps_it_first_in_the_queue() {
    let b = Bench::new();
    b.chat.running.set(false);
    b.chat.send("a", vec![]);
    b.chat.send("b", vec![]);
    b.send_now(1);
    assert!(b.texts().is_empty());
    b.chat.running.set(true);
    b.chat.handle(&json!({ "type": "system", "subtype": "init", "session_id": "s" }));
    assert_eq!(b.texts(), ["b"]);
}

#[test]
fn images_stay_and_commands_wait() {
    let b = Bench::busy(&[]);
    b.chat.send("", vec![ChatImage { data: vec![1], media_type: "image/png".into() }]);
    b.chat.send("/compact", vec![]);
    b.send_now(0);
    let kinds: Vec<Value> = b.sent.borrow()[1]["message"]["content"].as_array().unwrap().iter().map(|c| c["type"].clone()).collect();
    assert_eq!(kinds, [json!("image"), json!("text")]);
    assert_eq!(b.texts()[1], NOTE);
    let command = b.queued()[0].clone();
    assert!(!b.chat.can_send_now(&command));
    b.chat.send_queued_now(&command);
    assert_eq!((b.texts().len(), b.queued()), (2, vec![command]));
}

#[test]
fn auto_send_now() {
    let b = Bench::new();
    b.chat.auto_send_now.set(|| true);
    b.chat.send("first", vec![]);
    b.chat.send("a", vec![]);
    b.chat.send("/compact", vec![]);
    assert_eq!(b.texts(), ["first".to_string(), wrap("a")]);
    assert_eq!(b.chat.queued_count(), 1);
    b.chat.auto_send_now.set(|| false);
    b.chat.send("b", vec![]);
    assert_eq!((b.texts().len(), b.chat.queued_count()), (2, 2));
}

#[test]
fn cancel_returns_text_and_images() {
    let b = Bench::busy(&[]);
    b.chat.send("look", vec![ChatImage { data: vec![7], media_type: "image/png".into() }]);
    let (text, images) = b.chat.cancel_queued(&b.queued()[0]).unwrap();
    assert_eq!((text.as_str(), images.len(), images[0].data.as_slice()), ("look", 1, [7u8].as_slice()));
}

#[test]
fn note_is_hidden_in_history_titles_and_search() {
    use super::super::{rewind, session_index, sessions};
    let blocks = |text: String| json!([{ "type": "text", "text": text }]);
    let user = |content: Value| json!({ "type": "user", "uuid": "1", "message": { "role": "user", "content": content } });
    let attached = |prompt: Value, mode: &str| json!({ "type": "attachment", "uuid": "2", "attachment": { "type": "queued_command", "commandMode": mode, "prompt": prompt } });
    let lines = [
        user(json!(wrap("one"))),
        user(blocks(wrap("two"))),
        attached(blocks(wrap("three")), "prompt"),
        attached(json!("four"), "prompt"),
        attached(json!("hidden task"), "task-notification"),
    ];
    let text = lines.iter().map(|l| l.to_string()).collect::<Vec<_>>().join("\n");
    let file = std::env::temp_dir().join(format!("send-now-{}.jsonl", uuid::Uuid::new_v4()));
    std::fs::write(&file, &text).unwrap();
    let chat = ChatSession::new("/tmp", None);
    chat.load_history(&file, 100);
    std::fs::remove_file(&file).unwrap();
    let shown: Vec<String> = chat.items.borrow().iter().filter_map(|i| if let ChatItem::User { text, .. } = i { Some(text.clone()) } else { None }).collect();
    assert_eq!(shown, ["one", "two", "three", "four"]);
    assert_eq!(session_index::extract_bytes(text.as_bytes()), "one\ntwo\nthree\nfour");
    let raw: Vec<&[u8]> = text.as_bytes().split(|b| *b == b'\n').collect();
    assert_eq!([rewind::cut_index(&raw, "two", 0), rewind::cut_index(&raw, "three", 0), rewind::cut_index(&raw, "hidden task", 0)], [Some(1), Some(2), None]);
    assert_eq!(sessions::clean_prompt(&wrap("do it")).as_deref(), Some("do it"));
    assert_eq!(sessions::clean_prompt(NOTE), None);
    assert_eq!(clean_user_text(&format!("see {}", wrap("x"))), format!("see {}", wrap("x")));
}
