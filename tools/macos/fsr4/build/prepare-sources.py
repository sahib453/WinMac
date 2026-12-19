import hashlib
from pathlib import Path
import sys

root = Path(sys.argv[1])
check = sys.argv[2] == "--check"
out = Path(sys.argv[2])
v5 = (root / "src/fsr41x/fsr411_runtime.h").is_file()
if v5:
    manifest = """3b5973b4ebf442d5273a77b5e7473bb71093e3cd6f5e2c4f0a5e76862b045bda  src/fsr41x/fsr411_runtime.h
99c7001a829f382be42b68ccdba2a895888615d5689677061c6c1945407148e5  src/fsr41x/fsr412_session.inc
1ff6877a2a82cae4d00970f3675359bf2ec5d7d5ee26c4bce19aa003bca60fcc  src/fsr41x/shaders/fsr411_mpp.metal
fc5cfe7ead42348be7ad9950c6c3b3f43799667b650d0d7dd201358a1ec73286  src/fsr41x/shaders/fsr411_simd.metal
afda6b32cd4f3f02ce7d84084e31a46b7a121c4d8191c1c979e1bc08beb3b436  src/fsr41x/shaders/fsr411_helpers.metal
9238fa68bf13cc08034f25cca166aa388e6fe7085f6b298c25092093b2417b4d  src/fsr41x/fsr411_mpp_policy.h
b9babc06275a638736485acb43f8f799de08b993be6efa502338c321c4cb0cf6  src/fsr41x/fsr411_model.h
2e345c14d57bca459416381d08088960e6bad5139967e0384631ba8e25cfb77f  src/fsr41x/fsr412_neural_tile.h
096882b52a448aefc1e988165015961bd5dbcecb3ae12bb6f3a88e47581d5719  src/fsr41x/fsr41x_reduced_grid.h
867f733a9f60cf565bdda7e6edeb05c7d569bb80069b583994a5e766c0882f33  src/fsr41x/fsr411_simd_weights.h
771f8806e4cbfc2edeb2df0123f8448ce22692b19a159ccf9c7f89ff0adf93c7  src/fsr41x/fsr411_scratch_layout.h
486daef1dc04f9ec801279b742f20f2a20ece17c98025b588a78d6fc6097466e  src/common/fsr4_input.h
83865571ce5630f98485b5541528617fb64f2398cf4ad4e251f62ad3de689a85  src/common/fsr4_log.h
872f74cf4c056b37807478f262344980ef4508cb19633e5ef1c0470ab204bafb  src/fsr41x/shaders/fsr41x_reduced_grid.metal
07d85b5152a616bf9c8d8e7df44b15ce73c2b26cf1aa71719893f7da81c3b438  src/fsr41x/shaders/fsr41x_rg_heads_mpp.metal
"""
    # Also accept the narrowly scoped local 720p AE1 tile specialization.
    # The optional wide POST requires the GPU layout test, split
    # auto-exposure, exact geometry and an MPP Lite session.
    # The unmodified upstream runtime remains a supported build input.
    base = "3b5973b4ebf442d5273a77b5e7473bb71093e3cd6f5e2c4f0a5e76862b045bda"
    specialized = "8e5d151cfb715cb3419633731b3ddb33584f9ce8bbed45eaf6474e30d1f3861b"
    runtime = hashlib.sha256((root / "src/fsr41x/fsr411_runtime.h").read_bytes()).hexdigest()
    if runtime == specialized:
        manifest = manifest.replace(base, specialized)
    # The port's own v4.7 release, which install.sh downloads: the same layout before the tag's wide POST.
    v47 = runtime == "6a593ab8e3da11ab02736bb1e97c6a10cf300de3b21cf89f50f48b84d00d4918"
    if v47:
        manifest = """6a593ab8e3da11ab02736bb1e97c6a10cf300de3b21cf89f50f48b84d00d4918  src/fsr41x/fsr411_runtime.h
787f2b975acea31e621baae4511260fb0ba49a96d68c982a4eea1798c98ad83a  src/fsr41x/fsr412_session.inc
256948b7ed3c70b169bf1450cd8a0fa81c18a1c338a5e3a4cbd381bc54c18c3f  src/fsr41x/shaders/fsr411_mpp.metal
fc5cfe7ead42348be7ad9950c6c3b3f43799667b650d0d7dd201358a1ec73286  src/fsr41x/shaders/fsr411_simd.metal
afda6b32cd4f3f02ce7d84084e31a46b7a121c4d8191c1c979e1bc08beb3b436  src/fsr41x/shaders/fsr411_helpers.metal
3fb3e926bcc20011dcdc89241b67e6fd26b52ca60a4cb2dc5b148cd24d3b7dba  src/fsr41x/fsr411_mpp_policy.h
53241ebc19cd92a46695dbdc63fa130965748bc52d8e8ba51f673de6aa665060  src/fsr41x/fsr411_model.h
2e345c14d57bca459416381d08088960e6bad5139967e0384631ba8e25cfb77f  src/fsr41x/fsr412_neural_tile.h
f51116885af716a39f46216e8c5512b16613736a36c25098f2c760f3db26fc0b  src/fsr41x/fsr41x_reduced_grid.h
867f733a9f60cf565bdda7e6edeb05c7d569bb80069b583994a5e766c0882f33  src/fsr41x/fsr411_simd_weights.h
771f8806e4cbfc2edeb2df0123f8448ce22692b19a159ccf9c7f89ff0adf93c7  src/fsr41x/fsr411_scratch_layout.h
486daef1dc04f9ec801279b742f20f2a20ece17c98025b588a78d6fc6097466e  src/common/fsr4_input.h
83865571ce5630f98485b5541528617fb64f2398cf4ad4e251f62ad3de689a85  src/common/fsr4_log.h
7f403c1291415d15b443003ddb89514c9db2ed2d18346d668325f0339c5af19b  src/fsr41x/shaders/fsr41x_reduced_grid.metal
"""
else:
    v47 = False
    manifest = """9cff06a400f614b1218073b56f4d3a7a5d692f045f64dfa51997de672978b6e3  src/fsr411_runtime.h
486daef1dc04f9ec801279b742f20f2a20ece17c98025b588a78d6fc6097466e  src/fsr4_input.h
83865571ce5630f98485b5541528617fb64f2398cf4ad4e251f62ad3de689a85  src/fsr4_log.h
56b0a9d599da10a201a16ab073b877b2d0664bd484de22769096a83f4f269d83  src/fsr411_model.h
17b40f8f5735ba5e101e3a8700e5ae1c1b16d48f4faba9ec33d12fc67a77d743  src/fsr411_mpp_policy.h
611c09478aa32d2cb68670a620f345e99e88ac3eaa531c37b888f97861bd1ed4  src/fsr411_simd_weights.h
771f8806e4cbfc2edeb2df0123f8448ce22692b19a159ccf9c7f89ff0adf93c7  src/fsr411_scratch_layout.h
2e345c14d57bca459416381d08088960e6bad5139967e0384631ba8e25cfb77f  src/fsr412_neural_tile.h
62778066a80ab3af42fa0c320bc309353cb344badaf4b7660174e09b58f72f00  src/fsr412_original_geometry.h
e7ba769a932ca41ea2f1d883a74a21a88ab83473d33c74affd7f9db77e80f1e1  src/fsr412_mpp_policy.h
906bd009b52c0905c7fab9a3fe99c03154bdd47360ed9169f23654b9b28ebce4  src/fsr412_session.inc
1cbbbaa776fb2cf5ca33c58abe7425abd884fc2c361b2e9feaa8f7a6d510b418  src/fsr412_original_session.inc
afda6b32cd4f3f02ce7d84084e31a46b7a121c4d8191c1c979e1bc08beb3b436  src/fsr411_helpers.metal
44f32758642473dd4e805f5d5ed63096b019de42545a95b47696320f04fd9bcc  src/fsr412_mpp.metal
71d11f0b8cd73b417500b40368a0e127cf50121be7a9045e4a945070c93c51c1  src/fsr411_mpp.metal
8b61da9f478d53cd65b6c236007c91167d11fcdacb9b887e31d0e37ca2a3ac18  src/fsr411_simd.metal
"""
for line in manifest.splitlines():
    sha, name = line.split()
    try:
        data = (root / name).read_bytes()
    except OSError:
        data = b""
    if hashlib.sha256(data).hexdigest() != sha:
        # Another version of the port, for one: its own app keeps its files in the folder install.sh used before.
        sys.exit(f"WinMac FSR4 needs a verified runtime source for {name}: {root} is not a release of the port this adapter"
                 " supports (sh tools/macos/fsr4/install.sh sets up WinMac's own copy)")
    if not check and name.endswith((".h", ".inc")):
        (out / Path(name).name).write_bytes(data)
