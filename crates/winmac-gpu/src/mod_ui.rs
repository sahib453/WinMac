//! Versioned native mod draw/input ABI. No UI toolkit or platform objects cross it.

use std::collections::BTreeSet;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Input {
    pub size: u32,
    pub flags: u32,
    pub width: f32,
    pub height: f32,
    pub dt: f32,
    pub mouse_x: f32,
    pub mouse_y: f32,
    pub wheel_x: f32,
    pub wheel_y: f32,
    pub pad_buttons: u32,
    pub left_x: f32,
    pub left_y: f32,
    pub right_x: f32,
    pub right_y: f32,
    pub left_trigger: f32,
    pub right_trigger: f32,
    pub mouse_buttons: u32,
    pub text_count: u32,
    pub keys: [u8; 256],
    pub text: [u32; 32],
}

impl Default for Input {
    fn default() -> Self {
        Self {
            size: size_of::<Self>() as u32,
            flags: 0,
            width: 0.,
            height: 0.,
            dt: 0.016,
            mouse_x: -1.,
            mouse_y: -1.,
            wheel_x: 0.,
            wheel_y: 0.,
            pad_buttons: 0,
            left_x: 0.,
            left_y: 0.,
            right_x: 0.,
            right_y: 0.,
            left_trigger: 0.,
            right_trigger: 0.,
            mouse_buttons: 0,
            text_count: 0,
            keys: [0; 256],
            text: [0; 32],
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Vertex {
    pub x: f32,
    pub y: f32,
    pub u: f32,
    pub v: f32,
    pub color: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Command {
    pub clip: [f32; 4],
    pub count: u32,
    pub index_offset: u32,
    pub vertex_offset: u32,
    pub texture: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Texture {
    pub id: u32,
    pub width: u32,
    pub height: u32,
    pub destroy: u32,
    pub pixels: *const u8,
}

#[repr(C)]
pub struct Frame {
    pub size: u32,
    pub flags: u32,
    pub vertex_count: u32,
    pub index_count: u32,
    pub command_count: u32,
    pub texture_count: u32,
    pub vertices: *const Vertex,
    pub indices: *const u32,
    pub commands: *const Command,
    pub textures: *const Texture,
    pub error: [u8; 160],
}

impl Default for Frame {
    fn default() -> Self {
        Self {
            size: size_of::<Self>() as u32,
            flags: 0,
            vertex_count: 0,
            index_count: 0,
            command_count: 0,
            texture_count: 0,
            vertices: std::ptr::null(),
            indices: std::ptr::null(),
            commands: std::ptr::null(),
            textures: std::ptr::null(),
            error: [0; 160],
        }
    }
}

pub const OPEN: u32 = 1;
pub const CAPTURE: u32 = 2;
pub const UNCHANGED: u32 = 8;
pub const SUSPENDED: u32 = 2;

pub type Callback = unsafe extern "system" fn(*const Input, *mut Frame) -> i32;

/// Optional, selective input ownership. Axes: LX/LY=1, RX/RY=2, LT=4, RT=8.
/// Pad buttons use Input's XInput bits; mouse buttons use Input's five bits.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Capture {
    pub size: u32,
    pub flags: u32,
    pub pad_buttons: u32,
    pub pad_axes: u32,
    pub mouse_buttons: u32,
    pub mouse_motion: u32,
    pub keys: [u8; 256],
}
impl Default for Capture {
    fn default() -> Self {
        Self {
            size: size_of::<Self>() as u32,
            flags: 0,
            pad_buttons: 0,
            pad_axes: 0,
            mouse_buttons: 0,
            mouse_motion: 0,
            keys: [0; 256],
        }
    }
}
pub type CaptureCallback = unsafe extern "system" fn(*const Input, *mut Capture) -> i32;

impl Capture {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.size != size_of::<Self>() as u32
            || self.flags & !1 != 0
            || self.pad_buttons & !0xffff != 0
            || self.pad_axes & !15 != 0
            || self.mouse_buttons & !31 != 0
            || self.mouse_motion > 1
            || self.keys.iter().any(|&key| key > 1)
        {
            return Err("unsupported selective native UI capture ABI");
        }
        Ok(())
    }
}

// The caller's unsafe contract guarantees readable, live plugin buffers.
unsafe fn buffer<'a, T>(p: *const T, count: u32, max: u32) -> Result<&'a [T], &'static str> {
    if count > max || (count != 0 && (p.is_null() || !p.is_aligned())) {
        return Err("invalid native UI buffer bounds or alignment");
    }
    if count == 0 {
        return Ok(&[]);
    }
    // SAFETY: bounds and alignment are checked above; the caller guarantees readable storage.
    Ok(unsafe { std::slice::from_raw_parts(p, count as usize) })
}

/// Checks draw ranges and texture lifecycle before handing buffers to Metal.
#[derive(Default)]
pub struct Validator {
    textures: BTreeSet<u32>,
}

impl Validator {
    /// # Safety
    /// All non-null buffers must remain readable for their declared counts until
    /// validation and synchronous submission finish. Callbacks must be serialized.
    pub unsafe fn validate(&mut self, frame: &Frame) -> Result<(), &'static str> {
        if frame.size != size_of::<Frame>() as u32 || frame.flags & !15 != 0 {
            return Err("unsupported native UI frame ABI");
        }
        // SAFETY: the caller guarantees each plugin buffer's lifetime and readability.
        let (vertices, indices, commands, textures) = unsafe {
            (
                buffer(frame.vertices, frame.vertex_count, 1_000_000)?,
                buffer(frame.indices, frame.index_count, 3_000_000)?,
                buffer(frame.commands, frame.command_count, 16_384)?,
                buffer(frame.textures, frame.texture_count, 64)?,
            )
        };
        if frame.flags & UNCHANGED != 0
            && (!vertices.is_empty()
                || !indices.is_empty()
                || !commands.is_empty()
                || !textures.is_empty())
        {
            return Err("unchanged native UI frame contains new buffers");
        }
        let mut known = self.textures.clone();
        let mut bytes = 0u64;
        for t in textures {
            if t.id == 0 || t.destroy > 1 {
                return Err("invalid native UI texture ID or operation");
            }
            if t.destroy == 1 {
                if !known.remove(&t.id) {
                    return Err("destroying unknown native UI texture");
                }
            } else {
                bytes += u64::from(t.width) * u64::from(t.height) * 4;
                if t.width == 0
                    || t.height == 0
                    || t.width > 4096
                    || t.height > 4096
                    || t.pixels.is_null()
                    || bytes > 64 * 1024 * 1024
                {
                    return Err("invalid native UI texture dimensions or upload budget");
                }
                known.insert(t.id);
            }
        }
        if known.len() > 16 {
            return Err("native UI live texture limit exceeded");
        }
        if vertices.iter().any(|v| {
            [v.x, v.y, v.u, v.v]
                .iter()
                .any(|f| !f.is_finite() || f.abs() > 1e6)
        }) {
            return Err("nonfinite or out-of-range native UI vertex");
        }
        let mut total = 0u64;
        for c in commands {
            total += u64::from(c.count);
            let end = u64::from(c.index_offset) + u64::from(c.count);
            if c.count % 3 != 0
                || end > indices.len() as u64
                || total > 3_000_000
                || !known.contains(&c.texture)
                || c.clip.iter().any(|f| !f.is_finite())
            {
                return Err("invalid native UI command or texture");
            }
            if indices[c.index_offset as usize..end as usize]
                .iter()
                .any(|&i| u64::from(i) + u64::from(c.vertex_offset) >= vertices.len() as u64)
            {
                return Err("native UI vertex index out of bounds");
            }
        }
        self.textures = known;
        Ok(())
    }
}

#[repr(C)]
#[cfg(windows)]
pub(crate) struct Args {
    pub op: u64,
    pub input: u64,
    pub frame: u64,
    pub capture: u64,
    pub ok: u64,
    pub error: [u8; 160],
}

#[cfg(windows)]
fn call(args: &mut Args) -> Result<bool, String> {
    let Some(metal) = crate::metal::made() else {
        return Ok(false);
    };
    metal.mod_ui(args);
    if args.ok == 0 {
        let end = args
            .error
            .iter()
            .position(|&b| b == 0)
            .unwrap_or(args.error.len());
        return Err(format!(
            "native Metal UI: {}",
            String::from_utf8_lossy(&args.error[..end])
        ));
    }
    Ok(true)
}

/// Polls the actual Metal window, separately from gameplay's captured mouse.
pub fn poll(input: &mut Input, capture: bool) -> Result<bool, String> {
    #[cfg(windows)]
    {
        call(&mut Args {
            op: 0,
            input: input as *mut Input as u64,
            frame: 0,
            capture: u64::from(capture),
            ok: 0,
            error: [0; 160],
        })
    }
    #[cfg(not(windows))]
    {
        let _ = (input, capture);
        Ok(false)
    }
}

/// # Safety
/// The frame must be validated and every buffer must remain live until return.
pub unsafe fn submit(input: &Input, frame: &Frame, cursor: bool) -> Result<bool, String> {
    #[cfg(windows)]
    {
        call(&mut Args {
            op: 1,
            input: input as *const Input as u64,
            frame: frame as *const Frame as u64,
            capture: u64::from(cursor),
            ok: 0,
            error: [0; 160],
        })
    }
    #[cfg(not(windows))]
    {
        let _ = (input, frame, cursor);
        Ok(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_capture_rejects_malformed_masks() {
        let mut mask = Capture::default();
        assert_eq!(size_of::<Capture>(), 280);
        mask.keys[65] = 2;
        assert!(mask.validate().is_err());
        mask.keys[65] = 1;
        mask.pad_axes = 16;
        assert!(mask.validate().is_err());
        mask.pad_axes = 15;
        assert!(mask.validate().is_ok());
    }
    #[test]
    fn matches_plugin_and_unix_layouts() {
        assert_eq!(size_of::<Input>(), 456);
        assert_eq!(std::mem::offset_of!(Input, keys), 72);
        assert_eq!(std::mem::offset_of!(Input, text), 328);
        assert_eq!(size_of::<Vertex>(), 20);
        assert_eq!(size_of::<Command>(), 32);
        assert_eq!(size_of::<Texture>(), 24);
        assert_eq!(size_of::<Frame>(), 216);
        assert_eq!(std::mem::offset_of!(Frame, error), 56);
    }

    #[test]
    fn checks_ranges_finite_vertices_and_texture_lifetime() {
        let mut validator = Validator::default();
        let mut vertices = [Vertex {
            x: 0.,
            y: 0.,
            u: 0.,
            v: 0.,
            color: u32::MAX,
        }; 3];
        let mut indices = [0, 1, 2];
        let pixels = [255u8; 4];
        let texture = Texture {
            id: 1,
            width: 1,
            height: 1,
            destroy: 0,
            pixels: pixels.as_ptr(),
        };
        let command = Command {
            clip: [0., 0., 100., 100.],
            count: 3,
            index_offset: 0,
            vertex_offset: 0,
            texture: 1,
        };
        let mut frame = Frame {
            flags: OPEN,
            vertex_count: 3,
            index_count: 3,
            command_count: 1,
            texture_count: 1,
            vertices: vertices.as_ptr(),
            indices: indices.as_ptr(),
            commands: &command,
            textures: &texture,
            ..Frame::default()
        };
        unsafe {
            validator.validate(&frame).unwrap();
        }
        frame.texture_count = 0;
        unsafe {
            validator.validate(&frame).unwrap();
        }
        indices[2] = 3;
        frame.indices = indices.as_ptr();
        assert!(unsafe { validator.validate(&frame) }.is_err());
        indices[2] = 2;
        vertices[0].x = f32::NAN;
        frame.indices = indices.as_ptr();
        frame.vertices = vertices.as_ptr();
        assert!(unsafe { validator.validate(&frame) }.is_err());
        vertices[0].x = 0.;
        frame.vertices = vertices.as_ptr();
        let destroy = Texture {
            destroy: 1,
            ..texture
        };
        frame.textures = &destroy;
        frame.texture_count = 1;
        assert!(unsafe { validator.validate(&frame) }.is_err());
        frame.command_count = 0;
        unsafe {
            validator.validate(&frame).unwrap();
        }
        frame.command_count = 1;
        frame.texture_count = 0;
        assert!(unsafe { validator.validate(&frame) }.is_err());
        frame.vertex_count = 1_000_001;
        assert!(unsafe { validator.validate(&frame) }.is_err());
    }
}
