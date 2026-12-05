//! Resource caps, thread CPU measurement, call timing, and limit/trap classification.

use std::fmt;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use rustler::NifMap;
use wasmtime::component::ResourceTable;
use wasmtime::{ResourceLimiter, Store, Trap};
use wasmtime_wasi_http::WasiHttpCtx;

use crate::engine::{Cpu, INSTANCES, MEMORIES, TABLES};
use crate::stats;
use crate::wire::Wire;

use super::State;

/// What stopped a guest.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LimitHit {
    Timeout,
    Memory,
    Cpu,
}

impl fmt::Display for LimitHit {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?} limit reached")
    }
}

impl std::error::Error for LimitHit {}

#[derive(NifMap, Clone)]
pub struct Limits {
    pub timeout_ms: u64,
    pub memory_bytes: u64,
    pub cpu_ms: u64,
    pub fuel: u64,
    pub max_response_bytes: u64,
    pub queue_wait_ms: u64,
    pub stderr_bytes: u64,
    pub table_elements: u64,
    pub max_resources: u64,
    pub max_field_bytes: u64,
    /// A guest of this node made the call: it is part of a call in flight.
    pub nested: bool,
}

/// Memory cap that traps the guest with the memory limit. The cap is for
/// all the memories of the call together.
pub struct Limiter {
    max: usize,
    table_elements: usize,
    total: usize,
    pub peak: usize,
}

impl Limiter {
    pub fn new(max: usize, table_elements: usize) -> Self {
        Self {
            max,
            table_elements,
            total: 0,
            peak: 0,
        }
    }
}

impl ResourceLimiter for Limiter {
    fn memory_growing(
        &mut self,
        current: usize,
        desired: usize,
        _max: Option<usize>,
    ) -> wasmtime::Result<bool> {
        let total = self.total.saturating_add(desired.saturating_sub(current));
        if total > self.max {
            return Err(wasmtime::Error::new(LimitHit::Memory));
        }
        self.total = total;
        self.peak = self.peak.max(total);
        Ok(true)
    }

    fn table_growing(
        &mut self,
        _current: usize,
        desired: usize,
        _max: Option<usize>,
    ) -> wasmtime::Result<bool> {
        Ok(desired <= self.table_elements)
    }

    fn instances(&self) -> usize {
        INSTANCES as usize
    }

    fn tables(&self) -> usize {
        TABLES as usize
    }

    fn memories(&self) -> usize {
        MEMORIES as usize
    }
}

/// Host resources (fields, streams, pollables) are outside the memory limiter, so their count is capped.
pub fn resource_table(max: usize) -> ResourceTable {
    let mut table = ResourceTable::new();
    table.set_max_capacity(max);
    table
}

/// Each field set holds host memory up to this size.
pub fn http_ctx(max_field_bytes: usize) -> WasiHttpCtx {
    let mut ctx = WasiHttpCtx::new();
    ctx.set_field_size_limit(max_field_bytes);
    ctx
}

/// Converts a `u64` limit into a platform `usize`, saturating on narrower targets.
pub fn usize_limit(value: u64) -> usize {
    usize::try_from(value).unwrap_or(usize::MAX)
}

/// Elapsed nanoseconds since `start`, saturating at `u64::MAX`.
pub fn elapsed_ns(start: Instant) -> u64 {
    u64::try_from(start.elapsed().as_nanos()).unwrap_or(u64::MAX)
}

/// Converts a `u64` measurement into `i64` for Elixir terms without wrapping negative.
pub fn saturating_i64(value: u64) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}

/// The CPU time this thread has used, from the kernel.
pub fn thread_cpu() -> Duration {
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: `CLOCK_THREAD_CPUTIME_ID` is a valid POSIX clock identifier and
    // `&mut ts` points to a valid, aligned, writable `libc::timespec`.
    let rc = unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut ts) };
    if rc != 0 {
        return Duration::ZERO;
    }
    let secs = u64::try_from(ts.tv_sec).unwrap_or(0);
    let nanos = u32::try_from(ts.tv_nsec).unwrap_or(0);
    Duration::new(secs, nanos)
}

/// The CPU time this thread has used, in nanoseconds, from the kernel.
pub fn thread_cpu_ns() -> u64 {
    u64::try_from(thread_cpu().as_nanos())
        .unwrap_or(u64::MAX)
        .min(NOT_POLLING - 1)
}

const NOT_POLLING: u64 = u64::MAX;

/// Per-guest active CPU time accumulator for guests multiplexed on a pinned worker thread.
///
/// Each guest is polled non-preemptively on one pinned `LocalSet` thread: `enter` records
/// the thread's CPU clock at the start of a poll slice, `leave` banks that slice's CPU time,
/// and `elapsed` sums banked slices plus the active slice without counting other guests that
/// ran on the same thread while this guest was parked.
pub struct CpuMeter {
    accumulated_ns: AtomicU64,
    slice_start_ns: AtomicU64,
    yielded: AtomicBool,
}

