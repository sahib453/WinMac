// All Apple families. A long freeze can itself depress the five-second
// average until the next report. Keep observing after a short recovery.
#[derive(Default)]
pub(super) struct FreezeWatch {
    last: u64,
    dumps: u32,
    stops: u32,
}

impl FreezeWatch {
    pub(super) fn due(&mut self, last: u64, usual: u64, overdue: u64) -> Option<u32> {
        if last == 0 || usual == 0 {
            return None;
        }
        if last != self.last {
            self.last = last;
            self.dumps = 0;
        }
        if self.stops == 0 && usual > 83_000_000 {
            return None;
        }
        if self.dumps == 2 || (self.dumps == 0 && self.stops >= 2)
            || overdue < u64::from(self.dumps + 1) * 5_000_000_000 {
            return None;
        }
        if self.dumps == 0 {
            self.stops += 1;
        }
        self.dumps += 1;
        Some(self.dumps)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn brief_recovery_does_not_hide_second_freeze() {
        let mut watch = FreezeWatch::default();
        let second = 1_000_000_000;
        assert_eq!(watch.due(1, second, 10 * second), None);
        for (last, usual) in [(2, 40_000_000), (3, 2 * second)] {
            assert_eq!(watch.due(last, usual, 5 * second - 1), None);
            assert_eq!(watch.due(last, usual, 5 * second), Some(1));
            assert_eq!(watch.due(last, usual, 9 * second), None);
            assert_eq!(watch.due(last, usual, 10 * second), Some(2));
            assert_eq!(watch.due(last, usual, 26 * second), None);
        }
        assert_eq!(watch.due(4, 40_000_000, 10 * second), None);
    }
}
