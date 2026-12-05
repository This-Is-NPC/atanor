//! The plain WASM worker of the load tests: the twin of `AtanorLoad.Worker` (cluster/load).
//!
//! POST /plain/CELL  appends one row, the body of the request (201)
//! GET  /plain/CELL  counts the rows of the cell (200)
//!
//! One SQL statement per request and no jobs: it does the same work as the native worker.

use atanor_sdk::{export_http, Cell, HttpHandler, Request, Response, Value};

struct Handler;

fn route(method: &str, key: &str, body: &[u8]) -> Response {
    let cell = Cell::new("plain", key);
    match method {
        "GET" => match cell.query("SELECT count(*) FROM log", &[]) {
            Ok(rows) => match rows.first().and_then(|r| r.i64(0)) {
                Some(n) => Response::json_raw(200, format!("{{\"rows\":{n}}}")),
                None => Response::json_raw(500, r#"{"error":"read"}"#),
            },
            Err(_) => Response::json_raw(500, r#"{"error":"read"}"#),
        },
        "POST" => {
            let text = String::from_utf8_lossy(body).into_owned();
            match cell.execute("INSERT INTO log (v) VALUES (?)", &[Value::from(text)]) {
                Ok(_) => Response::json_raw(201, r#"{"ok":true}"#),
                Err(_) => Response::json_raw(500, r#"{"error":"write"}"#),
            }
        }
        _ => Response::json_raw(404, r#"{"error":"not found"}"#),
    }
}

impl HttpHandler for Handler {
    fn handle(request: Request) -> Response {
        match request.path().strip_prefix("/plain/") {
            Some(key) if !key.is_empty() => route(request.method(), key, request.body()),
            _ => Response::json_raw(404, r#"{"error":"not found"}"#),
        }
    }
}

export_http!(Handler);