impl Default for CpuMeter {
    fn default() -> Self {
        Self::new()
    }
}

impl CpuMeter {
    pub fn new() -> Self {
        Self {
            accumulated_ns: AtomicU64::new(0),
            slice_start_ns: AtomicU64::new(NOT_POLLING),
            yielded: AtomicBool::new(false),
        }
    }

    /// Starts a poll slice on the current OS thread; the returned guard banks it on drop.
    pub fn enter(&self) -> SliceGuard<'_> {
        self.yielded.store(false, Ordering::Relaxed);
        self.slice_start_ns
            .store(thread_cpu_ns(), Ordering::Relaxed);
        SliceGuard(self)
    }

    /// Ends the current poll slice and banks its CPU time.
    fn leave(&self) {
        let start = self.slice_start_ns.swap(NOT_POLLING, Ordering::Relaxed);
        if start != NOT_POLLING {
            let delta = thread_cpu_ns().saturating_sub(start);
            self.accumulated_ns.fetch_add(delta, Ordering::Relaxed);
        }
    }

    /// Total CPU time consumed by this guest across completed slices and the active slice.
    pub fn elapsed(&self) -> Duration {
        let acc = self.accumulated_ns.load(Ordering::Relaxed);
        let start = self.slice_start_ns.load(Ordering::Relaxed);
        let current = if start != NOT_POLLING {
            thread_cpu_ns().saturating_sub(start)
        } else {
            0
        };
        Duration::from_nanos(acc.saturating_add(current))
    }

    /// Marks the current poll as ending in a cooperative epoch yield rather than a wait.
    pub fn mark_yielded(&self) {
        self.yielded.store(true, Ordering::Relaxed);
    }

    /// Returns true if the last poll ended in a cooperative epoch yield, clearing the flag.
    pub fn take_yielded(&self) -> bool {
        self.yielded.swap(false, Ordering::Relaxed)
    }

    /// Read-only check of whether the current poll yielded cooperatively on an epoch tick.
    pub fn is_yielded(&self) -> bool {
        self.yielded.load(Ordering::Relaxed)
    }
}

/// Ensures `CpuMeter::leave` runs when a poll yields or unwinds via panic.
pub struct SliceGuard<'a>(&'a CpuMeter);

impl SliceGuard<'_> {
    /// Ends the slice without reading the thread CPU clock again (used when the guest finished).
    pub fn disarm(self) {
        self.0.slice_start_ns.store(NOT_POLLING, Ordering::Relaxed);
        std::mem::forget(self);
    }
}

impl Drop for SliceGuard<'_> {
    fn drop(&mut self) {
        self.0.leave();
    }
}

#[derive(Default)]
pub struct Timing {
    pub instantiate_ns: u64,
    pub run_ns: u64,
    pub cpu_ns: u64,
    pub memory_bytes: u64,
    pub fuel_used: u64,
}

impl Timing {
    /// Records the end of the guest's run.
    pub fn finish(
        &mut self,
        store: &Store<State>,
        cpu: Cpu,
        limits: &Limits,
        run0: Instant,
        meter: &CpuMeter,
    ) {
        self.run_ns = elapsed_ns(run0);
        let cpu_elapsed = meter.elapsed();
        self.cpu_ns = u64::try_from(cpu_elapsed.as_nanos()).unwrap_or(u64::MAX);
        self.memory_bytes = store.data().limiter.peak as u64;
        if cpu == Cpu::Fuel {
            self.fuel_used = limits.fuel.saturating_sub(store.get_fuel().unwrap_or(0));
        }
    }

    pub fn to_wire(&self) -> Wire {
        Wire::List(vec![
            Wire::Int(saturating_i64(self.instantiate_ns)),
            Wire::Int(saturating_i64(self.run_ns)),
            Wire::Int(saturating_i64(self.cpu_ns)),
            Wire::Int(saturating_i64(self.memory_bytes)),
            Wire::Int(saturating_i64(self.fuel_used)),
        ])
    }
}

pub fn error(kind: &str, detail: Wire) -> Wire {
    Wire::Tuple(vec![
        Wire::atom("error"),
        Wire::Tuple(vec![Wire::atom(kind), detail]),
    ])
}

pub fn limit(kind: LimitHit) -> Wire {
    let label = match kind {
        LimitHit::Timeout => {
            stats::bump(&stats::TRAPS_TIMEOUT);
            "timeout"
        }
        LimitHit::Memory => {
            stats::bump(&stats::TRAPS_MEMORY);
            "memory"
        }
        LimitHit::Cpu => {
            stats::bump(&stats::TRAPS_CPU);
            "cpu"
        }
    };
    error("limit", Wire::atom(label))
}

