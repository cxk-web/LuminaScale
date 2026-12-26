use crate::types::*;
use anyhow::{bail, ensure, Context, Result};
use image::ImageDecoder;
use serde_json::Value;
use std::{path::Path, process::Command};

pub fn probe_media(path: &str) -> Result<MediaInfo> {
    let p = Path::new(path);
    let ext = p
        .extension()
        .unwrap_or_default()
        .to_string_lossy()
        .to_ascii_lowercase();
    let meta = p
        .metadata()
        .with_context(|| format!("Cannot stat {path}"))?;
    ensure!(meta.is_file(), "Expected a regular file");
    let mut m = MediaInfo {
        path: path.into(),
        file_name: p.file_name().unwrap_or_default().to_string_lossy().into(),
        file_size_bytes: meta.len(),
        kind: MediaKind::Image,
        container_format: ext.clone(),
        width: 0,
        height: 0,
        megapixels: 0.,
        bit_depth: 8,
        has_alpha: false,
        color_space: None,
        video_codec: None,
        audio_codec: None,
        total_bitrate_bps: None,
        video_bitrate_bps: None,
        audio_bitrate_bps: None,
        fps: None,
        is_vfr: false,
        duration_secs: None,
        frame_count: None,
    };
    match ext.as_str() {
        "png" | "jpg" | "jpeg" | "webp" | "bmp" | "tiff" | "tif" => {
            let reader = image::ImageReader::open(p)?.with_guessed_format()?;
            if let Some(f) = reader.format() {
                m.container_format = format!("{f:?}").to_lowercase();
            }
            let dec = reader.into_decoder()?;
            (m.width, m.height) = dec.dimensions();
            let c = dec.color_type();
            let original = dec.original_color_type();
            m.bit_depth =
                (original.bits_per_pixel() / u16::from(original.channel_count().max(1))) as u8;
            m.has_alpha = c.has_alpha();
            m.color_space = Some(format!("{original:?}"));
        }
        "mp4" | "mkv" | "mov" | "webm" | "avi" | "m4v" | "flv" | "ts" => {
            let out = Command::new("ffprobe")
                .args([
                    "-v",
                    "quiet",
                    "-print_format",
                    "json",
                    "-show_format",
                    "-show_streams",
                    "-i",
                ])
                .arg(p)
                .output()
                .context("Could not launch ffprobe")?;
            ensure!(
                out.status.success(),
                "ffprobe failed for {path} ({})",
                out.status
            );
            parse_video(&mut m, &serde_json::from_slice(&out.stdout)?)?;
        }
        _ => bail!("Unsupported extension: {ext}"),
    }
    m.megapixels = m.width as f64 * m.height as f64 / 1e6;
    Ok(m)
}
fn field(x: &Value) -> Option<String> {
    x.as_str()
        .filter(|s| !matches!(*s, "N/A" | "" | "unknown"))
        .map(str::to_owned)
}
fn positive(x: &Value) -> Option<f64> {
    let v = x.as_f64().or_else(|| x.as_str()?.parse().ok())?;
    (v.is_finite() && v > 0.).then_some(v)
}
fn integer(v: &Value) -> Option<u64> {
    v.as_u64()
        .or_else(|| v.as_str()?.parse().ok())
        .filter(|&n| n > 0)
}
fn rate(v: &Value) -> Option<f64> {
    if let Some((n, d)) = v.as_str().and_then(|s| s.split_once('/')) {
        let fps = n.parse::<f64>().ok()? / d.parse::<f64>().ok()?;
        return (fps.is_finite() && fps > 0.).then_some(fps);
    }
    positive(v)
}
pub(crate) fn parse_video(m: &mut MediaInfo, data: &Value) -> Result<()> {
    let streams = data["streams"].as_array().context("Missing streams")?;
    let v = streams
        .iter()
        .find(|s| s["codec_type"] == "video" && s["disposition"]["attached_pic"] != 1)
        .context("No video stream")?;
    let a = streams
        .iter()
        .find(|s| s["codec_type"] == "audio")
        .unwrap_or(&Value::Null);
    let f = &data["format"];
    m.kind = MediaKind::Video;
    if let Some(s) = field(&f["format_name"]) {
        m.container_format = s;
    }
    m.width = integer(&v["width"]).unwrap_or_default().try_into()?;
    m.height = integer(&v["height"]).unwrap_or_default().try_into()?;
    let fmt = v["pix_fmt"].as_str().unwrap_or("");
    let base = fmt.trim_end_matches("le").trim_end_matches("be");
    m.bit_depth = integer(&v["bits_per_raw_sample"])
        .and_then(|b| u8::try_from(b).ok())
        .or_else(|| {
            [9, 10, 12, 14, 16]
                .into_iter()
                .find(|b| base.ends_with(&b.to_string()))
        })
        .unwrap_or(match base {
            "rgb48" | "bgr48" | "rgba64" | "bgra64" => 16,
            _ => 8,
        });
    m.has_alpha = ["yuva", "rgba", "bgra", "argb", "abgr", "gbrap", "ya"]
        .iter()
        .any(|s| fmt.starts_with(s));
    m.color_space = field(&v["color_space"]).or_else(|| field(&v["pix_fmt"]));
    m.video_codec = field(&v["codec_name"]);
    m.audio_codec = field(&a["codec_name"]);
    m.total_bitrate_bps = integer(&f["bit_rate"]);
    m.video_bitrate_bps = integer(&v["bit_rate"]);
    m.audio_bitrate_bps = integer(&a["bit_rate"]);
    let avg = rate(&v["avg_frame_rate"]);
    let nominal = rate(&v["r_frame_rate"]);
    m.is_vfr = avg
        .zip(nominal)
        .is_some_and(|(x, y)| (x - y).abs() > x * 1e-6);
    m.duration_secs = positive(&f["duration"])
        .or_else(|| positive(&v["duration"]))
        .or_else(|| Some(positive(&v["duration_ts"])? * rate(&v["time_base"])?));
    let count = integer(&v["nb_frames"]);
    m.fps = avg
        .or(nominal)
        .or_else(|| Some(count? as f64 / m.duration_secs?));
    m.duration_secs = m.duration_secs.or_else(|| Some(count? as f64 / m.fps?));
    m.frame_count = count.or_else(|| Some((m.duration_secs? * m.fps?).round() as u64));
    Ok(())
}
