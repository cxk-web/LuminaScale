use lumina_core::{
    detect_hardware_profile, estimate_batch, probe_media, process_video_plan, upscale_image_file,
    EnhancementConfig, ImageFormatOut, ScaleFactor, VideoCodec,
};
use std::process::Command;

fn main() -> anyhow::Result<()> {
    let tmp = tempfile::tempdir()?;
    let png_path = tmp.path().join("sample.png");
    let mp4_path = tmp.path().join("sample.mp4");

    // 1. Generate a real test PNG and a real 2s 24fps H.264 MP4 via local ffmpeg
    let img = image::RgbaImage::from_fn(160, 90, |x, y| {
        image::Rgba([(x % 255) as u8, (y % 255) as u8, ((x + y) % 255) as u8, 255])
    });
    img.save(&png_path)?;

    let status = Command::new("ffmpeg")
        .args([
            "-y",
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=320x180:rate=24:duration=2",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            mp4_path.to_str().unwrap(),
        ])
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()?;
    anyhow::ensure!(status.success(), "ffmpeg failed to generate test MP4");

    // 2. Hardware profile (live RTX 5060 + NVENC detection)
    let hw = detect_hardware_profile();
    println!(
        "HARDWARE: platform={} cpu={} gpu='{}' vram={}MB vulkan={} tile={} encoders={:?}",
        hw.platform,
        hw.cpu_cores,
        hw.gpu_name,
        hw.vram_bytes / (1024 * 1024),
        hw.vulkan_available,
        hw.recommended_tile_size,
        hw.hw_encoders
    );

    // 3. Probe real PNG & real MP4
    let m_img = probe_media(png_path.to_str().unwrap())?;
    let m_vid = probe_media(mp4_path.to_str().unwrap())?;
    println!(
        "PROBE_IMG: {}x{} ({:.4}MP) size={}B fmt={} alpha={}",
        m_img.width, m_img.height, m_img.megapixels, m_img.file_size_bytes, m_img.container_format, m_img.has_alpha
    );
    println!(
        "PROBE_VID: {}x{} fps={:?} vfr={} bitrate={:?}bps codec={:?} dur={:?}s",
        m_vid.width,
        m_vid.height,
        m_vid.fps,
        m_vid.is_vfr,
        m_vid.total_bitrate_bps,
        m_vid.video_codec,
        m_vid.duration_secs
    );

    // 4. Test real x2, x3, x4 upscaling on disk
    for scale in [ScaleFactor::X2, ScaleFactor::X3, ScaleFactor::X4] {
        let mut cfg = EnhancementConfig::default();
        cfg.upscale_factor = scale;
        cfg.image_format = ImageFormatOut::Png;
        cfg.output_dir = tmp.path().to_string_lossy().into_owned();
        let out = upscale_image_file(&m_img, &cfg, |_| {})?;
        let out_info = probe_media(out.to_str().unwrap())?;
        assert_eq!(out_info.width, 160 * scale.as_u32());
        assert_eq!(out_info.height, 90 * scale.as_u32());
        println!(
            "E2E_UPSCALE_{:?}: {}x{} ({} bytes) OK",
            scale, out_info.width, out_info.height, out_info.file_size_bytes
        );
    }

    // 5. Batch storage estimate & Video streaming plan
    let mut vid_cfg = EnhancementConfig::default();
    vid_cfg.upscale_factor = ScaleFactor::X3;
    vid_cfg.interp_factor = ScaleFactor::X2;
    vid_cfg.video_codec = VideoCodec::H265;
    vid_cfg.output_dir = tmp.path().to_string_lossy().into_owned();

    let est = estimate_batch(&[m_img, m_vid.clone()], &vid_cfg);
    println!(
        "BATCH_ESTIMATE: out={}B peak_temp={}B avail={}GB risk={:?} msg='{}'",
        est.total_estimated_output_bytes,
        est.peak_temp_bytes,
        est.available_disk_bytes / (1024 * 1024 * 1024),
        est.risk_level,
        est.advisory_message
    );

    let plan = process_video_plan(&m_vid, &vid_cfg)?;
    println!(
        "VIDEO_PLAN: mode={:?} encoder={} target={}x{}@{:.2}fps chunks={} fallback={:?}",
        plan.mode,
        plan.encoder,
        plan.width,
        plan.height,
        plan.target_fps,
        plan.chunks.len(),
        plan.fallback_reason
    );

    println!("E2E_RUST_PIPELINE_ALL_PASS");
    Ok(())
}
