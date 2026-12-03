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
            parser: SseParser,
            wait: Duration,
            /// Waited before the next connection, once [Event::Lost] is out.
            retry: Option<Duration>,
        }
        let session = self.call_session().ok();
        let start = Listen {
            chan,
            sync: self,
            session,
            body: None,
            parser: SseParser::new(MAX_SSE_FRAME),
            wait: Duration::from_secs(1),
            retry: None,
        };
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
                match st.parser.take_event() {
                    Ok(Some(event)) => {
                        if let Some(event) = st.sync.heard(&event) {
                            return Some((event, st));
                        }
                        continue;
                    }
                    Ok(None) => {}
                    Err(()) => {
                        st.body = None;
                        st.parser.clear();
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
                            st.parser.clear();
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
                        st.parser.push(&chunk);
                        continue;
                    }
                    Some(Err(e)) => format!("the event stream failed: {e}"),
                    None => "the event stream ended".to_string(),
                };
                st.body = None;
                st.parser.clear();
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

/// Incremental SSE frame parser supporting LF, CRLF, and CR line endings
/// across arbitrary chunk boundaries, with a per-frame size cap applied only
/// to the event payload (excluding delimiter bytes).
struct SseParser {
    buffer: Vec<u8>,
    /// Next byte offset in `buffer` where a new blank-line delimiter could start.
    scan_from: usize,
    /// The previous blank-line delimiter ended on a `\r` at the end of a chunk;
    /// consume one optional leading `\n` on the next chunk so a split CRLF does
    /// not leak into the following event or its frame-size budget.
    skip_leading_lf: bool,
    max_frame: usize,
}

impl SseParser {
    fn new(max_frame: usize) -> Self {
        Self { buffer: Vec::new(), scan_from: 0, skip_leading_lf: false, max_frame }
    }

    fn clear(&mut self) {
        if self.buffer.capacity() > self.max_frame {
            self.buffer = Vec::new();
        } else {
            self.buffer.clear();
        }
        self.scan_from = 0;
        self.skip_leading_lf = false;
    }

    fn push(&mut self, mut bytes: &[u8]) {
        if self.skip_leading_lf && !bytes.is_empty() {
            self.skip_leading_lf = false;
            if bytes[0] == b'\n' {
                bytes = &bytes[1..];
            }
        }
        self.buffer.extend_from_slice(bytes);
    }

