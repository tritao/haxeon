package compiler.ir.codec;

import compiler.core.InternalError;
import compiler.ir.codec.IrIdentities.IrIdentityReader;
import compiler.ir.codec.IrIdentities.IrIdentityWriter;
import compiler.ir.model.IrFunction;
import compiler.query.QueryStore.QueryObjectTable;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * The functions a query store holds, each written once however many kinds hold it (ADR 0025, the step 3 plan's function table):
 * a kind's codec writes a function as its number (`numberOf`) and reads it back by number (`loadedAt`). A segment's functions are
 * encoded by `IrBodyCodec` with one identity table for all of them, and loaded as frozen bodies.
 */
class IrFunctionTable extends QueryObjectTable {
	public static inline final NAME = "ir-functions";

	/**
	 * The number of every function the store holds. Kept until the store is written whole: a function a later memo holds again is
	 * not written again.
	 */
	final numbers = new haxe.ds.ObjectMap<IrFunction, Int>();

	var next = 0;

	/** The functions numbered since the last segment, which it writes. */
	var pending:Array<IrFunction> = [];

	/** While loading, the functions by number. */
	var loaded:Array<IrFunction> = [];

	public function new()
		super(NAME);

	/** The number of `fn` in the store, given now when the store does not hold it yet; the next segment writes it. */
	public function numberOf(fn:IrFunction):Int {
		var known = numbers.get(fn);
		if (known != null)
			return known;
		var number = next++;
		numbers.set(fn, number);
		pending.push(fn);
		return number;
	}

	/** The function numbered `number` in the store being loaded, from this segment or an earlier one. */
	public function loadedAt(number:Int):IrFunction {
		if (number < 0 || number >= loaded.length)
			throw new InternalError('invalid function $number in query store');
		return loaded[number];
	}

	function save(output:QueryStoreWriter):Void {
		var identities = IrIdentityWriter.shared(),
			bodies = [for (fn in pending) IrBodyCodec.encodeShared(fn, identities)];
		output.int(next - pending.length);
		output.int(pending.length);
		output.bytes(identities.toBytes());
		for (body in bodies)
			output.bytes(body);
		pending = [];
	}

	function load(input:QueryStoreReader):Void {
		var first = input.int(), count = input.int();
		if (first != loaded.length || count < 0)
			throw new InternalError("the functions of a query store segment do not follow the segment before");
		var identities = IrIdentityReader.of(input.bytes());
		for (_ in 0...count) {
			var fn = IrFunction.ofBody(IrBodyCodec.decodeShared(input.bytes(), identities));
			numbers.set(fn, loaded.length);
			loaded.push(fn);
		}
		next = loaded.length;
	}

	function restart():Void {
		numbers.clear();
		next = 0;
		pending = [];
	}

	function finishLoad():Void
		loaded = [];
}
