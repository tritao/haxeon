import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.IrSymbol;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.passes.IrInliner;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;

/**
 * The inliner as a compile server runs it build after build: one set of stage memos, each program's functions put into the session's
 * input kind first (`IrStageMemos.startBuild`), so a function made again the same keeps its object, its version and its memo. Each
 * build is taken (`QueryDatabase.commit`), but one run as a build that is not (`runDiscarded`).
 */
class InlinerSession {
	public final memos:IrStageMemos;

	public function new(?memos:IrStageMemos) {
		if (memos == null) {
			var database = new QueryDatabase();
			memos = new IrStageMemos(database,
				database.register(new ComputedQueryKind<IrFunction>("ir-generation", IrFunctionStateEquality.same)),
				database.registerTable(new compiler.ir.codec.IrFunctionTable()),
				compiler.ir.pipeline.IrPipeline.memoDeclarations());
		}
		this.memos = memos;
	}

	/** Inlines `program` as the next build, which is taken. */
	public function run(program:IrProgram, ?profile:TargetProfile, ?options:compiler.CompileOptions):Array<String> {
		var changed = build(program, profile, options), database = memos.database, taken = database.commit();
		database.keepRollbackTo(taken);
		return changed;
	}

	/** Inlines `program` as a build that is not taken: what it published is undone, as a rejected candidate's is. */
	public function runDiscarded(program:IrProgram, ?profile:TargetProfile,
			?options:compiler.CompileOptions):Array<String> {
		var database = memos.database, taken = database.lastCommit, changed = build(program, profile, options);
		database.rollBack(taken);
		return changed;
	}

	function build(program:IrProgram, profile:Null<TargetProfile>,
			options:Null<compiler.CompileOptions>):Array<String> {
		memos.database.newRevision(options != null && options.checkReuse);
		memos.startBuild(program.functions, false);
		return IrInliner.run(program, profile != null ? profile : TargetProfile.wasm, options, null, memos);
	}

	/** The revision `name`'s memo was last computed at, 0 for none: the same after a build that held it. */
	public function computedIn(name:String):Int {
		var forms = memos.inliner().forms, slot = forms.slotOf(IrSymbol.of(name).functionKey());
		return slot < 0 || forms.verifiedIn(slot) == 0 ? 0 : forms.computedIn(slot);
	}

	/** The cleaned form the memo of `name` keeps, as the last build left it. */
	public function cleaned(name:String):Null<IrFunction> {
		var forms = memos.inliner().forms, slot = forms.slotOf(IrSymbol.of(name).functionKey());
		return slot < 0 ? null : memos.inliner().cleanedOf(slot);
	}

	/** Has the memo of `name` keep `fn` as its cleaned form, as a reuse that went wrong would. */
	public function keepCleaned(name:String, fn:IrFunction):Void {
		var queries = memos.inliner(), slot = queries.forms.slotOf(IrSymbol.of(name).functionKey());
		if (slot < 0)
			throw 'no inline memo of $name';
		queries.keepCleaned(slot, fn);
	}
}