    /// The next complete event in the buffer (its `data:` lines as JSON), taken
    /// out; comments (`: ping`) and other fields are skipped. Returns `Err(())`
    /// when a single frame (complete or incomplete) exceeds `max_frame`.
    fn take_event(&mut self) -> Result<Option<Value>, ()> {
        loop {
            let (block_end, next_start, trailing_cr) = match find_delimiter(&self.buffer, self.scan_from) {
                Ok(found) => found,
                Err(next_scan) => {
                    self.scan_from = next_scan;
                    let payload_len = self.buffer.len() - pending_delimiter_suffix(&self.buffer);
                    return if payload_len > self.max_frame { Err(()) } else { Ok(None) };
                }
            };
            if block_end > self.max_frame {
                return Err(());
            }
            let block: Vec<u8> = self.buffer.drain(..next_start).collect();
            self.scan_from = 0;
            if trailing_cr {
                self.skip_leading_lf = true;
            }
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
}

/// Finds the first SSE blank-line delimiter in [buffer] starting at [start],
/// supporting LF, CRLF, and bare CR line endings (including CRLF split across
/// chunks).
/// Returns `Ok((block_end, next_start, trailing_cr))` when found (where
/// `trailing_cr` is true when the blank-line terminator is a `\r` at the very
/// end of [buffer], so a following `\n` in the next chunk must be skipped), or
/// `Err(next_scan)` with the earliest byte offset that could start a delimiter
/// once more bytes arrive.
fn find_delimiter(buffer: &[u8], start: usize) -> Result<(usize, usize, bool), usize> {
    let len = buffer.len();
    if len == 0 {
        return Err(0);
    }
    // A leading blank line ends an empty event immediately rather than
    // counting toward the following event's payload size.
    if start == 0 {
        match buffer[0] {
            b'\n' => return Ok((0, 1, false)),
            b'\r' => {
                if len == 1 {
                    return Ok((0, 1, true));
                }
                let next = if buffer[1] == b'\n' { 2 } else { 1 };
                return Ok((0, next, false));
            }
            _ => {}
        }
    }
    let mut i = start;
    while i < len {
        let first_end = match buffer[i] {
            b'\n' => i + 1,
            b'\r' => {
                if i + 1 == len {
                    return Err(i);
                }
                if buffer[i + 1] == b'\n' { i + 2 } else { i + 1 }
            }
            _ => {
                i += 1;
                continue;
            }
        };
        if first_end >= len {
            return Err(i);
        }
        match buffer[first_end] {
            b'\n' => return Ok((i, first_end + 1, false)),
            b'\r' => {
                if first_end + 1 == len {
                    // Dispatch immediately on CR (valid SSE line ending) and let
                    // SseParser skip one optional trailing LF in the next chunk.
                    return Ok((i, first_end + 1, true));
                }
                let next = if buffer[first_end + 1] == b'\n' { first_end + 2 } else { first_end + 1 };
                return Ok((i, next, false));
            }
            _ => i = first_end,
        }
    }
    Err(len)
}

/// Trailing bytes in an incomplete buffer that may be the first line ending of
/// the upcoming blank-line delimiter (`\r\n`, `\n`, or `\r`), excluded from
/// the incomplete frame's payload size so complete and incomplete frames share
/// the exact same payload limit.
fn pending_delimiter_suffix(buffer: &[u8]) -> usize {
    if buffer.ends_with(b"\r\n") {
        2
    } else if matches!(buffer.last(), Some(b'\n' | b'\r')) {
        1
    } else {
        0
    }
}

/// Splits an SSE frame block into lines across CRLF, LF, and bare CR endings.
fn sse_lines(text: &str) -> impl Iterator<Item = &str> {
    text.split('\n').flat_map(|part| part.strip_suffix('\r').unwrap_or(part).split('\r'))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sse_parser_handles_crlf_cr_split_crlf_and_frame_cap() {
        // \r\n\r dispatches immediately without waiting for another byte, and
        // consumes the optional trailing \n on the next chunk.
        let mut p = SseParser::new(1024);
        p.push(b"data: {\"a\":1}\r\n\r");
        assert_eq!(p.take_event(), Ok(Some(serde_json::json!({"a": 1}))));
        assert_eq!(p.take_event(), Ok(None));
        p.push(b"\ndata: {\"a\":2}\r\n\r\n");
        assert_eq!(p.take_event(), Ok(Some(serde_json::json!({"a": 2}))));
        assert_eq!(p.take_event(), Ok(None));

        // \r\n\r followed directly by next event (no trailing \n) keeps all bytes.
        p.push(b"data: {\"a\":3}\r\n\r");
        assert_eq!(p.take_event(), Ok(Some(serde_json::json!({"a": 3}))));
        p.push(b"data: {\"a\":4}\r\n\r\n");
        assert_eq!(p.take_event(), Ok(Some(serde_json::json!({"a": 4}))));
        assert_eq!(p.take_event(), Ok(None));

        // Bare CR delimiters and multi-line CR frame
        let mut cr = SseParser::new(1024);
        cr.push(b"id: 1\rdata: {\"b\":3}\r\r");
        assert_eq!(cr.take_event(), Ok(Some(serde_json::json!({"b": 3}))));
        assert!(cr.buffer.is_empty());

        // Multiple small complete events in one buffer larger than cap remain valid
        let mut multi = SseParser::new(64);
        for i in 0..10 {
            multi.push(format!("data: {{\"n\":{i}}}\n\n").as_bytes());
        }
        assert!(multi.buffer.len() > 64);
        for i in 0..10 {
            assert_eq!(multi.take_event(), Ok(Some(serde_json::json!({"n": i}))));
        }
        assert_eq!(multi.take_event(), Ok(None));

        // Exact cap event followed by split \n | \n succeeds (same limit for complete & incomplete)
        let cap = 64;
        let prefix = "data: {\"s\":\"";
        let suffix = "\"}";
        let pad = "a".repeat(cap - prefix.len() - suffix.len());
        let exact = format!("{prefix}{pad}{suffix}");
        assert_eq!(exact.len(), cap);
        let mut split_lf = SseParser::new(cap);
        split_lf.push(format!("{exact}\n").as_bytes());
        assert_eq!(split_lf.take_event(), Ok(None));
        split_lf.push(b"\n");
        assert_eq!(split_lf.take_event(), Ok(Some(serde_json::json!({"s": pad}))));

        // Exact cap event after mixed LF + split CRLF (\n\r | \n) does not count leftover \n
        let mut mixed = SseParser::new(cap);
        mixed.push(b"data: {\"k\":1}\n\r");
        assert_eq!(mixed.take_event(), Ok(Some(serde_json::json!({"k": 1}))));
        mixed.push(format!("\n{exact}\r\n").as_bytes());
        assert_eq!(mixed.take_event(), Ok(None));
        mixed.push(b"\r\n");
        assert_eq!(mixed.take_event(), Ok(Some(serde_json::json!({"s": pad}))));

        // Oversized incomplete frame triggers Err(())
        let mut huge = SseParser::new(64);
        huge.push(&[b'x'; 65]);
        assert_eq!(huge.take_event(), Err(()));
        // Oversized payload with trailing \n still triggers Err(())
        let mut huge_lf = SseParser::new(64);
        huge_lf.push(&[b'x'; 65]);
        huge_lf.push(b"\n");
        assert_eq!(huge_lf.take_event(), Err(()));

        // Byte-by-byte streaming advances scan_from incrementally and preserves
        // all delimiter variants across arbitrary 1-byte boundaries.
        let stream = b"\n\r\ndata: {\"seq\":1}\r\n\r\ndata: {\"seq\":2}\n\ndata: {\"seq\":3}\r\rdata: {\"seq\":4}\n\r\n";
        let mut inc = SseParser::new(1024);
        let mut got = Vec::new();
        for &b in stream {
            inc.push(&[b]);
            while let Some(ev) = inc.take_event().unwrap() {
                got.push(ev);
            }
            if !inc.buffer.is_empty() {
                assert!(inc.scan_from >= inc.buffer.len().saturating_sub(2));
            }
        }
        assert_eq!(
            got,
            vec![
                serde_json::json!({"seq": 1}),
                serde_json::json!({"seq": 2}),
                serde_json::json!({"seq": 3}),
                serde_json::json!({"seq": 4}),
            ]
        );
        assert_eq!(inc.scan_from, 0);
    }
}
