using compiler.compilation.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

/**
 * Pointer results declared with `@span` are read in place as NativeSpans, and functions with counted
 * input arrays take `@:scoped` spans through their `_span` companion (a NativeSpan's `borrow`, a scoped
 * parameter, or any span), so native arrays cross the FFI in both directions without a copy.
 */
class HxiSpanMain {
	static function main():Void {
		var output = Environment.arguments()[0],
			library = Environment.arguments()[1],
			compiler = new Compiler("stdlib");
		compiler.addFfiInterface("spans.hxi",
			'interface Spans @target("x86_64-linux-gnu") @library("$library") {\n'
			+ '\textern fn values(which: i32) -> nullable<ptr<const<f64>>> @span("native_fixture_span_values_count") @symbol("native_fixture_span_values");\n'
			+ '\textern fn valuesCount(which: i32) -> c_size @symbol("native_fixture_span_values_count");\n'
			+ '\textern fn ticks() -> ptr<const<i64>> @span("native_fixture_span_ticks_count") @symbol("native_fixture_span_ticks");\n'
			+ '\textern fn ticksCount() -> c_size @symbol("native_fixture_span_ticks_count");\n'
			+ '\textern fn codes() -> ptr<const<u32>> @span("native_fixture_span_codes_count") @symbol("native_fixture_span_codes");\n'
			+ '\textern fn codesCount() -> c_size @symbol("native_fixture_span_codes_count");\n'
			+ '\textern fn weightedSum(values: ptr<const<f64>> @in_array("count"), weights: ptr<const<f64>> @in_array("count"), count: u32, bias: f64) -> f64 @symbol("native_fixture_span_weighted_sum");\n'
			+ '\textern fn byteSum(bytes: ptr<const<u8>> @in_array("length"), length: u32) -> u32 @symbol("native_fixture_span_byte_sum");\n'
			+ '\tstruct fixture_pick { index: i32; scale: i32; }\n'
			+ '\tstruct fixture_bias { bias: f64; }\n'
			+ '\textern fn pick(bias: ptr<const<fixture_bias>>, values: ptr<const<f64>> @in_array("count"), count: u32, picks: ptr<const<fixture_pick>> @in_array("pickCount"), pickCount: u32) -> f64 @symbol("native_fixture_span_pick");\n'
			+ '}');
		compiler.update("Main.hx", MAIN);
		HostFiles.writeBytes(output, compiler.compile("Main").artifact.hashLink().hashLinkBytes().toBytes());
	}

	static final MAIN =
		"import Spans;
import runtime.memory.NativeSpan;
import runtime.memory.Span;

class Owner extends runtime.memory.NativeSpanOwner {
	public var released = 0;
	public function new() super();
	override function release():Void released++;
}

/** Passes the spans it borrows on to native code: a scoped parameter goes to a `_span` companion as is. */
function weighted(@:scoped values:Span<Float>, @:scoped weights:Span<Float>):Float
	return Spans.weightedSum_span(values, weights, 0.0);

function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

function outOfBounds(action:() -> Void):Bool {
	try {
		action();
	} catch (error:RuntimeError) {
		return error.kind == RuntimeErrorKind.IndexOutOfBounds;
	}
	return false;
}

function main():Int {
	var values = Spans.values(1);
	if (values.length() != 4 || values.get(0) != 1.5 || values.get(3) != -8.0)
		return 1;
	if (Spans.values(0).length() != 0 || !outOfBounds(() -> Spans.values(0).get(0)))
		return 2;
	var ticks = Spans.ticks();
	if (ticks.length() != 2 || std.Int64.toStr(ticks.get(0)) != \"5000000000\" || std.Int64.toInt(ticks.get(1)) != -7)
		return 3;
	var codes = Spans.codes();
	if (codes.length() != 3 || codes.get(0) != 65535 || codes.get(2) != 300)
		return 4;
	// Borrowed native spans, a slice and the whole span, go back to native code without copying.
	var weights = values.slice(1, 3);
	if (values.slice(0, 3).borrow(head -> weights.borrow(tail -> Spans.weightedSum_span(head, tail, 0.5)))
		!= 0.5 + 1.5 * 2.5 + 2.5 * 4.0 + 4.0 * -8.0)
		return 5;
	if (Spans.weightedSum(values.toArray(), [1.0, 1.0, 1.0, 1.0], 0.0) != 0.0)
		return 6;
	if (!throws(() -> values.borrow(all -> weights.borrow(tail -> Spans.weightedSum_span(all, tail, 0.0)))))
		return 7;
	// A slice of a scoped span, passed through a scoped parameter.
	if (values.borrow(all -> weighted(all.slice(0, 2), all.slice(2, 2))) != 1.5 * 4.0 + 2.5 * -8.0)
		return 13;
	var owner = new Owner(), owned = values.ownedBy(owner);
	if (owned.get(1) != 2.5)
		return 8;
	// The owner cannot close while a borrow of its memory runs, even one inside a native call's arguments.
	var refused = owned.borrow(span -> {
		var closing = throws(() -> owner.dispose());
		closing && !owner.isClosed() ? Spans.weightedSum_span(span, span, 0.0) : -1.0;
	});
	if (refused != 1.5 * 1.5 + 2.5 * 2.5 + 4.0 * 4.0 + 64.0 || owner.isBorrowed())
		return 14;
	owner.dispose();
	if (!owner.isClosed() || owner.released != 1)
		return 15;
	if (!throws(() -> owned.get(1)) || !throws(() -> owned.borrow(span -> Spans.weightedSum_span(span, span, 0.0))))
		return 9;
	var bytes = std.bytes.Bytes.ofString(\"ABC\");
	if (Spans.byteSum(bytes) != 65 + 66 + 67)
		return 10;
	var arena = new runtime.memory.NativeArena();
	var raw:runtime.memory.RawPtr<UInt8> = arena.alloc(3);
	var rawSpan = unsafe {
		raw.store(200);
		raw.offset(1).store(50);
		raw.offset(2).store(5);
		new Span<UInt8>(raw, 3, runtime.memory.RawPtr.nullPtr());
	};
	// Any span over memory that outlives the call, without a NativeSpan.
	if (Spans.byteSum_span(rawSpan) != 255)
		return 11;
	// A span beside a managed array of records, which is copied as usual.
	var bias = new fixture_bias();
	bias.set_bias(0.25);
	var first = new fixture_pick(), second = new fixture_pick();
	first.set_index(3);
	first.set_scale(-1);
	second.set_index(1);
	second.set_scale(2);
	if (values.borrow(span -> Spans.pick_span(bias, span, [first, second])) != 0.25 + 8.0 + 5.0)
		return 12;
	return 42;
}
";
}
