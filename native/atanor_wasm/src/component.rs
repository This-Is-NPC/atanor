//! Compiling components, the disk cache of compiled code, and preparing a
//! component with the imports its manifest grants.

use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::panic::AssertUnwindSafe;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::Relaxed};
use std::sync::{Arc, Mutex};

use hmac::{Hmac, Mac};
use rustler::{NifMap, Resource};
use sha2::Sha256;
use wasmtime::component::{types::ComponentItem, Component, Linker};
use wasmtime::Engine;
use wasmtime_wasi_http::p2::bindings::ProxyPre;

use crate::admission::Gate;
use crate::engine;
use crate::guest::State;
use crate::handlers::{alarm, job, job_v2, local, route_key, socket, tcp};
use crate::host;
use crate::host_v2;
use crate::stats;

type HmacSha256 = Hmac<Sha256>;

/// Set once a cache file has been rejected, so the log shows one line.
static WARNED: AtomicBool = AtomicBool::new(false);

/// A compiled component.
pub struct Compiled {
    component: AssertUnwindSafe<Component>,
}

#[rustler::resource_impl]
impl Resource for Compiled {}

/// A pre-instantiated job handler, supporting both `@0.1.0` and `@0.2.0`.
pub enum JobHandlerPre {
    V01(AssertUnwindSafe<job::JobGuestPre<State>>),
    V02(AssertUnwindSafe<job_v2::JobV2GuestPre<State>>),
}

/// A component linked with its grants, ready to instantiate per call. The
/// handlers are present when the component exports them.
pub struct Prepared {
    pub pre: AssertUnwindSafe<ProxyPre<State>>,
    pub alarm: Option<AssertUnwindSafe<alarm::AlarmGuestPre<State>>>,
    pub socket: Option<AssertUnwindSafe<socket::SocketGuestPre<State>>>,
    pub local: Option<AssertUnwindSafe<local::LocalGuestPre<State>>>,
    pub job: Option<JobHandlerPre>,
    pub route_key: Option<AssertUnwindSafe<route_key::RouteKeyGuestPre<State>>>,
    pub tcp: Option<AssertUnwindSafe<tcp::TcpGuestPre<State>>>,
    /// The busy calls of this component (`worker_calls`).
    pub calls: Arc<Gate>,
    /// Jobs of this component in the queue, bounded by `worker_queue`.
    pub queued: AtomicUsize,
}

#[rustler::resource_impl]
impl Resource for Prepared {}

impl Drop for Compiled {
    fn drop(&mut self) {
        stats::LIVE_COMPONENTS.fetch_sub(1, Relaxed);
    }
}

#[derive(NifMap, Clone, Copy, Default, Debug)]
pub struct Grants {
    pub sql: bool,
    pub secrets: bool,
    pub call: bool,
    pub http: bool,
    pub alarms: bool,
    pub sockets: bool,
    pub jobs: bool,
    pub feed: bool,
    pub route_key: bool,
    pub tcp: bool,
}

const ALARM_HANDLER: &str = "atanor:worker/alarm-handler@0.1.0";
const SOCKET_HANDLER: &str = "atanor:worker/socket-handler@0.1.0";
const SOCKET_LOCAL: &str = "atanor:worker/socket-local@0.1.0";
const JOB_HANDLER: &str = "atanor:worker/job-handler@0.1.0";
const JOB_HANDLER_V2: &str = "atanor:worker/job-handler@0.2.0";
const ROUTE_KEY: &str = "atanor:worker/route-key@0.2.0";
const TCP_HANDLER: &str = "atanor:worker/tcp-handler@0.2.0";

#[derive(Debug, PartialEq)]
pub enum Source {
    Compiled,
    Disk,
    /// A cache file existed but could not be used.
    Recompiled,
}

#[derive(Debug)]
pub enum PrepareError {
    /// The component imports an interface the manifest does not grant.
    NotGranted(String),
    /// The component imports something the host does not provide.
    Unsupported(String),
    /// The manifest grants a binding whose handler the component does not export.
    MissingExport(String),
    Other(String),
}

