#[repr(C)]
pub struct Vec2 {
    pub x: f64,
    pub y: f64,
}

#[no_mangle]
pub extern "C" fn rust_demo_add(a: i32, b: i32) -> i32 {
    a.wrapping_add(b)
}

#[no_mangle]
pub extern "C" fn rust_demo_dot(a: *const Vec2, b: *const Vec2) -> f64 {
    if a.is_null() || b.is_null() {
        return 0.0;
    }
    let a = unsafe { &*a };
    let b = unsafe { &*b };
    a.x * b.x + a.y * b.y
}

#[no_mangle]
pub extern "C" fn rust_demo_fnv1a(ptr: *const u8, len: i32) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    if ptr.is_null() || len <= 0 {
        return hash;
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr, len as usize) };
    for &byte in bytes {
        hash ^= byte as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}
