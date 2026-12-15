use std::collections::VecDeque;
use std::sync::{Condvar, Mutex};

pub(super) const RESERVE_AFTER: u64 = 1200;

pub(super) struct Jobs<T> {
    pub(super) items: Mutex<[VecDeque<T>; 2]>,
    available: Condvar,
    urgent: Condvar,
}

impl<T> Jobs<T> {
    pub(super) const fn new() -> Self {
        Self {
            items: Mutex::new([VecDeque::new(), VecDeque::new()]),
            available: Condvar::new(),
            urgent: Condvar::new(),
        }
    }

    pub(super) fn push(&self, item: T, demand: bool) {
        self.items.lock().unwrap_or_else(|err| err.into_inner())[usize::from(!demand)]
            .push_back(item);
        self.available.notify_one();
        if demand {
            self.urgent.notify_one();
        }
    }

    pub(super) fn next<'a>(
        &'a self,
        queues: &mut [VecDeque<T>; 2],
        reserved: bool,
        frame: u64,
    ) -> Result<T, &'a Condvar> {
        if let Some(item) = queues[0].pop_front() {
            return Ok(item);
        }
        if reserved && frame >= RESERVE_AFTER {
            if !queues[1].is_empty() {
                self.available.notify_one();
            }
            return Err(&self.urgent);
        }
        queues[1].pop_front().ok_or(&self.available)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reservation_preserves_early_work_and_demand_order() {
        let jobs = Jobs::new();
        jobs.push(1, false);
        jobs.push(2, false);
        jobs.push(3, true);
        jobs.push(4, true);
        let mut items = jobs.items.lock().unwrap();
        assert_eq!(jobs.next(&mut items, true, RESERVE_AFTER - 1).unwrap(), 3);
        assert_eq!(jobs.next(&mut items, true, RESERVE_AFTER).unwrap(), 4);
        let signal = jobs.next(&mut items, true, RESERVE_AFTER).unwrap_err();
        assert!(std::ptr::eq(signal, &jobs.urgent));
        assert_eq!(jobs.next(&mut items, true, RESERVE_AFTER - 1).unwrap(), 1);
        assert_eq!(jobs.next(&mut items, false, RESERVE_AFTER).unwrap(), 2);
        let signal = jobs.next(&mut items, false, RESERVE_AFTER).unwrap_err();
        assert!(std::ptr::eq(signal, &jobs.available));
    }

    #[test]
    fn demand_wakes_reserved_worker_with_background_work_pending() {
        let jobs = Jobs::new();
        jobs.push(1, false);
        let (ready, waiting) = std::sync::mpsc::channel();
        std::thread::scope(|scope| {
            let worker = scope.spawn(|| {
                let mut items = jobs.items.lock().unwrap();
                let signal = jobs.next(&mut items, true, RESERVE_AFTER).unwrap_err();
                ready.send(()).unwrap();
                let (mut items, timeout) = signal
                    .wait_timeout_while(items, std::time::Duration::from_secs(5), |queues| {
                        queues[0].is_empty()
                    })
                    .unwrap();
                assert!(!timeout.timed_out());
                jobs.next(&mut items, true, RESERVE_AFTER).unwrap()
            });
            waiting
                .recv_timeout(std::time::Duration::from_secs(5))
                .unwrap();
            jobs.push(2, true);
            assert_eq!(worker.join().unwrap(), 2);
        });
    }
}
