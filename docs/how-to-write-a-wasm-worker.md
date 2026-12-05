# How to write a WASM worker

**The question:** How do I write a worker as a WebAssembly component, give it
a cell, and run it on a local node?

This guide stands alone. It builds a small guest in Rust, runs it on a node
and calls it. For the native kind, see
[how-to-write-a-native-worker.md](how-to-write-a-native-worker.md); deploying
works the same way ([how-to-deploy-a-worker.md](how-to-deploy-a-worker.md)).

A WASM worker is a WebAssembly component that exports
`wasi:http/incoming-handler`. In Rust, use the in-repo `atanor-sdk` crate
(`sdk/rust/atanor-sdk`), which generates bindings directly from Atanor's
canonical WIT `0.2.0` interfaces (`wit/` and `wit/v0.2/`) with no copied `.wit`
files and no boilerplate WASI plumbing.

## Prerequisites

- Rust with the `wasm32-wasip2` target: `rustup target add wasm32-wasip2`.
- A node to run it on. Step 4 uses the [local node guide](how-to-run-a-node-locally.md),
  which needs Docker.

## Steps

1. Write the guest. This one answers every request with its path. Put it in a
   project directory, `hello/guest/`. `guest/Cargo.toml` sets
   `crate-type = ["cdylib"]` and depends on `atanor-sdk` with no extra features
   (matching a worker with no grants):

   ```toml
   [package]
   name = "hello-guest"
   version = "0.1.0"
   edition = "2021"

   [lib]
   crate-type = ["cdylib"]

   [dependencies]
   atanor-sdk = { path = "../../../sdk/rust/atanor-sdk", default-features = false }
   ```

   The source is `guest/src/lib.rs`:

   ```rust
   use atanor_sdk::{export_http, HttpHandler, Request, Response};

   struct Hello;

   impl HttpHandler for Hello {
       fn handle(request: Request) -> Response {
           let target = if request.query().is_empty() {
               request.path().to_string()
           } else {
               format!("{}?{}", request.path(), request.query())
           };
           Response::ok(format!("hello from wasm, you asked for {target}\n"))
       }
   }

   export_http!(Hello);
   ```

2. Build it and put the component next to the manifest, in `hello/`:

   ```sh
   cd hello/guest
   cargo build --release --target wasm32-wasip2
   cp target/wasm32-wasip2/release/hello_guest.wasm ../hello.wasm
   cd ..
   ```

   The result is `hello/hello.wasm`.

3. Write `hello/atanor.json`. `kind` is `wasm` and `component` is the file name of
   the component in the project directory. A package carries the file; the
   manifest has no `module`.

   ```json
   {
     "manifest_version": 1,
     "name": "hello",
     "kind": "wasm",
     "component": "hello.wasm",
     "routes": [{"http": {"host": "localhost", "path": "/hello"}}]
   }
   ```

4. Run a node and deploy the directory. Set `IMAGE` as in step 1 of the
   [local node guide](how-to-run-a-node-locally.md), then follow its steps 2 to 5
   with your `hello` directory in place of its `atanor-hello`. That guide starts the node from the release
   image, stores the package in a local S3 bucket and deploys it with the
   `atanor` command in the image. The node answers on port 4000 with the route
   of `atanor.json`.

5. Call it. The output is the body your guest writes:

   ```text
   $ curl -i 'http://localhost:4000/hello/world?x=1'
   HTTP/1.1 200 OK
   content-length: 48
   content-type: text/plain

   hello from wasm, you asked for /hello/world?x=1
   ```

## Feature flags and grant minimality

Atanor checks every component's imports and exports against its `atanor.json`
grants when activating a deployment. Importing an ungranted interface fails
with `{:not_granted, {:import, name}}`, and granting a handler binding without
exporting it fails with `{:missing_export, name}`.

`atanor-sdk` keeps imports minimal through Cargo features and per-handler
export macros. Enable only the features your manifest grants:

