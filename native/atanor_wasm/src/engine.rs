//! The shared Wasmtime engine, the thread pool that runs guests and the
//! epoch ticker.
//!
//! Guests run on threads this crate owns, never on BEAM schedulers. A thread
//! runs one guest at a time, so a runaway guest costs one pool slot until its
//! limit stops it. The ticker is its own thread, so no guest can delay it.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::Duration;
use tokio::sync::Semaphore;

use rustler::NifMap;
use wasmtime::{Config, Engine, InstanceAllocationStrategy, OptLevel, PoolingAllocationConfig};

use crate::admission::{Gate, Parking, Running, Slot};
use crate::guest::{self, Job};
use crate::stats;

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Cpu {
    /// CPU time of the pool thread, checked at every epoch tick.
    Epoch,
    /// Wasmtime fuel, consumed by every instruction.
    Fuel,
}

#[derive(NifMap, Clone, PartialEq)]
pub struct Settings {
    /// Guests that run at once; a waiting guest does not count.
    pub threads: usize,
    /// Calls in flight that are not waiting: the pool threads that serve them.
    pub max_calls: usize,
    /// Guests that wait without holding a call slot or a pool thread. Each has its own
    /// thread and instance slot, so this adds to `max_calls` in the pool.
    pub max_waiting: usize,
    /// Calls a worker's guests make to other workers, in flight at once.
    pub max_nested_calls: usize,
    /// Calls of one worker in flight at once, queued included.
    pub worker_calls: usize,
    pub queue: usize,
    /// Calls of one worker that may wait in `queue`; the rest of the queue is for the others.
    pub worker_queue: usize,
    pub tick_ms: u64,
    pub cpu: String,
    /// Reuse pre-mapped slots for instances instead of mapping memory for every call.
    pub pooling: bool,
    /// Largest linear memory a guest may have, the ceiling of `memory_bytes`.
    pub max_memory_bytes: u64,
    pub table_elements: u64,
}

/// What one store may hold at most; `guest::Limiter` enforces the same numbers.
pub const INSTANCES: u32 = 8;
pub const TABLES: u32 = 16;
pub const MEMORIES: u32 = 8;

pub struct Runtime {
    pub engine: Engine,
    pub cpu: Cpu,
    settings: Settings,
    queue: Arc<Queue>,
    permits: Arc<Semaphore>,
    nested: Arc<Gate>,
}

impl Runtime {
    /// The busy calls of one worker's prepared component.
    pub fn worker_gate(&self) -> Arc<Gate> {
        Gate::new(self.settings.worker_calls)
    }
}

static RUNTIME: OnceLock<Runtime> = OnceLock::new();

pub fn runtime() -> Option<&'static Runtime> {
    RUNTIME.get()
}

/// The calls that hold a store at once: running or queued ones, waiting ones and nested ones.
fn instances(settings: &Settings) -> Option<usize> {
    settings
        .max_calls
        .checked_add(settings.max_waiting)?
        .checked_add(settings.max_nested_calls)
}

/// A call holds one store from its start to its end, waiting or not, so the pool has a slot
/// for each call that may be in flight.
fn pool(settings: &Settings) -> Result<PoolingAllocationConfig, String> {
    let total = instances(settings).ok_or_else(|| "instance count overflow".to_string())?;
    let threads = u32::try_from(total).map_err(|_| "instance count exceeds u32".to_string())?;
    let core_instances = threads
        .checked_mul(INSTANCES)
        .ok_or_else(|| "core instance count overflow".to_string())?;
    let memories = threads
        .checked_mul(MEMORIES)
        .ok_or_else(|| "memory count overflow".to_string())?;
    let tables = threads
        .checked_mul(TABLES)
        .ok_or_else(|| "table count overflow".to_string())?;
    let max_memory_size = usize::try_from(settings.max_memory_bytes.min(1 << 32))
        .map_err(|_| "max_memory_bytes exceeds usize".to_string())?;
    let table_elements = usize::try_from(settings.table_elements)
        .map_err(|_| "table_elements exceeds usize".to_string())?;

    let mut pool = PoolingAllocationConfig::new();
    pool.total_component_instances(threads)
        .total_core_instances(core_instances)
        .total_memories(memories)
        .total_tables(tables)
        .total_stacks(threads)
        .max_core_instances_per_component(INSTANCES)
        .max_memories_per_component(MEMORIES)
        .max_tables_per_component(TABLES)
        .max_memory_size(max_memory_size)
        .table_elements(table_elements);
    Ok(pool)
}

