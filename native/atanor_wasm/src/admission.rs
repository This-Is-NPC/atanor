//! Which calls may run, and when (design 14.2): a counting gate for the calls
//! in flight, and per-worker task tracking for the `threads` pinned worker threads.
//!
//! A guest that waits (sleeps, polls, waits for a host call or an outbound
//! response) parks on its worker's `LocalSet` without holding worker activity
//! or (up to `max_waiting`) a call slot.

use std::cell::Cell;
use std::future::Future;
use std::pin::Pin;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::task::{Context, Poll};

use tokio::sync::Notify;

use crate::engine::Queue;
use crate::guest::CpuMeter;

/// At most `limit` slots are held at once.
pub struct Gate {
    limit: usize,
    count: AtomicUsize,
}

/// One call in flight; the gate gets it back when the slot is dropped. While the call waits
/// (see `Parker`) the slot is lent to the waiting bound.
pub struct Slot(Arc<Hold>);

struct Hold {
    gate: Arc<Gate>,
    /// Where the call may wait without its slot; `None` for a call that never does.
    parking: Option<Parking>,
    /// The call is counted in `parking.waiting`, not in `gate`.
    parked: AtomicBool,
    /// The slot is gone: the call is over.
    over: AtomicBool,
}

/// The bound on waiting guests and the pool whose thread a waiting guest frees.
pub struct Parking {
    pub waiting: Arc<Gate>,
    pub pool: Arc<Queue>,
}

/// What the guest's future uses to park the call's slot while the guest waits.
pub struct Parker(Arc<Hold>);

impl Gate {
    pub fn new(limit: usize) -> Arc<Gate> {
        Arc::new(Gate {
            limit,
            count: AtomicUsize::new(0),
        })
    }

    /// A slot, or `None` when `limit` slots are held.
    pub fn enter(self: &Arc<Self>) -> Option<Slot> {
        self.slot(None)
    }

    /// A slot whose call may wait without it (see `Parker`).
    pub fn enter_parkable(self: &Arc<Self>, parking: Parking) -> Option<Slot> {
        self.slot(Some(parking))
    }

    fn slot(self: &Arc<Self>, parking: Option<Parking>) -> Option<Slot> {
        self.take().then(|| {
            Slot(Arc::new(Hold {
                gate: self.clone(),
                parking,
                parked: AtomicBool::new(false),
                over: AtomicBool::new(false),
            }))
        })
    }

    /// Counts one more, unless `limit` are held.
    fn take(&self) -> bool {
        let mut held = self.count.load(Ordering::Relaxed);
        loop {
            if held >= self.limit {
                return false;
            }
            match self.count.compare_exchange_weak(
                held,
                held + 1,
                Ordering::AcqRel,
                Ordering::Relaxed,
            ) {
                Ok(_) => return true,
                Err(now) => held = now,
            }
        }
    }

    fn give(&self) {
        self.count.fetch_sub(1, Ordering::AcqRel);
    }

    #[cfg(test)]
    pub fn held(&self) -> usize {
        self.count.load(Ordering::Relaxed)
    }
}

impl Slot {
    /// The parker of a slot that can park; `None` for one that cannot.
    pub fn parker(&self) -> Option<Parker> {
        self.0.parking.as_ref().map(|_| Parker(self.0.clone()))
    }
}

impl Parker {
    /// The guest waits: its slot (and pool thread) are free for new calls while there is room
    /// among the waiting guests; otherwise it keeps them, as before.
    pub fn park(&self) {
        let hold = &self.0;
        let Some(parking) = &hold.parking else { return };
        if hold.over.load(Ordering::Acquire)
            || hold.parked.load(Ordering::Relaxed)
            || !parking.waiting.take()
        {
            return;
        }
        hold.parked.store(true, Ordering::Relaxed);
        hold.gate.give();
        parking.pool.leave();
    }