| Cargo feature | WIT interface(s) | Export macro | Manifest grant |
| --- | --- | --- | --- |
| *(always on)* | `wasi:http/incoming-handler` | `export_http!` or `export_http_stream!` | `routes` |
| `json` *(default)* | *(none; `serde_json` helpers)* | — | — |
| `sql` | `atanor:cell/sql@0.2.0` | — | `bindings.cells` |
| `feed` *(implies `sql`)* | `atanor:cell/feed@0.2.0` | — | `bindings.feed: true` + `bindings.cells` |
| `jobs` *(implies `sql`)* | `atanor:cell/jobs@0.1.0`, `atanor:worker/job-handler@0.2.0` | `export_job!` | `bindings.jobs: true` + `bindings.cells` |
| `alarms` | `atanor:cell/alarms@0.1.0`, `atanor:worker/alarm-handler@0.1.0` | `export_alarm!` | `bindings.alarms: true` + `bindings.cells` |
| `sockets` | `atanor:cell/sockets@0.1.0`, `atanor:worker/socket-handler@0.1.0`, optional `atanor:worker/socket-local@0.1.0` | `export_socket!`, optional `export_socket_local!` | `bindings.sockets: true` + `bindings.cells` |
| `secrets` | `atanor:config/secrets@0.1.0` | — | `bindings.secrets` |
| `call` | `atanor:worker/call@0.1.0` | — | `bindings.workers` |
| `outbound` | `wasi:http/outgoing-handler` | — | `http.allow` |
| `route-key` | `atanor:worker/route-key@0.2.0` | `export_route_key!` | `route_key: "wasm"` |
| `tcp` | `atanor:worker/tcp-handler@0.2.0` | `export_tcp!` | `routes: [{"tcp": ...}]` + node `wasm.tcp: true` |

With the default `json` feature enabled, `Request::json::<T>()` deserializes a
JSON request body and `Response::json(status, &value)` serializes a JSON
response. Use `default-features = false` for minimal workers that do not need
`serde_json` (as in [examples/hello-wasm](../examples/hello-wasm) and
[examples/load-plain](../examples/load-plain)).

## Stream HTTP responses and SSE

To stream chunks incrementally or serve Server-Sent Events (`text/event-stream`),
implement `HttpStreamHandler` and export it with `export_http_stream!`. One
worker can handle both buffered routes (`response.send(...)`) and streaming
routes (`response.start(...)` or `response.start_sse()`):

```rust
use atanor_sdk::{export_http_stream, HttpStreamHandler, Request, Response, ResponseStream, SseEvent};

struct Streamer;

impl HttpStreamHandler for Streamer {
    fn handle(request: Request, response: ResponseStream) {
        match request.path() {
            "/events" => {
                let Ok(mut sse) = response.start_sse() else { return };
                for i in 1..=3 {
                    let event = SseEvent::data(format!("event-{i}"))
                        .id(i.to_string())
                        .event("tick");
                    if sse.send(&event).is_err() {
                        return;
                    }
                }
                let _ = sse.finish();
            }
            _ => {
                let _ = response.send(Response::ok("buffered reply"));
            }
        }
    }
}

export_http_stream!(Streamer);
```

`StreamWriter` splits writes into WASI-compliant 4 KiB chunks and closes the
underlying stream before finishing the `OutgoingBody`.

## Use bindings

A component uses a cell, the change feed, a secret, another worker or outbound
HTTP by enabling the matching `atanor-sdk` feature and granting it in
`atanor.json`.

1. Enable `sql` in `guest/Cargo.toml`:

   ```toml
   [dependencies]
   atanor-sdk = { path = "../../../sdk/rust/atanor-sdk", features = ["sql"] }
   ```

