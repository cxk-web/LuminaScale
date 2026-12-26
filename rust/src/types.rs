use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum MediaKind {
    Image,
    Video,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ScaleFactor {
    X1 = 1,
    X2 = 2,
    X3 = 3,
    X4 = 4,
}

impl ScaleFactor {
    pub fn as_u32(self) -> u32 {
        self as u32
    }

    pub fn as_f64(self) -> f64 {
        self as u32 as f64
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum VideoCodec {
    H264,
    H265,
    Av1,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ImageFormatOut {
    Png,
    Jpg,
    Webp,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ContentPreset {
    Photo,
    Anime,
    Auto,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DedupMode {
    Off,
    Smart,
    AnimeOnesTwos,
    AnimeThrees,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PipelineMode {
    /// <= 2 min: pure in-memory zero-temp-frame streaming pipeline
    ZeroTempStreaming,
    /// > 2 min: 30s encoded chunks for crash/background resume + lossless remux
    ChunkedResumable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum StorageRiskLevel {
    Safe,
    Warning,
    Insufficient,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum JobStatus {
    Pending,
    Running,
    Paused,
    Completed,
    Failed,
    Cancelled,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MediaInfo {
    pub path: String,
    pub file_name: String,
    pub kind: MediaKind,
    pub file_size_bytes: u64,
    pub container_format: String,
    pub width: u32,
    pub height: u32,
    pub megapixels: f64,
    pub bit_depth: u8,
    pub has_alpha: bool,
    pub color_space: Option<String>,
    // Video-specific fields (None for images)
    pub video_codec: Option<String>,
    pub audio_codec: Option<String>,
    pub total_bitrate_bps: Option<u64>,
    pub video_bitrate_bps: Option<u64>,
    pub audio_bitrate_bps: Option<u64>,
    pub fps: Option<f64>,
    pub is_vfr: bool,
    pub duration_secs: Option<f64>,
    pub frame_count: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PostProcessConfig {
    pub denoise_strength: f32,    // 0.0..=1.0
    pub sharpen_strength: f32,    // 0.0..=1.0 (USM)
    pub deblock_enabled: bool,
    pub anti_alias_enabled: bool,
}

impl Default for PostProcessConfig {
    fn default() -> Self {
        Self {
            denoise_strength: 0.0,
            sharpen_strength: 0.15,
            deblock_enabled: false,
            anti_alias_enabled: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnhancementConfig {
    pub preset: ContentPreset,
    pub upscale_factor: ScaleFactor,
    pub interp_factor: ScaleFactor, // X1 means no interpolation
    pub upscale_model_id: String,
    pub interp_model_id: String,
    pub dedup_mode: DedupMode,
    pub scene_change_threshold: f32, // 0.1..=0.8, default 0.32
    pub image_format: ImageFormatOut,
    pub image_quality: u8, // 60..=100
    pub video_codec: VideoCodec,
    pub video_crf: u8, // 12..=32
    pub target_video_bitrate_bps: Option<u64>,
    pub keep_audio: bool,
    pub post_process: PostProcessConfig,
    pub output_dir: String,
}

impl Default for EnhancementConfig {
    fn default() -> Self {
        Self {
            preset: ContentPreset::Photo,
            upscale_factor: ScaleFactor::X2,
            interp_factor: ScaleFactor::X1,
            upscale_model_id: "span-x2-fp16".to_string(),
            interp_model_id: "rife-v4.25".to_string(),
            dedup_mode: DedupMode::Off,
            scene_change_threshold: 0.32,
            image_format: ImageFormatOut::Png,
            image_quality: 92,
            video_codec: VideoCodec::H265,
            video_crf: 18,
            target_video_bitrate_bps: None,
            keep_audio: true,
            post_process: PostProcessConfig::default(),
            output_dir: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SingleStorageEstimate {
    pub source_path: String,
    pub target_width: u32,
    pub target_height: u32,
    pub target_megapixels: f64,
    pub target_fps: Option<f64>,
    pub estimated_output_bytes: u64,
    pub estimated_temp_bytes: u64,
    pub pipeline_mode: PipelineMode,
    pub estimated_bitrate_bps: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BatchStorageEstimate {
    pub items: Vec<SingleStorageEstimate>,
    pub total_input_bytes: u64,
    pub total_estimated_output_bytes: u64,
    pub peak_temp_bytes: u64,
    pub required_bytes_with_margin: u64,
    pub available_disk_bytes: u64,
    pub usage_ratio: f64,
    pub risk_level: StorageRiskLevel,
    pub advisory_message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelFileEntry {
    pub name: String,
    pub url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelManifestEntry {
    pub id: String,
    pub name: String,
    pub category: String, // "photo_sr" | "anime_sr" | "rife_interp"
    pub supported_scales: Vec<u32>,
    pub native_x3: bool,
    pub size_bytes: u64,
    pub recommended_pc: bool,
    pub recommended_android: bool,
    pub quality_stars: u8,
    pub speed_stars: u8,
    #[serde(default)]
    pub files: Vec<ModelFileEntry>,
    #[serde(default)]
    pub param_file: String,
    #[serde(default)]
    pub bin_file: String,
    #[serde(default)]
    pub sha256_param: String,
    #[serde(default)]
    pub sha256_bin: String,
    #[serde(default)]
    pub urls_param: Vec<String>,
    #[serde(default)]
    pub urls_bin: Vec<String>,
    pub description: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelStatus {
    pub entry: ModelManifestEntry,
    pub is_installed: bool,
    pub local_dir: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BatchJob {
    pub id: String,
    pub media: MediaInfo,
    pub config: EnhancementConfig,
    pub status: JobStatus,
    pub progress: f32, // 0.0..=1.0
    pub current_fps: f32,
    pub eta_seconds: Option<u64>,
    pub completed_chunks: u32,
    pub total_chunks: u32,
    pub output_path: Option<String>,
    pub error_message: Option<String>,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HardwareProfile {
    pub platform: String,
    pub cpu_cores: usize,
    pub total_ram_bytes: u64,
    pub gpu_name: String,
    pub vram_bytes: u64,
    pub vulkan_available: bool,
    pub recommended_tile_size: u32,
    pub hw_encoders: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JobProgressEvent {
    pub job_id: String,
    pub status: JobStatus,
    pub progress: f32,
    pub stage_label: String,
    pub processed_frames: u64,
    pub total_frames: u64,
    pub current_fps: f32,
    pub eta_seconds: Option<u64>,
    pub output_path: Option<String>,
    pub error_message: Option<String>,
}