    /// The guest may run again. It is not refused: the call is already admitted, so the slot
    /// is taken back even above the limit (the waiting bound caps how far).
    pub fn unpark(&self) {
        let hold = &self.0;
        let Some(parking) = &hold.parking else { return };
        if !hold.parked.swap(false, Ordering::Relaxed) {
            return;
        }
        parking.waiting.give();
        hold.gate.count.fetch_add(1, Ordering::AcqRel);
        parking.pool.enter();
    }
}

impl Drop for Slot {
    fn drop(&mut self) {
        let hold = &self.0;
        hold.over.store(true, Ordering::Release);
        if hold.parked.swap(false, Ordering::Relaxed) {
            if let Some(parking) = &hold.parking {
                parking.waiting.give();
                parking.pool.enter();
            }
        } else {
            hold.gate.give();
        }
    }
}

/// Thread-local count of CPU-active (non-waiting) guest tasks on one `LocalSet` worker.
#[derive(Clone)]
pub struct WorkerLoad {
    active: Rc<Cell<usize>>,
    free: Rc<Notify>,
}

impl Default for WorkerLoad {
    fn default() -> Self {
        Self::new()
    }
}

impl WorkerLoad {
    pub fn new() -> Self {
        Self {
            active: Rc::new(Cell::new(0)),
            free: Rc::new(Notify::new()),
        }
    }

    pub fn active(&self) -> usize {
        self.active.get()
    }

    pub fn acquire(&self) {
        self.active.set(self.active.get().saturating_add(1));
    }

    pub fn release(&self) {
        let next = self.active.get().saturating_sub(1);
        self.active.set(next);
        if next == 0 {
            self.free.notify_one();
        }
    }

    pub fn free_notify(&self) -> &Notify {
        &self.free
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum RunState {
    Active,
    Waiting,
    Done,
}

/// Polls `inner` on a pinned worker `LocalSet` with per-slice CPU metering,
/// panic containment, and slot parking while waiting.
///
/// Returns `Ok(output)` on normal completion and `Err(())` if `inner` panicked.
pub struct Running<F> {
    parker: Option<Parker>,
    meter: Arc<CpuMeter>,
    load: WorkerLoad,
    state: RunState,
    inner: Option<F>,
}

impl<F: Future + Unpin> Running<F> {
    pub fn new(parker: Option<Parker>, meter: Arc<CpuMeter>, load: WorkerLoad, inner: F) -> Self {
        load.acquire();
        Running {
            parker,
            meter,
            load,
            state: RunState::Active,
            inner: Some(inner),
        }
    }

    fn finish(&mut self) {
        if let Some(inner) = self.inner.take() {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(inner)));
        }
        if self.state == RunState::Active {
            self.state = RunState::Done;
            self.load.release();
        } else {
            self.state = RunState::Done;
        }
    }
}

impl<F> Drop for Running<F> {
    fn drop(&mut self) {
        if let Some(inner) = self.inner.take() {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(inner)));
        }
        if self.state == RunState::Active {
            self.state = RunState::Done;
            self.load.release();
        } else {
            self.state = RunState::Done;
        }
    }
}

