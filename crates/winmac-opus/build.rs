//! Builds libopus (Xiph.Org, BSD-3-Clause; COPYING beside its sources) from `WINMAC_OPUS_SRC` or
//! by default `third-party/opus-1.5.2` in this workspace: float CELT, SILK, and Opus sources with
//! x86 runtime SIMD dispatch (SSE/SSE2 baseline, SSE4.1 and AVX2/FMA probed at runtime).

use std::path::{Path, PathBuf};

/// A make line's continuation mark.
const BACKSLASH: char = 92 as char;

/// Source paths listed under `var` in a `*_sources.mk` file (`VAR = \ a.c \ b.c`).
fn listed(root: &Path, mk: &str, var: &str) -> Vec<PathBuf> {
    let text =
        std::fs::read_to_string(root.join(mk)).unwrap_or_else(|e| panic!("libopus: {mk}: {e}"));
    let mut out = Vec::new();
    let mut inside = false;
    for line in text.lines() {
        let line = line.trim();
        if !inside {
            if let Some(rest) = line.strip_prefix(var) {
                let rest = rest.trim_start();
                if let Some(rest) = rest.strip_prefix('=') {
                    inside = true;
                    for word in rest.split_whitespace().filter(|w| *w != "\\") {
                        out.push(root.join(word));
                    }
                    if !line.ends_with(BACKSLASH) {
                        inside = false;
                    }
                }
            }
            continue;
        }
        for word in line.split_whitespace().filter(|w| *w != "\\") {
            out.push(root.join(word));
        }
        if !line.ends_with(BACKSLASH) {
            inside = false;
        }
    }
    out
}

fn main() {
    let root = std::env::var_os("WINMAC_OPUS_SRC")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("..")
                .join("..")
                .join("third-party")
                .join("opus-1.5.2")
        });
    println!("cargo:rerun-if-env-changed=WINMAC_OPUS_SRC");
    println!("cargo:rerun-if-changed={}", root.display());
    if !root.join("include").join("opus.h").exists() {
        panic!(
            "libopus: no sources at {} (set WINMAC_OPUS_SRC)",
            root.display()
        );
    }
    let arch = std::env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let msvc = std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc");
    let x86 = arch == "x86_64";

    let mut common: Vec<PathBuf> = Vec::new();
    common.extend(listed(&root, "celt_sources.mk", "CELT_SOURCES"));
    common.extend(listed(&root, "silk_sources.mk", "SILK_SOURCES"));
    common.extend(listed(&root, "silk_sources.mk", "SILK_SOURCES_FLOAT"));
    common.extend(listed(&root, "opus_sources.mk", "OPUS_SOURCES"));
    common.extend(listed(&root, "opus_sources.mk", "OPUS_SOURCES_FLOAT"));
    let mut avx2: Vec<PathBuf> = Vec::new();
    let mut sse41: Vec<PathBuf> = Vec::new();
    if x86 {
        common.extend(listed(&root, "celt_sources.mk", "CELT_SOURCES_X86_RTCD"));
        common.extend(listed(&root, "celt_sources.mk", "CELT_SOURCES_SSE"));
        common.extend(listed(&root, "celt_sources.mk", "CELT_SOURCES_SSE2"));
        common.extend(listed(&root, "silk_sources.mk", "SILK_SOURCES_X86_RTCD"));
        sse41.extend(listed(&root, "celt_sources.mk", "CELT_SOURCES_SSE4_1"));
        sse41.extend(listed(&root, "silk_sources.mk", "SILK_SOURCES_SSE4_1"));
        avx2.extend(listed(&root, "celt_sources.mk", "CELT_SOURCES_AVX2"));
        avx2.extend(listed(&root, "silk_sources.mk", "SILK_SOURCES_AVX2"));
        avx2.extend(listed(&root, "silk_sources.mk", "SILK_SOURCES_FLOAT_AVX2"));
    }
    let release = std::env::var("PROFILE").as_deref() == Ok("release");

    let setup = |b: &mut cc::Build| {
        b.include(root.join("include"))
            .include(&root)
            .include(root.join("celt"))
            .include(root.join("silk"))
            .include(root.join("silk").join("float"))
            .include(root.join("src"))
            .define("OPUS_BUILD", None)
            .define("USE_ALLOCA", None)
            .define("HAVE_LRINTF", None)
            .define("HAVE_LRINT", None)
            .warnings(false)
            .opt_level(2);
        if !release {
            b.define("ENABLE_HARDENING", None);
        }
        if x86 {
            b.define("OPUS_HAVE_RTCD", None)
                .define("CPU_INFO_BY_C", None)
                .define("OPUS_X86_MAY_HAVE_SSE", None)
                .define("OPUS_X86_MAY_HAVE_SSE2", None)
                .define("OPUS_X86_PRESUME_SSE", None)
                .define("OPUS_X86_PRESUME_SSE2", None)
                .define("OPUS_X86_MAY_HAVE_SSE4_1", None)
                .define("OPUS_X86_MAY_HAVE_AVX2", None);
        }
    };
    if !sse41.is_empty() {
        let mut b = cc::Build::new();
        setup(&mut b);
        if msvc && !b.get_compiler().is_like_clang_cl() {
            common.extend(sse41);
        } else {
            b.flag("-msse4.1")
                .files(&sse41)
                .compile("winmac_opus_sse41");
        }
    }
    if !avx2.is_empty() {
        let mut b = cc::Build::new();
        setup(&mut b);
        if msvc {
            b.flag("/arch:AVX2");
            if release && b.get_compiler().is_like_clang_cl() {
                b.flag("/clang:-ffp-contract=off");
            } else if release {
                b.flag("/fp:precise");
            }
        } else {
            b.flag("-mavx2").flag("-mfma").flag("-mavx");
        }
        b.files(&avx2).compile("winmac_opus_avx2");
    }
    let mut b = cc::Build::new();
    setup(&mut b);
    b.files(&common).compile("winmac_opus");
}
