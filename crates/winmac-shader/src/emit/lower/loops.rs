//! Where a compute program leaves a loop past the limit on its rounds ([`super::super::loop_limit`]).

use super::*;

impl Lower<'_> {
    /// Fills [`Lower::loop_exits`].
    pub(super) fn find_loop_exits(&mut self, order: &[usize]) {
        let blocks = &self.x.p.blocks;
        for &header in order.iter().filter(|b| self.counters.contains_key(b)) {
            let latches: Vec<usize> = blocks[header].preds.iter().copied()
                .filter(|&q| self.block[q].is_some() && self.rpo[header] <= self.rpo[q]).collect();
            if !latches.iter().any(|&q| matches!(self.x.st.exits[q], LaneExit::Jump(_))) {
                continue;
            }
            let mut inside = vec![false; blocks.len()];
            inside[header] = true;
            let mut stack = latches;
            while let Some(b) = stack.pop() {
                if !std::mem::replace(&mut inside[b], true) {
                    stack.extend(blocks[b].preds.iter().copied().filter(|&q| self.block[q].is_some()));
                }
            }
            for &b in order.iter().filter(|&&b| inside[b]) {
                if self.lockstep.is_some_and(|l| l.branches.contains_key(&b)) {
                    continue;
                }
                if let LaneExit::Branch { taken, not_taken, .. } = self.x.st.exits[b]
                    && inside[taken] != inside[not_taken]
                {
                    self.loop_exits.entry(b).or_default().push((header, inside[not_taken]));
                }
            }
        }
    }
}
