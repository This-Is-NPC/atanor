//! HTTP ingress types, buffered responses, streaming responses, and SSE helpers.

use std::borrow::Cow;
use std::fmt;

use wasi::http::types::{
    Fields, IncomingBody, IncomingRequest, Method, OutgoingBody, OutgoingResponse,
    ResponseOutparam, Scheme,
};
use wasi::io::streams::OutputStream;

/// Maximum bytes written in a single `blocking_write_and_flush` call per WASI spec.
const WASI_WRITE_CHUNK: usize = 4096;
/// Chunk size used when reading an incoming request body.
const WASI_READ_CHUNK: u64 = 65_536;

/// An incoming HTTP request delivered to a worker.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Request {
    /// Uppercase HTTP method (e.g. `"GET"`, `"POST"`).
    pub method: String,
    /// Optional request scheme (e.g. `"http"`, `"https"`).
    pub scheme: Option<String>,
    /// Authority / host header (e.g. `"example.com"` or `"localhost:4000"`).
    pub authority: String,
    /// Path component without the query string (e.g. `"/rooms/lobby"`).
    pub path: String,
    /// Raw query string without the leading `?` (e.g. `"limit=10&after=0"`).
    pub query: String,
    /// Request headers as `(name, value)` pairs.
    pub headers: Vec<(String, String)>,
    /// Full request body bytes.
    pub body: Vec<u8>,
}

impl Request {
    /// Returns the HTTP method (e.g. `"GET"`).
    #[must_use]
    pub fn method(&self) -> &str {
        &self.method
    }

    /// Returns the request path without the query string.
    #[must_use]
    pub fn path(&self) -> &str {
        &self.path
    }

    /// Returns the raw query string without a leading `?`.
    #[must_use]
    pub fn query(&self) -> &str {
        &self.query
    }

    /// Returns the request authority (host and optional port).
    #[must_use]
    pub fn authority(&self) -> &str {
        &self.authority
    }

    /// Returns the non-empty `/`-delimited path segments.
    #[must_use]
    pub fn path_segments(&self) -> Vec<&str> {
        self.path.split('/').filter(|s| !s.is_empty()).collect()
    }

    /// Returns all request headers.
    #[must_use]
    pub fn headers(&self) -> &[(String, String)] {
        &self.headers
    }

    /// Returns the first header matching `name` (ASCII case-insensitive).
    #[must_use]
    pub fn header(&self, name: &str) -> Option<&str> {
        find_header(&self.headers, name)
    }

    /// Returns all header values matching `name` (ASCII case-insensitive).
    #[must_use]
    pub fn header_all(&self, name: &str) -> Vec<&str> {
        self.headers
            .iter()
            .filter(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
            .collect()
    }

    /// Looks up and percent-decodes the first query parameter named `name`.
    #[must_use]
    pub fn query_param(&self, name: &str) -> Option<String> {
        find_query_param(&self.query, name)
    }

    /// Parses and percent-decodes all `key=value` pairs from the query string.
    #[must_use]
    pub fn query_params(&self) -> Vec<(String, String)> {
        parse_query_params(&self.query)
    }

    /// Returns the raw request body bytes.
    #[must_use]
    pub fn body(&self) -> &[u8] {
        &self.body
    }

    /// Returns the request body as UTF-8.
    pub fn body_str(&self) -> Result<&str, std::str::Utf8Error> {
        std::str::from_utf8(&self.body)
    }

    /// Returns the request body decoded lossily as UTF-8.
    #[must_use]
    pub fn body_string_lossy(&self) -> Cow<'_, str> {
        String::from_utf8_lossy(&self.body)
    }

    /// Deserializes the JSON request body into `T`.
    #[cfg(feature = "json")]
    pub fn json<T: serde::de::DeserializeOwned>(&self) -> Result<T, serde_json::Error> {
        serde_json::from_slice(&self.body)
    }
}

/// A buffered HTTP response returned by [`HttpHandler::handle`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Response {
    /// HTTP status code (e.g. `200`, `201`, `404`).
    pub status: u16,
    /// Response headers as `(name, value)` pairs.
    pub headers: Vec<(String, String)>,
    /// Response body bytes.
    pub body: Vec<u8>,
}

impl Response {
    /// Creates a response with `status` and raw `body` bytes and no headers.
    #[must_use]
    pub fn new(status: u16, body: impl Into<Vec<u8>>) -> Self {
        Self {
            status,
            headers: Vec::new(),
            body: body.into(),
        }
    }

