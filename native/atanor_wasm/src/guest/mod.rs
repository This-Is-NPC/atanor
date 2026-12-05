//! One guest call: a fresh store and instance, limits, the incoming request
//! and the collected response.

mod http;
mod limits;
mod route_key;
mod sockets;
mod stream;
mod tcp;

use std::sync::atomic::AtomicU8;
use std::sync::atomic::Ordering::{AcqRel, Acquire, Relaxed};
use std::sync::Arc;
use std::time::{Duration, Instant};

use rustler::{Encoder, LocalPid, OwnedEnv, Resource, ResourceArc};
use wasmtime::component::ResourceTable;
use wasmtime::{Engine, Store, UpdateDeadline};
use wasmtime_wasi::p2::pipe::MemoryOutputPipe;
use wasmtime_wasi::{WasiCtx, WasiCtxView, WasiView};
use wasmtime_wasi_http::{WasiHttpCtx, WasiHttpCtxView, WasiHttpView};

use crate::admission::Slot;
use crate::component::{JobHandlerPre, Prepared};
use crate::engine::{self, Cpu, Runtime};
use crate::handlers::job_v2::exports::atanor::worker::job_handler::JobError;
use crate::host::{string, Link, TargetPid};
use crate::stats;
use crate::wire::Wire;

pub use http::ReqData;
pub use limits::{CpuMeter, LimitHit, Limits};
pub use route_key::RouteKeyRequest;
pub use sockets::{Incoming, SocketRequest};
pub use stream::StreamControl;
pub use tcp::{TcpCloseReason, TcpConnectInfo};

use http::Hooks;
use limits::{
    classify, elapsed_ns, error, http_ctx, limit, resource_table, usize_limit, Limiter, Timing,
};
use sockets::HandlerOutcome;

mod atoms {
    rustler::atoms! { atanor_wasm, done }
}

/// What a job asks of the guest.
pub enum Call {
    Http(ReqData),
    Alarm {
        namespace: String,
        key: String,
        payload: Vec<u8>,
    },
    Job {
        namespace: String,
        key: String,
        id: String,
        idempotency_key: String,
        kind: String,
        payload: Vec<u8>,
        attempt: u32,
    },
    Open {
        socket: String,
        request: SocketRequest,
    },
    Message {
        socket: String,
        message: Incoming,
    },
    Close {
        socket: String,
    },
    Local {
        socket: String,
        frame: Incoming,
    },
    RouteKey(RouteKeyRequest),
    TcpConnect(TcpConnectInfo),
    TcpChunk {
        connection_id: String,
        data: Vec<u8>,
        state: Vec<u8>,
    },
    TcpClose {
        connection_id: String,
        state: Vec<u8>,
        reason: TcpCloseReason,
    },
}

impl Call {
    /// Reads the call as Elixir sends it: `{:http, method, scheme, authority,
    /// path_query, headers, body}`, `{:alarm, namespace, key, payload}`,
    /// `{:job, namespace, key, id, idempotency_key, kind, payload, attempt}`,
    /// `{:ws_open, socket, method, path, query, headers}`,
    /// `{:ws_message, socket, :text | :binary | :cell, data}`,
    /// `{:ws_local, socket, :text | :binary, data}` or `{:ws_close, socket}`.
    pub fn parse(wire: Wire) -> Option<Call> {
        let Wire::Tuple(items) = wire else {
            return None;
        };
        let mut it = items.into_iter();
        let Some(Wire::Atom(kind)) = it.next() else {
            return None;
        };
        let it = &mut it;
        match kind.as_str() {
            "http" => http::parse_http(it),
            "alarm" => parse_alarm(it),
            "job" => parse_job(it),
            "ws_open" => sockets::parse_ws_open(it),
            "ws_message" => sockets::parse_ws_message(it),
            "ws_local" => sockets::parse_ws_local(it),
            "ws_close" => sockets::parse_ws_close(it),
            "route_key" => route_key::parse_route_key(it),
            "tcp_connect" => tcp::parse_tcp_connect(it),
            "tcp_chunk" => tcp::parse_tcp_chunk(it),
            "tcp_close" => tcp::parse_tcp_close(it),
            _ => None,
        }
    }
}

