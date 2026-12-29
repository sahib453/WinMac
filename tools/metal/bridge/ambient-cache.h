#pragma once

// Packed 160x90 float4(light.xyz, sample_z) written by `cached_gather` and reused by
// `cached_raise`, `cached_hold`, and `cached_hold_f` when depth texture and projection match.
static id<MTLBuffer> ambient_depth;
static id<MTLComputePipelineState> cached_gather, cached_raise, cached_hold, cached_hold_f;
static MTLSize cached_raise_threads;
static BOOL ambient_bh_enabled;
// Guarded by `submit_lock`.
static struct { u64 tex; uint32_t w, h, near_z_bits, tan_y_bits; } ambient_depth_key;

static inline void ambient_depth_note_gather(bool store_depth, u64 tex, const u64 *o)
{
    if (store_depth && o[8] >= 112) {
        const uint32_t *cs = (const uint32_t *)(uintptr_t)o[7];
        ambient_depth_key.tex = tex;
        ambient_depth_key.w = cs[7];
        ambient_depth_key.h = cs[8];
        ambient_depth_key.near_z_bits = cs[3];
        ambient_depth_key.tan_y_bits = cs[4];
    } else {
        ambient_depth_key.tex = 0;
    }
}

static inline id<MTLComputePipelineState> ambient_depth_match_hold(const u64 *o)
{
    if (!ambient_depth || !o[2] || o[2] != ambient_depth_key.tex || o[8] < 112) return nil;
    const uint32_t *cs = (const uint32_t *)(uintptr_t)o[7];
    uint32_t dw = (o[0] == 6) ? cs[7] : cs[26];
    uint32_t dh = (o[0] == 6) ? cs[8] : cs[27];
    id<MTLComputePipelineState> hp = (o[0] == 6) ? cached_hold : cached_hold_f;
    if (hp && cs[9] == 0 && dw == ambient_depth_key.w && dh == ambient_depth_key.h &&
        cs[3] == ambient_depth_key.near_z_bits && cs[4] == ambient_depth_key.tan_y_bits)
        return hp;
    return nil;
}
