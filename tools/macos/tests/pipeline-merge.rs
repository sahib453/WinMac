use std::collections::{HashSet, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Instant;

mod metal {
    #[derive(Default)]
    pub struct Stream(pub Vec<u64>);
    impl Stream {
        pub const BARRIER_WORD: u64 = 65543;
        pub fn words(&self) -> &[u64] {
            &self.0
        }
        pub fn sealed(&mut self) -> &[u64] {
            &self.0
        }
    }
}

#[derive(Default)]
struct Segment {
    stream: metal::Stream,
}

#[allow(dead_code)]
mod packets {
    include!("packets.rs");
}
use packets::Packet;

#[derive(Default)]
struct Pins {
    handles: HashSet<u64>,
    had_miss: bool,
}

static RELEASED: Mutex<Vec<u64>> = Mutex::new(Vec::new());
fn unpin_handles(handles: Vec<u64>) {
    RELEASED.lock().unwrap().extend(handles);
}
include!("pins.rs");

#[derive(Default)]
struct Owed {
    writes: Vec<u64>,
    signals: Vec<u64>,
    pending_ids: Vec<u64>,
    segments: Vec<u64>,
    staging: Vec<u64>,
    pins: Pins,
}

enum SubmitJob {
    Batch {
        seq: u64,
        words: Packet,
        keep_bytes: Vec<u64>,
        owed: Owed,
    },
    Uploads {
        seq: u64,
        stream: metal::Stream,
        staging: Vec<u64>,
    },
    Boundary,
}
include!("queue.rs");

fn batch(seq: u64, size: usize, count: u64) -> SubmitJob {
    let mut words = Packet::new(true);
    words.resolved(vec![seq; size]);
    SubmitJob::Batch {
        seq,
        words,
        keep_bytes: vec![seq],
        owed: Owed {
            writes: vec![seq],
            signals: vec![seq],
            pending_ids: vec![seq],
            segments: vec![seq],
            staging: vec![seq],
            pins: Pins {
                handles: (seq..seq + count).collect(),
                had_miss: seq == 2,
            },
        },
    }
}

fn upload(size: usize) -> SubmitJob {
    SubmitJob::Uploads {
        seq: 0,
        stream: metal::Stream(vec![0; size]),
        staging: vec![0],
    }
}

fn boundaries() {
    for first in [SubmitJob::Boundary, upload(1), batch(1, 1, 0)] {
        let mut queue = VecDeque::from([SubmitJob::Boundary, batch(2, 1, 0)]);
        let mut detached = VecDeque::new();
        detach_followers(&first, &mut queue, &mut detached, MAX_MERGED_WORDS);
        assert!(detached.is_empty());
        assert_eq!(queue.len(), 2);
    }
    for wide in [false, true] {
        for size in [
            0, 1, 55_995, 55_998, 56_000, 87_995, 87_998, 88_000, 100_000,
        ] {
            for prefix in [false, true] {
                for stops in [false, true] {
                    let first = if prefix {
                        upload(size)
                    } else {
                        batch(1, size, 0)
                    };
                    let mut queue =
                        VecDeque::from([batch(2, 2, 0), batch(3, 2, 0), batch(4, 1, 0)]);
                    if stops {
                        queue.insert(1, batch(5, 0, 0));
                    }
                    queue.push_back(SubmitJob::Boundary);
                    let limit = merge_window(&queue, wide);
                    let mut detached = VecDeque::new();
                    detach_followers(&first, &mut queue, &mut detached, limit);
                    let mut reference =
                        VecDeque::from([batch(2, 2, 0), batch(3, 2, 0), batch(4, 1, 0)]);
                    if stops {
                        reference.insert(1, batch(5, 0, 0));
                    }
                    reference.push_back(SubmitJob::Boundary);
                    let other = if prefix {
                        upload(size)
                    } else {
                        batch(1, size, 0)
                    };
                    let before = merge(other, &mut reference, limit);
                    let after = merge(first, &mut detached, limit);
                    assert!(detached.is_empty());
                    assert_eq!(queue.len(), reference.len());
                    let SubmitJob::Batch {
                        words: left,
                        seq: left_seq,
                        owed: left_owed,
                        ..
                    } = before
                    else {
                        panic!()
                    };
                    let SubmitJob::Batch {
                        words: right,
                        seq: right_seq,
                        owed: right_owed,
                        ..
                    } = after
                    else {
                        panic!()
                    };
                    assert_eq!(left_seq, right_seq);
                    assert_eq!(left_owed.staging, right_owed.staging);
                    assert_eq!(left_owed.signals, right_owed.signals);
                    assert_eq!(
                        left.payload(&mut Vec::new()),
                        right.payload(&mut Vec::new())
                    );
                }
            }
        }
    }
}

fn main() {
    boundaries();
    let args: Vec<_> = std::env::args().collect();
    let detach = args[1] == "1";
    let profile = args[3].as_str();
    let text = if args[2] == "-" {
        " flow936 0 0 2 64\n flow936 0 0 5 2048\n flow936 0 0 8 62000\n".repeat(100)
    } else {
        std::fs::read_to_string(&args[2]).unwrap()
    };
    let mut held = Vec::new();
    let mut elapsed = Vec::new();
    let mut scratch = Vec::new();
    let mut group = VecDeque::new();
    let mut wide = 0;
    for line in text.lines() {
        let Some((_, fields)) = line.split_once(" flow936 ") else {
            continue;
        };
        let mut data = fields.split_whitespace().skip(2);
        let count = data.next().unwrap().parse::<usize>().unwrap();
        let size = data.next().unwrap().parse::<usize>().unwrap();
        if count < 2 || size > 88_001 || count > (size + 1) / 2 {
            continue;
        }
        wide += usize::from(size > 56_000);
        let unit = (size - count + 1) / count;
        let mut queue = VecDeque::new();
        let mut expected = Vec::new();
        let mut pins = HashSet::new();
        let mut duplicates = Vec::new();
        for index in 0..count {
            let seq = index as u64 + 1;
            let length = if index + 1 == count {
                size - (unit + 1) * index
            } else {
                unit
            };
            let handles = match profile {
                "empty" => 0,
                "mixed" => [0, 1, 4, 16, 64, 8][(elapsed.len() + index) % 6],
                "heavy" if index == 0 => 4,
                "heavy" => 64,
                _ => panic!("unknown pin profile"),
            };
            for handle in seq..seq + handles {
                if !pins.insert(handle) {
                    duplicates.push(handle)
                }
            }
            if index > 0 {
                expected.push(metal::Stream::BARRIER_WORD)
            }
            expected.extend(std::iter::repeat_n(seq, length));
            queue.push_back(batch(seq, length, handles));
        }
        queue.push_back(SubmitJob::Boundary);
        let shared = Mutex::new(queue);
        let mut locked = shared.lock().unwrap();
        let start = Instant::now();
        let first = locked.pop_front().unwrap();
        let limit = merge_window(&locked, true);
        let job;
        let released;
        if detach {
            detach_followers(&first, &mut locked, &mut group, limit);
            drop(locked);
            released = Instant::now();
            job = merge(first, &mut group, limit);
            assert!(group.is_empty());
        } else {
            job = merge(first, &mut locked, limit);
            drop(locked);
            released = Instant::now();
        }
        let SubmitJob::Batch {
            seq,
            words,
            keep_bytes,
            owed,
        } = job
        else {
            panic!()
        };
        let payload = words.payload(&mut scratch);
        elapsed.push(start.elapsed().as_nanos());
        held.push((released - start).as_nanos());
        assert_eq!(payload, expected);
        assert_eq!(seq, count as u64);
        assert_eq!(shared.into_inner().unwrap().len(), 1);
        let ids: Vec<_> = (1..=seq).collect();
        for values in [
            keep_bytes,
            owed.writes,
            owed.signals,
            owed.pending_ids,
            owed.segments,
            owed.staging,
        ] {
            assert_eq!(values, ids);
        }
        assert_eq!(owed.pins.handles, pins);
        assert!(owed.pins.had_miss);
        let mut actual = RELEASED.lock().unwrap();
        actual.sort_unstable();
        duplicates.sort_unstable();
        assert_eq!(*actual, duplicates);
        actual.clear();
    }
    assert!(!held.is_empty());
    held.sort_unstable();
    elapsed.sort_unstable();
    let last = held.len() - 1;
    println!(
        "detach={} samples={} wide={} hold_p50_ns={} hold_p99_ns={} total_p50_ns={} total_p99_ns={}",
        args[1],
        held.len(),
        wide,
        held[last / 2],
        held[last * 99 / 100],
        elapsed[last / 2],
        elapsed[last * 99 / 100]
    );
}
