//! Dynamic mesh shader output counts (`WINMAC_MESH_EXACT`): emit the shader's
//! runtime vertex and primitive counts from console `s_sendmsg 9` (`m0 = v | (p << 12)`)
//! instead of always passing the declared maxima to `setMeshOutputCounts`.
//!
//! The console shader sends its allocation request from thread 0 inside a
//! branch, whereas DXIL requires a single threadgroup-uniform
//! `setMeshOutputCounts` dominating every output write. When both count values
//! are produced in the request block's immediate dominator `D` and `D`
//! dominates all exports and exits outside any loop, `setMeshOutputCounts` is
//! emitted at the exit of `D`.

use std::collections::{HashMap, HashSet};

use crate::gfx10::{Fields, Operand};
use crate::ir::{Exit, M0, Program, Reg, Value};

/// Whether dynamic mesh output counts are enabled (`WINMAC_MESH_EXACT`, on by
/// default; `0`/`off`/`false` disables).
pub fn mesh_exact_enabled() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        !matches!(
            std::env::var("WINMAC_MESH_EXACT")
                .ok()
                .as_deref()
                .map(str::trim),
            Some("0" | "off" | "OFF" | "false" | "FALSE" | "no" | "NO")
        )
    })
}

/// Where the runtime counts are produced and where `setMeshOutputCounts` goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Plan {
    /// IR block D: immediate dominator of the `s_sendmsg 9` request block.
    pub block: usize,
    pub vertices: Value,
    pub primitives: Value,
}

const SHAPE: &str = "m0 shape";

/// Computes the dynamic mesh count plan for `p` whose exports live in
/// `export_blocks`, or returns why the shader must fall back to maxima.
pub(super) fn plan(
    p: &Program,
    export_blocks: &HashSet<usize>,
    alloc_req: u16,
) -> Result<Plan, &'static str> {
    let requests: Vec<(usize, usize)> = p
        .blocks
        .iter()
        .enumerate()
        .flat_map(|(b, blk)| blk.insts.iter().enumerate().map(move |(i, inst)| (b, i, inst)))
        .filter(|(_, _, inst)| {
            inst.name() == "s_sendmsg"
                && matches!(inst.fields, Fields::Sopp { imm } if imm & 0xF == alloc_req)
        })
        .map(|(b, i, _)| (b, i))
        .collect();
    let &[(a, ri)] = &requests[..] else {
        return Err("requests");
    };
    let mut def: HashMap<Value, (usize, usize)> = HashMap::new();
    for (b, blk) in p.blocks.iter().enumerate() {
        for (i, inst) in blk.insts.iter().enumerate() {
            for &(_, w) in &inst.writes {
                def.insert(w, (b, i));
            }
        }
    }
    let inst_at = |(b, i): (usize, usize)| &p.blocks[b].insts[i];
    let scalar_src = |inst: &crate::ir::Inst, k: usize| -> Option<Value> {
        let Fields::Sop { src, .. } = &inst.fields else {
            return None;
        };
        match src.get(k)? {
            &Operand::Scalar { code, dwords: 1 } => inst.read(Reg::S(code)),
            _ => None,
        }
    };
    let moves = |mut v: Value| -> Value {
        for _ in 0..64 {
            match def.get(&v).map(|&s| inst_at(s)) {
                Some(inst) if inst.name() == "s_mov_b32" => match scalar_src(inst, 0) {
                    Some(w) => v = w,
                    None => break,
                },
                _ => break,
            }
        }
        v
    };
    let m0 = inst_at((a, ri)).read(Reg::S(M0)).ok_or(SHAPE)?;
    let or = def.get(&moves(m0)).map(|&s| inst_at(s)).ok_or(SHAPE)?;
    if or.name() != "s_or_b32" {
        return Err(SHAPE);
    }
    let sides = [
        scalar_src(or, 0).ok_or(SHAPE)?,
        scalar_src(or, 1).ok_or(SHAPE)?,
    ]
    .map(moves);
    let shifted = |v: Value| -> Option<Value> {
        let inst = def.get(&v).map(|&s| inst_at(s))?;
        let Fields::Sop { src, .. } = &inst.fields else {
            return None;
        };
        let by_12 = matches!(src.get(1), Some(Operand::Const(140)) | Some(Operand::Literal(12)));
        (inst.name() == "s_lshl_b32" && by_12)
            .then(|| scalar_src(inst, 0))
            .flatten()
            .map(moves)
    };
    let (vertices, primitives) = match (shifted(sides[0]), shifted(sides[1])) {
        (None, Some(pr)) => (sides[0], pr),
        (Some(pr), None) => (sides[1], pr),
        _ => return Err(SHAPE),
    };
    // Both count values must be defined outside the request block.
    let phis_a: HashSet<Value> = p.blocks[a].phis.iter().map(|phi| phi.value).collect();
    for v in [vertices, primitives] {
        if def.get(&v).is_some_and(|d| d.0 == a) || phis_a.contains(&v) {
            return Err(SHAPE);
        }
    }
    let order = crate::ir::reverse_postorder(&p.blocks);
    let mut index = vec![usize::MAX; p.blocks.len()];
    for (n, &b) in order.iter().enumerate() {
        index[b] = n;
    }
    let idom = crate::ir::idoms(&p.blocks, &order, &index);
    let d = idom[a];
    if d == usize::MAX || d == a {
        return Err("request in the entry");
    }
    let without_d = reached(p, 0, d);
    if export_blocks.contains(&d) || export_blocks.iter().any(|&e| without_d[e]) {
        return Err("export not behind");
    }
    let ends = |b: usize| matches!(p.blocks[b].exit, Exit::End | Exit::Indirect);
    if d != 0 && (0..p.blocks.len()).any(|b| without_d[b] && ends(b)) {
        return Err("not every lane");
    }
    // Reject if D lies in a loop (reachable from its own successors).
    let mut again = vec![false; p.blocks.len()];
    let mut stack: Vec<usize> = p.blocks[d].exit.successors();
    while let Some(b) = stack.pop() {
        if b == d {
            return Err("in a loop");
        }
        if !std::mem::replace(&mut again[b], true) {
            stack.extend(p.blocks[b].exit.successors());
        }
    }
    Ok(Plan {
        block: d,
        vertices,
        primitives,
    })
}