fn parse_alarm(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    Some(Call::Alarm {
        namespace: text(it)?,
        key: text(it)?,
        payload: bin(it)?,
    })
}

fn parse_job(it: &mut std::vec::IntoIter<Wire>) -> Option<Call> {
    let namespace = text(it)?;
    let key = text(it)?;
    let id = text(it)?;
    let idempotency_key = text(it)?;
    let kind = text(it)?;
    let payload = bin(it)?;
    let attempt = match it.next()? {
        Wire::Int(n) => u32::try_from(n).ok()?,
        _ => return None,
    };
    Some(Call::Job {
        namespace,
        key,
        id,
        idempotency_key,
        kind,
        payload,
        attempt,
    })
}

pub(super) fn text(it: &mut std::vec::IntoIter<Wire>) -> Option<String> {
    Some(string(it.next()?))
}

pub(super) fn bin(it: &mut std::vec::IntoIter<Wire>) -> Option<Vec<u8>> {
    match it.next()? {
        Wire::Bin(b) => Some(b),
        _ => None,
    }
}

/// The right to start a queued call, which the thread that takes it and the caller that gives up
/// contest: whoever moves it out of `QUEUED` first wins, so a call either runs or never does.
pub struct Ticket(AtomicU8);

const QUEUED: u8 = 0;
const STARTED: u8 = 1;
const WITHDRAWN: u8 = 2;

#[rustler::resource_impl]
impl Resource for Ticket {}

impl Ticket {
    pub fn new() -> Self {
        Ticket(AtomicU8::new(QUEUED))
    }

    /// Called by the thread that takes the call: false when the caller withdrew it.
    pub fn start(&self) -> bool {
        self.0
            .compare_exchange(QUEUED, STARTED, AcqRel, Acquire)
            .is_ok()
    }

    /// Called by the caller: true when the call had not started and now never will.
    pub fn withdraw(&self) -> bool {
        self.0
            .compare_exchange(QUEUED, WITHDRAWN, AcqRel, Acquire)
            .is_ok()
    }
}

pub struct Job {
    pub pre: ResourceArc<Prepared>,
    pub call: Call,
    pub limits: Limits,
    pub target: TargetPid,
    pub tag: u64,
    pub queued_at: Instant,
    pub ticket: ResourceArc<Ticket>,
    /// Taken when a pool thread starts the call, held until it is over; counts against its worker's `worker_calls` while the guest does not wait.
    pub slot: Option<Slot>,
}

pub struct State {
    wasi: WasiCtx,
    table: ResourceTable,
    http: WasiHttpCtx,
    hooks: Hooks,
    pub(super) limiter: Limiter,
    pub link: Link,
}

impl WasiView for State {
    fn ctx(&mut self) -> WasiCtxView<'_> {
        WasiCtxView {
            ctx: &mut self.wasi,
            table: &mut self.table,
        }
    }
}

impl WasiHttpView for State {
    fn http(&mut self) -> WasiHttpCtxView<'_> {
        WasiHttpCtxView {
            ctx: &mut self.http,
            table: &mut self.table,
            hooks: &mut self.hooks,
        }
    }
}

