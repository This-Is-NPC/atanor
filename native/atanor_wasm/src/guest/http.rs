//! Incoming `wasi:http` request handling (buffered fast-path and credit-driven
//! `OutgoingBody` streaming) and outbound `wasi:http` hooks.

use std::collections::VecDeque;
use std::future::{poll_fn, Future};
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::Poll;
use std::time::Instant;

use bytes::Bytes;
use http_body::Body as HttpBody;
use http_body_util::{BodyExt, Full};
use rustler::{Encoder, LocalPid, OwnedEnv, ResourceArc};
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
use crate::host::{self, parse_headers, HostOp, Link, ParsedResponse, Reply};
use crate::stats;
use crate::wire::Wire;

use super::limits::{classify, elapsed_ns, error, usize_limit, CpuMeter, Timing};
use super::stream::{CreditState, StreamControl};
use super::{bin, text, Call, Job, State};

/// Responses that finish within this size without parking stay buffered.
const FAST_PATH_BYTES: usize = 64 * 1024;
/// Maximum payload per streamed Erlang chunk message (bounds per-window bytes).
const MAX_CHUNK_BYTES: usize = 32 * 1024;

mod atoms {
    rustler::atoms! {
        atanor_wasm,
        stream_head,
        stream_chunk,
    }
}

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
        .call(HostOp::Http, args)
        .await
        .map_err(|e| HttpError::InternalError(Some(e.to_string())))?;
    let parsed = match reply {
        Reply::Ok(wire) => host::parse_response(wire).ok_or(HttpError::HttpProtocolError)?,
        Reply::Err { kind, .. } if kind == "not_granted" => {
            return Err(HttpError::HttpRequestDenied);
        }
        Reply::Err { .. } => return Err(HttpError::ConnectionRefused),
    };
    let response = build_wasi_response(parsed)?;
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
    parsed: ParsedResponse,
) -> wasmtime_wasi_http::Result<http::Response<WasiBody>> {
    let mut builder = http::Response::builder().status(parsed.status);
    for (n, v) in parsed.headers {
        builder = builder.header(n, v);
    }
    let body: WasiBody = Full::new(Bytes::from(parsed.body))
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

type ResponseResult = Result<http::Response<HyperOutgoingBody>, ErrorCode>;
type ResponseSlot = Arc<Mutex<Option<oneshot::Sender<ResponseResult>>>>;
type Collected = Result<ParsedResponse, Failure>;
type CallFut<'a> = Pin<Box<dyn Future<Output = wasmtime::Result<()>> + 'a>>;

enum Failure {
    TooLarge,
    NoResponse,
    Guest(ErrorCode),
    BodyError(String),
}

struct ResponseHead {
    status: u16,
    headers: Vec<(String, String)>,
    body: HyperOutgoingBody,
}

fn split_response(response: http::Response<HyperOutgoingBody>) -> ResponseHead {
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
    ResponseHead {
        status: parts.status.as_u16(),
        headers,
        body,
    }
}

fn is_sse(headers: &[(String, String)]) -> bool {
    headers.iter().any(|(name, value)| {
        name.eq_ignore_ascii_case("content-type")
            && value
                .trim_start()
                .get(..17)
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case("text/event-stream"))
    })
}

fn push_chunks(pending: &mut VecDeque<Bytes>, mut data: Bytes) {
    while !data.is_empty() {
        let take = data.len().min(MAX_CHUNK_BYTES);
        pending.push_back(data.split_to(take));
    }
}

