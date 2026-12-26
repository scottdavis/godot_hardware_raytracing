use godot::classes::{
    CompressedTexture2D, FileAccess, Image, ImageTexture, Texture2D,
    base_material_3d::TextureChannel,
    file_access::ModeFlags,
    image::Format,
};
use godot::prelude::*;
use std::{cell::Cell, collections::HashMap, rc::Rc};

const MAX_GRID: usize = 16;
const MAX_DETAIL_DIM: usize = 256;
const GST2_MAGIC: &[u8; 4] = b"GST2";
const GST2_VERSION: u32 = 1;
const DATA_FORMAT_IMAGE: u32 = 0;
const DATA_FORMAT_PNG: u32 = 1;
const DATA_FORMAT_WEBP: u32 = 2;

// Bounded LRU capacities (single-entry eviction avoids cache-wide cliff stalls).
const MAX_TEXTURE_CACHE: usize = 512;
const MAX_DETAIL_TEXTURE_CACHE: usize = 64;
const MAX_METALLIC_CACHE: usize = 512;

// ImageTexture::get_image() invokes RenderingServer::texture_2d_get(), which stalls the
// GPU / render thread. Explicitly bound readbacks to small procedural textures and cap
// how many new ImageTexture readbacks can run per frame. Large textures should use
// CompressedTexture2D (.ctex direct CPU mip read) or explicit rt_* metadata.
const MAX_IMAGE_TEXTURE_READBACK_DIM: i32 = 256;
const MAX_IMAGE_TEXTURE_READBACK_PIXELS: i64 = 256 * 256;
const MAX_IMAGE_TEXTURE_READBACKS_PER_FRAME: usize = 8;

#[derive(Clone)]
pub(crate) struct TextureSample {
    pub grid_w: usize,
    pub grid_h: usize,
    pub grid: Vec<[f32; 4]>,
    pub mean_raw: [f32; 4],
    pub mean_linear: [f32; 3],
}

impl TextureSample {
    fn from_image(mut img: Gd<Image>) -> Option<Self> {
        let w = img.get_width();
        let h = img.get_height();
        if w <= 0 || h <= 0 {
            return None;
        }
        if img.is_compressed() && img.decompress() != godot::global::Error::OK {
            return None;
        }
        let gw = (w as usize).min(MAX_GRID);
        let gh = (h as usize).min(MAX_GRID);
        let mut grid = Vec::with_capacity(gw * gh);
        let mut sum_raw = [0.0_f64; 4];
        let mut sum_lin = [0.0_f64; 3];
        for gy in 0..gh {
            let py = ((gy as f32 + 0.5) * (h as f32) / (gh as f32))
                .floor()
                .clamp(0.0, (h - 1) as f32) as i32;
            for gx in 0..gw {
                let px = ((gx as f32 + 0.5) * (w as f32) / (gw as f32))
                    .floor()
                    .clamp(0.0, (w - 1) as f32) as i32;
                let c = img.get_pixel(px, py);
                let r = if c.r.is_finite() { c.r.clamp(0.0, 1.0) } else { 0.0 };
                let g = if c.g.is_finite() { c.g.clamp(0.0, 1.0) } else { 0.0 };
                let b = if c.b.is_finite() { c.b.clamp(0.0, 1.0) } else { 0.0 };
                let a = if c.a.is_finite() { c.a.clamp(0.0, 1.0) } else { 1.0 };
                grid.push([r, g, b, a]);
                sum_raw[0] += r as f64;
                sum_raw[1] += g as f64;
                sum_raw[2] += b as f64;
                sum_raw[3] += a as f64;
                let lin = Color::from_rgb(r, g, b).srgb_to_linear();
                sum_lin[0] += lin.r.max(0.0) as f64;
                sum_lin[1] += lin.g.max(0.0) as f64;
                sum_lin[2] += lin.b.max(0.0) as f64;
            }
        }
        let inv = 1.0 / (grid.len() as f64);
        Some(Self {
            grid_w: gw,
            grid_h: gh,
            grid,
            mean_raw: [
                (sum_raw[0] * inv) as f32,
                (sum_raw[1] * inv) as f32,
                (sum_raw[2] * inv) as f32,
                (sum_raw[3] * inv) as f32,
            ],
            mean_linear: [
                (sum_lin[0] * inv) as f32,
                (sum_lin[1] * inv) as f32,
                (sum_lin[2] * inv) as f32,
            ],
        })
    }

