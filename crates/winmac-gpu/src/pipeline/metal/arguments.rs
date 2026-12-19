//! Compile the same stage-local root signature that was serialized for Metal.
//! Only the constant count and the identity of each eight-byte argument are fixed.
//! Guest addresses, descriptor contents and the resources they keep alive
//! are resolved by the recording that uses the plan.

use crate::shader_replace::{self, Positions};
use winmac_shader::emit::root::{Param, ParamKind, RootLayout};
use winmac_shader::emit::{
    HostShader, MEMORY_SPACE, ROOT_CBV_SPACE, VIEW_MARKS, VIEW_STRIDES, VIEW_WRITES,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Binding {
    Cbv(u8),
    Srv(u8),
    Uav(u8),
    Strides,
    Tables,
    Shifts,
    Structure {
        table: u8,
        dword: u32,
        index: u8,
        instances: bool,
    },
    Pool,
    Counts,
    Memory,
    Dirty,
    Addresses,
    Marks,
    Writes,
    Samplers,
}

impl Binding {
    fn view(host: &HostShader, param: &Param) -> Self {
        use ParamKind::{Cbv, Srv, Uav};
        if param.space == MEMORY_SPACE {
            return match (param.kind, param.register) {
                (Srv, 0) => Self::Memory,
                (Uav, 0) => Self::Dirty,
                (Srv, 1) => Self::Addresses,
                (Srv, VIEW_MARKS) => Self::Marks,
                (Uav, VIEW_WRITES) => Self::Writes,
                _ => unreachable!("unknown title-memory parameter"),
            };
        }
        // pipeline::layout uses the guest root slot as the view register.
        debug_assert_eq!(param.space, ROOT_CBV_SPACE);
        let slot = param.register as u8;
        let structure = |table, dword, instances| Self::Structure {
            table,
            dword,
            index: slot - shader_replace::SLOT_RTAS,
            instances,
        };
        match param.kind {
            Cbv => Self::Cbv(slot),
            Srv => match slot {
                VIEW_STRIDES => Self::Strides,
                shader_replace::SLOT_TABLES => Self::Tables,
                shader_replace::SLOT_SHIFTS => Self::Shifts,
                _ => match shader_replace::structure_view(host, slot) {
                    Some((table, dword)) => structure(table, dword, false),
                    None => Self::Srv(slot),
                },
            },
            Uav => match shader_replace::positions_view(host, slot) {
                Some(Positions::Instances(table, dword)) => structure(table, dword, true),
                Some(Positions::Pool) => Self::Pool,
                Some(Positions::Counts) => Self::Counts,
                None => Self::Uav(slot),
            },
            ParamKind::Constants { .. } => unreachable!("constants precede the views"),
        }
    }
}

/// A stage starts with its user data, then one aligned u64 per binding.
/// Array order encodes offsets without storing another offset per entry.
pub(crate) struct ArgumentPlan {
    pub(crate) dwords: u32,
    pub(crate) first_byte: usize,
    pub(crate) bindings: Box<[Binding]>,
    pub(crate) samplers: u64,
    pub(crate) traces: bool,
}

impl ArgumentPlan {
    pub(crate) fn new(host: &HostShader, root: &RootLayout, prebuild: bool) -> Self {
        #[cfg(windows)]
        let samplers = if prebuild { 0 } else { crate::descriptor::metal::static_sampler_table(&root.samplers).unwrap_or(0) };
        #[cfg(not(windows))]
        let samplers = { let _ = prebuild; 0 };
        Self::build(host, root, samplers)
    }

    fn build(host: &HostShader, root: &RootLayout, samplers: u64) -> Self {
        let (dwords, views) = match root.params.split_first() {
            Some((
                Param {
                    kind: ParamKind::Constants { dwords },
                    ..
                },
                rest,
            )) => (*dwords, rest),
            _ => (0, root.params.as_slice()),
        };
        let mut bindings = Vec::with_capacity(views.len() + usize::from(!root.samplers.is_empty()));
        bindings.extend(views.iter().map(|p| Binding::view(host, p)));
        // A declared sampler table occupies its slot even if creation failed.
        if !root.samplers.is_empty() {
            bindings.push(Binding::Samplers);
        }
        let traces = bindings.iter().any(|b| {
            matches!(
                b,
                Binding::Structure {
                    instances: false,
                    ..
                }
            )
        });
        let bytes = dwords as usize * 4;
        Self {
            dwords,
            first_byte: if bindings.is_empty() {
                bytes
            } else {
                bytes.next_multiple_of(8)
            },
            bindings: bindings.into_boxed_slice(),
            samplers,
            traces,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pipeline::layout::layout;
    use winmac_shader::emit::root::Visibility;
    use winmac_shader::emit::{StaticSampler, UserData};
    use winmac_shader::native::{HwStage, RootType};

    fn stage(stage: HwStage) -> HostShader {
        HostShader {
            stage,
            dxil: vec![],
            user_data: vec![],
            samplers: vec![],
            static_samplers: vec![],
            root_cbvs: vec![],
            root_srvs: vec![],
            root_uavs: vec![],
            root_srv_bytes: vec![],
            memory: false,
            memory_writes: false,
            view_addresses: false,
            heap: false,
            heap_writes: false,
            view_marks: false,
            host_reads: Default::default(),
        }
    }

    #[test]
    fn graphics_plans_follow_each_serialized_stage_and_share_marks() {
        let mut mesh = stage(HwStage::Ms);
        mesh.user_data.push(UserData {
            index: 4,
            slot: 2,
            root: RootType::Constants,
            dword: 0,
        });
        mesh.root_cbvs = vec![7, 2];
        mesh.root_srvs = vec![0, VIEW_STRIDES];
        mesh.memory = true;
        mesh.view_addresses = true;
        let mut ps = stage(HwStage::Ps);
        ps.root_uavs = vec![1];
        ps.memory_writes = true;
        ps.view_marks = true;
        ps.static_samplers.push(StaticSampler {
            filter: 0x54,
            address: [0; 3],
            mip_lod_bias: 0.,
            max_anisotropy: 1,
            comparison: 0,
            border: 0,
            min_lod: 0.,
            max_lod: 1.,
        });
        let root = layout(
            &[(&mesh, Visibility::Mesh), (&ps, Visibility::Pixel)],
            false,
            true,
        )
        .root;
        let a = ArgumentPlan::build(&mesh, &root.for_stage(Visibility::Mesh), 0);
        assert_eq!((a.dwords, a.first_byte), (8, 32));
        assert_eq!(
            &*a.bindings,
            &[
                Binding::Cbv(7),
                Binding::Cbv(2),
                Binding::Srv(0),
                Binding::Strides,
                Binding::Memory,
                Binding::Addresses,
                Binding::Marks,
                Binding::Writes
            ]
        );
        let b = ArgumentPlan::build(&ps, &root.for_stage(Visibility::Pixel), 0);
        assert_eq!((b.dwords, b.first_byte), (0, 0));
        assert_eq!(
            &*b.bindings,
            &[
                Binding::Uav(1),
                Binding::Dirty,
                Binding::Marks,
                Binding::Writes,
                Binding::Samplers
            ]
        );
    }

    #[test]
    fn compute_replacement_slots_require_the_matching_shader_metadata() {
        let mut cs = stage(HwStage::Cs);
        cs.root_srvs = vec![
            249,
            shader_replace::SLOT_TABLES,
            shader_replace::SLOT_SHIFTS,
        ];
        cs.root_uavs = vec![249, 254, 252];
        let plan = |s: &HostShader| {
            let root = layout(&[(s, Visibility::All)], true, true).root;
            ArgumentPlan::build(s, &root, 0)
        };
        let plain = plan(&cs);
        assert!(!plain.traces);
        assert_eq!(
            &*plain.bindings,
            &[
                Binding::Srv(249),
                Binding::Tables,
                Binding::Shifts,
                Binding::Uav(249),
                Binding::Uav(254),
                Binding::Uav(252)
            ]
        );
        cs.user_data.push(UserData {
            index: 0,
            slot: 13,
            root: RootType::Other(shader_replace::USER_RTAS + 1),
            dword: 2048,
        });
        let replacement = plan(&cs);
        assert!(replacement.traces);
        let structure = |instances| Binding::Structure {
            table: 13,
            dword: 2048,
            index: 1,
            instances,
        };
        assert_eq!(
            &*replacement.bindings,
            &[
                structure(false),
                Binding::Tables,
                Binding::Shifts,
                structure(true),
                Binding::Pool,
                Binding::Counts
            ]
        );
    }

    #[test]
    fn align_views_without_padding_a_constants_only_stage() {
        let mut cs = stage(HwStage::Cs);
        cs.user_data.push(UserData {
            index: 0,
            slot: 0,
            root: RootType::Constants,
            dword: 0,
        });
        cs.root_cbvs.push(3);
        let mut root = layout(&[(&cs, Visibility::All)], true, true).root;
        root.params[0].kind = ParamKind::Constants { dwords: 3 };
        assert_eq!(ArgumentPlan::build(&cs, &root, 0).first_byte, 16);
        root.params.pop();
        assert_eq!(ArgumentPlan::build(&cs, &root, 0).first_byte, 12);
    }
}
