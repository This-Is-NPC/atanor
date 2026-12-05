//! Pure ingress `route-key` (`atanor:worker/route-key@0.2.0`) call parsing and
//! execution. Runs with `empty_grants: true` and tight limits.

use std::time::Instant;

use wasmtime::Store;

use crate::engine::Cpu;
use crate::handlers::route_key::exports::atanor::worker::route_key as rk;
use crate::host::parse_headers;
use crate::wire::Wire;

use super::limits::{classify, elapsed_ns, error, Timing};
use super::sockets::HandlerOutcome;
use super::{text, Call, Job, State};

pub struct RouteKeyRequest {
    pub method: String,
    pub scheme: String,
    pub host: String,
    pub port: u16,
    pub path: String,
    pub query: String,
    pub headers: Vec<(String, String)>,
}

pub fn parse_route_key(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    let method = text(it)?;
    let scheme = text(it)?;
    let host = text(it)?;
    let port = match it.next()? {
        Wire::Int(n) => u16::try_from(n).ok()?,
        _ => return None,
    };
    let path = text(it)?;
    let query = text(it)?;
    let headers = parse_headers(it.next()?);
    if it.next().is_some() {
        return None;
    }
    Some(Call::RouteKey(RouteKeyRequest {
        method,
        scheme,
        host,
        port,
        path,
        query,
        headers,
    }))
}

pub async fn run_route_key(
    job: &Job,
    store: &mut Store<State>,
    req: &RouteKeyRequest,
    cpu: Cpu,
    timing: &mut Timing,
) -> HandlerOutcome {
    let Some(pre) = &job.pre.route_key else {
        return Err(error("guest", Wire::text("no route-key handler")));
    };
    let t0 = Instant::now();
    let guest = pre
        .instantiate_async(&mut *store)
        .await
        .map_err(|e| classify(&e, cpu))?;
    timing.instantiate_ns = elapsed_ns(t0);
    let run0 = Instant::now();
    let request = rk::Request {
        method: req.method.clone(),
        scheme: req.scheme.clone(),
        host: req.host.clone(),
        port: req.port,
        path: req.path.clone(),
        query: req.query.clone(),
        headers: req.headers.clone(),
    };
    let res = guest
        .atanor_worker_route_key()
        .call_route_key(store, &request)
        .await
        .map(|opt| Ok(encode_route(opt)));
    Ok((run0, res))
}

fn encode_route(route: Option<rk::CellRoute>) -> Wire {
    match route {
        None => Wire::atom("none"),
        Some(cell) => {
            let pkey = cell.partition_key.map_or(Wire::Nil, Wire::text);
            let consistency = match cell.consistency {
                rk::Consistency::Strong => Wire::atom("strong"),
                rk::Consistency::BoundedMs(ms) => {
                    Wire::Tuple(vec![Wire::atom("bounded"), Wire::Int(i64::from(ms))])
                }
            };
            Wire::Tuple(vec![
                Wire::atom("cell"),
                Wire::text(cell.namespace),
                Wire::text(cell.key),
                pkey,
                consistency,
            ])
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_route_key_call_and_rejects_bad_ports() {
        let make = |port: i64| {
            Wire::Tuple(vec![
                Wire::atom("route_key"),
                Wire::text("GET"),
                Wire::text("http"),
                Wire::text("example.test"),
                Wire::Int(port),
                Wire::text("/a/b"),
                Wire::text("x=1"),
                Wire::List(vec![Wire::Tuple(vec![
                    Wire::text("x-tenant"),
                    Wire::text("t1"),
                ])]),
            ])
        };
        assert!(Call::parse(make(80)).is_some());
        assert!(Call::parse(make(-1)).is_none());
        assert!(Call::parse(make(70_000)).is_none());
    }

    #[test]
    fn encodes_route_key_results() {
        assert_eq!(encode_route(None), Wire::atom("none"));
        assert_eq!(
            encode_route(Some(rk::CellRoute {
                namespace: "notes".into(),
                key: "a".into(),
                partition_key: Some("p1".into()),
                consistency: rk::Consistency::BoundedMs(500),
            })),
            Wire::Tuple(vec![
                Wire::atom("cell"),
                Wire::text("notes"),
                Wire::text("a"),
                Wire::text("p1"),
                Wire::Tuple(vec![Wire::atom("bounded"), Wire::Int(500)]),
            ])
        );
    }
}
