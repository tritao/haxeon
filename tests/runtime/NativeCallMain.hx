import std.bytes.Bytes;
import std.ffi.AbiType;
import std.ffi.Library;
import std.process.Environment;

class NativeCallMain {
	static function main():Void {
		var library = Library.open(Environment.arguments()[0]).unwrap();
		var add = library.resolve("native_fixture_add", [AbiType.I32, AbiType.I32], AbiType.I32).unwrap();
		if (add.callI32([19, 23]) != 42)
			throw "native integer call returned the wrong value";
		var multiply = library.resolve("native_fixture_multiply", [AbiType.F64, AbiType.F64], AbiType.F64).unwrap();
		if (multiply.callF64([6.0, 7.0]) != 42.0)
			throw "native double call returned the wrong value";
		var isNull = library.resolve("native_fixture_is_null", [AbiType.Pointer], AbiType.I32).unwrap();
		if (isNull.callRaw(Bytes.alloc(8)).getInt32(0) != 42)
			throw "native pointer call returned the wrong value";
		if (!library.resolve("native_fixture_missing", [], AbiType.Void).match(Err(ResolveFailed(_))))
			throw "missing native symbol was accepted";
		if (!Library.open("native_fixture_that_does_not_exist").match(Err(OpenFailed(_))))
			throw "missing native library was opened";
		library.close();
		if (add.callI32([40, 2]) != 42)
			throw "resolved function did not retain its library";
		var closedRejected = false;
		try
			_ = library.resolve("native_fixture_add", [AbiType.I32, AbiType.I32], AbiType.I32)
		catch (_:Exception)
			closedRejected = true;
		if (!closedRejected)
			throw "closed native library resolved a new function";
		println("PASS: ordinary C symbols load and invoke through the native call bridge");
	}
}
