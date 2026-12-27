//! Diagnostic ABI for checking native GGML quantization against a reference.
//! The buffers belong to the caller; the probe allocates nothing.
const quant = @import("quantized_linear");

export fn zpm_dequantize_ggml(kind: u32, data: [*]const u8, data_len: usize, output: [*]f32, count: usize) i32 {
    quant.dequantizeGgml(output[0..count], data[0..data_len], kind) catch return 1;
    return 0;
}
