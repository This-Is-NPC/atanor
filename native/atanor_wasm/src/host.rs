//! Calls from a guest into Elixir. The guest's thread sends a message to the
//! process that invoked it and waits for the reply, bounded by the request's
//! deadline. Elixir answers with `host_reply/2`.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};

use rustler::{Atom, Encoder, LocalPid, OwnedEnv};
use tokio::sync::oneshot;
use tokio::time::Instant;
use wasmtime::component::HasSelf;

use crate::guest::{LimitHit, State};
use crate::stats;
use crate::wire::Wire;

mod atoms {
    rustler::atoms! {
        atanor_wasm,
        host,
        partition,
        query,
        query_strong,
        query_bounded,
        execute,
        batch,
        feed_changes,
        feed_position,
        secret,
        call,
        http,
        set_alarm,
        cancel_alarm,
        enqueue,
        enqueue_batch,
        attach,
        send_to_cell,
        join_channel,
        leave_channel,
        publish,
        channel_members,
    }
}

#[derive(Clone, Copy)]
pub enum HostOp {
    Partition,
    Query,
    QueryStrong,
    QueryBounded,
    Execute,
    Batch,
    FeedChanges,
    FeedPosition,
    Secret,
    Call,
    Http,
    SetAlarm,
    CancelAlarm,
    Enqueue,
    EnqueueBatch,
    Attach,
    SendToCell,
    JoinChannel,
    LeaveChannel,
    Publish,
    ChannelMembers,
}

impl HostOp {
    fn atom(self) -> Atom {
        match self {
            Self::Partition => atoms::partition(),
            Self::Query => atoms::query(),
            Self::QueryStrong => atoms::query_strong(),
            Self::QueryBounded => atoms::query_bounded(),
            Self::Execute => atoms::execute(),
            Self::Batch => atoms::batch(),
            Self::FeedChanges => atoms::feed_changes(),
            Self::FeedPosition => atoms::feed_position(),
            Self::Secret => atoms::secret(),
            Self::Call => atoms::call(),
            Self::Http => atoms::http(),
            Self::SetAlarm => atoms::set_alarm(),
            Self::CancelAlarm => atoms::cancel_alarm(),
            Self::Enqueue => atoms::enqueue(),
            Self::EnqueueBatch => atoms::enqueue_batch(),
            Self::Attach => atoms::attach(),
            Self::SendToCell => atoms::send_to_cell(),
            Self::JoinChannel => atoms::join_channel(),
            Self::LeaveChannel => atoms::leave_channel(),
            Self::Publish => atoms::publish(),
            Self::ChannelMembers => atoms::channel_members(),
        }
    }
}

wasmtime::component::bindgen!({
    path: [
        "../../wit/cell",
        "../../wit/config",
        "../../wit/worker",
        "wit",
    ],
    world: "atanor:host/host",
    imports: { default: async | trappable },
});

type Pending = Mutex<HashMap<u64, oneshot::Sender<Wire>>>;

fn pending() -> &'static Pending {
    static PENDING: OnceLock<Pending> = OnceLock::new();
    PENDING.get_or_init(Default::default)
}

fn lock_pending() -> MutexGuard<'static, HashMap<u64, oneshot::Sender<Wire>>> {
    pending().lock().unwrap_or_else(|e| e.into_inner())
}

/// How a host call ended.
#[derive(Debug, PartialEq)]
pub enum Reply {
    Ok(Wire),
    Err { kind: String, message: String },
}

/// Swappable recipient pid for a guest call. Starts as the caller pid and
/// switches atomically to the `Atanor.Wasm.Stream` producer pid if an HTTP
/// response promotes to streaming.
#[derive(Clone)]
pub struct TargetPid(Arc<Mutex<LocalPid>>);

impl TargetPid {
    pub fn new(pid: LocalPid) -> Self {
        Self(Arc::new(Mutex::new(pid)))
    }

