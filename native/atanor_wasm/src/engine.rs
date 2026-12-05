//! The shared Wasmtime engine, the fixed worker thread pool that runs guests,
//! and the epoch ticker.
//!
//! Guests run on `threads` pinned OS worker threads this crate owns, never on
//! BEAM schedulers. Each worker thread runs a single-threaded Tokio `LocalSet`,
//! so at most `threads` guests execute CPU instructions at once while waiting
//! guests park across `.await` without holding a worker slot. Nested calls run
//! on the same bounded pool without spawning extra OS threads and without
//! waiting behind their callers. The ticker is its own thread, so no guest can
//! delay it.

use std::collections::VecDeque;
use std::future::Future;
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed, Ordering::SeqCst};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use rustler::NifMap;
use tokio::sync::Notify;
use wasmtime::{Config, Engine, InstanceAllocationStrategy, OptLevel, PoolingAllocationConfig};

use crate::admission::{Gate, Parker, Parking, Running, Slot, WorkerLoad};
use crate::guest::{self, CpuMeter, Job};
use crate::host::TargetPid;
use crate::stats;

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Cpu {
    /// Active CPU slices of the pinned worker thread, checked at every epoch tick.
    Epoch,
    /// Wasmtime fuel, consumed by every instruction.
    Fuel,
}

#[derive(NifMap, Clone, PartialEq)]
pub struct Settings {
    /// Pinned OS worker threads and maximum guests executing CPU at once.
    pub threads: usize,
    /// Calls in flight that are not waiting.
    pub max_calls: usize,
    /// Guests that wait without holding a call slot (`max_calls` / `worker_calls`).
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
    queue: Arc<DispatchQueue<Job>>,
    nested_queue: Arc<NestedQueue<Job>>,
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

fn spawn_ticker(engine: Engine, tick_ms: u64) -> Result<(), String> {
    let tick = Duration::from_millis(tick_ms);
    std::thread::Builder::new()
        .name("atanor-wasm-ticker".into())
        .spawn(move || loop {
            std::thread::sleep(tick);
            engine.increment_epoch();
        })
        .map(|_| ())
        .map_err(|e| e.to_string())
}

fn spawn_workers<T: PoolTask>(
    threads: usize,
    queue: &Arc<DispatchQueue<T>>,
    nested: &Arc<NestedQueue<T>>,
) -> Result<(), String> {
    for i in 0..threads {
        let rt = current_thread()?;
        let queue = queue.clone();
        let nested = nested.clone();
        std::thread::Builder::new()
            .name(format!("atanor-wasm-{i}"))
            .spawn(move || worker(rt, queue, nested))
            .map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// Starts the engine, the fixed worker pool and the ticker once per VM.
/// Configuring again with the same settings is a no-op.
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
    let state = Arc::new(Queue::new(settings.max_calls, waiting));
    let queue = Arc::new(DispatchQueue::new(state));
    let nested_queue = Arc::new(NestedQueue::new());

    let runtime = Runtime {
        engine: engine.clone(),
        cpu,
        settings: settings.clone(),
        queue: queue.clone(),
        nested_queue: nested_queue.clone(),
        nested: Gate::new(settings.max_nested_calls),
    };
    if RUNTIME.set(runtime).is_err() {
        return Ok(());
    }

    spawn_ticker(engine, settings.tick_ms)?;
    spawn_workers(settings.threads, &queue, &nested_queue)
}

/// Whether a call may queue: the queue has room and its worker has not used its share. The share
/// is below the queue, so a worker that floods the queue leaves `queue - share` places for the others.
pub fn admits(queued: usize, queue: usize, worker_queued: usize, share: usize) -> bool {
    queued < queue && worker_queued < share
}

/// Shared concurrency accounting and wakeup signal for the pool queue.
///
/// Tracks busy (non-waiting) calls against `capacity` (`max_calls`), queued calls,
/// and the `waiting` gate used by `Parker` to lend a call slot while a guest awaits I/O.
pub struct Queue {
    ready: Notify,
    /// Workers currently registered in `wait_for_work`; avoids `Notify` contention when zero.
    sleeping: AtomicUsize,
    /// Active calls that are not parked in `waiting`.
    busy: AtomicUsize,
    /// Jobs currently queued, readable without the queue lock.
    queued: AtomicUsize,
    capacity: usize,
    /// Where a busy call may wait without its slot (`Parker`).
    waiting: Arc<Gate>,
}

impl Queue {
    pub fn new(capacity: usize, waiting: Arc<Gate>) -> Self {
        Queue {
            ready: Notify::new(),
            sleeping: AtomicUsize::new(0),
            busy: AtomicUsize::new(0),
            queued: AtomicUsize::new(0),
            capacity,
            waiting,
        }
    }

    fn wake_one(&self) {
        if self.sleeping.load(SeqCst) > 0 {
            self.ready.notify_one();
        }
    }

    /// A busy call waits or ends: a queued job may take its place.
    pub fn leave(&self) {
        self.busy.fetch_sub(1, SeqCst);
        if self.queued.load(SeqCst) > 0 {
            self.wake_one();
        }
    }

    /// A waiting call runs again; it was admitted, so it is not refused.
    pub fn enter(&self) {
        self.busy.fetch_add(1, SeqCst);
    }

    fn has_potential_work(&self) -> bool {
        self.queued.load(SeqCst) > 0 && self.busy.load(SeqCst) < self.capacity
    }

    #[cfg(test)]
    pub fn busy(&self) -> usize {
        self.busy.load(SeqCst)
    }
}

struct SleepGuard<'a>(&'a Queue);

impl<'a> SleepGuard<'a> {
    fn enter(queue: &'a Queue) -> Self {
        queue.sleeping.fetch_add(1, SeqCst);
        Self(queue)
    }
}

impl Drop for SleepGuard<'_> {
    fn drop(&mut self) {
        self.0.sleeping.fetch_sub(1, SeqCst);
    }
}