    /// Creates a `200 OK` `text/plain` response.
    #[must_use]
    pub fn ok(body: impl Into<String>) -> Self {
        Self::text(200, body)
    }

    /// Creates a `text/plain` response with the given status code.
    #[must_use]
    pub fn text(status: u16, body: impl Into<String>) -> Self {
        Self {
            status,
            headers: vec![("content-type".to_string(), "text/plain".to_string())],
            body: body.into().into_bytes(),
        }
    }

    /// Creates a binary response with the given `content_type`.
    #[must_use]
    pub fn bytes(status: u16, content_type: impl Into<String>, body: impl Into<Vec<u8>>) -> Self {
        Self {
            status,
            headers: vec![("content-type".to_string(), content_type.into())],
            body: body.into(),
        }
    }

    /// Creates an `application/json` response from a pre-serialized JSON string.
    #[must_use]
    pub fn json_raw(status: u16, body: impl Into<String>) -> Self {
        Self {
            status,
            headers: vec![("content-type".to_string(), "application/json".to_string())],
            body: body.into().into_bytes(),
        }
    }

    /// Serializes `value` as JSON and returns an `application/json` response.
    #[cfg(feature = "json")]
    pub fn json<T: serde::Serialize>(status: u16, value: &T) -> Result<Self, serde_json::Error> {
        let body = serde_json::to_vec(value)?;
        Ok(Self {
            status,
            headers: vec![("content-type".to_string(), "application/json".to_string())],
            body,
        })
    }

    /// Creates an empty-body response with the given status code.
    #[must_use]
    pub fn empty(status: u16) -> Self {
        Self {
            status,
            headers: Vec::new(),
            body: Vec::new(),
        }
    }

    /// Appends a response header and returns `self`.
    #[must_use]
    pub fn header(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.headers.push((name.into(), value.into()));
        self
    }

    /// Replaces the HTTP status code and returns `self`.
    #[must_use]
    pub fn status(mut self, status: u16) -> Self {
        self.status = status;
        self
    }
}

/// Errors that can occur when writing a streaming HTTP response.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamError {
    /// One or more response header names or values were rejected by `wasi:http`.
    InvalidHeaders(String),
    /// The HTTP status code was rejected by `wasi:http`.
    InvalidStatus(u16),
    /// The outgoing response body stream could not be acquired.
    BodyUnavailable,
    /// Writing or flushing a chunk failed (for example, client disconnect).
    WriteFailed(String),
    /// Finalizing the outgoing body failed.
    FinishFailed(String),
    /// JSON serialization failed while sending an SSE event.
    #[cfg(feature = "json")]
    Json(String),
}

impl fmt::Display for StreamError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidHeaders(msg) => write!(f, "invalid response headers: {msg}"),
            Self::InvalidStatus(code) => write!(f, "invalid HTTP status code: {code}"),
            Self::BodyUnavailable => write!(f, "outgoing response body unavailable"),
            Self::WriteFailed(msg) => write!(f, "stream write failed: {msg}"),
            Self::FinishFailed(msg) => write!(f, "stream finish failed: {msg}"),
            #[cfg(feature = "json")]
            Self::Json(msg) => write!(f, "JSON serialization failed: {msg}"),
        }
    }
}

impl std::error::Error for StreamError {}

/// A handle for committing either a buffered or streaming HTTP response.
///
/// Passed to [`HttpStreamHandler::handle`]. Call [`ResponseStream::send`] for a
/// buffered response, [`ResponseStream::start`] for arbitrary chunked output,
/// or [`ResponseStream::start_sse`] for Server-Sent Events (`text/event-stream`).
pub struct ResponseStream {
    out: ResponseOutparam,
}

impl ResponseStream {
    pub(crate) fn new(out: ResponseOutparam) -> Self {
        Self { out }
    }

    /// Sends a complete buffered [`Response`] and closes the stream.
    pub fn send(self, response: Response) -> Result<(), StreamError> {
        let headers: Vec<(&str, &str)> = response
            .headers
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        let mut writer = self.start(response.status, &headers)?;
        if !response.body.is_empty() {
            writer.write(&response.body)?;
        }
        writer.finish()
    }