2. Call it. A cell is addressed by `(namespace, key)` via `Cell::new`:

   ```rust
   use atanor_sdk::{Cell, Statement, Value};

   let cell = Cell::new("notes", "alice");
   cell.execute("INSERT INTO notes (body) VALUES (?)", &[Value::from("hi")])?;
   let rows = cell.query("SELECT body FROM notes", &[])?;
   let strong = cell.query_strong("SELECT body FROM notes", &[])?;
   let bounded = cell.query_bounded("SELECT body FROM notes", &[], 5_000)?;
   ```

   Each `sql` string is one statement: a second statement after it fails with
   `failed("multiple_statements: ...")` and nothing runs. The host holds the
   transaction, so `BEGIN`, `COMMIT`, `END` and `ROLLBACK` fail with
   `failed("not_authorized: ...")`.
   `cell.batch(&[Statement::sql(...), ...])` runs several statements in one
   transaction. The results of all its statements together may not pass the
   node's `wasm.max_batch_bytes` (64 MiB by default): past it the batch is
   rolled back and fails with `failed("batch_too_large: ...")`.
   For a namespace that declares `partitions`, `cell.partition(partition_key)`
   returns the physical `Cell` to query
   ([how-to-partition-a-cell.md](how-to-partition-a-cell.md)).
   `query_strong` verifies the cell lease (`verify_lease: true`), seeing every
   acknowledged write including right after a takeover; `query_bounded` accepts
   data up to `max_lag_ms` old and may be answered by a local replica
   ([how-to-read-from-replicas.md](how-to-read-from-replicas.md)).
   `SqlError::http_status()` maps `NotGranted` to `403`, retryable failures
   (`overloaded`, `busy`, `store_unavailable`) to `503`, and other failures to
   `500`.

   With feature `feed` and `"feed": true`, `atanor_sdk::feed::feed_position()`
   and `atanor_sdk::feed::changes(namespace, position, limit)` poll the
   namespace change feed (`atanor:cell/feed@0.2.0`). With feature `secrets`,
   `atanor_sdk::secrets::get("NAME")` reads an operator secret. With feature
   `call`, `atanor_sdk::call::call("other", &CallRequest::get("/"))` invokes
   another worker. With feature `outbound`, `atanor_sdk::outbound::get(url)`
   and `outbound::fetch(&req)` call `wasi:http/outgoing-handler`.
   `sockets::send_to_cell` takes messages up to `wasm.max_cell_message_bytes`
   (1 MiB by default).

3. Grant it in the manifest, with the same names as for a native worker:

   ```json
   "bindings": {"cells": {"notes": {"migrations": [[1, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)"]]}}}
   ```

## Run code at a later time and serve WebSockets

A component receives jobs, alarms and WebSockets by exporting a handler. The
manifest grants the binding and the component exports the matching interface;
activation refuses a mismatch (see Troubleshooting). Each call to a handler
runs in a fresh instance under the limits below, so a handler keeps nothing in
memory between calls: keep state in cells.

**Jobs.** Enable feature `jobs`, set `"jobs": true` in `atanor.json`, enqueue
with `cell.enqueue(&NewJob::new(...))` or `cell.enqueue_batch(&stmts, &job)`,
and export `atanor:worker/job-handler@0.2.0` with `export_job!`:

```rust
use atanor_sdk::{export_job, Job, JobError, JobHandler, Value};

impl JobHandler for Handler {
    fn handle_job(job: Job) -> Result<(), JobError> {
        job.cell()
            .execute(
                "INSERT INTO processed (id, kind) VALUES (?, ?)",
                &[Value::from(job.id), Value::from(job.kind)],
            )
            .map(|_| ())
            .map_err(JobError::from_sql)
    }
}

export_job!(Handler);
```

`JobError::app(...)` consumes one of `max_attempts`; `JobError::infra(...)`
refunds the attempt and retries with infrastructure backoff up to
`infrastructure_timeout_ms`. `JobError::from_sql` classifies retryable SQL
errors (`overloaded`, `busy`, `store_unavailable`) as `Infra` and other SQL
errors as `App`. See [how-to-use-jobs.md](how-to-use-jobs.md) and
[examples/scoreboard](../examples/scoreboard/README.md).

**Alarms.** Enable feature `alarms`, set `"alarms": true`, and grant the cell's
namespace:

```rust
use atanor_sdk::alarms;
use atanor_sdk::{export_alarm, Alarm, AlarmHandler, Value};

// In the HTTP handler: fire in three seconds, with "ping" as the payload.
alarms::set_alarm("hits", "alice", now_ms + 3_000, b"ping")?;

impl AlarmHandler for Handler {
    fn handle_alarm(alarm: Alarm) -> Result<(), String> {
        let body = String::from_utf8_lossy(&alarm.payload).into_owned();
        alarm
            .cell()
            .execute("INSERT INTO fires (payload) VALUES (?)", &[Value::from(body)])
            .map(|_| ())
            .map_err(|_| "cannot write the cell".to_string())
    }
}

export_alarm!(Handler);
```