if check:
    sys.exit(0)
# GRAPH_V5: the fsr41x layout, with the reduced-grid options. WIDE: the tag's wide POST fields in the view.
(out / "winmac_version.h").write_text(f"#define WINMAC_FSR4_GRAPH_V5 {int(v5)}\n"
                                      f"#define WINMAC_FSR4_WIDE {int(v5 and not v47)}\n")

path = out / "fsr411_runtime.h"
source = path.read_text()
targets = ("if (!ensure_targets(view, *session, p, frame, options, rgGeom, rgZeroTargets, metal4Buffer, error))" if v47
           else "if (!ensure_targets(view, *session, p, frame, options, prepareColor, rgGeom, rgPre, rgZeroTargets,"
           if v5 else "if (!ensure_targets(view, *session, p, frame, options, error))")
color_size = "p.rw,p.rh,metal4)" if v5 else "p.rw,p.rh)"
# One invalid HDR sample can poison both the exposure reduction and history.
# Reuse the runtime's region copy, tracked scratch textures and barrier. Only
# scene color gets the finite check. A half source needs no wider staging.
finite_color = """
kernel void winmac_color(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         constant Region &r [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    if (any(p >= r.source.zw)) return;
    uint4 bits = as_type<uint4>(src.read(p + r.source.xy));
    bool4 bad = (bits & 0x7f800000u) == 0x7f800000u;
    dst.write(as_type<float4>(select(bits, uint4(0), bad)), p + r.destination.xy);
}
"""
for old, new in [
    (targets,
     """if (frame.color.pixelFormat == MTLPixelFormatRGBA16Float ||
            frame.color.pixelFormat == MTLPixelFormatRGBA32Float ||
            frame.color.pixelFormat == MTLPixelFormatRG11B10Float)
            p.copyMask |= FSR4_INPUT_COPY_COLOR;
        """ + targets),
    ("fit(v.colorCopy,MTLPixelFormatRGBA32Float," + color_size,
     """fit(v.colorCopy,
            f.color.pixelFormat == MTLPixelFormatRGBA16Float ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA32Float,
            """ + color_size),
    ('"fsr411_copy","fsr411_copy_depth",', '"fsr411_copy","winmac_color","fsr411_copy_depth",'),
    ('depth?"fsr411_copy_depth":"fsr411_copy"', 'depth?"fsr411_copy_depth":tag=="copyColor"?"winmac_color":"fsr411_copy"'),
    ("MTLCompileOptions *co=[MTLCompileOptions new]; co.languageVersion=MTLLanguageVersion2_3;",
     'source = [source stringByAppendingString:[NSString stringWithUTF8String:R"msl(' + finite_color + ')msl"]];\n'
     '        MTLCompileOptions *co=[MTLCompileOptions new]; co.languageVersion=MTLLanguageVersion2_3;'),
    ("struct Frame {", "struct Frame {\n    id<MTLFence> fence = nil;"),
    ("if (m4) queue_before(enc);", "if (frame.fence) [enc waitForFence:frame.fence];\n            if (m4) queue_before(enc);"),
    ("if (m4) queue_after(enc);", "if (frame.fence) [enc updateFence:frame.fence];\n            if (m4) queue_after(enc);"),
    ("@try { [enc endEncoding]; } @catch (NSException *) {}\n            return fail(",
     "@try { if (frame.fence) [enc updateFence:frame.fence]; [enc endEncoding]; } @catch (NSException *) {}\n            return fail(")
]:
    if source.count(old) != 1:
        sys.exit("WinMac FSR4 encountered an incompatible runtime layout")
    source = source.replace(old, new)
start = source.index("    bool run(NSArray<NSString *> *args,")
end = source.index("\n    }", start)
source = source[:start] + """    bool run(NSArray<NSString *> *, std::string &error) {
        error = "WinMac FSR4 requires a prepared local graph";
        return false;""" + source[end:]
if "NSTask" in source or "executableURL" in source:
    sys.exit("Unexpected external task runner in native FSR runtime")
path.write_text(source)
