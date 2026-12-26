use crate::types::{DedupMode, ScaleFactor};

fn valid(a: &[u8], b: &[u8], w: usize, h: usize) -> bool {
    w.checked_mul(h)
        .and_then(|n| n.checked_mul(3))
        .is_some_and(|n| n > 0 && a.len() == n && b.len() == n)
}
// Low-saturation pixels share neutral bins. Other pixels use 12 hue sectors,
// two saturation bands and four value bands.
fn bin(p: &[u8]) -> usize {
    let [r, g, b] = [p[0] as i32, p[1] as i32, p[2] as i32];
    let v = r.max(g).max(b);
    let d = v - r.min(g).min(b);
    let level = (v / 64) as usize;
    if v < 16 || d * 8 <= v {
        return level;
    }
    let hue = if v == r {
        g - b
    } else if v == g {
        2 * d + b - r
    } else {
        4 * d + r - g
    };
    4 + level + 4 * ((2 * hue).rem_euclid(12 * d) / d) as usize + 48 * usize::from(d * 2 > v)
}
pub fn detect_scene_change(a: &[u8], b: &[u8], w: usize, h: usize, threshold: f32) -> (bool, f32) {
    if !valid(a, b, w, h) {
        return (false, 0.);
    }
    let mut hist = [0i64; 100];
    let mut delta = 0u64;
    for (x, y) in a.chunks_exact(3).zip(b.chunks_exact(3)) {
        hist[bin(x)] += 1;
        hist[bin(y)] -= 1;
        for c in 0..3 {
            delta += x[c].abs_diff(y[c]) as u64;
        }
    }
    let mad = delta as f32 / (255. * a.len() as f32);
    let distance =
        hist.iter().map(|v| v.unsigned_abs()).sum::<u64>() as f32 / (2. * (w * h) as f32);
    // Bound histogram influence near quantization boundaries.
    let score = 0.7 * mad + 0.3 * distance.min(4. * mad);
    (score >= threshold && score > 0., score)
}
pub fn is_duplicate_frame(a: &[u8], b: &[u8], w: usize, h: usize, mode: DedupMode) -> (bool, f32) {
    if mode == DedupMode::Off || !valid(a, b, w, h) {
        return (false, 0.);
    }
    let (mut sx, mut sy, mut xx, mut yy, mut xy, mut peak) = (0., 0., 0., 0., 0., 0f64);
    let luma = |p: &[u8]| 0.299 * p[0] as f64 + 0.587 * p[1] as f64 + 0.114 * p[2] as f64;
    for top in (0..h).step_by(8) {
        for left in (0..w).step_by(8) {
            let rows = 8.min(h - top);
            let cols = 8.min(w - left);
            let mut diff = 0u32;
            for row in top..top + rows {
                for col in left..left + cols {
                    let i = (row * w + col) * 3;
                    let x = luma(&a[i..]);
                    let y = luma(&b[i..]);
                    sx += x;
                    sy += y;
                    xx += x * x;
                    yy += y * y;
                    xy += x * y;
                    for c in i..i + 3 {
                        diff += a[c].abs_diff(b[c]) as u32
                    }
                }
            }
            peak = peak.max(diff as f64 / (3 * rows * cols) as f64);
        }
    }
    let n = (w * h) as f64;
    let x = sx / n;
    let y = sy / n;
    let similarity = ((2. * x * y + 6.5025) / (x * x + y * y + 6.5025)
        * (2. * (xy / n - x * y) + 58.5225)
        / ((xx + yy) / n - x * x - y * y + 58.5225))
        .clamp(-1., 1.);
    let guard = match mode {
        DedupMode::AnimeThrees => 2.5,
        DedupMode::AnimeOnesTwos => 2.,
        _ => 1.5,
    };
    (similarity > 0.992 && peak < guard, similarity as f32)
}
/// Each duration is one source frame's display time. Sample the entire
/// half-open timeline at N*factor uniform ticks, holding the final frame.
pub fn build_interpolation_schedule(
    durations: &[f64],
    factor: ScaleFactor,
) -> Vec<(usize, usize, f32)> {
    let n = durations.len();
    let k = factor.as_u32() as usize;
    if k == 1 {
        return (0..n).map(|i| (i, i, 0.)).collect();
    }
    let count = n * k;
    let total = durations.iter().sum::<f64>();
    if !total.is_finite() || durations.iter().any(|d| !d.is_finite() || *d <= 0.) {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(count);
    let mut start = 0.;
    for (i, &d) in durations.iter().enumerate() {
        let end = start + d;
        while out.len() < count {
            let t = total * (out.len() as f64 / count as f64);
            if i + 1 == n {
                out.push((i, i, 0.));
                continue;
            }
            if t >= end - total * 1e-14 {
                break;
            }
            out.push((i, i + 1, ((t - start) / d).clamp(0., 1.) as f32));
        }
        start = end;
    }
    out
}