`Ok(())` finishes the alarm. An `Err`, a trap or a limit is retried with
backoff, so handlers must be safe to repeat
([how-to-use-alarms.md](how-to-use-alarms.md)).

**WebSockets.** Enable feature `sockets`, set `"sockets": true`, grant the
namespace, and export `atanor:worker/socket-handler@0.1.0` with
`export_socket!`; every request with `Upgrade: websocket` on the worker's route
is upgraded:

```rust
use atanor_sdk::sockets;
use atanor_sdk::{export_socket, Incoming, Reply, SocketHandler};

impl SocketHandler for Handler {
    fn on_message(_socket: String, message: Incoming) -> Result<Reply, String> {
        match message {
            Incoming::Text(t) if t == "join" => {
                sockets::attach("rooms", "lobby").map_err(|_| "cannot attach".to_string())?;
                Ok(Reply::text("joined"))
            }
            Incoming::Text(t) => {
                sockets::send_to_cell("rooms", "lobby", t.as_bytes())
                    .map_err(|_| "cannot send".to_string())?;
                Ok(Reply::empty())
            }
            // A message sent to a cell the socket is attached to.
            Incoming::Cell(bytes) => {
                Ok(Reply::text(String::from_utf8_lossy(&bytes).into_owned()))
            }
            Incoming::Binary(_) => Ok(Reply::empty()),
        }
    }
}

export_socket!(Handler);
```

Override `on_open` to return `Upgrade::Reject(response.into())` when refusing
an upgrade; `on_open` runs before the socket exists, so attach in `on_message`.
An error from `on_message` closes the socket with code 1011;
`Reply::text("bye").close()` closes it with 1000 after sending the frames.
See [how-to-use-websockets.md](how-to-use-websockets.md) for the limits and
the delivery rules. For ephemeral messages (cursors, presence), `sockets` also
provides `join_channel`, `leave_channel`, `publish` and `channel_members`, and
`export_socket_local!` optionally exports `atanor:worker/socket-local@0.1.0`
to handle client frames on the node holding the socket without calling the cell
owner ([how-to-share-ephemeral-messages.md](how-to-share-ephemeral-messages.md)).

## Route keys and opt-in TCP

**WASM route keys.** Enable feature `route-key`, set `"route_key": "wasm"` (or
`{"wasm": true, ...}`) in `atanor.json`, and export `atanor:worker/route-key@0.2.0`
with `export_route_key!`. The callback runs on ingress with an empty grant set
and tight CPU/timeout limits:

```rust
use atanor_sdk::{export_route_key, CellRoute, RouteKeyHandler, RouteRequest};

impl RouteKeyHandler for Handler {
    fn route_key(request: RouteRequest) -> Option<CellRoute> {
        let segments = request.path_segments();
        let room = *segments.get(1)?;
        if request.method == "GET" {
            Some(CellRoute::bounded("rooms", room, 5_000))
        } else {
            Some(CellRoute::strong("rooms", room))
        }
    }
}

export_route_key!(Handler);
```

**Opt-in stateless TCP.** Enable feature `tcp`, claim a ThousandIsland listener
route in `atanor.json` (`{"tcp": {"listener": "echo"}}`), enable `wasm: [tcp: true]`
(`ATANOR_WASM_TCP=true`) on the node, and export `atanor:worker/tcp-handler@0.2.0`
with `export_tcp!`:

```rust
use atanor_sdk::{export_tcp, Action, ConnectInfo, TcpHandler};

impl TcpHandler for Handler {
    fn on_connect(_info: ConnectInfo) -> Result<Action, String> {
        Ok(Action::keep_open(b"READY\r\n", Vec::new()))
    }

    fn on_chunk(_id: String, data: Vec<u8>, state: Vec<u8>) -> Result<Action, String> {
        if data.starts_with(b"QUIT") {
            return Ok(Action::close(b"BYE\r\n"));
        }
        Ok(Action::keep_open(data, state))
    }
}

export_tcp!(Handler);
```