fn close_slot(slot: &ResponseSlot) {
    slot.lock().unwrap_or_else(|e| e.into_inner()).take();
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

enum HeadWait {
    Head(ResponseHead),
    GuestFirst(wasmtime::Result<()>),
    Error(Failure),
}

async fn await_head(
    call: &mut CallFut<'_>,
    rx: &mut oneshot::Receiver<ResponseResult>,
) -> HeadWait {
    tokio::select! {
        r = call.as_mut() => HeadWait::GuestFirst(r),
        res = rx => match res {
            Ok(Ok(resp)) => HeadWait::Head(split_response(resp)),
            Ok(Err(code)) => HeadWait::Error(Failure::Guest(code)),
            Err(_) => HeadWait::Error(Failure::NoResponse),
        },
    }
}

enum ProbeStep {
    Chunk(Bytes),
    BodyEof,
    BodyErr(HttpError),
    GuestDone(wasmtime::Result<()>),
    Promote,
}

async fn next_probe_step(
    call: &mut CallFut<'_>,
    body: &mut HyperOutgoingBody,
    meter: &CpuMeter,
) -> ProbeStep {
    poll_fn(|cx| {
        if let Some(step) = poll_body_step(body, cx) {
            return Poll::Ready(step);
        }
        match call.as_mut().poll(cx) {
            Poll::Ready(res) => Poll::Ready(ProbeStep::GuestDone(res)),
            Poll::Pending => {
                if let Some(step) = poll_body_step(body, cx) {
                    return Poll::Ready(step);
                }
                if meter.is_yielded() {
                    Poll::Pending
                } else {
                    Poll::Ready(ProbeStep::Promote)
                }
            }
        }
    })
    .await
}

fn poll_body_step(
    body: &mut HyperOutgoingBody,
    cx: &mut std::task::Context<'_>,
) -> Option<ProbeStep> {
    loop {
        match Pin::new(&mut *body).poll_frame(cx) {
            Poll::Ready(Some(Ok(frame))) => match frame.into_data() {
                Ok(data) if !data.is_empty() => return Some(ProbeStep::Chunk(data)),
                Ok(_) | Err(_) => continue,
            },
            Poll::Ready(Some(Err(e))) => return Some(ProbeStep::BodyErr(e)),
            Poll::Ready(None) => return Some(ProbeStep::BodyEof),
            Poll::Pending => return None,
        }
    }
}

enum ProbeOutcome {
    Buffered(Vec<u8>),
    GuestFinished { buf: Vec<u8> },
    Promote(Vec<u8>),
    Trap(wasmtime::Error),
    Fail(Failure),
}

async fn probe_fast_path(
    call: &mut CallFut<'_>,
    head: &mut ResponseHead,
    max_body: usize,
    meter: &CpuMeter,
) -> ProbeOutcome {
    if is_sse(&head.headers) {
        return ProbeOutcome::Promote(Vec::new());
    }
    let mut buf = Vec::new();
    loop {
        match next_probe_step(call, &mut head.body, meter).await {
            ProbeStep::Chunk(data) => {
                if buf.len().saturating_add(data.len()) > max_body {
                    return ProbeOutcome::Fail(Failure::TooLarge);
                }
                buf.extend_from_slice(&data);
                if buf.len() >= FAST_PATH_BYTES {
                    return ProbeOutcome::Promote(buf);
                }
            }
            ProbeStep::BodyEof => return ProbeOutcome::Buffered(buf),
            ProbeStep::BodyErr(e) => {
                return ProbeOutcome::Fail(Failure::BodyError(format!("{e:#}")))
            }
            ProbeStep::GuestDone(Err(e)) => return ProbeOutcome::Trap(e),
            ProbeStep::GuestDone(Ok(())) => return ProbeOutcome::GuestFinished { buf },
            ProbeStep::Promote => return ProbeOutcome::Promote(buf),
        }
    }
}

async fn drain_remaining_buffered(
    mut body: HyperOutgoingBody,
    mut buf: Vec<u8>,
    max_body: usize,
) -> Result<Vec<u8>, Failure> {
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|e| Failure::BodyError(format!("{e:#}")))?;
        if let Some(data) = frame.data_ref() {
            if buf.len().saturating_add(data.len()) > max_body {
                return Err(Failure::TooLarge);
            }
            buf.extend_from_slice(data);
        }
    }
    Ok(buf)
}

enum ActiveOutcome {
    Wire(Wire),
    DrainGuestFirst,
    DrainBuffered {
        head: ResponseHead,
        buf: Vec<u8>,
    },
    DrainStream {
        body: HyperOutgoingBody,
        pump: PumpState,
    },
}

