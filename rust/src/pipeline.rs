use crate::{
    estimator::{duration, estimate_single, output_dir},
    hardware,
    types::*,
};
use anyhow::{ensure, Context, Result};
use image::{imageops::FilterType, DynamicImage, RgbaImage};
use std::{
    fs::{self, File},
    io::{BufWriter, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

/// Adapter ABI for an already initialized lumina_ncnn model. Both buffers
/// are tightly packed RGBA8. Return zero on success.
pub type NcnnUpscale = unsafe extern "C" fn(*const u8, u32, u32, u32, *mut u8, usize) -> i32;
pub struct NcnnHook(NcnnUpscale);
impl NcnnHook {
    /// # Safety
    /// The function and its loaded library must outlive the hook. The adapter
    /// must honor buffer bounds, retain no pointers and never unwind across FFI.
    pub unsafe fn new(f: NcnnUpscale) -> Self {
        Self(f)
    }
}
pub fn upscale_image_file(
    m: &MediaInfo,
    c: &EnhancementConfig,
    progress: impl FnMut(f32),
) -> Result<PathBuf> {
    upscale_image_with_hook(m, c, None, progress)
}
fn post_process(img: &mut RgbaImage, p: &PostProcessConfig) {
    let denoise = p.denoise_strength.clamp(0., 1.);
    let sharpen = p.sharpen_strength.clamp(0., 1.);
    if denoise == 0. && sharpen == 0. && !p.deblock_enabled && !p.anti_alias_enabled {
        return;
    }
    let blur = image::imageops::blur(img, 1.);
    for (x, y, pixel) in img.enumerate_pixels_mut() {
        let b = blur.get_pixel(x, y);
        let edge = p.deblock_enabled && (matches!(x % 8, 0 | 7) || matches!(y % 8, 0 | 7));
        for k in 0..3 {
            let value = pixel[k] as f32;
            let detail = value - b[k] as f32;
            let smooth = if edge {
                0.35
            } else if p.anti_alias_enabled {
                0.15
            } else {
                0.
            };
            let noise = denoise / (1. + (detail / 18.).powi(2));
            let residual = detail * (1. - smooth) * (1. - noise);
            let gain = if residual.abs() > 2. { sharpen } else { 0. };
            pixel[k] = (b[k] as f32 + residual * (1. + gain))
                .round()
                .clamp(0., 255.) as u8;
        }
    }
}
pub fn upscale_image_with_hook(
    m: &MediaInfo,
    c: &EnhancementConfig,
    hook: Option<&NcnnHook>,
    mut progress: impl FnMut(f32),
) -> Result<PathBuf> {
    ensure!(m.kind == MediaKind::Image, "Expected image");
    progress(0.);
    let src = image::ImageReader::open(&m.path)?
        .with_guessed_format()?
        .decode()?
        .into_rgba8();
    let (w, h) = src.dimensions();
    ensure!((w, h) == (m.width, m.height), "Source dimensions changed");
    let s = c.upscale_factor.as_u32();
    let tw = w.checked_mul(s).context("Width overflow")?;
    let th = h.checked_mul(s).context("Height overflow")?;
    ensure!(
        tw as u64 * th as u64 <= usize::MAX as u64 / 16,
        "Output too large"
    );
    progress(0.15);
    let mut out = if let Some(native) = hook {
        let mut buf = RgbaImage::new(tw, th);
        let len = buf.as_raw().len();
        // SAFETY: hook contract, checked dimensions, distinct live allocations.
        let result = unsafe { (native.0)(src.as_ptr(), w, h, s, buf.as_mut_ptr(), len) };
        ensure!(result == 0, "lumina_ncnn failed with code {result}");
        buf
    } else {
        let filter = if c.preset == ContentPreset::Anime {
            FilterType::CatmullRom
        } else {
            FilterType::Lanczos3
        };
        image::imageops::resize(&src, tw, th, filter)
    };
    drop(src);
    progress(0.65);
    post_process(&mut out, &c.post_process);
    progress(0.85);
    let dir = output_dir(&m.path, c);
    fs::create_dir_all(dir)?;
    let ext = match c.image_format {
        ImageFormatOut::Png => "png",
        ImageFormatOut::Jpg => "jpg",
        ImageFormatOut::Webp => "webp",
    };
    let stem = Path::new(&m.path)
        .file_stem()
        .context("No filename")?
        .to_string_lossy();
    let mut path = dir.join(format!("{stem}_x{s}.{ext}"));
    if path.exists() {
        path = dir.join(format!("{stem}_x{s}_{}.{ext}", uuid::Uuid::new_v4()));
    }
    let file = File::create_new(&path)?;
    let result = (|| -> Result<()> {
        let mut writer = BufWriter::new(file);
        let quality = c.image_quality.clamp(1, 100);
        match c.image_format {
            ImageFormatOut::Png => {
                DynamicImage::ImageRgba8(out).write_to(&mut writer, image::ImageFormat::Png)?
            }
            ImageFormatOut::Jpg => {
                image::codecs::jpeg::JpegEncoder::new_with_quality(&mut writer, quality)
                    .encode_image(&DynamicImage::ImageRgba8(out).into_rgb8())?
            }
            ImageFormatOut::Webp => {
                ensure!(tw <= 16383 && th <= 16383, "WebP dimension limit exceeded");
                let encoded = webp::Encoder::from_rgba(out.as_raw(), tw, th)
                    .encode_simple(false, quality as f32)
                    .map_err(|e| anyhow::anyhow!("WebP encode: {e:?}"))?;
                writer.write_all(&encoded)?;
            }
        }
        writer.flush()?;
        Ok(())
    })();
    if let Err(err) = result {
        let _ = fs::remove_file(&path);
        return Err(err);
    }
    progress(1.);
    Ok(path)
}

#[derive(Debug, Clone)]
pub struct VideoChunk {
    pub index: u32,
    pub start_secs: f64,
    pub duration_secs: f64,
}
#[derive(Debug, Clone)]
pub struct VideoPlan {
    pub mode: PipelineMode,
    pub chunks: Vec<VideoChunk>,
    pub target_fps: f64,
    pub width: u32,
    pub height: u32,
    pub encoder: String,
    pub fallback_reason: Option<String>,
    input: String,
    source_fps: f64,
    interpolate: bool,
    keep_audio: bool,
    rate_args: Vec<String>,
}
fn rate_args(enc: &str, c: &EnhancementConfig) -> Vec<String> {
    if let Some(rate) = c.target_video_bitrate_bps {
        return vec!["-b:v".into(), rate.to_string()];
    }
    let q = c.video_crf.to_string();
    if enc.ends_with("_nvenc") {
        vec![
            "-rc".into(),
            "vbr".into(),
            "-cq".into(),
            q,
            "-b:v".into(),
            "0".into(),
        ]
    } else if enc.ends_with("_qsv") {
        vec!["-global_quality".into(), q]
    } else if enc.ends_with("_amf") {
        vec![
            "-rc".into(),
            "cqp".into(),
            "-qp_i".into(),
            q.clone(),
            "-qp_p".into(),
            q,
        ]
    } else {
        vec!["-crf".into(), q]
    }
}
pub fn process_video_plan(m: &MediaInfo, c: &EnhancementConfig) -> Result<VideoPlan> {
    let e = estimate_single(m, c);
    ensure!(
        m.kind == MediaKind::Video && m.width > 0 && m.height > 0,
        "Invalid video"
    );
    let secs = duration(m).context("Unknown duration")?;
    ensure!(
        secs.is_finite() && secs > 0. && secs <= 30. * 1_000_000.,
        "Invalid duration"
    );
    let source_fps = m
        .fps
        .filter(|f| f.is_finite() && *f > 0.)
        .context("Unknown frame rate")?;
    let target_fps = source_fps * c.interp_factor.as_f64();
    let (prefix, cpu) = match c.video_codec {
        VideoCodec::H264 => ("h264_", "libx264"),
        VideoCodec::H265 => ("hevc_", "libx265"),
        VideoCodec::Av1 => ("av1_", "libsvtav1"),
    };
    let mut encoder = cpu.to_owned();
    let mut failed = Vec::new();
    for name in hardware::encoders()
        .into_iter()
        .filter(|n| n.starts_with(prefix))
    {
        let probe = format!(
            "color=s={}x{}:r={target_fps}",
            e.target_width, e.target_height
        );
        if Command::new("ffmpeg")
            .args([
                "-nostdin",
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                &probe,
                "-frames:v",
                "1",
                "-c:v",
                &name,
            ])
            .args(rate_args(&name, c))
            .args(["-f", "null", "-"])
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
        {
            encoder = name;
            break;
        }
        failed.push(name);
    }
    let fallback_reason = (encoder == cpu).then(|| {
        format!(
            "硬件编码器不可用或未通过试编码（{}），使用 CPU 编码器 {cpu}。",
            if failed.is_empty() {
                "FFmpeg 未找到或未列出兼容编码器".to_owned()
            } else {
                failed.join(", ")
            }
        )
    });
    if let Some(reason) = &fallback_reason {
        tracing::warn!("{reason}");
    }
    let step = if e.pipeline_mode == PipelineMode::ChunkedResumable {
        30.
    } else {
        secs
    };
    let chunks = (0..(secs / step).ceil() as u32)
        .map(|index| {
            let start_secs = index as f64 * step;
            VideoChunk {
                index,
                start_secs,
                duration_secs: (secs - start_secs).min(step),
            }
        })
        .collect();
    Ok(VideoPlan {
        mode: e.pipeline_mode,
        chunks,
        target_fps,
        width: e.target_width,
        height: e.target_height,
        rate_args: rate_args(&encoder, c),
        encoder,
        fallback_reason,
        input: m.path.clone(),
        source_fps,
        interpolate: c.interp_factor != ScaleFactor::X1,
        keep_audio: c.keep_audio,
    })
}
impl VideoPlan {
    /// Trim on the global timeline after interpolation to preserve frame phase
    /// across independent chunks. For chunked output mux original audio once.
    pub fn streaming_command(&self, index: usize, dest: impl AsRef<Path>) -> Result<Command> {
        let chunk = self.chunks.get(index).context("Invalid chunk index")?;
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-nostdin", "-n"]);
        // Seek with a look-behind for the motion filter, retaining source PTS.
        if chunk.start_secs > 0. {
            let seek = (chunk.start_secs - (5. / self.source_fps).max(1.)).max(0.);
            cmd.args(["-copyts", "-start_at_zero", "-ss"])
                .arg(format!("{seek:.9}"));
        }
        cmd.args(["-i", &self.input, "-map", "0:V:0"]);
        let mut filters = String::new();
        if self.interpolate {
            filters.push_str(&format!(
                "tpad=stop_mode=clone:stop_duration={},minterpolate=fps={}:mi_mode=mci,",
                4. / self.source_fps,
                self.target_fps
            ));
        } else {
            filters.push_str(&format!("fps={},", self.target_fps));
        }
        filters.push_str(&format!(
            "trim=start_pts={:.0}:end_pts={:.0},setpts=PTS-STARTPTS,scale={}:{}:flags=lanczos",
            (chunk.start_secs * self.target_fps - 1e-8).ceil().max(0.),
            ((chunk.start_secs + chunk.duration_secs) * self.target_fps - 1e-8).ceil(),
            self.width,
            self.height
        ));
        cmd.args(["-vf", &filters, "-c:v", &self.encoder])
            .args(&self.rate_args);
        if self.keep_audio && self.mode == PipelineMode::ZeroTempStreaming {
            cmd.args(["-map", "0:a:0?", "-c:a", "copy"]);
        } else {
            cmd.arg("-an");
        }
        cmd.arg(dest.as_ref());
        Ok(cmd)
    }
    /// The concat list references the encoded chunks in ascending order.
    pub fn remux_command(&self, list: impl AsRef<Path>, dest: impl AsRef<Path>) -> Command {
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-nostdin", "-n", "-f", "concat", "-i"]).arg(list.as_ref());
        if self.keep_audio {
            cmd.args(["-i", &self.input, "-map", "0:v:0", "-map", "1:a:0?"]);
        }
        cmd.args(["-c", "copy"]).arg(dest.as_ref());
        cmd
    }
}