impl<F: Future + Unpin> Future for Running<F> {
    type Output = Result<F::Output, ()>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if this.state == RunState::Waiting {
            this.state = RunState::Active;
            this.load.acquire();
            if let Some(parker) = &this.parker {
                parker.unpark();
            }
        }
        let Some(inner) = this.inner.as_mut() else {
            return Poll::Ready(Err(()));
        };
        let slice = this.meter.enter();
        let outcome =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| Pin::new(inner).poll(cx)));
        match outcome {
            Ok(Poll::Ready(val)) => {
                slice.disarm();
                this.finish();
                Poll::Ready(Ok(val))
            }
            Ok(Poll::Pending) => {
                drop(slice);
                if !this.meter.take_yielded() {
                    if let Some(parker) = &this.parker {
                        parker.park();
                    }
                    this.state = RunState::Waiting;
                    this.load.release();
                }
                Poll::Pending
            }
            Err(_) => {
                slice.disarm();
                this.finish();
                Poll::Ready(Err(()))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use std::time::Duration;

    #[derive(Debug, Clone)]
    enum Op {
        Enter,
        Leave(usize),
    }

    fn ops() -> impl Strategy<Value = (usize, Vec<Op>)> {
        (
            1usize..8,
            prop::collection::vec(
                prop_oneof![Just(Op::Enter), (0usize..16).prop_map(Op::Leave)],
                0..200,
            ),
        )
    }

    proptest! {
        /// Admission: never more than `limit` slots held; a refusal only at the limit; a
        /// release always makes room.
        #[test]
        fn a_gate_admits_exactly_up_to_its_limit((limit, ops) in ops()) {
            let gate = Gate::new(limit);
            let mut held: Vec<Slot> = Vec::new();
            for op in ops {
                match op {
                    Op::Enter => match gate.enter() {
                        Some(slot) => {
                            held.push(slot);
                            prop_assert!(held.len() <= limit);
                        }
                        None => prop_assert_eq!(held.len(), limit),
                    },
                    Op::Leave(i) if !held.is_empty() => {
                        held.swap_remove(i % held.len());
                    }
                    Op::Leave(_) => {}
                }
                prop_assert_eq!(gate.held(), held.len());
            }
            drop(held);
            prop_assert_eq!(gate.held(), 0);
        }
    }

    #[derive(Debug, Clone)]
    enum Step {
        Enter,
        Park(usize),
        Unpark(usize),
        End(usize),
    }

    fn steps() -> impl Strategy<Value = (usize, usize, Vec<Step>)> {
        (
            1usize..6,
            1usize..6,
            prop::collection::vec(
                prop_oneof![
                    Just(Step::Enter),
                    (0usize..16).prop_map(Step::Park),
                    (0usize..16).prop_map(Step::Unpark),
                    (0usize..16).prop_map(Step::End),
                ],
                0..300,
            ),
        )
    }

    proptest! {
        /// A call that waits gives its slot and its pool thread back, at most `waiting` calls
        /// do so, and a call that runs again takes them back. Every way a call ends (while it
        /// runs or after it parked) returns what it holds, so everything is free at the end.
        #[test]
        fn slots_follow_the_calls_that_wait((limit, waiting, steps) in steps()) {
            let (gate, waits) = (Gate::new(limit), Gate::new(waiting));
            let pool = Arc::new(Queue::new(limit, waits.clone()));
            let mut calls: Vec<(Slot, Parker, bool)> = Vec::new();
            for step in steps {
                let parked = |calls: &[(Slot, Parker, bool)]| calls.iter().filter(|c| c.2).count();
                match step {
                    Step::Enter => {
                        let running = calls.len() - parked(&calls);
                        let slot = gate.enter_parkable(Parking { waiting: waits.clone(), pool: pool.clone() });
                        prop_assert_eq!(slot.is_some(), running < limit);
                        if let Some(slot) = slot {
                            pool.enter();
                            let parker = slot.parker().unwrap();
                            calls.push((slot, parker, false));
                        }
                    }
                    Step::Park(i) if !calls.is_empty() => {
                        let room = parked(&calls) < waiting;
                        let n = i % calls.len();
                        let call = &mut calls[n];
                        call.1.park();
                        call.2 = call.2 || room;
                    }
                    Step::Unpark(i) if !calls.is_empty() => {
                        let n = i % calls.len();
                        calls[n].1.unpark();
                        calls[n].2 = false;
                    }
                    Step::End(i) if !calls.is_empty() => {
                        let n = i % calls.len();
                        drop(calls.swap_remove(n));
                        pool.leave();
                    }
                    _ => {}
                }
                let parked = parked(&calls);
                prop_assert!(parked <= waiting);
                prop_assert_eq!(waits.held(), parked);
                prop_assert_eq!(gate.held(), calls.len() - parked);
                prop_assert_eq!(pool.busy(), calls.len() - parked);
            }
            for _ in calls.drain(..) {
                pool.leave();
            }
            prop_assert_eq!((gate.held(), waits.held(), pool.busy()), (0, 0, 0));
        }
    }

    fn runtime() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
    }

    #[test]
    fn a_waiting_future_releases_worker_load_and_parks_its_slot() {
        let gate = Gate::new(1);
        let waits = Gate::new(1);
        let pool = Arc::new(Queue::new(1, waits.clone()));
        runtime().block_on(async {
            let local = tokio::task::LocalSet::new();
            local
                .run_until(async {
                    let load = WorkerLoad::new();
                    let slot = gate
                        .enter_parkable(Parking {
                            waiting: waits.clone(),
                            pool: pool.clone(),
                        })
                        .unwrap();
                    pool.enter();
                    let parker = slot.parker();
                    let meter = Arc::new(CpuMeter::new());
                    let sleeping = tokio::task::spawn_local(Running::new(
                        parker,
                        meter,
                        load.clone(),
                        Box::pin(async move {
                            let _slot = slot;
                            tokio::time::sleep(Duration::from_millis(200)).await;
                        }),
                    ));
                    tokio::time::sleep(Duration::from_millis(30)).await;
                    // While sleeping, the task released worker load and parked its call slot.
                    assert_eq!(load.active(), 0);
                    assert_eq!(gate.held(), 0);
                    assert_eq!(waits.held(), 1);
                    let started = std::time::Instant::now();
                    let res = Running::new(
                        None,
                        Arc::new(CpuMeter::new()),
                        load.clone(),
                        Box::pin(async {}),
                    )
                    .await;
                    assert!(res.is_ok());
                    assert!(started.elapsed() < Duration::from_millis(100));
                    assert!(sleeping.await.unwrap().is_ok());
                    pool.leave();
                    assert_eq!(
                        (load.active(), gate.held(), waits.held(), pool.busy()),
                        (0, 0, 0, 0)
                    );
                })
                .await;
        });
    }

    #[test]
    fn a_cooperative_yield_keeps_worker_load_and_does_not_park() {
        let gate = Gate::new(1);
        let waits = Gate::new(1);
        let pool = Arc::new(Queue::new(1, waits.clone()));
        runtime().block_on(async {
            let local = tokio::task::LocalSet::new();
            local
                .run_until(async {
                    let load = WorkerLoad::new();
                    let slot = gate
                        .enter_parkable(Parking {
                            waiting: waits.clone(),
                            pool: pool.clone(),
                        })
                        .unwrap();
                    pool.enter();
                    let parker = slot.parker();
                    let meter = Arc::new(CpuMeter::new());
                    let yield_meter = meter.clone();
                    let load_check = load.clone();
                    let waits_check = waits.clone();
                    let task = tokio::task::spawn_local(Running::new(
                        parker,
                        meter,
                        load.clone(),
                        Box::pin(async move {
                            let _slot = slot;
                            yield_meter.mark_yielded();
                            tokio::task::yield_now().await;
                        }),
                    ));
                    // Let the spawned task poll once and yield cooperatively.
                    tokio::task::yield_now().await;
                    assert_eq!(load_check.active(), 1);
                    assert_eq!(waits_check.held(), 0);
                    assert!(task.await.unwrap().is_ok());
                    pool.leave();
                    assert_eq!(load.active(), 0);
                })
                .await;
        });
    }

    #[test]
    fn a_panicking_future_is_contained_and_releases_load() {
        runtime().block_on(async {
            let local = tokio::task::LocalSet::new();
            local
                .run_until(async {
                    let load = WorkerLoad::default();
                    let res = Running::new(
                        None,
                        Arc::new(CpuMeter::new()),
                        load.clone(),
                        Box::pin(async {
                            panic!("intentional panic");
                        }),
                    )
                    .await;
                    assert!(res.is_err());
                    assert_eq!(load.active(), 0);
                    let ok = Running::new(
                        None,
                        Arc::new(CpuMeter::new()),
                        load.clone(),
                        Box::pin(async { 42 }),
                    )
                    .await;
                    assert_eq!(ok, Ok(42));
                    assert_eq!(load.active(), 0);
                })
                .await;
        });
    }
}
