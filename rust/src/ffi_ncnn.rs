//! Safe Rust FFI bindings to the C++20 `liblumina_ncnn` Vulkan inference library.
//! Matches `native/include/lumina_ncnn.h` ABI 1-to-1.

use std::ffi::CString;
use std::os::raw::{c_char, c_float, c_int};

#[repr(C)]
#[derive(Debug, Clone)]
pub struct LuminaGpuInfoC {
    pub gpu_index: i32,
    pub gpu_name: [c_char; 128],
    pub vram_bytes: u64,
    pub vulkan_available: i32,
    pub recommended_tile_size: i32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct LuminaPostProcessParamsC {
    pub denoise_strength: c_float,
    pub sharpen_strength: c_float,
    pub deblock_enabled: i32,
    pub anti_alias_enabled: i32,
    pub demoire_strength: c_float,
}

const _: () = assert!(std::mem::size_of::<LuminaPostProcessParamsC>() == 20);

#[repr(C)]
pub struct LuminaEngineOpaque {
    _private: [u8; 0],
}

/// Runtime ABI contract for dynamic or static linkage with `liblumina_ncnn`.
#[derive(Debug, Clone)]
pub struct NativeGpuSummary {
    pub gpu_index: i32,
    pub gpu_name: String,
    pub vram_bytes: u64,
    pub vulkan_available: bool,
    pub recommended_tile_size: u32,
}

impl LuminaGpuInfoC {
    pub fn to_summary(&self) -> NativeGpuSummary {
        // Bounded decode strictly within the 128-byte fixed buffer (no unbounded CStr scan).
        let bytes: Vec<u8> = self
            .gpu_name
            .iter()
            .take_while(|&&c| c != 0)
            .map(|&c| c as u8)
            .collect();
        let name = String::from_utf8_lossy(&bytes).into_owned();
        NativeGpuSummary {
            gpu_index: self.gpu_index,
            gpu_name: name,
            vram_bytes: self.vram_bytes,
            vulkan_available: self.vulkan_available != 0,
            recommended_tile_size: self.recommended_tile_size.max(64) as u32,
        }
    }
}

/// Validates C string conversion before passing paths across the C ABI boundary.
pub fn to_c_path(path: &str) -> anyhow::Result<CString> {
    CString::new(path).map_err(|_| anyhow::anyhow!("Path contains interior NUL byte: {path}"))
}

#[allow(dead_code)]
pub type FnProbeGpu = unsafe extern "C" fn(*mut LuminaGpuInfoC) -> c_int;
#[allow(dead_code)]
pub type FnEngineCreate = unsafe extern "C" fn(i32, i32, i32) -> *mut LuminaEngineOpaque;
#[allow(dead_code)]
pub type FnEngineDestroy = unsafe extern "C" fn(*mut LuminaEngineOpaque);
#[allow(dead_code)]
pub type FnLoadUpscaler =
    unsafe extern "C" fn(*mut LuminaEngineOpaque, *const c_char, *const c_char, i32) -> c_int;
#[allow(dead_code)]
pub type FnLoadRife =
    unsafe extern "C" fn(*mut LuminaEngineOpaque, *const c_char, *const c_char, i32) -> c_int;
#[allow(dead_code)]
pub type FnUpscaleFrame = unsafe extern "C" fn(
    *mut LuminaEngineOpaque,
    *const u8,
    i32,
    i32,
    i32,
    i32,
    *const LuminaPostProcessParamsC,
    *mut u8,
    i32,
    i32,
) -> c_int;
#[allow(dead_code)]
pub type FnInterpolateFrame = unsafe extern "C" fn(
    *mut LuminaEngineOpaque,
    *const u8,
    *const u8,
    i32,
    i32,
    i32,
    c_float,
    *mut u8,
) -> c_int;
