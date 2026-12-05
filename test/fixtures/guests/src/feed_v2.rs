//! WIT 0.2.0 change feed polling (`atanor:cell/feed@0.2.0`).

use crate::bindings::atanor::cell0_2_0::feed::{self, Entry, Error as FeedError, Op, RewindTarget};
use crate::bindings::atanor::cell0_2_0::sql::{self, Address, Error as SqlError, Value};
use crate::{Request, Response};

pub fn handle(request: Request) -> Response {
    match request.header("x-op") {
        "execute" => {
            let cell = Address {
                namespace: request.header("x-ns").to_string(),
                key: request.header("x-key").to_string(),
            };
            let body = String::from_utf8_lossy(&request.body).into_owned();
            match sql::execute(&cell, &body, &[]) {
                Ok(_) => Response::text(200, "ok"),
                Err(SqlError::NotGranted(ns)) => Response::text(403, format!("not granted: {ns}")),
                Err(SqlError::Failed(m)) => Response::text(500, format!("failed: {m}")),
            }
        }
        "feed-position" => match feed::feed_position() {
            Ok(pos) => Response::text(200, pos),
            Err(FeedError::NotGranted(what)) => {
                Response::text(403, format!("not granted: {what}"))
            }
            Err(FeedError::Failed(m)) => Response::text(500, format!("failed: {m}")),
        },
        "changes" => {
            let ns = request.header("x-ns");
            let pos = match request.header("x-pos") {
                "" => None,
                p => Some(p),
            };
            let limit = request.header("x-limit").parse().unwrap_or(100);
            match feed::changes(ns, pos, limit) {
                Ok(page) => {
                    let mut lines = vec![format!(
                        "next={}",
                        page.next_position.as_deref().unwrap_or("")
                    )];
                    for entry in page.entries {
                        lines.push(format_entry(&entry));
                    }
                    Response::text(200, lines.join("\n"))
                }
                Err(FeedError::NotGranted(what)) => {
                    Response::text(403, format!("not granted: {what}"))
                }
                Err(FeedError::Failed(m)) => Response::text(500, format!("failed: {m}")),
            }
        }
        op => Response::text(400, format!("unknown op {op}")),
    }
}

fn format_entry(entry: &Entry) -> String {
    match entry {
        Entry::Change(c) => {
            let op = match c.op {
                Op::Insert => "insert",
                Op::Update => "update",
                Op::Delete => "delete",
            };
            let row = c
                .row
                .as_ref()
                .map(|cols| {
                    cols.iter()
                        .map(|(k, v)| format!("{k}={}", show(v)))
                        .collect::<Vec<_>>()
                        .join(",")
                })
                .unwrap_or_else(|| "none".into());
            format!(
                "change:{}.{}.{}:{}:{}:{}",
                c.namespace, c.cell, c.table, op, c.txid, row
            )
        }
        Entry::Rewind(r) => {
            let target = match r.target {
                RewindTarget::Txid(n) => format!("txid:{n}"),
                RewindTarget::Timestamp(ms) => format!("timestamp:{ms}"),
            };
            format!(
                "rewind:{}.{}:{}->{}:{}",
                r.namespace, r.cell, r.from_txid, r.to_txid, target
            )
        }
    }
}

fn show(v: &Value) -> String {
    match v {
        Value::Null => "null".into(),
        Value::Integer(i) => i.to_string(),
        Value::Real(f) => f.to_string(),
        Value::Text(s) => s.clone(),
        Value::Blob(b) => format!("blob{}", b.len()),
    }
}