/// Serves an HTTP request through `wasi:http/incoming-handler`.
pub async fn serve(
    job: &Job,
    req: &ReqData,
    mut store: Store<State>,
    cpu: Cpu,
    meter: &CpuMeter,
    timing: &mut Timing,
) -> Wire {
    let mut handles = match prepare_incoming(&mut store, req) {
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
    let max_body = usize_limit(job.limits.max_response_bytes);
    let outcome = {
        let mut call: CallFut<'_> = Box::pin(proxy.wasi_http_incoming_handler().call_handle(
            &mut store,
            handles.incoming,
            handles.out,
        ));
        drive_active(job, &mut call, &mut handles.rx, max_body, cpu, meter).await
    };
    timing.finish(&store, cpu, &job.limits, run0, meter);
    close_slot(&handles.slot);
    drop(store);

    match outcome {
        ActiveOutcome::Wire(wire) => wire,
        ActiveOutcome::DrainGuestFirst => {
            encode_collected(finish_after_guest(handles.rx, max_body).await)
        }
        ActiveOutcome::DrainBuffered { head, buf } => {
            let collected = drain_remaining_buffered(head.body, buf, max_body)
                .await
                .map(|body| ParsedResponse {
                    status: head.status,
                    headers: head.headers,
                    body,
                });
            encode_collected(collected)
        }
        ActiveOutcome::DrainStream { mut body, mut pump } => {
            let end = pump_after_guest(&mut body, &mut pump).await;
            encode_stream_end(end, cpu)
        }
    }
}

async fn drive_active(
    job: &Job,
    call: &mut CallFut<'_>,
    rx: &mut oneshot::Receiver<ResponseResult>,
    max_body: usize,
    cpu: Cpu,
    meter: &CpuMeter,
) -> ActiveOutcome {
    match await_head(call, rx).await {
        HeadWait::GuestFirst(Err(e)) => ActiveOutcome::Wire(classify(&e, cpu)),
        HeadWait::GuestFirst(Ok(())) => ActiveOutcome::DrainGuestFirst,
        HeadWait::Error(fail) => ActiveOutcome::Wire(encode_collected(Err(fail))),
        HeadWait::Head(mut head) => match probe_fast_path(call, &mut head, max_body, meter).await {
            ProbeOutcome::Buffered(body) => {
                ActiveOutcome::Wire(encode_collected(Ok(ParsedResponse {
                    status: head.status,
                    headers: head.headers,
                    body,
                })))
            }
            ProbeOutcome::GuestFinished { buf } => ActiveOutcome::DrainBuffered { head, buf },
            ProbeOutcome::Trap(e) => ActiveOutcome::Wire(classify(&e, cpu)),
            ProbeOutcome::Fail(fail) => ActiveOutcome::Wire(encode_collected(Err(fail))),
            ProbeOutcome::Promote(initial_buf) => {
                drive_stream_active(job, call, head, initial_buf, max_body, cpu).await
            }
        },
    }
}

async fn finish_after_guest(rx: oneshot::Receiver<ResponseResult>, max: usize) -> Collected {
    let response = rx
        .await
        .map_err(|_| Failure::NoResponse)?
        .map_err(Failure::Guest)?;
    let head = split_response(response);
    let body = drain_remaining_buffered(head.body, Vec::new(), max).await?;
    Ok(ParsedResponse {
        status: head.status,
        headers: head.headers,
        body,
    })
}

enum StreamEnd {
    Done,
    Cancelled,
    TooLarge,
    GuestError(String),
    Trap(wasmtime::Error),
}

struct PumpState {
    producer: LocalPid,
    tag: u64,
    ctrl: ResourceArc<StreamControl>,
    pending: VecDeque<Bytes>,
    total_bytes: usize,
    max_body: usize,
    body_done: bool,
}

impl PumpState {
    fn flush_pending(&mut self) -> Result<(), StreamEnd> {
        while !self.pending.is_empty() {
            match self.ctrl.take_credit() {
                CreditState::Cancelled => return Err(StreamEnd::Cancelled),
                CreditState::Wait => return Ok(()),
                CreditState::Granted => {
                    if let Some(chunk) = self.pending.pop_front() {
                        if !send_stream_chunk(&self.producer, self.tag, &chunk) {
                            return Err(StreamEnd::Cancelled);
                        }
                    }
                }
            }
        }
        Ok(())
    }

    fn accept_frame(
        &mut self,
        frame: Option<Result<http_body::Frame<Bytes>, HttpError>>,
    ) -> Result<(), StreamEnd> {
        match frame {
            None => {
                self.body_done = true;
                Ok(())
            }
            Some(Err(e)) => Err(StreamEnd::GuestError(format!("{e:#}"))),
            Some(Ok(frame)) => {
                if let Ok(data) = frame.into_data() {
                    if !data.is_empty() {
                        if self.total_bytes.saturating_add(data.len()) > self.max_body {
                            return Err(StreamEnd::TooLarge);
                        }
                        self.total_bytes += data.len();
                        push_chunks(&mut self.pending, data);
                    }
                }
                Ok(())
            }
        }
    }
}

