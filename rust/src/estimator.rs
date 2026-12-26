use crate::types::*;
use std::path::Path;
use sysinfo::Disks;

pub fn get_available_disk_bytes(path: &str) -> u64 {
    let Ok(mut dir) = std::path::absolute(path) else {
        return 0;
    };
    while !dir.exists() {
        if !dir.pop() {
            return 0;
        }
    }
    let resolved = dir.canonicalize().unwrap_or(dir);
    Disks::new_with_refreshed_list()
        .list()
        .iter()
        .filter_map(|d| {
            let mount = d
                .mount_point()
                .canonicalize()
                .unwrap_or_else(|_| d.mount_point().into());
            resolved
                .starts_with(&mount)
                .then_some((mount.components().count(), d.available_space()))
        })
        .max_by_key(|x| x.0)
        .map_or(0, |x| x.1)
}
pub(crate) fn output_dir<'a>(path: &'a str, c: &'a EnhancementConfig) -> &'a Path {
    if !c.output_dir.is_empty() {
        Path::new(&c.output_dir)
    } else {
        Path::new(path)
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."))
    }
}
pub(crate) fn duration(m: &MediaInfo) -> Option<f64> {
    m.duration_secs
        .filter(|d| d.is_finite() && *d > 0.)
        .or_else(|| Some(m.frame_count? as f64 / m.fps.filter(|f| *f > 0.)?))
        .or_else(|| {
            Some(m.file_size_bytes as f64 * 8. / m.total_bitrate_bps.filter(|b| *b > 0)? as f64)
        })
}
pub fn estimate_single(m: &MediaInfo, c: &EnhancementConfig) -> SingleStorageEstimate {
    let s = c.upscale_factor.as_u32();
    let w = m.width.saturating_mul(s);
    let h = m.height.saturating_mul(s);
    let pixels = w as f64 * h as f64;
    let src = m.width as f64 * m.height as f64;
    let mut e = SingleStorageEstimate {
        source_path: m.path.clone(),
        target_width: w,
        target_height: h,
        target_megapixels: pixels / 1e6,
        target_fps: None,
        estimated_output_bytes: 0,
        estimated_temp_bytes: 0,
        pipeline_mode: PipelineMode::ZeroTempStreaming,
        estimated_bitrate_bps: None,
    };
    if m.kind == MediaKind::Image {
        let q = c.image_quality.clamp(60, 100) as f64;
        let bpp = match c.image_format {
            ImageFormatOut::Png => 1.45,
            ImageFormatOut::Jpg => 0.24 * 2f64.powf((q - 92.) / 12.),
            ImageFormatOut::Webp => 0.16 * 2f64.powf((q - 90.) / 12.),
        };
        let typical = match m.container_format.to_ascii_lowercase().as_str() {
            "jpeg" | "jpg" => 0.24,
            "webp" => 0.16,
            "bmp" => 3.,
            _ => 1.45,
        };
        let entropy = (m.file_size_bytes as f64 / src.max(1.) / typical)
            .powf(0.25)
            .clamp(0.65, 1.35);
        e.estimated_output_bytes = (pixels * bpp * entropy).ceil() as u64;
        e.estimated_temp_bytes = (w as u64 * h as u64).saturating_mul(4);
        return e;
    }
    let fps = m.fps.filter(|f| f.is_finite() && *f > 0.).unwrap_or(30.);
    let interp = c.interp_factor.as_f64();
    e.target_fps = Some(fps * interp);
    let baseline = m
        .video_bitrate_bps
        .filter(|b| *b > 0)
        .map_or_else(|| (src * fps * 0.09).max(128000.), |v| v as f64);
    let k = match c.video_codec {
        VideoCodec::H264 => 1.,
        VideoCodec::H265 => 0.62,
        VideoCodec::Av1 => 0.50,
    };
    let video = c.target_video_bitrate_bps.map_or_else(
        || {
            baseline
                * (s as f64).powf(1.55)
                * interp.powf(0.55)
                * k
                * 2f64.powf((20. - c.video_crf as f64) / 6.5)
        },
        |b| b as f64,
    );
    let audio = if c.keep_audio {
        m.audio_bitrate_bps
            .unwrap_or(if m.audio_codec.is_some() { 128000 } else { 0 })
    } else {
        0
    };
    let rate = video + audio as f64;
    e.estimated_bitrate_bps = Some(rate.round() as u64);
    let secs = duration(m).unwrap_or(m.file_size_bytes as f64 * 8. / baseline);
    e.estimated_output_bytes = (rate * secs * 1.03 / 8.).ceil() as u64;
    if secs > 120. {
        e.pipeline_mode = PipelineMode::ChunkedResumable;
        e.estimated_temp_bytes = (e.estimated_output_bytes as f64 * 1.05).ceil() as u64;
    } else {
        e.estimated_temp_bytes = 16 * 1024 * 1024;
    }
    e
}
pub(crate) fn risk(required: u64, free: u64) -> (f64, StorageRiskLevel, String) {
    let ratio = if required == 0 {
        0.
    } else if free == 0 {
        f64::MAX
    } else {
        required as f64 / free as f64
    };
    let (level, msg) = if ratio >= 1. {
        (
            StorageRiskLevel::Insufficient,
            if free == 0 {
                "无可用空间或无法读取磁盘容量，请检查输出目录。"
            } else {
                "磁盘空间不足，请清理磁盘或更换输出目录。"
            },
        )
    } else if ratio >= 0.75 {
        (
            StorageRiskLevel::Warning,
            "剩余空间较少，建议分批处理或降低输出码率。",
        )
    } else {
        (StorageRiskLevel::Safe, "磁盘空间充足，可以开始处理。")
    };
    (
        ratio,
        level,
        format!(
            "{msg} 预计需 {:.2} GiB（含 15% 余量），可用 {:.2} GiB。",
            required as f64 / 1073741824.,
            free as f64 / 1073741824.
        ),
    )
}
pub fn estimate_batch(media: &[MediaInfo], config: &EnhancementConfig) -> BatchStorageEstimate {
    let items: Vec<_> = media.iter().map(|m| estimate_single(m, config)).collect();
    let total_input_bytes = media
        .iter()
        .map(|m| m.file_size_bytes)
        .fold(0, u64::saturating_add);
    let total_estimated_output_bytes = items
        .iter()
        .map(|e| e.estimated_output_bytes)
        .fold(0, u64::saturating_add);
    let peak_temp_bytes = items
        .iter()
        .map(|e| e.estimated_temp_bytes)
        .max()
        .unwrap_or(0);
    let required_bytes_with_margin =
        ((total_estimated_output_bytes as u128 + peak_temp_bytes as u128) * 115)
            .div_ceil(100)
            .min(u64::MAX as u128) as u64;
    let dir = output_dir(media.first().map_or("", |m| &m.path), config);
    let available_disk_bytes = get_available_disk_bytes(&dir.to_string_lossy());
    let (usage_ratio, risk_level, advisory_message) =
        risk(required_bytes_with_margin, available_disk_bytes);
    BatchStorageEstimate {
        items,
        total_input_bytes,
        total_estimated_output_bytes,
        peak_temp_bytes,
        required_bytes_with_margin,
        available_disk_bytes,
        usage_ratio,
        risk_level,
        advisory_message,
    }
}