fn tracked(component: Component) -> Compiled {
    stats::LIVE_COMPONENTS.fetch_add(1, Relaxed);
    Compiled {
        component: AssertUnwindSafe(component),
    }
}

/// Names the engine's version and settings in cache file names.
fn fingerprint(engine: &Engine) -> String {
    let mut hasher = DefaultHasher::new();
    engine.precompile_compatibility_hash().hash(&mut hasher);
    format!("{:016x}", hasher.finish())
}

/// Compiles `bytes`, or loads the compiled code from `<dir>/<key>-<engine>.cwasm`
/// and writes it there after a compile. Wasmtime checks that a file matches
/// the engine's version and settings. The MAC in front of the payload, keyed
/// with a secret only the node holds (`<dir>.key`) and bound to the file name,
/// shows that this node wrote it: deserializing code is not safe otherwise.
/// Any failure to use the file means a recompile.
pub fn compile(
    engine: &Engine,
    bytes: &[u8],
    cache: Option<(&Path, &str)>,
) -> Result<(Compiled, Source), String> {
    let path = cache.map(|(dir, key)| dir.join(format!("{key}-{}.cwasm", fingerprint(engine))));
    let mut source = Source::Compiled;

    if let Some(path) = &path {
        if let Ok(file) = std::fs::read(path) {
            match node_key(path).and_then(|key| load(engine, &file, &key, path)) {
                Some(component) => {
                    stats::bump(&stats::DISK_HITS);
                    return Ok((tracked(component), Source::Disk));
                }
                None => source = Source::Recompiled,
            }
        }
        stats::bump(&stats::DISK_MISSES);
    }

    let component = Component::new(engine, bytes).map_err(|e| format!("{e:#}"))?;
    stats::bump(&stats::COMPILED);
    if let Some(path) = &path {
        // A cache that cannot be written only costs the next start a compile.
        if let (Ok(serialized), Some(key)) = (component.serialize(), node_key(path)) {
            let _ = store(path, &key, &serialized);
        }
    }
    Ok((tracked(component), source))
}

fn mac(key: &[u8], path: &Path, payload: &[u8]) -> Option<HmacSha256> {
    let mut mac = HmacSha256::new_from_slice(key).ok()?;
    mac.update(path.file_name().map_or(&[][..], |n| n.as_encoded_bytes()));
    mac.update(&[0]);
    mac.update(payload);
    Some(mac)
}

fn load(engine: &Engine, file: &[u8], key: &[u8], path: &Path) -> Option<Component> {
    let (tag, payload) = file.split_at_checked(32)?;
    if mac(key, path, payload)?.verify_slice(tag).is_err() {
        if !WARNED.swap(true, Relaxed) {
            eprintln!(
                "atanor_wasm: rejected a compile cache file this node did not write: {}",
                path.display()
            );
        }
        return None;
    }
    // SAFETY: the payload is the output of `Component::serialize` that this
    // node wrote, and the MAC under the node's secret shows it is unchanged
    // and was written for this file name.
    unsafe { Component::deserialize(engine, payload) }.ok()
}

fn store(path: &Path, key: &[u8], serialized: &[u8]) -> std::io::Result<()> {
    let mac =
        mac(key, path, serialized).ok_or_else(|| std::io::Error::other("invalid hmac key"))?;
    let tag = mac.finalize().into_bytes();
    write_private(path, &[&tag, serialized])?;
    // A directory made by an earlier release may be open to others.
    match path.parent() {
        Some(dir) => std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)),
        None => Ok(()),
    }
}

/// The node's cache secret, `<dir>.key` next to the cache directory (not in
/// it), created on first use.
fn node_key(path: &Path) -> Option<[u8; 32]> {
    static LOCK: Mutex<()> = Mutex::new(());
    let key_path = path.parent()?.with_extension("key");
    let _guard = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    if let Ok(bytes) = std::fs::read(&key_path) {
        if let Ok(key) = <[u8; 32]>::try_from(bytes) {
            return Some(key);
        }
    }
    let mut key = [0u8; 32];
    getrandom::fill(&mut key).ok()?;
    write_private(&key_path, &[&key]).ok()?;
    Some(key)
}

