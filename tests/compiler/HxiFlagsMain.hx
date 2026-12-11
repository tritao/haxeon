import compiler.Compiler;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiProjection;
import compiler.ffi.hxi.HxiValidator;
import compiler.ir.model.Ir.IrCNative;
import haxe.Int64;

class HxiFlagsMain {
	static function main():Void {
		var source = 'interface flag_widths @target("x86_64-linux-gnu") @library("flag_widths") { '
			+ 'flags ByteFlags : u8 { NONE = 0; FIRST = 1; SECOND = 2; BOTH = 3; } '
			+ 'flags ShortFlags : u16 { NONE = 0; FIRST = 1; SECOND = 2; BOTH = 3; } '
			+ 'flags WordFlags : u32 { NONE = 0; FIRST = 1; SECOND = 2; BOTH = 3; HIGH = 0x80000000; } '
			+ 'flags WideFlags : u64 { NONE = 0; FIRST = 1; LOW = 1 << 31; HIGH = 1 << 63; BOTH = (1 << 63) | 1; } '
			+ 'extern fn check_wide(value: WideFlags) -> WideFlags; '
			+ 'extern fn read_word(value: ptr<WordFlags> @out) -> i32; '
			+ 'extern fn mutate_word(value: ptr<WordFlags> @inout) -> i32; '
			+ 'extern fn send_words(values: ptr<const<WordFlags>> @in_array("count"), count: u32) -> void; '
			+ 'extern fn read_words(values: ptr<WordFlags> @out_array("count"), count: u32) -> void; }';
		// Each function's raw extern; one with a scalar output also gets one taking it in the caller's frame, one with an
		// input array one taking a span (ADR 0017).
		var expectedNatives = [
			"raw_check_wide",
			"raw_read_word",
			"frame_read_word",
			"raw_mutate_word",
			"frame_mutate_word",
			"raw_send_words",
			"span_send_words",
			"raw_read_words"
		].map(name -> "flag_widths.__hxi_" + name).join(",");
		var model = HxiParser.parse("flag-widths.hxi", source),
			projection = HxiProjection.source(model),
			natives = HxiProjection.cNatives(model);
		switch model.declarations[3] {
			case Enumeration("WideFlags", _, true, values, _):
				expect(Int64.compare(values[3].value, Int64.parseString("-9223372036854775808")) == 0,
					"the unsigned 64-bit high bit must preserve its bit pattern");
			case _:
				throw "expected a parsed 64-bit flags declaration";
		}
		expect(projection.indexOf("enum abstract ByteFlags(Int)") >= 0
			&& projection.indexOf("enum abstract WordFlags(Int)") >= 0
			&& projection.indexOf("var High = -2147483648") >= 0
			&& projection.indexOf("enum abstract WideFlags(Int64) implements Flags") >= 0
			&& projection.indexOf("var High = 0x8000000000000000") >= 0
			&& projection.indexOf("var Low = 2147483648") >= 0
			&& projection.indexOf("var Both = -9223372036854775807") >= 0
			&& projection.indexOf("function check_wide(arg0:WideFlags):WideFlags") >= 0
			&& projection.indexOf('@:cNative("flag_widths", "check_wide", "8>8")') >= 0
			&& nativeNames(natives) == expectedNatives,
			"flags should project to nominal bitwise-friendly types without narrowing the ABI; natives="
			+ nativeNames(natives));
		var compiler = new Compiler("stdlib");
		compiler.addFfiInterface("flag-widths.hxi", source);
		compiler.update("FlagsMain.hx",
			'import flag_widths.*; function main():Int { var first=read_word(); var updated=mutate_word(first.value); send_words([updated.value]); var values=read_words(2); return WideFlags.Low.contains(WideFlags.Low) ? values[0].rawValue : 0; }');
		compiler.compile("FlagsMain");

		expectError('interface bad @target("x86_64-linux-gnu") { flags value : i32 { A = 1; } }',
			"unsigned 8/16/32/64-bit integer representation");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : u8 { A = 256; } }',
			"outside the representation");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : u32 { A = 0x100000000; } }',
			"outside the representation");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : u32 { FIRST = 1; UNKNOWN = 5; } }',
			"not declared by a single-bit flag");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : u32 { FIRST = 1; DUPLICATE = 1; } }',
			"duplicates");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : u64 { A = 1 << 64; } }',
			"between 0 and 63");
		Sys.println("PASS: HXI flags preserve fixed-width masks and reject invalid declarations");
	}

	static function expectError(source:String, message:String):Void {
		var error = "";
		try
			HxiValidator.validate(HxiParser.parse("invalid-flags.hxi", source), [])
		catch (caught:Dynamic)
			error = Std.string(caught);
		if (error.indexOf(message) < 0)
			throw 'Expected HXI flags error containing "$message", got "$error"';
	}

	static function nativeNames(natives:Array<IrCNative>):String
		return [for (native in natives) native.name].join(",");

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
