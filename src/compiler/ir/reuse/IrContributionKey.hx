package compiler.ir.reuse;

import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;

/**
 * What a whole-program step reads of each function alone, declared once by that step: its kind's name, when two values of one
 * function read the same (`--check-reuse`), and how a value is written to a query store and read back, its functions and types
 * through the store's table (ADR 0025 decision 9). The session registers the kind (`IrMemoDeclarations`); the step
 * reads its values through `of`.
 */
@:generic
class IrContributionKey<T> implements IrContributionDeclaration implements IrContributionLookup {
	final kindName:String;
	final same:(T, T) -> Bool;
	final write:(T, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	final read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> T;

	public function new(kindName:String, @:escaping same:(T, T) -> Bool,
			@:escaping write:(T, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> T) {
		this.kindName = kindName;
		this.same = same;
		this.write = write;
		this.read = read;
	}

	public function name():String
		return kindName;

	public function register(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):compiler.query.QueryKind.QueryKindBase {
		var write = this.write, read = this.read;
		return new IrFunctionValues<T>(database, kindName, same)
			.persistAs(table,
			new compiler.query.QueryStore.QueryValueCodec<T>((value, _, output) -> write(value, table, output),
			(input, _) -> read(table, input)));
	}

	/** The session's values of this contribution. */
	public inline function of(memos:IrStageMemos):IrFunctionValues<T>
		return cast memos.contribution(kindName);

	/** Returns the lazy per-function lookup (`IrFunctionValues.of`) for this contribution. */
	public function lookupIn(contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):Dynamic {
		var raw = contributions.get(SymbolTable.intern(kindName));
		if (raw == null)
			throw new compiler.core.InternalError('Unregistered contribution "$kindName"');
		var values:IrFunctionValues<T> = cast raw;
		return values.of;
	}
}

/** A contribution as `IrStageMemos` registers it, whatever its value's type. */
interface IrContributionDeclaration {
	function name():String;
	function register(database:compiler.query.QueryDatabase,
			table:compiler.ir.codec.IrFunctionTable):compiler.query.QueryKind.QueryKindBase;
}

/** A contribution whose values a step can look up lazily by function (`IrContributionKey.lookupIn`). */
interface IrContributionLookup {
	function lookupIn(contributions:SymbolMap<compiler.query.QueryKind.QueryKindBase>):Dynamic;
}