/// Writes `parts` to `path` through a new random-named file in the same
/// directory, then renames it. The directory is 0700 and the file 0600.
fn write_private(path: &Path, parts: &[&[u8]]) -> std::io::Result<()> {
    let dir = path.parent().unwrap_or(Path::new("."));
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)?;
    let mut suffix = [0u8; 8];
    getrandom::fill(&mut suffix).map_err(std::io::Error::other)?;
    let tmp = dir.join(format!(".tmp-{}", u64::from_le_bytes(suffix)));
    let written = (|| {
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)?;
        for part in parts {
            file.write_all(part)?;
        }
        file.sync_all()?;
        std::fs::rename(&tmp, path)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    written
}

/// Whether the host provides `name` under `grants`.
fn granted(name: &str, grants: Grants) -> Result<(), PrepareError> {
    let denied = |g: bool| {
        if g {
            Ok(())
        } else {
            Err(PrepareError::NotGranted(name.to_string()))
        }
    };
    if name == "atanor:cell/sql@0.1.0" || name == "atanor:cell/sql@0.2.0" {
        denied(grants.sql)
    } else if name == "atanor:cell/feed@0.2.0" {
        denied(grants.feed)
    } else if name == "atanor:cell/alarms@0.1.0" {
        denied(grants.alarms)
    } else if name == "atanor:cell/sockets@0.1.0" {
        denied(grants.sockets)
    } else if name == "atanor:cell/jobs@0.1.0" {
        denied(grants.jobs)
    } else if name == "atanor:config/secrets@0.1.0" {
        denied(grants.secrets)
    } else if name == "atanor:worker/call@0.1.0" {
        denied(grants.call)
    } else if name.starts_with("wasi:http/outgoing-handler@0.2") {
        denied(grants.http)
    } else if name.starts_with("wasi:") {
        // Provided by Wasmtime, with no authority behind them.
        Ok(())
    } else {
        Err(PrepareError::Unsupported(name.to_string()))
    }
}

struct ExportedHandlers {
    alarm: bool,
    socket: bool,
    local: bool,
    job_v1: bool,
    job_v2: bool,
    route_key: bool,
    tcp: bool,
}

fn check_contract(
    engine: &Engine,
    component: &Component,
    grants: Grants,
) -> Result<ExportedHandlers, PrepareError> {
    let component_type = component.component_type();
    for (name, item) in component_type.imports(engine) {
        if matches!(item.ty, ComponentItem::ComponentInstance(_)) {
            granted(name, grants)?;
        }
    }
    let exports = |wanted: &str| {
        component_type
            .exports(engine)
            .any(|(name, _)| name == wanted)
    };
    let handlers = ExportedHandlers {
        alarm: exports(ALARM_HANDLER),
        socket: exports(SOCKET_HANDLER),
        local: exports(SOCKET_LOCAL),
        job_v1: exports(JOB_HANDLER),
        job_v2: exports(JOB_HANDLER_V2),
        route_key: exports(ROUTE_KEY),
        tcp: exports(TCP_HANDLER),
    };
    for (needed, present, name) in [
        (grants.alarms, handlers.alarm, ALARM_HANDLER),
        (grants.sockets, handlers.socket, SOCKET_HANDLER),
        (grants.jobs, handlers.job_v1 || handlers.job_v2, JOB_HANDLER),
        (grants.route_key, handlers.route_key, ROUTE_KEY),
        (grants.tcp, handlers.tcp, TCP_HANDLER),
    ] {
        if needed && !present {
            return Err(PrepareError::MissingExport(name.to_string()));
        }
    }
    Ok(handlers)
}

