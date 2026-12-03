//! Live change events over server-sent events.

use super::*;

/// Maximum bytes retained for a single SSE event frame (complete or incomplete).
const MAX_SSE_FRAME: usize = 64 << 10;

impl<S: Store> SyncClient<S> {
    /// What other devices write, as long as it is read: connected again after
    /// a drop, waiting longer each time up to a minute. Ends when signed out
    /// or when the session active at stream creation ends.
    pub fn events(self: Arc<Self>) -> impl Stream<Item = Event> + Send + 'static {
        self.events_on("sync")
    }

    /// A team's changes of members and key ([Event::Team]), as [events].
    pub fn team_events(self: Arc<Self>) -> impl Stream<Item = Event> + Send + 'static {
        self.events_on("team")
    }

    fn events_on(self: Arc<Self>, chan: &'static str) -> impl Stream<Item = Event> + Send + 'static {
        struct Listen<S: Store> {
            chan: &'static str,
            sync: Arc<SyncClient<S>>,
            session: Option<u64>,
            body: Option<Body>,
            buffer: Vec<u8>,
            wait: Duration,
            /// Waited before the next connection, once [Event::Lost] is out.
            retry: Option<Duration>,
        }
        let session = self.call_session().ok();
        let start = Listen { chan, sync: self, session, body: None, buffer: Vec::new(), wait: Duration::from_secs(1), retry: None };
        futures_util::stream::unfold(start, |mut st| async move {
            let session = st.session?;
            if st.sync.session.identity() != Some(session) {
                return None;
            }
            if let Some(wait) = st.retry.take() {
                tokio::select! {
                    biased;
                    () = st.sync.session.ended(session) => return None,
                    () = tokio::time::sleep(wait) => {}
                }
            }
            loop {
                if st.sync.session.identity() != Some(session) {
                    return None;
                }
                match take_event(&mut st.buffer) {
                    Ok(Some(event)) => {
                        if let Some(event) = st.sync.heard(&event) {
                            return Some((event, st));
                        }
                        continue;
                    }
                    Ok(None) => {}
                    Err(()) => {
                        st.body = None;
                        st.buffer = Vec::new();
                        let wait = st.wait;
                        st.wait = (st.wait * 2).min(MAX_BACKOFF);
                        st.retry = Some(wait);
                        return Some((Event::Lost("event frame exceeded size limit".to_string()), st));
                    }
                }
                let Some(body) = st.body.as_mut() else {
                    let connect = tokio::select! {
                        biased;
                        () = st.sync.session.ended(session) => return None,
                        res = st.sync.under_session(Some(session), st.sync.listen(st.chan)) => res,
                    };
                    match connect {
                        Ok(body) => {
                            st.body = Some(body);
                            st.buffer.clear();
                            st.wait = Duration::from_secs(1);
                            return Some((Event::Connected, st));
                        }
                        Err(e) if e.kind == Kind::SignedOut => return None,
                        Err(e) => {
                            let wait = st.wait;
                            st.wait = (st.wait * 2).min(MAX_BACKOFF);
                            st.retry = Some(wait);
                            return Some((Event::Lost(e.to_string()), st));
                        }
                    }
                };
                let next = tokio::select! {
                    biased;
                    () = st.sync.session.ended(session) => return None,
                    chunk = body.next() => chunk,
                };
                let lost = match next {
                    Some(Ok(chunk)) => {
                        st.buffer.extend_from_slice(&chunk);
                        continue;
                    }
                    Some(Err(e)) => format!("the event stream failed: {e}"),
                    None => "the event stream ended".to_string(),
                };
                st.body = None;
                let wait = st.wait;
                st.wait = (st.wait * 2).min(MAX_BACKOFF);
                st.retry = Some(wait);
                return Some((Event::Lost(lost), st));
            }
        })
    }

    pub(super) async fn listen(&self, chan: &str) -> Result<Body, Error> {
        let response = self.send(Method::GET, &format!("/sse/listen?chan={chan}"), |r| r.header(header::ACCEPT, "text/event-stream")).await?;
        let stream = response.headers().get(header::CONTENT_TYPE).and_then(|v| v.to_str().ok()).is_some_and(|v| v.starts_with("text/event-stream"));
        if response.status() != StatusCode::OK {
            return Err(refusal(response).await);
        }
        if !stream {
            // `{"code": 2}`, or another refusal as JSON.
            return Err(self.json::<Value>(response).await.err().unwrap_or_else(|| Error::new(Kind::Invalid, "not an event stream")));
        }
        Ok(Box::pin(response.bytes_stream()))
    }

    /// An event of this app (of this team, or of none) written by another
    /// device.
    pub(super) fn heard(&self, value: &Value) -> Option<Event> {
        let team = value["team"].as_str().map(|t| canonical(t).unwrap_or_default());
        if team.as_deref() != self.team.as_ref().map(|t| t.id.as_str()) {
            return None;
        }
        if value["event"] == "team" {
            return value["change"].as_str().map(|c| Event::Team { change: c.to_string() });
        }
        if value["app"] != self.app.as_str() {
            return None;
        }
        if value["event"] == "log" {
            return value["seq"].as_i64().map(|seq| Event::Log { seq });
        }
        if value["event"] != "sync" {
            return None;
        }
        let name = value["name"].as_str()?.to_string();
        let etag = value["etag"].as_str().map(str::to_string);
        let own = etag.is_some() && self.written.lock().unwrap_or_else(|e| e.into_inner()).get(&name) == etag.as_ref();
        (!own).then_some(Event::Changed { name, etag })
    }
}

