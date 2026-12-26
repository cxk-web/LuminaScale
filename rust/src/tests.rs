use super::*;

const SCALES: [ScaleFactor; 3] = [ScaleFactor::X2, ScaleFactor::X3, ScaleFactor::X4];

#[test]
fn micro_motion() {
    let a: Vec<u8> = (0..256 * 256).flat_map(|i| [(i % 256) as u8; 3]).collect();
    let mut b = a.clone();
    assert!(is_duplicate_frame(&a, &b, 256, 256, DedupMode::Smart).0);
    assert!(!is_duplicate_frame(&a, &b, 256, 256, DedupMode::Off).0);
    for y in 80..82 {
        b[(y * 256 + 128) * 3..(y * 256 + 134) * 3].fill(0);
    }
    let (dup, ssim) = is_duplicate_frame(&a, &b, 256, 256, DedupMode::Smart);
    assert!(ssim > 0.992 && !dup);
}
#[test]
fn hard_cut() {
    let a = [0; 192];
    let b = [255; 192];
    assert!(detect_scene_change(&a, &b, 8, 8, 0.32).0);
    assert!(!detect_scene_change(&a, &a, 8, 8, 0.32).0);
    assert!(!is_duplicate_frame(&a, &b, 8, 8, DedupMode::Smart).0);
    assert!(!is_duplicate_frame(&a, &a, 9, 9, DedupMode::Smart).0);
}
#[test]
fn schedules() {
    for factor in SCALES {
        let k = factor.as_u32() as usize;
        let schedule = build_interpolation_schedule(&[1. / 24.; 3], factor);
        assert_eq!(schedule.len(), 3 * k);
        for (i, &entry) in schedule.iter().enumerate() {
            let frame = i / k;
            if frame == 2 {
                assert_eq!(entry, (2, 2, 0.));
            } else {
                assert_eq!((entry.0, entry.1), (frame, frame + 1));
                assert!((entry.2 - (i % k) as f32 / k as f32).abs() < 1e-6);
            }
        }
    }
    let vfr = build_interpolation_schedule(&[3., 1.], ScaleFactor::X2);
    assert_eq!(vfr[2], (0, 1, 2. / 3.));
    assert!(build_interpolation_schedule(&[], ScaleFactor::X4).is_empty());
}
fn video() -> MediaInfo {
    MediaInfo {
        path: "input.mp4".into(),
        file_name: "input.mp4".into(),
        kind: MediaKind::Video,
        file_size_bytes: 60_000_000,
        container_format: "mp4".into(),
        width: 1920,
        height: 1080,
        megapixels: 2.0736,
        bit_depth: 8,
        has_alpha: false,
        color_space: None,
        video_codec: Some("h264".into()),
        audio_codec: Some("aac".into()),
        total_bitrate_bps: None,
        video_bitrate_bps: Some(4_000_000),
        audio_bitrate_bps: Some(128000),
        fps: Some(30.),
        is_vfr: false,
        duration_secs: Some(120.),
        frame_count: None,
    }
}
#[test]
fn scaling_and_codecs() {
    let mut c = EnhancementConfig {
        video_codec: VideoCodec::H264,
        ..Default::default()
    };
    for kind in [MediaKind::Video, MediaKind::Image] {
        let mut m = video();
        m.kind = kind;
        let mut prev = 0;
        for factor in SCALES {
            c.upscale_factor = factor;
            let e = estimate_single(&m, &c);
            assert!(e.estimated_output_bytes > prev);
            prev = e.estimated_output_bytes;
            assert_eq!(e.target_width, m.width * factor.as_u32());
            if kind == MediaKind::Image {
                assert_eq!(
                    e.estimated_temp_bytes,
                    u64::from(e.target_width) * u64::from(e.target_height) * 4
                );
            }
        }
    }
    let avc = estimate_single(&video(), &c);
    c.video_codec = VideoCodec::H265;
    assert!(estimate_single(&video(), &c).estimated_output_bytes < avc.estimated_output_bytes);
    c.target_video_bitrate_bps = Some(872000);
    c.interp_factor = ScaleFactor::X3;
    let e = estimate_single(&video(), &c);
    assert_eq!(e.estimated_output_bytes, 15450000);
    assert_eq!(e.target_fps, Some(90.));
}
#[test]
fn chunk_boundary() {
    let mut m = video();
    let c = EnhancementConfig::default();
    let short = estimate_single(&m, &c);
    assert_eq!(short.pipeline_mode, PipelineMode::ZeroTempStreaming);
    assert_eq!(short.estimated_temp_bytes, 16 << 20);
    m.duration_secs = Some(120.001);
    let long = estimate_single(&m, &c);
    assert_eq!(long.pipeline_mode, PipelineMode::ChunkedResumable);
    assert_eq!(
        long.estimated_temp_bytes,
        (long.estimated_output_bytes as f64 * 1.05).ceil() as u64
    );
}
#[test]
fn risks() {
    use StorageRiskLevel::*;
    for (need, free, level) in [
        (74, 100, Safe),
        (75, 100, Warning),
        (99, 100, Warning),
        (100, 100, Insufficient),
        (1, 0, Insufficient),
        (0, 0, Safe),
    ] {
        assert_eq!(estimator::risk(need, free).1, level);
    }
}
#[test]
fn batch_totals() {
    let c = EnhancementConfig::default();
    let b = estimate_batch(&[video(), video()], &c);
    assert_eq!(b.total_input_bytes, 120000000);
    assert_eq!(b.peak_temp_bytes, 16 << 20);
    assert_eq!(
        b.required_bytes_with_margin,
        ((b.total_estimated_output_bytes + b.peak_temp_bytes) * 115).div_ceil(100)
    );
}
#[test]
fn probe_streams() -> anyhow::Result<()> {
    let mut m = video();
    probe::parse_video(
        &mut m,
        &serde_json::json!({"streams":[{"codec_type":"video","disposition":{"attached_pic":1}},{"codec_type":"video","width":640,"height":360,"pix_fmt":"yuv420p10le","avg_frame_rate":"30000/1001","r_frame_rate":"30/1","nb_frames":"N/A","bit_rate":"N/A"}],"format":{"duration":"10.01"}}),
    )?;
    assert_eq!(m.width, 640);
    assert_eq!(m.bit_depth, 10);
    assert!(m.is_vfr);
    assert_eq!(m.fps, Some(30000. / 1001.));
    assert_eq!(m.frame_count, Some(300));
    assert_eq!(m.audio_codec, None);
    assert_eq!(m.video_bitrate_bps, None);
    Ok(())
}
#[test]
fn image_headers() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    for ext in ["png", "jpg"] {
        let p = dir.path().join(format!("test.{ext}"));
        if ext == "png" {
            image::RgbaImage::new(17, 11).save(&p)?;
        } else {
            image::RgbImage::new(17, 11).save(&p)?;
        }
        let m = probe_media(p.to_str().unwrap())?;
        assert_eq!((m.width, m.height, m.bit_depth), (17, 11, 8));
        assert_eq!(m.has_alpha, ext == "png");
        assert_eq!(m.file_size_bytes, p.metadata()?.len());
    }
    Ok(())
}
#[test]
fn upscale_files() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let p = dir.path().join("src.png");
    image::RgbImage::from_fn(15, 9, |x, y| image::Rgb([x as u8 * 10, y as u8 * 10, 128]))
        .save(&p)?;
    let m = probe_media(p.to_str().unwrap())?;
    for s in SCALES {
        for fmt in [
            ImageFormatOut::Png,
            ImageFormatOut::Jpg,
            ImageFormatOut::Webp,
        ] {
            let c = EnhancementConfig {
                upscale_factor: s,
                image_format: fmt,
                ..Default::default()
            };
            let mut last = 0.;
            let out = upscale_image_file(&m, &c, |v| {
                assert!(v >= last);
                last = v;
            })?;
            assert_eq!(last, 1.);
            assert_eq!(
                image::image_dimensions(out)?,
                (15 * s.as_u32(), 9 * s.as_u32())
            );
        }
    }
    Ok(())
}
#[test]
fn queue_restart() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let file = dir.path().join("jobs.db");
    let mut q = BatchQueueStore::open(&file)?;
    let mut j = BatchJob {
        id: "a".into(),
        media: video(),
        config: Default::default(),
        status: JobStatus::Pending,
        progress: 0.,
        current_fps: 0.,
        eta_seconds: None,
        completed_chunks: 0,
        total_chunks: 0,
        output_path: None,
        error_message: None,
        created_at: String::new(),
        updated_at: String::new(),
    };
    q.enqueue(&j)?;
    j.id = "b".into();
    q.enqueue(&j)?;
    q.reorder(&["b".into(), "a".into()])?;
    assert!(q.reorder(&["a".into(), "a".into()]).is_err());
    q.update_status("b", JobStatus::Running)?;
    q.update_chunk_checkpoint("b", 3, 7)?;
    drop(q);
    let mut q = BatchQueueStore::open(&file)?;
    assert_eq!(q.recover_interrupted_jobs()?, 1);
    assert_eq!(q.recover_interrupted_jobs()?, 0);
    let jobs = q.list_jobs()?;
    assert_eq!(jobs[0].id, "b");
    assert_eq!(jobs[0].status, JobStatus::Paused);
    assert_eq!(jobs[0].completed_chunks, 3);
    q.update_status("a", JobStatus::Completed)?;
    assert_eq!(q.clear_completed()?, 1);
    assert!(q.remove("b")?);
    assert!(q.list_jobs()?.is_empty());
    Ok(())
}
#[test]
fn manifest_and_digest() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let file = dir.path().join("test");
    std::fs::write(&file, b"abc")?;
    assert!(verify_file_sha256(
        &file,
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    )?);
    assert!(!verify_file_sha256(&file, "")?);
    let models = load_manifest()?;
    assert_eq!(models.len(), 21);
    let photo = models.iter().find(|m| m.id == "realesrgan-x4plus").unwrap();
    assert_eq!(photo.files.len(), 2);
    let anime = models.iter().find(|m| m.id == "realesr-animevideov3").unwrap();
    assert_eq!(anime.files.len(), 6);
    let folder = dir.path().join(&anime.id);
    std::fs::create_dir(&folder)?;
    for scale in 2..=4 {
        for ext in ["param", "bin"] {
            let name = format!("realesr-animevideov3-x{scale}.{ext}");
            let file = anime.files.iter().find(|f| f.name == name).unwrap();
            assert!(file.url.starts_with("https://") && file.url.ends_with(&name));
            std::fs::write(folder.join(name), b"7767517\n")?;
        }
    }
    assert!(list_models_status(dir.path())?
        .iter()
        .any(|m| m.entry.id == anime.id && m.is_installed));
    std::fs::remove_file(folder.join("realesr-animevideov3-x3.bin"))?;
    let mut legacy = serde_json::to_value(photo)?;
    legacy.as_object_mut().unwrap().remove("files");
    legacy["param_file"] = "legacy.param".into();
    let parsed: ModelManifestEntry = serde_json::from_value(legacy)?;
    assert!(parsed.files.is_empty());
    assert_eq!(parsed.param_file, "legacy.param");
    assert!(models.iter().any(|m| m.id == "1x-fatality-restore"));
    assert!(models.iter().any(|m| m.id == "rife-v4.6"));
    assert!(list_models_status(dir.path())?
        .iter()
        .all(|m| !m.is_installed));
    Ok(())
}
#[test]
fn plan_boundaries() -> anyhow::Result<()> {
    let mut m = video();
    m.duration_secs = Some(123.25);
    let plan = process_video_plan(&m, &EnhancementConfig::default())?;
    assert_eq!(plan.chunks.len(), 5);
    assert_eq!(plan.chunks[4].duration_secs, 3.25);
    assert!(plan.streaming_command(5, "x.mkv").is_err());
    if plan.encoder.starts_with("lib") {
        assert!(plan.fallback_reason.is_some());
    }
    Ok(())
}
