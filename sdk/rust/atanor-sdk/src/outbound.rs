//! Outbound HTTP requests via `wasi:http/outgoing-handler`.
//!
//! Requires `http.allow` in the worker's `atanor.json`.

use std::fmt;

use wasi::http::outgoing_handler;
use wasi::http::types::{Fields, Method, OutgoingBody, OutgoingRequest, Scheme};

use crate::http::find_header;

const WRITE_CHUNK: usize = 4096;
const READ_CHUNK: u64 = 65_536;

/// An outbound HTTP request sent through `wasi:http/outgoing-handler`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboundRequest {
    /// HTTP method (e.g. `"GET"`, `"POST"`).
    pub method: String,
    /// Full URL including scheme and authority (e.g. `"https://api.example.com/v1/items"`).
    pub url: String,
    /// Request headers.
    pub headers: Vec<(String, String)>,
    /// Optional request body bytes.
    pub body: Vec<u8>,
}

impl OutboundRequest {
    /// Creates a new outbound request with the given method and URL.
    #[must_use]
    pub fn new(method: impl Into<String>, url: impl Into<String>) -> Self {
        Self {
            method: method.into(),
            url: url.into(),
            headers: Vec::new(),
            body: Vec::new(),
        }
    }

    /// Creates an outbound `GET` request.
    #[must_use]
    pub fn get(url: impl Into<String>) -> Self {
        Self::new("GET", url)
    }

    /// Creates an outbound `POST` request.
    #[must_use]
    pub fn post(url: impl Into<String>) -> Self {
        Self::new("POST", url)
    }

    /// Creates an outbound `PUT` request.
    #[must_use]
    pub fn put(url: impl Into<String>) -> Self {
        Self::new("PUT", url)
    }

    /// Creates an outbound `DELETE` request.
    #[must_use]
    pub fn delete(url: impl Into<String>) -> Self {
        Self::new("DELETE", url)
    }

    /// Appends a request header.
    #[must_use]
    pub fn header(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.headers.push((name.into(), value.into()));
        self
    }

    /// Sets the raw request body bytes.
    #[must_use]
    pub fn body(mut self, body: impl Into<Vec<u8>>) -> Self {
        self.body = body.into();
        self
    }

    /// Serializes `value` as JSON and sets `content-type: application/json`.
    #[cfg(feature = "json")]
    pub fn json<T: serde::Serialize>(mut self, value: &T) -> Result<Self, serde_json::Error> {
        self.body = serde_json::to_vec(value)?;
        if find_header(&self.headers, "content-type").is_none() {
            self.headers
                .push(("content-type".to_string(), "application/json".to_string()));
        }
        Ok(self)
    }
}

/// Response received from an outbound HTTP request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboundResponse {
    /// HTTP status code.
    pub status: u16,
    /// Response headers.
    pub headers: Vec<(String, String)>,
    /// Response body bytes.
    pub body: Vec<u8>,
}

impl OutboundResponse {
    /// Looks up the first response header matching `name` (ASCII case-insensitive).
    #[must_use]
    pub fn header(&self, name: &str) -> Option<&str> {
        find_header(&self.headers, name)
    }

    /// Returns the response body as UTF-8.
    pub fn body_str(&self) -> Result<&str, std::str::Utf8Error> {
        std::str::from_utf8(&self.body)
    }

    /// Deserializes the JSON response body into `T`.
    #[cfg(feature = "json")]
    pub fn json<T: serde::de::DeserializeOwned>(&self) -> Result<T, serde_json::Error> {
        serde_json::from_slice(&self.body)
    }
}

/// Errors returned by [`fetch`] and [`get`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OutboundError {
    /// URL could not be parsed into scheme, authority, and path.
    InvalidUrl(String),
    /// HTTP method was rejected by `wasi:http`.
    InvalidMethod(String),
    /// Request headers were rejected by `wasi:http`.
    InvalidHeaders(String),
    /// The request was refused or failed to start.
    RequestFailed(String),
    /// Writing the request body failed.
    BodyWriteFailed(String),
    /// Reading the response failed.
    ResponseFailed(String),
}

impl fmt::Display for OutboundError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidUrl(u) => write!(f, "invalid URL: {u}"),
            Self::InvalidMethod(m) => write!(f, "invalid HTTP method: {m}"),
            Self::InvalidHeaders(e) => write!(f, "invalid request headers: {e}"),
            Self::RequestFailed(e) => write!(f, "outbound request failed: {e}"),
            Self::BodyWriteFailed(e) => write!(f, "outbound body write failed: {e}"),
            Self::ResponseFailed(e) => write!(f, "outbound response failed: {e}"),
        }
    }
}

impl std::error::Error for OutboundError {}

/// Convenience wrapper for an outbound `GET` request.
pub fn get(url: &str) -> Result<OutboundResponse, OutboundError> {
    fetch(&OutboundRequest::get(url))
}