fn engine(cpu: Cpu, settings: &Settings) -> Result<Engine, String> {
    let mut config = Config::new();
    config
        .wasm_component_model(true)
        .epoch_interruption(true)
        .consume_fuel(cpu == Cpu::Fuel)
        .wasm_backtrace_max_frames(None)
        .cranelift_opt_level(OptLevel::Speed);
    if settings.pooling {
        config.allocation_strategy(InstanceAllocationStrategy::Pooling(pool(settings)?));
    }
    Engine::new(&config).map_err(|e| {
        if settings.pooling {
            let count = instances(settings).unwrap_or(usize::MAX);
            format!(
                "{e}; the pooling allocator reserves address space for {count} calls: lower max_calls, max_waiting and max_nested_calls, or set pooling: false"
            )
        } else {
            e.to_string()
        }
    })
}

fn validate_settings(settings: &Settings) -> Result<Cpu, String> {
    let cpu = match settings.cpu.as_str() {
        "epoch" => Cpu::Epoch,
        "fuel" => Cpu::Fuel,
        other => return Err(format!("unknown cpu mode {other:?}")),
    };
    if settings.threads == 0
        || settings.max_calls < settings.threads
        || settings.max_nested_calls == 0
        || settings.max_waiting == 0
        || settings.worker_calls == 0
        || settings.queue == 0
        || settings.worker_queue == 0
        || settings.tick_ms == 0
        || settings.max_memory_bytes == 0
        || settings.table_elements == 0
    {
        return Err(
            "threads, max_nested_calls, max_waiting, worker_calls, queue, worker_queue, tick_ms, max_memory_bytes and table_elements must be positive, and max_calls at least threads".into(),
        );
    }
    Ok(cpu)
}