trait PoolTask: Send + 'static {
    type PanicCtx: Send + 'static;
    type Fut: Future<Output = ()> + Unpin + 'static;

    fn worker_calls(&self) -> &Arc<Gate>;
    fn worker_queued(&self) -> &AtomicUsize;
    fn set_slot(&mut self, slot: Slot);
    fn parker(&self) -> Option<Parker>;
    fn panic_ctx(&self) -> Self::PanicCtx;
    fn report_panic(ctx: Self::PanicCtx);
    fn into_future(self, meter: Arc<CpuMeter>) -> Self::Fut;
    fn on_popped(&self) {}
}

impl PoolTask for Job {
    type PanicCtx = (TargetPid, u64);
    type Fut = std::pin::Pin<Box<dyn Future<Output = ()>>>;

    fn worker_calls(&self) -> &Arc<Gate> {
        &self.pre.calls
    }

    fn worker_queued(&self) -> &AtomicUsize {
        &self.pre.queued
    }

    fn set_slot(&mut self, slot: Slot) {
        self.slot = Some(slot);
    }

    fn parker(&self) -> Option<Parker> {
        self.slot.as_ref().and_then(Slot::parker)
    }

    fn panic_ctx(&self) -> Self::PanicCtx {
        (self.target.clone(), self.tag)
    }

    fn report_panic((target, tag): Self::PanicCtx) {
        let pid = target.get();
        guest::report_panic(&pid, tag);
    }

    fn into_future(self, meter: Arc<CpuMeter>) -> Self::Fut {
        Box::pin(guest::run(self, meter))
    }

    fn on_popped(&self) {
        stats::QUEUED.fetch_sub(1, Relaxed);
    }
}

/// Regular queued jobs guarded by `max_calls`, `worker_calls`, `queue`, and `worker_queue`.
struct DispatchQueue<T> {
    state: Arc<Queue>,
    jobs: Mutex<VecDeque<T>>,
}

