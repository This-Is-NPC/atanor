//! Stateless opt-in TCP (`atanor:worker/tcp-handler@0.2.0`) call parsing and
//! guest handler dispatch. Each event (`on-connect`, `on-chunk`, `on-close`)
//! runs in a fresh Wasmtime instance so idle TCP sockets hold no store slot.

use std::time::Instant;

use wasmtime::Store;

use crate::engine::Cpu;
use crate::handlers::tcp::exports::atanor::worker::tcp_handler as tcp;
use crate::wire::Wire;

use super::limits::{classify, elapsed_ns, error, Timing};
use super::sockets::HandlerOutcome;
use super::{bin, text, Call, Job, State};

pub struct TcpConnectInfo {
    pub connection_id: String,
    pub listener: String,
    pub peer_ip: String,
    pub peer_port: u16,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TcpCloseReason {
    Peer,
    Timeout,
    Shutdown,
    Error,
    Worker,
}

pub fn parse_tcp_connect(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    let connection_id = text(it)?;
    let listener = text(it)?;
    let peer_ip = text(it)?;
    let peer_port = match it.next()? {
        Wire::Int(n) => u16::try_from(n).ok()?,
        _ => return None,
    };
    if it.next().is_some() {
        return None;
    }
    Some(Call::TcpConnect(TcpConnectInfo {
        connection_id,
        listener,
        peer_ip,
        peer_port,
    }))
}

pub fn parse_tcp_chunk(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    let connection_id = text(it)?;
    let data = bin(it)?;
    let state = bin(it)?;
    if it.next().is_some() {
        return None;
    }
    Some(Call::TcpChunk {
        connection_id,
        data,
        state,
    })
}

pub fn parse_tcp_close(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    let connection_id = text(it)?;
    let state = bin(it)?;
    let reason = match it.next()? {
        Wire::Atom(a) => parse_close_reason(&a)?,
        _ => return None,
    };
    if it.next().is_some() {
        return None;
    }
    Some(Call::TcpClose {
        connection_id,
        state,
        reason,
    })
}

fn parse_close_reason(atom: &str) -> Option<TcpCloseReason> {
    match atom {
        "peer" => Some(TcpCloseReason::Peer),
        "timeout" => Some(TcpCloseReason::Timeout),
        "shutdown" => Some(TcpCloseReason::Shutdown),
        "error" => Some(TcpCloseReason::Error),
        "worker" => Some(TcpCloseReason::Worker),
        _ => None,
    }
}

fn to_wit_reason(reason: TcpCloseReason) -> tcp::CloseReason {
    match reason {
        TcpCloseReason::Peer => tcp::CloseReason::Peer,
        TcpCloseReason::Timeout => tcp::CloseReason::Timeout,
        TcpCloseReason::Shutdown => tcp::CloseReason::Shutdown,
        TcpCloseReason::Error => tcp::CloseReason::Error,
        TcpCloseReason::Worker => tcp::CloseReason::Worker,
    }
}

pub async fn run_tcp(
    job: &Job,
    store: &mut Store<State>,
    call: &Call,
    cpu: Cpu,
    timing: &mut Timing,
) -> HandlerOutcome {
    let Some(pre) = &job.pre.tcp else {
        return Err(error("guest", Wire::text("no tcp handler")));
    };
    let t0 = Instant::now();
    let guest = pre
        .instantiate_async(&mut *store)
        .await
        .map_err(|e| classify(&e, cpu))?;
    timing.instantiate_ns = elapsed_ns(t0);
    let run0 = Instant::now();
    let handler = guest.atanor_worker_tcp_handler();
    let res = match call {
        Call::TcpConnect(info) => on_connect(handler, store, info).await,
        Call::TcpChunk {
            connection_id,
            data,
            state,
        } => on_chunk(handler, store, connection_id, data, state).await,
        Call::TcpClose {
            connection_id,
            state,
            reason,
        } => handler
            .call_on_close(store, connection_id, state, to_wit_reason(*reason))
            .await
            .map(|()| Ok(Wire::Nil)),
        _ => return Err(error("guest", Wire::text("not a tcp call"))),
    };
    Ok((run0, res))
}

async fn on_connect(
    handler: &tcp::Guest,
    store: &mut Store<State>,
    info: &TcpConnectInfo,
) -> wasmtime::Result<Result<Wire, String>> {
    let connect_info = tcp::ConnectInfo {
        connection_id: info.connection_id.clone(),
        listener: info.listener.clone(),
        peer_ip: info.peer_ip.clone(),
        peer_port: info.peer_port,
    };
    Ok(handler
        .call_on_connect(store, &connect_info)
        .await?
        .map(encode_action))
}

async fn on_chunk(
    handler: &tcp::Guest,
    store: &mut Store<State>,
    connection_id: &str,
    data: &[u8],
    state: &[u8],
) -> wasmtime::Result<Result<Wire, String>> {
    Ok(handler
        .call_on_chunk(store, connection_id, data, state)
        .await?
        .map(encode_action))
}

fn encode_action(action: tcp::Action) -> Wire {
    match action.directive {
        tcp::Directive::KeepOpen(state) => Wire::Tuple(vec![
            Wire::atom("keep_open"),
            Wire::Bin(action.send),
            Wire::Bin(state),
        ]),
        tcp::Directive::Starttls(state) => Wire::Tuple(vec![
            Wire::atom("starttls"),
            Wire::Bin(action.send),
            Wire::Bin(state),
        ]),
        tcp::Directive::Close => Wire::Tuple(vec![Wire::atom("close"), Wire::Bin(action.send)]),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_tcp_calls_and_rejects_malformed_inputs() {
        let connect = |port: i64| {
            Wire::Tuple(vec![
                Wire::atom("tcp_connect"),
                Wire::text("conn-1"),
                Wire::text("echo"),
                Wire::text("127.0.0.1"),
                Wire::Int(port),
            ])
        };
        assert!(Call::parse(connect(12345)).is_some());
        assert!(Call::parse(connect(-1)).is_none());
        assert!(Call::parse(connect(70_000)).is_none());

        let chunk = Wire::Tuple(vec![
            Wire::atom("tcp_chunk"),
            Wire::text("conn-1"),
            Wire::Bin(b"hi\r\n".to_vec()),
            Wire::Bin(b"state".to_vec()),
        ]);
        assert!(Call::parse(chunk).is_some());

        let close = |reason: &str| {
            Wire::Tuple(vec![
                Wire::atom("tcp_close"),
                Wire::text("conn-1"),
                Wire::Bin(b"state".to_vec()),
                Wire::atom(reason),
            ])
        };
        for r in ["peer", "timeout", "shutdown", "error", "worker"] {
            assert!(Call::parse(close(r)).is_some());
        }
        assert!(Call::parse(close("bogus")).is_none());
    }

    #[test]
    fn encodes_tcp_actions_and_close_reasons() {
        assert_eq!(
            encode_action(tcp::Action {
                send: b"220\r\n".to_vec(),
                directive: tcp::Directive::KeepOpen(b"s1".to_vec()),
            }),
            Wire::Tuple(vec![
                Wire::atom("keep_open"),
                Wire::Bin(b"220\r\n".to_vec()),
                Wire::Bin(b"s1".to_vec()),
            ])
        );
        assert_eq!(
            encode_action(tcp::Action {
                send: b"220 TLS\r\n".to_vec(),
                directive: tcp::Directive::Starttls(b"s2".to_vec()),
            }),
            Wire::Tuple(vec![
                Wire::atom("starttls"),
                Wire::Bin(b"220 TLS\r\n".to_vec()),
                Wire::Bin(b"s2".to_vec()),
            ])
        );
        assert_eq!(
            encode_action(tcp::Action {
                send: b"221 bye\r\n".to_vec(),
                directive: tcp::Directive::Close,
            }),
            Wire::Tuple(vec![
                Wire::atom("close"),
                Wire::Bin(b"221 bye\r\n".to_vec())
            ])
        );
        assert_eq!(to_wit_reason(TcpCloseReason::Peer), tcp::CloseReason::Peer);
        assert_eq!(
            to_wit_reason(TcpCloseReason::Timeout),
            tcp::CloseReason::Timeout
        );
        assert_eq!(
            to_wit_reason(TcpCloseReason::Shutdown),
            tcp::CloseReason::Shutdown
        );
        assert_eq!(
            to_wit_reason(TcpCloseReason::Error),
            tcp::CloseReason::Error
        );
        assert_eq!(
            to_wit_reason(TcpCloseReason::Worker),
            tcp::CloseReason::Worker
        );
    }
}