fn spawn_threads(
    engine: Engine,
    queue: &Arc<Queue>,
    permits: &Arc<Semaphore>,
    settings: &Settings,
) -> Result<(), String> {
    let tick = Duration::from_millis(settings.tick_ms);
    std::thread::Builder::new()
        .name("atanor-wasm-ticker".into())
        .spawn(move || loop {
            std::thread::sleep(tick);
            engine.increment_epoch();
        })
        .map_err(|e| e.to_string())?;

    let total_workers = settings
        .max_calls
        .checked_add(settings.max_waiting)
        .ok_or_else(|| "worker thread count overflow".to_string())?;
    for i in 0..total_workers {
        let rt = current_thread()?;
        let queue = queue.clone();
        let permits = permits.clone();
        std::thread::Builder::new()
            .name(format!("atanor-wasm-{i}"))
            .spawn(move || worker(rt, queue, permits))
            .map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// Starts the engine, the pool and the ticker once per VM. Configuring again
/// with the same settings is a no-op.
pub fn configure(settings: Settings) -> Result<(), String> {
    let cpu = validate_settings(&settings)?;
    if let Some(running) = RUNTIME.get() {
        return if running.settings == settings {
            Ok(())
        } else {
            Err("already configured differently".into())
        };
    }

    let engine = engine(cpu, &settings)?;
    let waiting = Gate::new(settings.max_waiting);
    let queue = Arc::new(Queue::new(settings.max_calls, waiting));
    let permits = Arc::new(Semaphore::new(settings.threads));

    let runtime = Runtime {
        engine: engine.clone(),
        cpu,
        settings: settings.clone(),
        queue: queue.clone(),
        permits: permits.clone(),
        nested: Gate::new(settings.max_nested_calls),
    };
    if RUNTIME.set(runtime).is_err() {
        return Ok(());
    }

    spawn_threads(engine, &queue, &permits, &settings)
}

/// Whether a call may queue: the queue has room and its worker has not used its share. The share
/// is below the queue, so a worker that floods the queue leaves `queue - share` places for the others.
pub fn admits(queued: usize, queue: usize, worker_queued: usize, share: usize) -> bool {
    queued < queue && worker_queued < share
}

/// Jobs waiting for a pool thread. An idle thread sleeps on the condition and a new job wakes
/// exactly one, so a pool far larger than its load costs no wake-up chain per job.
///
/// The pool has `max_waiting` threads more than `max_calls`: a job is taken only while fewer than
/// `max_calls` calls are busy, and a call that waits is not busy, so its thread is not
/// counted and another call may use the pool in the meantime. A job is also taken only while its
/// worker has fewer than `worker_calls` busy calls; a job of a worker at its limit stays queued
/// and the next one may pass it.
pub struct Queue {
    jobs: Mutex<VecDeque<Job>>,
    ready: Condvar,
    /// Calls on a pool thread that are not waiting.
    busy: AtomicUsize,
    /// Jobs in `jobs`, readable without the lock.
    queued: AtomicUsize,
    capacity: usize,
    /// Where a busy call may wait without its slot (`Parker`).
    waiting: Arc<Gate>,
}

impl Queue {
    pub fn new(capacity: usize, waiting: Arc<Gate>) -> Self {
        Queue {
            jobs: Mutex::default(),
            ready: Condvar::new(),
            busy: AtomicUsize::new(0),
            queued: AtomicUsize::new(0),
            capacity,
            waiting,
        }
    }

    /// Adds a job unless `limit` are already waiting or its worker has `share` queued.
    fn push(&self, job: Job, limit: usize, share: usize) -> bool {
        let mut jobs = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        if !admits(jobs.len(), limit, job.pre.queued.load(SeqCst), share) {
            return false;
        }
        job.pre.queued.fetch_add(1, SeqCst);
        jobs.push_back(job);
        self.queued.fetch_add(1, SeqCst);
        drop(jobs);
        self.ready.notify_one();
        true
    }

    /// The next job whose worker has a call to spare, once fewer than `capacity` calls are busy.
    /// The call is busy from here and holds a slot of its worker until it ends.
    fn pop(self: &Arc<Self>) -> Job {
        let mut jobs = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            if self.busy.load(SeqCst) < self.capacity {
                let ready = jobs.iter().enumerate().find_map(|(at, job)| {
                    let parking = Parking {
                        waiting: self.waiting.clone(),
                        pool: self.clone(),
                    };
                    job.pre.calls.enter_parkable(parking).map(|slot| (at, slot))
                });
                if let Some((at, slot)) = ready {
                    if let Some(mut job) = jobs.remove(at) {
                        job.pre.queued.fetch_sub(1, SeqCst);
                        job.slot = Some(slot);
                        self.queued.fetch_sub(1, SeqCst);
                        self.busy.fetch_add(1, SeqCst);
                        return job;
                    }
                }
            }
            jobs = self.ready.wait(jobs).unwrap_or_else(|e| e.into_inner());
        }
    }

    /// A busy call waits or ends: a queued job may take its place.
    pub fn leave(&self) {
        self.busy.fetch_sub(1, SeqCst);
        if self.queued.load(SeqCst) > 0 {
            // Taking the lock orders this wake-up after a thread that is about to sleep.
            drop(self.jobs.lock().unwrap_or_else(|e| e.into_inner()));
            self.ready.notify_one();
        }
    }

    /// A waiting call runs again; it was admitted, so it is not refused.
    pub fn enter(&self) {
        self.busy.fetch_add(1, SeqCst);
    }

    #[cfg(test)]
    pub fn busy(&self) -> usize {
        self.busy.load(SeqCst)
    }
}

fn worker(rt: tokio::runtime::Runtime, queue: Arc<Queue>, permits: Arc<Semaphore>) {
    loop {
        let job = queue.pop();
        stats::QUEUED.fetch_sub(1, std::sync::atomic::Ordering::Relaxed);
        serve(&rt, permits.clone(), job);
        queue.leave();
    }
}

fn current_thread() -> Result<tokio::runtime::Runtime, String> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())
}

/// Runs one call to its end. The guest runs only while it holds one of the `threads` permits.
fn serve(rt: &tokio::runtime::Runtime, permits: Arc<Semaphore>, job: Job) {
    let (pid, tag) = (job.pid, job.tag);
    let parker = job.slot.as_ref().and_then(Slot::parker);
    if !survives(|| rt.block_on(Running::new(permits, parker, guest::run(job)))) {
        guest::report_panic(&pid, tag);
    }
}

/// Runs `f`; false when it panicked. A pool thread must outlive a panic, or the pool shrinks for good.
fn survives(f: impl FnOnce()) -> bool {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).is_ok()
}

/// Why a call was refused.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Refusal {
    /// The queue for the pool threads is full (`queue`).
    QueueFull,
    /// A call a guest made to another worker found `max_nested_calls` in flight.
    NestedCalls,
}