    /// Commits response status and headers and returns a [`StreamWriter`] for
    /// incremental body chunks.
    pub fn start(self, status: u16, headers: &[(&str, &str)]) -> Result<StreamWriter, StreamError> {
        let entries: Vec<(String, Vec<u8>)> = headers
            .iter()
            .map(|(k, v)| ((*k).to_string(), v.as_bytes().to_vec()))
            .collect();
        let fields = Fields::from_list(&entries)
            .map_err(|e| StreamError::InvalidHeaders(format!("{e:?}")))?;
        let head = OutgoingResponse::new(fields);
        head.set_status_code(status)
            .map_err(|()| StreamError::InvalidStatus(status))?;
        let body = head.body().map_err(|()| StreamError::BodyUnavailable)?;
        ResponseOutparam::set(self.out, Ok(head));
        let stream = body.write().map_err(|()| StreamError::BodyUnavailable)?;
        Ok(StreamWriter {
            body: Some(body),
            stream: Some(stream),
        })
    }

    /// Starts a `200 OK` Server-Sent Events stream (`content-type: text/event-stream`,
    /// `cache-control: no-cache`).
    pub fn start_sse(self) -> Result<SseWriter, StreamError> {
        self.start_sse_with_headers(&[])
    }

    /// Starts a `200 OK` Server-Sent Events stream with additional response headers.
    pub fn start_sse_with_headers(
        self,
        extra_headers: &[(&str, &str)],
    ) -> Result<SseWriter, StreamError> {
        let mut headers = Vec::with_capacity(extra_headers.len() + 2);
        headers.push(("content-type", "text/event-stream"));
        headers.push(("cache-control", "no-cache"));
        headers.extend_from_slice(extra_headers);
        let writer = self.start(200, &headers)?;
        Ok(SseWriter { writer })
    }
}

/// Incremental HTTP response body writer backed by `wasi:http` `OutgoingBody`.
///
/// Automatically chunks writes into `<= 4096`-byte WASI stream calls and
/// ensures the `OutputStream` is dropped before `OutgoingBody::finish`.
pub struct StreamWriter {
    body: Option<OutgoingBody>,
    stream: Option<OutputStream>,
}

impl StreamWriter {
    /// Writes and flushes all bytes in `data`, splitting into WASI-sized chunks.
    pub fn write(&mut self, data: &[u8]) -> Result<(), StreamError> {
        let stream = self.stream.as_ref().ok_or(StreamError::BodyUnavailable)?;
        for chunk in data.chunks(WASI_WRITE_CHUNK) {
            stream
                .blocking_write_and_flush(chunk)
                .map_err(|e| StreamError::WriteFailed(format!("{e:?}")))?;
        }
        Ok(())
    }

    /// Writes and flushes a UTF-8 string slice.
    pub fn write_str(&mut self, text: &str) -> Result<(), StreamError> {
        self.write(text.as_bytes())
    }

    /// Closes the output stream and finishes the `OutgoingBody`.
    pub fn finish(mut self) -> Result<(), StreamError> {
        // Drop the child OutputStream before calling OutgoingBody::finish.
        drop(self.stream.take());
        if let Some(body) = self.body.take() {
            OutgoingBody::finish(body, None)
                .map_err(|e| StreamError::FinishFailed(format!("{e:?}")))?;
        }
        Ok(())
    }
}

impl Drop for StreamWriter {
    fn drop(&mut self) {
        // Ensure child stream is dropped before the parent OutgoingBody.
        drop(self.stream.take());
        drop(self.body.take());
    }
}

/// A Server-Sent Event (`text/event-stream`) frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseEvent {
    /// Optional `event:` field.
    pub event: Option<String>,
    /// Optional `id:` field.
    pub id: Option<String>,
    /// Optional `retry:` field in milliseconds.
    pub retry_ms: Option<u64>,
    /// Event payload written as one or more `data:` lines.
    pub data: String,
}

impl SseEvent {
    /// Creates an SSE event with `data`.
    #[must_use]
    pub fn data(data: impl Into<String>) -> Self {
        Self {
            event: None,
            id: None,
            retry_ms: None,
            data: data.into(),
        }
    }

    /// Sets the `event:` name.
    #[must_use]
    pub fn event(mut self, event: impl Into<String>) -> Self {
        self.event = Some(event.into());
        self
    }

    /// Sets the `id:` field.
    #[must_use]
    pub fn id(mut self, id: impl Into<String>) -> Self {
        self.id = Some(id.into());
        self
    }