    pub fn sample_uv(&self, u: f32, v: f32) -> [f32; 4] {
        let x = ((u * self.grid_w as f32).floor() as isize)
            .clamp(0, (self.grid_w - 1) as isize) as usize;
        let y = ((v * self.grid_h as f32).floor() as isize)
            .clamp(0, (self.grid_h - 1) as isize) as usize;
        self.grid[y * self.grid_w + x]
    }
}

pub(crate) fn extract_channel(rgba: [f32; 4], channel: TextureChannel) -> f32 {
    if channel == TextureChannel::GREEN {
        rgba[1]
    } else if channel == TextureChannel::BLUE {
        rgba[2]
    } else if channel == TextureChannel::ALPHA {
        rgba[3]
    } else if channel == TextureChannel::GRAYSCALE {
        0.2126 * rgba[0] + 0.7152 * rgba[1] + 0.0722 * rgba[2]
    } else {
        rgba[0]
    }
}

fn format_mip_bytes(fmt: Format, w: usize, h: usize) -> Option<usize> {
    if w == 0 || h == 0 {
        return None;
    }
    let blocks4 = w.div_ceil(4).checked_mul(h.div_ceil(4))?;
    let pixels = w.checked_mul(h)?;
    match fmt {
        Format::L8 | Format::R8 => Some(pixels),
        Format::LA8 | Format::RG8 | Format::RGBA4444 | Format::RGB565 | Format::RH | Format::R16 | Format::R16I => {
            pixels.checked_mul(2)
        }
        Format::RGB8 => pixels.checked_mul(3),
        Format::RGBA8
        | Format::RF
        | Format::RGH
        | Format::RGBE9995
        | Format::RG16
        | Format::RG16I => pixels.checked_mul(4),
        Format::RGBH | Format::RGB16 | Format::RGB16I => pixels.checked_mul(6),
        Format::RGF | Format::RGBAH | Format::RGBA16 | Format::RGBA16I => pixels.checked_mul(8),
        Format::RGBF => pixels.checked_mul(12),
        Format::RGBAF => pixels.checked_mul(16),
        Format::DXT1
        | Format::RGTC_R
        | Format::ETC
        | Format::ETC2_R11
        | Format::ETC2_R11S
        | Format::ETC2_RGB8
        | Format::ETC2_RGB8A1 => blocks4.checked_mul(8),
        Format::DXT3
        | Format::DXT5
        | Format::DXT5_RA_AS_RG
        | Format::RGTC_RG
        | Format::BPTC_RGBA
        | Format::BPTC_RGBF
        | Format::BPTC_RGBFU
        | Format::ETC2_RG11
        | Format::ETC2_RG11S
        | Format::ETC2_RGBA8
        | Format::ETC2_RA_AS_RG
        | Format::ASTC_4x4
        | Format::ASTC_4x4_HDR => blocks4.checked_mul(16),
        Format::ASTC_8x8 | Format::ASTC_8x8_HDR => {
            w.div_ceil(8).checked_mul(h.div_ceil(8))?.checked_mul(16)
        }
        _ => None,
    }
}