    pub fn get(&self) -> LocalPid {
        *self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn set(&self, pid: LocalPid) {
        *self.0.lock().unwrap_or_else(|e| e.into_inner()) = pid;
    }
}

/// Where a guest's host calls go.
#[derive(Clone)]
pub struct Link {
    pub pid: TargetPid,
    pub tag: u64,
    pub deadline: Instant,
    /// When true (pure `route-key` execution), every host call is immediately
    /// denied with `not_granted` without messaging Elixir.
    pub empty_grants: bool,
}

impl Link {
    /// Asks Elixir to run `op`. Traps with the timeout limit when the
    /// deadline passes before the reply.
    pub async fn call(&self, op: HostOp, args: Vec<Wire>) -> wasmtime::Result<Reply> {
        if self.empty_grants {
            return Ok(Reply::Err {
                kind: "not_granted".into(),
                message: "route-key".into(),
            });
        }
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let id = NEXT.fetch_add(1, Relaxed);
        let (tx, rx) = oneshot::channel();
        lock_pending().insert(id, tx);
        stats::bump(&stats::HOST_CALLS);

        let target = self.pid.get();
        let sent = OwnedEnv::new().send_and_clear(&target, |env| {
            (
                atoms::atanor_wasm(),
                self.tag,
                atoms::host(),
                id,
                op.atom(),
                Wire::List(args),
            )
                .encode(env)
        });
        if sent.is_err() {
            lock_pending().remove(&id);
            return Err(wasmtime::Error::msg("the calling process is gone"));
        }

        match tokio::time::timeout_at(self.deadline, rx).await {
            Ok(Ok(wire)) => Ok(parse_reply(wire)),
            Ok(Err(_)) => Err(wasmtime::Error::msg("host reply dropped")),
            Err(_) => {
                lock_pending().remove(&id);
                Err(wasmtime::Error::new(LimitHit::Timeout))
            }
        }
    }
}

fn malformed_reply() -> Reply {
    Reply::Err {
        kind: "failed".into(),
        message: "malformed host reply".into(),
    }
}

fn parse_reply(wire: Wire) -> Reply {
    let Wire::Tuple(items) = wire else {
        return malformed_reply();
    };
    let mut it = items.into_iter();
    match (it.next(), it.next(), it.next(), it.next()) {
        (Some(Wire::Atom(tag)), Some(val), None, None) if tag == "ok" => Reply::Ok(val),
        (Some(Wire::Atom(tag)), Some(Wire::Atom(kind)), Some(Wire::Bin(m)), None)
            if tag == "error" =>
        {
            Reply::Err {
                kind,
                message: String::from_utf8_lossy(&m).into_owned(),
            }
        }
        _ => malformed_reply(),
    }
}

/// Delivers Elixir's answer to the guest waiting for call `id`. A late
/// reply (the guest timed out) is dropped.
pub fn reply(id: u64, wire: Wire) {
    if let Some(tx) = lock_pending().remove(&id) {
        let _ = tx.send(wire);
    }
}

// Conversions between WIT values and wire terms.

use atanor::cell::alarms;
use atanor::cell::jobs;
use atanor::cell::sockets;
use atanor::cell::sql as cell;
use atanor::config::secrets;
use atanor::worker::call;

fn param(v: &cell::Value) -> Wire {
    match v {
        cell::Value::Null => Wire::Nil,
        cell::Value::Integer(i) => Wire::Int(*i),
        cell::Value::Real(f) => Wire::Float(*f),
        cell::Value::Text(s) => Wire::text(s),
        cell::Value::Blob(b) => Wire::Tuple(vec![Wire::atom("blob"), Wire::Bin(b.clone())]),
    }
}

fn value(w: Wire) -> cell::Value {
    match w {
        Wire::Int(i) => cell::Value::Integer(i),
        Wire::Float(f) => cell::Value::Real(f),
        Wire::Bin(b) => match String::from_utf8(b) {
            Ok(s) => cell::Value::Text(s),
            Err(e) => cell::Value::Blob(e.into_bytes()),
        },
        Wire::Tuple(items) => match items.as_slice() {
            [Wire::Atom(tag), Wire::Bin(b)] if tag == "blob" => cell::Value::Blob(b.clone()),
            _ => cell::Value::Null,
        },
        _ => cell::Value::Null,
    }
}

fn rows(w: Wire) -> cell::Rows {
    let Wire::Tuple(mut t) = w else {
        return cell::Rows {
            columns: vec![],
            rows: vec![],
        };
    };
    let (Some(Wire::List(rows)), Some(Wire::List(columns))) = (t.pop(), t.pop()) else {
        return cell::Rows {
            columns: vec![],
            rows: vec![],
        };
    };
    cell::Rows {
        columns: columns.into_iter().map(string).collect(),
        rows: rows
            .into_iter()
            .map(|r| match r {
                Wire::List(cells) => cells.into_iter().map(value).collect(),
                _ => vec![],
            })
            .collect(),
    }
}

pub fn string(w: Wire) -> String {
    match w {
        Wire::Bin(b) => String::from_utf8_lossy(&b).into_owned(),
        _ => String::new(),
    }
}

fn address(a: &cell::Address) -> [Wire; 2] {
    [Wire::text(&a.namespace), Wire::text(&a.key)]
}

fn cell_error(kind: String, message: String) -> cell::Error {
    if kind == "not_granted" {
        cell::Error::NotGranted(message)
    } else {
        cell::Error::Failed(message)
    }
}

fn headers(h: &[(String, String)]) -> Wire {
    Wire::List(
        h.iter()
            .map(|(n, v)| Wire::Tuple(vec![Wire::text(n), Wire::text(v)]))
            .collect(),
    )
}

pub fn parse_headers(w: Wire) -> Vec<(String, String)> {
    let Wire::List(items) = w else { return vec![] };
    items
        .into_iter()
        .filter_map(|h| match h {
            Wire::Tuple(mut t) if t.len() == 2 => {
                let v = t.pop()?;
                let n = t.pop()?;
                Some((string(n), string(v)))
            }
            _ => None,
        })
        .collect()
}

/// A decoded HTTP response `{status, headers, body}` from Elixir.
#[derive(Debug, PartialEq)]
pub struct ParsedResponse {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

/// A response as Elixir returns it: `{status, headers, body}`.
pub fn parse_response(w: Wire) -> Option<ParsedResponse> {
    let Wire::Tuple(items) = w else { return None };
    let mut it = items.into_iter();
    let (Some(Wire::Int(status)), Some(headers), Some(Wire::Bin(body)), None) =
        (it.next(), it.next(), it.next(), it.next())
    else {
        return None;
    };
    let status = u16::try_from(status).ok()?;
    Some(ParsedResponse {
        status,
        headers: parse_headers(headers),
        body,
    })
}

impl cell::Host for State {
    async fn partition(
        &mut self,
        c: cell::Address,
        partition_key: String,
    ) -> wasmtime::Result<Result<cell::Address, cell::Error>> {
        let [ns, key] = address(&c);
        Ok(
            match self
                .link
                .call(HostOp::Partition, vec![ns, key, Wire::text(partition_key)])
                .await?
            {
                Reply::Ok(Wire::Tuple(items)) => {
                    let mut it = items.into_iter();
                    match (it.next(), it.next(), it.next()) {
                        (Some(ns), Some(key), None) => Ok(cell::Address {
                            namespace: string(ns),
                            key: string(key),
                        }),
                        _ => Err(cell::Error::Failed("malformed host reply".into())),
                    }
                }
                Reply::Ok(_) => Err(cell::Error::Failed("malformed host reply".into())),
                Reply::Err { kind, message } => Err(cell_error(kind, message)),
            },
        )
    }