/// Runs a job and sends the result to the process that submitted it.
pub async fn run(mut job: Job, meter: Arc<CpuMeter>) {
    if !job.ticket.start() {
        // The caller gave up while the call was queued and has its answer: nothing to run or to report.
        stats::bump(&stats::REJECTED);
        drop(job.slot.take());
        return;
    }
    let Some(runtime) = engine::runtime() else {
        drop(job.slot.take());
        let pid = job.target.get();
        report_panic(&pid, job.tag);
        return;
    };
    let started = tokio::time::Instant::now();
    let mut timing = Timing::default();
    let mut stderr = Vec::new();

    stats::bump(&stats::CALLS);
    let result = if job.queued_at.elapsed() > Duration::from_millis(job.limits.queue_wait_ms) {
        stats::bump(&stats::REJECTED);
        Wire::Tuple(vec![Wire::atom("error"), Wire::atom("overloaded")])
    } else {
        stats::LIVE_INSTANCES.fetch_add(1, Relaxed);
        let result = execute(runtime, &job, started, &meter, &mut timing, &mut stderr).await;
        stats::LIVE_INSTANCES.fetch_sub(1, Relaxed);
        stats::add(&stats::INSTANTIATE_NS, timing.instantiate_ns);
        stats::add(&stats::CALL_NS, timing.run_ns);
        stats::add(&stats::MEMORY_PEAK_TOTAL, timing.memory_bytes);
        result
    };

    // Free the slot first: a caller that sees the result may call again at once.
    drop(job.slot.take());
    let pid = job.target.get();
    report(&pid, job.tag, result, Wire::Bin(stderr), timing.to_wire());
}

/// Sends the end of a call to the process that submitted it.
fn report(pid: &LocalPid, tag: u64, result: Wire, stderr: Wire, timing: Wire) {
    let _ = OwnedEnv::new().send_and_clear(pid, |env| {
        (
            atoms::atanor_wasm(),
            tag,
            atoms::done(),
            result,
            stderr,
            timing,
        )
            .encode(env)
    });
}

/// Ends a call whose run panicked.
pub fn report_panic(pid: &LocalPid, tag: u64) {
    report(
        pid,
        tag,
        error("guest", Wire::text("the host panicked")),
        Wire::Bin(Vec::new()),
        Wire::Nil,
    );
}

fn build_store(
    engine: &Engine,
    cpu: Cpu,
    limits: &Limits,
    link: Link,
    stderr: MemoryOutputPipe,
    wall_deadline: Instant,
    meter: Arc<CpuMeter>,
) -> Store<State> {
    let mut store = Store::new(
        engine,
        State {
            wasi: WasiCtx::builder().stderr(stderr).build(),
            table: resource_table(usize_limit(limits.max_resources)),
            http: http_ctx(usize_limit(limits.max_field_bytes)),
            hooks: Hooks {
                link: link.clone(),
                max_body: usize_limit(limits.max_response_bytes),
            },
            limiter: Limiter::new(
                usize_limit(limits.memory_bytes),
                usize_limit(limits.table_elements),
            ),
            link,
        },
    );
    store.limiter(|s| &mut s.limiter);
    store.set_epoch_deadline(1);

    let cpu_limit = Duration::from_millis(limits.cpu_ms);
    store.epoch_deadline_callback(move |_| {
        if Instant::now() >= wall_deadline {
            return Err(wasmtime::Error::new(LimitHit::Timeout));
        }
        if cpu == Cpu::Epoch && meter.elapsed() >= cpu_limit {
            return Err(wasmtime::Error::new(LimitHit::Cpu));
        }
        meter.mark_yielded();
        Ok(UpdateDeadline::Yield(1))
    });
    if cpu == Cpu::Fuel {
        let _ = store.set_fuel(limits.fuel);
    }
    store
}

