// Runs peak.metal: 1,024,000 products of 8 x 8 matrices (1,024 operations each) for every 2 SIMD groups.
import Metal
let d = MTLCreateSystemDefaultDevice()!, q = d.makeCommandQueue()!
let text = try! String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
let p = try! d.makeComputePipelineState(function: d.makeLibrary(source: text, options: nil).makeFunction(name: "peak")!)
let threads = 32 * 4096, room = d.makeBuffer(length: 4096 * 64 * 4, options: .storageModePrivate)!
for _ in 0..<3 {
  let b = q.makeCommandBuffer()!, e = b.makeComputeCommandEncoder()!
  e.setComputePipelineState(p); e.setBuffer(room, offset: 0, index: 0)
  e.dispatchThreads(MTLSize(width: threads, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
  e.endEncoding(); b.commit(); b.waitUntilCompleted()
  print("at most \(Int(Double(4096 * 2000 * 8) * 1024 / (b.gpuEndTime - b.gpuStartTime) / 1e9)) GFLOPS (SIMD group \(p.threadExecutionWidth))")
}