    async fn query(
        &mut self,
        c: cell::Address,
        sql: String,
        params: Vec<cell::Value>,
    ) -> wasmtime::Result<Result<cell::Rows, cell::Error>> {
        self.sql(HostOp::Query, &c, sql, params, None).await
    }

    async fn query_bounded(
        &mut self,
        c: cell::Address,
        sql: String,
        params: Vec<cell::Value>,
        max_lag_ms: u32,
    ) -> wasmtime::Result<Result<cell::Rows, cell::Error>> {
        self.sql(HostOp::QueryBounded, &c, sql, params, Some(max_lag_ms))
            .await
    }

    async fn execute(
        &mut self,
        c: cell::Address,
        sql: String,
        params: Vec<cell::Value>,
    ) -> wasmtime::Result<Result<cell::Rows, cell::Error>> {
        self.sql(HostOp::Execute, &c, sql, params, None).await
    }

    async fn batch(
        &mut self,
        c: cell::Address,
        statements: Vec<cell::Statement>,
    ) -> wasmtime::Result<Result<Vec<cell::Rows>, cell::Error>> {
        let [ns, key] = address(&c);
        let statements = Wire::List(
            statements
                .iter()
                .map(|s| {
                    Wire::Tuple(vec![
                        Wire::text(&s.sql),
                        Wire::List(s.params.iter().map(param).collect()),
                    ])
                })
                .collect(),
        );
        Ok(
            match self
                .link
                .call(HostOp::Batch, vec![ns, key, statements])
                .await?
            {
                Reply::Ok(Wire::List(results)) => Ok(results.into_iter().map(rows).collect()),
                Reply::Ok(_) => Err(cell::Error::Failed("malformed host reply".into())),
                Reply::Err { kind, message } => Err(cell_error(kind, message)),
            },
        )
    }
}

impl State {
    async fn sql(
        &mut self,
        op: HostOp,
        c: &cell::Address,
        sql: String,
        params: Vec<cell::Value>,
        max_lag_ms: Option<u32>,
    ) -> wasmtime::Result<Result<cell::Rows, cell::Error>> {
        let [ns, key] = address(c);
        let mut args = vec![
            ns,
            key,
            Wire::text(sql),
            Wire::List(params.iter().map(param).collect()),
        ];
        args.extend(max_lag_ms.map(|ms| Wire::Int(ms.into())));
        Ok(match self.link.call(op, args).await? {
            Reply::Ok(wire) => Ok(rows(wire)),
            Reply::Err { kind, message } => Err(cell_error(kind, message)),
        })
    }
}

impl secrets::Host for State {
    async fn get(&mut self, name: String) -> wasmtime::Result<Result<String, secrets::Error>> {
        Ok(
            match self
                .link
                .call(HostOp::Secret, vec![Wire::text(name)])
                .await?
            {
                Reply::Ok(wire) => Ok(string(wire)),
                Reply::Err { kind, message } => Err(if kind == "not_granted" {
                    secrets::Error::NotGranted(message)
                } else {
                    secrets::Error::Missing(message)
                }),
            },
        )
    }
}

impl call::Host for State {
    async fn call(
        &mut self,
        worker: String,
        request: call::Request,
    ) -> wasmtime::Result<Result<call::Response, call::Error>> {
        let args = vec![
            Wire::text(worker),
            Wire::text(request.method),
            Wire::text(request.path),
            Wire::text(request.query),
            headers(&request.headers),
            Wire::Bin(request.body),
        ];
        Ok(match self.link.call(HostOp::Call, args).await? {
            Reply::Ok(wire) => match parse_response(wire) {
                Some(ParsedResponse {
                    status,
                    headers,
                    body,
                }) => Ok(call::Response {
                    status,
                    headers,
                    body,
                }),
                None => Err(call::Error::Failed("malformed host reply".into())),
            },
            Reply::Err { kind, message } => Err(if kind == "not_granted" {
                call::Error::NotGranted(message)
            } else {
                call::Error::Failed(message)
            }),
        })
    }
}

/// A reply that carries no value: `Err((not_granted, message))` otherwise.
fn unit(reply: Reply) -> Result<(), (bool, String)> {
    match reply {
        Reply::Ok(_) => Ok(()),
        Reply::Err { kind, message } => Err((kind == "not_granted", message)),
    }
}

impl alarms::Host for State {
    async fn set_alarm(
        &mut self,
        namespace: String,
        key: String,
        at_ms: i64,
        payload: Vec<u8>,
    ) -> wasmtime::Result<Result<(), alarms::Error>> {
        let args = vec![
            Wire::text(namespace),
            Wire::text(key),
            Wire::Int(at_ms),
            Wire::Bin(payload),
        ];
        let reply = self.link.call(HostOp::SetAlarm, args).await?;
        Ok(unit(reply).map_err(|(denied, m)| {
            if denied {
                alarms::Error::NotGranted(m)
            } else {
                alarms::Error::Failed(m)
            }
        }))
    }

