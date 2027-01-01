import Metal
let d = MTLCreateSystemDefaultDevice()!, q = d.makeCommandQueue()!
let text = try! String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
let n = 2048, rows = 512
let x = d.makeBuffer(length: rows * n * 2, options: .storageModeShared)!, w = d.makeBuffer(length: n * n * 2, options: .storageModeShared)!, out = d.makeBuffer(length: rows * n * 4, options: .storageModeShared)!
let a = x.contents().bindMemory(to: UInt16.self, capacity: rows * n), b = w.contents().bindMemory(to: UInt16.self, capacity: n * n)
for i in 0..<rows * n { a[i] = UInt16(0x3000 + (i * 7919) % 1024) }
for i in 0..<n * n { b[i] = UInt16(0x3000 + (i * 104729) % 1024) }
for (name, v, t, deep, fill) in [("4 SIMD groups, float", 0, "float", 64, 1), ("4 SIMD groups, float, 32 deep", 0, "float", 32, 1), ("4 SIMD groups, half", 0, "half", 64, 1), ("4 SIMD groups, half, filled once", 0, "half", 64, 0), ("4 SIMD groups, float, filled once", 0, "float", 64, 0),
  ("1 SIMD group, float", 1, "float", 64, 1), ("1 SIMD group, half", 1, "half", 64, 1), ("1 SIMD group, half, filled once", 1, "half", 64, 0), ("1 SIMD group, half, 32 deep", 1, "half", 32, 1), ("1 SIMD group, from the memory", 3, "half", 64, 1)] {
  let o = MTLCompileOptions(); o.preprocessorMacros = ["V": v as NSObject, "T": t as NSObject, "D": deep as NSObject, "FILL": fill as NSObject]; o.fastMathEnabled = true
  do {
    let p = try d.makeComputePipelineState(function: d.makeLibrary(source: text, options: o).makeFunction(name: "run")!)
    let side = v == 0 ? 64 : 32, threads = v == 0 ? 128 : 32
    var best = 1e9
    for _ in 0..<4 {
      let c = q.makeCommandBuffer()!, e = c.makeComputeCommandEncoder()!
      e.setComputePipelineState(p); e.setBuffer(x, offset: 0, index: 0); e.setBuffer(w, offset: 0, index: 1); e.setBuffer(out, offset: 0, index: 2)
      e.setThreadgroupMemoryLength(2 * side * deep * (t == "half" ? 2 : 4), index: 0)
      for _ in 0..<8 { e.dispatchThreadgroups(MTLSize(width: rows / side, height: n / side, depth: 1), threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1)) }
      e.endEncoding(); c.commit(); c.waitUntilCompleted(); best = min(best, c.gpuEndTime - c.gpuStartTime)
    }
    print("\(name): \(Int(8 * 2 * Double(rows * n) * Double(n) / best / 1e9)) GFLOPS, threads at most \(p.maxTotalThreadsPerThreadgroup), first \(out.contents().bindMemory(to: Float.self, capacity: 1)[0])")
  } catch { print(name, "\(error)".prefix(600)) }
}