impl<T: PoolTask> DispatchQueue<T> {
    fn new(state: Arc<Queue>) -> Self {
        Self {
            state,
            jobs: Mutex::default(),
        }
    }

    /// Adds a job unless `limit` are already waiting or its worker has `share` queued.
    fn push(&self, job: T, limit: usize, share: usize) -> bool {
        let mut jobs = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        if !admits(jobs.len(), limit, job.worker_queued().load(SeqCst), share) {
            return false;
        }
        job.worker_queued().fetch_add(1, SeqCst);
        jobs.push_back(job);
        self.state.queued.fetch_add(1, SeqCst);
        drop(jobs);
        self.state.wake_one();
        true
    }

    /// Pops the next runnable job whose worker has a call slot available, returning
    /// whether additional queued work may still be poppable by another worker.
    fn try_pop(&self) -> Option<(T, bool)> {
        if self.state.queued.load(SeqCst) == 0
            || self.state.busy.load(SeqCst) >= self.state.capacity
        {
            return None;
        }
        let mut jobs = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        if self.state.busy.load(SeqCst) >= self.state.capacity {
            return None;
        }
        let ready = jobs.iter().enumerate().find_map(|(at, job)| {
            let parking = Parking {
                waiting: self.state.waiting.clone(),
                pool: self.state.clone(),
            };
            job.worker_calls()
                .enter_parkable(parking)
                .map(|slot| (at, slot))
        });
        let (at, slot) = ready?;
        let mut job = jobs.remove(at)?;
        job.worker_queued().fetch_sub(1, SeqCst);
        job.set_slot(slot);
        self.state.queued.fetch_sub(1, SeqCst);
        let busy_after = self.state.busy.fetch_add(1, SeqCst) + 1;
        let more = !jobs.is_empty() && busy_after < self.state.capacity;
        Some((job, more))
    }
}

/// Priority queue for nested guest-to-guest calls (bounded externally by `Runtime::nested`).
///
/// Nested calls bypass `DispatchQueue` and `max_calls` so a callee can never deadlock
/// behind its waiting caller, and they run on the same `threads` pinned workers.
struct NestedQueue<T> {
    jobs: Mutex<VecDeque<T>>,
    pending: AtomicUsize,
    ready: Notify,
}

impl<T> NestedQueue<T> {
    fn new() -> Self {
        Self {
            jobs: Mutex::default(),
            pending: AtomicUsize::new(0),
            ready: Notify::new(),
        }
    }

    fn push(&self, job: T, regular: &Queue) {
        let mut jobs = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        jobs.push_back(job);
        self.pending.fetch_add(1, SeqCst);
        drop(jobs);
        // Wake an idle worker immediately if one is sleeping, and a busy worker otherwise.
        regular.wake_one();
        self.ready.notify_one();
    }

    fn try_pop(&self) -> Option<(T, bool)> {
        if self.pending.load(SeqCst) == 0 {
            return None;
        }
        let mut jobs = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        let job = jobs.pop_front()?;
        let prev = self.pending.fetch_sub(1, SeqCst);
        Some((job, prev > 1))
    }

    fn has_pending(&self) -> bool {
        self.pending.load(SeqCst) > 0
    }
}

struct BusyGuard(Arc<Queue>);

impl Drop for BusyGuard {
    fn drop(&mut self) {
        self.0.leave();
    }
}

fn spawn_task<T: PoolTask>(job: T, queue: Option<Arc<Queue>>, load: WorkerLoad) {
    let panic_ctx = job.panic_ctx();
    let parker = job.parker();
    let meter = Arc::new(CpuMeter::new());
    let running = Running::new(parker, meter.clone(), load, job.into_future(meter));
    tokio::task::spawn_local(async move {
        let busy = queue.map(BusyGuard);
        let result = running.await;
        drop(busy);
        if result.is_err() {
            T::report_panic(panic_ctx);
        }
    });
}

