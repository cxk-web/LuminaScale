use crate::types::HardwareProfile;
use std::process::Command;
use sysinfo::System;

fn capture(tool: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(tool).args(args).output().ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}
pub(crate) fn encoders() -> Vec<String> {
    let list = capture("ffmpeg", &["-hide_banner", "-encoders"]).unwrap_or_default();
    [
        "h264_nvenc",
        "hevc_nvenc",
        "av1_nvenc",
        "h264_qsv",
        "hevc_qsv",
        "h264_amf",
        "hevc_amf",
    ]
    .into_iter()
    .filter(|name| {
        list.lines()
            .any(|line| line.split_whitespace().nth(1) == Some(*name))
    })
    .map(String::from)
    .collect()
}
pub fn detect_hardware_profile() -> HardwareProfile {
    let mut sys = System::new();
    sys.refresh_memory();
    sys.refresh_cpu_all();
    let total_ram_bytes = sys.total_memory();
    let vk = capture("vulkaninfo", &["--summary"]).unwrap_or_default();
    let devices: Vec<_> = vk
        .lines()
        .filter_map(|l| l.split_once('='))
        .filter(|(key, _)| key.trim() == "deviceName")
        .map(|(_, v)| v.trim())
        .collect();
    let mut gpu_name = devices.first().copied().unwrap_or("Unknown").to_owned();
    let mut vram_bytes = 0u64;
    if let Some(s) = capture(
        "nvidia-smi",
        &[
            "--query-gpu=name,memory.total",
            "--format=csv,noheader,nounits",
        ],
    ) {
        for line in s.lines() {
            if let Some((name, mb)) = line.rsplit_once(',') {
                let bytes = mb
                    .trim()
                    .parse::<u64>()
                    .unwrap_or(0)
                    .saturating_mul(1 << 20);
                if bytes > vram_bytes {
                    gpu_name = name.trim().into();
                    vram_bytes = bytes;
                }
            }
        }
    }
    #[cfg(windows)]
    if vram_bytes == 0 {
        if let Some(s)=capture("powershell.exe",&["-NoProfile","-NonInteractive","-Command","Get-CimInstance Win32_VideoController | Sort-Object AdapterRAM -Descending | Select-Object -First 1 Name,AdapterRAM | ConvertTo-Json -Compress"]){
 if let Ok(v)=serde_json::from_str::<serde_json::Value>(&s){
 if let Some(name)=v["Name"].as_str(){gpu_name=name.into();}
 vram_bytes=v["AdapterRAM"].as_u64().unwrap_or(0);
 }}
    }
    let vulkan_available = !devices.is_empty()
        || capture(
            "ffmpeg",
            &[
                "-v",
                "error",
                "-init_hw_device",
                "vulkan=vk",
                "-f",
                "lavfi",
                "-i",
                "color=s=16x16",
                "-frames:v",
                "1",
                "-f",
                "null",
                "-",
            ],
        )
        .is_some();
    let budget = if vulkan_available {
        vram_bytes
    } else {
        total_ram_bytes / 4
    };
    let recommended_tile_size = match budget >> 30 {
        0..=1 => 128,
        2..=3 => 256,
        4..=7 => 384,
        _ => 512,
    };
    HardwareProfile {
        platform: std::env::consts::OS.into(),
        cpu_cores: sys.cpus().len().max(1),
        total_ram_bytes,
        gpu_name,
        vram_bytes,
        vulkan_available,
        recommended_tile_size,
        hw_encoders: encoders(),
    }
}
