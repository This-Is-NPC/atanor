//! Streaming `wasi:http` `OutgoingBody` guest: SSE, multi-chunk / large payload,
//! backpressure, mid-stream SQL host calls, mid-stream trap, and small buffered fast-path.

use std::time::Duration;

use crate::bindings::atanor::cell0_2_0::sql::{self, Address, Value};
use crate::bindings::exports::wasi::http::incoming_handler::Guest;
use crate::bindings::wasi::http::types::{
    Fields, IncomingRequest, OutgoingBody, OutgoingResponse, ResponseOutparam,
};
use crate::bindings::wasi::io::streams::OutputStream;
use crate::{read, Handler, Request};

impl Guest for Handler {
    fn handle(request: IncomingRequest, out: ResponseOutparam) {
        let req = read(request);
        match route_name(&req.path) {
            "sse" => serve_sse(&req, out),
            "empty-sse" => serve_empty_sse(out),
            "chunks" => serve_chunks(&req, out),
            "sql-stream" => serve_sql_stream(&req, out),
            "trap-mid" => serve_trap_mid(out),
            "small" => serve_small(out),
            other => serve_text(out, 404, &format!("unknown route {other}")),
        }
    }
}

fn route_name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or("")
}

fn query_usize(query: &str, key: &str, default: usize) -> usize {
    query
        .split('&')
        .filter_map(|pair| pair.split_once('='))
        .find(|(k, _)| *k == key)
        .and_then(|(_, v)| v.parse().ok())
        .unwrap_or(default)
}

fn query_str<'a>(query: &'a str, key: &str, default: &'a str) -> &'a str {
    query
        .split('&')
        .filter_map(|pair| pair.split_once('='))
        .find(|(k, _)| *k == key)
        .map(|(_, v)| v)
        .unwrap_or(default)
}

fn start_response(out: ResponseOutparam, status: u16, headers: &[(&str, &str)]) -> OutgoingBody {
    let entries: Vec<(String, Vec<u8>)> = headers
        .iter()
        .map(|(k, v)| ((*k).to_string(), v.as_bytes().to_vec()))
        .collect();
    let head = OutgoingResponse::new(Fields::from_list(&entries).unwrap());
    head.set_status_code(status).unwrap();
    let body = head.body().unwrap();
    ResponseOutparam::set(out, Ok(head));
    body
}

fn write_all(stream: &OutputStream, data: &[u8]) -> bool {
    for part in data.chunks(4096) {
        if stream.blocking_write_and_flush(part).is_err() {
            return false;
        }
    }
    true
}

fn serve_sse(req: &Request, out: ResponseOutparam) {
    let count = query_usize(&req.query, "count", 3);
    let delay_ms = query_usize(&req.query, "delay_ms", 20);
    let body = start_response(
        out,
        200,
        &[
            ("content-type", "text/event-stream"),
            ("cache-control", "no-cache"),
        ],
    );
    let stream = body.write().unwrap();
    for i in 1..=count {
        let event = format!("id: {i}\ndata: event-{i}\n\n");
        if !write_all(&stream, event.as_bytes()) {
            drop(stream);
            return;
        }
        if delay_ms > 0 && i < count {
            std::thread::sleep(Duration::from_millis(delay_ms as u64));
        }
    }
    drop(stream);
    let _ = OutgoingBody::finish(body, None);
}

fn serve_empty_sse(out: ResponseOutparam) {
    let body = start_response(out, 200, &[("content-type", "text/event-stream")]);
    let stream = body.write().unwrap();
    drop(stream);
    let _ = OutgoingBody::finish(body, None);
}

fn serve_chunks(req: &Request, out: ResponseOutparam) {
    let count = query_usize(&req.query, "count", 4);
    let size = query_usize(&req.query, "size", 1024);
    let delay_ms = query_usize(&req.query, "delay_ms", 0);
    let body = start_response(out, 200, &[("content-type", "text/plain")]);
    let stream = body.write().unwrap();
    for i in 0..count {
        let byte = b'a' + (i % 26) as u8;
        let payload = vec![byte; size];
        if !write_all(&stream, &payload) {
            drop(stream);
            return;
        }
        if delay_ms > 0 && i + 1 < count {
            std::thread::sleep(Duration::from_millis(delay_ms as u64));
        }
    }
    drop(stream);
    let _ = OutgoingBody::finish(body, None);
}

fn serve_sql_stream(req: &Request, out: ResponseOutparam) {
    let ns = query_str(&req.query, "ns", "notes");
    let key = query_str(&req.query, "key", "stream");
    let count = query_usize(&req.query, "count", 3);
    let cell = Address {
        namespace: ns.to_string(),
        key: key.to_string(),
    };
    let _ = sql::execute(
        &cell,
        "INSERT INTO notes (body) VALUES (?)",
        &[Value::Text("pre-head".to_string())],
    );
    let body = start_response(out, 200, &[("content-type", "text/event-stream")]);
    let stream = body.write().unwrap();
    for i in 1..=count {
        let label = format!("row-{i}");
        let res = sql::execute(
            &cell,
            "INSERT INTO notes (body) VALUES (?)",
            &[Value::Text(label.clone())],
        );
        let line = match res {
            Ok(_) => format!("data: {label}\n\n"),
            Err(e) => format!("data: err-{e:?}\n\n"),
        };
        if !write_all(&stream, line.as_bytes()) {
            drop(stream);
            return;
        }
    }
    drop(stream);
    let _ = OutgoingBody::finish(body, None);
}

fn serve_trap_mid(out: ResponseOutparam) {
    let body = start_response(out, 200, &[("content-type", "text/event-stream")]);
    let stream = body.write().unwrap();
    let _ = write_all(&stream, b"data: before-trap\n\n");
    std::thread::sleep(Duration::from_millis(20));
    panic!("intentional mid-stream trap");
}

fn serve_small(out: ResponseOutparam) {
    serve_text(out, 200, "small-buffered");
}

fn serve_text(out: ResponseOutparam, status: u16, text: &str) {
    let body = start_response(out, status, &[("content-type", "text/plain")]);
    let stream = body.write().unwrap();
    let _ = write_all(&stream, text.as_bytes());
    drop(stream);
    let _ = OutgoingBody::finish(body, None);
}