/// Finds the first SSE blank-line delimiter in [buffer], supporting LF, CRLF,
/// and CR line endings (including CRLF split across chunks).
/// Returns `(block_end, next_start)`.
fn find_delimiter(buffer: &[u8]) -> Option<(usize, usize)> {
    let len = buffer.len();
    let mut i = 0;
    while i < len {
        let (first_end, first_was_crlf) = match buffer[i] {
            b'\n' => (i + 1, false),
            b'\r' => {
                if i + 1 == len {
                    return None;
                }
                if buffer[i + 1] == b'\n' { (i + 2, true) } else { (i + 1, false) }
            }
            _ => {
                i += 1;
                continue;
            }
        };
        if first_end >= len {
            return None;
        }
        match buffer[first_end] {
            b'\n' => return Some((i, first_end + 1)),
            b'\r' => {
                if first_end + 1 == len {
                    if first_was_crlf {
                        // Wait for a possible trailing `\n` of `\r\n\r\n`.
                        return None;
                    }
                    // Bare `\r\r` or `\n\r` at buffer end: complete blank line.
                    return Some((i, first_end + 1));
                }
                let next = if buffer[first_end + 1] == b'\n' { first_end + 2 } else { first_end + 1 };
                return Some((i, next));
            }
            _ => i = first_end,
        }
    }
    None
}

/// Splits an SSE frame block into lines across CRLF, LF, and bare CR endings.
fn sse_lines(text: &str) -> impl Iterator<Item = &str> {
    text.split('\n').flat_map(|part| part.strip_suffix('\r').unwrap_or(part).split('\r'))
}

/// The next complete event in [buffer] (its `data:` lines as JSON), taken
/// out; comments (`: ping`) and other fields are skipped. Returns `Err(())`
/// when a single frame (complete or incomplete) exceeds [`MAX_SSE_FRAME`].
fn take_event(buffer: &mut Vec<u8>) -> Result<Option<Value>, ()> {
    take_event_with_cap(buffer, MAX_SSE_FRAME)
}

pub(super) fn take_event_with_cap(buffer: &mut Vec<u8>, max_frame: usize) -> Result<Option<Value>, ()> {
    loop {
        let Some((block_end, next_start)) = find_delimiter(buffer) else {
            return if buffer.len() > max_frame { Err(()) } else { Ok(None) };
        };
        if block_end > max_frame {
            return Err(());
        }
        let block: Vec<u8> = buffer.drain(..next_start).collect();
        let text = String::from_utf8_lossy(&block[..block_end]);
        let data: String = sse_lines(&text).filter_map(|l| l.strip_prefix("data:")).map(str::trim_start).collect::<Vec<_>>().join("\n");
        if data.is_empty() {
            continue;
        }
        if let Ok(value) = serde_json::from_str(&data) {
            return Ok(Some(value));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn take_event_handles_crlf_cr_split_crlf_and_frame_cap() {
        // CRLF split across chunks
        let mut buf = b"data: {\"a\":1}\r\n\r".to_vec();
        assert_eq!(take_event_with_cap(&mut buf, 1024), Ok(None));
        buf.extend_from_slice(b"\ndata: {\"a\":2}\r\n\r\n");
        assert_eq!(take_event_with_cap(&mut buf, 1024), Ok(Some(serde_json::json!({"a": 1}))));
        assert_eq!(take_event_with_cap(&mut buf, 1024), Ok(Some(serde_json::json!({"a": 2}))));
        assert_eq!(take_event_with_cap(&mut buf, 1024), Ok(None));

        // Bare CR delimiters and multi-line CR frame
        let mut cr = b"id: 1\rdata: {\"b\":3}\r\r".to_vec();
        assert_eq!(take_event_with_cap(&mut cr, 1024), Ok(Some(serde_json::json!({"b": 3}))));
        assert!(cr.is_empty());

        // Multiple small complete events in one buffer larger than cap remain valid
        let mut multi = Vec::new();
        for i in 0..10 {
            multi.extend_from_slice(format!("data: {{\"n\":{i}}}\n\n").as_bytes());
        }
        assert!(multi.len() > 64);
        for i in 0..10 {
            assert_eq!(take_event_with_cap(&mut multi, 64), Ok(Some(serde_json::json!({"n": i}))));
        }
        assert_eq!(take_event_with_cap(&mut multi, 64), Ok(None));

        // Oversized incomplete frame triggers Err(())
        let mut huge = vec![b'x'; 65];
        assert_eq!(take_event_with_cap(&mut huge, 64), Err(()));
    }
}