async fn execute(
    runtime: &Runtime,
    job: &Job,
    started: tokio::time::Instant,
    meter: &Arc<CpuMeter>,
    timing: &mut Timing,
    stderr_out: &mut Vec<u8>,
) -> Wire {
    let limits = &job.limits;
    let deadline = started + Duration::from_millis(limits.timeout_ms);
    let wall_deadline = Instant::now() + Duration::from_millis(limits.timeout_ms);
    let link = Link {
        pid: job.target.clone(),
        tag: job.tag,
        deadline,
        empty_grants: matches!(job.call, Call::RouteKey(_)),
    };
    let stderr = MemoryOutputPipe::new(usize_limit(limits.stderr_bytes));
    let store = build_store(
        &runtime.engine,
        runtime.cpu,
        limits,
        link,
        stderr.clone(),
        wall_deadline,
        meter.clone(),
    );

    let outcome = tokio::time::timeout_at(deadline, async {
        match &job.call {
            Call::Http(req) => http::serve(job, req, store, runtime.cpu, meter, timing).await,
            _ => handler(job, store, runtime.cpu, meter, timing).await,
        }
    })
    .await;

    *stderr_out = stderr.contents().to_vec();
    match outcome {
        Ok(wire) => wire,
        Err(_) => limit(LimitHit::Timeout),
    }
}

/// Calls the alarm, job, local socket, or socket handler the component exports.
async fn handler(
    job: &Job,
    mut store: Store<State>,
    cpu: Cpu,
    meter: &CpuMeter,
    timing: &mut Timing,
) -> Wire {
    let outcome = match &job.call {
        Call::Alarm {
            namespace,
            key,
            payload,
        } => run_alarm(job, &mut store, namespace, key, payload, cpu, timing).await,
        Call::Job { .. } => run_job(job, &mut store, cpu, timing).await,
        Call::Local { socket, frame } => {
            sockets::run_local(job, &mut store, socket, frame, cpu, timing).await
        }
        Call::Open { .. } | Call::Message { .. } | Call::Close { .. } => {
            sockets::run_socket(job, &mut store, &job.call, cpu, timing).await
        }
        Call::RouteKey(req) => route_key::run_route_key(job, &mut store, req, cpu, timing).await,
        Call::TcpConnect(_) | Call::TcpChunk { .. } | Call::TcpClose { .. } => {
            tcp::run_tcp(job, &mut store, &job.call, cpu, timing).await
        }
        Call::Http(_) => Err(error("guest", Wire::text("unexpected http call"))),
    };

    let (run0, result) = match outcome {
        Ok(ok) => ok,
        Err(wire) => return wire,
    };
    timing.finish(&store, cpu, &job.limits, run0, meter);

    match result {
        Ok(Ok(wire)) => {
            stats::bump(&stats::CALLS_OK);
            Wire::Tuple(vec![Wire::atom("ok"), wire])
        }
        Ok(Err(message)) => error("guest", Wire::text(message)),
        Err(e) => classify(&e, cpu),
    }
}

async fn run_alarm(
    job: &Job,
    store: &mut Store<State>,
    namespace: &str,
    key: &str,
    payload: &[u8],
    cpu: Cpu,
    timing: &mut Timing,
) -> HandlerOutcome {
    let Some(pre) = &job.pre.alarm else {
        return Err(error("guest", Wire::text("no alarm handler")));
    };
    let t0 = Instant::now();
    let guest = pre
        .instantiate_async(&mut *store)
        .await
        .map_err(|e| classify(&e, cpu))?;
    timing.instantiate_ns = elapsed_ns(t0);
    let run0 = Instant::now();
    let res = guest
        .atanor_worker_alarm_handler()
        .call_handle_alarm(store, namespace, key, payload)
        .await
        .map(|r| r.map(|()| Wire::Nil));
    Ok((run0, res))
}

async fn run_job(
    job: &Job,
    store: &mut Store<State>,
    cpu: Cpu,
    timing: &mut Timing,
) -> HandlerOutcome {
    let Some(pre) = &job.pre.job else {
        return Err(error("guest", Wire::text("no job handler")));
    };
    match pre {
        JobHandlerPre::V01(pre) => run_job_v1(pre, &job.call, store, cpu, timing).await,
        JobHandlerPre::V02(pre) => run_job_v2(pre, &job.call, store, cpu, timing).await,
    }
}

