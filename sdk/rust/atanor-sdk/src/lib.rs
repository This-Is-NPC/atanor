//! Ergonomic Rust SDK for Atanor WebAssembly workers (WIT 0.2.0).
//!
//! `atanor-sdk` generates component bindings directly from Atanor's canonical
//! WIT definitions with **grant minimality** enforced through Cargo features
//! and per-handler export macros:
//!
//! - **Default (`json`)**: HTTP ingress ([`http`]) via `wasi:http/incoming-handler`
//!   with buffered [`http::Request`]/[`http::Response`] and streaming
//!   [`http::StreamWriter`]/[`http::SseWriter`], plus optional `serde_json`
//!   helpers. Imports **no** Atanor capability interfaces.
//! - **`sql`**: Cell SQL (`atanor:cell/sql@0.2.0`) — [`sql::Cell`],
//!   `query`, `query_strong`, `query_bounded`, `execute`, `batch`, `partition`.
//! - **`feed`**: Change feed polling (`atanor:cell/feed@0.2.0`, implies `sql`).
//! - **`jobs`**: Job enqueue (`atanor:cell/jobs@0.1.0`) and WIT 0.2.0 job
//!   handler (`atanor:worker/job-handler@0.2.0`, implies `sql`).
//! - **`alarms`**: Cell alarms (`atanor:cell/alarms@0.1.0` and
//!   `atanor:worker/alarm-handler@0.1.0`).
//! - **`sockets`**: WebSockets and ephemeral channels (`atanor:cell/sockets@0.1.0`,
//!   `atanor:worker/socket-handler@0.1.0`, optional `atanor:worker/socket-local@0.1.0`).
//! - **`secrets`**: Operator secrets (`atanor:config/secrets@0.1.0`).
//! - **`call`**: Worker-to-worker calls (`atanor:worker/call@0.1.0`).
//! - **`outbound`**: Outbound HTTP fetches (`wasi:http/outgoing-handler`).
//! - **`route-key`**: Pure ingress routing (`atanor:worker/route-key@0.2.0`).
//! - **`tcp`**: Opt-in stateless TCP handler (`atanor:worker/tcp-handler@0.2.0`).
//!
//! Enable only the features matching your worker's `atanor.json` grants so the
//! compiled component never imports an ungranted WIT interface.

extern crate self as atanor_sdk;

pub mod http;

#[cfg(feature = "alarms")]
pub mod alarms;
#[cfg(feature = "call")]
pub mod call;
#[cfg(feature = "feed")]
pub mod feed;
#[cfg(feature = "jobs")]
pub mod jobs;
#[cfg(feature = "outbound")]
pub mod outbound;
#[cfg(feature = "route-key")]
pub mod route_key;
#[cfg(feature = "secrets")]
pub mod secrets;
#[cfg(feature = "sockets")]
pub mod sockets;
#[cfg(feature = "sql")]
pub mod sql;
#[cfg(feature = "tcp")]
pub mod tcp;

pub use http::{
    HttpHandler, HttpStreamHandler, Request, Response, ResponseStream, SseEvent, SseWriter,
    StreamWriter,
};

#[cfg(feature = "alarms")]
pub use alarms::{Alarm, AlarmError, AlarmHandler};
#[cfg(feature = "call")]
pub use call::{CallError, CallRequest, CallResponse};
#[cfg(feature = "feed")]
pub use feed::{Entry, FeedError, Op, Page, Rewind, RewindTarget, RowChange};
#[cfg(feature = "jobs")]
pub use jobs::{Job, JobError, JobHandler, JobsError, NewJob, UniquePeriod};
#[cfg(feature = "outbound")]
pub use outbound::{OutboundError, OutboundRequest, OutboundResponse};
#[cfg(feature = "route-key")]
pub use route_key::{CellRoute, Consistency, RouteKeyHandler, RouteRequest};
#[cfg(feature = "secrets")]
pub use secrets::SecretError;
#[cfg(feature = "sockets")]
pub use sockets::{
    ChannelMembers, ChannelMessage, Frame, Incoming, Reply, SocketError, SocketHandler,
    SocketLocalHandler, SocketRequest, SocketResponse, Upgrade, Verdict,
};
#[cfg(feature = "sql")]
pub use sql::{Address, Cell, Row, Rows, SqlError, Statement, Value};
#[cfg(feature = "tcp")]
pub use tcp::{Action, CloseReason, ConnectInfo, Directive, TcpHandler};

/// Internal re-exports used by `export_*!` macros. Not part of the public API.
#[doc(hidden)]
pub mod __private {
    pub use wasi;
    #[cfg(any(
        feature = "sql",
        feature = "alarms",
        feature = "sockets",
        feature = "secrets",
        feature = "call",
        feature = "route-key",
        feature = "tcp",
    ))]
    pub use wit_bindgen;
}