fn try_drain_nested<T: PoolTask>(
    queue: &Arc<DispatchQueue<T>>,
    nested: &Arc<NestedQueue<T>>,
    load: &WorkerLoad,
) -> bool {
    let Some((job, more)) = nested.try_pop() else {
        return false;
    };
    if more {
        queue.state.wake_one();
        nested.ready.notify_one();
    }
    spawn_task(job, None, load.clone());
    true
}

fn try_drain_regular<T: PoolTask>(queue: &Arc<DispatchQueue<T>>, load: &WorkerLoad) -> bool {
    let Some((job, more)) = queue.try_pop() else {
        return false;
    };
    job.on_popped();
    if more {
        queue.state.wake_one();
    }
    spawn_task(job, Some(queue.state.clone()), load.clone());
    true
}

async fn wait_for_work<T: PoolTask>(
    queue: &Arc<DispatchQueue<T>>,
    nested: &Arc<NestedQueue<T>>,
    load: &WorkerLoad,
) {
    let _sleep = SleepGuard::enter(&queue.state);
    let notified = queue.state.ready.notified();
    tokio::pin!(notified);
    notified.as_mut().enable();

    if try_drain_nested(queue, nested, load) || try_drain_regular(queue, load) {
        drop(_sleep);
        tokio::task::yield_now().await;
        return;
    }
    notified.await;
    drop(_sleep);
    // If a parked task on this thread woke and became CPU-active before we exited,
    // forward the wakeup so an idle sibling worker picks up the queued work.
    if load.active() > 0 && (queue.state.has_potential_work() || nested.has_pending()) {
        queue.state.wake_one();
    }
}

async fn wait_while_busy<T: PoolTask>(nested: &Arc<NestedQueue<T>>, load: &WorkerLoad) {
    let free = load.free_notify().notified();
    let nest = nested.ready.notified();
    tokio::pin!(free);
    tokio::pin!(nest);
    free.as_mut().enable();
    nest.as_mut().enable();

    if load.active() == 0 || nested.has_pending() {
        return;
    }
    tokio::select! {
        biased;
        () = nest => {}
        () = free => {}
    }
}

async fn pump<T: PoolTask>(queue: Arc<DispatchQueue<T>>, nested: Arc<NestedQueue<T>>) {
    let load = WorkerLoad::new();
    loop {
        if try_drain_nested(&queue, &nested, &load) {
            tokio::task::yield_now().await;
            continue;
        }
        if load.active() == 0 {
            if try_drain_regular(&queue, &load) {
                tokio::task::yield_now().await;
                continue;
            }
            wait_for_work(&queue, &nested, &load).await;
        } else {
            wait_while_busy(&nested, &load).await;
        }
    }
}

fn worker<T: PoolTask>(
    rt: tokio::runtime::Runtime,
    queue: Arc<DispatchQueue<T>>,
    nested: Arc<NestedQueue<T>>,
) {
    let local = tokio::task::LocalSet::new();
    rt.block_on(local.run_until(pump(queue, nested)));
}