async fn run_job_v1(
    pre: &crate::handlers::job::JobGuestPre<State>,
    call: &Call,
    store: &mut Store<State>,
    cpu: Cpu,
    timing: &mut Timing,
) -> HandlerOutcome {
    let Call::Job {
        namespace,
        key,
        id,
        idempotency_key,
        kind,
        payload,
        attempt,
    } = call
    else {
        return Err(error("guest", Wire::text("not a job call")));
    };
    let t0 = Instant::now();
    let guest = pre
        .instantiate_async(&mut *store)
        .await
        .map_err(|e| classify(&e, cpu))?;
    timing.instantiate_ns = elapsed_ns(t0);
    let run0 = Instant::now();
    let res = guest
        .atanor_worker_job_handler()
        .call_handle_job(
            store,
            namespace,
            key,
            id,
            idempotency_key,
            kind,
            payload,
            *attempt,
        )
        .await
        .map(|r| r.map(|()| Wire::Nil));
    Ok((run0, res))
}

async fn run_job_v2(
    pre: &crate::handlers::job_v2::JobV2GuestPre<State>,
    call: &Call,
    store: &mut Store<State>,
    cpu: Cpu,
    timing: &mut Timing,
) -> HandlerOutcome {
    let Call::Job {
        namespace,
        key,
        id,
        idempotency_key,
        kind,
        payload,
        attempt,
    } = call
    else {
        return Err(error("guest", Wire::text("not a job call")));
    };
    let t0 = Instant::now();
    let guest = pre
        .instantiate_async(&mut *store)
        .await
        .map_err(|e| classify(&e, cpu))?;
    timing.instantiate_ns = elapsed_ns(t0);
    let run0 = Instant::now();
    let res = guest
        .atanor_worker_job_handler()
        .call_handle_job(
            store,
            namespace,
            key,
            id,
            idempotency_key,
            kind,
            payload,
            *attempt,
        )
        .await
        .map(encode_job_v2_result);
    Ok((run0, res))
}

fn encode_job_v2_result(result: Result<(), JobError>) -> Result<Wire, String> {
    Ok(match result {
        Ok(()) => Wire::Nil,
        Err(JobError::App(msg)) => Wire::Tuple(vec![Wire::atom("app_error"), Wire::text(msg)]),
        Err(JobError::Infra(msg)) => Wire::Tuple(vec![Wire::atom("infra_error"), Wire::text(msg)]),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_queued_call_runs_or_is_withdrawn_never_both() {
        let withdrawn = Ticket::new();
        assert!(withdrawn.withdraw());
        assert!(!withdrawn.start());
        assert!(!withdrawn.withdraw());

        let started = Ticket::new();
        assert!(started.start());
        assert!(!started.withdraw());
        assert!(!started.start());
    }

    #[test]
    fn call_parse_rejects_malformed_and_overflow_wire_inputs() {
        assert!(Call::parse(Wire::Nil).is_none());
        assert!(Call::parse(Wire::Tuple(vec![])).is_none());
        assert!(Call::parse(Wire::Tuple(vec![Wire::atom("unknown")])).is_none());

        // Negative or >u32::MAX job attempt is rejected cleanly.
        let bad_job = |attempt: i64| {
            Wire::Tuple(vec![
                Wire::atom("job"),
                Wire::text("ns"),
                Wire::text("k"),
                Wire::text("id"),
                Wire::text("idem"),
                Wire::text("kind"),
                Wire::Bin(vec![]),
                Wire::Int(attempt),
            ])
        };
        assert!(Call::parse(bad_job(-1)).is_none());
        assert!(Call::parse(bad_job(i64::from(u32::MAX) + 1)).is_none());
        assert!(Call::parse(bad_job(1)).is_some());

        // Invalid UTF-8 text websocket frame is rejected cleanly.
        let bad_utf8 = Wire::Tuple(vec![
            Wire::atom("ws_message"),
            Wire::text("sock"),
            Wire::atom("text"),
            Wire::Bin(vec![0xff, 0xfe]),
        ]);
        assert!(Call::parse(bad_utf8).is_none());
    }
}
