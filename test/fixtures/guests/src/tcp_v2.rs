//! Stateless opt-in TCP guest (`atanor:worker/tcp-handler@0.2.0`) with
//! line buffering in opaque `state` bytes, cell-backed KV commands, STARTTLS,
//! and `on-close` recording.

use crate::bindings::atanor::cell0_2_0::sql::{self, Address, Value};
use crate::bindings::exports::atanor::worker0_2_0::tcp_handler::{
    Action, CloseReason, ConnectInfo, Directive, Guest as TcpGuest,
};
use crate::{Handler, Request, Response};

pub fn handle(_request: Request) -> Response {
    Response::text(200, "tcp_v2 http ok")
}

impl TcpGuest for Handler {
    fn on_connect(info: ConnectInfo) -> Result<Action, String> {
        if info.listener == "reject" {
            return Ok(Action {
                send: b"554 rejected\r\n".to_vec(),
                directive: Directive::Close,
            });
        }
        let banner = format!(
            "READY {} {}:{}\r\n",
            info.listener, info.peer_ip, info.peer_port
        );
        Ok(Action {
            send: banner.into_bytes(),
            directive: Directive::KeepOpen(Vec::new()),
        })
    }

    fn on_chunk(
        connection_id: String,
        data: Vec<u8>,
        mut state: Vec<u8>,
    ) -> Result<Action, String> {
        state.extend_from_slice(&data);
        let mut out = Vec::new();
        while let Some(pos) = state.iter().position(|&b| b == b'\n') {
            let mut line: Vec<u8> = state.drain(..=pos).collect();
            if line.ends_with(b"\n") {
                line.pop();
            }
            if line.ends_with(b"\r") {
                line.pop();
            }
            let text = String::from_utf8_lossy(&line);
            match handle_line(&connection_id, &text, &mut out)? {
                Step::Continue => {}
                Step::Starttls => {
                    return Ok(Action {
                        send: out,
                        directive: Directive::Starttls(state),
                    });
                }
                Step::BigState => {
                    return Ok(Action {
                        send: out,
                        directive: Directive::KeepOpen(vec![b'x'; 100_000]),
                    });
                }
                Step::Close => {
                    return Ok(Action {
                        send: out,
                        directive: Directive::Close,
                    });
                }
            }
        }
        Ok(Action {
            send: out,
            directive: Directive::KeepOpen(state),
        })
    }

    fn on_close(connection_id: String, state: Vec<u8>, reason: CloseReason) {
        let cell = Address {
            namespace: "kv".to_string(),
            key: "closes".to_string(),
        };
        let reason_str = match reason {
            CloseReason::Peer => "peer",
            CloseReason::Timeout => "timeout",
            CloseReason::Shutdown => "shutdown",
            CloseReason::Error => "error",
            CloseReason::Worker => "worker",
        };
        let _ = sql::execute(
            &cell,
            "INSERT INTO kv (k, v) VALUES (?, ?)",
            &[
                Value::Text(connection_id),
                Value::Text(format!("{reason_str}:{}", state.len())),
            ],
        );
    }
}

enum Step {
    Continue,
    Starttls,
    BigState,
    Close,
}

fn handle_line(connection_id: &str, line: &str, out: &mut Vec<u8>) -> Result<Step, String> {
    if let Some(msg) = line.strip_prefix("ECHO ") {
        out.extend_from_slice(format!("ECHO {msg}\r\n").as_bytes());
        return Ok(Step::Continue);
    }
    if let Some(rest) = line.strip_prefix("PUT ") {
        if let Some((k, v)) = rest.split_once(' ') {
            let cell = Address {
                namespace: "kv".to_string(),
                key: k.to_string(),
            };
            sql::execute(
                &cell,
                "INSERT INTO kv (k, v) VALUES (?, ?)",
                &[Value::Text(k.to_string()), Value::Text(v.to_string())],
            )
            .map_err(|e| format!("{e:?}"))?;
            out.extend_from_slice(b"OK\r\n");
            return Ok(Step::Continue);
        }
    }
    if let Some(k) = line.strip_prefix("GET ") {
        let cell = Address {
            namespace: "kv".to_string(),
            key: k.to_string(),
        };
        let rows = sql::query_strong(
            &cell,
            "SELECT v FROM kv WHERE k = ? ORDER BY id DESC LIMIT 1",
            &[Value::Text(k.to_string())],
        )
        .map_err(|e| format!("{e:?}"))?;
        match rows.rows.first().and_then(|r| r.first()) {
            Some(Value::Text(v)) => out.extend_from_slice(format!("VAL {v}\r\n").as_bytes()),
            _ => out.extend_from_slice(b"MISS\r\n"),
        }
        return Ok(Step::Continue);
    }
    match line {
        "CONN" => {
            out.extend_from_slice(format!("CONN {connection_id}\r\n").as_bytes());
            Ok(Step::Continue)
        }
        "STARTTLS" => {
            out.extend_from_slice(b"220 TLS\r\n");
            Ok(Step::Starttls)
        }
        "BIGSTATE" => {
            out.extend_from_slice(b"OK\r\n");
            Ok(Step::BigState)
        }
        "ERR" => Err("guest error".to_string()),
        "QUIT" => {
            out.extend_from_slice(b"BYE\r\n");
            Ok(Step::Close)
        }
        _ => {
            out.extend_from_slice(b"ERR unknown\r\n");
            Ok(Step::Continue)
        }
    }
}
