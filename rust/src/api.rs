//! Public high-level API facade exposed to Flutter (via `flutter_rust_bridge v2` or C FFI).

use crate::{
    detect_hardware_profile, estimate_batch, estimate_single, list_models_status,
    process_video_plan, probe_media, upscale_image_file, BatchStorageEstimate, EnhancementConfig,
    HardwareProfile, MediaInfo, ModelStatus, SingleStorageEstimate,
};
use anyhow::Result;
use std::path::Path;

pub fn api_detect_hardware() -> HardwareProfile {
    detect_hardware_profile()
}

pub fn api_probe_media(path: String) -> Result<MediaInfo> {
    probe_media(&path)
}

pub fn api_estimate_single(media: MediaInfo, config: EnhancementConfig) -> SingleStorageEstimate {
    estimate_single(&media, &config)
}

pub fn api_estimate_batch(
    items: Vec<MediaInfo>,
    config: EnhancementConfig,
) -> BatchStorageEstimate {
    estimate_batch(&items, &config)
}

pub fn api_list_models(cache_dir: String) -> Result<Vec<ModelStatus>> {
    list_models_status(Path::new(&cache_dir))
}

pub fn api_upscale_image(media: MediaInfo, config: EnhancementConfig) -> Result<String> {
    let out = upscale_image_file(&media, &config, |_| {})?;
    Ok(out.to_string_lossy().into_owned())
}

pub fn api_plan_video_summary(media: MediaInfo, config: EnhancementConfig) -> Result<String> {
    let plan = process_video_plan(&media, &config)?;
    Ok(format!(
        "mode={:?}, encoder={}, chunks={}, target={}x{}@{:.2}fps",
        plan.mode,
        plan.encoder,
        plan.chunks.len(),
        plan.width,
        plan.height,
        plan.target_fps
    ))
}
