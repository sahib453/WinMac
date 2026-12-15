#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
src="$root/crates/winmac-gpu/src/metal/texture.rs"
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-sweep.XXXXXX")
trap 'rm -f "$work/check" "$work/main.rs"; rmdir "$work"' EXIT
{
    cat <<'RUST'
use std::collections::HashMap;
use std::sync::{Arc, Mutex, RwLock};
use std::sync::atomic::{AtomicU64,AtomicUsize,AtomicBool,Ordering};
use std::time::Instant;
use std::hint::black_box;
RUST
    sed -n '/^pub(crate) struct MemoryKey {/,/^}/ { /^pub(crate) struct MemoryKey {/i\
#[derive(Clone,Copy,PartialEq,Eq,Hash,Default,Debug)]
p
}' "$root/crates/winmac-gpu/src/resource.rs"
    cat <<'RUST'
#[derive(Default)]
struct MetalTexture {
    memory:usize, target:bool, pool:Option<u64>, last_used:AtomicU64, live_slots:AtomicUsize,
    evicted:AtomicBool, est_bytes:u64,
}
type Key=(MemoryKey,u64);
type Candidate=(u64,Key,usize,u64);
type Map=HashMap<Key,Arc<MetalTexture>>;
static TEXTURES:RwLock<Option<Map>>=RwLock::new(None);
static MODE:AtomicBool=AtomicBool::new(false);
fn sweep_enabled()->bool { MODE.load(Ordering::Relaxed) }
mod governor {
    use super::*;
    pub static ON:AtomicBool=AtomicBool::new(false);
    pub fn on()->bool { ON.load(Ordering::Relaxed) }
}
mod poolheap {
    use super::*;
    pub static EPOCH:AtomicU64=AtomicU64::new(1);
    pub fn share()->bool { true }
    pub fn placements()->u64 { EPOCH.load(Ordering::Relaxed) }
}
fn of_old_pool(texture:&MetalTexture)->bool {texture.pool.is_some_and(|value|value!=poolheap::placements())}
RUST
    sed -n '/^static STALE:/p; /^static POOL_CHANGED:/p; /^static LAST_PLACEMENT:/p
        /^fn scan_pool(/,/^}/p
        /^fn evict_stale_pool()/,/^    stale.retain/ { /let before = stale.len()/d; /^ *\/\//d; s/super::poolheap/poolheap/g; p; }' "$src"
    printf '%s\n' '}' 'mod scan { use super::*;' 'pub fn collect(frame:u64) -> (u64,u64,usize,Vec<Candidate>) {'
    sed -n '/^    const UNUSED_HIGH:/,/^        (lb, ub, cold, cands)$/ {
        /const UNUSED_LOW:/d
        s/let Some(m) = map.as_ref() else { return };/let m = map.as_ref().unwrap();/
        s/let (live_b, unused_b, cold, mut cands) = {/{/
        p
    }' "$src"
    printf '%s\n' '}}}'
    cat <<'RUST'
fn item(index:u64, bytes:u64, live:usize, last:u64, pool:Option<u64>) -> (Key, Arc<MetalTexture>) {
    ((MemoryKey{address:index,..Default::default()},index),Arc::new(MetalTexture{
        memory:index as usize,est_bytes:bytes,live_slots:AtomicUsize::new(live),
        last_used:AtomicU64::new(last),pool,target:pool.is_some(),..Default::default()
    }))
}
fn check() {
    let (key,old)=item(1,4096,0,0,Some(1));
    *TEXTURES.write().unwrap()=Some(HashMap::from([(key,old.clone())]));
    MODE.store(true,Ordering::Relaxed);
    evict_stale_pool();
    assert!(!old.evicted.load(Ordering::Acquire));
    poolheap::EPOCH.store(2,Ordering::Relaxed);
    evict_stale_pool();
    assert!(old.evicted.load(Ordering::Acquire));
    assert_eq!(STALE.lock().unwrap().len(),1);
    drop(old);
    evict_stale_pool();
    assert!(STALE.lock().unwrap().is_empty());
    let (key,late)=item(2,4096,0,0,Some(1));
    TEXTURES.write().unwrap().as_mut().unwrap().insert(key,late.clone());
    POOL_CHANGED.store(true,Ordering::Release);
    evict_stale_pool();
    assert!(late.evicted.load(Ordering::Acquire));
    drop(late);
    evict_stale_pool();
    assert!(STALE.lock().unwrap().is_empty());
    assert!(!scan_pool(2));
    for unused in [256<<20, (256<<20)+1, 256<<20, 256<<20] {
        *TEXTURES.write().unwrap()=Some(HashMap::from([
            item(1,unused,0,45,None),item(2,0,0,46,None)]));
        MODE.store(false,Ordering::Relaxed);
        let baseline=scan::collect(75);
        assert_eq!(baseline.3.len(),1);
        MODE.store(true,Ordering::Relaxed);
        let candidate=scan::collect(75);
        if unused>256<<20 {
            assert_eq!(candidate.3,baseline.3);
        }
    }
    assert!(scan::collect(75).3.is_empty());
    for governed in [false,true] {
        governor::ON.store(governed,Ordering::Relaxed);
        for (unused,live) in [(256<<20,0),((256<<20)+1,0),(256<<20,0),(1,(3<<30)-1),(1,3<<30),(1,3<<30),(0,0)] {
            *TEXTURES.write().unwrap()=Some(HashMap::from([
                item(1,unused,0,30,None),item(2,live,1,0,None),item(3,0,0,31,None),
                item(4,0,0,0,None),item(5,1<<30,0,0,Some(2))]));
            MODE.store(false,Ordering::Relaxed);
            let baseline=scan::collect(60);
            MODE.store(true,Ordering::Relaxed);
            let candidate=scan::collect(60);
            assert_eq!((candidate.0,candidate.1,candidate.2),(live,unused,2));
            if governed || unused>256<<20 || unused+live>3<<30 {
                assert_eq!(baseline,candidate);
            }
        }
    }
    governor::ON.store(false,Ordering::Relaxed);
}
fn main() {
    check();
    for (count,bytes,label) in [(10826,111,"mid"),(20706,164,"late"),(20706,300,"pressure")] {
        let mut map=Map::new();
        for index in 0..count {
            let (key,value)=item(index,(bytes<<20)/count,0,index%500,None);
            map.insert(key,value);
        }
        for index in 0..1024 {
            let (key,value)=item(index+count,227<<10,1,0,None);
            map.insert(key,value);
        }
        for index in 0..516 {
            let (key,value)=item(index+count+1024,4096,0,0,Some(2));
            map.insert(key,value);
        }
        *TEXTURES.write().unwrap()=Some(map);
        POOL_CHANGED.store(true,Ordering::Release);
        for turn in 0..104 {
            for enabled in [turn%2==1,turn%2==0] {
                MODE.store(enabled,Ordering::Relaxed);
                let frame=600+turn*15;
                let start=Instant::now();
                evict_stale_pool();
                let result=black_box(scan::collect(frame));
                let elapsed=start.elapsed().as_nanos();
                assert_eq!(result.3.len() as u64,if !enabled || bytes>256 {count} else {0});
                if frame%60==0 {assert_eq!(result.2 as u64,count);}
                if turn>=4 {
                    println!("scene={label} enabled={} ns={elapsed} entries={} bytes={}",enabled as u8,
                        result.3.len(),result.3.len()*std::mem::size_of::<Candidate>());
                }
            }
        }
    }
}
RUST
} > "$work/main.rs"
rustc --edition=2024 --target x86_64-apple-darwin -O -D warnings "$work/main.rs" -o "$work/check"
WINMAC_METAL_MEMLOG=1 "$work/check"