fn build_linker(engine: &Engine, grants: Grants) -> Result<Linker<State>, PrepareError> {
    let other = |e: wasmtime::Error| PrepareError::Other(format!("{e:#}"));
    let mut linker = Linker::<State>::new(engine);
    wasmtime_wasi::p2::add_to_linker_async(&mut linker).map_err(other)?;
    wasmtime_wasi_http::p2::bindings::http::types::add_to_linker::<
        State,
        wasmtime_wasi_http::WasiHttp,
    >(
        &mut linker,
        &Default::default(),
        <State as wasmtime_wasi_http::WasiHttpView>::http,
    )
    .map_err(other)?;
    if grants.http {
        wasmtime_wasi_http::p2::bindings::http::outgoing_handler::add_to_linker::<
            State,
            wasmtime_wasi_http::WasiHttp,
        >(
            &mut linker,
            <State as wasmtime_wasi_http::WasiHttpView>::http,
        )
        .map_err(other)?;
    }
    if grants.sql {
        host::link_cell(&mut linker).map_err(other)?;
        host_v2::link_cell_v2(&mut linker).map_err(other)?;
    }
    if grants.feed {
        host_v2::link_feed_v2(&mut linker).map_err(other)?;
    }
    if grants.secrets {
        host::link_secrets(&mut linker).map_err(other)?;
    }
    if grants.call {
        host::link_call(&mut linker).map_err(other)?;
    }
    if grants.alarms {
        host::link_alarms(&mut linker).map_err(other)?;
    }
    if grants.sockets {
        host::link_sockets(&mut linker).map_err(other)?;
    }
    if grants.jobs {
        host::link_jobs(&mut linker).map_err(other)?;
    }
    Ok(linker)
}