/// Admits a call and queues it, or refuses it so overload is visible to callers. A queued call waits
/// for a pool thread and for its worker to have a call to spare (`worker_calls`; see `Queue`). A call that
/// a guest made to another worker gets a thread of its own, up to `max_nested_calls`: its caller
/// is waiting for it, so it cannot wait for a pool thread behind its caller.
pub fn submit(mut job: Job) -> Result<(), Refusal> {
    let runtime = runtime().ok_or(Refusal::QueueFull)?;
    if job.limits.nested {
        let Some(slot) = runtime.nested.enter() else {
            stats::bump(&stats::REJECTED);
            return Err(Refusal::NestedCalls);
        };
        job.slot = Some(slot);
        let Ok(rt) = current_thread() else {
            stats::bump(&stats::REJECTED);
            return Err(Refusal::NestedCalls);
        };
        let permits = runtime.permits.clone();
        let spawned = std::thread::Builder::new()
            .name("atanor-wasm-nested".into())
            .spawn(move || serve(&rt, permits, job));
        return spawned.map(|_| ()).map_err(|_| {
            stats::bump(&stats::REJECTED);
            Refusal::NestedCalls
        });
    }
    stats::QUEUED.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    if runtime
        .queue
        .push(job, runtime.settings.queue, runtime.settings.worker_queue)
    {
        Ok(())
    } else {
        stats::QUEUED.fetch_sub(1, std::sync::atomic::Ordering::Relaxed);
        stats::bump(&stats::REJECTED);
        Err(Refusal::QueueFull)
    }
}

/// The settings the unit tests share, so that the first test to configure decides for all.
#[cfg(test)]
pub fn test_settings() -> Settings {
    Settings {
        threads: 1,
        max_calls: 1,
        max_nested_calls: 1,
        max_waiting: 1,
        worker_calls: 1,
        queue: 1,
        worker_queue: 1,
        tick_ms: 10,
        cpu: "epoch".into(),
        pooling: true,
        max_memory_bytes: 64 << 20,
        table_elements: 100_000,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn configuring_again_needs_the_same_settings() {
        let settings = test_settings();
        configure(settings.clone()).unwrap();
        assert!(configure(settings.clone()).is_ok());
        assert!(configure(Settings {
            threads: 2,
            ..settings
        })
        .is_err());
    }

    use proptest::prelude::*;

    proptest! {
        /// A worker that floods the queue never makes another worker, which has queued less than the
        /// part of the queue reserved from the flood, get refused.
        #[test]
        fn a_noisy_worker_leaves_room_for_the_others(
            queue in 2usize..40,
            steps in proptest::collection::vec((any::<bool>(), any::<bool>()), 0..200),
        ) {
            let share = queue - queue / 4;
            let reserve = queue - share;
            let (mut noisy, mut quiet) = (0usize, 0usize);
            for (push, by_noisy) in steps {
                if !push {
                    if by_noisy { noisy = noisy.saturating_sub(1) } else { quiet = quiet.saturating_sub(1) }
                    continue;
                }
                if by_noisy {
                    if admits(noisy + quiet, queue, noisy, share) { noisy += 1 }
                } else {
                    let admitted = admits(noisy + quiet, queue, quiet, queue);
                    prop_assert!(quiet >= reserve || admitted, "refused at {quiet} of {reserve} reserved");
                    if admitted { quiet += 1 }
                }
            }
        }
    }

    #[test]
    fn a_share_of_the_whole_queue_lets_one_worker_fill_it() {
        // The mutation the property catches: no share, so the flood takes every place.
        let queue = 8;
        let noisy = (0..queue).filter(|&n| admits(n, queue, n, queue)).count();
        assert_eq!(noisy, queue);
        assert!(!admits(noisy, queue, 0, queue));
        // With a share of three quarters, six are taken and two places stay for the others.
        assert!(!admits(6, queue, 6, queue - queue / 4) && admits(6, queue, 0, queue));
    }

    #[test]
    fn a_panic_is_contained() {
        assert!(survives(|| ()));
        assert!(!survives(|| panic!("on purpose")));
    }

    #[test]
    fn bad_settings_are_refused() {
        let ok = test_settings();
        assert!(configure(Settings {
            cpu: "magic".into(),
            ..ok.clone()
        })
        .is_err());
        assert!(configure(Settings { threads: 0, ..ok }).is_err());
    }
}
