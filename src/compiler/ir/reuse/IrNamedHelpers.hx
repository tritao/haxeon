package compiler.ir.reuse;

import compiler.core.InternalError;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrSymbol;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * Generated helpers each made of its name alone (an enum type's box, view or unbox, a split field's make or payload, a runtime
 * call's fast-path helper), by the name's function key, as a kind of the session's database kept with the store: a build takes the
 * helper last build made under the name, so what was made from it (a stage's memo, a lowering) holds, after a restart too. With
 * `--check-reuse` a helper taken is made again and compared. One no build asked for since the last sweep goes.
 */
@:nullSafety(Strict)
class IrNamedHelpers {
	final database:QueryDatabase;
	final kind:ComputedQueryKind<IrFunction>;

	public function new(database:QueryDatabase, table:compiler.ir.codec.IrFunctionTable, name:String) {
		this.database = database;
		kind = database.register(new ComputedQueryKind<IrFunction>(name, (left, right) -> left == right, null,
			IrStageMemos.functionName))
			.persistAs(IrStageMemos.functionKeyIdentity,
			new compiler.query.QueryStore.QueryValueCodec<IrFunction>((fn, _, output) -> output.int(table.numberOf(fn)),
			(input, _) -> table.loadedAt(input.int())));
	}

	/**
	 * The helper `name`, which `make` makes: last build's when there is one and, for a helper also made of what its name does not
	 * say (a declaration's signature), `holds` accepts it; else made now, its body frozen, as the next build is handed it.
	 */
	public function take(name:String, make:() -> IrFunction, ?holds:IrFunction->Bool,
			?builder:IrBodyBuilder):IrFunction {
		var key = IrSymbol.of(name).functionKey(), kept = kind.kept(key);
		if (kept != null && (holds == null || holds(kept))) {
			if (database.checkReuse && !compiler.ir.codec.IrFunctionStateEquality.same(kept, make()))
				throw new InternalError('--check-reuse: the helper $name taken from the last build differs from making it now');
		} else {
			kept = make();
			kept.freezeBody(builder);
		}
		return kind.put(database, key, kept);
	}

	public function clear():Void
		kind.clear();
}
