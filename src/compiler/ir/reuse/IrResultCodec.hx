package compiler.ir.reuse;

/**
 * How a walk's or step's result is written to a query store and read back (`IrWalkMemo.persistResultAs`), when its per-function
 * summaries already live in a persisted `IrFunctionValues` or the walk reads no summaries (ADR 0025 decision 9).
 */
class IrResultCodec<R> {
	public final writeResult:(R, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	public final readResult:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> R;

	public function new(@:escaping writeResult:(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readResult:(compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreReader) -> R) {
		this.writeResult = writeResult;
		this.readResult = readResult;
	}

	/** Writes a set of names (`Map<String, Bool>`) in sorted order. */
	public static function writeNameSet(names:Map<String, Bool>,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var list = [for (name in names.keys()) name];
		std.Comparison.sort(list);
		output.int(list.length);
		for (name in list)
			output.text(name);
	}

	/** Reads a set of names written by `writeNameSet`. */
	public static function readNameSet(input:compiler.query.QueryStore.QueryStoreReader):Map<String, Bool> {
		var names:Map<String, Bool> = [];
		for (_ in 0...input.count())
			names.set(input.text(), true);
		return names;
	}

	/** Writes a set of symbol ids as sorted names, matching `writeNameSet`'s wire format. */
	public static function writeSymbolSet(ids:compiler.core.Symbol.SymbolMap<Bool>,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var list = [for (id in ids.keys()) id.name()];
		std.Comparison.sort(list);
		output.int(list.length);
		for (name in list)
			output.text(name);
	}

	/** Reads a set of symbol ids written by `writeSymbolSet`. */
	public static function readSymbolSet(input:compiler.query.QueryStore.QueryStoreReader):compiler.core.Symbol.SymbolMap<Bool> {
		var ids = new compiler.core.Symbol.SymbolMap<Bool>();
		for (_ in 0...input.count())
			ids.set(compiler.core.Symbol.SymbolTable.intern(input.text()), true);
		return ids;
	}

	/** A codec for a set of names (`Map<String, Bool>`). */
	public static function nameSet():IrResultCodec<Map<String, Bool>>
		return new IrResultCodec<Map<String, Bool>>((names, _, output) -> writeNameSet(names, output),
			(_, input) -> readNameSet(input));

	/** A codec for a set of symbols (`SymbolMap<Bool>`), written as `nameSet` writes its names. */
	public static function symbolSet():IrResultCodec<compiler.core.Symbol.SymbolMap<Bool>>
		return new IrResultCodec<compiler.core.Symbol.SymbolMap<Bool>>((ids, _, output) -> writeSymbolSet(ids, output),
			(_, input) -> readSymbolSet(input));

	/** A codec for a list of function keys (`IrSymbol.functionKey`), translated by function name (`functionKeys`). */
	public static function functionKeyList():IrResultCodec<Array<Int>>
		return new IrResultCodec<Array<Int>>((values, _, output) -> {
			output.int(values.length);
			for (key in values)
				output.writeNamed(IrStageMemos.functionKeys, key, IrStageMemos.functionName);
		}, (_, input) -> [for (_ in 0...input.count()) input.named(IrStageMemos.functionKeys)]);

	/** A codec for a map between function keys (`IrSymbol.functionKey`), written sorted by key name for deterministic digests. */
	public static function functionKeyMap():IrResultCodec<Map<Int, Int>>
		return new IrResultCodec<Map<Int, Int>>((values, _, output) -> {
			var entries = [for (key => target in values) {
				name: IrStageMemos.functionName(key),
				key: key,
				target: target
			}];
			entries.sort((left, right) -> std.Comparison.compare(left.name, right.name));
			output.int(entries.length);
			for (entry in entries) {
				output.writeNamed(IrStageMemos.functionKeys, entry.key, IrStageMemos.functionName);
				output.writeNamed(IrStageMemos.functionKeys, entry.target, IrStageMemos.functionName);
			}
		}, (_, input) -> {
			var result:Map<Int, Int> = [];
			for (_ in 0...input.count()) {
				var key = input.named(IrStageMemos.functionKeys),
					target = input.named(IrStageMemos.functionKeys);
				result.set(key, target);
			}
			result;
		});
}

/**
 * How a step's memo is written to a query store and read back (`IrWalkMemo.persistAs`): its summaries and its result, their
 * functions and types through the store's table (ADR 0025 decision 9).
 */
class IrStepCodec<S, R> {
	public final writeSummary:(S, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void;
	public final readSummary:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> S;
	public final writeResult:(R, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	public final readResult:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> R;

	public function new(@:escaping writeSummary:(S, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readSummary:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> S,
			@:escaping writeResult:(R, compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping readResult:(compiler.ir.codec.IrFunctionTable,
		compiler.query.QueryStore.QueryStoreReader) -> R) {
		this.writeSummary = writeSummary;
		this.readSummary = readSummary;
		this.writeResult = writeResult;
		this.readResult = readResult;
	}
}