/// Links the granted imports and pre-instantiates. Names the first import
/// that is not granted, so a manifest error is clear, and the handler a
/// granted binding needs but the component does not export.
pub fn prepare(compiled: &Compiled, grants: Grants) -> Result<Prepared, PrepareError> {
    let runtime = engine::runtime().ok_or_else(|| PrepareError::Other("not configured".into()))?;
    let handlers = check_contract(&runtime.engine, &compiled.component, grants)?;
    let linker = build_linker(&runtime.engine, grants)?;

    let other = |e: wasmtime::Error| PrepareError::Other(format!("{e:#}"));
    let instance_pre = linker.instantiate_pre(&compiled.component).map_err(other)?;
    let alarm = handlers
        .alarm
        .then(|| alarm::AlarmGuestPre::new(instance_pre.clone()).map(AssertUnwindSafe))
        .transpose()
        .map_err(other)?;
    let socket = handlers
        .socket
        .then(|| socket::SocketGuestPre::new(instance_pre.clone()).map(AssertUnwindSafe))
        .transpose()
        .map_err(other)?;
    let local = handlers
        .local
        .then(|| local::LocalGuestPre::new(instance_pre.clone()).map(AssertUnwindSafe))
        .transpose()
        .map_err(other)?;
    let job = if handlers.job_v2 {
        Some(JobHandlerPre::V02(AssertUnwindSafe(
            job_v2::JobV2GuestPre::new(instance_pre.clone()).map_err(other)?,
        )))
    } else if handlers.job_v1 {
        Some(JobHandlerPre::V01(AssertUnwindSafe(
            job::JobGuestPre::new(instance_pre.clone()).map_err(other)?,
        )))
    } else {
        None
    };
    let route_key = handlers
        .route_key
        .then(|| route_key::RouteKeyGuestPre::new(instance_pre.clone()).map(AssertUnwindSafe))
        .transpose()
        .map_err(other)?;
    let tcp = handlers
        .tcp
        .then(|| tcp::TcpGuestPre::new(instance_pre.clone()).map(AssertUnwindSafe))
        .transpose()
        .map_err(other)?;
    let pre = ProxyPre::new(instance_pre).map_err(other)?;
    Ok(Prepared {
        pre: AssertUnwindSafe(pre),
        alarm,
        socket,
        local,
        job,
        route_key,
        tcp,
        calls: runtime.worker_gate(),
        queued: AtomicUsize::new(0),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine;

    fn fixture(name: &str) -> Vec<u8> {
        let path = format!(
            "{}/../../test/fixtures/wasm/{name}.wasm",
            env!("CARGO_MANIFEST_DIR")
        );
        std::fs::read(&path).unwrap_or_else(|e| panic!("{path}: {e}"))
    }

    fn engine() -> &'static Engine {
        engine::configure(engine::test_settings()).unwrap();
        &engine::runtime().unwrap().engine
    }

    /// The cache directory inside `tmp`; the key file lands beside it.
    fn wasm_dir(tmp: &tempfile::TempDir) -> std::path::PathBuf {
        tmp.path().join("wasm")
    }

    /// The only `.cwasm` file in `dir`.
    fn cache_file(dir: &Path) -> std::path::PathBuf {
        let mut files: Vec<_> = std::fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().path())
            .filter(|p| p.extension().is_some_and(|e| e == "cwasm"))
            .collect();
        assert_eq!(files.len(), 1, "{files:?}");
        files.remove(0)
    }

    fn mode(path: &Path) -> u32 {
        std::fs::metadata(path).unwrap().permissions().mode() & 0o777
    }

    #[test]
    fn serialized_code_is_reused_from_disk() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = wasm_dir(&tmp);
        let bytes = fixture("hello");
        let cache = Some((dir.as_path(), "abc"));

        let (_, first) = compile(engine(), &bytes, cache).unwrap();
        let (_, second) = compile(engine(), &bytes, cache).unwrap();
        assert_eq!((first, second), (Source::Compiled, Source::Disk));
    }

    #[test]
    fn the_cache_is_private_to_the_node() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = wasm_dir(&tmp);
        // A directory left open by an earlier release is tightened.
        std::fs::create_dir(&dir).unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755)).unwrap();
        compile(engine(), &fixture("hello"), Some((&dir, "abc"))).unwrap();

        assert_eq!(mode(&dir), 0o700);
        assert_eq!(mode(&cache_file(&dir)), 0o600);
        assert_eq!(mode(&tmp.path().join("wasm.key")), 0o600);
        let names: Vec<_> = std::fs::read_dir(&dir).unwrap().collect();
        assert_eq!(names.len(), 1, "no temporary file is left");
    }

    #[test]
    fn a_digest_without_the_node_key_is_rejected() {
        use sha2::Digest;
        let tmp = tempfile::tempdir().unwrap();
        let dir = wasm_dir(&tmp);
        let bytes = fixture("hello");
        let cache = Some((dir.as_path(), "abc"));
        compile(engine(), &bytes, cache).unwrap();
        let file = cache_file(&dir);

        // Valid code behind a plain SHA-256, as anyone who can write the
        // directory can compute.
        let payload = std::fs::read(&file).unwrap().split_off(32);
        let mut forged = Sha256::digest(&payload).to_vec();
        forged.extend_from_slice(&payload);
        std::fs::write(&file, forged).unwrap();

        let (_, source) = compile(engine(), &bytes, cache).unwrap();
        assert_eq!(source, Source::Recompiled);
        let (_, source) = compile(engine(), &bytes, cache).unwrap();
        assert_eq!(source, Source::Disk, "the recompile rewrote the file");
    }

    #[test]
    fn a_file_copied_to_another_name_is_rejected() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = wasm_dir(&tmp);
        let bytes = fixture("hello");
        compile(engine(), &bytes, Some((&dir, "one"))).unwrap();
        let one = cache_file(&dir);
        let two = dir.join(
            one.file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .replace("one", "two"),
        );
        std::fs::copy(&one, &two).unwrap();

        let (_, source) = compile(engine(), &bytes, Some((&dir, "two"))).unwrap();
        assert_eq!(source, Source::Recompiled);
    }

    #[test]
    fn damaged_cache_files_are_recompiled_and_rewritten() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = wasm_dir(&tmp);
        let bytes = fixture("hello");
        let cache = Some((dir.as_path(), "abc"));
        compile(engine(), &bytes, cache).unwrap();
        let file = cache_file(&dir);
        let original = std::fs::read(&file).unwrap();

        let mut flipped = original.clone();
        let middle = flipped.len() / 2;
        flipped[middle] ^= 0xff;
        let truncated = original[..original.len() / 2].to_vec();
        for damaged in [flipped, truncated, vec![1, 2, 3], vec![]] {
            std::fs::write(&file, damaged).unwrap();
            let (_, source) = compile(engine(), &bytes, cache).unwrap();
            assert_eq!(source, Source::Recompiled);
            let (_, source) = compile(engine(), &bytes, cache).unwrap();
            assert_eq!(source, Source::Disk, "the recompile rewrote the file");
        }
    }

    #[test]
    fn a_file_for_another_key_is_not_used() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = wasm_dir(&tmp);
        let bytes = fixture("hello");
        compile(engine(), &bytes, Some((&dir, "one"))).unwrap();
        let (_, source) = compile(engine(), &bytes, Some((&dir, "two"))).unwrap();
        assert_eq!(source, Source::Compiled);
    }

    #[test]
    fn invalid_bytes_are_an_error() {
        assert!(compile(engine(), b"not a component", None).is_err());
    }

    fn with_grant(mut base: Grants, f: impl FnOnce(&mut Grants)) -> Grants {
        f(&mut base);
        base
    }

    fn grant_cases() -> Vec<(&'static str, Grants, bool)> {
        let none = Grants::default();
        let sql = with_grant(none, |g| g.sql = true);
        let all = Grants {
            sql: true,
            secrets: true,
            call: true,
            http: true,
            alarms: true,
            sockets: true,
            jobs: false,
            feed: false,
            route_key: false,
            tcp: false,
        };
        vec![
            ("hello", none, true),
            ("cell", none, false),
            ("cell", sql, true),
            ("secret", sql, false),
            ("secret", with_grant(none, |g| g.secrets = true), true),
            ("caller", with_grant(none, |g| g.call = true), true),
            ("outbound", none, false),
            ("outbound", with_grant(none, |g| g.http = true), true),
            ("sneaky", with_grant(sql, |g| g.secrets = true), false),
            ("sneaky", all, true),
            ("alarm", none, false),
            ("alarm", sql, false),
            ("alarm", with_grant(sql, |g| g.alarms = true), true),
            ("socket", sql, false),
            ("socket", with_grant(sql, |g| g.sockets = true), true),
            ("sneaky", with_grant(all, |g| g.alarms = true), true),
            ("job", none, false),
            ("job", sql, false),
            ("job", with_grant(sql, |g| g.jobs = true), true),
        ]
    }

    #[test]
    fn imports_need_their_grants() {
        for (guest, grants, ok) in grant_cases() {
            let (compiled, _) = compile(engine(), &fixture(guest), None).unwrap();
            let result = prepare(&compiled, grants);
            assert_eq!(
                result.is_ok(),
                ok,
                "{guest} with {grants:?}: {:?}",
                result.err()
            );
        }
    }

    #[test]
    fn the_refusal_names_the_import() {
        let (compiled, _) = compile(engine(), &fixture("cell"), None).unwrap();
        match prepare(&compiled, Grants::default()) {
            Err(PrepareError::NotGranted(name)) => assert_eq!(name, "atanor:cell/sql@0.1.0"),
            other => panic!("{:?}", other.err()),
        }
    }

    #[test]
    fn granted_jobs_need_their_handler() {
        let (compiled, _) = compile(engine(), &fixture("cell"), None).unwrap();
        let sql = Grants {
            sql: true,
            ..Grants::default()
        };
        match prepare(&compiled, Grants { jobs: true, ..sql }) {
            Err(PrepareError::MissingExport(name)) => {
                assert_eq!(name, "atanor:worker/job-handler@0.1.0")
            }
            other => panic!("{:?}", other.err()),
        }
    }

    #[test]
    fn granted_alarms_and_sockets_need_their_handlers() {
        let (compiled, _) = compile(engine(), &fixture("cell"), None).unwrap();
        let sql = Grants {
            sql: true,
            ..Grants::default()
        };
        match prepare(
            &compiled,
            Grants {
                alarms: true,
                ..sql
            },
        ) {
            Err(PrepareError::MissingExport(name)) => {
                assert_eq!(name, "atanor:worker/alarm-handler@0.1.0")
            }
            other => panic!("{:?}", other.err()),
        }
        match prepare(
            &compiled,
            Grants {
                sockets: true,
                ..sql
            },
        ) {
            Err(PrepareError::MissingExport(name)) => {
                assert_eq!(name, "atanor:worker/socket-handler@0.1.0")
            }
            other => panic!("{:?}", other.err()),
        }
    }

    #[test]
    fn exported_handlers_are_found() {
        let sql = Grants {
            sql: true,
            ..Grants::default()
        };
        let cases = [
            ("hello", Grants::default(), false, false, false),
            (
                "alarm",
                Grants {
                    alarms: true,
                    ..sql
                },
                true,
                false,
                false,
            ),
            (
                "socket",
                Grants {
                    sockets: true,
                    ..sql
                },
                false,
                true,
                false,
            ),
            (
                "channel",
                Grants {
                    sockets: true,
                    ..sql
                },
                false,
                true,
                true,
            ),
            ("job", Grants { jobs: true, ..sql }, false, false, false),
        ];
        for (guest, grants, alarm, socket, local) in cases {
            let (compiled, _) = compile(engine(), &fixture(guest), None).unwrap();
            let prepared = prepare(&compiled, grants).unwrap();
            let found = (
                prepared.alarm.is_some(),
                prepared.socket.is_some(),
                prepared.local.is_some(),
            );
            assert_eq!(found, (alarm, socket, local), "{guest}");
        }
    }

    #[test]
    fn a_component_without_the_handler_is_refused() {
        let empty = wat::parse_str("(component)").unwrap();
        let (compiled, _) = compile(engine(), &empty, None).unwrap();
        assert!(matches!(
            prepare(&compiled, Grants::default()),
            Err(PrepareError::Other(_))
        ));
    }

    #[test]
    fn wit_020_imports_and_exports_enforce_grants() {
        let sql = Grants {
            sql: true,
            ..Grants::default()
        };

        // sql@0.2.0 needs sql grant.
        let (cell_v2, _) = compile(engine(), &fixture("cell_v2"), None).unwrap();
        assert!(matches!(
            prepare(&cell_v2, Grants::default()),
            Err(PrepareError::NotGranted(ref name)) if name == "atanor:cell/sql@0.2.0"
        ));
        assert!(prepare(&cell_v2, sql).is_ok());

        // route_key grant requires atanor:worker/route-key@0.2.0 export.
        assert!(matches!(
            prepare(&cell_v2, Grants { route_key: true, ..sql }),
            Err(PrepareError::MissingExport(ref name)) if name == "atanor:worker/route-key@0.2.0"
        ));

        // feed@0.2.0 requires feed grant in addition to sql.
        let (feed_v2, _) = compile(engine(), &fixture("feed_v2"), None).unwrap();
        assert!(matches!(
            prepare(&feed_v2, sql),
            Err(PrepareError::NotGranted(ref name)) if name == "atanor:cell/feed@0.2.0"
        ));
        assert!(prepare(&feed_v2, Grants { feed: true, ..sql }).is_ok());

        // job-handler@0.2.0 satisfies jobs grant with V02 handler.
        let (job_v2, _) = compile(engine(), &fixture("job_v2"), None).unwrap();
        let prepared = prepare(&job_v2, Grants { jobs: true, ..sql }).unwrap();
        assert!(matches!(prepared.job, Some(JobHandlerPre::V02(_))));

        // route-key@0.2.0 satisfies route_key grant.
        let (routed_v2, _) = compile(engine(), &fixture("routed_v2"), None).unwrap();
        let prepared = prepare(
            &routed_v2,
            Grants {
                route_key: true,
                ..sql
            },
        )
        .unwrap();
        assert!(prepared.route_key.is_some());
    }

    #[test]
    fn tcp_handler_020_enforces_export_grant() {
        let sql = Grants {
            sql: true,
            ..Grants::default()
        };
        let (cell_v2, _) = compile(engine(), &fixture("cell_v2"), None).unwrap();
        assert!(matches!(
            prepare(&cell_v2, Grants { tcp: true, ..sql }),
            Err(PrepareError::MissingExport(ref name)) if name == "atanor:worker/tcp-handler@0.2.0"
        ));
        let (tcp_v2, _) = compile(engine(), &fixture("tcp_v2"), None).unwrap();
        let prepared = prepare(&tcp_v2, Grants { tcp: true, ..sql }).unwrap();
        assert!(prepared.tcp.is_some());
    }
}