pub fn classify(e: &wasmtime::Error, cpu: Cpu) -> Wire {
    if let Some(hit) = e.downcast_ref::<LimitHit>() {
        if *hit == LimitHit::Cpu {
            stats::bump(&stats::EPOCH_INTERRUPTS);
        }
        return limit(*hit);
    }
    if e.downcast_ref::<Trap>() == Some(&Trap::OutOfFuel) && cpu == Cpu::Fuel {
        stats::bump(&stats::FUEL_INTERRUPTS);
        return limit(LimitHit::Cpu);
    }
    stats::bump(&stats::TRAPS_OTHER);
    let kind = if e.downcast_ref::<Trap>().is_some() {
        "trap"
    } else {
        "guest"
    };
    error(kind, Wire::text(format!("{e:#}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn growing_memory_past_the_cap_is_the_memory_limit() {
        let mut limiter = Limiter::new(1000, 100_000);
        assert!(limiter.memory_growing(0, 600, None).unwrap());
        assert!(limiter.memory_growing(600, 1000, None).unwrap());
        let error = limiter.memory_growing(1000, 1001, None).unwrap_err();
        assert_eq!(error.downcast_ref::<LimitHit>(), Some(&LimitHit::Memory));
        assert_eq!(limiter.peak, 1000);
    }

    #[test]
    fn the_memory_cap_is_for_all_memories_together() {
        let mut limiter = Limiter::new(1000, 100_000);
        assert!(limiter.memory_growing(0, 600, None).unwrap());
        // A second memory starts at 0: 600 + 600 is over the cap.
        let error = limiter.memory_growing(0, 600, None).unwrap_err();
        assert_eq!(error.downcast_ref::<LimitHit>(), Some(&LimitHit::Memory));
        assert!(limiter.memory_growing(0, 400, None).unwrap());
        assert_eq!(limiter.peak, 1000);
    }

    #[test]
    fn thread_cpu_time_counts_work_and_not_sleep() {
        let start = thread_cpu();
        std::thread::sleep(Duration::from_millis(50));
        assert!(thread_cpu().saturating_sub(start) < Duration::from_millis(20));
        // Spin until the thread has used 30 ms of CPU; wall time would be
        // shorter when other threads compete for the core.
        let mut x = 0u64;
        let give_up = Instant::now() + Duration::from_secs(10);
        while thread_cpu().saturating_sub(start) < Duration::from_millis(30)
            && Instant::now() < give_up
        {
            x = std::hint::black_box(x.wrapping_add(1));
        }
        assert!(
            thread_cpu().saturating_sub(start) >= Duration::from_millis(30),
            "spinning did not count as CPU time"
        );
    }

    fn spin_cpu(target: Duration) {
        let start = thread_cpu();
        let mut x = 0u64;
        let give_up = Instant::now() + Duration::from_secs(10);
        while thread_cpu().saturating_sub(start) < target && Instant::now() < give_up {
            x = std::hint::black_box(x.wrapping_add(1));
        }
    }

    #[test]
    fn cpu_meter_excludes_other_guests_work_on_same_thread() {
        let guest_a = CpuMeter::new();
        let guest_b = CpuMeter::new();

        {
            let _a = guest_a.enter();
            spin_cpu(Duration::from_millis(15));
            assert!(guest_a.elapsed() >= Duration::from_millis(15));
        }
        let a_after_first = guest_a.elapsed();

        // Guest B runs on the same OS thread while Guest A is parked.
        {
            let _b = guest_b.enter();
            spin_cpu(Duration::from_millis(40));
        }
        assert!(guest_b.elapsed() >= Duration::from_millis(40));
        assert_eq!(
            guest_a.elapsed(),
            a_after_first,
            "Guest B's CPU work distorted Guest A's meter"
        );

        // Guest A resumes and runs another slice.
        {
            let _a = guest_a.enter();
            spin_cpu(Duration::from_millis(15));
        }
        assert!(guest_a.elapsed() >= a_after_first + Duration::from_millis(15));
        assert!(guest_a.elapsed() < a_after_first + Duration::from_millis(35));
    }

    #[test]
    fn cpu_meter_banks_slice_on_panic_unwind() {
        let meter = CpuMeter::default();
        let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _guard = meter.enter();
            spin_cpu(Duration::from_millis(15));
            panic!("simulated guest panic");
        }));
        assert!(res.is_err());
        let banked = meter.elapsed();
        assert!(banked >= Duration::from_millis(15));
        // Further CPU work on the same thread is not charged after unwind.
        spin_cpu(Duration::from_millis(25));
        assert_eq!(meter.elapsed(), banked);
    }

    #[test]
    fn cpu_meter_tracks_cooperative_yield_flag() {
        let meter = CpuMeter::new();
        assert!(!meter.take_yielded());
        meter.mark_yielded();
        assert!(meter.take_yielded());
        assert!(!meter.take_yielded());
        meter.mark_yielded();
        let _guard = meter.enter();
        assert!(!meter.take_yielded());
    }
}
