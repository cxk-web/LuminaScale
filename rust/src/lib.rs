//! LuminaScale media processing and persistent batch queue.
pub mod api;
pub mod dedup;
pub mod estimator;
pub mod ffi_ncnn;
pub mod hardware;
pub mod models;
pub mod pipeline;
pub mod probe;
pub mod queue;
pub mod types;
pub use dedup::{build_interpolation_schedule, detect_scene_change, is_duplicate_frame};
pub use estimator::{estimate_batch, estimate_single, get_available_disk_bytes};
pub use hardware::detect_hardware_profile;
pub use models::{
    download_model_with_mirrors, list_models_status, load_manifest, verify_file_sha256,
};
pub use pipeline::{
    process_video_plan, upscale_image_file, upscale_image_with_hook, NcnnHook, NcnnUpscale,
    VideoChunk, VideoPlan,
};
pub use probe::probe_media;
pub use queue::BatchQueueStore;
pub use types::*;

#[cfg(test)]
mod tests;