    async fn cancel_alarm(
        &mut self,
        namespace: String,
        key: String,
    ) -> wasmtime::Result<Result<(), alarms::Error>> {
        let reply = self
            .link
            .call(
                HostOp::CancelAlarm,
                vec![Wire::text(namespace), Wire::text(key)],
            )
            .await?;
        Ok(unit(reply).map_err(|(denied, m)| {
            if denied {
                alarms::Error::NotGranted(m)
            } else {
                alarms::Error::Failed(m)
            }
        }))
    }
}

impl jobs::Host for State {
    async fn enqueue(
        &mut self,
        c: jobs::Address,
        job: jobs::NewJob,
    ) -> wasmtime::Result<Result<String, jobs::Error>> {
        let mut args = vec![Wire::text(&c.namespace), Wire::text(&c.key)];
        args.extend(job_args(&job));
        self.job_call(HostOp::Enqueue, args).await
    }

    async fn enqueue_batch(
        &mut self,
        c: jobs::Address,
        statements: Vec<jobs::Statement>,
        job: jobs::NewJob,
    ) -> wasmtime::Result<Result<String, jobs::Error>> {
        let statements = Wire::List(
            statements
                .iter()
                .map(|s| {
                    Wire::Tuple(vec![
                        Wire::text(&s.sql),
                        Wire::List(s.params.iter().map(param).collect()),
                    ])
                })
                .collect(),
        );
        let mut args = vec![Wire::text(&c.namespace), Wire::text(&c.key), statements];
        args.extend(job_args(&job));
        self.job_call(HostOp::EnqueueBatch, args).await
    }
}

fn job_args(job: &jobs::NewJob) -> Vec<Wire> {
    vec![
        Wire::text(&job.kind),
        Wire::Bin(job.payload.clone()),
        option_int(job.scheduled_at_ms),
        option_int(job.max_attempts.map(i64::from)),
        option_text(job.unique_key.clone()),
        option_period(job.unique_period),
        option_text(job.idempotency_key.clone()),
    ]
}

fn option_int(value: Option<i64>) -> Wire {
    match value {
        Some(n) => Wire::Int(n),
        None => Wire::Nil,
    }
}

fn option_text(value: Option<String>) -> Wire {
    match value {
        Some(text) => Wire::text(&text),
        None => Wire::Nil,
    }
}

fn option_period(value: Option<jobs::UniquePeriod>) -> Wire {
    match value {
        None => Wire::Nil,
        Some(jobs::UniquePeriod::UntilDone) => Wire::atom("until_done"),
        Some(jobs::UniquePeriod::Forever) => Wire::atom("forever"),
        Some(jobs::UniquePeriod::Seconds(n)) => {
            Wire::Tuple(vec![Wire::atom("seconds"), Wire::Int(n)])
        }
    }
}

impl State {
    async fn job_call(
        &mut self,
        op: HostOp,
        args: Vec<Wire>,
    ) -> wasmtime::Result<Result<String, jobs::Error>> {
        Ok(match self.link.call(op, args).await? {
            Reply::Ok(wire) => Ok(string(wire)),
            Reply::Err { kind, message } => Err(if kind == "not_granted" {
                jobs::Error::NotGranted(message)
            } else {
                jobs::Error::Failed(message)
            }),
        })
    }
}

impl sockets::Host for State {
    async fn attach(
        &mut self,
        namespace: String,
        key: String,
    ) -> wasmtime::Result<Result<(), sockets::Error>> {
        let reply = self
            .link
            .call(HostOp::Attach, vec![Wire::text(namespace), Wire::text(key)])
            .await?;
        Ok(unit(reply).map_err(socket_error))
    }

