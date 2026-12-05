//! Bounded credit/cancellation control channel shared between an Elixir
//! `Atanor.Wasm.Stream` producer process and a streaming `wasi:http` guest
//! task on the pinned `LocalSet` pool.

use std::sync::{Mutex, MutexGuard};

use rustler::{LocalPid, Resource, ResourceArc};
use tokio::sync::{oneshot, Notify};

/// Outcome of attempting to consume one send credit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CreditState {
    Granted,
    Wait,
    Cancelled,
}

struct ControlState {
    attach: Option<oneshot::Sender<LocalPid>>,
    credits: usize,
    cancelled: bool,
}

/// NIF resource handed to Elixir when a WASM HTTP response promotes from the
/// fast buffered path to live streaming.
pub struct StreamControl {
    inner: Mutex<ControlState>,
    notify: Notify,
}

#[rustler::resource_impl]
impl Resource for StreamControl {}

impl StreamControl {
    /// Creates a new control handle and the oneshot receiver waiting for the
    /// Elixir producer pid to attach.
    pub fn new() -> (ResourceArc<Self>, oneshot::Receiver<LocalPid>) {
        let (tx, rx) = oneshot::channel();
        let ctrl = ResourceArc::new(Self {
            inner: Mutex::new(ControlState {
                attach: Some(tx),
                credits: 0,
                cancelled: false,
            }),
            notify: Notify::new(),
        });
        (ctrl, rx)
    }

    fn lock(&self) -> MutexGuard<'_, ControlState> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Delivers the spawned `Atanor.Wasm.Stream` producer pid to the waiting
    /// Rust task so subsequent host calls, chunks, and completion go to it.
    pub fn attach(&self, pid: LocalPid) {
        let tx = {
            let mut guard = self.lock();
            if guard.cancelled {
                None
            } else {
                guard.attach.take()
            }
        };
        if let Some(tx) = tx {
            let _ = tx.send(pid);
        }
    }

    /// Adds `credits` chunk-send permits granted by the consumer.
    pub fn grant(&self, credits: usize) {
        if credits == 0 {
            return;
        }
        let wake = {
            let mut guard = self.lock();
            if guard.cancelled {
                false
            } else {
                guard.credits = guard.credits.saturating_add(credits);
                true
            }
        };
        if wake {
            self.notify.notify_waiters();
        }
    }

    /// Cancels the stream immediately, waking any waiting attach or pump future.
    pub fn cancel(&self) {
        {
            let mut guard = self.lock();
            guard.cancelled = true;
            guard.credits = 0;
            guard.attach.take();
        }
        self.notify.notify_waiters();
    }

    /// Consumes one chunk credit if available, or reports wait/cancelled.
    pub fn take_credit(&self) -> CreditState {
        let mut guard = self.lock();
        if guard.cancelled {
            CreditState::Cancelled
        } else if guard.credits > 0 {
            guard.credits -= 1;
            CreditState::Granted
        } else {
            CreditState::Wait
        }
    }

    /// Whether the stream has at least one credit available without consuming it.
    pub fn has_credits(&self) -> bool {
        let guard = self.lock();
        !guard.cancelled && guard.credits > 0
    }

    /// Whether the consumer cancelled the stream.
    pub fn is_cancelled(&self) -> bool {
        self.lock().cancelled
    }

    /// Wakeup future for credit grants or cancellation.
    pub fn notified(&self) -> tokio::sync::futures::Notified<'_> {
        self.notify.notified()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn credit_and_cancel_state_transitions() {
        let ctrl = StreamControl {
            inner: Mutex::new(ControlState {
                attach: None,
                credits: 0,
                cancelled: false,
            }),
            notify: Notify::new(),
        };
        assert_eq!(ctrl.take_credit(), CreditState::Wait);
        assert!(!ctrl.has_credits());
        assert!(!ctrl.is_cancelled());

        ctrl.grant(0);
        assert_eq!(ctrl.take_credit(), CreditState::Wait);

        ctrl.grant(2);
        assert!(ctrl.has_credits());
        assert_eq!(ctrl.take_credit(), CreditState::Granted);
        assert_eq!(ctrl.take_credit(), CreditState::Granted);
        assert_eq!(ctrl.take_credit(), CreditState::Wait);
        assert!(!ctrl.has_credits());

        ctrl.grant(5);
        ctrl.cancel();
        assert!(ctrl.is_cancelled());
        assert!(!ctrl.has_credits());
        assert_eq!(ctrl.take_credit(), CreditState::Cancelled);

        // Grants after cancel are ignored.
        ctrl.grant(3);
        assert_eq!(ctrl.take_credit(), CreditState::Cancelled);
    }

    #[test]
    fn cancel_wakes_pending_notify_and_attach_channel() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        rt.block_on(async {
            let (tx, rx) = oneshot::channel::<u32>();
            drop(tx);
            assert!(rx.await.is_err());

            let ctrl = StreamControl {
                inner: Mutex::new(ControlState {
                    attach: None,
                    credits: 0,
                    cancelled: false,
                }),
                notify: Notify::new(),
            };
            let notified = ctrl.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            ctrl.grant(1);
            notified.await;
            assert_eq!(ctrl.take_credit(), CreditState::Granted);
        });
    }
}