fn reached(p: &Program, from: usize, avoid: usize) -> Vec<bool> {
    let mut seen = vec![false; p.blocks.len()];
    if from == avoid {
        return seen;
    }
    let mut stack = vec![from];
    seen[from] = true;
    while let Some(b) = stack.pop() {
        for s in p.blocks[b].exit.successors() {
            if s != avoid && !seen[s] {
                seen[s] = true;
                stack.push(s);
            }
        }
    }
    seen
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ir;

    #[test]
    fn extracts_plan_for_standard_mesh_alloc_pattern() {
        // Block 0 (D):
        //   s_mov_b32 s2, 32       (vertices)
        //   s_mov_b32 s3, 16       (primitives)
        //   s_cmp_eq_u32 s0, 0
        //   s_cbranch_scc0 +4      (skip request block)
        // Block 1 (A, request):
        //   s_lshl_b32 s4, s3, 12
        //   s_or_b32 m0, s2, s4
        //   s_sendmsg 9            (GS_ALLOC_REQ)
        // Block 2 (post):
        //   s_endpgm
        let words: &[u32] = &[
            0xBE82_03A0, // s_mov_b32 s2, 32
            0xBE83_0390, // s_mov_b32 s3, 16
            0xBF00_8000, // s_cmp_eq_u32 s0, 0
            0xBF84_0003, // s_cbranch_scc0 +3
            0x8F04_8C03, // s_lshl_b32 s4, s3, 12
            0x887C_0402, // s_or_b32 m0, s2, s4
            0xBF90_0009, // s_sendmsg 9
            0xBF81_0000, // s_endpgm
        ];
        let code: Vec<u8> = words.iter().flat_map(|w| w.to_le_bytes()).collect();
        let p = ir::build(&code, false, 8).expect("ir::build");
        let exports: HashSet<usize> = [2].into_iter().collect();
        let pl = plan(&p, &exports, 9).expect("plan");
        assert_eq!(pl.block, 0);
    }

    #[test]
    fn rejects_export_in_dominator_block() {
        let words: &[u32] = &[
            0xBE82_03A0, // s_mov_b32 s2, 32
            0xBE83_0390, // s_mov_b32 s3, 16
            0xBF00_8000, // s_cmp_eq_u32 s0, 0
            0xBF84_0003, // s_cbranch_scc0 +3
            0x8F04_8C03, // s_lshl_b32 s4, s3, 12
            0x887C_0402, // s_or_b32 m0, s2, s4
            0xBF90_0009, // s_sendmsg 9
            0xBF81_0000, // s_endpgm
        ];
        let code: Vec<u8> = words.iter().flat_map(|w| w.to_le_bytes()).collect();
        let p = ir::build(&code, false, 8).expect("ir::build");
        let exports: HashSet<usize> = [0].into_iter().collect();
        assert_eq!(plan(&p, &exports, 9), Err("export not behind"));
    }
}