    async fn send_to_cell(
        &mut self,
        namespace: String,
        key: String,
        message: Vec<u8>,
    ) -> wasmtime::Result<Result<(), sockets::Error>> {
        let args = vec![Wire::text(namespace), Wire::text(key), Wire::Bin(message)];
        let reply = self.link.call(HostOp::SendToCell, args).await?;
        Ok(unit(reply).map_err(socket_error))
    }

    async fn join_channel(
        &mut self,
        namespace: String,
        key: String,
        id: Option<String>,
    ) -> wasmtime::Result<Result<(), sockets::Error>> {
        let id = id.map_or(Wire::Nil, Wire::text);
        let reply = self
            .link
            .call(
                HostOp::JoinChannel,
                vec![Wire::text(namespace), Wire::text(key), id],
            )
            .await?;
        Ok(unit(reply).map_err(socket_error))
    }

    async fn leave_channel(
        &mut self,
        namespace: String,
        key: String,
    ) -> wasmtime::Result<Result<(), sockets::Error>> {
        let reply = self
            .link
            .call(
                HostOp::LeaveChannel,
                vec![Wire::text(namespace), Wire::text(key)],
            )
            .await?;
        Ok(unit(reply).map_err(socket_error))
    }

    async fn publish(
        &mut self,
        namespace: String,
        key: String,
        message: sockets::Message,
    ) -> wasmtime::Result<Result<(), sockets::Error>> {
        let frame = match message {
            sockets::Message::Text(t) => Wire::Tuple(vec![Wire::atom("text"), Wire::text(t)]),
            sockets::Message::Binary(b) => Wire::Tuple(vec![Wire::atom("binary"), Wire::Bin(b)]),
        };
        let reply = self
            .link
            .call(
                HostOp::Publish,
                vec![Wire::text(namespace), Wire::text(key), frame],
            )
            .await?;
        Ok(unit(reply).map_err(socket_error))
    }