/// Sends an outbound HTTP request through `wasi:http/outgoing-handler`.
pub fn fetch(request: &OutboundRequest) -> Result<OutboundResponse, OutboundError> {
    let parsed = parse_url(&request.url)?;
    let entries: Vec<(String, Vec<u8>)> = request
        .headers
        .iter()
        .map(|(k, v)| (k.clone(), v.as_bytes().to_vec()))
        .collect();
    let fields =
        Fields::from_list(&entries).map_err(|e| OutboundError::InvalidHeaders(format!("{e:?}")))?;
    let out = OutgoingRequest::new(fields);

    let method = parse_method(&request.method);
    out.set_method(&method)
        .map_err(|()| OutboundError::InvalidMethod(request.method.clone()))?;
    let scheme = match parsed.scheme {
        "http" => Scheme::Http,
        "https" => Scheme::Https,
        other => Scheme::Other(other.to_string()),
    };
    out.set_scheme(Some(&scheme))
        .map_err(|()| OutboundError::InvalidUrl(request.url.clone()))?;
    out.set_authority(Some(parsed.authority))
        .map_err(|()| OutboundError::InvalidUrl(request.url.clone()))?;
    out.set_path_with_query(Some(&parsed.path_with_query))
        .map_err(|()| OutboundError::InvalidUrl(request.url.clone()))?;

    if !request.body.is_empty() {
        let body = out
            .body()
            .map_err(|()| OutboundError::BodyWriteFailed("body unavailable".into()))?;
        let stream = body
            .write()
            .map_err(|()| OutboundError::BodyWriteFailed("stream unavailable".into()))?;
        for chunk in request.body.chunks(WRITE_CHUNK) {
            stream
                .blocking_write_and_flush(chunk)
                .map_err(|e| OutboundError::BodyWriteFailed(format!("{e:?}")))?;
        }
        drop(stream);
        OutgoingBody::finish(body, None)
            .map_err(|e| OutboundError::BodyWriteFailed(format!("{e:?}")))?;
    }

    let future = outgoing_handler::handle(out, None)
        .map_err(|e| OutboundError::RequestFailed(format!("{e:?}")))?;
    future.subscribe().block();
    let response = match future.get() {
        Some(Ok(Ok(r))) => r,
        Some(Ok(Err(e))) => return Err(OutboundError::RequestFailed(format!("{e:?}"))),
        _ => return Err(OutboundError::ResponseFailed("no response".into())),
    };

    let status = response.status();
    let headers = response
        .headers()
        .entries()
        .into_iter()
        .map(|(k, v)| (k, String::from_utf8_lossy(&v).into_owned()))
        .collect();
    let incoming_body = response
        .consume()
        .map_err(|()| OutboundError::ResponseFailed("body unavailable".into()))?;
    let stream = incoming_body
        .stream()
        .map_err(|()| OutboundError::ResponseFailed("stream unavailable".into()))?;
    let mut bytes = Vec::new();
    while let Ok(chunk) = stream.blocking_read(READ_CHUNK) {
        bytes.extend_from_slice(&chunk);
    }
    drop(stream);
    let _ = wasi::http::types::IncomingBody::finish(incoming_body);

    Ok(OutboundResponse {
        status,
        headers,
        body: bytes,
    })
}

fn parse_method(method: &str) -> Method {
    match method {
        "GET" => Method::Get,
        "POST" => Method::Post,
        "PUT" => Method::Put,
        "DELETE" => Method::Delete,
        "PATCH" => Method::Patch,
        "HEAD" => Method::Head,
        "OPTIONS" => Method::Options,
        "CONNECT" => Method::Connect,
        "TRACE" => Method::Trace,
        other => Method::Other(other.to_string()),
    }
}

#[derive(Debug, PartialEq, Eq)]
struct ParsedUrl<'a> {
    scheme: &'a str,
    authority: &'a str,
    path_with_query: String,
}

fn parse_url(url: &str) -> Result<ParsedUrl<'_>, OutboundError> {
    let (scheme, rest) = url
        .split_once("://")
        .ok_or_else(|| OutboundError::InvalidUrl(url.to_string()))?;
    if scheme.is_empty() || rest.is_empty() {
        return Err(OutboundError::InvalidUrl(url.to_string()));
    }
    let split_idx = rest.find(['/', '?']).unwrap_or(rest.len());
    let (authority, tail) = rest.split_at(split_idx);
    if authority.is_empty() {
        return Err(OutboundError::InvalidUrl(url.to_string()));
    }
    let path_with_query = if tail.is_empty() {
        "/".to_string()
    } else if tail.starts_with('?') {
        format!("/{tail}")
    } else {
        tail.to_string()
    };
    Ok(ParsedUrl {
        scheme,
        authority,
        path_with_query,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_url_splits_scheme_authority_and_path() {
        assert_eq!(
            parse_url("https://api.example.com/v1/items?a=1").unwrap(),
            ParsedUrl {
                scheme: "https",
                authority: "api.example.com",
                path_with_query: "/v1/items?a=1".into(),
            }
        );
        assert_eq!(
            parse_url("http://127.0.0.1:8080").unwrap(),
            ParsedUrl {
                scheme: "http",
                authority: "127.0.0.1:8080",
                path_with_query: "/".into(),
            }
        );
        assert_eq!(
            parse_url("http://example.com?q=1").unwrap(),
            ParsedUrl {
                scheme: "http",
                authority: "example.com",
                path_with_query: "/?q=1".into(),
            }
        );
        assert!(parse_url("not-a-url").is_err());
        assert!(parse_url("://missing-scheme").is_err());
        assert!(parse_url("http:///no-host").is_err());
    }

    #[test]
    fn outbound_request_builders() {
        let req = OutboundRequest::post("https://example.com/hook")
            .header("x-token", "abc")
            .body(b"hello".to_vec());
        assert_eq!(req.method, "POST");
        assert_eq!(req.url, "https://example.com/hook");
        assert_eq!(req.headers, vec![("x-token".into(), "abc".into())]);
        assert_eq!(req.body, b"hello");
    }
}
