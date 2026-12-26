use crate::types::*;
use anyhow::{bail, ensure, Context, Result};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{self, Read, Write},
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::io::AsyncWriteExt;

#[derive(serde::Deserialize)]
struct Manifest {
    models: Vec<ModelManifestEntry>,
    mirrors: Vec<String>,
}
fn manifest() -> Result<Manifest> {
    Ok(serde_json::from_str(include_str!(
        "../../assets/models_manifest.json"
    ))?)
}
pub fn load_manifest() -> Result<Vec<ModelManifestEntry>> {
    Ok(manifest()?.models)
}
pub fn verify_file_sha256(path: impl AsRef<Path>, expected: &str) -> Result<bool> {
    let mut hash = Sha256::new();
    io::copy(&mut File::open(path)?, &mut hash)?;
    Ok(hex::encode(hash.finalize()).eq_ignore_ascii_case(expected.trim()))
}
fn valid(path: &Path, hash: &str) -> bool {
    if !path.metadata().is_ok_and(|m| m.is_file() && m.len() > 0) {
        return false;
    }
    if !hash.is_empty() {
        return verify_file_sha256(path, hash).unwrap_or(false);
    }
    let mut buf = [0; 16];
    let Ok(n) = File::open(path).and_then(|mut f| f.read(&mut buf)) else {
        return false;
    };
    let prefix = String::from_utf8_lossy(&buf[..n]);
    if path.extension().is_some_and(|s| s == "param") {
        prefix.trim_start().starts_with("7767517")
    } else {
        n > 0 && !prefix.trim_start().starts_with('<')
    }
}
fn scaled(name: &str, scale: u32) -> String {
    name.replace("{scale}", &scale.to_string())
}
fn file_plan(entry: &ModelManifestEntry) -> Vec<(&str, &str, Vec<&str>)> {
    if !entry.files.is_empty() {
        return entry
            .files
            .iter()
            .map(|f| {
                let mut urls = vec![f.url.as_str()];
                urls.extend(f.fallback_url.as_deref());
                (f.name.as_str(), "", urls)
            })
            .collect();
    }
    [
        (&entry.param_file, &entry.sha256_param, &entry.urls_param),
        (&entry.bin_file, &entry.sha256_bin, &entry.urls_bin),
    ]
    .into_iter()
    .map(|(name, hash, urls)| {
        (name.as_str(), hash.as_str(), urls.iter().map(String::as_str).collect())
    })
    .collect()
}