See [how-to-serve-tcp.md](how-to-serve-tcp.md#serve-tcp-from-a-wasm-worker-opt-in)
for TLS, STARTTLS, `state` byte limits and listener setup.

## Raw WIT contract

Workers written in other languages (or using `wit-bindgen` directly) bind to
the canonical WIT files in
[wit/](https://github.com/This-Is-NPC/atanor/tree/master/wit) and
[wit/v0.2/](https://github.com/This-Is-NPC/atanor/tree/master/wit/v0.2)
alongside `wasi:http/proxy@0.2.12`:

- Imports: `atanor:cell/sql@0.2.0` (and `@0.1.0`), `atanor:cell/feed@0.2.0`,
  `atanor:cell/jobs@0.1.0`, `atanor:cell/alarms@0.1.0`,
  `atanor:cell/sockets@0.1.0`, `atanor:config/secrets@0.1.0`,
  `atanor:worker/call@0.1.0`, and `wasi:http/outgoing-handler`.
- Exports: `wasi:http/incoming-handler`, `atanor:worker/job-handler@0.2.0`
  (and `@0.1.0`), `atanor:worker/alarm-handler@0.1.0`,
  `atanor:worker/socket-handler@0.1.0`, `atanor:worker/socket-local@0.1.0`,
  `atanor:worker/route-key@0.2.0`, and `atanor:worker/tcp-handler@0.2.0`.

## Limits

Limits (design §9): `limits.timeout_ms` (default 30,000; at most the node's
`max_timeout_ms`, 120,000 by default), `limits.memory_bytes` (default 64 MiB for
all the memories of a call together; at most `max_memory_bytes`, 512 MiB by
default), `limits.fuel` (fuel mode only; at most `max_fuel`) and `limits.cpu_ms`
(CPU time; at most the node's limit, 5000 ms by default). A larger value is
lowered to the node's ceiling. A call also holds at most `max_resources` (4,096)
host resources, and each `wasi:http` field set at most `max_field_bytes` (16,384)
bytes. An outbound HTTP request ends with the call's deadline, and its response
is read up to `calls.fetch_max_bytes` (8,000,000). A guest that exceeds one is stopped and the client gets 504
(timeout) or 500 (`limit_exceeded`). A node that is out of guest threads
or calls in flight answers 503. The same limits apply to each alarm, job, TCP
and WebSocket call: a handler that exceeds one fails its alarm or job attempt,
or closes the socket.

The node keeps pre-mapped slots for the guests' memories and tables (the
`pooling` engine setting, `true` by default, see
[configuration.md](configuration.md#wasm-engine)), so a call does not map
its memory each time (design §14.9). The pool holds, per thread, a store of at
most 8 instances, 8 memories and 16 tables. Each memory slot reserves address
space up to `max_memory_bytes` (at most 4 GiB). The address space reserved
grows with `max_calls` (4 per thread by default), `max_waiting` (derived from
the memory, see `waiting_bytes`, 2 MiB by default) and `max_nested_calls` (1
per thread by default); lower them to reserve less. On a host that limits
address space (`ulimit -v`, `vm.overcommit_memory=2`) set `pooling: false`. A
component with more than 8 memories or 16 tables, or a table larger than
`table_elements`, does not instantiate in either mode. For what one cell costs
in memory, see [cell-cost.md](cell-cost.md).

## Troubleshooting

- **The worker is not applied and the log says `{:not_granted, {:import,
  "atanor:cell/sql@0.2.0"}}`.** The component imports an interface the
  manifest does not grant. Add the binding, or remove the `atanor-sdk` feature
  and call. The same applies to `wasi:http/outgoing-handler` without
  `http.allow` and `atanor:cell/feed@0.2.0` without `bindings.feed`.
- **`{:missing_export, "atanor:worker/alarm-handler@0.1.0"}`** (or
  `socket-handler`, `job-handler`, `route-key`, `tcp-handler`). The manifest
  grants the binding but the component does not export the handler. Invoke the
  matching `export_*!` macro, or remove the grant.
- **`:wasm_tcp_disabled`** or **`{:unsupported_for_wasm, :ranch}`.** WASM TCP
  listeners require `wasm: [tcp: true]` (`ATANOR_WASM_TCP=true`) on the node
  and use ThousandIsland with `atanor:worker/tcp-handler@0.2.0`; Ranch
  listeners are native-only ([how-to-serve-tcp.md](how-to-serve-tcp.md#serve-tcp-from-a-wasm-worker-opt-in)).
- **`{:unsupported_import, name}`.** The component imports an interface this
  node does not provide, such as an `atanor` interface of another version.
- **`{:invalid_component, message}`.** The file is not a component (a core
  module, for example, built for `wasm32-wasi` or `wasm32-unknown-unknown`).
  Build for `wasm32-wasip2`.
- **A cell call fails with `failed("statement_timeout: ...")`,
  `result_too_large`, `bad_params`, `overloaded` or `busy`.** The code starts the
  message of the `failed` case. The first three are about the statement (it ran
  past `statement_timeout_ms`, returned too many rows or bytes, or got the wrong
  parameters): narrow it. `overloaded` and `busy` mean the call did not run;
  retry after a moment. If the guest then answers 5xx, the client gets 503
  `overloaded` with `Retry-After`. The limits and their defaults are in
  [design §4.3](design.md#43-limits-on-cell-calls-and-their-errors).
- **A cell call fails with `failed("multiple_statements: ...")`,
  `not_authorized` or `nul_in_statement`.** The string held a second
  statement, a `BEGIN`, `COMMIT`, `END` or `ROLLBACK` (the host holds the
  transaction), or a NUL byte. Nothing ran. Send one statement per string; in
  a `batch`, one per `statement`.
- **`batch` fails with `failed("batch_too_large: ...")`.** The results of all
  its statements together passed the node's `wasm.max_batch_bytes` (64 MiB by
  default). The batch was rolled back: nothing was applied. Split it into
  several batches, select fewer rows or columns, or ask the operator to raise
  `wasm: [max_batch_bytes: ...]`
  ([configuration.md](configuration.md#wasm-engine)).
- **`send-to-cell` fails with `failed("message_too_large: ...")`.** The message
  is over `wasm.max_cell_message_bytes` (1 MiB by default) and no socket
  received it. Send less (an id the client can fetch, or a diff), split it into
  several messages, or ask the operator to raise
  `wasm: [max_cell_message_bytes: ...]`. Native workers are not limited.
- **A job call fails with `failed("store_unavailable: ...")` or
  `failed("sync_failed: ...")`.** The first means the store did not answer a
  request of the job's transaction, which was rolled back: nothing ran, retry
  after a moment (a guest that then answers 5xx gets 503 `unavailable` with
  `Retry-After`). The second means the cell stopped on an upload that failed:
  the write may or may not be applied (503 `unknown_outcome`); look at the state
  before repeating a write that is not idempotent.
- **The client gets 500 `internal_error` and the log shows `wasm trap`.** The
  guest panicked or trapped; its stderr, up to `stderr_bytes` (4 KiB by default), is logged just before,
  on one line that starts with `worker NAME (deployment ID) wrote to stderr:`.
  The node escapes control characters in it: a newline is logged as `\n`, the
  escape character as `\x1b`, so a multi-line panic message reads as one line
  and a guest cannot forge a log line or send terminal codes. Printable UTF-8
  stays as written. Do not print request data to stderr from a guest, all the same:
  it ends up in the log.
- **503 `overloaded`.** The queue was full (`worker_queue`), a call between workers found `max_nested_calls` in flight (`nested_calls`), or the call waited for a thread past `queue_wait_ms` or the request's `http.queue_wait_ms` and was taken back (`queue_timeout`, it never ran). A guest that
  waits counts against neither `threads` nor `worker_calls`, up to `max_waiting` waiting guests on the node. The body is `{"error":"overloaded","reason":"worker_queue"}` (`reason` names the gate that refused; for the others see [design §7.1](design.md))
  and the response carries `Retry-After` (`http.retry_after_s`, 1 s by default).
  A worker has at most `worker_calls` busy calls; the others wait in the queue, up to `queue_wait_ms`, and a burst beyond the queue is refused on purpose. Retry after `Retry-After`, or raise `queue`, `worker_calls` and `max_calls`. If the guests mostly wait, raise `max_waiting` and `queue` (or the node's memory: they follow it).
  The node settings are in [configuration.md](configuration.md#wasm-engine).

## Next steps

- [how-to-deploy-a-worker.md](how-to-deploy-a-worker.md) to switch versions and roll back.
- [design.md](design.md) sections 3.2, 4, 9 and 14 for the model and the limits.
- [telemetry.md](telemetry.md) for the events and counters.
