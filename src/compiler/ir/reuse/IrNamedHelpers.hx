package compiler.ir.reuse;

import compiler.core.InternalError;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrSymbol;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * Generated helpers each made of its name alone (an enum type's box, view or unbox, a split field's make or payload, a runtime
 * call's fast-path helper), by the name's function key, as a kind of the session's database kept with the store: a build takes the
 * helper last build made under the name, so what was made from it (a stage's memo, a lowering) holds, after a restart too. With
 * `--check-reuse` a helper taken is made again and compared. One no build asked for since the last sweep goes.
 */
class IrNamedHelpers {
	final database:QueryDatabase;
	final kind:ComputedQueryKind<IrFunction>;

	public function new(database:QueryDatabase, table:compiler.ir.codec.IrFunctionTable, name:String,
			?memoryClass:compiler.query.QueryMemoryClass) {
		this.database = database;
		kind = database.register(new ComputedQueryKind<IrFunction>(name, (left, right) -> left == right, null,
			IrStageMemos.functionName), memoryClass ?? Recomputable)
			.persistAs(IrStageMemos.functionKeyIdentity,
			new compiler.query.QueryStore.QueryValueCodec<IrFunction>((fn, _, output) -> output.int(table.numberOf(fn)),
			(input, _) -> table.loadedAt(input.int())), table);
	}

	/**
	 * The helper `name`, which `make` makes: last build's when there is one, else made now, its body frozen, as the next build is
	 * handed it.
	 */
	public function take(name:String, make:() -> IrFunction, ?builder:IrBodyBuilder):IrFunction {
		var key = IrSymbol.of(name).functionKey(), kept = kind.kept(key);
		if (kept != null) {
			if (database.checkReuse && !compiler.ir.codec.IrFunctionStateEquality.same(kept, make()))
				throw new InternalError('--check-reuse: the helper $name taken from the last build differs from making it now');
		} else {
			kept = make();
			kept.freeze(builder);
		}
		return kind.put(database, key, kept);
	}

	/** Returns the kind's slot for `name`, or `-1` when none is held. */
	public function slotOf(name:String):Int
		return kind.slotOf(IrSymbol.of(name).functionKey());

	/** Marks the memo at `slot` live for the current build without re-entering its generator. */
	public function holdSlot(slot:Int):Void
		if (slot >= 0)
			kind.hold(database, slot);

	public function clear():Void
		kind.clear();
}
