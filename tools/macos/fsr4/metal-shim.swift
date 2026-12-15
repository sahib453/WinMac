// Stand-ins for Xcode's `metal` and `metallib`, so tools/macos/fsr4/install.sh can make the FSR 4 Lite graphs on a
// Mac with only the Command Line Tools (tools/macos/fsr4/README.md, "Without Xcode"). xcrun finds a tool in PATH when
// no developer tool has its name, and metal-shim.sh puts this one there under both names.
//
// `metal ... -c in.metal -o out.air` compiles the source with the Metal compiler macOS itself carries (the one
// newLibraryWithSource uses), so errors show at once, and writes the source and options to out.air.
// `metallib a.air ... -o out.metallib` compiles them again, puts every kernel in a binary archive and writes the
// archive. A serialized archive loads with newLibraryWithURL like a metallib: it carries the kernels' AIR, so a
// pipeline with another descriptor, or one on a later macOS, is compiled from it, as from Xcode's metallib.
//
// Only options the runtime compiler can honour exactly are taken. -ffp-contract=X becomes `#pragma clang fp
// contract(X)` at the top of the source, which governs fusing the same way (checked on the GPU: safe math alone still
// fuses a*b+c, the pragma stops it). -O0, -freciprocal-math and anything else unknown are refused, so a graph that
// needs them (the full models' passes) fails instead of differing.
import Foundation
import Metal

struct Unit: Codable {
    var file: String
    var std: String
    var size: Bool
    var math: String
    var fp32: String
    var macros: [String: String]
    var source: String
}

let magic = "winmac-metal-shim 1\n"
let tool = (CommandLine.arguments[0] as NSString).lastPathComponent

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("\(tool): \(message)\n".data(using: .utf8)!)
    exit(1)
}

func version(_ std: String) -> MTLLanguageVersion {
    switch std.replacingOccurrences(of: "macos-", with: "") {
    case "metal2.3": return .version2_3
    case "metal2.4": return .version2_4
    case "metal3.0": return .version3_0
    case "metal3.1": return .version3_1
    case "metal3.2": return .version3_2
    case "metal4.0": return .version4_0
    default: fail("-std=\(std) is not one the Metal runtime compiler takes")
    }
}

func options(_ unit: Unit) -> MTLCompileOptions {
    let o = MTLCompileOptions()
    o.languageVersion = version(unit.std)
    o.optimizationLevel = unit.size ? .size : .default
    o.mathMode = unit.math == "safe" ? .safe : unit.math == "relaxed" ? .relaxed : .fast
    o.mathFloatingPointFunctions = unit.fp32 == "precise" ? .precise : .fast
    o.preprocessorMacros = unit.macros.mapValues { NSString(string: $0) }
    return o
}

/// The source with every `#include "name"` put in its place, found next to the file including it or in an -I folder.
/// `#include <...>` stays: the runtime compiler has the system headers.
func inlined(_ path: String, _ dirs: [String], _ seen: inout Set<String>) -> String {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
    let here = (path as NSString).deletingLastPathComponent
    var out = "#line 1 \"\(path)\"\n"
    for (n, line) in text.components(separatedBy: "\n").enumerated() {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("#pragma once") { seen.insert(path); continue }
        if t.hasPrefix("#include"), let open = t.firstIndex(of: "\""), let close = t.lastIndex(of: "\""), open < close {
            let name = String(t[t.index(after: open)..<close])
            guard let found = ([here] + dirs).map({ ($0 as NSString).appendingPathComponent(name) })
                .first(where: { FileManager.default.fileExists(atPath: $0) }) else { fail("\(path):\(n + 1): no \(name)") }
            let real = (found as NSString).resolvingSymlinksInPath
            if !seen.contains(real) {
                out += inlined(real, dirs, &seen) + "\n#line \(n + 2) \"\(path)\"\n"
            }
            continue
        }
        out += line + "\n"
    }
    return out
}

func library(_ device: MTLDevice, _ unit: Unit) -> MTLLibrary {
    do { return try device.makeLibrary(source: unit.source, options: options(unit)) }
    catch { fail("\(unit.file): \(error.localizedDescription)") }
}

guard let device = MTLCreateSystemDefaultDevice() else { fail("no Metal device") }
var args = Array(CommandLine.arguments.dropFirst())
func next(_ flag: String) -> String {
    guard !args.isEmpty else { fail("\(flag) needs a value") }
    return args.removeFirst()
}

if args.contains("--version") || args.contains("-v") {
    // compile_fsr412.py hashes this into its graph keys: a new macOS means new graphs, as with a new Xcode.
    print("WinMac metal-shim 1 (Metal runtime compiler, \(ProcessInfo.processInfo.operatingSystemVersionString), \(device.name))")
    exit(0)
}

