# How to write a native worker

**The question:** How do I write an Elixir worker, give it a cell, and run it
on a local node?

This guide stands alone. It builds a worker in a new Mix project and runs it on
a local node with `mix atanor.dev`. To run a native worker on a daemon, put its
module in a [derived image](how-to-build-a-derived-image.md); a WASM worker needs
none ([how-to-write-a-wasm-worker.md](how-to-write-a-wasm-worker.md)).

## Prerequisites

- Elixir 1.17 or later, with Erlang, and Rust: Atanor compiles its Rust crates
  when Mix builds its dependencies.
- Atanor's Alambique is a required dependency that comes with Atanor; you do
  not declare it.

## Steps

1. Create the project and add Atanor to it. Use the tag of the release you install: the version in
   the [README's Install](../README.md#install), prefixed with `v` (for example `v1.2.3`). Replace
   `v<version>` with it.

   ```sh
   mix new hello
   cd hello
   ```

   ```elixir
   defp deps do
     [
       {:atanor, git: "https://github.com/This-Is-NPC/atanor.git", tag: "v<version>"},
       {:alambique_testkit,
        git: "https://github.com/This-Is-NPC/alambique.git", tag: "<tag>", subdir: "testkit", only: :dev}
     ]
   end
   ```

   `alambique_testkit` is only for the in-memory store of `mix atanor.dev`. It
   must use the same Alambique as Atanor. Run `mix deps.get`, then read the tag
   from `deps/atanor/alambique.ref` and replace `<tag>` with it.

2. Write the worker in `lib/hello/worker.ex`. It implements `Atanor.Worker`; `handle_request/2` gets an
   `Atanor.Request` and the `Atanor.Env`, and returns an `Atanor.Response`.
   The env is the only way to reach cells, secrets, outbound HTTP and other
   workers.

   ```elixir
   defmodule Hello.Worker do
     @behaviour Atanor.Worker
     alias Atanor.{Env, Request, Response}

     @impl true
     def handle_request(%Request{path: "/hello/" <> name}, env) do
       {:ok, _} = Env.execute(env, {"hits", name}, "UPDATE hits SET n = n + 1")
       {:ok, %{rows: [[n]]}} = Env.query(env, {"hits", name}, "SELECT n FROM hits")
       %Response{headers: [{"content-type", "application/json"}], body: Jason.encode!(%{hello: name, greetings: n})}
     end
   end
   ```

   `request.path` and `request.host` are canonical: the host is lower case
   without a trailing dot, and `%61` in the path arrives as `a` (other
   escapes stay, with upper-case hex). A request with a `.` or `..` segment,
   an escaped `/` or a bad escape never reaches the worker
   ([design §7.1](design.md#71-http)). `request.headers` and `request.body`
   are not printed when a request is inspected, so a crash log does not hold
   credentials.

   To serve a Plug (for example Phoenix) implement `plug(env)` instead. It
   returns `{plug_module, opts}`, and the plug finds the env in
   `conn.private[:atanor]`.

   To stream chunked responses or Server-Sent Events (SSE) from
   `handle_request/2`, return `Atanor.Response.stream(status, headers, source)`
   where `source` is an `Enumerable` (such as `Stream.resource/3`) yielding
   iodata chunks:

   ```elixir
   stream =
     Stream.resource(
       fn -> 1 end,
       fn
         n when n > 3 -> {:halt, n}
         n -> {["data: tick #{n}\n\n"], n + 1}
       end,
       fn _ -> :ok end
     )

   Response.stream(200, [{"content-type", "text/event-stream"}], stream)
   ```

   Streaming responses apply backpressure to the producer, run `Stream.resource`'s
   cleanup function when the client disconnects mid-stream, work across cluster
   nodes when bound to a cell via `route_key/2`, and are bounded by
   `http: [stream_max_bytes:, stream_timeout_ms:, stream_idle_timeout_ms:]`.

3. Write `atanor.json` at the project root. `module` is the module name with
   the `Elixir.` prefix. `bindings` lists everything the worker may use: here
   one cell namespace with its migrations. `routes` says which traffic it gets.

   ```json
   {
     "manifest_version": 1,
     "name": "hello",
     "kind": "native",
     "module": "Elixir.Hello.Worker",
     "bindings": {
       "cells": {
         "hits": {"migrations": [[1, "CREATE TABLE hits (n INTEGER NOT NULL)"], [2, "INSERT INTO hits (n) VALUES (0)"]]}
       }
     },
     "routes": [{"http": {"host": "localhost", "path": "/hello"}}]
   }
   ```

   A migration is `[version, sql]`, with versions counting up from 1. `sql` is
   one inline SQL statement, an external `.sql` file reference
   `{"file": "migrations/001_hits.sql"}`, or a non-empty list of statements and
   file references:

   ```json
   "migrations": [
     [1, {"file": "migrations/001_hits.sql"}],
     [2, [{"file": "migrations/002_seed.sql"}, "CREATE INDEX idx_hits_n ON hits (n)"]]
   ]
   ```

   File paths are relative to the directory of `atanor.json`, must end in `.sql`,
   cannot use `.` or `..` segments or absolute paths, and cannot escape the
   project directory through symlinks. `atanor deploy` and `mix atanor.dev`
   (`Atanor.Package.from_project/3`) read each file and bundle its SQL
   deterministically into the package under `max_manifest_bytes`. Each string or
   `.sql` file holds one statement: a second statement fails with
   `multiple_statements`. Each version runs in one transaction that the node
   holds, so `BEGIN`, `COMMIT`, `END` and `ROLLBACK` are refused
   (`not_authorized`). To change the schema later, append a migration; never
   edit one that shipped. The full format is in
   [design.md](design.md#3-workers).

4. Start the node from the project directory. It reads `atanor.json` and
   compiles the project's modules; `--port` sets the ingress port.

   ```sh
   mix atanor.dev --port 4123
   ```

   Expected output:

   ```text
   Atanor listening on http://127.0.0.1:4123
     localhost/hello -> hello
   ```

5. Call it. The route host is `localhost`, so use that name in the URL.

   ```text
   $ curl -s http://localhost:4123/hello/ada
   {"hello":"ada","greetings":1}
   $ curl -s http://localhost:4123/hello/ada
   {"hello":"ada","greetings":2}
   $ curl -s http://localhost:4123/hello/bob
   {"hello":"bob","greetings":1}
   $ curl -s http://localhost:4123/x
   {"error":"not_found"}
   ```

   Each name is its own cell, so `bob` starts at 1. The data is in the
   in-memory store and is gone when the node stops.

   To answer any `Host` (a load balancer or probe that sends the node's IP),
   route `"host": "*"`. It is tried after exact and `*.domain` hosts, so
   specific routes still win, and the operator's `hosts:` must list `"*"` for
   the worker.

## Grant other bindings

Add them to `bindings` and use them through the env. Everything not granted
returns `{:error, {:not_granted, binding}}`.

| Manifest | Use |
| --- | --- |
| `"secrets": ["API_TOKEN"]` | `Atanor.Env.secret(env, "API_TOKEN")`. The operator supplies the value with `secrets: %{"hello" => %{"API_TOKEN" => "..."}}` in `{Atanor, opts}`; it is never in the manifest. |
| `"http": {"allow": ["api.example.com"]}` | `Atanor.Env.fetch(env, %Atanor.Request{...})` for buffered responses, or `Atanor.Env.fetch_stream(env, %Atanor.Request{...})` / `Atanor.Env.fetch_stream(env, request, opts, fun)` for streaming responses. Entries are `host`, `host:port`, `scheme://host[:port]` or `*.example.com` (subdomains only). Redirects are checked again, never go from https to http and do not carry `authorization`, `cookie` or `proxy-authorization` to another origin. The fetch ends after `calls: [fetch_timeout_ms:]` (30,000) and a body over `calls: [fetch_max_bytes:]` (8,000,000) is refused (cumulatively for streaming fetches). Addresses that are private, loopback or link-local are refused unless the operator permits them (design section 4). The `%Atanor.Response{}` from `Env.fetch_stream/3` can be returned directly from `handle_request/2` to proxy an upstream stream. |
| `"workers": ["auth"]` | `Atanor.Env.call(env, "auth", %Atanor.Request{...})`, at most 8 levels deep. The callee must agree: its manifest lists you in `"callable_by": ["hello"]` (a top-level key) or the operator sets `callers: %{"auth" => ["hello"]}`; otherwise the call returns `{:not_granted, {:worker, "auth"}}`. The callee's `auth:` rules do not apply, it gets no `x-atanor-claims`, and it does not get your WebSocket. |

A namespace under `"cells"` also grants its change feed:
`Atanor.Env.changes(env, namespace, position, limit)` reads a page, and
`Atanor.Env.subscribe(env, namespace, from: :now)` delivers changes to the
calling process. Reading does not wake the cells and delivery is at least once.
[how-to-follow-cell-changes.md](how-to-follow-cell-changes.md) covers
positions, backpressure and a cache example.

A namespace can add `"partitions": 6` next to its `migrations` to spread a very
busy cell over six cells, each with its own writer; the worker then addresses
cells with `Atanor.Env.partition/3`
([how-to-partition-a-cell.md](how-to-partition-a-cell.md)).

## Use Ecto schemas, changesets and queries

A native worker can use `Ecto.Schema`, `Ecto.Changeset` and `Ecto.Query`
against cells without `ecto_sql` or a database pool. Add `{:ecto, "~> 3.12"}`
to your project's `deps/0`, then run `mix deps.get` and
`mix deps.compile alambique atanor --force` so `Alambique.Ecto` and
`Atanor.Ecto` compile.

Call `Atanor.Env.insert/4`, `Atanor.Env.get/5`, `Atanor.Env.all/4`,
`Atanor.Env.one/4`, `Atanor.Env.update/4` and `Atanor.Env.delete/4`, or call
`Atanor.Ecto` directly with `{env, cell}` or an `Alambique.Tx` handle inside
`Atanor.Ecto.transaction/4` (or `Atanor.Env.transaction/4`):

```elixir
import Ecto.Query
alias Atanor.{Ecto, Env}

cell = {"notes", org_id}

{:ok, note} = Env.insert(env, cell, Note.changeset(%Note{}, %{title: "Hello"}))
{:ok, notes} = Env.all(env, cell, from(n in Note, order_by: [desc: n.id]), consistency: {:bounded, 500})

{:ok, updated} =
  Ecto.transaction(env, cell, fn tx ->
    {:ok, fresh} = Ecto.get(tx, Note, note.id)
    {:ok, saved} = Ecto.update(tx, Note.changeset(fresh, %{title: "Published"}))
    saved
  end)
```

Every call routes through `Atanor.Env` and `Atanor.Cell`, so cell grants,
bounded read-only requests, `Atanor.HotCells` read and write counters, request
deadlines and takeover recovery apply the same way as for `Env.query/5` and
`Env.execute/5`.

## Other traffic

A native worker can also receive raw TCP connections, over TLS or STARTTLS,
or through a Ranch protocol such as gen_smtp
([how-to-serve-tcp.md](how-to-serve-tcp.md)), WebSockets
([how-to-use-websockets.md](how-to-use-websockets.md)), alarms
([how-to-use-alarms.md](how-to-use-alarms.md)) and jobs
([how-to-use-jobs.md](how-to-use-jobs.md)).

## Run it in your own application

Build the worker module into an [image derived from the release](how-to-build-a-derived-image.md),
with Phoenix, LiveView or any other code of your app in the same VM, then
publish its package and activate it. [how-to-deploy-a-worker.md](how-to-deploy-a-worker.md)
shows how, through a node, and how to switch versions and roll back.

## Run it on several nodes

With a `route_key/2` that names a cell, Atanor runs `handle_request/2` on the
node that owns the cell, whichever node received the request.
[how-to-run-a-cluster.md](how-to-run-a-cluster.md) runs a cluster of nodes.
The handler gets plain data and must not keep state of its own between
requests. A request that only reads can say so with `{:cell, ns, key,
consistency: {:bounded, ms}}`: it then runs on the node that received it, reads
from a replica there and cannot write
([how-to-read-from-replicas.md](how-to-read-from-replicas.md)).

## Troubleshooting

- **`invalid manifest at <path>: ...`** The path names the first invalid key.
  Unknown keys are errors too.
- **`invalid manifest at manifest_version: is required`** Add
  `"manifest_version": 1` as the first key.
- **`{:module_not_loaded, "Elixir.Hello.Worker"}`** The module is not compiled in this
  project, or `module` is misspelled.
- **`{:not_a_worker, ...}` or `{:no_handler, ...}`** Add `@behaviour
  Atanor.Worker` and implement `handle_request/2`, `plug/1` or another handler
  (`handle_ws/3`, `handle_tcp/3`, `ranch_protocol/1`, `handle_alarm/3`).
- **`{:namespace_owned, "notes", owner}`** Another worker activated the namespace
  first and owns it. Use another namespace name, or ask the operator to list
  both workers in `namespaces: %{"notes" => [...]}`
  ([design §3.3](design.md#33-what-a-manifest-may-grant)).
- **`{:namespace_not_allowed, ...}`, `{:http_not_allowed, ...}`,
  `{:module_not_allowed, ...}`** The operator's `namespaces:`, `http_allow:` or
  `modules:` option does not list what the manifest asks for.
- **`{:namespace_conflict, ...}`** Another worker grants the same namespace
  with different migrations or different `partitions`. Make them identical.
- **`{:route_taken, ...}`** Another worker already holds that host and path.
- **`{:host_not_allowed, ...}` or `{:listener_not_configured, ...}`** The
  operator's `hosts:` or `listeners:` option does not allow the route.
- **404 from `curl`** The `Host` header must match a route. `127.0.0.1` does
  not match a route for `localhost`.
- **`{:error, :statement_timeout}`, `{:error, :result_too_large}` or
  `{:error, {:bad_params, message}}` from a cell call.** The statement ran past
  `alambique: [sql: [statement_timeout_ms: ...]]` (default 10,000 ms), returned
  more than `max_result_rows` (100,000) or `max_result_bytes` (64 MiB), or got
  the wrong number of parameters. Narrow the statement; repeating it fails the
  same way. Inside `transaction/4`, pass the error to `Alambique.Tx.rollback/2`.
- **`{:error, {:multiple_statements, tail}}`, `{:error, :not_authorized}` or
  `{:error, :nul_in_statement}` from a cell call.** One string is one
  statement: comments, spaces and `;` may follow it, another statement may not.
  A transaction is the node's: `BEGIN`, `COMMIT`, `END` and `ROLLBACK` are
  refused, `SAVEPOINT` is allowed. The text may not hold a NUL byte. Nothing
  ran.
- **`{:error, :inactive_transaction}` from a statement inside `transaction/4`.**
  The transaction handle works only in the process that runs the function, the
  cell's, and only while it runs. Do not pass it to a task or keep it.
- **`{:error, :overloaded}` or `{:error, :busy}` from a cell call.** The node is
  at `alambique: [awake: [max_cells:, max_wakes:, max_bytes:]]` (every awake
  cell has callers waiting, so none can hibernate to make room) or `max_pending`
  calls are already queued, running or waiting for an upload on the cell. The call did not run. Retry after a moment; if the
  worker answers 5xx the ingress sends 503 `overloaded` with `Retry-After`.
  Defaults and the other limits: [design §4.3](design.md#43-limits-on-cell-calls-and-their-errors).
- **500 `internal_error`** The worker raised, returned something other than
  an `Atanor.Response`, or hit an unexpected error. The node log names the
  worker and deployment. A cell call that could not run is not this: it is
  **503 `unavailable`** with a `reason` (`no_quorum`, `owner_unreachable`,
  `owner_down`, `fenced`, `deployment_unavailable`) and `Retry-After`, also when
  the worker maps the error to 500. A call routed toward a node of another
  store is **500 `foreign_store`**, a configuration error (see
  [docs/how-to-run-a-cluster.md](how-to-run-a-cluster.md)).
- **413** The body is over `max_body_bytes` (default 1,000,000).
- **`AlambiqueTestkit.MemoryStore is not available`** Add `alambique_testkit`
  to the project's dev dependencies, as in step 1.
- **`UndefinedFunctionError` for `Atanor.Ecto` or `Atanor.Env.all/4`** Add
  `{:ecto, "~> 3.12"}` to your project's dependencies, run `mix deps.get`, and
  recompile with `mix deps.compile alambique atanor --force`.
- **`migration file <path> escapes the project directory` or
  `invalid migration file`** Keep `.sql` migration files inside the project
  directory with relative paths (no `.` or `..`, no symlinks pointing outside
  the project), valid UTF-8, non-empty content, and one statement per file
  without `BEGIN`/`COMMIT`/`ROLLBACK`.

## Next steps

- [design.md](design.md): bindings (section 4), routing (section 7), the
  deployment guarantee D1 (section 5) and the change feed (section 16).