    /// Sets the `retry:` duration in milliseconds.
    #[must_use]
    pub fn retry_ms(mut self, ms: u64) -> Self {
        self.retry_ms = Some(ms);
        self
    }

    /// Encodes the event into wire format (`event:`, `id:`, `retry:`, `data:` lines + `\n\n`).
    #[must_use]
    pub fn encode(&self) -> String {
        let mut out = String::new();
        if let Some(id) = &self.id {
            out.push_str("id: ");
            push_sanitized_line(&mut out, id);
            out.push('\n');
        }
        if let Some(event) = &self.event {
            out.push_str("event: ");
            push_sanitized_line(&mut out, event);
            out.push('\n');
        }
        if let Some(retry) = self.retry_ms {
            out.push_str("retry: ");
            out.push_str(&retry.to_string());
            out.push('\n');
        }
        if self.data.is_empty() {
            out.push_str("data:\n");
        } else {
            for line in self.data.split('\n') {
                let line = line.strip_suffix('\r').unwrap_or(line);
                out.push_str("data: ");
                out.push_str(line);
                out.push('\n');
            }
        }
        out.push('\n');
        out
    }
}

/// Server-Sent Events (`text/event-stream`) writer wrapping [`StreamWriter`].
pub struct SseWriter {
    writer: StreamWriter,
}

impl SseWriter {
    /// Sends a formatted [`SseEvent`] and flushes immediately.
    pub fn send(&mut self, event: &SseEvent) -> Result<(), StreamError> {
        let encoded = event.encode();
        self.writer.write(encoded.as_bytes())
    }

    /// Sends a `data:`-only SSE event.
    pub fn send_data(&mut self, data: &str) -> Result<(), StreamError> {
        self.send(&SseEvent::data(data))
    }

    /// Sends a named SSE event (`event:` + `data:`).
    pub fn send_event(&mut self, event: &str, data: &str) -> Result<(), StreamError> {
        self.send(&SseEvent::data(data).event(event))
    }

    /// Serializes `value` as JSON and sends it as an SSE event.
    #[cfg(feature = "json")]
    pub fn send_json<T: serde::Serialize>(
        &mut self,
        event: Option<&str>,
        value: &T,
    ) -> Result<(), StreamError> {
        let data = serde_json::to_string(value).map_err(|e| StreamError::Json(e.to_string()))?;
        let mut sse = SseEvent::data(data);
        if let Some(name) = event {
            sse = sse.event(name);
        }
        self.send(&sse)
    }

    /// Writes an SSE comment line (e.g. `: keepalive\n\n`).
    pub fn comment(&mut self, text: &str) -> Result<(), StreamError> {
        let encoded = encode_sse_comment(text);
        self.writer.write(encoded.as_bytes())
    }

    /// Finishes the SSE stream cleanly.
    pub fn finish(self) -> Result<(), StreamError> {
        self.writer.finish()
    }
}

/// Trait implemented by workers serving buffered HTTP requests.
///
/// Export with [`crate::export_http!`].
pub trait HttpHandler {
    /// Handles a single incoming HTTP request and returns a buffered response.
    fn handle(request: Request) -> Response;
}

/// Trait implemented by workers serving streaming (or mixed buffered/streaming)
/// HTTP responses.
///
/// Export with [`crate::export_http_stream!`].
pub trait HttpStreamHandler {
    /// Handles a single incoming HTTP request using [`ResponseStream`].
    fn handle(request: Request, response: ResponseStream);
}

/// Exports `wasi:http/incoming-handler` for a type implementing [`HttpHandler`].
#[macro_export]
macro_rules! export_http {
    ($ty:ty) => {
        const _: () = {
            struct __AtanorHttpExport;
            impl $crate::__private::wasi::exports::http::incoming_handler::Guest
                for __AtanorHttpExport
            {
                fn handle(
                    request: $crate::__private::wasi::http::types::IncomingRequest,
                    out: $crate::__private::wasi::http::types::ResponseOutparam,
                ) {
                    $crate::http::__private::dispatch_http::<$ty>(request, out);
                }
            }
            $crate::__private::wasi::http::proxy::export!(
                __AtanorHttpExport with_types_in $crate::__private::wasi
            );
        };
    };
}

