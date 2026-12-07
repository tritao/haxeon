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

	/**
	 * The same numbers by the function's version (`IrFunction.version`), for what a memo keeps of the function it was made from:
	 * a version, which names one function object of this process.
	 */
	final byVersion = new Map<Int, Int>();

	/**
	 * The versions the kinds wrote into the segment being written (`version`), which it maps to numbers once every kind numbered its
	 * functions; while a segment loads, the number of each version it maps.
	 */
	var versions:Array<Int> = [];

	var loadedVersions = new Map<Int, Int>();

	var next = 0;

	/** The functions numbered since the last segment, which it writes. */
	var pending:Array<IrFunction> = [];

	/** While loading, the functions by number. */
	var loaded:Array<IrFunction> = [];

	/**
	 * The identities the segment being written names, its bodies' and those the kinds' codecs write (`typeIndex`); and, while a
	 * segment is loaded, the segment's.
	 */
	var writing:Null<IrIdentityWriter> = null;

	var reading:Null<IrIdentityReader> = null;

	public function new()
		super(NAME);

	/** The number of `fn` in the store, given now when the store does not hold it yet; the next segment writes it. */
	public function numberOf(fn:IrFunction):Int {
		var known = numbers.get(fn);
		if (known != null)
			return known;
		var number = next++;
		numbers.set(fn, number);
		byVersion.set(fn.version, number);
		pending.push(fn);
		return number;
	}

	/**
	 * Writes `version`, of a function of this process a memo refers to without holding it (what it was made from): the segment maps
	 * it to the function's number once every kind numbered the functions it holds, so a kind need not be written after those that
	 * hold the functions it refers to. `loadedVersion` reads it back.
	 */
	public function version(version:Int, output:QueryStoreWriter):Void {
		versions.push(version);
		output.int(version);
	}

	/**
	 * The version of the loaded function `version` (written by `version`) named in the segment being loaded, or 0 when the store
	 * does not hold that function.
	 */
	public function loadedVersion(input:QueryStoreReader):Int {
		var number = loadedVersions.get(input.int());
		return number == null ? 0 : loadedAt(number).version;
	}

	/** The function numbered `number` in the store being loaded, from this segment or an earlier one. */
	public function loadedAt(number:Int):IrFunction {
		if (number < 0 || number >= loaded.length)
			throw new InternalError('invalid function $number in query store');
		return loaded[number];
	}

	/** The index of `type` in the identities of the segment being written, which `typeAt` reads back. */
	public function typeIndex(type:compiler.ir.model.Ir.IrType):Int
		return identities().type(compiler.ir.model.IrTypeIds.id(type));

	/** The type at `index` in the identities of the segment being loaded (`typeIndex`). */
	public function typeAt(index:Int):compiler.ir.model.Ir.IrType {
		var table = reading;
		if (table == null)
			throw new InternalError("a query store's types are read while its segment loads");
		return compiler.ir.model.IrTypeIds.type(table.type(index));
	}

	function identities():IrIdentityWriter {
		var known = writing;
		if (known == null)
			writing = known = IrIdentityWriter.shared();
		return known;
	}

	function save(output:QueryStoreWriter):Void {
		var identities = identities(),
			bodies = [for (fn in pending) IrBodyCodec.encodeShared(fn, identities)];
		output.int(next - pending.length);
		output.int(pending.length);
		output.bytes(identities.toBytes());
		for (body in bodies)
			output.bytes(body);
		var mapped = [for (version in versions) if (byVersion.exists(version)) version];
		output.int(mapped.length);
		for (version in mapped) {
			output.int(version);
			output.int(byVersion.get(version) ?? 0);
		}
		pending = [];
		versions = [];
		writing = null;
	}

	function load(input:QueryStoreReader):Void {
		var first = input.int(), count = input.int();
		if (first != loaded.length || count < 0)
			throw new InternalError("the functions of a query store segment do not follow the segment before");
		var identities = IrIdentityReader.of(input.bytes());
		reading = identities;
		for (_ in 0...count) {
			var fn = IrFunction.ofBody(IrBodyCodec.decodeShared(input.bytes(), identities));
			numbers.set(fn, loaded.length);
			byVersion.set(fn.version, loaded.length);
			loaded.push(fn);
		}
		next = loaded.length;
		loadedVersions = new Map<Int, Int>();
		for (_ in 0...input.int()) {
			var version = input.int(), number = input.int();
			if (number < 0 || number >= loaded.length)
				throw new InternalError("a query store segment maps a version to a function it does not hold");
			loadedVersions.set(version, number);
		}
	}

	function restart():Void {
		numbers.clear();
		byVersion.clear();
		next = 0;
		pending = [];
		versions = [];
		writing = null;
	}

	function finishLoad():Void {
		loaded = [];
		loadedVersions = new Map<Int, Int>();
		reading = null;
	}
}
