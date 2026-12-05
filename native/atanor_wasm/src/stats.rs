//! Native counters and gauges, read with one NIF call (`stats/0`), and the
//! global allocator that counts every allocation of the library.
//!
//! Counters only grow; gauges go up and down. All are relaxed atomics, so a
//! read is a consistent value per field, not a snapshot across fields.

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicI64, AtomicU64, AtomicUsize, Ordering::Relaxed};

use rustler::{Atom, Encoder, Env, NifResult, Term};

mod atoms {
    rustler::atoms! {
        alloc_bytes,
        free_bytes,
        compiled_components,
        live_components,
        disk_cache_hits,
        disk_cache_misses,
        live_instances,
        queued_calls,
        calls,
        calls_ok,
        traps_timeout,
        traps_memory,
        traps_cpu,
        traps_other,
        fuel_interrupts,
        epoch_interrupts,
        rejected_calls,
        host_calls,
        instantiate_ns_total,
        call_ns_total,
        memory_peak_bytes_total,
    }
}

/// Allocation counters are on the hot path of every thread, so each thread
/// adds to its own cache line and a read sums them.
#[repr(align(64))]
struct Shard {
    alloc: AtomicU64,
    free: AtomicU64,
}

static SHARDS: [Shard; 64] = [const {
    Shard {
        alloc: AtomicU64::new(0),
        free: AtomicU64::new(0),
    }
}; 64];

thread_local! {
    static MINE: usize = {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        NEXT.fetch_add(1, Relaxed) % SHARDS.len()
    };
}

fn shard() -> &'static Shard {
    let [first, ..] = &SHARDS;
    let index = MINE.try_with(|i| *i).unwrap_or(0);
    SHARDS.get(index).unwrap_or(first)
}

fn sum(f: impl Fn(&Shard) -> &AtomicU64) -> u64 {
    SHARDS.iter().map(|s| f(s).load(Relaxed)).sum()
}

/// The system allocator with byte counters. Wasmtime's own memories and code
/// are mapped, not allocated, so these are the Rust heap bytes only; the
/// linear memory of guests is counted by the `memory_*` gauges.
pub struct Counted;

// SAFETY: Every `GlobalAlloc` method delegates directly to `std::alloc::System`
// with the caller's exact arguments and returns its result unchanged; the
// atomic counter updates perform no allocation.
unsafe impl GlobalAlloc for Counted {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        shard().alloc.fetch_add(layout.size() as u64, Relaxed);
        // SAFETY: The caller of `GlobalAlloc::alloc` upholds `layout`'s preconditions.
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        shard().free.fetch_add(layout.size() as u64, Relaxed);
        // SAFETY: The caller of `GlobalAlloc::dealloc` upholds that `ptr` and `layout`
        // match a live allocation from this allocator (which came from `System`).
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        shard().alloc.fetch_add(layout.size() as u64, Relaxed);
        // SAFETY: The caller of `GlobalAlloc::alloc_zeroed` upholds `layout`'s preconditions.
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        let s = shard();
        s.free.fetch_add(layout.size() as u64, Relaxed);
        s.alloc.fetch_add(new_size as u64, Relaxed);
        // SAFETY: The caller of `GlobalAlloc::realloc` upholds `ptr`, `layout`, and
        // `new_size` preconditions for an allocation originating from `System`.
        unsafe { System.realloc(ptr, layout, new_size) }
    }
}

macro_rules! counters {
    ($($name:ident),* $(,)?) => {
        $(pub static $name: AtomicU64 = AtomicU64::new(0);)*
    };
}

counters!(
    COMPILED,
    DISK_HITS,
    DISK_MISSES,
    CALLS,
    CALLS_OK,
    TRAPS_TIMEOUT,
    TRAPS_MEMORY,
    TRAPS_CPU,
    TRAPS_OTHER,
    FUEL_INTERRUPTS,
    EPOCH_INTERRUPTS,
    REJECTED,
    HOST_CALLS,
    INSTANTIATE_NS,
    CALL_NS,
    MEMORY_PEAK_TOTAL,
);

pub static LIVE_INSTANCES: AtomicI64 = AtomicI64::new(0);
pub static LIVE_COMPONENTS: AtomicI64 = AtomicI64::new(0);
pub static QUEUED: AtomicI64 = AtomicI64::new(0);

pub fn bump(counter: &AtomicU64) {
    counter.fetch_add(1, Relaxed);
}

pub fn add(counter: &AtomicU64, n: u64) {
    counter.fetch_add(n, Relaxed);
}

fn saturating_i64(value: u64) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}

/// Every counter and gauge as `%{atom => integer}`.
#[rustler::nif]
fn stats(env: Env) -> NifResult<Term> {
    let get = |c: &AtomicU64| saturating_i64(c.load(Relaxed));
    let pairs: [(Atom, i64); 21] = [
        (atoms::alloc_bytes(), saturating_i64(sum(|s| &s.alloc))),
        (atoms::free_bytes(), saturating_i64(sum(|s| &s.free))),
        (atoms::compiled_components(), get(&COMPILED)),
        (atoms::live_components(), LIVE_COMPONENTS.load(Relaxed)),
        (atoms::disk_cache_hits(), get(&DISK_HITS)),
        (atoms::disk_cache_misses(), get(&DISK_MISSES)),
        (atoms::live_instances(), LIVE_INSTANCES.load(Relaxed)),
        (atoms::queued_calls(), QUEUED.load(Relaxed)),
        (atoms::calls(), get(&CALLS)),
        (atoms::calls_ok(), get(&CALLS_OK)),
        (atoms::traps_timeout(), get(&TRAPS_TIMEOUT)),
        (atoms::traps_memory(), get(&TRAPS_MEMORY)),
        (atoms::traps_cpu(), get(&TRAPS_CPU)),
        (atoms::traps_other(), get(&TRAPS_OTHER)),
        (atoms::fuel_interrupts(), get(&FUEL_INTERRUPTS)),
        (atoms::epoch_interrupts(), get(&EPOCH_INTERRUPTS)),
        (atoms::rejected_calls(), get(&REJECTED)),
        (atoms::host_calls(), get(&HOST_CALLS)),
        (atoms::instantiate_ns_total(), get(&INSTANTIATE_NS)),
        (atoms::call_ns_total(), get(&CALL_NS)),
        (atoms::memory_peak_bytes_total(), get(&MEMORY_PEAK_TOTAL)),
    ];
    pairs
        .into_iter()
        .try_fold(Term::map_new(env), |map, (k, v)| {
            map.map_put(k.encode(env), v.encode(env))
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allocations_are_counted_across_threads() {
        let before = sum(|s| &s.alloc);
        std::thread::scope(|scope| {
            for _ in 0..4 {
                scope.spawn(|| drop(std::hint::black_box(vec![0u8; 100_000])));
            }
        });
        assert!(sum(|s| &s.alloc) - before >= 400_000);
    }
}