    async fn channel_members(
        &mut self,
        namespace: String,
        key: String,
    ) -> wasmtime::Result<Result<sockets::Members, sockets::Error>> {
        let reply = self
            .link
            .call(
                HostOp::ChannelMembers,
                vec![Wire::text(namespace), Wire::text(key)],
            )
            .await?;
        Ok(match reply {
            Reply::Ok(Wire::Tuple(items)) => {
                let mut it = items.into_iter();
                match (it.next(), it.next(), it.next()) {
                    (Some(count_wire), Some(ids_wire), None) => {
                        let count = match count_wire {
                            Wire::Int(n) => u32::try_from(n).unwrap_or(0),
                            _ => 0,
                        };
                        let ids = match ids_wire {
                            Wire::List(ids) => ids.into_iter().map(string).collect(),
                            _ => vec![],
                        };
                        Ok(sockets::Members { count, ids })
                    }
                    _ => Err(sockets::Error::Failed("bad reply".into())),
                }
            }
            Reply::Ok(_) => Err(sockets::Error::Failed("bad reply".into())),
            Reply::Err { kind, message } => Err(socket_error((kind == "not_granted", message))),
        })
    }
}

fn socket_error((denied, message): (bool, String)) -> sockets::Error {
    if denied {
        sockets::Error::NotGranted(message)
    } else {
        sockets::Error::Failed(message)
    }
}

/// Links the atanor interface the guest's grants allow.
pub fn link_cell(l: &mut wasmtime::component::Linker<State>) -> wasmtime::Result<()> {
    cell::add_to_linker::<State, HasSelf<State>>(l, |s| s)
}

pub fn link_secrets(l: &mut wasmtime::component::Linker<State>) -> wasmtime::Result<()> {
    secrets::add_to_linker::<State, HasSelf<State>>(l, |s| s)
}

pub fn link_call(l: &mut wasmtime::component::Linker<State>) -> wasmtime::Result<()> {
    call::add_to_linker::<State, HasSelf<State>>(l, |s| s)
}

pub fn link_alarms(l: &mut wasmtime::component::Linker<State>) -> wasmtime::Result<()> {
    alarms::add_to_linker::<State, HasSelf<State>>(l, |s| s)
}

pub fn link_jobs(l: &mut wasmtime::component::Linker<State>) -> wasmtime::Result<()> {
    jobs::add_to_linker::<State, HasSelf<State>>(l, |s| s)
}

pub fn link_sockets(l: &mut wasmtime::component::Linker<State>) -> wasmtime::Result<()> {
    sockets::add_to_linker::<State, HasSelf<State>>(l, |s| s)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_reply_handles_valid_and_malformed_wires() {
        assert_eq!(
            parse_reply(Wire::Tuple(vec![Wire::atom("ok"), Wire::Int(7)])),
            Reply::Ok(Wire::Int(7))
        );
        assert_eq!(
            parse_reply(Wire::Tuple(vec![
                Wire::atom("error"),
                Wire::atom("not_granted"),
                Wire::text("denied"),
            ])),
            Reply::Err {
                kind: "not_granted".into(),
                message: "denied".into(),
            }
        );
        assert_eq!(parse_reply(Wire::Nil), malformed_reply());
        assert_eq!(
            parse_reply(Wire::Tuple(vec![Wire::atom("ok")])),
            malformed_reply()
        );
        assert_eq!(
            parse_reply(Wire::Tuple(vec![
                Wire::atom("error"),
                Wire::atom("failed"),
                Wire::text("extra"),
                Wire::Nil,
            ])),
            malformed_reply()
        );
    }

    #[test]
    fn parse_response_rejects_out_of_range_status_and_bad_shapes() {
        let valid = Wire::Tuple(vec![
            Wire::Int(200),
            Wire::List(vec![Wire::Tuple(vec![
                Wire::text("content-type"),
                Wire::text("text/plain"),
            ])]),
            Wire::Bin(b"ok".to_vec()),
        ]);
        assert_eq!(
            parse_response(valid),
            Some(ParsedResponse {
                status: 200,
                headers: vec![("content-type".into(), "text/plain".into())],
                body: b"ok".to_vec(),
            })
        );
        for bad_status in [-1, i64::from(u16::MAX) + 1] {
            let bad = Wire::Tuple(vec![
                Wire::Int(bad_status),
                Wire::List(vec![]),
                Wire::Bin(vec![]),
            ]);
            assert_eq!(parse_response(bad), None);
        }
        assert_eq!(parse_response(Wire::Nil), None);
    }
}