async fn drive_stream_active(
    job: &Job,
    call: &mut CallFut<'_>,
    mut head: ResponseHead,
    initial_buf: Vec<u8>,
    max_body: usize,
    cpu: Cpu,
) -> ActiveOutcome {
    let (ctrl, attach_rx) = StreamControl::new();
    let caller = job.target.get();
    if !send_stream_head(&caller, job.tag, head.status, &head.headers, ctrl.clone()) {
        return ActiveOutcome::Wire(encode_stream_end(StreamEnd::Cancelled, cpu));
    }

    let Ok(producer) = attach_rx.await else {
        return ActiveOutcome::Wire(encode_stream_end(StreamEnd::Cancelled, cpu));
    };
    job.target.set(producer);

    let mut pending = VecDeque::new();
    let total_bytes = initial_buf.len();
    if !initial_buf.is_empty() {
        push_chunks(&mut pending, Bytes::from(initial_buf));
    }

    let mut pump = PumpState {
        producer,
        tag: job.tag,
        ctrl,
        pending,
        total_bytes,
        max_body,
        body_done: false,
    };

    match pump_with_guest(call, &mut head.body, &mut pump).await {
        Ok(()) => ActiveOutcome::DrainStream {
            body: head.body,
            pump,
        },
        Err(end) => ActiveOutcome::Wire(encode_stream_end(end, cpu)),
    }
}

/// Pumps while the guest `call` is still running. Returns `Ok(())` when the
/// guest finishes `Ok(())` (so the caller can drop `store` and drain remaining
/// body frames), or `Err(StreamEnd)` on completion, cancellation, limit, or trap.
async fn pump_with_guest(
    call: &mut CallFut<'_>,
    body: &mut HyperOutgoingBody,
    pump: &mut PumpState,
) -> Result<(), StreamEnd> {
    let ctrl = pump.ctrl.clone();
    loop {
        pump.flush_pending()?;
        if pump.body_done && pump.pending.is_empty() {
            return Err(StreamEnd::Done);
        }
        let notified = ctrl.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if ctrl.is_cancelled() {
            return Err(StreamEnd::Cancelled);
        }
        if !pump.pending.is_empty() && ctrl.has_credits() {
            continue;
        }
        let read_body = !pump.body_done && pump.pending.is_empty() && ctrl.has_credits();
        tokio::select! {
            biased;
            () = notified => {}
            frame = body.frame(), if read_body => pump.accept_frame(frame)?,
            res = call.as_mut() => match res {
                Ok(()) => return Ok(()),
                Err(e) => return Err(StreamEnd::Trap(e)),
            },
        }
    }
}

/// Drains remaining buffered/in-channel frames after `store` has been dropped.
async fn pump_after_guest(body: &mut HyperOutgoingBody, pump: &mut PumpState) -> StreamEnd {
    let ctrl = pump.ctrl.clone();
    loop {
        if let Err(end) = pump.flush_pending() {
            return end;
        }
        if pump.body_done && pump.pending.is_empty() {
            return StreamEnd::Done;
        }
        let notified = ctrl.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if ctrl.is_cancelled() {
            return StreamEnd::Cancelled;
        }
        if !pump.pending.is_empty() && ctrl.has_credits() {
            continue;
        }
        let read_body = !pump.body_done && pump.pending.is_empty() && ctrl.has_credits();
        tokio::select! {
            biased;
            () = notified => {}
            frame = body.frame(), if read_body => {
                if let Err(end) = pump.accept_frame(frame) {
                    return end;
                }
            }
        }
    }
}

fn send_stream_head(
    pid: &LocalPid,
    tag: u64,
    status: u16,
    headers: &[(String, String)],
    ctrl: ResourceArc<StreamControl>,
) -> bool {
    let header_wire = Wire::List(
        headers
            .iter()
            .map(|(n, v)| Wire::Tuple(vec![Wire::text(n), Wire::text(v)]))
            .collect(),
    );
    OwnedEnv::new()
        .send_and_clear(pid, |env| {
            (
                atoms::atanor_wasm(),
                tag,
                atoms::stream_head(),
                i64::from(status),
                header_wire,
                ctrl,
            )
                .encode(env)
        })
        .is_ok()
}

