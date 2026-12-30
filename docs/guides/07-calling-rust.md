# Calling a Rust crate

Build a Rust crate as a C-ABI shared library (`cdylib`) and call it from Haxeon through a handwritten `.hxi` interface—no C
header or Clang import required. You need `cargo` on `PATH`.

The finished project is in [examples/07-calling-rust/rust-demo](examples/07-calling-rust/rust-demo/).

## Configure Cargo

Set `crate-type = ["cdylib"]` in `native/Cargo.toml` so Cargo builds a shared library:

```toml
[package]
name = "rust_demo"
version = "0.1.0"
edition = "2021"

[lib]
name = "rust_demo"
crate-type = ["cdylib"]
```

## Export a C ABI from Rust

Mark shared structs with `#[repr(C)]` and exported functions with `#[no_mangle] pub extern "C" fn` in
`native/src/lib.rs`:

```rust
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
```

## Describe the interface in `.hxi`

Create `ffi/rust_demo.hxi` to declare the struct layout and exported symbols. Use `@symbol("...")` to map clean Haxe
names to the exported Rust symbol names, and `@in_array("len")` so a `Bytes` argument supplies both the pointer and its
length:

```hxi
interface RustDemo @target("portable") @library("rust_demo") {
	struct Vec2 {
		x: f64;
		y: f64;
	}

	extern fn add(a: i32, b: i32) -> i32 @symbol("rust_demo_add");
	extern fn dot(a: ptr<const<Vec2>>, b: ptr<const<Vec2>>) -> f64 @symbol("rust_demo_dot");
	extern fn fnv1a(ptr: ptr<const<u8>> @in_array("len"), len: u32) -> u64 @symbol("rust_demo_fnv1a");
}
```

`@target("portable")` lets the same interface compile for both 32-bit and 64-bit targets.

## Wire it into `haxeon.toml`

Point `[native].cargo` at `native/Cargo.toml` and list the `.hxi` file under `[ffi].interfaces`:

```toml
[native]
cargo = { manifest = "native/Cargo.toml", library = "rust_demo" }

[ffi]
interfaces = ["ffi/rust_demo.hxi"]
```

## Call the crate

Import `RustDemo` and `Vec2` in `src/Main.hx` and call them like ordinary Haxe code:

```haxe
import RustDemo;
import RustDemo.Vec2;
import std.bytes.Bytes;

function main() {
	println('add(19, 23) = ${RustDemo.add(19, 23)}');

	var a = Vec2();
	a.x = 3.0;
	a.y = 4.0;
	var b = Vec2();
	b.x = 2.0;
	b.y = -1.0;
	println('dot((3, 4), (2, -1)) = ${RustDemo.dot(a, b)}');

	var payload = Bytes.ofString("hello from haxeon");
	var hash = RustDemo.fnv1a(payload);
	println('fnv1a("hello from haxeon") = $hash');
}
```

Run `haxeon run`. Haxeon invokes `cargo build` (passing `--release` for release builds), copies the shared library
(`librust_demo.so`, `librust_demo.dylib`, or `rust_demo.dll`) into place, and prints:

```text title="Output"
add(19, 23) = 42
dot((3, 4), (2, -1)) = 2
fnv1a("hello from haxeon") = 1818943992655426218
```

## Next

- [Calling a C or C++ library](04-calling-c-and-cpp.md): import C and C++ headers directly with Clang and CMake.
- [C_HEADER_FFI.md](../reference/C_HEADER_FFI.md): HXI syntax, annotations, and buffer/callback rules.
- [MANIFEST.md](../reference/MANIFEST.md): the `[native]` and `[ffi]` manifest sections.
