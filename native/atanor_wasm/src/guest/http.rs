//! Incoming `wasi:http` request handling and outbound `wasi:http` hooks.

use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use tokio::sync::oneshot;
use wasmtime::component::Resource;
use wasmtime::Store;
use wasmtime_wasi_http::p2::bindings::http::types::{
    ErrorCode, IncomingRequest, ResponseOutparam, Scheme,
};
use wasmtime_wasi_http::p2::body::HyperOutgoingBody;
use wasmtime_wasi_http::{
    Error as HttpError, RequestOptions, WasiBody, WasiHttpHooks, WasiHttpView,
};

use crate::engine::Cpu;
use crate::host::{self, parse_headers, Link, Reply};
use crate::stats;
use crate::wire::Wire;

use super::limits::{classify, elapsed_ns, error, usize_limit, Timing};
use super::{bin, text, Call, Job, State};

pub struct ReqData {
    pub method: String,
    pub scheme: String,
    pub authority: String,
    pub path_query: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

pub fn parse_http(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    let (method, scheme, authority, path_query) = (text(it)?, text(it)?, text(it)?, text(it)?);
    let headers = parse_headers(it.next()?);
    Some(Call::Http(ReqData {
        method,
        scheme,
        authority,
        path_query,
        headers,
        body: bin(it)?,
    }))
}

/// Outbound HTTP goes to Elixir, which applies the `http.allow` grant.
pub struct Hooks {
    pub link: Link,
    pub max_body: usize,
}

type OutboundDone = Box<dyn Future<Output = Result<(), HttpError>> + Send>;
type OutboundFuture = Box<
    dyn Future<Output = wasmtime_wasi_http::Result<(http::Response<WasiBody>, OutboundDone)>>
        + Send,
>;

impl WasiHttpHooks for Hooks {
    fn send_request(
        &mut self,
        request: http::Request<WasiBody>,
        _options: Option<RequestOptions>,
        _fut: OutboundDone,
    ) -> OutboundFuture {
        let link = self.link.clone();
        let max_body = self.max_body;
        Box::new(send_outbound(link, max_body, request))
    }
}

async fn send_outbound(
    link: Link,
    max_body: usize,
    request: http::Request<WasiBody>,
) -> wasmtime_wasi_http::Result<(http::Response<WasiBody>, OutboundDone)> {
    let (parts, body) = request.into_parts();
    let body = collect(body, max_body)
        .await
        .map_err(|_| HttpError::HttpRequestBodySize(None))?;
    let args = build_outbound_args(&parts, body);
    let reply = link
        .call("http", args)
        .await
        .map_err(|e| HttpError::InternalError(Some(e.to_string())))?;
    let (status, headers, body) = match reply {
        Reply::Ok(wire) => host::parse_response(wire).ok_or(HttpError::HttpProtocolError)?,
        Reply::Err { kind, .. } if kind == "not_granted" => {
            return Err(HttpError::HttpRequestDenied);
        }
        Reply::Err { .. } => return Err(HttpError::ConnectionRefused),
    };
    let response = build_wasi_response(status, headers, body)?;
    let done: OutboundDone = Box::new(std::future::ready(Ok(())));
    Ok((response, done))
}

fn build_outbound_args(parts: &http::request::Parts, body: Vec<u8>) -> Vec<Wire> {
    let uri = &parts.uri;
    let headers = parts
        .headers
        .iter()
        .map(|(n, v)| {
            Wire::Tuple(vec![
                Wire::text(n.as_str()),
                Wire::Bin(v.as_bytes().to_vec()),
            ])
        })
        .collect();
    vec![
        Wire::text(parts.method.as_str()),
        Wire::text(uri.scheme_str().unwrap_or("https")),
        Wire::text(uri.host().unwrap_or("")),
        Wire::Int(uri.port_u16().map(i64::from).unwrap_or(0)),
        Wire::text(uri.path()),
        Wire::text(uri.query().unwrap_or("")),
        Wire::List(headers),
        Wire::Bin(body),
    ]
}

fn build_wasi_response(
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
) -> wasmtime_wasi_http::Result<http::Response<WasiBody>> {
    let mut builder = http::Response::builder().status(status);
    for (n, v) in headers {
        builder = builder.header(n, v);
    }
    let body: WasiBody = Full::new(Bytes::from(body))
        .map_err(|never| match never {})
        .boxed_unsync();
    builder.body(body).map_err(|_| HttpError::HttpProtocolError)
}

struct TooLarge;

/// Reads a body up to `max` bytes.
async fn collect<B>(mut body: B, max: usize) -> Result<Vec<u8>, TooLarge>
where
    B: http_body::Body<Data = Bytes> + Unpin,
{
    let mut out = Vec::new();
    while let Some(Ok(frame)) = body.frame().await {
        if let Some(data) = frame.data_ref() {
            if out.len().saturating_add(data.len()) > max {
                return Err(TooLarge);
            }
            out.extend_from_slice(data);
        }
    }
    Ok(out)
}

struct RawResponse {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

type ResponseResult = Result<http::Response<HyperOutgoingBody>, ErrorCode>;
type ResponseSlot = Arc<Mutex<Option<oneshot::Sender<ResponseResult>>>>;
type Collected = Result<RawResponse, Failure>;

enum Failure {
    TooLarge,
    NoResponse,
    Guest(ErrorCode),
}

async fn collect_response(rx: oneshot::Receiver<ResponseResult>, max: usize) -> Collected {
    let response = rx
        .await
        .map_err(|_| Failure::NoResponse)?
        .map_err(Failure::Guest)?;
    let (parts, body) = response.into_parts();
    let headers = parts
        .headers
        .iter()
        .map(|(n, v)| {
            (
                n.as_str().to_string(),
                String::from_utf8_lossy(v.as_bytes()).into_owned(),
            )
        })
        .collect();
    let body = collect(body, max).await.map_err(|_| Failure::TooLarge)?;
    Ok(RawResponse {
        status: parts.status.as_u16(),
        headers,
        body,
    })
}

struct IncomingHandles {
    incoming: Resource<IncomingRequest>,
    out: Resource<ResponseOutparam>,
    slot: ResponseSlot,
    rx: oneshot::Receiver<ResponseResult>,
}

fn prepare_incoming(store: &mut Store<State>, req: &ReqData) -> Result<IncomingHandles, Wire> {
    let request = build_request(req).map_err(|e| error("guest", Wire::text(e)))?;
    let scheme = if req.scheme == "https" {
        Scheme::Https
    } else {
        Scheme::Http
    };
    let (tx, rx) = oneshot::channel();
    let slot: ResponseSlot = Arc::new(Mutex::new(Some(tx)));
    let mut http = store.data_mut().http();
    let incoming = http.new_incoming_request(scheme, request);
    let sender = slot.clone();
    let out = http.new_response_outparam_from_callback(move |r| {
        if let Some(tx) = sender.lock().unwrap_or_else(|e| e.into_inner()).take() {
            let _ = tx.send(r);
        }
    });
    match (incoming, out) {
        (Ok(incoming), Ok(out)) => Ok(IncomingHandles {
            incoming,
            out,
            slot,
            rx,
        }),
        _ => Err(error("guest", Wire::text("cannot build the request"))),
    }
}

/// Serves an HTTP request through `wasi:http/incoming-handler`.
pub async fn serve(
    job: &Job,
    req: &ReqData,
    mut store: Store<State>,
    cpu: Cpu,
    cpu_start: Duration,
    timing: &mut Timing,
) -> Wire {
    let handles = match prepare_incoming(&mut store, req) {
        Ok(h) => h,
        Err(wire) => return wire,
    };

    let t0 = Instant::now();
    let proxy = match job.pre.pre.instantiate_async(&mut store).await {
        Ok(p) => p,
        Err(e) => return classify(&e, cpu),
    };
    timing.instantiate_ns = elapsed_ns(t0);

    let run0 = Instant::now();
    let mut call = Box::pin(proxy.wasi_http_incoming_handler().call_handle(
        &mut store,
        handles.incoming,
        handles.out,
    ));
    let max_body = usize_limit(job.limits.max_response_bytes);
    let mut collect = Box::pin(collect_response(handles.rx, max_body));

    enum First {
        Guest(wasmtime::Result<()>),
        Response(Collected),
    }
    let first = tokio::select! {
        r = &mut call => First::Guest(r),
        c = &mut collect => First::Response(c),
    };
    drop(call);
    timing.finish(&store, cpu, &job.limits, run0, cpu_start);

    let collected = match first {
        First::Guest(Err(e)) => return classify(&e, cpu),
        First::Guest(Ok(())) => {
            // Closing the sender and the store ends a response the guest never finished.
            handles
                .slot
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .take();
            drop(store);
            collect.await
        }
        First::Response(c) => c,
    };
    encode_collected(collected)
}

fn encode_collected(collected: Collected) -> Wire {
    match collected {
        Ok(RawResponse {
            status,
            headers,
            body,
        }) => {
            stats::bump(&stats::CALLS_OK);
            let headers = headers
                .into_iter()
                .map(|(n, v)| Wire::Tuple(vec![Wire::text(n), Wire::text(v)]))
                .collect();
            Wire::Tuple(vec![
                Wire::atom("ok"),
                Wire::Tuple(vec![
                    Wire::Int(i64::from(status)),
                    Wire::List(headers),
                    Wire::Bin(body),
                ]),
            ])
        }
        Err(Failure::TooLarge) => {
            Wire::Tuple(vec![Wire::atom("error"), Wire::atom("response_too_large")])
        }
        Err(Failure::NoResponse) => {
            error("guest", Wire::text("the guest returned without a response"))
        }
        Err(Failure::Guest(code)) => error("guest", Wire::text(format!("{code:?}"))),
    }
}

fn build_request(r: &ReqData) -> Result<http::Request<Full<Bytes>>, String> {
    let mut builder = http::Request::builder()
        .method(r.method.as_str())
        .uri(format!("{}://{}{}", r.scheme, r.authority, r.path_query));
    for (n, v) in &r.headers {
        builder = builder.header(n.as_str(), v.as_str());
    }
    builder
        .body(Full::new(Bytes::from(r.body.clone())))
        .map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_body_over_the_cap_is_refused() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        let body = || Full::new(Bytes::from(vec![0u8; 10]));
        assert_eq!(
            rt.block_on(collect(body(), 10)).ok().map(|v| v.len()),
            Some(10)
        );
        assert!(rt.block_on(collect(body(), 9)).is_err());
    }
}