/// Exports `wasi:http/incoming-handler` for a type implementing [`HttpStreamHandler`].
#[macro_export]
macro_rules! export_http_stream {
    ($ty:ty) => {
        const _: () = {
            struct __AtanorHttpStreamExport;
            impl $crate::__private::wasi::exports::http::incoming_handler::Guest
                for __AtanorHttpStreamExport
            {
                fn handle(
                    request: $crate::__private::wasi::http::types::IncomingRequest,
                    out: $crate::__private::wasi::http::types::ResponseOutparam,
                ) {
                    $crate::http::__private::dispatch_http_stream::<$ty>(request, out);
                }
            }
            $crate::__private::wasi::http::proxy::export!(
                __AtanorHttpStreamExport with_types_in $crate::__private::wasi
            );
        };
    };
}

/// Internal runtime dispatch helpers used by [`export_http!`] and [`export_http_stream!`].
#[doc(hidden)]
pub mod __private {
    use super::*;

    pub fn dispatch_http<T: HttpHandler>(request: IncomingRequest, out: ResponseOutparam) {
        let req = read_incoming_request(request);
        let resp = T::handle(req);
        let _ = ResponseStream::new(out).send(resp);
    }

    pub fn dispatch_http_stream<T: HttpStreamHandler>(
        request: IncomingRequest,
        out: ResponseOutparam,
    ) {
        let req = read_incoming_request(request);
        T::handle(req, ResponseStream::new(out));
    }
}

fn read_incoming_request(request: IncomingRequest) -> Request {
    let method = match request.method() {
        Method::Get => "GET".to_string(),
        Method::Post => "POST".to_string(),
        Method::Put => "PUT".to_string(),
        Method::Delete => "DELETE".to_string(),
        Method::Patch => "PATCH".to_string(),
        Method::Head => "HEAD".to_string(),
        Method::Options => "OPTIONS".to_string(),
        Method::Connect => "CONNECT".to_string(),
        Method::Trace => "TRACE".to_string(),
        Method::Other(m) => m,
    };
    let scheme = request.scheme().map(|s| match s {
        Scheme::Http => "http".to_string(),
        Scheme::Https => "https".to_string(),
        Scheme::Other(other) => other,
    });
    let authority = request.authority().unwrap_or_default();
    let target = request.path_with_query().unwrap_or_default();
    let (path, query) = split_target(&target);
    let headers = request
        .headers()
        .entries()
        .into_iter()
        .map(|(n, v)| (n, String::from_utf8_lossy(&v).into_owned()))
        .collect();
    let body = request
        .consume()
        .map(read_incoming_body)
        .unwrap_or_default();
    Request {
        method,
        scheme,
        authority,
        path: path.to_string(),
        query: query.to_string(),
        headers,
        body,
    }
}

fn read_incoming_body(body: IncomingBody) -> Vec<u8> {
    let mut out = Vec::new();
    if let Ok(stream) = body.stream() {
        while let Ok(chunk) = stream.blocking_read(WASI_READ_CHUNK) {
            out.extend_from_slice(&chunk);
        }
        drop(stream);
    }
    let _ = IncomingBody::finish(body);
    out
}

pub(crate) fn split_target(target: &str) -> (&str, &str) {
    target.split_once('?').unwrap_or((target, ""))
}

pub(crate) fn find_header<'a>(headers: &'a [(String, String)], name: &str) -> Option<&'a str> {
    headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(name))
        .map(|(_, v)| v.as_str())
}

