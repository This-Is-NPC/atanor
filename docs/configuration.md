# Configuring an Atanor instance

**The question:** Which options does an Atanor instance take, what do they
bound, where is each one explained, and which environment variables and file
keys configure a node run as a daemon?

This page is a map. The full list of options, with defaults, is the
documentation of the `Atanor` module (`h Atanor` in IEx); an invalid option
raises `ArgumentError` when the instance starts. Contributors find the reasons
in [design.md](design.md).

## The instance

Add one instance to your supervision tree:

```elixir
children = [
  {Atanor,
   name: MyApp.Atanor,
   store: {Alambique.Store.S3, s3_config},
   prefix: "myapp",
   data_dir: "/var/lib/myapp/cells",
   port: 4000,
   hosts: %{"notes" => ["notes.example.com"]}}
]
```

| Option | What it sets |
| --- | --- |
| `store:`, `prefix:` | The S3-compatible store that holds both the cells and Atanor's own metadata under `prefix:`. `placement:` with `meta_store:` replaces it when cells live in several places. Deploys that share a store need prefixes where neither is a path prefix of the other (Atanor uses `<prefix>/cells`). |
| `data_dir:` | The directory of the local copies of cells. One instance holds it (a lock on `data_dir/lock`) on a case-sensitive file system; a second instance, or another file system, fails to start with `data_dir_in_use` or `data_dir_case_insensitive`, logged by the node. |
| `secrets:` | The values of the secrets the workers are granted. |
| `hosts:`, `listeners:` | The routes a manifest may activate. `listeners: %{"smtp" => 2525}` opens that port while a worker claims it. The long form adds `tls_mode:` and `tls:`, `protocol: :ranch` and `ip:` (the address to bind); a Ranch protocol gets the listener name as `:atanor_listener`. |
| `allow_private_hosts:` | Which private addresses outbound HTTP may reach. |
| `package:` | The size limits of `atanor.json` (`max_manifest_bytes`, 262,144) and of a WASM component (`max_component_bytes`, 8,388,608). |
| `auth:` | The issuer, audience and scopes per route ([OIDC guide](how-to-protect-a-route-with-oidc.md)). |
| `alambique: [registry: [advertise:, ttl_ms:, renew_ms:]]` | Publishes this node under `<prefix>/nodes/` and connects to the others ([discovery](#discovery)). `advertise:` is the node's Erlang name (`Atom.to_string(node())`). Needs a distributed VM. |
| `detector:`, `takeover:`, `routing:` | Failure detection, takeover and routing ([design §8.6 to §8.12](design.md#86-classifying-failures)). |
| `stop:` | The drain: `drain_timeout_ms` 15 000 (one cell hibernating and releasing its lease), `drain_concurrency` 64 (cells at once), `shutdown_ms` 75 000 (the whole drain, not below `drain_timeout_ms`) and `exit` true (`atanor drain` and `POST /drain` stop the node when the cells are back; false leaves it running, drained) and `sigterm` `:drain` (SIGTERM drains with the listeners open, then stops the VM; `:stop` stops at once). `jobs_ms` 15 000, `connections_ms` 15 000, `sweeps_ms` 5 000 and `tasks_ms` 5 000 bound the other steps of a stop ([design §8.11](design.md#811-draining-and-stopping-gracefully)). |
| `http:` | `retry_after_s` 1 is the `Retry-After` of every 503, `held_elsewhere` included ([design §8.4](design.md#84-when-the-node-is-lost)). `queue_wait_ms` 5,000 is how long an admitted request may wait before the node answers 503 `queue_timeout` ([below](#cells-limits-memory-and-store-requests)). `stream_max_bytes` (64 MiB), `stream_timeout_ms` (300,000) and `stream_idle_timeout_ms` (30,000) bound streaming responses. |
| `hot_cells:`, `tags:`, `affinity:` | The opt-in placement of hot cells ([guide](how-to-place-hot-cells.md)). |
| `rebalance:` | On by default: after a node joins, each node moves the awake cells that the new node prefers. `enabled` true, `max_moves_per_s` 5 (1 to 20) and `start_delay_ms` 30 000 (how long the members must stay unchanged before the moves start) ([guide](how-to-run-a-cluster.md#what-happens-when-a-node-joins), [design §8.1](design.md#81-finding-the-owner)). |
| `diagnostics:` | Crash breadcrumbs and reports ([guide](how-to-diagnose-a-crash.md)). |
| `disk:` | The disk budget of `data_dir` ([below](#cells-limits-memory-and-store-requests)). |
| `:dashboard` | The dashboard, read-only by default, with opt-in audited operational actions (`actions: true`) ([guide](how-to-open-the-dashboard.md)). |

The node holds no workers of its own. It applies the *heads* it finds in the
store: each worker's head names the package, identified by its hash, that is
active. The `atanor` command moves heads through the admin API with a scoped
token, so deployers need not hold the bucket credentials; with `--bucket` it
writes the store itself, reading the endpoint, region and AWS credentials from
the same variables as the daemon
([how to deploy a worker](how-to-deploy-a-worker.md)).

## The daemon: environment and file

A node run as a daemon (the release image, and the images derived from it)
has no Elixir to write: `Atanor.Daemon` turns environment variables, plus an optional JSON file, into the
options above and checks them with the same validator as `{Atanor, opts}`.

```elixir
settings = Atanor.Daemon.load!()      # raises ArgumentError, listing every problem
children = [{Atanor, settings.opts}]
```

Rules:

- **One namespace.** `ATANOR_CONFIG=/etc/atanor.json` names the file. Its keys are the variable names in
  lowercase without `ATANOR_` (`ATANOR_LISTEN` is `listen`); `AWS_*` keep their prefix
  (`aws_access_key_id`). Values are strings or integers. The environment overrides the file, key by key.
  An empty variable counts as unset.
- **Strict.** An `ATANOR_` variable that is not in the table fails the start. The error names it and the
  closest key: `unknown variable ATANOR_LISTN; did you mean ATANOR_LISTEN?`. So does an unknown key of
  the file. The only exceptions are the variables of the [CLI](cli.md), listed one by one:
  `ATANOR_URL`, `ATANOR_TOKEN`, `ATANOR_PROFILE`, `ATANOR_CONNECT_TIMEOUT`, `ATANOR_TIMEOUT`,
  `ATANOR_UPLOAD_TIMEOUT` and `ATANOR_DRAIN_TIMEOUT`.
- **Secrets from files.** Each secret has a `_FILE` variant (`AWS_SECRET_ACCESS_KEY_FILE`, in the file
  `aws_secret_access_key_file`) that names a file with the value, so it does not show in `docker inspect`.
  Giving both forms in one place is an error. The environment's form replaces the file's.
- **`AWS_*` are the AWS SDK's names.** They are not subject to the `ATANOR_` strictness, but the table lists
  every one the daemon reads, and an unknown key in the file still fails.
- **Checked once.** The options go through `Atanor.Config.build/1`, so a value out of range fails with the
  message of the option (`:admin :token must be at least 32 bytes ...`).
- **Logged once.** At start the node logs `atanor: effective settings KEY=value ...` with the secrets
  as `***`, and `credentials=<source>` for the source of the S3 credentials.
- **Before the VM boots.** `ATANOR_ADVERTISE`, `ATANOR_NET_TICKTIME` and the cookie are read by
  `rel/env.sh.eex`, so they come from the environment only; in the file they are an error.

| Variable | File key | Default | What it sets |
| --- | --- | --- | --- |
| `ATANOR_STORE` | `store` | required | The bucket: `s3://bucket` or `s3://bucket/prefix`. The prefix is the instance `prefix:` (default `atanor`). |
| `ATANOR_S3_ENDPOINT` | `s3_endpoint` | unset: Alambique derives `https://s3.<region>.amazonaws.com` from the region | The S3 endpoint URL; give it for SeaweedFS, R2 or MinIO. |
| `ATANOR_S3_REGION`, `AWS_REGION`, `AWS_DEFAULT_REGION` | `s3_region`, `aws_region`, `aws_default_region` | `us-east-1` | The signing region; the first one set wins, in this order ([credentials](#aws-credentials)). |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN` | `aws_access_key_id`, `aws_secret_access_key`, `aws_session_token` | none: the [chain](#aws-credentials) goes on | Static S3 credentials, the first source. The `_FILE` variants read them from files. |
| `AWS_WEB_IDENTITY_TOKEN_FILE`, `AWS_ROLE_ARN`, `AWS_ROLE_SESSION_NAME`, `AWS_ENDPOINT_URL_STS` | `aws_web_identity_token_file`, `aws_role_arn`, `aws_role_session_name`, `aws_endpoint_url_sts` | none; session name `atanor`; STS derived from the region | Web identity, the second source. |
| `AWS_PROFILE`, `AWS_SHARED_CREDENTIALS_FILE`, `AWS_CONFIG_FILE` | `aws_profile`, `aws_shared_credentials_file`, `aws_config_file` | `default`, `~/.aws/credentials`, `~/.aws/config` | The shared files, the third source: static keys only. |
| `AWS_CONTAINER_CREDENTIALS_RELATIVE_URI`, `AWS_CONTAINER_CREDENTIALS_FULL_URI`, `AWS_CONTAINER_AUTHORIZATION_TOKEN` | `aws_container_credentials_relative_uri`, `aws_container_credentials_full_uri`, `aws_container_authorization_token` | none | Container credentials (ECS, EKS Pod Identity), the fourth source. The token has a `_FILE` variant, read again at every refresh. |
| `AWS_EC2_METADATA_DISABLED`, `AWS_EC2_METADATA_SERVICE_ENDPOINT` | `aws_ec2_metadata_disabled`, `aws_ec2_metadata_service_endpoint` | not disabled; `http://169.254.169.254` | EC2 metadata (IMDSv2), the last source. `true` turns it off. |
| `ATANOR_LISTEN` | `listen` | `0.0.0.0:4000` | `ip:port` of the cell ingress. |
| `ATANOR_ADMIN_TOKEN` | `admin_token` | none | The admin token, 32 bytes or more. Without it there is no admin API. |
| `ATANOR_ADMIN_LISTEN` | `admin_listen` | `0.0.0.0:4001` | `ip:port` of the admin API. Needs the token. |
| `ATANOR_DASHBOARD_TOKEN` | `dashboard_token` | none | The dashboard token, 32 bytes or more. Without it there is no dashboard, which needs its [dependencies](how-to-open-the-dashboard.md). |
| `ATANOR_DASHBOARD_LISTEN` | `dashboard_listen` | `0.0.0.0:4002` | `ip:port` of the dashboard. Needs the token. |
| `ATANOR_DASHBOARD_ACTIONS` | `dashboard_actions` | `false` | `true` enables opt-in audited operational actions (`dashboard: [actions: true]`): unfreezing cells, requeuing or discarding dead jobs, and pausing, resuming or cancelling sweep operations. Every action requires a per-session scoped `cluster:admin` token and confirmation, and writes to the admin audit log. Keep `false` (read-only) unless the dashboard sits behind a trusted admin boundary: the dashboard listener has no total HTTP header deadline ([below](#slow-clients)) and its failed-token throttle counts per peer IP, so clients behind a proxy share one limit. |
| `ATANOR_HOSTS` | `hosts` | unset: any host | `hosts:`, the HTTP hosts each worker may claim in its routes: `worker=host,host;worker=*.domain`. `*` allows any host. A worker that is not listed claims none; an activation outside its list fails with 422 `host_not_allowed`. Unset, the node trusts every deployer and logs a warning at start ([consent](how-to-run-in-production.md#who-may-claim-what)). |
| `ATANOR_NAMESPACES` | `namespaces` | unset: the first claimant owns a namespace | `namespaces:`, the workers that may use each cell namespace: `namespace=worker,worker;namespace=worker`. A namespace that is not listed belongs to the first worker that claims it. |
| `ATANOR_HTTP_ALLOW` | `http_allow` | unset: any public host | `http_allow:`, the hosts each worker's manifest may list under `http.allow`, same format as `ATANOR_HOSTS`. A worker that is not listed may call none. Private addresses stay refused either way. |
| `ATANOR_BEHIND_TLS_PROXY` | `behind_tls_proxy` | `false` | `true` declares a TLS-terminating proxy in front of the node, which has no TLS for the ingress, the admin API or the dashboard. The dashboard cookie gets `Secure`. Without it, a node whose admin or dashboard listener binds outside loopback logs a warning at start that its token passes in clear ([TLS at the proxy](how-to-run-in-production.md#tls-at-the-proxy)). |
| `ATANOR_ADVERTISE` | environment only | required | The host name or IP the other nodes reach this node at. The Erlang node is `atanor@<it>`, with long names, and that node name is what the node publishes in the store for the others to dial ([discovery](#discovery)). Between nodes: epmd 4369 and the distribution ports 9100 to 9110. |
| `ATANOR_COOKIE_FILE` or `RELEASE_COOKIE` | environment only | required | The Erlang cookie, from a file or inline; both is an error, and the node does not start without one. The cookie generated at build is never used. |
| `ATANOR_NET_TICKTIME` | environment only | `60` | Seconds a silent peer goes unnoticed (Erlang `net_ticktime`). |
| `ATANOR_NODE_ID` | `node_id` | the Erlang node name | The node's id in the leases. Two nodes that share a store must not share an id. |
| `ATANOR_DATA_DIR` | `data_dir` | `/var/lib/atanor/cells` | The directory of the local copies of cells. |
| `ATANOR_MEMORY_LIMIT` | `memory_limit` | the cgroup limit | The memory the node may use (`memory: [limit_bytes:]`). Bytes, or a number with `k`, `m` or `g` (powers of 1024). |
| `ATANOR_DISK_LIMIT` | `disk_limit` | 80% of the file system | The disk budget of the data directory (`disk: [max_bytes:]`). Same units. |
| `ATANOR_WAL_LIMIT` | `wal_limit` | derived from the disk budget | The write-ahead log a node may hold (`alambique: [wal: [max_bytes:]]`). Same units. |
| `ATANOR_S3_POOL_SIZE`, `ATANOR_S3_POOL_TIMEOUT_MS` | `s3_pool_size`, `s3_pool_timeout_ms` | Alambique's (256, 2000) | `pool_size:` and `pool_timeout:` of the S3 store: the connections it may hold open at once, and the milliseconds a request may wait for a free one before it fails and is retried; see [the pool](#cells-limits-memory-and-store-requests). |
| `ATANOR_COMPACTION_HOLD_BYTES`, `ATANOR_COMPACTION_CONCURRENCY`, `ATANOR_COMPACTION_URGENT_CONCURRENCY`, `ATANOR_COMPACTION_MERGE_CONCURRENCY`, `ATANOR_COMPACTION_RELEASE_CONCURRENCY` | `compaction_hold_bytes`, `compaction_concurrency`, `compaction_urgent_concurrency`, `compaction_merge_concurrency`, `compaction_release_concurrency` | Alambique's (32 MiB, 2, 4, 4, 4) | `alambique: [compaction: [hold_bytes:, concurrency:, urgent_concurrency:, merge_concurrency:, release_concurrency:]]`: the memory for the files cells just replicated (bytes, or a number with `k`, `m` or `g`; 0 turns it off), the compactions that run at once (1 or more), the passes added for a cell at its cap (0 or more), the merges of one level that run at once in a pass (1 or more), and the cells of the node that compact their tail at a release at once (1 or more; see the notes on `compaction` below). |
| `ATANOR_LAZY_RESTORE_MIN_BYTES`, `ATANOR_LAZY_RESTORE_MODE`, `ATANOR_LAZY_RESTORE_PAGE_SIDECAR` | `lazy_restore_min_bytes`, `lazy_restore_mode`, `lazy_restore_page_sidecar` | Alambique's (4 MiB, `ranged`, `false`) | `alambique: [lazy_restore: [min_bytes:, mode:, page_sidecar:]]`: the size of a cell's files from which it is restored lazily (bytes, or a number with `k`, `m` or `g`; 0 makes every restore lazy), the restore mode (`ranged` or `whole`), and whether writers publish `.pages` page-hash sidecars for verified ranged restores. `GET /runtime` counts the lazy restores (`lazy_restores`, [telemetry](telemetry.md)). |
| `ATANOR_RELEASE` | `release` | `atanor-<version>` | The release id reported by `GET /deployments`. |
| `ATANOR_PRESET` | `preset` | unset | Alambique option preset (`alambique: [preset:]`): `high_density`, `low_latency` or `low_memory`. Layers opinionated cell defaults below explicit options. |
| `ATANOR_LEASE_TTL_MS` | `lease_ttl_ms` | Alambique's | The cell lease time to live (`alambique: [lease_ttl_ms:]`). |
| `ATANOR_AWAKE_IDLE_CACHE_AFTER_MS`, `ATANOR_AWAKE_IDLE_CLOSE_AFTER_MS` | `awake_idle_cache_after_ms`, `awake_idle_close_after_ms` | unset (or the preset's) | `alambique: [awake: [idle_cache_after_ms:, idle_close_after_ms:]]`: idle milliseconds before an awake cell shrinks its SQLite page cache and before it closes its SQLite connection (`idle_cache_after_ms < idle_close_after_ms < idle_timeout_ms`). |
| `ATANOR_SQL_LOCKING_MODE` | `sql_locking_mode` | `normal` | `alambique: [sql: [locking_mode:]]`: `normal` or `exclusive`. `exclusive` requires `lazy_restore` off (such as `ATANOR_PRESET=low_latency`), `idle_close_after_ms` unset, and `feed.hand_over` not `sender`. |
| `ATANOR_FEED_HAND_OVER`, `ATANOR_FEED_READER_CLOSE` | `feed_hand_over`, `feed_reader_close` | `cell`, `after_read` (with `sender`) | `alambique: [feed: [hand_over:, reader_close:]]`: how captured change-feed rows reach the publisher (`cell`, `sender` or `native`) and, with `sender`, when its reader closes (`after_read` or `after_burst`). |
| `ATANOR_SHUTDOWN_MS`, `ATANOR_DRAIN_TIMEOUT_MS`, `ATANOR_DRAIN_CONCURRENCY` | `shutdown_ms`, `drain_timeout_ms`, `drain_concurrency` | 75000, 15000, 64 | `stop:` ([above](#the-instance)). The grace period of a stop must exceed the first ([rule](#the-stop-grace-period)). |
| `ATANOR_DETECTOR_PAUSE_MS` | `detector_pause_ms` | 2000 | `detector: [acceptable_pause_ms:]`. |
| `ATANOR_REBALANCE`, `ATANOR_REBALANCE_MAX_MOVES_PER_S`, `ATANOR_REBALANCE_START_DELAY_MS` | `rebalance`, `rebalance_max_moves_per_s`, `rebalance_start_delay_ms` | true, 5, 30000 | `rebalance: [enabled:, max_moves_per_s:, start_delay_ms:]` ([guide](how-to-run-a-cluster.md#what-happens-when-a-node-joins)). `ATANOR_REBALANCE` is `true` or `false`; the rate is 1 to 20. |
| `ATANOR_ROUTING_OWNER_CHECK_FAIL_CLOSED` | `routing_owner_check_fail_closed` | `false` | `routing: [owner_check_fail_closed:]`: `true` refuses requests with 503 `store_unavailable` when the owner check cannot read the lease during a store outage, instead of serving plain reads of already-awake cells while their local lease is valid ([design §8.13](design.md#813-a-handler-that-outlives-its-cell)). |
| `ATANOR_HTTP_QUEUE_WAIT_MS` | `http_queue_wait_ms` | 5000 | `http: [queue_wait_ms:]`: how long an admitted request may wait before the node answers 503 `queue_timeout` ([below](#cells-limits-memory-and-store-requests)). 0 turns it off. |
| `ATANOR_HTTP_MAX_CONNECTIONS` | `http_max_connections` | 16384 | `http: [max_connections:]`: the most connections the HTTP listener holds at once, WebSockets included. It must be at least the acceptors (10). Raise it together with the file descriptor limit of the process (`ulimit -n`). |
| `ATANOR_HTTP_HEADER_TIMEOUT_MS`, `ATANOR_HTTP_BODY_TIMEOUT_MS` | `http_header_timeout_ms`, `http_body_timeout_ms` | 10000, 30000 | `http: [header_timeout_ms:, body_timeout_ms:]`: the whole time a client may take to send the headers and the body of an HTTP/1 request. A slower request is closed (a body: 408) and frees its connection ([below](#slow-clients)). |
| `ATANOR_HTTP_STREAM_MAX_BYTES`, `ATANOR_HTTP_STREAM_TIMEOUT_MS`, `ATANOR_HTTP_STREAM_IDLE_TIMEOUT_MS` | `http_stream_max_bytes`, `http_stream_timeout_ms`, `http_stream_idle_timeout_ms` | 64 MiB, 300000, 30000 | `http: [stream_max_bytes:, stream_timeout_ms:, stream_idle_timeout_ms:]`: the total bytes, total duration, and inter-chunk idle wait that a streaming HTTP response may reach before the ingress aborts the stream and cancels its producer. `ATANOR_HTTP_STREAM_MAX_BYTES` accepts bytes or a number with `k`, `m` or `g`. |
| `ATANOR_WEBSOCKET_COMPRESS` | `websocket_compress` | `false` | `websocket: [compress:]`: `true` lets a client negotiate `permessage-deflate`. Off by default, because a small compressed frame can inflate far past `max_frame_bytes` ([trade-off](how-to-use-websockets.md#origins-and-compression)). |
| `ATANOR_WEBSOCKET_ALLOWED_ORIGINS` | `websocket_allowed_origins` | unset: any origin | `websocket: [allowed_origins:]`: origins separated by commas, for example `https://app.example.com,https://admin.example.com`. A WebSocket upgrade with any other `Origin` gets 403; one without `Origin` passes ([details](how-to-use-websockets.md#origins-and-compression)). |
| `ATANOR_WASM_TCP` | `wasm_tcp` | `false` | `wasm: [tcp:]`: `true` lets WASM workers claim ThousandIsland TCP listeners via `atanor:worker/tcp-handler@0.2.0`. Off by default (`:wasm_tcp_disabled`) so untrusted WASM deployments cannot open raw TCP handlers unless opted in ([trade-offs](how-to-serve-tcp.md#serve-tcp-from-a-wasm-worker-opt-in)). |
| `ATANOR_ADMIN_HEADER_TIMEOUT_MS`, `ATANOR_ADMIN_BODY_TIMEOUT_MS` | `admin_header_timeout_ms`, `admin_body_timeout_ms` | 10000, 120000 | The same for the admin API (`admin: [...]`); the body time allows a package upload. |
| `ATANOR_GROUP` | `group` | none | The discovery group: a node dials only the nodes of its own group (`registry: [meta: %{"group" => ...}]`). A node that replaces another in a swap takes one, so that the two do not form a cluster ([how-to-replace-a-node.md](how-to-replace-a-node.md)). 1 to 64 letters, digits, `.`, `_` or `-`. |
| `ATANOR_REGISTRY_TTL_MS` | `registry_ttl_ms` | 15000 | How long the node's entry under `<prefix>/nodes/` is live without a renewal (`alambique: [registry: [ttl_ms:]]`). A node that stopped without leaving is forgotten after it plus the skew margin (2 s). It must exceed twice the skew margin and `ATANOR_REGISTRY_RENEW_MS`. |
| `ATANOR_REGISTRY_RENEW_MS` | `registry_renew_ms` | 3000 | How often the node renews its entry and reads the peers; a new node is found within about this time (`registry: [renew_ms:]`). It costs two small requests per period per node. |

### Dirty IO threads and the CPU quota

The BEAM starts 10 dirty IO threads whatever the CPU limit of its container, and Alambique's SQLite calls run
on them. Bursts across 10 threads use up a small CFS quota in each 100 ms period, which throttles the
whole node. The effect on the cost of a cell is in [cell-cost.md](cell-cost.md).

`rel/env.sh.eex` therefore adds `+SDio N` to the VM flags, with N the CPU quota of the process's cgroup
rounded up, at least 1 (`cpu.max` `100000 100000` gives 1, `150000 100000` gives 2, `200000 100000` gives 2).
It reads the cgroup from `/proc/self/cgroup` and `cpu.max` under `/sys/fs/cgroup`. Without a quota (`max`) it
sets nothing and the BEAM keeps its 10. It reads cgroup v2 only: on a host with cgroup v1 it sets nothing, so
give `+SDio` yourself there.

To choose another number, set `+SDio` in `ERL_FLAGS`, `ERL_ZFLAGS` or `vm.args`, for example
`ERL_ZFLAGS="+SDio 4"`. The VM reads `ERL_AFLAGS` (where the script puts its flag) first, then the command line
and `vm.args`, then `ERL_FLAGS`, then `ERL_ZFLAGS`, and the last `+SDio` wins.

If your app's `rel/env.sh.eex` lacks these lines, it does not size the dirty IO threads. Copy `rel/env.sh.eex` from the `atanor` dependency (`deps/atanor/daemon/rel/`), or
run `mix atanor.release --force`, which also rewrites the `Dockerfile` and the entry point it generated.

The statement slots follow the dirty IO threads: see `sql: [max_concurrent_statements:]` in
[Cells: limits](#cells-limits-memory-and-store-requests).

### The stop grace period

A node drains for up to `stop.shutdown_ms` (75 s by default) after SIGTERM. Whatever stops it must wait longer,
or SIGKILL cuts the drain and the leases expire as after a crash. Docker's default `docker stop` wait is 10 s.
The rule: grace period above `shutdown_ms`, with a margin (15 s here, so 90 s).

| Where | Setting |
| --- | --- |
| `docker run` | `--stop-timeout 90` |
| Docker Compose | `stop_grace_period: 90s` |
| systemd | `TimeoutStopSec=90` |
| Kubernetes | `terminationGracePeriodSeconds: 90` |

If you change `shutdown_ms`, change the grace period with it: the grace period is `shutdown_ms` plus 15 s.

### AWS credentials

`Atanor.AwsCredentials` finds the S3 credentials the way the AWS SDKs do. The first source that is configured
supplies them; if it is configured and fails, the start fails with that error and the chain does not go on.

| Order | Source | Configured by | `credentials=` in the log |
| --- | --- | --- | --- |
| 1 | Environment (or file keys) | `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN` | `env` |
| 2 | Web identity | `AWS_WEB_IDENTITY_TOKEN_FILE` and `AWS_ROLE_ARN` (STS `AssumeRoleWithWebIdentity`, unsigned; the token file is read again at each refresh) | `web identity` |
| 3 | Shared files | a profile in `~/.aws/credentials` or `~/.aws/config` (`AWS_PROFILE`, default `default`), with static keys. SSO, `credential_process` and roles fail with a message saying so. A named profile that does not exist fails; a missing default one is skipped | `profile <name>` |
| 4 | Container credentials | `AWS_CONTAINER_CREDENTIALS_RELATIVE_URI` (on `169.254.170.2`) or `AWS_CONTAINER_CREDENTIALS_FULL_URI`, with `AWS_CONTAINER_AUTHORIZATION_TOKEN` or its `_FILE` | `container credentials` |
| 5 | EC2 IMDSv2 | nothing: it is the fallback, with 1 second timeouts, unless `AWS_EC2_METADATA_DISABLED=true` | `EC2 metadata` |

Temporary keys (sources 2, 4 and 5) are kept by one process and handed to the S3 store as a function. They are
fetched again when less than 5 minutes remain, one refresh at a time. A failed refresh keeps the old keys until
they expire, logs a warning, and is tried again after 30 seconds. If no credentials can be fetched at start, the
node does not start. Neither the log line nor the warnings print a key, a token or the web identity token.

The region is `ATANOR_S3_REGION`, else `AWS_REGION`, else `AWS_DEFAULT_REGION`, else `us-east-1`. Without
`ATANOR_S3_ENDPOINT` the endpoint is `https://s3.<region>.amazonaws.com`.

### Discovery

Nodes find each other through the store; there is no list of peers. A node that has
`alambique: [registry: [advertise: ...]]` writes an entry `<prefix>/nodes/<node_id>`, renews it every
`renew_ms` and deletes it when it drains or stops. `Atanor.Discovery` reads the other live entries and
runs `Node.connect/1` for each one it is not connected to, when the list changes and every `renew_ms`.
The daemon turns it on from `ATANOR_ADVERTISE`; the rule is one:

- **`advertise` is the Erlang node name.** In the daemon it is `atanor@<ATANOR_ADVERTISE>`, so
  `ATANOR_ADVERTISE` is the host or IP that the other nodes can reach, and it must resolve from them.
  An embedded instance gives its own `Atom.to_string(node())`.
- **Timings.** A new node is found within `ATANOR_REGISTRY_RENEW_MS` (3 s), plus the connect. A node
  that stops by `SIGTERM`, a drain or a stop leaves the list at the next read. A node that dies is
  forgotten after `ATANOR_REGISTRY_TTL_MS` plus the skew margin (15 s plus 2 s). The detector declares
  a dead node down on its own, in about 5 s ([design §8.7](design.md#87-the-phi-accrual-detector)),
  so the cells do not wait for the registry.
- **Nothing is disconnected.** Leaving the registry never disconnects a node: the failure detector is
  the authority on a peer that is down ([design §8.16](design.md#816-discovery-through-the-store)).
- **Trust.** Whoever can write `<prefix>/nodes/` decides whom the nodes dial. The cookie still gates the
  handshake, so a stranger cannot join, but write access to the bucket must be as trusted as the
  cluster itself. Keep the cookie out of the bucket and of the registry.
- **Ports.** Between nodes: `epmd` on 4369 and the distribution ports 9100 to 9110. Nothing else is
  needed between them; the store, the admin API and the ingress are separate.

## What a manifest may grant

What a manifest grants is bounded by the other side's consent
([design §3.3](design.md#33-what-a-manifest-may-grant)). A cell namespace
belongs to the first worker that activated it (`namespaces:` shares or
reassigns it). A worker can be called only by the callers its manifest
(`callable_by`) or `callers:` lists. `http_allow:`, `modules:` and a listener's
`workers:` bound what a deploy token can grant itself; without them the
packages are trusted for those grants.

## Cells: limits, memory and store requests

The limits that bound a statement, an awake cell and the local files
(`alambique: [sql:, awake:, wal:, local_cache:]`) keep Alambique's defaults.
They are in [design §4.3](design.md#43-limits-on-cell-calls-and-their-errors).

`alambique: [registry: [advertise:, meta:, ttl_ms:, renew_ms:, refresh_ms:,
page_size:, sweep_ms:]]` makes Alambique keep this node in a registry in the
store, which `Alambique.peers/1` reads. [Discovery](#discovery) uses it. Atanor
checks the keys and the types of the values at start
(`advertise:` is a non-empty string, `meta:` a map, the others positive
integers). The S3 store takes an optional `endpoint:` (derived from the
region), `session_token:` and a credentials function in its own config, which
Atanor passes through.

- `sql: [max_concurrent_statements:]` is the most reads that run on a node at
  once. Default (Alambique's): `max(dirty IO - 2, min(dirty IO, 2))`, so 1, 2, 2, 2,
  3 ... 8 for 1, 2, 3, 4, 5 ... 10 dirty IO schedulers. It keeps two slots on a two-thread node. A read over the limit
  is a 503 `overloaded`. A value you give wins. The daemon sizes the schedulers to the CPU quota
  ([Dirty IO threads and the CPU quota](#dirty-io-threads-and-the-cpu-quota)).
- `sql: [script_timeout_ms:]` (60,000) bounds a migration, a script and
  Alambique's own statements. `sql: [locking_mode:]` (`:normal` or `:exclusive`)
  and `sql: [orphan_frames:]` (`:stop` or `:replicate`) pass through and are
  checked at start; `locking_mode: :exclusive` requires `lazy_restore: false`,
  `awake: [idle_close_after_ms: nil]` and `feed: [hand_over:]` other than `:sender`.
- `preset:` (`:high_density`, `:low_latency`, `:low_memory`, or `nil`) layers
  opinionated Alambique cell defaults between Alambique's base defaults and
  explicit options. `memory_budget_bytes:` and `disk_budget_bytes:` (nil or
  positive integer) let Alambique derive its own `awake` or `wal`/`local_cache`
  caps directly; when set, Atanor leaves those groups to Alambique instead of
  deriving them from `:memory` or `:disk`.
- `cell_options:` (`{module, function}` or `{module, function, extra_args}`),
  `cell_options_timeout_ms:` (below the lease renewal floor when a callback is
  set) and `cell_options_invalid:` (`:fallback` or `:refuse`) let a host resolve
  per-cell awake/SQL/restore options at wake, clamped by `awake:
  [cell_cache_kib_max:, cell_idle_timeout_ms_min:, cell_idle_timeout_ms_max:]`.
- `encryption:` (`false`, `nil`, or `[provider: {module, config},
  allow_plaintext: true | false]`) enables client-side per-cell AES-256-GCM
  envelope encryption through an `Alambique.KeyProvider` implementation.
- `compaction: [moved_scan_ms:, moved_scan_page:]` (60,000 and 100) set how
  often the store is scanned for the cleanups of moved cells, and the page of
  that scan.
- `compaction: [release_min_tail:, release_deadline_ms:, release_reserve_ms:]`
  (32, 3,000 and 2,000) set the compaction at a graceful release: a cell that
  is handed off (a drain, a stop, `hibernate`) with at least `release_min_tail`
  level-0 files compacts them first, so the node that takes the cell reads a
  short chain. It stops after `release_deadline_ms` (0 turns it off) and
  `release_reserve_ms` before the end of the drain's per-cell time
  (`stop: [drain_timeout_ms:]`); with less time left it does not compact. Keep
  `drain_timeout_ms` at `release_deadline_ms + release_reserve_ms` or more
  (the default 15,000 leaves 10,000 over). The container's grace period and
  `stop: [shutdown_ms:]` stay as they are
  ([design §8.11](design.md#811-draining-and-stopping-gracefully)).
- `compaction: [release_concurrency:, release_on:]` (4 and `[:request,
  :shutdown, :evict, :idle]`) bound and choose the release compactions.
  `release_concurrency` is how many cells of the node compact their tail at
  once; a cell that finds no place inside its budget is released at once, with
  the outcome `busy` (counted in `hibernations.compaction`, [telemetry](telemetry.md)).
  `release_on` lists the reasons of a hibernation that compact first
  (`:request`, `:shutdown`, `:evict`, `:idle`, `:frozen`); `:evict` is the room
  another wake needed. `compaction: [merge_concurrency:]` (4) is the merges of
  a level a pass runs in parallel. A longer list or a bigger number costs more
  requests to the store.
- `replicas: [poll_max_ms:]` (5,000) and `query: [reflink:]` (`true`) pass
  through to Alambique unchecked.

**Memory.** The memory of a node grows with its awake cells. Atanor keeps
512 KiB of SQLite page cache per cell. When the node has a memory limit (a
cgroup v2 limit, or `memory: [limit_bytes:]`), the awake cells may use half of
the room between what the node uses when it boots (the BEAM and the data
directory, which counts when it is in memory) and the refuse mark
(`memory: [awake_fraction: 0.5]`), and the least used cells hibernate past
that: before the node refuses requests. The awake budget is never above half the
limit nor below a tenth of it ([design §4.3](design.md)).
The wakes in flight have a share too, and the guests of WASM workers that wait take the rest (`1 - wake_fraction`, below): `memory: [wake_fraction: 0.5]` of the headroom
between the refuse mark and the limit derives `awake: [max_wakes:]` and
`restore: [max_inflight_bytes:]` unless you give them
(`restore: [fetch_concurrency:]` keeps Alambique's 16 and the bytes budget is the
limit; formula in [design §4.3](design.md)), so a store that fails cannot make
every queued request restore a cell at once.
The S3 store keeps its own pool of `pool_size` connections (256 by default).
The derived `max_wakes` (at most 14) times 16 requests is at most 224, inside
that pool. A node with no memory limit keeps `max_wakes: 256`, which can ask for
more than the pool holds; the extra requests wait for a connection.

**Hibernating under pressure.** The awake-cells ceiling counts only what
Alambique knows (page cache, schema, statements); a cell also costs memory it
does not count (the files in tmpfs, BEAM processes). So the node watches the
working set itself, the one admission uses. At
`memory: [hibernate_fraction: 0.75]` of the limit it hibernates idle cells,
least recently used first, `memory: [hibernate_batch: 32]` at most every
`memory: [hibernate_interval_ms: 1_000]`, until the working set is below the
mark. A cell with a call in flight is skipped. The refuse mark comes after it,
so the node refuses only when this is not enough. `hibernate_fraction` must be
above 0 and below `refuse_fraction` (below 1 when that is `nil`); `nil` turns it
off, as does a node with no limit. Unset, a `refuse_fraction` below 0.833 pulls
it down to 90% of it. Hibernated cells wake at their next call, so a node whose
working set stays at the mark trades memory for wakes. The count is `pressure`
in `GET /runtime` and `[:atanor, :memory, :pressure]`
([telemetry](telemetry.md)).

**Shrinking and closing idle cells.** `alambique: [awake: [idle_cache_after_ms: ms]]`
(off by default) makes an awake cell with no call for `ms` lower its page
cache from `cache_kib` (512) to `awake: [idle_cache_kib:]` (64) and, with
`awake: [idle_gc: true]` (the default), collect its own garbage. The next call
gives the cell its full cache back. `alambique: [awake: [idle_close_after_ms: ms]]`
(off by default) closes the cell's SQLite connection while keeping its lease and
process until `idle_timeout_ms`; it must be below `idle_timeout_ms`, above
`idle_cache_after_ms` when both are set, and cannot be combined with
`sql: [locking_mode: :exclusive]`. `awake: [lookaside_bytes:, lookaside_count:]`
tune SQLite's per-connection lookaside buffer (Alambique's default is 512 bytes
by 16 slots; 0 disables it; both `nil` keep SQLite's default).
`idle_cache_after_ms` must be below `idle_timeout_ms` and
`idle_cache_kib` below `cache_kib`; the node refuses to start otherwise. The
cost is cold pages: the first call after a shrink reads its pages again, and a
cell called a little less often than every `ms` meets a cold cache on every
call. The options apply to every cell of the node unless overridden by
`cell_options:`. Under memory pressure the
node still hibernates the least recently used idle cells, which are the ones
already shrunk, so the shrink delays the pressure mark more than it removes
hibernations.

**Measuring each cell's memory.** `alambique: [awake: [track_bytes: true]]`
(the default) makes every awake cell measure the bytes SQLite and its process
hold after each call, which Alambique reports per cell. Each measurement costs
the cell about 3.6 µs. Atanor does not read these values: the pressure
hibernation picks cells by `last_used`. `false` saves the cost. The awake
budget (`max_bytes`) measures each cell whatever this option says.

**Refusing requests before the node dies.** The ingress refuses with 503
`overloaded` and `Retry-After`, before it reads the route, the token or the
body, when either gate is closed:

- `memory: [refuse_fraction: 0.85]`: the working set of the cgroup (`memory.current`
  minus the `inactive_file` of `memory.stat`, so page cache the kernel can drop
  never counts) is at least that share of the memory limit. The gate opens again
  below `refuse_fraction - 0.05`. `nil` turns it off, as does a node with no
  limit. The sampler reads the files every `memory: [sample_ms: 100]`
  (`current_path` and `stat_path` default to
  `/sys/fs/cgroup/memory.current` and `memory.stat`). A sample older than ten
  periods is ignored. While it is closed, a call for a cell that is not awake on
  the node (it would wake it) is refused the same way.
- `http: [max_in_flight: 1_024]`: requests served at once on the node. A WebSocket
  holds no slot after the upgrade. The memory gate is the main guard; this one
  bounds the handlers when the limit is high or unknown.

A request holds its slot while the node works on it, not while the client sends
the body: the slot is given up for the read and taken again after it (a refusal
then is a 503 `overloaded` as above).

#### Slow clients

`http: [read_timeout_ms: 10_000]` bounds each read, so a client that sends a
byte every few seconds would hold its connection for ever. Two absolute
deadlines close it. An HTTP/1 request whose headers take longer than
`http: [header_timeout_ms: 10_000]` is closed (counted from the accept for the
first request of a connection, from its first bytes for the next ones). A body that takes
longer than `http: [body_timeout_ms: 30_000]` is answered 408 and closed.
The admin listener has `admin: [header_timeout_ms: 10_000, body_timeout_ms: 120_000]`.
Raise `body_timeout_ms` if clients upload `max_body_bytes` over a slow link.
Each has an [environment variable](#the-daemon-environment-and-file). HTTP/2 streams keep Bandit's own
body deadline, which a trickle does not extend; the headers of HTTP/2 and the
dashboard listener have no total deadline, and the limits per client address are in
[known limitations](known-limitations.md).

Open WebSockets are not closed by either gate. Refusals count in
`Atanor.Admission.stats/1` and `[:atanor, :http, :reject]` (reasons `:memory` and
`:in_flight`, [telemetry](telemetry.md)).

**Bounding the wait.** A node that is saturated does not refuse; it makes the
request wait, until the client gives up. `http: [queue_wait_ms: 5_000]`
(`ATANOR_HTTP_QUEUE_WAIT_MS`) bounds that wait, counted from the admission of the
request: when it has passed and the request is still waiting, the answer is 503
`overloaded` with `Retry-After` and `reason` `queue_timeout`, so the client can
back off. The default is below the 10 s that clients commonly give up at and
long enough for a request that is only behind a burst. `0` or `:infinity` turns
it off; the settings of the WASM pool and the call timeout of Alambique then
bound the wait alone.

What counts as waiting:

- before the handler starts: a request that reaches it after the deadline is
  refused. The time the client takes to send the body is not counted;
- for the cell owner: finding it, waking the cell (the store is read), and the
  wait for a node that leaves. A read or a write whose cell is still waking at
  the deadline is a `queue_timeout`: nothing was sent, and the wake goes on;
- for a WASM worker: the wait in the queue for a thread. The call is taken back
  while it is queued, so it never runs after the 503;
- for a cell call of the handler, until the handler has had a write
  acknowledged.

What does not count: a handler that runs (it is not stopped), the calls of a
handler after its first acknowledged write, and the calls that another node runs
for a request that was forwarded to it. A cell write that was sent and is still waiting at the
deadline answers 503 `unknown_outcome`, not `queue_timeout`: it may be applied
later (see [design §7.1](design.md#71-http)). Counted in
`Atanor.Admission.stats/1` as `refused.queue_timeout`.

**Disk budget.** `data_dir` is bounded too. An awake cell's `-wal` file grows
about 17 to 32 KiB a write and is moved into the database only when it passes
`alambique: [wal: [checkpoint_bytes:]]`, so without a bound a node fills its disk
under continuous writes. The budget is `disk: [max_bytes:]`, or by default
`disk: [fraction: 0.8]` of the size of the file system that holds `data_dir` (read
with `df -Pk` at start; the node logs the budget and its source, for example
`atanor: data_dir limited to 1073741824 bytes (option)`). When the size cannot be
read there is no budget, a warning is logged and Alambique's defaults apply.

- Unless you set them, `wal: [checkpoint_bytes:]` is `budget / max_cells / 2` between
  1 MiB and 64 MiB (`max_cells` is `awake: [max_cells:]`, 20 000 by default),
  `wal: [max_bytes:]` is what the WALs of all awake cells
  may hold (at most half of the budget; Alambique checkpoints the biggest WALs past it,
  checked every `wal: [budget_interval_ms:]`, `disk: [sample_ms:]` at most 1 000), and
  `local_cache: [max_bytes:]` is the budget minus that. `local_cache: [interval_ms:]`
  follows `disk: [sample_ms:]`. An option you give wins.
- Every `disk: [sample_ms: 5_000]` the node adds up the files of `data_dir`. At
  `disk: [evict_fraction: 0.7]` of the budget it hibernates the idle cells used
  longest ago. At `disk: [refuse_fraction: 0.95]` the ingress refuses every
  new request with 503 `overloaded` and `Retry-After` (reasons `:disk` in
  `[:atanor, :http, :reject]`), and resumes 5 points below. `refuse_fraction: nil`
  turns the refusal off. The node can pass the mark by what is written between two
  samples: lower `sample_ms` for a fast disk.
- A write that fails because the disk is full is a 503 `overloaded`, never a 500.
- `disk: [probe:]` replaces the reading of the file system size (a function of
  the path, `{:ok, bytes}` or `:error`), for tests.
- `diagnostics: [max_bytes: 33_554_432]` caps the crash reports kept on disk while
  the store is down, the oldest removed first.

Design §4.4 has the reasons.

**Store requests.** Two options cut the requests a busy cell sends:

- `compaction: [hold_bytes:, hold_object_bytes:]` keeps Alambique's defaults (on).
- `feed: [object_batches:, linger_ms:]` defaults to 16 and 250: one feed object
  carries up to 16 batches, and a lone change is delivered up to 250 ms later.
  A cell that stops publishes what it holds first, for up to
  `feed: [stop_publish_ms: 5_000]`. `linger_ms` must be at most a tenth of
  `feed: [window_ms:]` (10,000 by default), or the instance refuses to start.
  To write one object per batch, set `object_batches: 1`. A reader of the
  change feed outside the instance must use the same Alambique as the nodes.

**The change feed.** Feed objects are deleted after seven days
(`feed: [retention_ms:]`); a worker that is away longer misses what was pruned.
The feed cannot be turned off (`feed: false` is refused).
`feed: [tables:, other_tables:]` leaves tables or columns out of the feed
(`Atanor.Change.row` then lacks them; [how to follow
changes](how-to-follow-cell-changes.md#leave-columns-out-of-the-feed)).
`feed: [hand_over:]` (`:cell`, `:sender` or `:native`), `feed: [reader_close:]`
(`:after_read` or `:after_burst`, only with `:sender`), `feed: [reader_cache_kib:]`
(only with `:sender`), `feed: [cleanup:]`, `feed: [cleanup_after_ms:]`,
`feed: [cleanup_rows:]` and `feed: [hand_over_rows:]` are checked at start and
passed through.

**Snapshots and restores.** `compaction: [snapshot_ratio:, snapshot_keep_ms:, ...]`,
`restore:` and `lazy_restore: [min_bytes:, mode:, page_sidecar:, verify_bytes:,
verify_reads:, verify_writes:, concurrency:, batch_bytes:, miss_pages:]` keep
Alambique's defaults and are checked at start. `lazy_restore: [mode:]` chooses
`:ranged` (default) or `:whole`, and `lazy_restore: [page_sidecar: true]`
publishes `.pages` page-hash sidecars so ranged restores verify pages without
reading whole objects.

**Commits.** A cell's commits are pipelined (`alambique: [pipeline_depth: 8]`
by default).

## WASM engine

`wasm: [max_batch_bytes: ..., max_cell_message_bytes: ..., route_key_timeout_ms: ..., route_key_cpu_ms: ..., route_key_fuel: ..., tcp: ..., max_tcp_state_bytes: ...]`
caps what a guest can make the node hold or spend during ingress routing and opt-in TCP handling:
- `max_batch_bytes` (default 64 MiB): total size of the results of one `batch`.
- `max_cell_message_bytes` (default 1 MiB): size of one `send-to-cell` message.
- `route_key_timeout_ms` (default 100), `route_key_cpu_ms` (default 10), `route_key_fuel` (default 10,000,000): ceilings for opt-in pure WASM `route-key` (`atanor:worker/route-key@0.2.0`) calls executed on ingress before dispatch; a manifest's `route_key` limits may lower them further.
- `tcp` (default `false`): opts the node into stateless WASM TCP listeners via `atanor:worker/tcp-handler@0.2.0` (`ATANOR_WASM_TCP=true`). When `false`, activating a WASM manifest with a TCP route fails with `{:error, :wasm_tcp_disabled}` and any incoming connection for such a deployment is closed. Keep it `false` unless you want WASM workers to process raw TCP chunks: each chunk runs a fresh Wasmtime instantiation (trading higher per-chunk CPU for strictly bounded `PoolingAllocationConfig` slots, since idle sockets hold no store) and exposes raw protocol framing to untrusted guests. Always pair `wasm: [tcp: true]` with explicit `listeners: [workers: [...]]` ceilings and `tcp: [idle_timeout_ms:, max_chunk_bytes:, max_connections:]`.
- `max_tcp_state_bytes` (default 65,536): maximum size of the opaque `state` byte buffer a WASM TCP callback may return across chunks; a larger state closes the connection.

All numeric options are positive integers and `tcp` is a boolean; see
[design §4.3](design.md#43-limits-on-cell-calls-and-their-errors),
[design §7.2](design.md#72-routing-keys-and-dispatch), and
[design §14.8](design.md#148-alarms-sockets-and-what-is-left-out). Native workers are not limited by them.

The node settings of the WASM engine (threads, calls in flight, queue, CPU limit) are in the
`:atanor, :wasm` application environment, documented in `Atanor.Wasm`. `threads` defaults to the
logical processors, at most the CPU quota of the container (cgroup `cpu.max`, rounded up). The pooling allocator reserves address space for
`max_calls + max_waiting + max_nested_calls` calls.
`max_waiting` is how many guests that wait (a sleep, a host call, an outbound response, a
worker they called) stop counting against `max_calls` and `worker_calls`; `worker_calls` (three quarters of `max_calls`) limits the busy calls of one worker, and a call above it waits in the `queue`, of which one worker may take `worker_queue` places (three quarters of `queue`, so a noisy worker leaves a quarter for the others; design §14.2). On a node with a memory limit it
and `queue` are derived from it, not from the CPUs: `(limit * (1 - refuse_fraction) * (1 - wake_fraction)) /
waiting_bytes` (`waiting_bytes` 2 MiB, 1 to 256); without a limit 2 per thread (and `queue` 4 per thread). `threads`,
`max_calls` and `worker_calls` still follow the CPU quota. A value you give wins (design §14.2). The node logs
the derived values at start. On a host with `ulimit -v`,
`vm.overcommit_memory=2` or a container memory policy that refuses it, the node fails to start with an error
naming those settings: lower them or set `pooling: false` (design §14.9).
Component compiles run on their own pool: `compile_threads` (default 2) at
once and `compile_queue` (default 16) waiting; a deployment that finds the
queue full fails at once. `compile_timeout_ms` (default 60,000) is how long a
deployment waits for one.
`host_reply_dirty_bytes` (default 262,144, a positive integer) is the size from
which the reply to a guest's host call is copied into the native side on a
dirty scheduler; smaller replies use a normal one
([design §14.7](design.md#147-host-calls-and-outbound-http)).