fn current_thread() -> Result<tokio::runtime::Runtime, String> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| e.to_string())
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
/// for a worker and for its worker deployment to have a call slot to spare (`worker_calls`).
/// A call that a guest made to another worker bypasses the regular queue (up to `max_nested_calls`)
/// and runs on the same bounded pool, so it never deadlocks behind its waiting caller.
pub fn submit(mut job: Job) -> Result<(), Refusal> {
    let runtime = runtime().ok_or(Refusal::QueueFull)?;
    if job.limits.nested {
        let Some(slot) = runtime.nested.enter() else {
            stats::bump(&stats::REJECTED);
            return Err(Refusal::NestedCalls);
        };
        job.slot = Some(slot);
        runtime.nested_queue.push(job, &runtime.queue.state);
        return Ok(());
    }
    stats::QUEUED.fetch_add(1, Relaxed);
    if runtime
        .queue
        .push(job, runtime.settings.queue, runtime.settings.worker_queue)
    {
        Ok(())
    } else {
        stats::QUEUED.fetch_sub(1, Relaxed);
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
    use std::sync::mpsc;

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
    fn bad_settings_are_refused() {
        let ok = test_settings();
        assert!(configure(Settings {
            cpu: "magic".into(),
            ..ok.clone()
        })
        .is_err());
        assert!(configure(Settings { threads: 0, ..ok }).is_err());
    }

    type BoxFuture = std::pin::Pin<Box<dyn Future<Output = ()>>>;
    type TaskFn = Box<dyn FnOnce(Option<Slot>, Arc<CpuMeter>) -> BoxFuture + Send>;

    struct TestTask {
        calls: Arc<Gate>,
        queued: Arc<AtomicUsize>,
        slot: Option<Slot>,
        panicked: Option<mpsc::Sender<()>>,
        run: TaskFn,
    }

    impl PoolTask for TestTask {
        type PanicCtx = Option<mpsc::Sender<()>>;
        type Fut = BoxFuture;

        fn worker_calls(&self) -> &Arc<Gate> {
            &self.calls
        }

        fn worker_queued(&self) -> &AtomicUsize {
            &self.queued
        }

        fn set_slot(&mut self, slot: Slot) {
            self.slot = Some(slot);
        }

        fn parker(&self) -> Option<Parker> {
            self.slot.as_ref().and_then(Slot::parker)
        }

        fn panic_ctx(&self) -> Self::PanicCtx {
            self.panicked.clone()
        }

        fn report_panic(ctx: Self::PanicCtx) {
            if let Some(tx) = ctx {
                let _ = tx.send(());
            }
        }

        fn into_future(self, meter: Arc<CpuMeter>) -> BoxFuture {
            (self.run)(self.slot, meter)
        }
    }

    fn test_pool(
        threads: usize,
        max_calls: usize,
        max_waiting: usize,
    ) -> (Arc<DispatchQueue<TestTask>>, Arc<NestedQueue<TestTask>>) {
        let waiting = Gate::new(max_waiting);
        let state = Arc::new(Queue::new(max_calls, waiting));
        let queue = Arc::new(DispatchQueue::new(state));
        let nested = Arc::new(NestedQueue::new());
        spawn_workers(threads, &queue, &nested).unwrap();
        (queue, nested)
    }

    fn make_task(
        calls: &Arc<Gate>,
        queued: &Arc<AtomicUsize>,
        slot: Option<Slot>,
        panicked: Option<mpsc::Sender<()>>,
        run: impl FnOnce(Option<Slot>, Arc<CpuMeter>) -> BoxFuture + Send + 'static,
    ) -> TestTask {
        TestTask {
            calls: calls.clone(),
            queued: queued.clone(),
            slot,
            panicked,
            run: Box::new(run),
        }
    }

    fn wait_until(cond: impl Fn() -> bool) {
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !cond() && std::time::Instant::now() < deadline {
            std::thread::yield_now();
        }
    }

    #[test]
    fn worker_panic_is_isolated_and_pool_keeps_serving() {
        let (queue, _nested) = test_pool(1, 1, 1);
        let calls = Gate::new(1);
        let queued = Arc::new(AtomicUsize::new(0));
        let (panic_tx, panic_rx) = mpsc::channel();

        let panicker = make_task(&calls, &queued, None, Some(panic_tx), |slot, _meter| {
            Box::pin(async move {
                let _slot = slot;
                panic!("intentional worker panic");
            })
        });
        assert!(queue.push(panicker, 4, 4));
        panic_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("panic was not reported");

        // Follow-up job must succeed on the same single worker thread and slot counts must stay clean.
        let (ok_tx, ok_rx) = mpsc::channel();
        let followup = make_task(&calls, &queued, None, None, move |slot, _meter| {
            Box::pin(async move {
                drop(slot);
                let _ = ok_tx.send(77usize);
            })
        });
        assert!(queue.push(followup, 4, 4));
        assert_eq!(ok_rx.recv_timeout(Duration::from_secs(2)).unwrap(), 77);
        wait_until(|| queue.state.busy() == 0);
        assert_eq!(queue.state.busy(), 0);
        assert_eq!(calls.held(), 0);
    }

    #[test]
    fn nested_call_never_deadlocks_on_single_worker_thread_even_when_waiting_is_full() {
        // 1 OS worker thread, max_calls = 1, max_waiting = 1, max_nested_calls = 1.
        let (queue, nested) = test_pool(1, 1, 1);
        let calls = Gate::new(1);
        let queued = Arc::new(AtomicUsize::new(0));
        let nested_gate = Gate::new(1);

        // Occupy the sole `max_waiting` slot with a sleeping task first.
        let (sleep_tx, sleep_rx) = mpsc::channel();
        let (wake_tx, wake_rx) = tokio::sync::oneshot::channel::<()>();
        let sleeper = make_task(&calls, &queued, None, None, move |slot, _meter| {
            Box::pin(async move {
                let _slot = slot;
                let _ = sleep_tx.send(());
                let _ = wake_rx.await;
            })
        });
        assert!(queue.push(sleeper, 4, 4));
        sleep_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        wait_until(|| queue.state.waiting.held() == 1);
        assert_eq!(queue.state.waiting.held(), 1);

        // Submit a caller holding the sole `max_calls` slot that invokes a nested callee.
        let (done_tx, done_rx) = mpsc::channel();
        let (n_q, q_state) = (nested.clone(), queue.state.clone());
        let (c_calls, c_queued) = (calls.clone(), queued.clone());
        let caller = make_task(&calls, &queued, None, None, move |slot, _meter| {
            Box::pin(async move {
                let _slot = slot;
                let (reply_tx, reply_rx) = tokio::sync::oneshot::channel();
                let callee = make_task(
                    &c_calls,
                    &c_queued,
                    nested_gate.enter(),
                    None,
                    move |c_slot, _| {
                        Box::pin(async move {
                            let _ = reply_tx.send("pong");
                            drop(c_slot);
                        })
                    },
                );
                n_q.push(callee, &q_state);
                let _ = done_tx.send(reply_rx.await.unwrap());
            })
        });
        assert!(queue.push(caller, 4, 4));
        assert_eq!(
            done_rx.recv_timeout(Duration::from_secs(2)).unwrap(),
            "pong"
        );
        let _ = wake_tx.send(());
    }

    #[test]
    fn nested_call_runs_while_single_worker_thread_cooperatively_yields() {
        let (queue, nested) = test_pool(1, 1, 1);
        let calls = Gate::new(1);
        let queued = Arc::new(AtomicUsize::new(0));
        let nested_gate = Gate::new(1);

        let (spinning_tx, spinning_rx) = mpsc::channel();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
        let stop_flag = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_for_spinner = stop_flag.clone();

        let spinner = make_task(&calls, &queued, None, None, move |slot, meter| {
            Box::pin(async move {
                let _slot = slot;
                let _ = spinning_tx.send(());
                while !stop_for_spinner.load(Relaxed) {
                    meter.mark_yielded();
                    tokio::task::yield_now().await;
                }
                let _ = stop_rx.await;
            })
        });
        assert!(queue.push(spinner, 4, 4));
        spinning_rx.recv_timeout(Duration::from_secs(2)).unwrap();

        let (nested_tx, nested_rx) = mpsc::channel();
        let callee = make_task(
            &calls,
            &queued,
            nested_gate.enter(),
            None,
            move |slot, _| {
                Box::pin(async move {
                    drop(slot);
                    let _ = nested_tx.send("nested_ok");
                })
            },
        );
        nested.push(callee, &queue.state);
        assert_eq!(
            nested_rx.recv_timeout(Duration::from_secs(2)).unwrap(),
            "nested_ok"
        );
        stop_flag.store(true, Relaxed);
        let _ = stop_tx.send(());
    }
}