fn send_stream_chunk(pid: &LocalPid, tag: u64, chunk: &[u8]) -> bool {
    let payload = Wire::Bin(chunk.to_vec());
    OwnedEnv::new()
        .send_and_clear(pid, |env| {
            (atoms::atanor_wasm(), tag, atoms::stream_chunk(), payload).encode(env)
        })
        .is_ok()
}

fn encode_stream_end(end: StreamEnd, cpu: Cpu) -> Wire {
    match end {
        StreamEnd::Done => {
            stats::bump(&stats::CALLS_OK);
            Wire::Tuple(vec![Wire::atom("ok"), Wire::atom("streamed")])
        }
        StreamEnd::Cancelled => Wire::Tuple(vec![Wire::atom("ok"), Wire::atom("cancelled")]),
        StreamEnd::TooLarge => {
            Wire::Tuple(vec![Wire::atom("error"), Wire::atom("response_too_large")])
        }
        StreamEnd::GuestError(msg) => error("guest", Wire::text(msg)),
        StreamEnd::Trap(e) => classify(&e, cpu),
    }
}

fn encode_collected(collected: Collected) -> Wire {
    match collected {
        Ok(ParsedResponse {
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
        Err(Failure::BodyError(msg)) => error("guest", Wire::text(msg)),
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

    #[test]
    fn detects_sse_content_type_case_insensitively() {
        assert!(is_sse(&[(
            "Content-Type".into(),
            "text/event-stream; charset=utf-8".into()
        )]));
        assert!(is_sse(&[(
            "content-type".into(),
            "TEXT/EVENT-STREAM".into()
        )]));
        assert!(!is_sse(&[("content-type".into(), "text/plain".into())]));
        assert!(!is_sse(&[]));
    }

    #[test]
    fn splits_large_frames_into_bounded_chunks() {
        let mut q = VecDeque::new();
        push_chunks(&mut q, Bytes::from(vec![7u8; MAX_CHUNK_BYTES * 2 + 17]));
        assert_eq!(q.len(), 3);
        assert_eq!(q[0].len(), MAX_CHUNK_BYTES);
        assert_eq!(q[1].len(), MAX_CHUNK_BYTES);
        assert_eq!(q[2].len(), 17);
    }

    #[test]
    fn drains_remaining_buffered_body_and_enforces_cap() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        let make = |n: usize| -> HyperOutgoingBody {
            Full::new(Bytes::from(vec![1u8; n]))
                .map_err(|never| match never {})
                .boxed_unsync()
        };
        let ok = rt
            .block_on(drain_remaining_buffered(make(5), vec![2, 3], 10))
            .ok();
        assert_eq!(ok.map(|v| v.len()), Some(7));
        let too_big = rt.block_on(drain_remaining_buffered(make(5), vec![2, 3], 6));
        assert!(matches!(too_big, Err(Failure::TooLarge)));
    }

    #[test]
    fn encodes_collected_and_stream_outcomes() {
        let ok = encode_collected(Ok(ParsedResponse {
            status: 201,
            headers: vec![("x-a".into(), "b".into())],
            body: b"hi".to_vec(),
        }));
        assert!(matches!(ok, Wire::Tuple(_)));
        assert_eq!(
            encode_collected(Err(Failure::TooLarge)),
            Wire::Tuple(vec![Wire::atom("error"), Wire::atom("response_too_large")])
        );
        assert!(matches!(
            encode_collected(Err(Failure::NoResponse)),
            Wire::Tuple(_)
        ));
        assert!(matches!(
            encode_collected(Err(Failure::Guest(ErrorCode::HttpProtocolError))),
            Wire::Tuple(_)
        ));
        assert!(matches!(
            encode_collected(Err(Failure::BodyError("broken".into()))),
            Wire::Tuple(_)
        ));
        assert_eq!(
            encode_stream_end(StreamEnd::Done, Cpu::Epoch),
            Wire::Tuple(vec![Wire::atom("ok"), Wire::atom("streamed")])
        );
        assert_eq!(
            encode_stream_end(StreamEnd::Cancelled, Cpu::Epoch),
            Wire::Tuple(vec![Wire::atom("ok"), Wire::atom("cancelled")])
        );
        assert_eq!(
            encode_stream_end(StreamEnd::TooLarge, Cpu::Epoch),
            Wire::Tuple(vec![Wire::atom("error"), Wire::atom("response_too_large")])
        );
        assert!(matches!(
            encode_stream_end(StreamEnd::GuestError("boom".into()), Cpu::Epoch),
            Wire::Tuple(_)
        ));
    }
}
