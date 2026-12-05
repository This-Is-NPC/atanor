//! Pure ingress `atanor:worker/route-key@0.2.0` + `atanor:cell/sql@0.2.0`.

use crate::bindings::atanor::cell0_2_0::sql::{self, Address, Error, Rows, Value};
use crate::bindings::exports::atanor::worker0_2_0::route_key::{
    CellRoute, Consistency, Guest as RouteKeyGuest, Request as RouteRequest,
};
use crate::{Handler, Request, Response};

fn header<'a>(headers: &'a [(String, String)], name: &str) -> &'a str {
    headers
        .iter()
        .find(|(n, _)| n == name)
        .map(|(_, v)| v.as_str())
        .unwrap_or("")
}

fn segment(path: &str, idx: usize) -> Option<&str> {
    path.split('/').filter(|s| !s.is_empty()).nth(idx)
}

impl RouteKeyGuest for Handler {
    fn route_key(request: RouteRequest) -> Option<CellRoute> {
        let mode = header(&request.headers, "x-mode");
        let ns = match header(&request.headers, "x-ns") {
            "" => "notes".to_string(),
            other => other.to_string(),
        };
        match mode {
            "none" => None,
            "spin" => {
                let mut x: u64 = 0;
                loop {
                    x = std::hint::black_box(x.wrapping_add(1));
                }
            }
            "try-sql" => {
                let cell = Address {
                    namespace: ns.clone(),
                    key: "probe".to_string(),
                };
                let key = match sql::query(&cell, "SELECT 1", &[]) {
                    Err(Error::NotGranted(_)) => "sql-denied",
                    _ => "sql-unexpected",
                };
                Some(CellRoute {
                    namespace: ns,
                    key: key.to_string(),
                    partition_key: None,
                    consistency: Consistency::Strong,
                })
            }
            "ungranted" => Some(CellRoute {
                namespace: "forbidden".to_string(),
                key: "a".to_string(),
                partition_key: None,
                consistency: Consistency::Strong,
            }),
            "bounded" => segment(&request.path, 1).map(|k| CellRoute {
                namespace: ns,
                key: k.to_string(),
                partition_key: None,
                consistency: Consistency::BoundedMs(5_000),
            }),
            "partitioned" => {
                let key = segment(&request.path, 1)?;
                let pkey = header(&request.headers, "x-partition");
                Some(CellRoute {
                    namespace: ns,
                    key: key.to_string(),
                    partition_key: if pkey.is_empty() {
                        None
                    } else {
                        Some(pkey.to_string())
                    },
                    consistency: Consistency::Strong,
                })
            }
            _ => segment(&request.path, 1).map(|k| CellRoute {
                namespace: ns,
                key: k.to_string(),
                partition_key: None,
                consistency: Consistency::Strong,
            }),
        }
    }
}

pub fn handle(request: Request) -> Response {
    let ns = match request.header("x-ns") {
        "" => "notes".to_string(),
        other => other.to_string(),
    };
    let key = match request.header("x-key") {
        "" => segment(&request.path, 1).unwrap_or("default").to_string(),
        other => other.to_string(),
    };
    let cell = Address {
        namespace: ns,
        key,
    };
    let body = String::from_utf8_lossy(&request.body).into_owned();

    let result = match request.header("x-op") {
        "" => return Response::text(200, format!("routed:{}", cell.key)),
        "query" => sql::query(&cell, &body, &[]).map(|r| show_rows(&r)),
        "query-strong" => sql::query_strong(&cell, &body, &[]).map(|r| show_rows(&r)),
        "execute" => sql::execute(&cell, &body, &[]).map(|r| show_rows(&r)),
        "partition" => {
            let pkey = request.header("x-partition");
            sql::partition(&cell, pkey).map(|a| format!("{}.{}", a.namespace, a.key))
        }
        op => return Response::text(400, format!("unknown op {op}")),
    };
    match result {
        Ok(text) => Response::text(200, text),
        Err(Error::NotGranted(ns)) => Response::text(403, format!("not granted: {ns}")),
        Err(Error::Failed(m)) => Response::text(500, format!("failed: {m}")),
    }
}

fn show_rows(rows: &Rows) -> String {
    let body: Vec<String> = rows
        .rows
        .iter()
        .map(|row| row.iter().map(show).collect::<Vec<_>>().join(","))
        .collect();
    format!("[{}] {}", rows.columns.join(","), body.join("|"))
}

fn show(value: &Value) -> String {
    match value {
        Value::Null => "null".into(),
        Value::Integer(i) => i.to_string(),
        Value::Real(f) => f.to_string(),
        Value::Text(s) => s.clone(),
        Value::Blob(b) => format!("blob{}", b.len()),
    }
}
