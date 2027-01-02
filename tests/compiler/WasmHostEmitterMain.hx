import compiler.backend.wasm.WasmHostEmitter;
import platform.HostFiles;
import std.bytes.Bytes;

/**
 * Keeps `stdlib/runtime/wasm/haxeon-host.js` byte-for-byte in sync with `WasmHostEmitter.emitFull()` and verifies
 * that `emitFromBytes` tree-shakes unused subsystems on a minimal Wasm header.
 */
class WasmHostEmitterMain {
	static function main():Void {
		var full = WasmHostEmitter.emitFull();
		var path = "stdlib/runtime/wasm/haxeon-host.js";
		var shipped = HostFiles.readText(path);
		if (shipped != full)
			throw '$path is out of sync with WasmHostEmitter.emitFull() (shipped ${shipped.byteLength()} bytes, emitted ${full.byteLength()} bytes)';

		for (required in [
			"scalarRuntime",
			"memoryContract",
			"emscriptenContract",
			"instantiateEmscripten",
			"runApp",
			"mountApp",
			"queryArguments",
			"uncaughtText",
			"HaxeonExit",
			"write_bytes:",
			"sys_time:",
			"sys_exit:",
			"haxeon_host_random_bytes:",
			"haxeon_host_set_timeout:",
			"haxeon_host_clear_timeout:",
			"native_alloc:",
			"native_free:"
		]) {
			if (!full.contains(required))
				throw 'WasmHostEmitter.emitFull() is missing $required';
		}

		// Minimal empty Wasm module: magic + version 1.
		var minimal = Bytes.alloc(8);
		minimal.setInt32(0, 0x6d736100);
		minimal.setInt32(4, 1);
		var shaken = WasmHostEmitter.emitFromBytes(minimal, false);
		for (omitted in [
			"scalarRuntime",
			"memoryContract",
			"emscriptenContract",
			"runApp",
			"mountApp",
			"uncaughtText",
			"HaxeonExit",
			"write_bytes:",
			"haxeon_host_random_bytes:",
			"haxeon_host_set_timeout:",
			"native_alloc:"
		]) {
			if (shaken.contains(omitted))
				throw 'WasmHostEmitter.emitFromBytes() failed to omit unused $omitted on minimal module';
		}
		if (!shaken.contains("instantiate"))
			throw "WasmHostEmitter.emitFromBytes() omitted instantiate";
		println('PASS: haxeon-host.js matches emitFull() (${full.byteLength()} bytes); minimal host is ${shaken.byteLength()} bytes');
	}
}
