//! WebSocket and local-socket call parsing and guest handler dispatch.

use std::time::Instant;

use wasmtime::Store;

use crate::engine::Cpu;
use crate::handlers::local::atanor::worker::socket_handler::Frame as LocalFrame;
use crate::handlers::local::exports::atanor::worker::socket_local as local;
use crate::handlers::socket::exports::atanor::worker::socket_handler as ws;
use crate::host::parse_headers;
use crate::wire::Wire;

use super::limits::{classify, elapsed_ns, error, Timing};
use super::{bin, text, Call, Job, State};

pub struct SocketRequest {
    pub method: String,
    pub path: String,
    pub query: String,
    pub headers: Vec<(String, String)>,
}

pub enum Incoming {
    Text(String),
    Binary(Vec<u8>),
    Cell(Vec<u8>),
}

pub fn parse_ws_open(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    let (socket, method, path, query) = (text(it)?, text(it)?, text(it)?, text(it)?);
    let headers = parse_headers(it.next()?);
    Some(Call::Open {
        socket,
        request: SocketRequest {
            method,
            path,
            query,
            headers,
        },
    })
}

pub fn parse_ws_message(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    let socket = text(it)?;
    let Some(Wire::Atom(what)) = it.next() else {
        return None;
    };
    let data = bin(it)?;
    let message = match what.as_str() {
        "text" => Incoming::Text(String::from_utf8(data).ok()?),
        "binary" => Incoming::Binary(data),
        "cell" => Incoming::Cell(data),
        _ => return None,
    };
    Some(Call::Message { socket, message })
}

pub fn parse_ws_local(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    let socket = text(it)?;
    let Some(Wire::Atom(what)) = it.next() else {
        return None;
    };
    let data = bin(it)?;
    let frame = match what.as_str() {
        "text" => Incoming::Text(String::from_utf8(data).ok()?),
        "binary" => Incoming::Binary(data),
        _ => return None,
    };
    Some(Call::Local { socket, frame })
}

pub fn parse_ws_close(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    Some(Call::Close { socket: text(it)? })
}

pub type HandlerOutcome = Result<(Instant, wasmtime::Result<Result<Wire, String>>), Wire>;

pub async fn run_local(
    job: &Job,
    store: &mut Store<State>,
    socket: &str,
    frame: &Incoming,
    cpu: Cpu,
    timing: &mut Timing,
) -> HandlerOutcome {
    let Some(pre) = &job.pre.local else {
        return Err(error("guest", Wire::text("no local socket handler")));
    };
    let t0 = Instant::now();
    let guest = pre
        .instantiate_async(&mut *store)
        .await
        .map_err(|e| classify(&e, cpu))?;
    timing.instantiate_ns = elapsed_ns(t0);
    let run0 = Instant::now();
    let frame = match frame {
        Incoming::Text(t) => LocalFrame::Text(t.clone()),
        Incoming::Binary(b) => LocalFrame::Binary(b.clone()),
        Incoming::Cell(_) => return Err(error("guest", Wire::text("invalid local socket frame"))),
    };
    let res = guest
        .atanor_worker_socket_local()
        .call_on_frame(store, socket, &frame)
        .await
        .map(|r| {
            r.map(|verdict| match verdict {
                local::Verdict::Pass => Wire::atom("pass"),
                local::Verdict::Drop => Wire::atom("drop"),
            })
        });
    Ok((run0, res))
}

pub async fn run_socket(
    job: &Job,
    store: &mut Store<State>,
    call: &Call,
    cpu: Cpu,
    timing: &mut Timing,
) -> HandlerOutcome {
    let Some(pre) = &job.pre.socket else {
        return Err(error("guest", Wire::text("no socket handler")));
    };
    let t0 = Instant::now();
    let guest = pre
        .instantiate_async(&mut *store)
        .await
        .map_err(|e| classify(&e, cpu))?;
    timing.instantiate_ns = elapsed_ns(t0);
    let run0 = Instant::now();
    let handler = guest.atanor_worker_socket_handler();
    let res = match call {
        Call::Open { socket, request } => on_open(handler, store, socket, request).await,
        Call::Message { socket, message } => on_message(handler, store, socket, message).await,
        Call::Close { socket } => handler
            .call_on_close(store, socket)
            .await
            .map(|()| Ok(Wire::Nil)),
        Call::Http(_)
        | Call::Alarm { .. }
        | Call::Job { .. }
        | Call::Local { .. }
        | Call::RouteKey(_)
        | Call::TcpConnect(_)
        | Call::TcpChunk { .. }
        | Call::TcpClose { .. } => {
            return Err(error("guest", Wire::text("not a socket call")));
        }
    };
    Ok((run0, res))
}

async fn on_open(
    handler: &ws::Guest,
    store: &mut Store<State>,
    socket: &str,
    request: &SocketRequest,
) -> wasmtime::Result<Result<Wire, String>> {
    let request = ws::Request {
        method: request.method.clone(),
        path: request.path.clone(),
        query: request.query.clone(),
        headers: request.headers.clone(),
    };
    Ok(handler
        .call_on_open(store, socket, &request)
        .await?
        .map(|upgrade| match upgrade {
            ws::Upgrade::Accept => Wire::atom("accept"),
            ws::Upgrade::Reject(r) => Wire::Tuple(vec![
                Wire::atom("reject"),
                Wire::Tuple(vec![
                    Wire::Int(i64::from(r.status)),
                    headers_wire(r.headers),
                    Wire::Bin(r.body),
                ]),
            ]),
        }))
}

async fn on_message(
    handler: &ws::Guest,
    store: &mut Store<State>,
    socket: &str,
    message: &Incoming,
) -> wasmtime::Result<Result<Wire, String>> {
    let message = match message {
        Incoming::Text(t) => ws::Incoming::Text(t.clone()),
        Incoming::Binary(b) => ws::Incoming::Binary(b.clone()),
        Incoming::Cell(b) => ws::Incoming::Cell(b.clone()),
    };
    Ok(handler
        .call_on_message(store, socket, &message)
        .await?
        .map(|reply| {
            let frames = reply
                .frames
                .into_iter()
                .map(|f| match f {
                    ws::Frame::Text(t) => Wire::Tuple(vec![Wire::atom("text"), Wire::text(t)]),
                    ws::Frame::Binary(b) => Wire::Tuple(vec![Wire::atom("binary"), Wire::Bin(b)]),
                })
                .collect();
            Wire::Tuple(vec![
                Wire::List(frames),
                Wire::atom(if reply.close { "true" } else { "false" }),
            ])
        }))
}

fn headers_wire(headers: Vec<(String, String)>) -> Wire {
    Wire::List(
        headers
            .into_iter()
            .map(|(n, v)| Wire::Tuple(vec![Wire::text(n), Wire::text(v)]))
            .collect(),
    )
}