pub(crate) fn find_query_param(query: &str, name: &str) -> Option<String> {
    if query.is_empty() {
        return None;
    }
    query.split('&').find_map(|pair| {
        if pair.is_empty() {
            return None;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        (percent_decode(k) == name).then(|| percent_decode(v))
    })
}

pub(crate) fn parse_query_params(query: &str) -> Vec<(String, String)> {
    if query.is_empty() {
        return Vec::new();
    }
    query
        .split('&')
        .filter(|pair| !pair.is_empty())
        .map(|pair| {
            let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
            (percent_decode(k), percent_decode(v))
        })
        .collect()
}

/// Decodes `application/x-www-form-urlencoded` / query percent-encoding (`+` and `%XX`).
#[must_use]
pub fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' => {
                if let Some(hex) = bytes.get(i + 1..i + 3) {
                    if let (Some(hi), Some(lo)) = (hex_nibble(hex[0]), hex_nibble(hex[1])) {
                        out.push((hi << 4) | lo);
                        i += 3;
                        continue;
                    }
                }
                out.push(b'%');
                i += 1;
            }
            byte => {
                out.push(byte);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn push_sanitized_line(out: &mut String, s: &str) {
    for c in s.chars() {
        if c != '\r' && c != '\n' {
            out.push(c);
        }
    }
}

fn encode_sse_comment(text: &str) -> String {
    let mut out = String::from(": ");
    push_sanitized_line(&mut out, text);
    out.push_str("\n\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_headers_and_query_params() {
        let req = Request {
            method: "POST".into(),
            scheme: Some("https".into()),
            authority: "example.com".into(),
            path: "/rooms/alpha/scores".into(),
            query: "player=ana+maria&note=hello%20world%21&empty=&bad=%ZZ".into(),
            headers: vec![
                ("Content-Type".into(), "application/json".into()),
                ("x-custom".into(), "one".into()),
                ("X-Custom".into(), "two".into()),
            ],
            body: br#"{"points":42}"#.to_vec(),
        };

        assert_eq!(req.method(), "POST");
        assert_eq!(req.path(), "/rooms/alpha/scores");
        assert_eq!(req.path_segments(), vec!["rooms", "alpha", "scores"]);
        assert_eq!(req.header("content-type"), Some("application/json"));
        assert_eq!(req.header("X-CUSTOM"), Some("one"));
        assert_eq!(req.header_all("x-custom"), vec!["one", "two"]);
        assert_eq!(req.header("missing"), None);

        assert_eq!(req.query_param("player").as_deref(), Some("ana maria"));
        assert_eq!(req.query_param("note").as_deref(), Some("hello world!"));
        assert_eq!(req.query_param("empty").as_deref(), Some(""));
        assert_eq!(req.query_param("bad").as_deref(), Some("%ZZ"));
        assert_eq!(req.query_param("missing"), None);
        assert_eq!(req.query_params().len(), 4);
        assert_eq!(req.body_str().unwrap(), r#"{"points":42}"#);
    }

    #[cfg(feature = "json")]
    #[test]
    fn request_and_response_json_roundtrip() {
        #[derive(Debug, PartialEq, serde::Serialize, serde::Deserialize)]
        struct Payload {
            player: String,
            points: i64,
        }

        let input = Payload {
            player: "ana".into(),
            points: 10,
        };
        let resp = Response::json(201, &input)
            .unwrap()
            .header("x-version", "2");
        assert_eq!(resp.status, 201);
        assert_eq!(
            find_header(&resp.headers, "content-type"),
            Some("application/json")
        );
        assert_eq!(find_header(&resp.headers, "x-version"), Some("2"));

        let req = Request {
            body: resp.body,
            ..Request::default()
        };
        let decoded: Payload = req.json().unwrap();
        assert_eq!(decoded, input);
    }

    #[test]
    fn response_builders() {
        let ok = Response::ok("hi");
        assert_eq!(ok.status, 200);
        assert_eq!(ok.body, b"hi");
        assert_eq!(find_header(&ok.headers, "content-type"), Some("text/plain"));

        let bin = Response::bytes(202, "application/octet-stream", vec![1, 2, 3]);
        assert_eq!(bin.status, 202);
        assert_eq!(bin.body, vec![1, 2, 3]);
        assert_eq!(
            find_header(&bin.headers, "content-type"),
            Some("application/octet-stream")
        );

        let empty = Response::empty(204).status(205);
        assert_eq!(empty.status, 205);
        assert!(empty.body.is_empty());
    }

    #[test]
    fn sse_event_encodes_fields_and_multiline_data() {
        let ev = SseEvent::data("line1\nline2\r\nline3")
            .id("42")
            .event("score")
            .retry_ms(3_000);
        assert_eq!(
            ev.encode(),
            "id: 42\nevent: score\nretry: 3000\ndata: line1\ndata: line2\ndata: line3\n\n"
        );

        let empty = SseEvent::data("");
        assert_eq!(empty.encode(), "data:\n\n");

        let sanitized = SseEvent::data("ok").event("bad\r\ninject").id("1\n2");
        assert_eq!(sanitized.encode(), "id: 12\nevent: badinject\ndata: ok\n\n");

        assert_eq!(encode_sse_comment("ping\nignored"), ": pingignored\n\n");
    }

    #[test]
    fn split_target_handles_query_and_plain_paths() {
        assert_eq!(split_target("/a/b?x=1&y=2"), ("/a/b", "x=1&y=2"));
        assert_eq!(split_target("/a/b"), ("/a/b", ""));
        assert_eq!(split_target(""), ("", ""));
    }
}
