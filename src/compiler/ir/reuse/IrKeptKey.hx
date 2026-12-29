package compiler.ir.reuse;

import compiler.ir.reuse.IrContributionKey.IrContributionDeclaration;

/**
 * A value a step puts under a function's key in every build that needs it and finds again in the next (`ComputedQueryKind.put`,
 * `kept`), such as a helper with what it was made from, declared once by that step with how it is written to a query store and
 * read back. A value no build put since the last sweep goes with it. The session registers the kind
 * (`IrMemoDeclarations`); the step reaches it through `of`.
 */
@:generic
class IrKeptKey<V> implements IrContributionDeclaration {
	final kindName:String;
	final same:(V, V) -> Bool;
	final write:(V, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void;
	final read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> V;

	public function new(kindName:String, @:escaping same:(V, V) -> Bool,
			@:escaping write:(V, compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreWriter) -> Void,
			@:escaping read:(compiler.ir.codec.IrFunctionTable, compiler.query.QueryStore.QueryStoreReader) -> V) {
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
		return database.register(new compiler.query.ComputedQueryKind<V>(kindName, same, null,
			key -> compiler.ir.IrSymbol.ofFunctionKey(key).name), Decides)
			.persistAs(IrStageMemos.functionKeyIdentity,
			new compiler.query.QueryStore.QueryValueCodec<V>((value, _, output) -> write(value, table, output),
			(input, _) -> read(table, input)), table);
	}

	/** The session's kind of these values. */
	public inline function of(memos:IrStageMemos):compiler.query.ComputedQueryKind<V>
		return cast memos.contribution(kindName);
}