switch tool {
case "metal":
    var unit = Unit(file: "", std: "metal3.0", size: false, math: "fast", fp32: "fast", macros: [:], source: "")
    var dirs: [String] = [], out = "", compileOnly = false, input = "", contract = ""
    var fp32Given = false
    while !args.isEmpty {
        let a = args.removeFirst()
        switch a {
        case "-c": compileOnly = true
        case "-o": out = next(a)
        case "-I": dirs.append(next(a))
        case "-D": let d = next(a); let kv = d.split(separator: "=", maxSplits: 1).map(String.init); unit.macros[kv[0]] = kv.count > 1 ? kv[1] : "1"
        case "-O1", "-O2", "-O3": unit.size = false
        case "-Os": unit.size = true
        case "-ffast-math": unit.math = "fast"
        case "-fno-fast-math": unit.math = "safe"
        case "-fmetal-math-mode=fast": unit.math = "fast"
        case "-fmetal-math-mode=relaxed": unit.math = "relaxed"
        case "-fmetal-math-mode=safe": unit.math = "safe"
        case "-fmetal-math-fp32-functions=fast": unit.fp32 = "fast"; fp32Given = true
        case "-fmetal-math-fp32-functions=precise": unit.fp32 = "precise"; fp32Given = true
        case "-ffp-contract=off": contract = "off"
        case "-ffp-contract=on": contract = "on"
        case "-ffp-contract=fast": contract = "fast"
        default:
            if a.hasPrefix("-std=") { unit.std = String(a.dropFirst(5)); _ = version(unit.std) }
            else if a.hasPrefix("-I") { dirs.append(String(a.dropFirst(2))) }
            else if a.hasPrefix("-D") { let kv = a.dropFirst(2).split(separator: "=", maxSplits: 1).map(String.init); unit.macros[kv[0]] = kv.count > 1 ? kv[1] : "1" }
            else if a.hasPrefix("-") { fail("\(a) cannot be matched by the Metal runtime compiler: this needs Xcode's metal") }
            else if input.isEmpty { input = a }
            else { fail("one source at a time") }
        }
    }
    // Xcode's metal makes fp32 functions precise when fast math is off; the runtime's default is fast.
    if !fp32Given && unit.math == "safe" { unit.fp32 = "precise" }
    guard compileOnly, !input.isEmpty, !out.isEmpty else { fail("usage: metal [options] -c in.metal -o out.air") }
    var seen = Set<String>()
    unit.file = input
    unit.source = (contract.isEmpty ? "" : "#pragma clang fp contract(\(contract))\n") + inlined(input, dirs, &seen)
    _ = library(device, unit)
    do {
        try (magic + String(data: JSONEncoder().encode(unit), encoding: .utf8)!).write(toFile: out, atomically: true, encoding: .utf8)
    } catch { fail("cannot write \(out): \(error.localizedDescription)") }

case "metallib":
    var inputs: [String] = [], out = ""
    while !args.isEmpty {
        let a = args.removeFirst()
        if a == "-o" { out = next(a) }
        else if a.hasPrefix("-") { fail("\(a) cannot be matched without Xcode's metallib") }
        else { inputs.append(a) }
    }
    guard !inputs.isEmpty, !out.isEmpty else { fail("usage: metallib in.air ... -o out.metallib") }
    let archive: MTLBinaryArchive
    do { archive = try device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor()) }
    catch { fail("no binary archive: \(error.localizedDescription)") }
    var kernels: [String] = []
    for path in inputs {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8), text.hasPrefix(magic),
              let unit = try? JSONDecoder().decode(Unit.self, from: Data(text.dropFirst(magic.count).utf8))
        else { fail("\(path) was not made by this metal") }
        let lib = library(device, unit)
        for name in lib.functionNames.sorted() {
            guard var fn = lib.makeFunction(name: name) else { fail("\(unit.file): no function \(name)") }
            guard fn.functionType == .kernel else { fail("\(unit.file): \(name) is not a kernel; only kernels are archived") }
            if !fn.functionConstantsDictionary.isEmpty {
                // Constants that are all optional can be left out; required ones need values only the caller has.
                do { fn = try lib.makeFunction(name: name, constantValues: MTLFunctionConstantValues()) }
                catch { fail("\(unit.file): \(name) needs function constants: \(error.localizedDescription)") }
            }
            let d = MTLComputePipelineDescriptor()
            d.computeFunction = fn
            do { try archive.addComputePipelineFunctions(descriptor: d) }
            catch { fail("\(unit.file): \(name): \(error.localizedDescription)") }
            kernels.append(name)
        }
    }
    guard !kernels.isEmpty else { fail("no kernel in \(inputs.joined(separator: " "))") }
    let url = URL(fileURLWithPath: out)
    try? FileManager.default.removeItem(at: url)
    do { try archive.serialize(to: url) } catch { fail("cannot write \(out): \(error.localizedDescription)") }
    // The file must load the way the runtime loads it, with every kernel in it.
    do {
        let back = try device.makeLibrary(URL: url)
        let missing = Set(kernels).subtracting(back.functionNames)
        guard missing.isEmpty else { fail("\(out) lacks \(missing.sorted().joined(separator: ", "))") }
    } catch { fail("\(out) does not load: \(error.localizedDescription)") }

default:
    fail("run as metal or metallib")
}