pub fn list_models_status(cache: impl AsRef<Path>) -> Result<Vec<ModelStatus>> {
    Ok(load_manifest()?
        .into_iter()
        .map(|entry| {
            let dir = cache.as_ref().join(&entry.id);
            let plan = file_plan(&entry);
            let is_installed = entry.supported_scales.iter().any(|&scale| {
                plan.iter().all(|(name, hash, _)| {
                    !name.is_empty() && valid(&dir.join(scaled(name, scale)), hash)
                })
            });
            ModelStatus {
                entry,
                is_installed,
                local_dir: dir.to_string_lossy().into(),
            }
        })
        .collect())
}
struct Stage(PathBuf);
impl Drop for Stage {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
const LIMIT: u64 = 512 * 1024 * 1024;
fn extract(path: &Path, dst: &Path, member: &str) -> Result<()> {
    let mut zip = zip::ZipArchive::new(File::open(path)?)?;
    let suffix = format!("/{member}");
    let name = {
        let mut names = zip
            .file_names()
            .filter(|s| *s == member || s.ends_with(&suffix));
        let name = names.next().context("Missing archive member")?.to_owned();
        ensure!(names.next().is_none(), "Ambiguous archive member");
        name
    };
    let mut entry = zip.by_name(&name)?;
    ensure!(entry.size() <= LIMIT, "Model too large");
    let mut out = File::create(dst)?;
    ensure!(
        io::copy(&mut (&mut entry).take(LIMIT + 1), &mut out)? <= LIMIT,
        "Oversized member"
    );
    out.flush()?;
    Ok(())
}
async fn fetch(
    client: &reqwest::Client,
    url: &str,
    dst: &Path,
    hash: &str,
    progress: &mut impl FnMut(f32),
) -> Result<()> {
    let (url, member) = url
        .split_once('#')
        .map_or((url, None), |(u, m)| (u, Some(m)));
    let mut res = client.get(url).send().await?.error_for_status()?;
    let size = res.content_length().unwrap_or(0);
    ensure!(size <= LIMIT, "Download too large");
    let tmp = dst.with_extension("download");
    let mut file = tokio::fs::File::create(&tmp).await?;
    let mut done = 0;
    while let Some(chunk) = res.chunk().await? {
        done += chunk.len() as u64;
        ensure!(done <= LIMIT, "Download too large");
        file.write_all(&chunk).await?;
        if size > 0 {
            progress((done as f32 / size as f32).min(0.99))
        }
    }
    file.flush().await?;
    drop(file);
    let target = dst.to_owned();
    let checksum = hash.to_owned();
    let member = member.map(str::to_owned);
    tokio::task::spawn_blocking(move || -> Result<()> {
        if let Some(name) = member {
            extract(&tmp, &target, &name)?;
        } else {
            fs::rename(tmp, &target)?;
        }
        ensure!(
            valid(&target, &checksum),
            "Invalid model or SHA-256 mismatch"
        );
        Ok(())
    })
    .await??;
    Ok(())
}
/// Uses only embedded model IDs and filenames. Progress is normalized to 0..1.
pub async fn download_model_with_mirrors(
    id: &str,
    scale: u32,
    cache: impl AsRef<Path>,
    mut progress: impl FnMut(f32),
) -> Result<PathBuf> {
    let Manifest { models, mirrors } = manifest()?;
    let e = models
        .into_iter()
        .find(|m| m.id == id)
        .context("Unknown model")?;
    ensure!(e.supported_scales.contains(&scale), "Unsupported scale");
    let dir = cache.as_ref().join(id);
    fs::create_dir_all(&dir)?;
    let staging_path = dir.join(uuid::Uuid::new_v4().to_string());
    fs::create_dir(&staging_path)?;
    let stage = Stage(staging_path);
    let client = reqwest::Client::builder()
        .https_only(true)
        .connect_timeout(Duration::from_secs(12))
        .read_timeout(Duration::from_secs(45))
        .timeout(Duration::from_secs(900))
        .build()?;
    let mut pending = Vec::new();
    progress(0.);
    let plan = file_plan(&e);
    let count = plan.len() as f32;
    for (i, (name, hash, urls)) in plan.into_iter().enumerate() {
        let name = scaled(name, scale);
        let dest = dir.join(&name);
        if valid(&dest, hash) {
            progress((i + 1) as f32 / count);
            continue;
        }
        ensure!(!urls.is_empty(), "No download URLs configured for {name}");
        if hash.is_empty() {
            tracing::warn!("No SHA-256 published for {name}, only basic file checks available");
        }
        let staged = stage.0.join(&name);
        let mut failures = Vec::new();
        let mut success = false;
        let mut high = 0f32;
        'urls: for raw in urls {
            let original = scaled(raw, scale);
            let mut candidates = vec![original.clone()];
            if let Some(tail) = original.strip_prefix("https://github.com/") {
                candidates.extend(mirrors.iter().skip(1).map(|m| format!("{m}/{tail}")));
            } else if original.starts_with("https://raw.githubusercontent.com/") {
                candidates.extend(
                    mirrors
                        .iter()
                        .filter_map(|m| m.strip_suffix("https://github.com"))
                        .filter(|p| !p.is_empty())
                        .map(|p| format!("{p}{original}")),
                );
            }
            for url in candidates {
                match fetch(&client, &url, &staged, hash, &mut |p| {
                    high = high.max(p);
                    progress((i as f32 + high) / count)
                })
                .await
                {
                    Ok(()) => {
                        success = true;
                        break 'urls;
                    }
                    Err(err) => failures.push(format!("{url}: {err:#}")),
                }
            }
        }
        if !success {
            bail!("Failed to fetch {name}: {}", failures.join(", "))
        }
        pending.push((staged, dest));
    }
    for (from, to) in pending {
        fs::rename(from, to)?;
    }
    progress(1.);
    Ok(dir)
}