fn read_u32_le(buf: &[u8], offset: usize) -> Option<u32> {
    let slice = buf.get(offset..offset + 4)?;
    Some(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

fn read_u16_le(buf: &[u8], offset: usize) -> Option<u16> {
    let slice = buf.get(offset..offset + 2)?;
    Some(u16::from_le_bytes([slice[0], slice[1]]))
}

#[derive(Clone)]
pub(crate) struct DetailTexture {
    pub width: usize,
    pub height: usize,
    // Row-major sRGB/raw RGBA8 texels (4 bytes/pixel) for fast per-vertex UV lookup.
    pub rgba8: Vec<u8>,
}

impl DetailTexture {
    fn from_image(mut img: Gd<Image>) -> Option<Self> {
        let mut w = img.get_width();
        let mut h = img.get_height();
        if w <= 0 || h <= 0 {
            return None;
        }
        if img.is_compressed() && img.decompress() != godot::global::Error::OK {
            return None;
        }
        let max_dim = MAX_DETAIL_DIM as i32;
        if w > max_dim || h > max_dim {
            let scale = (max_dim as f32) / (w.max(h) as f32);
            let nw = ((w as f32 * scale).round() as i32).clamp(1, max_dim);
            let nh = ((h as f32 * scale).round() as i32).clamp(1, max_dim);
            img.resize(nw, nh);
            w = img.get_width();
            h = img.get_height();
            if w <= 0 || h <= 0 {
                return None;
            }
        }
        if img.get_format() != Format::RGBA8 {
            img.convert(Format::RGBA8);
        }
        let data = img.get_data();
        let expected = (w as usize).checked_mul(h as usize)?.checked_mul(4)?;
        if data.len() != expected {
            return None;
        }
        Some(Self {
            width: w as usize,
            height: h as usize,
            rgba8: data.as_slice().to_vec(),
        })
    }

    /// Bilinear wrapped UV sample returning normalized [0..1] RGBA channels as stored in the texture.
    pub fn sample_uv_bilinear(&self, u: f32, v: f32) -> [f32; 4] {
        let u = if u.is_finite() { u.rem_euclid(1.0) } else { 0.0 };
        let v = if v.is_finite() { v.rem_euclid(1.0) } else { 0.0 };
        let fx = u * (self.width as f32) - 0.5;
        let fy = v * (self.height as f32) - 0.5;
        let x0 = (fx.floor() as isize).rem_euclid(self.width as isize) as usize;
        let y0 = (fy.floor() as isize).rem_euclid(self.height as isize) as usize;
        let x1 = (x0 + 1) % self.width;
        let y1 = (y0 + 1) % self.height;
        let tx = fx - fx.floor();
        let ty = fy - fy.floor();

        let fetch = |x: usize, y: usize| -> [f32; 4] {
            let i = (y * self.width + x) * 4;
            const INV: f32 = 1.0 / 255.0;
            [
                self.rgba8[i] as f32 * INV,
                self.rgba8[i + 1] as f32 * INV,
                self.rgba8[i + 2] as f32 * INV,
                self.rgba8[i + 3] as f32 * INV,
            ]
        };
        let c00 = fetch(x0, y0);
        let c10 = fetch(x1, y0);
        let c01 = fetch(x0, y1);
        let c11 = fetch(x1, y1);
        let w00 = (1.0 - tx) * (1.0 - ty);
        let w10 = tx * (1.0 - ty);
        let w01 = (1.0 - tx) * ty;
        let w11 = tx * ty;
        [
            c00[0] * w00 + c10[0] * w10 + c01[0] * w01 + c11[0] * w11,
            c00[1] * w00 + c10[1] * w10 + c01[1] * w01 + c11[1] * w11,
            c00[2] * w00 + c10[2] * w10 + c01[2] * w01 + c11[2] * w11,
            c00[3] * w00 + c10[3] * w10 + c01[3] * w01 + c11[3] * w11,
        ]
    }
}

fn read_ctex_image(path: &GString, target_min_dim: usize) -> Option<Gd<Image>> {
    if path.is_empty() {
        return None;
    }
    let mut file = FileAccess::open(path, ModeFlags::READ)?;
    let total_len = file.get_length();
    if total_len < 52 {
        return None;
    }
    let header_bytes = file.get_buffer(52);
    let hdr = header_bytes.as_slice();
    if hdr.len() < 52 || &hdr[0..4] != GST2_MAGIC {
        return None;
    }
    let version = read_u32_le(hdr, 4)?;
    if version != GST2_VERSION {
        return None;
    }
    let data_format = read_u32_le(hdr, 36)?;
    let base_w = read_u16_le(hdr, 40)? as usize;
    let base_h = read_u16_le(hdr, 42)? as usize;
    let mip_count = read_u32_le(hdr, 44)? as usize;
    let img_fmt_ord = read_u32_le(hdr, 48)? as i32;
    if base_w == 0 || base_h == 0 || mip_count > 16 {
        return None;
    }

    if data_format == DATA_FORMAT_IMAGE {
        let fmt = Format::from_ord(img_fmt_ord);
        if fmt == Format::MAX {
            return None;
        }
        let mut target_offset = 52u64;
        let mut target_w = base_w;
        let mut target_h = base_h;
        let mut target_size = format_mip_bytes(fmt, base_w, base_h)?;
        let mut cursor = 52u64;
        for mip in 0..=mip_count {
            let mw = (base_w >> mip).max(1);
            let mh = (base_h >> mip).max(1);
            let sz = format_mip_bytes(fmt, mw, mh)?;
            if cursor + (sz as u64) > total_len {
                break;
            }
            if mip == 0
                || mw.max(mh) >= target_min_dim
                || (target_w.max(target_h) > target_min_dim * 4 && mw.max(mh) >= 4)
            {
                target_offset = cursor;
                target_w = mw;
                target_h = mh;
                target_size = sz;
            }
            cursor += sz as u64;
        }
        if target_size > 16 * 1024 * 1024 {
            return None;
        }
        file.seek(target_offset);
        let mip_data = file.get_buffer(target_size as i64);
        if mip_data.len() != target_size {
            return None;
        }
        return Image::create_from_data(target_w as i32, target_h as i32, false, fmt, &mip_data);
    }

    if data_format == DATA_FORMAT_PNG || data_format == DATA_FORMAT_WEBP {
        let mut target_offset = 56u64;
        let mut target_len = 0u32;
        let mut cursor = 52u64;
        for mip in 0..=mip_count {
            if cursor + 4 > total_len {
                break;
            }
            file.seek(cursor);
            let len_buf = file.get_buffer(4);
            let payload_len = read_u32_le(len_buf.as_slice(), 0)?;
            let payload_start = cursor + 4;
            if payload_start + (payload_len as u64) > total_len {
                break;
            }
            let mw = (base_w >> mip).max(1);
            let mh = (base_h >> mip).max(1);
            if mip == 0 || mw.max(mh) >= target_min_dim {
                target_offset = payload_start;
                target_len = payload_len;
            }
            cursor = payload_start + (payload_len as u64);
        }
        if target_len == 0 || target_len > 16 * 1024 * 1024 {
            return None;
        }
        file.seek(target_offset);
        let payload = file.get_buffer(target_len as i64);
        if payload.len() != target_len as usize {
            return None;
        }
        let mut img = Image::new_gd();
        let err = if data_format == DATA_FORMAT_PNG {
            img.load_png_from_buffer(&payload)
        } else {
            img.load_webp_from_buffer(&payload)
        };
        if err != godot::global::Error::OK {
            return None;
        }
        return Some(img);
    }

    None
}

// Reads a Godot 4 .ctex (GST2 v1) directly via FileAccess on CPU, avoiding
// CompressedTexture2D::get_image() which invokes RenderingServer::texture_2d_get()
// and stalls the main thread when a dedicated render thread is active.
fn sample_ctex_file(path: &GString) -> Option<TextureSample> {
    read_ctex_image(path, MAX_GRID).and_then(TextureSample::from_image)
}

fn sample_ctex_detail(path: &GString) -> Option<DetailTexture> {
    read_ctex_image(path, MAX_DETAIL_DIM).and_then(DetailTexture::from_image)
}

struct TextureEntry {
    tex_id: InstanceId,
    dirty: Rc<Cell<bool>>,
    callback: Callable,
    sample: Option<TextureSample>,
    revision: u64,
    last_used: u64,
}

impl TextureEntry {
    fn new(texture: &Gd<Texture2D>, sample: Option<TextureSample>, revision: u64, tick: u64) -> Self {
        let tex_id = texture.instance_id();
        let dirty = Rc::new(Cell::new(false));
        let flag = dirty.clone();
        let callback = Callable::from_fn("rt_texture_changed", move |_| flag.set(true));
        Signal::from_object_signal(texture, "changed").connect(&callback);
        Self {
            tex_id,
            dirty,
            callback,
            sample,
            revision,
            last_used: tick,
        }
    }

    fn is_alive(&self) -> bool {
        Gd::<Texture2D>::try_from_instance_id(self.tex_id).is_ok()
    }
}

impl Drop for TextureEntry {
    fn drop(&mut self) {
        if let Ok(tex) = Gd::<Texture2D>::try_from_instance_id(self.tex_id) {
            let sig = Signal::from_object_signal(&tex, "changed");
            if sig.is_connected(&self.callback) {
                sig.disconnect(&self.callback);
            }
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct MetallicCacheKey {
    albedo_bits: [u32; 3],
    albedo_tex: Option<(i64, u64)>,
    metallic_bits: u32,
    metallic_tex: Option<(i64, u64)>,
    metallic_channel: i32,
    roughness_bits: u32,
    roughness_tex: Option<(i64, u64)>,
    roughness_channel: i32,
}

#[derive(Clone, Copy)]
struct MetallicCacheEntry {
    f0: [f32; 3],
    metallic: f32,
    last_used: u64,
}

enum EnsureResult {
    Ready(i64, u64),
    Deferred,
}

struct DetailTextureEntry {
    tex_id: InstanceId,
    dirty: Rc<Cell<bool>>,
    callback: Callable,
    detail: Option<DetailTexture>,
    revision: u64,
    last_used: u64,
}

impl DetailTextureEntry {
    fn new(texture: &Gd<Texture2D>, detail: Option<DetailTexture>, revision: u64, tick: u64) -> Self {
        let tex_id = texture.instance_id();
        let dirty = Rc::new(Cell::new(false));
        let flag = dirty.clone();
        let callback = Callable::from_fn("rt_detail_texture_changed", move |_| flag.set(true));
        Signal::from_object_signal(texture, "changed").connect(&callback);
        Self {
            tex_id,
            dirty,
            callback,
            detail,
            revision,
            last_used: tick,
        }
    }

    fn is_alive(&self) -> bool {
        Gd::<Texture2D>::try_from_instance_id(self.tex_id).is_ok()
    }
}

impl Drop for DetailTextureEntry {
    fn drop(&mut self) {
        if let Ok(tex) = Gd::<Texture2D>::try_from_instance_id(self.tex_id) {
            let sig = Signal::from_object_signal(&tex, "changed");
            if sig.is_connected(&self.callback) {
                sig.disconnect(&self.callback);
            }
        }
    }
}

#[derive(Default)]
pub(crate) struct TextureCache {
    entries: HashMap<i64, TextureEntry>,
    detail_entries: HashMap<i64, DetailTextureEntry>,
    metallic_cache: HashMap<MetallicCacheKey, MetallicCacheEntry>,
    use_tick: u64,
    next_revision: u64,
    frame_image_readbacks: usize,
    enforce_frame_budget: bool,
}

fn quantize_f32_bits(v: f32) -> u32 {
    if !v.is_finite() {
        return 0;
    }
    let clean = if v == 0.0 { 0.0 } else { v };
    clean.to_bits()
}

impl TextureCache {
    pub fn clear(&mut self) {
        self.entries.clear();
        self.detail_entries.clear();
        self.metallic_cache.clear();
        self.frame_image_readbacks = 0;
        self.enforce_frame_budget = false;
    }

    pub fn begin_frame(&mut self) {
        self.frame_image_readbacks = 0;
        self.enforce_frame_budget = true;
    }

    pub fn end_frame(&mut self) {
        self.enforce_frame_budget = false;
        self.entries.retain(|_, e| e.is_alive());
        self.detail_entries.retain(|_, e| e.is_alive());
    }

    fn next_tick(&mut self) -> u64 {
        self.use_tick = self.use_tick.wrapping_add(1);
        self.use_tick
    }

    fn evict_texture_if_full(&mut self) {
        if self.entries.len() < MAX_TEXTURE_CACHE {
            return;
        }
        self.entries.retain(|_, e| e.is_alive());
        if self.entries.len() >= MAX_TEXTURE_CACHE {
            if let Some(oldest_key) = self
                .entries
                .iter()
                .min_by_key(|(_, e)| e.last_used)
                .map(|(k, _)| *k)
            {
                self.entries.remove(&oldest_key);
            }
        }
    }

    fn evict_metallic_if_full(&mut self) {
        if self.metallic_cache.len() < MAX_METALLIC_CACHE {
            return;
        }
        if let Some(oldest_key) = self
            .metallic_cache
            .iter()
            .min_by_key(|(_, e)| e.last_used)
            .map(|(k, _)| *k)
        {
            self.metallic_cache.remove(&oldest_key);
        }
    }

    /// Reads texture pixels into a bounded 16x16 grid.
    /// Returns `Err(())` only when an ImageTexture readback was deferred by the per-frame budget.
    fn extract_texture(&mut self, texture: &Gd<Texture2D>) -> Result<Option<TextureSample>, ()> {
        if let Ok(ctex) = texture.clone().try_cast::<CompressedTexture2D>() {
            let load_path = ctex.get_load_path();
            return Ok(sample_ctex_file(&load_path));
        }
        if let Ok(img_tex) = texture.clone().try_cast::<ImageTexture>() {
            let w = img_tex.get_width();
            let h = img_tex.get_height();
            if w <= 0
                || h <= 0
                || w > MAX_IMAGE_TEXTURE_READBACK_DIM
                || h > MAX_IMAGE_TEXTURE_READBACK_DIM
                || (w as i64) * (h as i64) > MAX_IMAGE_TEXTURE_READBACK_PIXELS
            {
                // Skip GPU readback for large ImageTextures; cache None so we don't recheck.
                return Ok(None);
            }
            if self.enforce_frame_budget
                && self.frame_image_readbacks >= MAX_IMAGE_TEXTURE_READBACKS_PER_FRAME
            {
                return Err(());
            }
            self.frame_image_readbacks += 1;
            return Ok(img_tex.get_image().and_then(TextureSample::from_image));
        }
        Ok(None)
    }

    fn ensure_sampled(&mut self, texture: &Gd<Texture2D>) -> EnsureResult {
        let id = texture.instance_id().to_i64();
        let tick = self.next_tick();

        let needs_extract = match self.entries.get_mut(&id) {
            Some(entry) => {
                entry.last_used = tick;
                if !entry.dirty.get() {
                    return EnsureResult::Ready(id, entry.revision);
                }
                true
            }
            None => true,
        };

        if needs_extract {
            let sample = match self.extract_texture(texture) {
                Ok(s) => s,
                Err(()) => return EnsureResult::Deferred,
            };
            self.next_revision = self.next_revision.wrapping_add(1);
            let rev = self.next_revision;
            if let Some(entry) = self.entries.get_mut(&id) {
                entry.sample = sample;
                entry.revision = rev;
                entry.dirty.set(false);
                entry.last_used = tick;
                return EnsureResult::Ready(id, rev);
            }
            self.evict_texture_if_full();
            self.entries
                .insert(id, TextureEntry::new(texture, sample, rev, tick));
            return EnsureResult::Ready(id, rev);
        }
        EnsureResult::Deferred
    }

    fn evict_detail_if_full(&mut self) {
        if self.detail_entries.len() < MAX_DETAIL_TEXTURE_CACHE {
            return;
        }
        self.detail_entries.retain(|_, e| e.is_alive());
        if self.detail_entries.len() >= MAX_DETAIL_TEXTURE_CACHE {
            if let Some(oldest_key) = self
                .detail_entries
                .iter()
                .min_by_key(|(_, e)| e.last_used)
                .map(|(k, _)| *k)
            {
                self.detail_entries.remove(&oldest_key);
            }
        }
    }

    fn extract_detail_texture(
        &mut self,
        texture: &Gd<Texture2D>,
    ) -> Result<Option<DetailTexture>, ()> {
        if let Ok(ctex) = texture.clone().try_cast::<CompressedTexture2D>() {
            let load_path = ctex.get_load_path();
            return Ok(sample_ctex_detail(&load_path));
        }
        if let Ok(img_tex) = texture.clone().try_cast::<ImageTexture>() {
            let w = img_tex.get_width();
            let h = img_tex.get_height();
            if w <= 0
                || h <= 0
                || w > MAX_IMAGE_TEXTURE_READBACK_DIM
                || h > MAX_IMAGE_TEXTURE_READBACK_DIM
                || (w as i64) * (h as i64) > MAX_IMAGE_TEXTURE_READBACK_PIXELS
            {
                return Ok(None);
            }
            if self.enforce_frame_budget
                && self.frame_image_readbacks >= MAX_IMAGE_TEXTURE_READBACKS_PER_FRAME
            {
                return Err(());
            }
            self.frame_image_readbacks += 1;
            return Ok(img_tex.get_image().and_then(DetailTexture::from_image));
        }
        Ok(None)
    }

    /// Ensures a bounded <=256x256 CPU mip is cached for per-vertex UV lookup.
    /// Returns `(Some((tex_id, revision)), deferred)`.
    pub fn ensure_detail(&mut self, texture: &Gd<Texture2D>) -> (Option<(i64, u64)>, bool) {
        let id = texture.instance_id().to_i64();
        let tick = self.next_tick();
        let needs_extract = match self.detail_entries.get_mut(&id) {
            Some(entry) => {
                entry.last_used = tick;
                if !entry.dirty.get() {
                    return (Some((id, entry.revision)), false);
                }
                true
            }
            None => true,
        };
        if needs_extract {
            let detail = match self.extract_detail_texture(texture) {
                Ok(d) => d,
                Err(()) => return (None, true),
            };
            self.next_revision = self.next_revision.wrapping_add(1);
            let rev = self.next_revision;
            if let Some(entry) = self.detail_entries.get_mut(&id) {
                entry.detail = detail;
                entry.revision = rev;
                entry.dirty.set(false);
                entry.last_used = tick;
                return (Some((id, rev)), false);
            }
            self.evict_detail_if_full();
            self.detail_entries
                .insert(id, DetailTextureEntry::new(texture, detail, rev, tick));
            return (Some((id, rev)), false);
        }
        (None, true)
    }

    pub fn get_detail(&self, id: i64) -> Option<&DetailTexture> {
        self.detail_entries.get(&id).and_then(|e| e.detail.as_ref())
    }

    pub fn sample(&mut self, texture: &Gd<Texture2D>) -> Option<&TextureSample> {
        let EnsureResult::Ready(id, _) = self.ensure_sampled(texture) else {
            return None;
        };
        self.entries.get(&id).and_then(|e| e.sample.as_ref())
    }

    pub fn mean_linear_rgb(&mut self, texture: &Gd<Texture2D>) -> Option<[f32; 3]> {
        self.sample(texture).map(|s| s.mean_linear)
    }

    /// Evaluates effective `(f0_linear_rgb, metallic)` for a metallic BaseMaterial3D.
    /// Results are cached by exact scalar values + `(texture_id, texture_revision)` with
    /// single-entry LRU eviction so unchanged materials execute in O(1) with zero texture
    /// cloning or 16x16 loops, while any property or texture edit invalidates immediately.
    #[allow(clippy::too_many_arguments)]
    pub fn metallic_surface_params(
        &mut self,
        albedo_color_linear: [f32; 3],
        albedo_tex: Option<&Gd<Texture2D>>,
        metallic_scalar: f32,
        metallic_tex: Option<&Gd<Texture2D>>,
        metallic_channel: TextureChannel,
        roughness_scalar: f32,
        roughness_tex: Option<&Gd<Texture2D>>,
        roughness_channel: TextureChannel,
    ) -> ([f32; 3], f32) {
        let mut any_deferred = false;
        let mut resolve_tex = |tex: Option<&Gd<Texture2D>>| -> Option<(i64, u64)> {
            let t = tex?;
            match self.ensure_sampled(t) {
                EnsureResult::Ready(id, rev) => Some((id, rev)),
                EnsureResult::Deferred => {
                    any_deferred = true;
                    None
                }
            }
        };
        let alb_key = resolve_tex(albedo_tex);
        let met_key = resolve_tex(metallic_tex);
        let rgh_key = resolve_tex(roughness_tex);

        let m_scale = metallic_scalar.clamp(0.0, 1.0);
        let r_scale = roughness_scalar.clamp(0.0, 1.0);

        let cache_key = MetallicCacheKey {
            albedo_bits: [
                quantize_f32_bits(albedo_color_linear[0]),
                quantize_f32_bits(albedo_color_linear[1]),
                quantize_f32_bits(albedo_color_linear[2]),
            ],
            albedo_tex: alb_key,
            metallic_bits: quantize_f32_bits(m_scale),
            metallic_tex: met_key,
            metallic_channel: metallic_channel.ord(),
            roughness_bits: quantize_f32_bits(r_scale),
            roughness_tex: rgh_key,
            roughness_channel: roughness_channel.ord(),
        };

        if !any_deferred {
            let tick = self.next_tick();
            if let Some(hit) = self.metallic_cache.get_mut(&cache_key) {
                hit.last_used = tick;
                return (hit.f0, hit.metallic);
            }
        }

        // Borrow cached TextureSamples simultaneously with zero heap cloning.
        let alb_sample = alb_key
            .and_then(|(id, _)| self.entries.get(&id))
            .and_then(|e| e.sample.as_ref());
        let met_sample = met_key
            .and_then(|(id, _)| self.entries.get(&id))
            .and_then(|e| e.sample.as_ref());
        let rgh_sample = rgh_key
            .and_then(|(id, _)| self.entries.get(&id))
            .and_then(|e| e.sample.as_ref());

        let result = if let Some(met_s) = met_sample {
            let gw = met_s.grid_w;
            let gh = met_s.grid_h;
            let mut w_sum = 0.0_f64;
            let mut met_w_sum = 0.0_f64;
            let mut met_acc = 0.0_f64;
            let mut lin_acc = [0.0_f64; 3];
            let mut all_met = 0.0_f64;
            let mut all_lin = [0.0_f64; 3];
            let mut count = 0usize;

            for y in 0..gh {
                let v = (y as f32 + 0.5) / (gh as f32);
                for x in 0..gw {
                    let u = (x as f32 + 0.5) / (gw as f32);
                    let m = (extract_channel(met_s.grid[y * gw + x], metallic_channel) * m_scale)
                        .clamp(0.0, 1.0);
                    let r = rgh_sample
                        .map(|rs| {
                            (extract_channel(rs.sample_uv(u, v), roughness_channel) * r_scale)
                                .clamp(0.0, 1.0)
                        })
                        .unwrap_or(r_scale);
                    let lin = if let Some(a) = alb_sample {
                        let srgb = a.sample_uv(u, v);
                        let c = Color::from_rgb(srgb[0], srgb[1], srgb[2]).srgb_to_linear();
                        [
                            (albedo_color_linear[0] * c.r.max(0.0)).clamp(0.0, 1.0),
                            (albedo_color_linear[1] * c.g.max(0.0)).clamp(0.0, 1.0),
                            (albedo_color_linear[2] * c.b.max(0.0)).clamp(0.0, 1.0),
                        ]
                    } else {
                        [
                            albedo_color_linear[0].clamp(0.0, 1.0),
                            albedo_color_linear[1].clamp(0.0, 1.0),
                            albedo_color_linear[2].clamp(0.0, 1.0),
                        ]
                    };

                    all_met += m as f64;
                    all_lin[0] += lin[0] as f64;
                    all_lin[1] += lin[1] as f64;
                    all_lin[2] += lin[2] as f64;
                    count += 1;

                    // Focus on bare reflective metal texels (roughness < 0.55) so matte oxidized
                    // seams/patina pockets (already culled per-pixel by normal_roughness) do not
                    // dilute the bare metal's F0 tint or metallicity.
                    let smooth_w = if r < 0.55 { (1.0 - r).max(0.05) as f64 } else { 0.0 };
                    met_acc += (m as f64) * smooth_w;
                    met_w_sum += smooth_w;

                    let color_w = (m as f64) * smooth_w;
                    lin_acc[0] += (lin[0] as f64) * color_w;
                    lin_acc[1] += (lin[1] as f64) * color_w;
                    lin_acc[2] += (lin[2] as f64) * color_w;
                    w_sum += color_w;
                }
            }

            if count == 0 {
                (albedo_color_linear, 0.0)
            } else {
                let eff_metallic = if met_w_sum > 1e-6 {
                    (met_acc / met_w_sum) as f32
                } else {
                    (all_met / count as f64) as f32
                };
                let eff_f0 = if w_sum > 1e-6 {
                    [
                        (lin_acc[0] / w_sum) as f32,
                        (lin_acc[1] / w_sum) as f32,
                        (lin_acc[2] / w_sum) as f32,
                    ]
                } else {
                    let inv = 1.0 / count as f64;
                    [
                        (all_lin[0] * inv) as f32,
                        (all_lin[1] * inv) as f32,
                        (all_lin[2] * inv) as f32,
                    ]
                };
                (
                    [
                        eff_f0[0].clamp(0.0, 1.0),
                        eff_f0[1].clamp(0.0, 1.0),
                        eff_f0[2].clamp(0.0, 1.0),
                    ],
                    eff_metallic.clamp(0.0, 1.0),
                )
            }
        } else {
            let alb_lin = if let Some(a) = alb_sample {
                [
                    (albedo_color_linear[0] * a.mean_linear[0]).clamp(0.0, 1.0),
                    (albedo_color_linear[1] * a.mean_linear[1]).clamp(0.0, 1.0),
                    (albedo_color_linear[2] * a.mean_linear[2]).clamp(0.0, 1.0),
                ]
            } else {
                [
                    albedo_color_linear[0].clamp(0.0, 1.0),
                    albedo_color_linear[1].clamp(0.0, 1.0),
                    albedo_color_linear[2].clamp(0.0, 1.0),
                ]
            };
            (alb_lin, m_scale)
        };

        if !any_deferred {
            let tick = self.next_tick();
            self.evict_metallic_if_full();
            self.metallic_cache.insert(
                cache_key,
                MetallicCacheEntry {
                    f0: result.0,
                    metallic: result.1,
                    last_used: tick,
                },
            );
        }

        result
    }
}
