package compiler.ir.passes;

import std.text.StringBuilder;
import compiler.core.Symbol.SymbolId;
import compiler.ir.IrTypeTools;
import compiler.ir.inspect.IrInstrumentation.IrInstrumentationScope;
import compiler.ir.IrBody;
import compiler.ir.passes.cleanup.IrCopyElision;
import compiler.ir.passes.cleanup.IrDeadPureValues;
import compiler.ir.inspect.IrInstrumentation;
import compiler.ir.passes.cleanup.IrJumpThreading;
import compiler.ir.passes.cleanup.IrLoadStoreForwarding;
import compiler.ir.analysis.IrArgEscapeSummary;
import compiler.ir.analysis.IrMethodResolution;
import compiler.ir.analysis.IrScratchArena;
import compiler.ir.IrObjectTable;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.passes.cleanup.IrReceiverCheckElision;
import compiler.ir.passes.scalars.IrEscapeSroa;
import compiler.ir.passes.scalars.IrResultAreaPromotion;
import compiler.ir.passes.scalars.IrScalarReplacement;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValuePhiScalarization;
import compiler.ir.passes.cleanup.IrStrengthReduction;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.IrVerifier;
import compiler.ir.pipeline.TargetProfile;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.pipeline.IrFunctionPass.IrFactSource;
import compiler.ir.reuse.IrStageFacts;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStepKey;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryRead;
import compiler.query.WrittenQueryKind;

/**
 * A function's inlined form as the inliner's kind keeps it (`IrInlineQueries.forms`): no body when no caller may splice it, and
 * its function's body, not one of its own, when inlining left the function as it was.
 */
class IrInlinedForm {
	@:processWide("the form of every function no caller may splice, only ever read")
	public static final NONE = new IrInlinedForm(null, null, null, false, 0);

	var known:Null<IrBody>;

	/** The packed form of `known` between builds (`holdPacked`), or the store's (`replaceSource`), decoded on demand in `body()`. */
	var packed:Null<compiler.ir.IrFunction.IrBodySource> = null;

	/**
	 * The function the form was made from, when inlining left its body as it was: the form's body is that function's, read from
	 * it each time, so the session holds it once and as the function does (packed between builds).
	 */
	final source:Null<IrFunction>;

	/** How to decode the body of a form a store holds, until it is first read; null once read, or for a form made here. */
	var stored:Null<() -> IrBody>;

	/** Whether a caller may splice the body (`IrInliner.spliceableForm`), worked out once for the form and stored with it. */
	public final splices:Bool;

	/**
	 * For a conditional splice, the fresh argument and result opportunities (`IrInliner.allocationMaskOf`), else 0.
	 */
	public final allocationMask:Int;

	function new(known:Null<IrBody>, source:Null<IrFunction>, stored:Null<() -> IrBody>, splices:Bool,
			allocationMask:Int) {
		this.known = known;
		this.source = source;
		this.stored = stored;
		this.splices = splices;
		this.allocationMask = allocationMask;
	}

	/** The form of `fn`, whose body inlining left as it was: `body`, which is `fn`'s. */
	public static function ofSource(fn:IrFunction, body:IrBody):IrInlinedForm {
		var rule = IrInliner.spliceRuleOf(body);
		return new IrInlinedForm(null, fn, null, rule == 1, rule < 0 ? -rule : 0);
	}

	/** The form of `body`, a body inlining made, whose splice rule (`IrInliner.spliceRuleOf`) is `rule`. */
	public static function ofRule(body:IrBody, rule:Int):IrInlinedForm
		return new IrInlinedForm(body, null, null, rule == 1, rule < 0 ? -rule : 0);

	/** A form a store holds: its body is decoded when first read (`body`), which a restarted build does only for what it splices. */
	public static function ofStored(@:escaping stored:() -> IrBody, splices:Bool, allocationMask:Int):IrInlinedForm
		return new IrInlinedForm(null, null, stored, splices, allocationMask);

	public function body():Null<IrBody> {
		var from = source;
		if (from != null)
			return from.body;
		var held = known;
		if (held != null)
			return held;
		var packedForm = packed;
		if (packedForm != null)
			return packedForm.body();
		var decode = stored;
		if (decode != null) {
			known = decode();
			stored = null;
			return known;
		}
		return null;
	}

	/** Whether this form holds its own decoded `IrBody` that can be packed between builds. */
	public inline function hasUnpackedBody():Bool
		return source == null && known != null && packed == null;

	/** Whether this form's body is frozen, without decoding a packed or stored body. */
	public function bodyFrozen():Bool {
		var from = source;
		if (from != null)
			return from.bodyFrozen();
		var held = known;
		return held == null || held.frozen;
	}

	/** The body to make a packed form of (`IrPackedBody.packAll`), which `holdPacked` then takes; null when it has one. */
	public inline function bodyToPack():Null<IrBody>
		return packed != null ? null : known;

	/** Releases `known` in favor of `form` between builds. */
	public function holdPacked(form:Null<compiler.ir.IrPackedBody>):Void {
		if (form != null && packed == null)
			packed = form;
		if (packed != null)
			known = null;
	}

	/** Holds the form's own body as `replacement` gives for its packed form, unless that is null (`IrFunction.replaceSource`). */
	public function replaceSource(replacement:(compiler.ir.IrFunction.IrBodySource) -> Null<compiler.ir.IrFunction.IrBodySource>):Void {
		var held = packed, next = held == null ? null : replacement(held);
		if (next != null) {
			packed = next;
			known = null;
		}
	}

	/** The number `table` has for the form's body, given now when it has none, and -1 without a body: decoded only to be written. */
	public function numberIn(table:compiler.ir.codec.IrFunctionTable):Int {
		var from = source, held = packed;
		if (from != null)
			return table.numberOfBodyOf(from);
		if (held != null)
			return table.numberOfSource(held);
		var own = body();
		return own == null ? -1 : table.numberOfBody(own);
	}

	/**
	 * Whether two forms give a caller the same: neither may be spliced at all, or both may be in the same calls and their bodies
	 * are the same.
	 */
	public static function same(left:IrInlinedForm, right:IrInlinedForm):Bool {
		if (left.splices != right.splices || left.allocationMask != right.allocationMask)
			return false;
		if (!left.splices && left.allocationMask == 0)
			return true;
		var leftBody = left.body(), rightBody = right.body();
		return leftBody != null && rightBody != null && IrFunctionStateEquality.sameBodies(leftBody, rightBody);
	}
}

/**
 * What a caller reads of a function before its form (`IrInlineQueries.callees`): the function's component (`IrInliner.components`),
 * and null when no caller may splice it at all (`IrInliner.isCandidate`), else its parameter types (`IrTypeIds`), which a call
 * binds its arguments to. Not its source's version: a caller whose call binds reads the callee's form next, which names
 * everything else a splice reads of it.
 */
class IrInlineCallee {
	/** Sentinel for a call target absent from the program's IR functions (e.g. an `extern` function). */
	public static final ABSENT = new IrInlineCallee(-1, null);

	public final component:Int;
	public final parameters:Null<Array<Int>>;

	public function new(component:Int, parameters:Null<Array<Int>>) {
		this.component = component;
		this.parameters = parameters;
	}

	public static function same(left:IrInlineCallee, right:IrInlineCallee):Bool
		return left.holds(right.component, right.parameters);

	/** Whether this is what a caller reads of a function of `component` and `parameters`. */
	public function holds(component:Int, parameters:Null<Array<Int>>):Bool {
		var types = this.parameters;
		return this.component == component
			&& (types == null ? parameters == null : parameters != null && IrTypeIds.sameList(types, parameters));
	}

	/**
	 * Whether this matches `fn` with `component` and candidacy `candidate`, without allocating a parameter-type array or
	 * decoding `IrCallEdges` for unchanged functions (`IrInliner.putCallees`).
	 */
	public function holdsFunction(component:Int, candidate:Bool, fn:IrFunction):Bool {
		if (this.component != component)
			return false;
		var types = this.parameters;
		if (!candidate)
			return types == null;
		if (types == null || types.length != fn.arguments.length)
			return false;
		for (index in 0...types.length)
			if (types[index] != IrTypeIds.id(fn.arguments[index].type))
				return false;
		return true;
	}

	/** Writes `callee` to a store, its types as `table` writes them. */
	public static function write(table:compiler.ir.codec.IrFunctionTable, callee:IrInlineCallee,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		// A component is the number of a name, which another process gives another number: the store holds the name, and an
		// absent target (`ABSENT`) none.
		output.text(callee.component < 0 ? "" : IrSymbol.ofFunctionKey(callee.component).name);
		var types = callee.parameters;
		output.int(types == null ? -1 : types.length);
		if (types != null)
			for (id in types)
				output.int(table.typeIndex(IrTypeIds.type(id)));
	}

	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrInlineCallee {
		var name = input.text(), component = name == "" ? -1 : IrSymbol.of(name).functionKey(), count = input.int();
		return new IrInlineCallee(component,
			count < 0 ? null : [for (_ in 0...count) IrTypeIds.id(table.typeAt(input.int()))]);
	}
}

/** What an object fact's value was worked out from (`IrInlineQueries.objectFacts`). */
class IrObjectFact {
	public final object:Null<IrObject>;
	public final subclasses:Null<Array<String>>;
	public final value:Int;

	public function new(object:Null<IrObject>, subclasses:Null<Array<String>>, value:Int) {
		this.object = object;
		this.subclasses = subclasses;
		this.value = value;
	}

	/** Whether `object` with `subclasses` is what this was worked out from, part by part. */
	public function holds(object:Null<IrObject>, subclasses:Null<Array<String>>):Bool {
		var known = this.object;
		if (known == null || object == null)
			return known == object;
		if (known != object && !compiler.ir.IrDeclarationEquality.sameObject(known, object))
			return false;
		var before = this.subclasses;
		if (before == null || subclasses == null)
			return before == subclasses;
		if (before.length != subclasses.length)
			return false;
		for (index in 0...before.length)
			if (before[index] != subclasses[index])
				return false;
		return true;
	}
}

/**
 * What the inliner made of the program in the last build that ran it with the session's memos (`IrInlineQueries.runs`): by function,
 * the function it was given and what it published, which is what the next build compares its forms with (a function whose published
 * form differs is lowered and patched again) and, when it may (`layout`), starts from to inline only what changed (`IrInliner.runFast`).
 * A value of the session's database written in the build's transaction, so a build that is not taken leaves the last taken build's.
 * Never changed once written: a build writes a new one.
 */
class IrInlineRun {
	/** By the number of a function's name (`IrSymbol.functionKey`), its id below; -1, or past the end, for none. */
	public final idsByKey:Array<Int>;

	/** By id, the function the inliner was given. */
	public final sources:Array<IrFunction>;

	/** By id, what the inliner published: the function's cleaned form, or its instrumented form. */
	public final published:Array<IrFunction>;

	/** With instrumentation, by id, the cleaned form each instrumented form was made from; null without. */
	public final instrumentedFrom:Null<Array<IrFunction>>;

	/** The instrumentation scope (`IrInstrumentationScope.key`) the instrumented forms were made in; null without. */
	public final scope:Null<String>;

	/** What the next build may start from (`IrInliner.runFast`); null for a run it may not (`--check-reuse`, instrumentation). */
	public final layout:Null<IrInlineLayout>;

	/** By id, what each source calls (`IrCallEdges`), as far as the run read it; null for not read. */
	public final edges:Array<Null<IrCallEdges>>;

	/** The producer run (`IrStageChanges.producer`) whose output this run received, or 0. */
	public final receivedRun:Int;

	/** The run number this run named its published output by, or 0. */
	public final sentRun:Int;

	public function new(idsByKey:Array<Int>, sources:Array<IrFunction>, published:Array<IrFunction>,
			instrumentedFrom:Null<Array<IrFunction>>, scope:Null<String>, layout:Null<IrInlineLayout>,
			edges:Array<Null<IrCallEdges>>, receivedRun = 0, sentRun = 0) {
		this.idsByKey = idsByKey;
		this.sources = sources;
		this.published = published;
		this.instrumentedFrom = instrumentedFrom;
		this.scope = scope;
		this.layout = layout;
		this.edges = edges;
		this.receivedRun = receivedRun;
		this.sentRun = sentRun;
	}

	/** The id of the function whose name's number is `key`, or -1. */
	public inline function idOf(key:Int):Int
		return key >= 0 && key < idsByKey.length ? idsByKey[key] : -1;

	/** Where the run keeps a function that is not frozen, or null when everything it keeps is (`--check-reuse`). */
	public function unfrozen():Null<String> {
		for (fn in published)
			if (IrInlineQueries.thawed(fn))
				return 'published ${fn.name}';
		var from = instrumentedFrom;
		if (from != null)
			for (fn in from)
				if (IrInlineQueries.thawed(fn))
					return 'instrumented source ${fn.name}';
		return null;
	}
}

/**
 * What a run left for the next build to inline only the functions that changed and the callers they reach (`IrInliner.runFast`):
 * by function id, its slots in the stage's kinds (`IrInlineQueries.forms`, `callees`) and its component of the call graph, with
 * what the run read of the whole program. Runs over the same functions share it; it is never changed once made.
 */
class IrInlineLayout {
	public final slots:Array<Int>;
	public final calleeSlots:Array<Int>;
	public final components:Array<Int>;
	public final objects:Array<IrObject>;
	public final enums:Array<IrEnum>;
	public final settings:String;

	/**
	 * The drops of `forms` and `callees` when it was made (`ComputedQueryKind.rollbackDrops`): a rollback that dropped memos of
	 * either since then may have dropped some in its slots, which only a build that inlines them all gives again.
	 */
	public final formDrops:Int;

	public final calleeDrops:Int;

	public function new(slots:Array<Int>, calleeSlots:Array<Int>, components:Array<Int>, objects:Array<IrObject>,
			enums:Array<IrEnum>, settings:String, queries:IrInlineQueries) {
		this.slots = slots;
		this.calleeSlots = calleeSlots;
		this.components = components;
		this.objects = objects;
		this.enums = enums;
		this.settings = settings;
		formDrops = queries.forms.rollbackDrops;
		calleeDrops = queries.callees.rollbackDrops;
	}

	/** Whether no rollback dropped a memo of `queries`' kinds since it was made, so its slots name the memos they did. */
	public inline function slotsHeld(queries:IrInlineQueries):Bool
		return formDrops == queries.forms.rollbackDrops && calleeDrops == queries.callees.rollbackDrops;
}

/**
 * The inliner's memo in a session (docs/design/QUERY_ENGINE.md, slice 5): by the number of a function's name, its inlined form
 * (`forms`), a computed kind of the session's database whose reads are the facts the inlining read (`IrStageFacts`, the stage's
 * space) and the forms of the callees it looked at; and, by the kind's slot, the version of the function the memo was made from
 * (`IrFunction.version`) and the function's cleaned form. A memo holds while it was made from the same function object and nothing it
 * read changed, so a callee inlined again to the same form holds its callers (early cutoff, `IrInlinedForm.same`).
 *
 * What a caller reads of a function before its form is a kind of its own (`callees`), put for every function each build, and what
 * the last build's run published is a written value (`runs`).
 *
 * The copies of the session state share it, as they share the stage memos: what a rolled-back build computed is dropped with its
 * memos (`QueryDatabase.rollBack`), and a column of a slot is read only while the slot's memo is the one it was kept with; what it
 * published is undone with its transaction, so the next build starts from the run of the state it is copied from.
 */
class IrInlineQueries {
	public final forms:ComputedQueryKind<IrInlinedForm>;

	/** By the number of a function's name, what a caller reads of it before its form (`IrInlineCallee`), put each build. */
	public final callees:ComputedQueryKind<IrInlineCallee>;

	/** What the last run published, at key 0 (`IrInlineRun`): written in the build's transaction, so undone with a build not taken. */
	public final runs:WrittenQueryKind<IrInlineRun>;

	/** By slot, the version of the function the memo was made from; 0 while it is being made or for none. */
	var inputs:Array<Int> = [];

	/** By slot, the cleaned form of the function the memo was made from (`IrInliner.run`), null until the build kept it. */
	var cleaned:Array<Null<IrFunction>> = [];

	/**
	 * By slot, whether the inlining the memo was made by left the function's source as it was, so that its cleaned form is the
	 * cleanup of the source alone (`cleanedSource`). Kept apart from the form: early cutoff (`IrInlinedForm.same`) keeps an older
	 * build's form for one that is the same to callers, though its body is not this build's.
	 */
	var asIs:Array<Bool> = [];

	/**
	 * By object name, the object (null for one not in the program) and direct subclasses an object fact (`IrInliner.OBJECT`) last
	 * worked its value out from, and that value: an object that compares the same part by part has it again, without its text. A
	 * value is the number the session's facts interned for the text (`IrStageFacts.intern`), which no other text is ever given.
	 */
	public final objectFacts:Map<String, IrObjectFact> = [];

	/** How many times the inliner ran full Tarjan SCC (`IrInliner.strongComponents`) in this session, for tests. */
	public var tarjanRuns:Int = 0;

	/** `forms.drops` and `callees.drops` together when `pruneDropped` last ran. */
	var prunedDrops = 0;

	/** The kinds' database: with `--check-reuse` a skipped scan still reads the slots, and fails on metadata it would clear. */
	final database:QueryDatabase;

	/**
	 * The inliner's kinds in `database`, persisted (ADR 0025, the step 3 plan's slice 3.4): a function's form as the number of its
	 * body in `table`, with the function it was made from (as a version, and whether the inlining left it as it was) and its cleaned
	 * form beside it; what a caller reads of a callee as its two numbers.
	 */
	public function new(database:QueryDatabase, table:compiler.ir.codec.IrFunctionTable) {
		this.database = database;
		var name = (key:Int) -> IrSymbol.ofFunctionKey(key).name,
			identity = compiler.ir.reuse.IrStageMemos.functionKeyIdentity;
		forms = database.register(new ComputedQueryKind<IrInlinedForm>("inliner", IrInlinedForm.same, null, name),
			Recomputable);
		runs = database.register(new WrittenQueryKind<IrInlineRun>("inliner-runs", false, true), Recomputable);
		callees = database.register(new ComputedQueryKind<IrInlineCallee>("inliner-callees", IrInlineCallee.same, null,
			name)
			.persistAs(identity, new compiler.query.QueryStore.QueryValueCodec<IrInlineCallee>((callee, _,
			output) -> IrInlineCallee.write(table, callee, output),
			(input, _) -> IrInlineCallee.read(table, input)), table), Decides);
		forms.persistAs(identity,
			new compiler.query.QueryStore.QueryValueCodec<IrInlinedForm>((form, slot, output) -> writeForm(table, form,
			slot, output),
			(input, slot) -> readForm(table, input, slot)), table);
	}

	function writeForm(table:compiler.ir.codec.IrFunctionTable, form:IrInlinedForm, slot:Int,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(form.numberIn(table));
		output.int(form.splices ? 1 : 0);
		output.int(form.allocationMask);
		var input = slot < inputs.length ? inputs[slot] : 0;
		output.int(input == 0 ? 0 : asIs[slot] ? 2 : 1);
		if (input != 0)
			table.version(input, output);
		var kept = cleanedOf(slot);
		output.int(kept == null ? -1 : table.numberOf(kept));
	}

	function readForm(table:compiler.ir.codec.IrFunctionTable, input:compiler.query.QueryStore.QueryStoreReader,
			slot:Int):IrInlinedForm {
		var body = input.int(),
			splices = input.int() != 0,
			allocationMask = input.int(),
			form = body < 0 ? IrInlinedForm.NONE : IrInlinedForm.ofStored(table.loadedBodyLater(body), splices,
				allocationMask),
			made = input.int(),
			from = made == 0 ? 0 : table.loadedVersion(input),
			kept = input.int();
		if (slot >= 0) {
			if (slot >= inputs.length)
				extend();
			inputs[slot] = from;
			asIs[slot] = made == 2;
			cleaned[slot] = kept < 0 ? null : table.loadedAt(kept);
		}
		return form;
	}

	/**
	 * Whether the memo in `slot` was made from the function of version `input`, and its cleaned form is kept. A memo the database
	 * dropped (swept, or computed over what a rollback undid) leaves its columns behind until its slot is computed again.
	 */
	public inline function madeFrom(slot:Int, input:Int):Bool
		return slot < inputs.length && inputs[slot] == input && cleaned[slot] != null && forms.verifiedIn(slot) != 0;

	/** Starts computing the memo in `slot`: until `end` and `keepCleaned`, it is made from no function. */
	public function begin(database:QueryDatabase, slot:Int):Void {
		forms.begin(database, slot);
		if (slot < inputs.length) {
			inputs[slot] = 0;
			asIs[slot] = false;
			cleaned[slot] = null;
		}
	}

	/**
	 * Ends computing the memo in `slot` (`begin`), made from the function of version `input`, which the inlining left as it was when
	 * `unchanged`, with `form`, and returns the form kept: the memo's when it is the same (early cutoff); with `walked`, a form that
	 * depends on where the walk made it, `form`, changed now.
	 */
	public function end(database:QueryDatabase, slot:Int, input:Int, unchanged:Bool, form:IrInlinedForm,
			walked:Bool):IrInlinedForm {
		if (slot >= inputs.length)
			extend();
		inputs[slot] = input;
		asIs[slot] = unchanged;
		var kept = walked ? forms.endChanged(database, slot, form) : forms.end(database, slot, form);
		if (kept.hasUnpackedBody())
			formsToPack.push(kept);
		return kept;
	}

	/**
	 * Appends the bodies of the forms kept since the last pack, and the key of each one's function, to what the session packs
	 * between builds (`IrStageMemos.pack`): packed with what the stages made of the same function.
	 */
	public function addToPack(bodies:Array<Null<IrBody>>, keys:Array<Int>):Void
		for (form in formsToPack) {
			var body = form.bodyToPack();
			bodies.push(body);
			keys.push(body == null ? -1 : compiler.ir.IrSymbol.of(body.name).functionKey());
		}

	/** Holds each form `addToPack` gave as its packed form, those of `packed` from `first`. */
	public function holdPacked(packed:Array<Null<compiler.ir.IrPackedBody>>, first:Int):Void {
		for (index in 0...formsToPack.length)
			formsToPack[index].holdPacked(packed[first + index]);
		formsToPack.truncate(0);
	}

	/** Gives the slot columns the capacity of the kind. */
	function extend():Void {
		QueryRead.extend(inputs, forms.capacity());
		asIs.resize(forms.capacity());
		cleaned.resize(forms.capacity());
	}

	/** The cleaned form kept with the memo in `slot`, made from the function it was made from (`madeFrom`). */
	public inline function cleanedOf(slot:Int):Null<IrFunction>
		return slot < cleaned.length ? cleaned[slot] : null;

	/**
	 * The cleaned form kept with the memo in `slot` when the memo was made from the function of version `input` and its inlining
	 * left that source as it was: the cleanup of the source alone, which an inlining that leaves it as it is again has too.
	 */
	public inline function cleanedSource(slot:Int, input:Int):Null<IrFunction>
		return madeFrom(slot, input) && asIs[slot] ? cleaned[slot] : null;

	/** Keeps `fn` as the cleaned form of the memo in `slot`, ended in this build or held. */
	public inline function keepCleaned(slot:Int, fn:IrFunction):Void
		cleaned[slot] = fn;

	/** Whether `fn` has a body that is not frozen, without decoding a packed or stored body. */
	public static inline function thawed(fn:IrFunction):Bool
		return !fn.bodyFrozen();

	/** Discards failed-build unpacked forms queued for packing, restores uncommitted in-place edge/source edits, and prunes rolled-back slots (`IrStageMemos.onRollback`). */
	public function onRollback():Void {
		formsToPack.truncate(0);
		undoEdgeEdits();
		pruneDropped(true);
	}

	/** Undoes uncommitted in-place edits made by `IrInliner.runFast` to `last.edges` and `last.sources`. */
	public function undoEdgeEdits():Void {
		var run = undoEdgeRun;
		if (run != null) {
			if (database.lastCommit == undoEdgeCommit) {
				var ids = undoEdgeIds, oldEdges = undoOldEdges, oldSources = undoOldSources;
				for (i in 0...ids.length) {
					var id = ids[i];
					run.edges[id] = oldEdges[i];
					run.sources[id] = oldSources[i];
				}
			}
			undoEdgeRun = null;
			undoEdgeIds.truncate(0);
			undoOldEdges.truncate(0);
			undoOldSources.truncate(0);
		}
	}

	/** Records the uncommitted in-place update of `last.edges[id]` and `last.sources[id]` so `onRollback` restores it. */
	public function beginEdgeEdits(last:IrInlineRun):Void {
		undoEdgeRun = last;
		undoEdgeCommit = database.lastCommit;
		undoEdgeIds.truncate(0);
		undoOldEdges.truncate(0);
		undoOldSources.truncate(0);
	}

	public inline function recordEdgeEdit(id:Int, oldEdge:Null<IrCallEdges>, oldSource:IrFunction):Void {
		undoEdgeIds.push(id);
		undoOldEdges.push(oldEdge);
		undoOldSources.push(oldSource);
	}

	var undoEdgeRun:Null<IrInlineRun> = null;
	var undoEdgeCommit = -1;
	final undoEdgeIds:Array<Int> = [];
	final undoOldEdges:Array<Null<IrCallEdges>> = [];
	final undoOldSources:Array<IrFunction> = [];

	/** How many unpacked inlined forms are currently queued for packing. */
	public inline function pendingPackCount():Int
		return formsToPack.length;

	/**
	 * Clears slot columns (`inputs`, `asIs`, `cleaned`) and reverse-dependency entries for any slot that `forms` or `callees`
	 * dropped during `QueryDatabase.sweep()` or rollback so swept slots never retain dead `IrFunction`s between builds. It
	 * reads every slot, so it does nothing when neither kind dropped a memo since it last ran; a rollback asks for the scan
	 * whatever was dropped (`rolledBack`).
	 */
	public function pruneDropped(rolledBack = false):Void {
		// `capacity` loads what a store holds lazily, which drops the memos it cannot keep: the counts are read after it.
		var cap = forms.capacity(), calleeCap = callees.capacity(), drops = forms.drops + callees.drops;
		if (drops == prunedDrops && !rolledBack) {
			if (database.checkReuse)
				for (slot in 0...(cleaned.length > cap ? cap : cleaned.length))
					if ((cleaned[slot] != null || inputs[slot] != 0) && forms.verifiedIn(slot) == 0)
						throw new InternalError('--check-reuse: the inliner holds metadata of slot $slot, which has no memo and was not dropped');
			return;
		}
		prunedDrops = drops;
		var limit = cleaned.length;
		if (limit > cap)
			limit = cap;
		for (slot in 0...limit)
			if ((cleaned[slot] != null || inputs[slot] != 0) && forms.verifiedIn(slot) == 0) {
				inputs[slot] = 0;
				asIs[slot] = false;
				cleaned[slot] = null;
			}
		var formRevLimit = formCallers.slotLimit();
		if (formRevLimit > cap)
			formRevLimit = cap;
		for (slot in 0...formRevLimit)
			if (formCallers.hasSlot(slot) && forms.verifiedIn(slot) == 0)
				formCallers.clearSlot(slot);
		var calleeRevLimit = calleeCallers.slotLimit();
		if (calleeRevLimit > calleeCap)
			calleeRevLimit = calleeCap;
		for (slot in 0...calleeRevLimit)
			if (calleeCallers.hasSlot(slot) && callees.verifiedIn(slot) == 0)
				calleeCallers.clearSlot(slot);
	}

	/** Removes retired object entries from `objectFacts` when the program's object table changes. */
	public function pruneDeadObjects(liveObjects:Map<String, IrObject>):Void {
		var dead:Null<Array<String>> = null;
		for (key => fact in objectFacts)
			if (fact.object != null && !liveObjects.exists(key)) {
				if (dead == null)
					dead = [];
				dead.push(key);
			}
		if (dead != null)
			for (key in dead)
				objectFacts.remove(key);
	}

	/** Where the memo keeps a body that is not frozen, or null when everything it keeps is (`--check-reuse`). */
	public function unfrozen():Null<String> {
		var run = lastRun(), published = run == null ? null : run.unfrozen();
		if (published != null)
			return published;
		for (slot in 0...cleaned.length) {
			var fn = cleaned[slot];
			if (fn != null && thawed(fn))
				return 'cleaned ${fn.name}';
			if (fn != null && forms.verifiedIn(slot) != 0 && !forms.value(slot).bodyFrozen())
				return 'inlined form ${fn.name}';
		}
		return null;
	}

	/** Forms with own unpacked bodies kept in `forms` during this build, packed between builds (`pack`). */
	final formsToPack:Array<IrInlinedForm> = [];

	/** Reusable per-run scratch arrays for `IrInliner` (object-holding arrays are truncated at run end). */
	public final scratch = new IrInlinerScratch();

	/** What the last run published (`runs`), or null before one. */
	public inline function lastRun():Null<IrInlineRun>
		return runs.value(0);

	/**
	 * Who read what, for the runs of one layout (`IrInliner.runFast`): by slot of `forms` and of `callees`, the ids of the functions
	 * whose memos read it; by fact of the stage's space, the ids whose memos read the source it names; and the ids whose memos read
	 * the fact of a walk-dependent form (`outImpure`, `callersOfImpure`). Made from the memos' reads, and kept up to date as a run
	 * computes memos again, while `indexed` is the layout it was made for; null while a run changes it, so a run that stops leaves
	 * none.
	 */
	public var indexed(default, null):Null<IrInlineLayout> = null;

	public final formCallers = new ReverseDepTable();
	public final calleeCallers = new ReverseDepTable();
	public var callersOfSource:Array<Null<Array<Int>>> = [];
	public var outImpure:Array<Bool> = [];
	public var callersOfImpure:Array<Int> = [];

	/** Releases transient inliner scratch buffers between requests. */
	public function releaseScratch():Void
		scratch.release();

	/** Estimated transient scratch bytes retained by `IrInlineQueries` outside `QueryDatabase`. */
	public function scratchBytes():Int
		return formsToPack.length * 8 + scratch.transientBytes();

	/** Lets go of every memo (`IrStageMemos.clear`). */
	public function clear():Void {
		forms.clear();
		callees.clear();
		runs.clear();
		inputs = [];
		asIs = [];
		cleaned = [];
		formsToPack.truncate(0);
		undoEdgeRun = null;
		undoEdgeIds.truncate(0);
		undoOldEdges.truncate(0);
		undoOldSources.truncate(0);
		objectFacts.clear();
		scratch.release();
		scratch.releaseFast();
		forgetIndex();
	}

	/** Lets go of who read what (`indexed`). */
	public function forgetIndex():Void {
		indexed = null;
		formCallers.clear();
		calleeCallers.clear();
		callersOfSource = [];
		outImpure = [];
		callersOfImpure = [];
	}

	/** Takes who read what as kept up to date for `layout` again, once a run has changed it (`changingIndex`). */
	public inline function indexFor(layout:IrInlineLayout):Void
		indexed = layout;

	/** Says that a run changes who read what: until it ends (`indexFor`), the index is for no layout. */
	public inline function changingIndex():Void
		indexed = null;

	static function addReverseEdge(table:Array<Null<Array<Int>>>, targetSlot:Int, callerId:Int, ordered:Bool):Void {
		if (targetSlot >= table.length)
			table.resize(targetSlot + 1 + (targetSlot >> 1));
		var list = table[targetSlot];
		if (list == null) {
			table[targetSlot] = [callerId];
			return;
		}
		var len = list.length;
		if (len > 0 && list[len - 1] == callerId)
			return;
		if (ordered || list.indexOf(callerId) < 0)
			list.push(callerId);
	}

	static function removeReverseEdge(table:Array<Null<Array<Int>>>, targetSlot:Int, callerId:Int):Void {
		if (targetSlot < 0 || targetSlot >= table.length)
			return;
		var list = table[targetSlot];
		if (list != null)
			list.remove(callerId);
	}

	/** Makes who read what (`indexed`) for `layout`, from the reads of its functions' memos, using flat CSR arrays. */
	public function buildReverseDeps(layout:IrInlineLayout, facts:Null<IrStageFacts>, sourceKind:Int,
			impureKind:Int):Void {
		var count = layout.slots.length, slots = layout.slots;
		callersOfSource = [];
		outImpure = [];
		outImpure.resize(count);
		callersOfImpure = [];
		for (i in 0...count)
			outImpure[i] = false;
		// Form and callee slots are dense: build CSR offsets and flat edge arrays in 2 passes (4 allocations total).
		var formCap = forms.capacity(),
			calleeCap = callees.capacity(),
			formIdx = forms.index,
			calleeIdx = callees.index,
			factsIdx = facts == null ? -1 : facts.index;
		var formOffsets:Array<Int> = [];
		formOffsets.resize(formCap + 1);
		var calleeOffsets:Array<Int> = [];
		calleeOffsets.resize(calleeCap + 1);
		for (callerId in 0...count) {
			var slot = slots[callerId];
			var n = forms.readsMade(slot);
			for (pos in 0...n) {
				var read = forms.readMade(slot, pos), kind = QueryRead.kind(read), target = QueryRead.key(read);
				if (kind == formIdx)
					formOffsets[target + 1]++;
				else if (kind == calleeIdx)
					calleeOffsets[target + 1]++;
				else if (facts != null && kind == factsIdx) {
					var k = facts.kindOf(target);
					if (k == sourceKind)
						addReverseEdge(callersOfSource, target, callerId, true);
					else if (k == impureKind && !outImpure[callerId]) {
						outImpure[callerId] = true;
						callersOfImpure.push(callerId);
					}
				}
			}
		}
		var formTotal = 0;
		for (s in 0...formCap) {
			formTotal += formOffsets[s + 1];
			formOffsets[s + 1] = formTotal;
		}
		var calleeTotal = 0;
		for (s in 0...calleeCap) {
			calleeTotal += calleeOffsets[s + 1];
			calleeOffsets[s + 1] = calleeTotal;
		}
		var formEdges:Array<Int> = [];
		formEdges.resize(formTotal);
		var calleeEdges:Array<Int> = [];
		calleeEdges.resize(calleeTotal);
		var formCursor = formOffsets.copy();
		var calleeCursor = calleeOffsets.copy();
		for (callerId in 0...count) {
			var slot = slots[callerId];
			var n = forms.readsMade(slot);
			for (pos in 0...n) {
				var read = forms.readMade(slot, pos), kind = QueryRead.kind(read), target = QueryRead.key(read);
				if (kind == formIdx) {
					var p = formCursor[target];
					formEdges[p] = callerId;
					formCursor[target] = p + 1;
				} else if (kind == calleeIdx) {
					var p = calleeCursor[target];
					calleeEdges[p] = callerId;
					calleeCursor[target] = p + 1;
				}
			}
		}
		formCallers.setCsr(formOffsets, formEdges);
		calleeCallers.setCsr(calleeOffsets, calleeEdges);
		indexed = layout;
	}

	public function removeCallerDeps(callerId:Int, slot:Int, facts:Null<IrStageFacts>, sourceKind:Int,
			impureKind:Int):Void {
		var formIdx = forms.index, calleeIdx = callees.index, factsIdx = facts == null ? -1 : facts.index;
		var n = forms.readsMade(slot);
		for (pos in 0...n) {
			var read = forms.readMade(slot, pos), of = QueryRead.kind(read), target = QueryRead.key(read);
			if (of == formIdx)
				formCallers.remove(target, callerId);
			else if (of == calleeIdx)
				calleeCallers.remove(target, callerId);
			else if (facts != null && of == factsIdx && facts.kindOf(target) == sourceKind)
				removeReverseEdge(callersOfSource, target, callerId);
		}
		if (outImpure[callerId]) {
			outImpure[callerId] = false;
			callersOfImpure.remove(callerId);
		}
	}

	public function addCallerDeps(callerId:Int, slot:Int, facts:Null<IrStageFacts>, sourceKind:Int, impureKind:Int,
			ordered:Bool):Void {
		var formIdx = forms.index, calleeIdx = callees.index, factsIdx = facts == null ? -1 : facts.index;
		var n = forms.readsMade(slot);
		if (n == 0)
			return;
		for (pos in 0...n) {
			var read = forms.readMade(slot, pos), of = QueryRead.kind(read), target = QueryRead.key(read);
			if (of == formIdx)
				formCallers.add(target, callerId, ordered);
			else if (of == calleeIdx)
				calleeCallers.add(target, callerId, ordered);
			else if (facts != null && of == factsIdx) {
				var k = facts.kindOf(target);
				if (k == sourceKind)
					addReverseEdge(callersOfSource, target, callerId, ordered);
				else if (k == impureKind && !outImpure[callerId]) {
					outImpure[callerId] = true;
					callersOfImpure.push(callerId);
				}
			}
		}
	}
}

/**
 * Compact reverse-dependency adjacency table backed by flat CSR arrays (`offsets` + `edges`) built once per layout, with
 * lazy per-slot mutable overrides for the few slots touched by `IrInliner.runFast`.
 */
private class ReverseDepTable {
	var offsets:Array<Int> = [];
	var edges:Array<Int> = [];
	var overrides:Null<Map<Int, Array<Int>>> = null;

	public function new() {}

	public function setCsr(offsets:Array<Int>, edges:Array<Int>):Void {
		this.offsets = offsets;
		this.edges = edges;
		this.overrides = null;
	}

	public function clear():Void {
		offsets = [];
		edges = [];
		overrides = null;
	}

	public inline function slotLimit():Int
		return offsets.length > 0 ? offsets.length - 1 : 0;

	public inline function hasSlot(slot:Int):Bool {
		var ov = overrides;
		if (ov != null && ov.exists(slot)) {
			var list = ov.get(slot);
			return list != null && list.length > 0;
		}
		return slot >= 0 && slot + 1 < offsets.length && offsets[slot + 1] > offsets[slot];
	}

	public function clearSlot(slot:Int):Void {
		var ov = overrides;
		if (ov == null) {
			ov = new Map<Int, Array<Int>>();
			overrides = ov;
		}
		ov.set(slot, []);
	}

	function ensureMutable(slot:Int):Array<Int> {
		var ov = overrides;
		if (ov == null) {
			ov = new Map<Int, Array<Int>>();
			overrides = ov;
		}
		var existing = ov.get(slot);
		if (existing != null)
			return existing;
		var list:Array<Int> = [];
		if (slot >= 0 && slot + 1 < offsets.length) {
			var start = offsets[slot], end = offsets[slot + 1], prev = -1;
			for (i in start...end) {
				var v = edges[i];
				if (v != prev) {
					prev = v;
					list.push(v);
				}
			}
		}
		ov.set(slot, list);
		return list;
	}

	public function add(slot:Int, callerId:Int, ordered:Bool):Void {
		var list = ensureMutable(slot), len = list.length;
		if (len > 0 && list[len - 1] == callerId)
			return;
		if (ordered || list.indexOf(callerId) < 0)
			list.push(callerId);
	}

	public function remove(slot:Int, callerId:Int):Void {
		if (!hasSlot(slot))
			return;
		var list = ensureMutable(slot);
		while (list.remove(callerId)) {}
	}

	public inline function forEach(slot:Int, @:escaping fn:(Int) -> Void):Void {
		var ov = overrides;
		if (ov != null) {
			var list = ov.get(slot);
			if (list != null) {
				for (caller in list)
					fn(caller);
				return;
			}
		}
		if (slot >= 0 && slot + 1 < offsets.length) {
			var start = offsets[slot], end = offsets[slot + 1], prev = -1;
			for (i in start...end) {
				var v = edges[i];
				if (v != prev) {
					prev = v;
					fn(v);
				}
			}
		}
	}
}

/** Per-run scratch arrays reused across warm `IrInliner.run` calls on a session's `IrInlineQueries`. */
private class IrInlinerScratch {
	public final idsByKey:Array<Int> = [];
	public final functions:Array<IrFunction> = [];
	public final done:Array<Null<IrBody>> = [];
	public final heldForms:Array<Null<IrInlinedForm>> = [];
	public final finished:Array<Bool> = [];
	public final splices:Array<Int> = [];
	public final slots:Array<Int> = [];
	public final calleeSlots:Array<Int> = [];
	public final sourceUnchanged:Array<Bool> = [];
	public final cleanedForms:Array<Null<IrFunction>> = [];
	public final edges:Array<Null<IrCallEdges>> = [];
	public final visiting:Array<Bool> = [];
	public final potential:Array<Bool> = [];

	public function new() {}

	/** Empties object-holding arrays at the end of `IrInliner.run` so no `IrFunction`/`IrBody` stays reachable. */
	public function release():Void {
		functions.truncate(0);
		done.truncate(0);
		heldForms.truncate(0);
		cleanedForms.truncate(0);
		edges.truncate(0);
	}

	public function transientBytes():Int
		return (functions.length + done.length + heldForms.length + cleanedForms.length + edges.length) * 8;

	public function releaseFast():Void {
		idsByKey.truncate(0);
		finished.truncate(0);
		splices.truncate(0);
		slots.truncate(0);
		calleeSlots.truncate(0);
		sourceUnchanged.truncate(0);
		visiting.truncate(0);
		potential.truncate(0);
	}

	/** `resize` fills what it adds with null, false or 0, so nothing is written again. */
	public function ensureFastCapacity(count:Int):Void {
		if (done.length < count) {
			done.resize(count);
			heldForms.resize(count);
			cleanedForms.resize(count);
		}
		if (finished.length < count) {
			finished.resize(count);
			splices.resize(count);
			sourceUnchanged.resize(count);
			visiting.resize(count);
			potential.resize(count);
		}
	}
}

/**
 * How much one caller may grow by inlining (docs/design/INLINING_AND_VALUE_TYPES.md, "The caller's budget"). A callee no larger than
 * the call it replaces is always admitted, however large the caller is: leaving it a call would make the caller larger. Others share
 * the room, which follows the caller's own size, so a small cold function does not become many times itself and a large one
 * (a panel's builder) does not grow at all. It reads the caller and the callees alone, so every build decides the same.
 */
private class IrInlineBudget {
	/** The most calls of a caller that may be inlined, not counting those that do not grow it. */
	static inline final MaxInlines = 48;

	/** A caller this large takes no callee that grows it. */
	static inline final MaxInstructions = 3000;

	/** The growth every caller may have; a larger caller may have one instruction for every `GrowthDivisor` of its own. */
	static inline final MinGrowth = 96;

	static inline final GrowthDivisor = 2;

	final room:Int;
	var instructions:Int;
	var growth = 0;
	var loopGrowth = 0;
	var inlines = 0;
	var lastKind = 0;
	var lastSize = 0;
	var loopBlocksChecked = false;
	var loopBlocks:Null<Array<Bool>> = null;

	public function new(caller:IrBody) {
		instructions = caller.instructionCount();
		var own = Math.trunc(instructions / GrowthDivisor);
		room = own > MinGrowth ? own : MinGrowth;
	}

	/** Whether nothing that grows the caller is admitted any more. */
	public inline function spent():Bool
		return inlines >= MaxInlines || instructions >= MaxInstructions;

	/**
	 * Whether the call at `row` of `body` (in block `blockIndex`) may take `callee`, a form that may be spliced there.
	 * `closure`: the call was one of a closure made in this body. Inlining a known closure or a callee given a fresh
	 * local object or closure removes an allocation or indirect closure call that scalar replacement or devirtualization
	 * then takes apart, so only the absolute limits hold for it and it does not burn the ordinary caller-growth room.
	 * A callee declared `inline` is likewise admitted past `room`, while still charging `growth` so callers with many
	 * `@:inline` expansions do not also pull in unbounded ordinary callees; tiny `inline` leaf accessors remain
	 * eligible past `MaxInlines` while still charging `growth` and respecting `MaxInstructions`. Small callees inside
	 * natural loops get a dedicated `loopGrowth` reserve so earlier cold/hinted inlines do not starve hot loops.
	 */
	public function admits(body:IrBody, blockIndex:Int, row:Int, callee:IrBody, closure:Bool):Bool {
		var size = callee.instructionCount();
		if (replacesCall(body, row, callee, size)) {
			lastKind = 0;
			lastSize = size;
			return true;
		}
		if (instructions >= MaxInstructions)
			return false;
		if (inlines >= MaxInlines) {
			if (isTinyLeafInline(callee, size)) {
				lastKind = 2;
				lastSize = size;
				return true;
			}
			return false;
		}
		if (closure || hasFreshLocalArgument(body, row)) {
			lastKind = 1;
			lastSize = size;
			return true;
		}
		if (callee.inlineHint || growth + size <= room) {
			lastKind = 2;
			lastSize = size;
			return true;
		}
		if (size <= IrInliner.SmallBudget && callee.blockCount() == 1 && loopGrowth + size <= room
			&& isInLoop(body, blockIndex)) {
			lastKind = 3;
			lastSize = size;
			return true;
		}
		return false;
	}

	/** Clears cached loop-block marks after a multi-block callee splits blocks in `body`. */
	public inline function onExpand():Void {
		loopBlocksChecked = false;
		loopBlocks = null;
	}

	/** Lazily marks blocks belonging to a natural loop so only callers hitting `room` pay for loop analysis. */
	function isInLoop(body:IrBody, blockIndex:Int):Bool {
		if (!loopBlocksChecked) {
			loopBlocksChecked = true;
			if (body.blockCount() > 1 && body.mayContain(IrOpcode.Jump)) {
				var scratch = IrPassScratch.worker();
				var graph = scratch.bodyGraph.reset(body);
				var loops = new compiler.ir.analysis.IrLoopForest(body, graph);
				if (loops.count() > 0) {
					var maxId = 0;
					for (b in 0...body.blockCount()) {
						var id = body.blockId(b);
						if (id >= maxId)
							maxId = id + 1;
					}
					var marks = [for (_ in 0...maxId) false];
					for (li in 0...loops.count())
						for (id in graph.order)
							if (loops.contains(li, id) && id < maxId)
								marks[id] = true;
					loopBlocks = marks;
				}
			}
		}
		var marks = loopBlocks;
		if (marks == null)
			return false;
		var id = body.blockId(blockIndex);
		return id >= 0 && id < marks.length && marks[id];
	}

	static function hasFreshLocalArgument(body:IrBody, row:Int):Bool {
		for (index in 0...body.operandCount(row)) {
			var operand = body.operand(row, index);
			var fresh = IrArgEscapeSummary.freshAllocation(body, operand, IrEscapeSroa.MAX_ARRAY_LEN);
			if (fresh.exists() && IrArgEscapeSummary.staysLocalBut(body, fresh, row))
				return true;
			if (isFreshLocalClosure(body, operand, row))
				return true;
		}
		return false;
	}

	/**
	 * Whether `value` is a closure created in `body` (seen through transparent casts) that stays local to `row`, so inlining
	 * `row` lets the inliner devirtualize its call and drop the closure allocation and any adapter.
	 */
	static function isFreshLocalClosure(body:IrBody, value:IrValueId, row:Int):Bool {
		var current = body.resolve(value);
		while (true) {
			var def = (current:Int) < body.valueLimit() ? body.definingRow(current) : -1;
			if (def < 0)
				return false;
			switch body.opcode(def) {
				case IrOpcode.Upcast, IrOpcode.ExactCast if (body.operandCount(def) == 1):
					current = body.resolve(body.operand(def, 0));
				case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
					return IrArgEscapeSummary.staysLocalBut(body, current, row);
				default:
					return false;
			}
		}
	}

	/**
	 * Whether `callee` is no larger than the call at `row`: a field's getter or setter, a constant, one operation
	 * on the arguments, or a 1-call constant-argument tail wrapper (like `HashMap.set` forwarding to `setEntry(..., true)`).
	 * `ConstVoid` emits zero instructions on every backend and is not counted. Allocations, checked casts, and
	 * non-trivial wrappers are excluded.
	 */
	static function replacesCall(body:IrBody, row:Int, callee:IrBody, size:Int):Bool {
		if (callee.blockCount() != 1)
			return false;
		var operands = body.operandCount(row);
		var limit = operands > 1 ? operands : 1;
		// At most `limit` real ops + 1 ConstVoid, or 1 Call + 2 scalar constants + 1 ConstVoid.
		var maxRows = (limit > 3 ? limit : 3) + 1;
		if (size > maxRows)
			return false;
		var constOps = 0, otherOps = 0, directCalls = 0, indirectCalls = 0;
		var term = callee.terminatorRow(0);
		var made = callee.firstRow(0);
		while (made >= 0 && made != term) {
			switch callee.opcode(made) {
				case IrOpcode.ConstVoid:
				case IrOpcode.ConstBool, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
					IrOpcode.ConstNull:
					constOps++;
				case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.MakeEnum, IrOpcode.StaticClosure,
					IrOpcode.InstanceClosure, IrOpcode.SafeCast, IrOpcode.ToDyn, IrOpcode.ToVirtual,
					IrOpcode.CNativeCall:
					return false;
				case IrOpcode.Call:
					directCalls++;
				case IrOpcode.MethodCall, IrOpcode.CallClosure:
					indirectCalls++;
				default:
					otherOps++;
			}
			made = callee.nextRow(made);
		}
		if (indirectCalls > 0)
			return indirectCalls == 1 && directCalls == 0 && otherOps == 0 && constOps == 0;
		if (directCalls > 0)
			return directCalls == 1 && otherOps == 0 && constOps <= 2;
		return constOps + otherOps <= limit;
	}

	/**
	 * A tiny single-block `inline`-hinted leaf accessor (e.g. `IrBody.output`, `IrBody.aux`, `TypedBody.poolAt`):
	 * zero calls, allocations, or casts, with at most 3 non-constant ops and 3 scalar constants. Still charges
	 * `growth` and respects `MaxInstructions`, so it never unlocks unrelated non-hint callees.
	 */
	static function isTinyLeafInline(callee:IrBody, size:Int):Bool {
		if (!callee.inlineHint || callee.blockCount() != 1 || size > 7)
			return false;
		var constOps = 0, otherOps = 0;
		var term = callee.terminatorRow(0);
		var made = callee.firstRow(0);
		while (made >= 0 && made != term) {
			switch callee.opcode(made) {
				case IrOpcode.ConstVoid:
				case IrOpcode.ConstBool, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat,
					IrOpcode.ConstNull:
					constOps++;
				case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.MakeEnum, IrOpcode.StaticClosure,
					IrOpcode.InstanceClosure, IrOpcode.SafeCast, IrOpcode.ToDyn, IrOpcode.ToVirtual,
					IrOpcode.Call, IrOpcode.MethodCall, IrOpcode.CallClosure, IrOpcode.CNativeCall:
					return false;
				default:
					otherOps++;
			}
			made = callee.nextRow(made);
		}
		return otherOps <= 3 && constOps <= 3;
	}

	/** Counts the last admitted callee as inlined, before its rows are the caller's. */
	public function take():Void {
		if (lastKind == 0)
			return;
		inlines++;
		instructions += lastSize;
		if (lastKind == 2)
			growth += lastSize;
		else if (lastKind == 3)
			loopGrowth += lastSize;
	}
}

/**
 * Inlines small callees into their callers. See docs/design/INLINING_AND_VALUE_TYPES.md.
 *
 * The pass never mutates a function it was given: cached IR is shared between compiles and transaction snapshots, so a
 * caller that changes is rebuilt as a new IrFunction and unchanged callers keep their identity. Decisions depend only
 * on IR content, never on the order of `program.functions`, so an incremental build matches a clean one.
 */
class IrInliner extends IrFactSource implements compiler.ir.passes.cleanup.IrCopyElision.IrCopyElisionCallees {
	/** What each function's source calls (`IrCallEdges`), which the call graph's components read. */
	@:processWide("a contribution's declaration, only ever read")
	public static final CALL_EDGES = new compiler.ir.reuse.IrContributionKey<IrCallEdges>("ir-call-edges",
		IrCallEdges.same, IrCallEdges.write,
		IrCallEdges.readStored);

	/** Instruction budget for a callee without an `inline` hint. */
	public static inline final SmallBudget = 24;

	/** Instruction budget for a callee declared `inline`. */
	public static inline final HintBudget = 96;

	/**
	 * Instruction budget for a callee without an `inline` hint when splicing exposes a fresh argument or result
	 * to escape SRoA (`allocationMaskOf`).
	 */
	public static inline final AllocationBudget = 48;

	/** Bit 30 follows the argument bits. The sign bit stays free for negative splice rules. */
	static inline final FreshResult = 1 << IrArgEscapeSummary.MAX_ARGUMENTS;

	static inline final MaxBlocks = 12;
	static inline final HintMaxBlocks = 48;
	static inline final MaxChainDepth = 24;

	/** The stage's name in the session's facts (its space), and its step of the call graph's components. */
	static inline final STAGE = "inliner";

	/**
	 * The inliner's non-singleton strongly connected components, keyed by function key (`key => componentLabel`); functions absent
	 * from the map are singleton components whose label is their own function key. A leaf function (`IrCallEdges.inert`, zero
	 * outgoing calls) can join or leave without changing any component.
	 */
	@:processWide("a step's declaration, only ever read")
	public static final COMPONENTS = IrStepKey.withValues("inliner-components", IrCallEdges.sameCalls, CALL_EDGES,
		compiler.ir.reuse.IrResultCodec.functionKeyMap(), IrCallEdges.inert,
		compiler.ir.reuse.IrWalkMemo.IrProviderDependency.IgnoresProviders);

	// The kinds of the stage's facts (`fact`), each keyed by a name. What a function's inlining reads of the program is these, what
	// it read of the callees it looked at (`IrInlineQueries.callees`) and their forms, so its memo holds while its source is the same
	// object and none of them changed.

	/** The settings every function's inlining depends on (the key is empty). */
	static inline final SETTINGS = 0;

	/** An object's description and direct subclasses (`objectText`), by the object's name. */
	static inline final OBJECT = 1;

	/** A function's source, which copy elision reads (`bodyOf`), as its version. */
	static inline final SOURCE = 2;

	/** That a function's form depends on where the walk made it (`impure`): a value never the same, so its memo never holds. */
	static inline final IMPURE = 3;

	final profile:TargetProfile;
	final program:IrProgram;
	final programIndex:IrProgramIndex;

	/**
	 * Every function has a number, its place in the program's functions (a name has one function, the last given), and the
	 * per-function state below is indexed by it: by `IrSymbol.functionKey`, the number of each function, -1 for a key that names none.
	 */
	final idsByKey:Array<Int>;

	final functions:Array<IrFunction>;

	/** By function id, its inlined form once inlined, null for one no caller may splice (`IrInlinedForm`); see `finished`. */
	final done:Array<Null<IrBody>>;

	/** By function id, the form its memo held, whose body `finishedForm` decodes into `done` when first read. */
	final heldForms:Array<Null<IrInlinedForm>>;

	var fastMode = false;
	var potential:Null<Array<Bool>> = null;
	var touchedIds:Null<Array<Int>> = null;

	/** By function id, whether it was inlined or its memo held in this compile. */
	final finished:Array<Bool>;

	/**
	 * By function id once finished, which calls may splice its form (`spliceRule`): 0 until worked out, 1 every call, 2 none, and
	 * a negative mask for calls with an eligible fresh argument or result (`allocationMaskOf`).
	 */
	final splices:Array<Int>;

	/** By function id, its slot in the session's kind of the stage (`IrInlineQueries.forms`), and in its kind of what a caller reads of it before its form (`callees`); only with a memo. */
	final slots:Array<Int>;

	final calleeSlots:Array<Int>;

	/** By function id, whether its inlined form is its source's encoding, unchanged. */
	final sourceUnchanged:Array<Bool>;

	/** By function id, its source body as copy elision reads it, in a compile that keeps no session (else the source's own). */
	final pristine:Array<Null<IrBody>> = [];

	/**
	 * By function id, its cleaned-up form when it is known before `run` cleans the forms up: the memo's, when it held, or when its
	 * inlining left the source it was made from as it is again; else the cleanup of the body the inlining edited, which no memo holds
	 * (the memo has its own compacted copy, or no copy when no caller may splice it).
	 */
	final cleanedForms:Array<Null<IrFunction>>;

	/**
	 * By function id, what its source calls (`IrCallEdges`): the call graph's edges, and the instructions of its source body for the
	 * screen of what may be inlined after the body is edited.
	 */
	final edges:Array<Null<IrCallEdges>>;
	var storedCallEdges:Null<compiler.ir.reuse.IrFunctionValues<IrCallEdges>> = null;

	/**
	 * Whether the functions' inlining edits their source bodies in place: in a compile that keeps no session, when no source has a
	 * value copy, so copy elision, which reads callees' source bodies, never runs; else only functions in `needsPristine` (value
	 * object callees and their transitive callees up to `IrCopyElision.MaxDepth + 1`) are edited on a copy.
	 */
	var ownsSources = false;

	/** By function id, whether copy elision may read its pristine source body (non-null only when `!memoizes && !ownsSources`). */
	var needsPristine:Null<Array<Bool>> = null;

	final visiting:Array<Bool>;
	final entryPoint:String;

	/** The most classes a method call's resolution looks at: the receiver's class and the classes that extend it. */
	static inline final MaxSubclassWalk = 256;

	/** The program's objects and the direct subclasses of each (for resolving a virtual call when every override agrees). */
	final table:IrObjectTable;

	/** The tables the cleanup passes reuse across functions. */
	final passScratch:IrPassScratch;

	/** Which function each class and method resolve to, shared with the other passes that resolve calls; obtained on first use. */
	var resolution:Null<IrMethodResolution> = null;

	/** The program's objects by name, and the direct subclasses of each: what an object fact describes (`OBJECT`). */
	final objects:Map<String, IrObject>;

	/** The value layouts and the inline enums' packet objects, which phi scalarization reads of an expanded call's value phi; obtained on first expansion. */
	var phiLayouts:Null<IrInlineValueLayout> = null;

	var packets:Null<compiler.core.Symbol.SymbolMap<Bool>> = null;

	final subclasses:Map<String, Array<String>>;

	final allowInline:Bool;

	/** What every function's inlining depends on, whatever it looks at (`SETTINGS`). */
	final settings:String;

	/** The session's memos, with the stage's (`queries`) and its facts; null in a compile that keeps no session, which reuses nothing. */
	final memos:Null<IrStageMemos>;

	final queries:Null<IrInlineQueries>;
	final facts:Null<IrStageFacts>;

	/** The function being inlined, innermost last, and whether its form depends on where the walk made it. */
	final frameIds:Array<Int> = [];

	final frameImpure:Array<Bool> = [];

	/** Parallel to `frameIds`: the objects each function being inlined has consulted so far. */
	final objectFrames:Array<Map<String, Bool>> = [];

	/** Cleared object maps kept for reuse across frames so each inlined function does not allocate one. */
	final objectFramePool:Array<Map<String, Bool>> = [];

	var depth = 0;

	/**
	 * By function id, a number for its strongly connected component in the call graph of the original bodies. In a session it is the
	 * number (`IrSymbol.functionKey`) of the lowest name among its members, which does not depend on the order a process numbers
	 * names in, so it stays the same between compiles and across a restart while that member does: it is what a caller reads of a
	 * component (`IrInlineCallee`). Inlining never goes into a call to a function of the caller's own component (a cycle):
	 * a function's inlined form then depends only on its own source and on the callees outside its component, not on where the walk
	 * happened to enter the cycle.
	 */
	var components:Array<Int> = [];

	/**
	 * The stage has the session's memos (`IrStageMemos`): what it keeps is frozen and memoized for the next compile, with what each
	 * function's inlining read. Without them there is no next compile, so it records none of it.
	 */
	final memoizes:Bool;

	/** The compile checks its reuse (`CompileOptions.checkReuse`): a function whose memo holds is inlined again and the two results must be equal. */
	final checkingMemo:Bool;

	/** Each inlined function goes through load/store forwarding and strength reduction, as the options ask. */
	final loadStoreForwarding:Bool;

	final strengthReduction:Bool;

	/**
	 * An inliner of `program`; with `last`, a run that inlines only what changed since that run (`runFast`), over its layout, with
	 * `edges` for the edges of the functions as they are now.
	 */
	function new(program:IrProgram, profile:TargetProfile, options:compiler.CompileOptions,
			stageMemos:Null<IrStageMemos>, ?passScratch:IrPassScratch, ?last:IrInlineRun,
			?lastLayout:IrInlineLayout, ?edges:Array<Null<IrCallEdges>>) {
		this.allowInline = options.inlining;
		this.loadStoreForwarding = options.loadStoreForwarding;
		this.strengthReduction = options.strengthReduction;
		this.checkingMemo = options.checkReuse;
		this.memoizes = stageMemos != null;
		var memos = stageMemos;
		this.memos = memos;
		var queries = memos == null ? null : memos.inliner();
		this.queries = queries;
		var fastMode = last != null && lastLayout != null && edges != null;
		this.fastMode = fastMode;
		var runScratch = queries != null ? queries.scratch : new IrInlinerScratch();
		this.passScratch = passScratch != null ? passScratch : new IrPassScratch();
		facts = memos == null ? null : memos.stageFacts;
		this.profile = profile;
		this.program = program;
		this.programIndex = IrProgramIndex.of(program);
		entryPoint = program.entryPoint;
		if (last != null && lastLayout != null && edges != null && queries != null && memos != null) {
			runScratch.ensureFastCapacity(program.functions.length);
			var localObjects = programIndex.objectsByName();
			var localSubclasses = programIndex.subclasses();
			// The layout's columns are only read: a key named since the run has no function of the program (`idOfKey`).
			this.idsByKey = last.idsByKey;
			this.functions = program.functions;
			this.done = runScratch.done;
			this.heldForms = runScratch.heldForms;
			this.finished = runScratch.finished;
			this.splices = runScratch.splices;
			this.slots = lastLayout.slots;
			this.calleeSlots = lastLayout.calleeSlots;
			this.sourceUnchanged = runScratch.sourceUnchanged;
			this.cleanedForms = runScratch.cleanedForms;
			this.edges = edges;
			this.visiting = runScratch.visiting;
			this.potential = runScratch.potential;
			this.components = lastLayout.components;
			this.settings = lastLayout.settings;
			this.objects = localObjects;
			this.subclasses = localSubclasses;
			this.table = new IrObjectTable(localObjects, localSubclasses);
			this.storedCallEdges = CALL_EDGES.of(memos);
			var knownFacts = facts;
			if (knownFacts != null)
				knownFacts.run(memos.database, STAGE, this);
		} else {
			runScratch.release();
			var localIdsByKey = runScratch.idsByKey;
			var localFunctions = runScratch.functions;
			var localDone = runScratch.done;
			var localHeldForms = runScratch.heldForms;
			var localFinished = runScratch.finished;
			var localSplices = runScratch.splices;
			var localSlots = runScratch.slots;
			var localCalleeSlots = runScratch.calleeSlots;
			var localSourceUnchanged = runScratch.sourceUnchanged;
			var localCleanedForms = runScratch.cleanedForms;
			var localEdges = runScratch.edges;
			var localVisiting = runScratch.visiting;
			for (fn in program.functions)
				fn.symbol.functionKey();
			IrPassScratch.filledInts(localIdsByKey, IrSymbol.functionKeysGiven(), -1);
			for (fn in program.functions) {
				var key = fn.symbol.functionKey(), known = localIdsByKey[key];
				if (known >= 0) {
					localFunctions[known] = fn;
					continue;
				}
				localIdsByKey[key] = localFunctions.length;
				localFunctions.push(fn);
			}
			var count = localFunctions.length;
			localDone.resize(count);
			for (i in 0...count)
				localDone[i] = null;
			localHeldForms.resize(count);
			for (i in 0...count)
				localHeldForms[i] = null;
			IrPassScratch.filledBools(localFinished, count, false);
			IrPassScratch.filledInts(localSplices, count, 0);
			if (!memoizes)
				pristine.resize(count);
			localCleanedForms.resize(count);
			for (i in 0...count)
				localCleanedForms[i] = null;
			IrPassScratch.filledBools(localSourceUnchanged, count, false);
			IrPassScratch.filledBools(localVisiting, count, false);
			if (queries != null) {
				var kind = queries.forms;
				kind.reserve(count, IrSymbol.functionKeysGiven());
				localSlots.resize(count);
				for (id in 0...count)
					localSlots[id] = kind.slotFor(localFunctions[id].symbol.functionKey());
			}
			var localObjects = programIndex.objectsByName();
			var localSubclasses = programIndex.subclasses();
			this.idsByKey = localIdsByKey;
			this.functions = localFunctions;
			this.done = localDone;
			this.heldForms = localHeldForms;
			this.finished = localFinished;
			this.splices = localSplices;
			this.slots = localSlots;
			this.calleeSlots = localCalleeSlots;
			this.sourceUnchanged = localSourceUnchanged;
			this.cleanedForms = localCleanedForms;
			this.edges = localEdges;
			this.visiting = localVisiting;
			// What every function's inlining depends on whatever it looks at. Each object's own description is not here: a memo records
			// the objects it consulted (`OBJECT`), so a change to one object does not invalidate the rest.
			this.settings = settingsText(entryPoint, profile, allowInline, loadStoreForwarding, strengthReduction);
			this.objects = localObjects;
			this.subclasses = localSubclasses;
			this.table = new IrObjectTable(localObjects, localSubclasses);
			computeComponents(program);
			var known = facts;
			if (memos != null && known != null && queries != null) {
				known.run(memos.database, STAGE, this);
				putCallees(memos.database, queries.callees);
			}
		}
	}

	static function settingsText(entryPoint:String, profile:TargetProfile, allowInline:Bool,
			loadStoreForwarding:Bool, strengthReduction:Bool):String
		return [
			entryPoint,
			"profile=" + profile.key(),
			"inline=" + allowInline,
			"loadstore=" + loadStoreForwarding,
			"strength=" + strengthReduction
		].join(";");

	/** Puts what a caller reads of each function before its form (`IrInlineQueries.callees`), as this compile has it. */
	function putCallees(database:QueryDatabase, kind:ComputedQueryKind<IrInlineCallee>):Void {
		var count = functions.length;
		kind.reserve(count, IrSymbol.functionKeysGiven());
		calleeSlots.resize(count);
		for (id in 0...count) {
			var fn = functions[id],
				key = fn.symbol.functionKey(),
				component = components[id],
				candidate = isCandidate(id),
				slot = kind.slotFor(key);
			calleeSlots[id] = slot;
			// What callers read of an unchanged callee is held without decoding its call edges or allocating parameter types.
			if (kind.verifiedIn(slot) != 0 && kind.value(slot).holdsFunction(component, candidate, fn)) {
				kind.hold(database, slot);
				continue;
			}
			var types = candidate ? parameterTypes(id) : null;
			kind.put(database, key, new IrInlineCallee(component, types));
		}
	}

	/**
	 * The call graph's components (`components`), from what each function's source calls (`edges`). In a session they are a step of
	 * its database (`IrWalkMemo`) whose summary of a function is its calls, kept while the program's functions and objects and what
	 * each function calls are as they were, so only an edit that changes a call works them out again.
	 */
	function computeComponents(program:IrProgram):Void {
		var memos = this.memos;
		if (memos == null) {
			var copies = false,
				count = functions.length,
				threads = count >= 64 ? compiler.ir.pipeline.IrFunctionStages.irThreads() : 1;
			if (threads > 1) {
				var read:Array<Null<IrCallEdges>> = [];
				read.resize(count);
				compiler.core.Parallel.forEachWith(count, threads, () -> 0,
					(index, _) -> read[index] = IrCallEdges.read(functions[index].encodedBody()));
				for (record in read)
					if (record != null) {
						if (record.copies)
							copies = true;
						edges.push(record);
					}
			} else {
				for (fn in functions) {
					var record = IrCallEdges.read(sourceBody(fn));
					if (record.copies)
						copies = true;
					edges.push(record);
				}
			}
			ownsSources = !memoizes && !copies;
			if (!memoizes && !ownsSources)
				markPristineCallees();
			components = strongComponents();
			return;
		}
		var step = COMPONENTS.of(memos),
			stored = CALL_EDGES.of(memos),
			read = (fn:IrFunction) -> stored.made(fn, callEdges),
			kept = step.kept(memos.database, program, functions, [], [], read);
		storedCallEdges = stored;
		edges.resize(functions.length);
		if (kept != null) {
			var expanded = expandComponents(kept);
			if (checkingMemo && expanded.join(",") != strongComponents().join(","))
				throw new InternalError("--check-reuse: the inliner's components differ from its call graph's");
			components = expanded;
			return;
		}
		var prev = step.previousResult(),
			wholeChanged = step.wholeChanged();
		step.begin(memos.database);
		for (index in 0...functions.length)
			edges[index] = step.summary(functions[index]);
		if (prev != null && !wholeChanged && canKeepComponents(prev, step)) {
			var expanded = expandComponents(prev);
			if (checkingMemo && expanded.join(",") != strongComponents().join(","))
				throw new InternalError("--check-reuse: the inliner's incremental components differ from its call graph's");
			step.end(memos.database, prev);
			components = expanded;
			return;
		}
		memos.inliner().tarjanRuns++;
		var made = strongComponents();
		step.end(memos.database, extractNonSingletons(made));
		components = made;
	}

	/** Expands a key-indexed map of non-singleton SCC members into a position-indexed `components` array for `functions`. */
	function expandComponents(nonSingletons:Map<Int, Int>):Array<Int> {
		var count = functions.length, out:Array<Int> = [];
		out.resize(count);
		for (id in 0...count) {
			var key = functions[id].symbol.functionKey(),
				label = nonSingletons.get(key);
			out[id] = label != null ? label : key;
		}
		return out;
	}

	/** Extracts only non-singleton SCC members (`key => label`, including the representative) from a position-indexed array. */
	function extractNonSingletons(labels:Array<Int>):Map<Int, Int> {
		var result:Map<Int, Int> = [];
		for (id in 0...labels.length) {
			var key = functions[id].symbol.functionKey(), label = labels[id];
			if (label != key) {
				result.set(key, label);
				result.set(label, label);
			}
		}
		return result;
	}

	/**
	 * Whether the previous non-singleton SCC map `prev` still holds after a small set of singleton functions changed call edges:
	 * when tables and non-leaf membership are unchanged (`!wholeChanged`), every changed function was a singleton in `prev`, and
	 * none of them can reach itself through a non-trivial path in the current call graph, no SCC was split or merged.
	 */
	function canKeepComponents(prev:Map<Int, Int>,
			step:compiler.ir.reuse.IrWalkMemo<IrCallEdges, Map<Int, Int>>):Bool {
		var changed:Array<Int> = [];
		for (id in 0...functions.length) {
			var key = functions[id].symbol.functionKey();
			if (step.functionChanged(key)) {
				if (prev.exists(key) || changed.length >= 16)
					return false;
				changed.push(id);
			}
		}
		var maxVisits = 512;
		for (start in changed) {
			var visited = new Map<Int, Bool>(),
				queue:Array<Int> = [],
				head = 0;
			function enqueueTargets(from:Int):Bool {
				var record = edgesOf(from);
				for (site in record.sites) {
					var target = if (site >= 0) {
						functionId(site);
					} else {
						var method = -site - 1,
							callee = resolveMethod(record.receivers[method], record.methods[method]);
						callee == null ? -1 : idOfName(callee);
					};
					if (target < 0)
						continue;
					if (target == start) {
						if (from != start)
							return false;
						continue;
					}
					if (!visited.exists(target)) {
						visited.set(target, true);
						if (queue.length >= maxVisits)
							return false;
						queue.push(target);
					}
				}
				return true;
			}
			if (!enqueueTargets(start))
				return false;
			while (head < queue.length)
				if (!enqueueTargets(queue[head++]))
					return false;
		}
		return true;
	}

	function edgesOf(id:Int):IrCallEdges {
		var known = edges[id];
		if (known != null)
			return known;
		var stored = storedCallEdges,
			fn = functions[id],
			made = stored != null ? stored.made(fn, callEdges) : IrCallEdges.read(sourceBody(fn));
		edges[id] = made;
		return made;
	}

	/** What `fn`'s source calls. */
	function callEdges(fn:IrFunction):IrCallEdges
		return IrCallEdges.read(sourceBody(fn));

	/** Tarjan's algorithm over the call edges of the original bodies: each function's component, numbered as `components` says. */
	function strongComponents():Array<Int> {
		var count = functions.length, targets:Array<Array<Int>> = [], memos = this.memos;
		for (id in 0...count) {
			var calls:Array<Int> = [], record = edgesOf(id);
			for (site in record.sites)
				if (site >= 0) {
					var target = functionId(site);
					if (target >= 0)
						calls.push(target);
				} else {
					var method = -site - 1,
						callee = resolveMethod(record.receivers[method], record.methods[method]),
						target = callee == null ? -1 : idOfName(callee);
					if (target >= 0)
						calls.push(target);
				}
			targets.push(calls);
		}
		var order:Array<Int> = [for (_ in 0...count) -1],
			low:Array<Int> = [for (_ in 0...count) 0],
			onStack:Array<Bool> = [for (_ in 0...count) false],
			labels:Array<Int> = [for (_ in 0...count) 0],
			stack:Array<Int> = [],
			members:Array<Int> = [],
			counter = 0;
		for (root in 0...count) {
			if (order[root] >= 0)
				continue;
			var path:Array<Int> = [root], cursors:Array<Int> = [0];
			order[root] = counter;
			low[root] = counter;
			counter++;
			stack.push(root);
			onStack[root] = true;
			while (path.length > 0) {
				var node = path[path.length - 1],
					cursor = cursors[cursors.length - 1],
					calls = targets[node];
				if (cursor < calls.length) {
					cursors[cursors.length - 1] = cursor + 1;
					var next = calls[cursor];
					if (order[next] < 0) {
						order[next] = counter;
						low[next] = counter;
						counter++;
						stack.push(next);
						onStack[next] = true;
						path.push(next);
						cursors.push(0);
					} else if (onStack[next] && order[next] < low[node])
						low[node] = order[next];
				} else {
					if (low[node] == order[node]) {
						var member:Int, label = -1, labelName = "";
						members.truncate(0);
						do {
							var popped = stack.pop();
							if (popped == null)
								throw new InternalError("Strongly connected component stack emptied before its root");
							member = popped;
							onStack[member] = false;
							members.push(member);
							if (memos == null) {
								if (label < 0 || member < label)
									label = member;
							} else {
								var symbol = functions[member].symbol;
								if (label < 0 || symbol.name < labelName) {
									label = symbol.functionKey();
									labelName = symbol.name;
								}
							}
						} while (member != node);
						for (each in members)
							labels[each] = label;
					}
					path.pop();
					cursors.pop();
					if (path.length > 0) {
						var parent = path[path.length - 1];
						if (low[node] < low[parent])
							low[parent] = low[node];
					}
				}
			}
		}
		return labels;
	}

	/**
	 * Whether the inliner reads the same of the classes `now` as of `last`: the same classes in the same order, each described alike
	 * (`describe`), so that every class fact has the value it had. A class that gains a field the description leaves out is alike.
	 */
	static function describedAlike(last:Array<IrObject>, now:Array<IrObject>):Bool {
		if (last.length != now.length)
			return false;
		for (index in 0...now.length) {
			var before = last[index], object = now[index];
			if (before != object
				&& !compiler.ir.Ir.IrObjectTools.sameShape(before, object) && describe(before) != describe(object))
				return false;
		}
		return true;
	}

	/** Include every field storage fact consulted by scalar replacement and load/store forwarding. */
	static function describe(object:IrObject):String {
		var out = new StringBuilder();
		out.append(object.name);
		out.appendChar("<".code);
		out.append('${object.base}');
		out.appendChar(":".code);
		out.append(object.isValue ? "true" : "false");
		out.appendChar(":".code);
		for (index in 0...object.methods.length) {
			if (index > 0)
				out.appendChar(",".code);
			var method = object.methods[index];
			out.append(method.name);
			out.appendChar("=".code);
			out.append('${method.functionName}');
		}
		out.appendChar(":".code);
		var wroteField = false;
		for (field in object.fields) {
			if (object.isValue
				|| field.nativeLayout != null
				|| IrTypeTools.declaresWidth(field.type)
				|| (switch (IrTypeTools.valueType(field.type)) {
					case F32: true;
					default: false;
				})) {
				if (wroteField)
					out.appendChar(",".code);
				wroteField = true;
				out.append(field.name);
				out.appendChar("=".code);
				out.append(IrTypeIdentity.text(field.type));
				var native = field.nativeLayout;
				if (native != null) {
					out.append(":native=");
					out.append('${native.offset}');
					out.appendChar(":".code);
					out.append('${native.size}');
					out.appendChar(":".code);
					out.append('${native.alignment}');
					out.appendChar(":".code);
					out.append('${native.signed}');
					out.appendChar(":".code);
					out.append('${native.inlineRecord}');
				}
			}
		}
		return out.toString();
	}

	/** What an object fact says of `name`: its description and its direct subclasses; an object not in the program has its own. */
	function objectText(name:String):String {
		var object = objects.get(name);
		if (object == null)
			return "absent " + name;
		var text = describe(object), children = subclasses.get(name);
		if (children != null) {
			var sorted = children.copy();
			std.Comparison.sort(sorted);
			text += ">" + sorted.join(",");
		}
		return text;
	}

	/**
	 * Inlines `program`'s functions as `options` ask (the defaults, without them: every pass on, no reuse checks), replaces every
	 * function that had a call inlined and returns the names whose inlined form differs from the one published by the previous
	 * compile. Those functions must be re-lowered and patched even when their own source did not change, because a callee they
	 * inlined did. With `stageMemos`, the session's, a function whose memo holds (`IrInlineQueries`) is not inlined again: its forms
	 * are the memo's, and this compile's are published for the next (`IrInlineQueries.runs`, written in the build's transaction);
	 * without them nothing is memoized or published, and every function counts as changed.
	 * Passing `changes` opts into the stage list's borrowing contract: detach the published list before mutating it.
	 *
	 * The stage runs on bodies (docs/design/IR_CORE_COLUMNS.md): each function is encoded when it is first inlined, inlined,
	 * forwarded, reduced and cleaned up in place, and frozen at the end: `program.functions` holds each as its body
	 * (`IrFunction.ofBody`), which the HashLink lowering reads, decoded only for what still reads objects.
	 */
	public static function run(program:IrProgram, profile:TargetProfile, ?options:compiler.CompileOptions,
			?instrument:IrInstrumentationScope, ?stageMemos:IrStageMemos,
			?passScratch:IrPassScratch, ?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges):Array<String> {
		var settings = options == null ? new compiler.CompileOptions() : options;
		var received = changes == null ? 0 : changes.producer;
		if (stageMemos != null && !settings.checkReuse && instrument == null) {
			var fastResult = runFast(program, profile, settings, stageMemos, passScratch, changes);
			if (fastResult != null)
				return fastResult;
		}
		if (changes != null)
			changes.clear();
		var inliner = new IrInliner(program, profile, settings, stageMemos, passScratch),
			inputFunctions = program.functions,
			unique = inliner.functions.length == inputFunctions.length,
			output:Null<Array<IrFunction>> = null,
			changed:Array<String> = [];
		// Only a compile with the session's memos compiles on this state again and reads what this one published; one without them
		// publishes nothing, so the forms the stages after the inliner replace are not held to the end of the build. By function id,
		// each filled in below.
		var queries = inliner.queries,
			last = queries == null ? null : queries.lastRun(),
			published:Null<Array<IrFunction>> = queries == null ? null : inliner.functions.copy(),
			instrumentedFrom:Null<Array<IrFunction>> = (queries == null
				|| instrument == null) ? null : inliner.functions.copy(),
			scope = instrument == null ? null : instrument.key();
		// Every function is inlined before any is cleaned up: a caller inlines a callee's form before its cleanup, which edits it.
		var threads = compiler.ir.pipeline.IrFunctionStages.irThreads();
		if (!inliner.memoizes && unique && inputFunctions.length >= 64)
			inliner.finishColdWaves(threads);
		else if (inliner.memoizes && unique && threads > 1 && inputFunctions.length >= 64)
			inliner.finishMemoizedWaves(threads);
		for (id in 0...inliner.functions.length)
			inliner.finish(id);
		var preCleaned:Null<Array<Null<IrFunction>>> = null;
		if (unique && threads > 1 && inputFunctions.length >= 64) {
			var pendingIds:Array<Int> = [],
				pendingBodies:Array<IrBody> = [];
			for (index in 0...inputFunctions.length)
				if (inliner.cleanedForms[index] == null) {
					var inlined = inliner.finishedForm(index);
					if (inlined != null) {
						pendingIds.push(index);
						pendingBodies.push(inlined);
					}
				}
			if (pendingIds.length >= 64) {
				var results:Array<Null<IrFunction>> = [];
				results.resize(inputFunctions.length);
				if (inliner.memoizes) {
					var editedBodies:Array<Null<IrBody>> = [];
					editedBodies.resize(pendingIds.length);
					compiler.core.Parallel.forEachWith(pendingIds.length, threads, () -> IrPassScratch.worker(),
						(pos, scratch) -> {
							var index = pendingIds[pos];
							var edited = inliner.cleanUpUnfrozen(inputFunctions[index], pendingBodies[pos], scratch);
							editedBodies[pos] = edited == null ? null : edited.prepareForRetention(scratch.bodyBuilder);
						});
					for (pos in 0...pendingIds.length) {
						var index = pendingIds[pos], edited = editedBodies[pos];
						results[index] = edited == null ? inputFunctions[index] : IrFunction.ofBody(edited.freeze(true,
							inliner.passScratch.bodyBuilder), inputFunctions[index]);
					}
				} else {
					compiler.core.Parallel.forEachWith(pendingIds.length, threads, () -> IrPassScratch.worker(),
						(pos, scratch) -> {
							var index = pendingIds[pos];
							results[index] = inliner.cleanUpWith(inputFunctions[index], pendingBodies[pos],
								scratch);
						});
				}
				preCleaned = results;
			}
		}
		var sameLayout = last != null && unique && last.sentRun != 0 && last.published.length == inputFunctions.length;
		var changedIds:Null<Array<Int>> = sameLayout ? [] : null;
		for (index in 0...inputFunctions.length) {
			var fn = inputFunctions[index],
				key = fn.symbol.functionKey(),
				id = unique ? index : inliner.idOfKey(key),
				result:IrFunction;
			// Keep inlining decisions based on the original post-inline bodies. Removing dead values in a memoized callee
			// would otherwise change the caller's budget and can introduce new allocations through a different expansion.
			var pre = preCleaned == null ? null : preCleaned[index],
				early = pre != null ? null : inliner.cleanedForms[id],
				inlined = pre == null && early == null ? inliner.finishedForm(id) : null;
			if (pre != null)
				result = pre;
			else if (early != null)
				result = early;
			else if (inlined != null)
				result = inliner.cleanUp(fn, inlined);
			else
				throw new InternalError('The inline memo of ${fn.name} keeps neither its inlined form nor its cleaned one');
			var cleaned = result, lastId = -1, previous:Null<IrFunction> = null;
			if (last != null) {
				lastId = last.idOf(key);
				if (lastId >= 0)
					previous = last.published[lastId];
				if (sameLayout && lastId != index) {
					sameLayout = false;
					changedIds = null;
				}
			}
			// Probes go in after inlining, into the published form only: a caller that inlines this function inlines it
			// without them. The last run's instrumented form holds while it was made from this cleaned form, in this scope.
			if (instrument != null) {
				var from = last == null || last.scope != scope ? null : last.instrumentedFrom;
				if (from != null && lastId >= 0 && from[lastId] == result && previous != null)
					result = previous;
				else {
					if (inliner.memos != null)
						inliner.memos.unpack(result);
					result = IrInstrumentation.apply(result, instrument);
				}
				if (instrumentedFrom != null)
					instrumentedFrom[id] = cleaned;
			}
			if (previous != null && previous != result) {
				if (inliner.memos != null)
					inliner.memos.unpack(previous);
				// Generated functions (initializers, the entry) are rebuilt on every compile; only different code counts.
				if (IrFunctionStateEquality.same(previous, result)) {
					result = previous;
					// The next compile then finds the published form itself and compares nothing.
					if (instrument == null)
						cleaned = previous;
				} else {
					changed.push(fn.name);
					if (changedIds != null)
						changedIds.push(index);
				}
			} else if (previous == null) {
				changed.push(fn.name);
				if (changedIds != null)
					changedIds.push(index);
			}
			inliner.keepCleaned(id, cleaned);
			if (inliner.memos != null && result != cleaned && result != fn && result != previous)
				inliner.memos.keptFunction(fn, result);
			if (result != fn) {
				if (output == null)
					output = inputFunctions.copy();
				output[index] = result;
			} else if (output != null)
				output[index] = result;
			if (published != null)
				published[id] = result;
		}
		if (output != null)
			program.functions = output;
		var memos = inliner.memos;
		if (queries != null && memos != null && published != null) {
			if (last != null) {
				if (!sameLayout) {
					queries.forms.markSweepNeeded();
					queries.callees.markSweepNeeded();
				}
				if (last.layout == null || last.layout.objects != program.objects)
					queries.pruneDeadObjects(inliner.objects);
			}
			// The next build may start from this run when it made or checked the memo of every function as given, once each.
			var runNumber = memos.nextRun();
			var layout = !inliner.checkingMemo && instrument == null && unique
				? new IrInlineLayout(inliner.slots.copy(), inliner.calleeSlots.copy(), inliner.components.copy(),
				program.objects.copy(), program.enums.copy(), inliner.settings, queries) : null;
			queries.runs.write(0, new IrInlineRun(inliner.idsByKey.copy(), inliner.functions.copy(), published,
				instrumentedFrom, scope, layout, layout == null ? [] : inliner.edges.copy(), received, runNumber));
			if (changes != null && unique) {
				if (sameLayout && last != null)
					changes.produced(runNumber, last.sentRun, changedIds, program.functions.length);
				else if (last != null && last.sentRun != 0)
					changes.diffOutputs(runNumber, last.sentRun, last.published, program.functions,
						program.functions.length);
				else
					changes.produced(runNumber, 0, null, program.functions.length);
			}
			queries.forgetIndex();
			queries.scratch.release();
			queries.scratch.releaseFast();
		}
		return changed;
	}

	static function sameEnumArray(left:Array<IrEnum>, right:Array<IrEnum>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (i in 0...left.length)
			if (left[i] != right[i] && !compiler.ir.IrDeclarationEquality.sameEnum(left[i], right[i]))
				return false;
		return true;
	}

	/** The stage list detaches a borrowed baseline before any writer or list exit. Standalone callers own their list. */
	static function publishFast(program:IrProgram, memos:IrStageMemos, output:Array<IrFunction>, borrow:Bool):Void {
		if (borrow)
			memos.borrowedBaseline = output;
		program.functions = borrow ? output : output.copy();
	}

	/**
	 * Inlines only what changed since the last run (`IrInlineQueries.lastRun`) when the program may start from it: the run left a
	 * layout (`IrInlineRun.layout`) of the same functions in the same order, under the same settings, objects and enums, no rollback
	 * since dropped memos in its slots, and few functions changed, none of them in what it calls. The functions whose source changed,
	 * those whose memos read what changed of them (`IrInlineQueries.indexed`) or depend on the walk, and the callers their forms
	 * reach are inlined again; the rest are the run's. Returns null when the program may not start from it.
	 */
	static function runFast(program:IrProgram, profile:TargetProfile, options:compiler.CompileOptions,
			stageMemos:IrStageMemos, passScratch:Null<IrPassScratch>,
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>):Null<Array<String>> {
		var queries = stageMemos.inliner(),
			last = queries.lastRun(),
			inputFunctions = program.functions,
			count = inputFunctions.length,
			db = stageMemos.database;
		if (last == null)
			return null;
		var layout = last.layout;
		if (layout == null || count == 0 || last.sources.length != count || !layout.slotsHeld(queries)
			|| queries.forms.hasGrown() || queries.callees.hasGrown())
			return null;
		var wantSettings = settingsText(program.entryPoint, profile, options.inlining, options.loadStoreForwarding,
			options.strengthReduction);
		if (layout.settings != wantSettings
			|| !sameEnumArray(layout.enums, program.enums)
			|| !describedAlike(layout.objects, program.objects))
			return null;
		var maxDirty = count >> 4;
		if (maxDirty < 16)
			maxDirty = 16;
		// A function changed when it is not the run's, or when its memo was not made from it: the run is undone with a build that is
		// not taken, its memos are not, so after one they may be that build's.
		var dirty:Array<Int> = [], prevInput = last.sources, slots = layout.slots;
		var received = changes == null ? 0 : changes.producer;
		var fastCandidates = (changes != null && changes.previous != 0 && changes.previousPositions == null
			&& changes.previous == last.receivedRun)
			? changes.current : null;
		var scanFrom = changes != null && fastCandidates != null ? changes.prefix : 0;
		if (fastCandidates != null)
			for (i in fastCandidates) {
				if (i >= scanFrom)
					break;
				var fn = inputFunctions[i];
				if (fn != prevInput[i] || !queries.madeFrom(slots[i], fn.version)) {
					if (dirty.length >= maxDirty || fn.symbol.functionKey() != prevInput[i].symbol.functionKey())
						return null;
					dirty.push(i);
				}
			}
		for (i in scanFrom...count) {
			var fn = inputFunctions[i];
			if (fn != prevInput[i] || !queries.madeFrom(slots[i], fn.version)) {
				if (dirty.length >= maxDirty || fn.symbol.functionKey() != prevInput[i].symbol.functionKey())
					return null;
				dirty.push(i);
			}
		}
		var facts = stageMemos.stageFacts;
		if (queries.indexed != layout)
			queries.buildReverseDeps(layout, facts, SOURCE, IMPURE);
		if (dirty.length == 0 && queries.callersOfImpure.length == 0) {
			// The last run holds as it is.
			publishFast(program, stageMemos, last.published, changes != null);
			facts.markStageLive(db, STAGE);
			if (changes != null) {
				if (last.sentRun != 0)
					changes.produced(last.sentRun, last.sentRun, [], count);
				else
					changes.clear();
			}
			return [];
		}
		var nextDirtyEdges:Array<IrCallEdges> = [];
		var stored = CALL_EDGES.of(stageMemos);
		var callsChanged = false;
		for (d in dirty) {
			var nextFn = inputFunctions[d];
			var nextBody = nextFn.encodedBody();
			nextFn.freezeBody(passScratch != null ? passScratch.bodyBuilder : null);
			var nextEdge = IrCallEdges.read(nextBody);
			var prevEdge = last.edges[d];
			if (prevEdge == null)
				prevEdge = stored.made(prevInput[d], fn -> IrCallEdges.read(fn.encodedBody()));
			if (!IrCallEdges.sameCalls(prevEdge, nextEdge)) {
				if (dirty.length > 16)
					return null;
				callsChanged = true;
			}
			nextDirtyEdges.push(nextEdge);
		}
		if (callsChanged) {
			// Verify that the changed call edges preserve every Tarjan SCC in `layout.components`:
			// removed edges must cross distinct components, and added edges must not create a path back to `d`'s component.
			var comps = layout.components,
				idsByKey = last.idsByKey,
				resolution:Null<IrMethodResolution> = null;
			function resolveTargets(record:IrCallEdges):Array<Int> {
				var out:Array<Int> = [];
				for (site in record.sites) {
					if (site >= 0) {
						var key = IrSymbol.at(site).givenFunctionKey();
						var target = key >= 0 && key < idsByKey.length ? idsByKey[key] : -1;
						if (target >= 0)
							out.push(target);
					} else {
						var resolved = resolution;
						if (resolved == null) {
							resolved = IrMethodResolution.of(IrProgramIndex.of(program));
							resolution = resolved;
						}
						var method = -site - 1,
							receiver = record.receivers[method],
							typeName = switch receiver {
								case Obj(nameSym): nameSym.name();
								default: null;
							},
								callee = (typeName == null
								|| resolved.subtreeSizeReadOnly(typeName) > MaxSubclassWalk) ? null
								: resolved.uniqueImplementationReadOnly(typeName, record.methods[method]);
						if (callee != null) {
							var sym = IrSymbol.known(callee);
							if (sym != null) {
								var key = sym.givenFunctionKey();
								var target = key >= 0 && key < idsByKey.length ? idsByKey[key] : -1;
								if (target >= 0)
									out.push(target);
							}
						}
					}
				}
				return out;
			}
			var dirtyIdx = new Map<Int, Int>();
			for (k in 0...dirty.length)
				dirtyIdx.set(dirty[k], k);
			for (k in 0...dirty.length) {
				var d = dirty[k],
					prevE = last.edges[d] ?? stored.made(prevInput[d], fn -> IrCallEdges.read(fn.encodedBody())),
					nextE = nextDirtyEdges[k];
				if (IrCallEdges.sameCalls(prevE, nextE))
					continue;
				var myComp = comps[d],
					prevTargets = resolveTargets(prevE),
					nextTargets = resolveTargets(nextE);
				for (t in prevTargets)
					if (nextTargets.indexOf(t) < 0 && comps[t] == myComp)
						return null;
				var added:Array<Int> = [];
				for (t in nextTargets)
					if (prevTargets.indexOf(t) < 0 && t != d && comps[t] != myComp && added.indexOf(t) < 0)
						added.push(t);
				if (added.length > 0) {
					var visited = new Map<Int, Bool>(),
						queue = added.copy(),
						head = 0;
					for (t in added)
						visited.set(t, true);
					while (head < queue.length) {
						if (queue.length > 64)
							return null;
						var u = queue[head++];
						var dk = dirtyIdx.get(u);
						var uEdge = dk != null ? nextDirtyEdges[dk] : (last.edges[u] ?? stored.made(prevInput[u],
							fn -> IrCallEdges.read(fn.encodedBody())));
						for (v in resolveTargets(uEdge)) {
							if (comps[v] == myComp)
								return null;
							if (!visited.exists(v)) {
								visited.set(v, true);
								queue.push(v);
							}
						}
					}
				}
			}
		}
		// Update `last.edges` and `last.sources` in place (avoiding 2 full-program array copies per warm edit),
		// with an uncommitted undo log restored by `IrInlineQueries.onRollback()` if this build fails or rolls back.
		var edges = last.edges, sources = prevInput;
		queries.beginEdgeEdits(last);
		for (k in 0...dirty.length) {
			var d = dirty[k];
			queries.recordEdgeEdit(d, edges[d], sources[d]);
			edges[d] = nextDirtyEdges[k];
			sources[d] = inputFunctions[d];
		}

		var inliner = new IrInliner(program, profile, options, stageMemos, passScratch, last, layout, edges);
		var touchedIds:Array<Int> = [];
		inliner.touchedIds = touchedIds;
		var potential = inliner.potential;
		if (potential == null) {
			queries.undoEdgeEdits();
			return null;
		}
		var potentialIds:Array<Int> = [];
		inline function addPotential(id:Int):Void {
			if (!potential[id]) {
				potential[id] = true;
				potentialIds.push(id);
			}
		}
		// Adds the callers that the forms of `potentialIds`, from `head` on, reach.
		function addCallers(head:Int):Void {
			while (head < potentialIds.length) {
				var slot = slots[potentialIds[head++]];
				queries.formCallers.forEach(slot, caller -> addPotential(caller));
			}
		}

		var callees = queries.callees,
			forms = queries.forms,
			components = layout.components,
			calleeSlots = layout.calleeSlots,
			calleeCallers = queries.calleeCallers,
			callersOfSource = queries.callersOfSource,
			formCallers = queries.formCallers,
			space = inliner.space;
		var seeds:Array<Int> = [];
		for (d in dirty) {
			seeds.push(d);
			var fn = inputFunctions[d],
				key = fn.symbol.functionKey(),
				component = components[d],
				candidate = inliner.isCandidate(d),
				cSlot = calleeSlots[d];
			var calleeChanged = false;
			if (callees.verifiedIn(cSlot) != 0 && callees.value(cSlot).holdsFunction(component, candidate, fn)) {
				callees.hold(db, cSlot);
			} else {
				calleeChanged = true;
				callees.put(db, key, new IrInlineCallee(component, candidate ? inliner.parameterTypes(d) : null));
			}
			if (calleeChanged)
				calleeCallers.forEach(cSlot, caller -> seeds.push(caller));
			var srcId = facts.idIfKnownBySymbol(space, SOURCE, fn.symbol.symbolId());
			if (srcId >= 0 && srcId < callersOfSource.length) {
				var list = callersOfSource[srcId];
				if (list != null)
					for (caller in list)
						seeds.push(caller);
			}
		}
		for (impId in queries.callersOfImpure)
			seeds.push(impId);

		// The functions this run may inline again. Past a share of the program, the whole run's waves inline them for less than one by
		// one here, though it looks at every function. One function whose form no caller splices reaches none.
		var single = seeds.length == 1;
		if (!single || inliner.looksInlinable(seeds[0])) {
			for (seed in seeds)
				addPotential(seed);
			addCallers(0);
			var many = potentialIds.length > (count >> 6) && potentialIds.length > 16;
			if (many || single) {
				for (id in potentialIds)
					potential[id] = false;
				potentialIds.truncate(0);
			}
			if (many) {
				queries.undoEdgeEdits();
				return null;
			}
		}

		// Who read what is changed in place from here: a run that stops before the end leaves it for no layout.
		queries.changingIndex();
		if (single) {
			var d = seeds[0], slot = slots[d], beforeRev = forms.valueChangedRevision(slot);
			addPotential(d);
			queries.removeCallerDeps(d, slot, facts, SOURCE, IMPURE);
			inliner.finish(d);
			if (forms.valueChangedRevision(slot) != beforeRev && formCallers.hasSlot(slot)) {
				var bfsStart = potentialIds.length;
				formCallers.forEach(slot, caller -> addPotential(caller));
				addCallers(bfsStart);
				for (idx in bfsStart...potentialIds.length) {
					var cid = potentialIds[idx];
					queries.removeCallerDeps(cid, slots[cid], facts, SOURCE, IMPURE);
				}
				for (idx in bfsStart...potentialIds.length)
					inliner.finish(potentialIds[idx]);
			}
		} else {
			for (id in potentialIds)
				queries.removeCallerDeps(id, slots[id], facts, SOURCE, IMPURE);
			for (id in potentialIds)
				inliner.finish(id);
		}

		var output = last.published.copy(),
			changed:Array<String> = [],
			changedIds:Array<Int> = [];
		for (id in potentialIds) {
			var fn = inputFunctions[id],
				early = inliner.cleanedForms[id],
				inlined = early == null ? inliner.finishedForm(id) : null,
				result:IrFunction;
			if (early != null)
				result = early;
			else if (inlined != null)
				result = inliner.cleanUp(fn, inlined);
			else
				throw new InternalError('The inline memo of ${fn.name} keeps neither its inlined form nor its cleaned one');
			var cleaned = result, previous = last.published[id];
			if (previous != result) {
				stageMemos.unpack(previous);
				if (IrFunctionStateEquality.same(previous, result)) {
					result = previous;
					cleaned = previous;
				} else {
					changed.push(fn.name);
					changedIds.push(id);
				}
			}
			inliner.keepCleaned(id, cleaned);
			output[id] = result;
			queries.addCallerDeps(id, slots[id], facts, SOURCE, IMPURE, false);
		}
		queries.indexFor(layout);
		if (callees.hasGrown())
			for (cSlot in calleeSlots)
				callees.hold(db, cSlot);
		if (forms.hasGrown())
			for (fSlot in slots)
				forms.hold(db, fSlot);
		facts.markSpaceLive(db, space);

		for (id in touchedIds) {
			inliner.done[id] = null;
			inliner.heldForms[id] = null;
			inliner.finished[id] = false;
			inliner.splices[id] = 0;
			inliner.cleanedForms[id] = null;
			inliner.sourceUnchanged[id] = false;
			inliner.visiting[id] = false;
		}
		for (id in potentialIds)
			potential[id] = false;
		var runNumber = stageMemos.nextRun();
		queries.runs.write(0, new IrInlineRun(last.idsByKey, sources, output, null, null, layout, edges,
			received, runNumber));
		if (changes != null) {
			if (changedIds.length > 1)
				changedIds.sort((a, b) -> a - b);
			changes.produced(runNumber, last.sentRun, last.sentRun != 0 ? changedIds : null, count);
		}
		publishFast(program, stageMemos, output, changes != null);
		return changed;
	}

	/** The number of the function whose symbol is `symbol`, or -1. */
	inline function functionId(symbol:Int):Int
		return idOfKey(IrSymbol.at(symbol).givenFunctionKey());

	/** The number of the function named `name`, or -1 for a name no function of the program has. */
	function idOfName(name:String):Int {
		var symbol = IrSymbol.known(name);
		return symbol == null ? -1 : idOfKey(symbol.givenFunctionKey());
	}

	/** The number of the function whose name's number is `key` (`IrSymbol.functionKey`), or -1. */
	inline function idOfKey(key:Int):Int
		return key >= 0 && key < idsByKey.length ? idsByKey[key] : -1;

	inline function methodResolution():IrMethodResolution {
		var known = resolution;
		if (known == null)
			resolution = known = IrMethodResolution.of(programIndex);
		return known;
	}

	function phiLayout():IrInlineValueLayout {
		var known = phiLayouts;
		if (known == null)
			phiLayouts = known = new IrInlineValueLayout(table);
		return known;
	}

	function packetNames():compiler.core.Symbol.SymbolMap<Bool> {
		var known = packets;
		if (known == null) {
			known = new compiler.core.Symbol.SymbolMap<Bool>();
			for (declaration in program.enums) {
				var storage = declaration.inlineStorage;
				if (storage != null)
					known.set(compiler.core.Symbol.SymbolTable.intern(storage), true);
			}
			packets = known;
		}
		return known;
	}

	/**
	 * The final cleanup of `fn`'s inlined form: in place when no caller may still inline the form as it is, else on a copy, or on
	 * `working`, the body the inlining edited when the memo keeps a compacted copy of it as `inlined`. The result is the frozen
	 * body, as a function decoded only when something reads its blocks (`IrFunction.ofBody`); a function nothing changed is its
	 * source, which keeps its body for the backends.
	 */
	function cleanUp(fn:IrFunction, inlined:IrBody, ?working:IrBody):IrFunction {
		if (working == null)
			return cleanUpWith(fn, inlined, passScratch);
		var cleaned = cleanUpKept(working, passScratch);
		return IrFunction.ofBody(cleaned == null ? inlined : cleaned, fn);
	}

	/** Cleanup after keeping an inline form. Freezing may have kept the working body itself.
	 * Edit a thaw in that case, and reuse the kept form when cleanup changes nothing. */
	static function cleanUpKept(working:IrBody, scratch:IrPassScratch):Null<IrBody> {
		var body = working.forEditing(scratch.bodyBuilder), before = body.edits;
		cleanUpPasses(body, scratch);
		if (body.edits != before) {
			var kept = body.freeze(true, scratch.bodyBuilder);
			// A thaw the cleanup edited is done with once a compacted copy of it is what is kept.
			if (kept != body && body != working)
				body.recycle();
			return kept;
		}
		if (body != working)
			body.release(); // The unused thaw must give up its loan on the kept form.
		return null;
	}

	static function cleanUpPasses(body:IrBody, scratch:IrPassScratch):Void {
		IrJumpThreading.threadConstantBranchesBody(body, scratch);
		IrResultAreaPromotion.runBody(body, scratch);
		IrDeadPureValues.runBody(body, scratch);
		IrReceiverCheckElision.runBody(body, scratch);
		IrJumpThreading.runBody(body, scratch);
	}

	/** Run cleanup without publishing a result. Null means the original function can be reused. */
	function cleanUpUnfrozen(fn:IrFunction, inlined:IrBody, scratch:IrPassScratch):Null<IrBody> {
		var body = inlined.forEditing(scratch.bodyBuilder),
			before = body.edits;
		cleanUpPasses(body, scratch);
		var id = idOfKey(fn.symbol.givenFunctionKey());
		if (id >= 0 && sourceUnchanged[id] && body.edits == before)
			return null;
		return body;
	}

	function cleanUpWith(fn:IrFunction, inlined:IrBody, scratch:IrPassScratch):IrFunction {
		var body = cleanUpUnfrozen(fn, inlined, scratch);
		if (body == null) {
			var own = fn.body;
			if (!own.frozen)
				own.freeze(false, null, memoizes);
			return fn;
		}
		return IrFunction.ofBody(body.freeze(memoizes, scratch.bodyBuilder), fn);
	}

	/**
	 * `fn`'s body as the stages before this one left it, frozen in a session, which keeps it: the one it has
	 * (docs/design/IR_CORE_COLUMNS.md, the conversion point is before this stage), else its encoding, which it then keeps.
	 */
	function sourceBody(fn:IrFunction):IrBody {
		var body = fn.encodedBody();
		return memoizes && !body.frozen ? fn.freezeBody(passScratch.bodyBuilder) : body;
	}

	inline function ownsSource(id:Int):Bool {
		var needed = needsPristine;
		return !memoizes && (ownsSources || (needed != null && !needed[id]));
	}

	/**
	 * Marks every function whose pristine source body `IrCopyElision` may read in a one-shot build: functions taking a value-object
	 * parameter and every callee reachable from them within `IrCopyElision.MaxDepth + 1` hops. All other functions are owned and
	 * edited in place without copying their `IrBody` columns.
	 */
	function markPristineCallees():Void {
		var count = functions.length;
		var needed:Array<Bool> = [];
		IrPassScratch.filledBools(needed, count, false);
		var queue:Array<Int> = [], depths:Array<Int> = [];
		for (id in 0...count) {
			var takesValue = false;
			for (argument in functions[id].arguments)
				switch argument.type {
					case Obj(nameSym): var name = nameSym.name();
						var object = table.get(name);
						if (object != null && object.isValue) {
							takesValue = true;
							break;
						}
					default:
				}
			if (takesValue) {
				needed[id] = true;
				queue.push(id);
				depths.push(0);
			}
		}
		if (queue.length > 0) {
			final resolved = methodResolution();
			for (object in program.objects)
				resolved.subtreeOf(object.name);
			var head = 0;
			while (head < queue.length) {
				var id = queue[head], depth = depths[head++];
				if (depth > IrCopyElision.MaxDepth)
					continue;
				var record = edgesOf(id);
				for (site in record.sites) {
					var target = if (site >= 0) functionId(site) else {
						var method = -site - 1,
							callee = resolveMethodReadOnly(resolved, record.receivers[method], record.methods[method]);
						callee == null ? -1 : idOfName(callee);
					};
					if (target >= 0 && !needed[target]) {
						needed[target] = true;
						queue.push(target);
						depths.push(depth + 1);
					}
				}
			}
		}
		needsPristine = needed;
		for (id in 0...count)
			if (needed[id]) {
				var body = sourceBody(functions[id]);
				if (!body.frozen && !body.edited)
					body.freeze(false);
				pristine[id] = body;
			}
	}

	/** The body function `id`'s inlining edits: its source's, when the inliner owns it (`ownsSource`), else a copy of it. */
	function workingBody(id:Int):IrBody {
		var source = sourceBody(functions[id]);
		if (memoizes)
			return source.thaw(passScratch.bodyBuilder);
		return ownsSource(id) ? source.forEditing(passScratch.bodyBuilder) : source.thaw(passScratch.bodyBuilder);
	}

	/** The source body of the function named `name` (null for none), as copy elision reads its callees. */
	public function bodyOf(name:String):Null<IrBody> {
		var id = idOfName(name);
		if (id < 0)
			return null;
		if (memoizes)
			return sourceBody(functions[id]);
		if (ownsSource(id))
			throw new InternalError('Copy elision read the source body of $name, which the inliner edits in place');
		var known = pristine[id];
		if (known == null) {
			known = sourceBody(functions[id]);
			pristine[id] = known;
		}
		return known;
	}

	/** Records a function copy elision consulted in the function being inlined: its source (`SOURCE`). */
	public function consult(name:String):Void
		if (recording() && idOfName(name) >= 0)
			read(SOURCE, name);

	/** Whether what the inlining under way reads is recorded: a session's, with a function being inlined. */
	inline function recording():Bool
		return queries != null && frameIds.length > 0;

	/** The value of the stage's fact of `kind` about `key`, recorded as a read of the memo being computed (`IrStageFacts`). */
	function read(kind:Int, key:String):Int {
		var table = facts, memos = this.memos;
		if (table == null || memos == null)
			throw new InternalError('The inliner read its fact $kind of $key without a memo');
		return table.read(memos.database, table.id(space, kind, key));
	}

	/** The value of the stage's fact of `kind` about `key`, as the program stands in this compile (`IrStageFacts`). */
	override public function fact(kind:Int, key:String):Int {
		var table = facts, queries = this.queries;
		if (table == null || queries == null)
			throw new InternalError('The inliner worked its fact $kind of $key out without a memo');
		if (kind == SETTINGS)
			return table.intern(settings);
		if (kind == OBJECT) {
			var object = objects.get(key), children = subclasses.get(key), known = queries.objectFacts.get(key);
			if (known != null && known.holds(object, children))
				return known.value;
			var value = table.intern(objectText(key));
			queries.objectFacts.set(key, new IrObjectFact(object, children, value));
			return value;
		}
		if (kind == IMPURE)
			return IrStageFacts.UNKNOWN;
		// A function the program no longer has: what read a fact of it does not hold.
		var id = idOfName(key);
		if (id < 0)
			return IrStageFacts.UNKNOWN;
		if (kind == SOURCE)
			return functionValue(functions[id]);
		throw new InternalError('The inliner has no fact of kind $kind');
	}

	/** Function `id`'s parameter types (`IrTypeIds`), worked out once for what its source calls (`IrCallEdges`). */
	function parameterTypes(id:Int):Array<Int> {
		var record = edgesOf(id), known = record.parameters;
		if (known != null)
			return known;
		var made = [for (argument in functions[id].arguments) IrTypeIds.id(argument.type)];
		record.parameters = made;
		return made;
	}

	/** Which calls may splice the inlined form of function `id`, which is finished (`splices`). */
	function spliceRule(id:Int):Int {
		var known = splices[id];
		if (known == 0) {
			var form = finishedForm(id);
			known = form == null ? 2 : spliceRuleOf(form);
			splices[id] = known;
		}
		return known;
	}

	/** Which calls may splice `form`, an inlined form (`splices`). */
	public static function spliceRuleOf(form:IrBody):Int {
		if (spliceableForm(form))
			return 1;
		var mask = allocationMaskOf(form);
		return mask != 0 ? -mask : 2;
	}

	/** The rule of `splices` for `form`, a finished form. */
	static inline function ruleOfForm(form:IrInlinedForm):Int
		return form.splices ? 1 : form.allocationMask != 0 ? -form.allocationMask : 2;

	/**
	 * A negative rule requires a fresh allocation that will stay local once the call is spliced. Check both
	 * directions: a result used locally by the caller, or an argument used locally by the callee.
	 */
	static function splicesAt(rule:Int, form:Null<IrBody>, body:IrBody, row:Int):Bool {
		if (rule == 1)
			return true;
		if (rule >= 0 || form == null)
			return false;
		var mask = -rule, count = body.operandCount(row);
		if (mask & FreshResult != 0 && body.output(row).exists()
			&& IrArgEscapeSummary.staysLocalBut(body, body.output(row), row))
			return true;
		for (index in 0...(count < IrArgEscapeSummary.MAX_ARGUMENTS ? count : IrArgEscapeSummary.MAX_ARGUMENTS)) {
			if (mask & (1 << index) == 0)
				continue;
			if (form.valueType(form.argument(index)).match(Function(_, _))) {
				if (closureDefinition(body, body.operand(row, index)) >= 0)
					return true;
				continue;
			}
			var allocation = IrArgEscapeSummary.freshAllocation(body, body.operand(row, index),
				IrEscapeSroa.MAX_ARRAY_LEN);
			if (allocation.exists() && passesOnlyFor(body, row, allocation, mask)
				&& IrArgEscapeSummary.fitsUses(form, index, body, allocation)
				&& IrArgEscapeSummary.staysLocalBut(body, allocation, row))
				return true;
		}
		return false;
	}

	/** Whether the call at `row` of `body` passes `allocation` only for parameters of `mask`. */
	static function passesOnlyFor(body:IrBody, row:Int, allocation:IrValueId, mask:Int):Bool {
		for (index in 0...body.operandCount(row)) {
			if (index < IrArgEscapeSummary.MAX_ARGUMENTS && mask & (1 << index) != 0)
				continue;
			var passed = IrArgEscapeSummary.freshAllocation(body, body.operand(row, index), IrEscapeSroa.MAX_ARRAY_LEN);
			if (passed == allocation)
				return false;
		}
		return true;
	}

	/** Whether some call may splice a form of splice rule `rule` (`splices`), so the memo keeps its body. */
	static inline function mayKeepForm(rule:Int):Bool
		return rule == 1 || rule < 0;

	/**
	 * Within the allocation budget, record which arguments stay local (fresh allocations or non-escaping
	 * invoked closure parameters) and whether the only escape of a fresh object is its return. A form declared
	 * `inline` already has its own larger budget.
	 */
	public static function allocationMaskOf(form:IrBody):Int {
		if (form.inlineHint || !fitsWithin(form, MaxBlocks, AllocationBudget))
			return 0;
		var mask = IrArgEscapeSummary.noEscapeArgMask(form) | IrArgEscapeSummary.invokedClosureArgMask(form);
		return IrArgEscapeSummary.returnsFreshObject(form) ? mask | FreshResult : mask;
	}

	/**
	 * Whether a caller may splice `form`, an inlined form: it fits the budget, and is straight-line or marked inline (HashLink's
	 * JIT keeps registers only inside a basic block, so a branching body costs more spliced in than called).
	 */
	public static function spliceableForm(form:IrBody):Bool
		return fits(form) && (isStraightLine(form) || form.inlineHint);

	/** Whether function `id` may be spliced at all, by its name and its source alone. */
	inline function isCandidate(id:Int):Bool
		return edgesOf(id).candidate && functions[id].name != entryPoint;

	/**
	 * Whether the memo of function `id` holds in this compile: made from the same version of its source, and nothing it read changed.
	 * The callees whose forms it read are brought up to date first, so its verification reads each of them as this compile has it,
	 * and a callee inlined again to the same form holds it; a memo that read of a function the program no longer has, or the form of
	 * one being inlined now (a cycle the last compile's reads lead through), does not hold.
	 */
	function holds(queries:IrInlineQueries, id:Int):Bool {
		var slot = slots[id], kind = queries.forms, callees = queries.callees, memos = this.memos;
		if (memos == null || !queries.madeFrom(slot, functions[id].version))
			return false;
		visiting[id] = true;
		var ready = true;
		for (position in 0...kind.readsMade(slot)) {
			var read = kind.readMade(slot, position), of = QueryRead.kind(read);
			if (of == callees.index) {
				// A function the program does not have, whose key this compile did not put: if it was absent when
				// recorded (`component < 0`, e.g. an extern call), it is still absent; otherwise it was removed.
				var readSlot = QueryRead.key(read),
					key = callees.keyOf(readSlot);
				if (key < 0) {
					ready = false;
					break;
				}
				if (idOfKey(key) < 0) {
					if (callees.verifiedIn(readSlot) != 0 && callees.value(readSlot).component < 0) {
						callees.hold(memos.database, readSlot);
						continue;
					}
					ready = false;
					break;
				}
				continue;
			}
			if (of != kind.index)
				continue;
			var key = kind.keyOf(QueryRead.key(read)), callee = key < 0 ? -1 : idOfKey(key);
			if (callee < 0 || visiting[callee]) {
				ready = false;
				break;
			}
			finish(callee);
		}
		visiting[id] = false;
		return ready && kind.current(memos.database, slot);
	}

	/** Takes the memo of function `id`, which holds, as its forms in this compile. */
	function take(queries:IrInlineQueries, id:Int):Void {
		var slot = slots[id], kept = queries.forms.value(slot);
		heldForms[id] = kept;
		if (!finished[id]) {
			finished[id] = true;
			var touched = touchedIds;
			if (touched != null)
				touched.push(id);
		}
		splices[id] = ruleOfForm(kept);
		cleanedForms[id] = queries.cleanedOf(slot);
	}

	/** Keeps `cleaned` as the cleaned form of function `id`'s memo, for the next compile. */
	function keepCleaned(id:Int, cleaned:IrFunction):Void {
		var queries = this.queries;
		if (queries != null) {
			var slot = slots[id], previous = queries.cleanedOf(slot);
			queries.keepCleaned(slot, cleaned);
			var memos = this.memos;
			if (memos != null && cleaned != functions[id] && cleaned != previous)
				memos.keptFunction(functions[id], cleaned);
		}
	}

	/** The inlined form of function `id`, which is finished: a held form's body is decoded here, when first read. */
	function finishedForm(id:Int):Null<IrBody> {
		var held = heldForms[id];
		if (held != null) {
			done[id] = held.body();
			heldForms[id] = null;
		}
		return done[id];
	}

	/**
	 * Inlines function `id`, or takes its memo when it holds: its inlined form (`finishedForm`, null when no caller may splice it,
	 * `IrInlinedForm`) and its cleaned form are then this compile's. A held form is not read here, so a caller that splices nothing
	 * of it never decodes it.
	 */
	function finish(id:Int):Void {
		if (finished[id])
			return;
		var queries = this.queries, memos = this.memos, original = functions[id], name = original.name;
		if (fastMode && potential != null && !potential[id]) {
			if (queries != null)
				take(queries, id);
			return;
		}
		var held = queries != null && holds(queries, id);
		if (queries != null && held && !checkingMemo) {
			take(queries, id);
			return;
		}
		var slot = queries == null ? -1 : slots[id];
		// The cleaned form kept with a memo made from this source, which its inlining left as it was: when the inlining leaves it as it
		// is again, the cleaned form is this compile's too.
		var lastCleaned = queries == null || held ? null : queries.cleanedSource(slot, original.version);
		visiting[id] = true;
		depth++;
		frameIds.push(id);
		frameImpure.push(false);
		var consultedObjects:Null<Map<String, Bool>> = if (!memoizes) null else if (objectFramePool.length > 0)
			objectFramePool.pop() else [];
		if (queries != null && memos != null) {
			if (held)
				queries.forms.begin(memos.database, slot);
			else
				queries.begin(memos.database, slot);
			read(SETTINGS, "");
		}
		if (consultedObjects != null) {
			objectFrames.push(consultedObjects);
			table.consulted = consultedObjects;
		}
		var working = workingBody(id), body = working, before = body.edits;
		if (allowInline)
			body = inlineCalls(body);
		else if (profile.packedValueFields)
			IrScalarReplacement.runBody(body, table, passScratch, false, true);
		if (loadStoreForwarding)
			IrLoadStoreForwarding.runBody(body, table, passScratch);
		if (strengthReduction)
			IrStrengthReduction.runBody(body);

		// The memo holds the result as it is, when a caller may splice it. Without a memo, callers inline the result as it is and
		// the final cleanup, which runs once every function is inlined, edits it in place.
		var unchanged = body == working && body.edits == before, rule = 0;
		var result:Null<IrBody> = if (!memoizes)
			body;
		else if (unchanged)
			sourceBody(original);
		else if (looksInlinable(id) && (rule = keptRule(body)) != 0)
			body.freeze(memoizes, passScratch.bodyBuilder);
		else
			null;

		var isImpure = frameImpure.pop() == true;
		if (queries != null) {
			if (consultedObjects != null)
				for (objectName in consultedObjects.keys())
					read(OBJECT, objectName);
			if (isImpure)
				read(IMPURE, name);
		}
		frameIds.pop();
		depth--;
		visiting[id] = false;
		if (!memoizes) {
			done[id] = result;
			finished[id] = true;
			sourceUnchanged[id] = unchanged;
			return;
		}
		objectFrames.pop();
		if (consultedObjects != null) {
			consultedObjects.clear();
			objectFramePool.push(consultedObjects);
		}
		table.consulted = objectFrames.length > 0 ? objectFrames[objectFrames.length - 1] : null;
		var form = IrInlinedForm.NONE;
		if (result != null)
			form = unchanged ? IrInlinedForm.ofSource(original, result) : IrInlinedForm.ofRule(result, rule);
		if (queries != null && memos != null) {
			if (held) {
				// What the memo holds is what callers read of the form and the function's cleaned form, which a function no caller
				// may splice is all there is of.
				queries.forms.cancel(memos.database, slot);
				if (!IrInlinedForm.same(queries.forms.value(slot), form))
					throw new InternalError('--check-reuse: the inlined form of $name differs from the one its memo holds');
				var cleaned = unchanged ? cleanUp(original, sourceBody(original)) : result != null ? cleanUp(original,
					result,
					body) : cleanUp(original, body),
					kept = queries.cleanedOf(slot);
				if (kept != null)
					memos.unpack(kept);
				if (kept == null || !IrFunctionStateEquality.same(kept, cleaned))
					throw new InternalError('--check-reuse: the cleaned form of $name differs from the one its memo holds ('
						+ (kept == null ? "none held" : IrFunctionStateEquality.difference(kept, cleaned)) + ')');
				take(queries, id);
				return;
			}
			queries.end(memos.database, slot, original.version, unchanged, form, isImpure);
		}
		done[id] = result;
		if (!finished[id]) {
			finished[id] = true;
			var touched = touchedIds;
			if (touched != null)
				touched.push(id);
		}
		splices[id] = ruleOfForm(form);
		sourceUnchanged[id] = result != null && result == sourceBody(original);
		// A form no caller splices is cleaned up now, in place: the memo keeps no copy of it.
		if (!unchanged)
			cleanedForms[id] = result != null ? cleanUp(original, result, body) : cleanUp(original, body);
		else if (lastCleaned != null)
			cleanedForms[id] = keptCleanup(original, lastCleaned);
	}

	/**
	 * `kept`, the cleaned form the memo keeps for `original`, which the inlining left as it was again
	 * (`IrInlineQueries.cleanedSource`): with `--check-reuse`, the source is cleaned up again and must give the same.
	 */
	function keptCleanup(original:IrFunction, kept:IrFunction):IrFunction {
		if (checkingMemo) {
			var memos = this.memos;
			if (memos != null)
				memos.unpack(kept);
			var cleaned = cleanUp(original, sourceBody(original));
			if (!IrFunctionStateEquality.same(kept, cleaned))
				throw new InternalError('--check-reuse: the cleaned form of ${original.name} kept for its unchanged source '
					+ 'differs from its cleanup (${IrFunctionStateEquality.difference(kept, cleaned)})');
		}
		return kept;
	}

	/** Records that the inlining under way read what a caller reads of function `id` before its form (`IrInlineQueries.callees`). */
	inline function readCallee(id:Int):Void {
		var queries = this.queries, memos = this.memos;
		if (recording() && queries != null && memos != null)
			memos.database.record(queries.callees, calleeSlots[id]);
	}

	/** Whether the functions `caller` and `callee` are in one component, as the caller's inlining reads it. */
	function sameComponent(caller:Int, callee:Int):Bool {
		readCallee(caller);
		readCallee(callee);
		return components[caller] == components[callee];
	}

	/** Records that the inlining under way read an absent call target (e.g. an extern function) so it re-inlines if a body appears. */
	function readAbsentCallee(symbol:IrSymbol):Void {
		var queries = this.queries, memos = this.memos;
		if (!recording() || queries == null || memos == null)
			return;
		var key = symbol.functionKey(),
			callees = queries.callees,
			slot = callees.slotFor(key);
		if (callees.verifiedIn(slot) != 0 && callees.value(slot).component < 0)
			callees.hold(memos.database, slot);
		else
			callees.put(memos.database, key, IrInlineCallee.ABSENT);
		memos.database.record(callees, slot);
	}

	/** The inlined form of the function the call at `row` resolves to, when it can be inlined there, else null. */
	function calleeOf(body:IrBody, row:Int):Null<IrBody> {
		// A method call's actuals are its receiver, then its arguments: its operands, as a call's are its arguments.
		var id = -1;
		switch body.opcode(row) {
			case IrOpcode.Call:
				var symbolId = body.aux(row);
				id = functionId(symbolId);
				if (id < 0)
					readAbsentCallee(IrSymbol.at(symbolId));
			case IrOpcode.MethodCall:
				var receiver = body.operand(row, 0);
				var target = resolveMethodById(body.valueType(receiver), body.valueSymbolId(receiver),
					IrSymbol.at(body.aux(row) >> 1));
				if (target != null) {
					id = idOfName(target);
					if (id < 0)
						readAbsentCallee(IrSymbol.of(target));
				}
			default:
		}
		if (id < 0)
			return null;
		var original = functions[id];
		// A call into the caller's own cycle is never inlined (see `components`); this covers recursion and every ancestor of the walk.
		if (frameIds.length > 0 && sameComponent(frameIds[frameIds.length - 1], id))
			return null;
		if (visiting[id]) {
			// Unreachable now (an ancestor is always in the caller's component); kept as the guard it was.
			frameImpure[frameImpure.length - 1] = true;
			return null;
		}
		if (depth > MaxChainDepth) {
			if (frameImpure.length > 0)
				frameImpure[frameImpure.length - 1] = true;
			return null;
		}
		// What the caller reads of the callee: whether it may be spliced (its source, while it may), then the form it splices.
		var count = body.operandCount(row);
		readCallee(id);
		if (!isCandidate(id) || original.arguments.length != count)
			return null;
		for (index in 0...count)
			if (!bindable(body.valueType(body.operand(row, index)), original.arguments[index].type))
				return null;
		finish(id);
		var queries = this.queries, memos = this.memos;
		if (recording() && queries != null && memos != null)
			memos.database.record(queries.forms, slots[id]);
		var rule = spliceRule(id);
		if (rule == 2)
			return null;
		var form = finishedForm(id);
		return splicesAt(rule, form, body, row) ? form : null;
	}

	/** `SymbolId` + `IrSymbol` variant of `resolveMethod` (zero string hashing when not recording object reads). */
	function resolveMethodById(receiver:IrType, receiverId:SymbolId, methodSym:IrSymbol):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		final resolved = methodResolution();
		var consulted = table.consulted;
		if (consulted != null) {
			var name:Null<String> = typeName;
			while (name != null) {
				var descriptor = table.get(name);
				name = descriptor == null || descriptor.base == null ? null : '${descriptor.base}';
			}
			for (name in resolved.subtreeOf(typeName))
				consulted.set(name, true);
			return resolved.subtreeOf(typeName).length > MaxSubclassWalk
				? null : resolved.uniqueImplementationById(receiverId, methodSym);
		}
		return resolved.subtreeSizeReadOnlyById(receiverId) > MaxSubclassWalk
			? null : resolved.uniqueImplementationById(receiverId, methodSym);
	}

	/**
	 * The function a method call on a receiver of type `receiver` reaches, when the receiver's class and all its subclasses run
	 * the same one. A value class is final, so its methods always resolve. Anything else can be overridden only by a class in
	 * this program: patches cannot add classes, so a live module cannot introduce another override.
	 */
	public function resolveMethod(receiver:IrType, method:String):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		// The answer comes from the shared table; what the walk used to read is recorded for the memo's dependencies: the class
		// and its bases, and every class that extends it.
		final resolved = methodResolution();
		var consulted = table.consulted;
		if (consulted != null) {
			var name:Null<String> = typeName;
			while (name != null) {
				var descriptor = table.get(name);
				name = descriptor == null || descriptor.base == null ? null : '${descriptor.base}';
			}
			for (name in resolved.subtreeOf(typeName))
				consulted.set(name, true);
		}
		// A call on a class with more than MaxSubclassWalk classes below it stays unresolved, as it did when this walked the subclasses
		// itself and gave up after that many. Lifting the limit resolves calls on very wide hierarchies (MachineComponent in the app),
		// which changes the output, so it is a separate measured step.
		return resolved.subtreeOf(typeName).length > MaxSubclassWalk
			? null : resolved.uniqueImplementation(typeName, method);
	}

	/** Cheap syntactic screen on function `id`'s original body, before the callee's own calls are inlined. */
	inline function looksInlinable(id:Int):Bool
		return edgesOf(id).inlinable && functions[id].name != entryPoint;

	static inline function fits(fn:IrBody):Bool
		return fn.inlineHint ? fitsWithin(fn, HintMaxBlocks, HintBudget) : fitsWithin(fn, MaxBlocks, SmallBudget);

	/**
	 * The splice rule of `form` (`spliceRuleOf`) when a memo keeps it for its callers, as it keeps a form some call may splice or
	 * one that fits the budget; else 0.
	 */
	static function keptRule(form:IrBody):Int {
		var rule = spliceRuleOf(form);
		return rule != 2 || fits(form) ? rule : 0;
	}

	/**
	 * Whether `fn` has at most `maxBlocks` blocks and `budget` instructions, returns, and, unless it is declared `inline`, has no
	 * exception handler.
	 */
	static function fitsWithin(fn:IrBody, maxBlocks:Int, budget:Int):Bool {
		if (fn.blockCount() > maxBlocks || fn.instructionCount() > budget)
			return false;
		var returns = 0;
		for (block in 0...fn.blockCount()) {
			var row = fn.firstRow(block);
			if (!fn.inlineHint)
				while (row >= 0) {
					switch fn.opcode(row) {
						case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch:
							return false;
						default:
					}
					row = fn.nextRow(row);
				}
			var terminator = fn.terminatorRow(block);
			if (terminator < 0) {
				if (fn.firstRow(block) >= 0)
					return false;
			} else if (fn.opcode(terminator) == IrOpcode.Return)
				returns++;
		}
		return returns > 0;
	}

	static function isStraightLine(fn:IrBody):Bool {
		if (fn.blockCount() != 1)
			return false;
		var terminator = fn.terminatorRow(0);
		return terminator >= 0 && fn.opcode(terminator) == IrOpcode.Return;
	}

	/**
	 * Inlines the calls of `body` in place: a straight-line callee's rows are spliced in place of the call, a branching one's
	 * blocks expanded after the call's block, which is split there; then the values the calls returned replace their outputs,
	 * and scalar replacement and copy elision run over the result. An expanded callee that returns a value joins its returns in a
	 * value phi, which phi scalarization splits as the pipeline's earlier stage did the body's own (`IrValuePhiScalarization`).
	 * The result: `body`, or the copy that split was made on.
	 */
	function inlineCalls(body:IrBody):IrBody {
		// Runtime helpers (initializers, the entry) are patched specially; nothing is ever inlined into them. Nor into an interface
		// dispatch entry, also a copy of one in the scalar ABI that holds its body: it stays a switch over calls of the methods, the
		// form a call site splices (`IrInterfaceDispatch`).
		if (body.name.startsWith("__")
			|| compiler.ir.passes.objects.IrInterfaceDispatch.isEntryKind(body.kind))
			return body;
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && !found) {
				if (calleeOf(body, row) != null)
					found = true;
				row = body.nextRow(row);
			}
			if (found)
				break;
		}
		if (!found)
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0 && !found) {
					switch body.opcode(row) {
						case IrOpcode.CallClosure if (closureTarget(body, row) >= 0):
							found = true;
						case IrOpcode.ValueInit:
							var object =
								table.get(compiler.ir.IrTypeTools
								.valueObjectName(body.valueType(body.output(row))));
							if (object != null && object.isValue)
								found = true;
						default:
					}
					row = body.nextRow(row);
				}
				if (found)
					break;
			}
		if (!found && !IrCopyElision.hasCopiesBody(body))
			return body;
		var nextBlock = 0, expanded = false;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= nextBlock)
				nextBlock = body.blockId(block) + 1;
		// Only the body's own rows are call sites: rows spliced in are a callee's final form, its calls already decided by the callee.
		var ownRows = body.rowLimit(), index = 0, from = -1, budget = new IrInlineBudget(body);
		while (index < body.blockCount()) {
			var call = -1, callee:Null<IrBody> = null;
			var row = from >= 0 ? from : body.firstRow(index);
			from = -1;
			while (row >= 0) {
				var made = false;
				if (body.opcode(row) == IrOpcode.CallClosure) {
					var def = closureTarget(body, row);
					if (def >= 0) {
						row = devirtualizeClosureCall(body, index, row, def);
						made = true;
					}
				}
				callee = made || row < ownRows ? calleeOf(body, row) : null;
				if (callee != null && budget.admits(body, index, row, callee, made)) {
					call = row;
					break;
				}
				callee = null;
				row = body.nextRow(row);
			}
			if (callee == null) {
				index++;
				continue;
			}
			budget.take();
			if (isStraightLine(callee)) {
				var before = body.previousRow(call);
				// Splice into the calling block: no new block, no phi. Rescan the block for the caller's own calls after it.
				passScratch.callExpansion.splice(body, index, call, callee, needsReceiverCheck(body, call));
				// Rescan the block while the budget lasts: a call it passed over may have a fresh argument now. Once it is spent only
				// calls after this one can still be admitted, and a rescan per call would be quadratic in a large block.
				if (budget.spent())
					from = before >= 0 ? body.nextRow(before) : body.firstRow(index);
				continue;
			}
			nextBlock = passScratch.callExpansion.expand(body, index, call, callee, nextBlock,
				needsReceiverCheck(body, call));
			budget.onExpand();
			expanded = true;
			// Continue with the first inlined block, which holds no call site of the caller's own.
			index++;
		}
		body.sweepAliases();
		var removedInstanceClosure = removeDeadClosures(body, passScratch);
		if (expanded)
			body = IrValuePhiScalarization.runBody(body, table, phiLayout(), packetNames(), passScratch);
		IrScalarReplacement.runBody(body, table, passScratch, false, profile.packedValueFields, removedInstanceClosure);
		while (removedInstanceClosure && removeDeadClosures(body, passScratch))
			IrScalarReplacement.runBody(body, table, passScratch, false, profile.packedValueFields, true);
		IrCopyElision.runBody(body, this, passScratch);
		return body;
	}

	/**
	 * The defining `StaticClosure` or `InstanceClosure` row of `CallClosure` at `row` when its callable operand resolves to one
	 * (directly or through a single-write field of a fresh closure/adapter environment), else -1.
	 */
	static inline function closureTarget(body:IrBody, row:Int):Int
		return closureDefinition(body, body.operand(row, 0));

	/**
	 * The defining `StaticClosure` or `InstanceClosure` row of `operand` when it resolves to one (directly or through
	 * a single-write field of a fresh closure/adapter environment), else -1.
	 */
	static function closureDefinition(body:IrBody, operand:IrValueId):Int {
		var closure = body.resolve(operand);
		switch body.valueType(closure) {
			case Function(_, _):
			default:
				return -1;
		}
		var def = (closure:Int) < body.valueLimit() ? body.definingRow(closure) : -1;
		if (def >= 0 && body.opcode(def) == IrOpcode.FieldGet) {
			var holder = body.resolve(body.operand(def, 0)),
				holderDef = (holder:Int) < body.valueLimit() ? body.definingRow(holder) : -1;
			if (holderDef >= 0 && body.opcode(holderDef) == IrOpcode.NewObject) {
				var field = body.aux(def), stored = IrValueId.of(-1), writes = 0, escaped = false;
				var holderBlock = -1, writeBlock = -1, defBlock = -1;
				var holderBeforeWrite = false, writeBeforeDef = false, tryAfterHolder = false;
				var deadClosures:Null<Array<Int>> = null;
				for (i in 0...body.bindingCount())
					if (body.resolve(body.bindingValue(i)) == holder) {
						escaped = true;
						break;
					}
				for (block in 0...body.blockCount()) {
					if (escaped)
						break;
					var scan = body.firstRow(block),
						seenHolderInBlock = false,
						seenWriteInBlock = false,
						seenTryAfterHolder = false;
					while (scan >= 0) {
						var op = body.opcode(scan);
						if (scan == holderDef) {
							holderBlock = block;
							seenHolderInBlock = true;
						}
						if (scan == def) {
							defBlock = block;
							if (seenWriteInBlock)
								writeBeforeDef = true;
						}
						if (seenHolderInBlock && !seenWriteInBlock && op == IrOpcode.BeginTry)
							seenTryAfterHolder = true;
						var count = body.operandCount(scan);
						for (index in 0...count) {
							if (body.resolve(body.operand(scan, index)) != holder)
								continue;
							if (op == IrOpcode.FieldGet && index == 0)
								continue;
							if (op == IrOpcode.FieldSet && index == 0) {
								if (body.aux(scan) == field) {
									if (++writes > 1) {
										escaped = true;
										break;
									}
									stored = body.resolve(body.operand(scan, 1));
									writeBlock = block;
									seenWriteInBlock = true;
									holderBeforeWrite = seenHolderInBlock;
									tryAfterHolder = seenTryAfterHolder;
								}
								continue;
							}
							if (op == IrOpcode.InstanceClosure && index == 0) {
								var out = body.output(scan);
								if (out.exists()) {
									var list = deadClosures;
									if (list == null) {
										list = [];
										deadClosures = list;
									}
									list.push((body.resolve(out):Int));
								}
								continue;
							}
							escaped = true;
							break;
						}
						if (escaped)
							break;
						scan = body.nextRow(scan);
					}
				}
				// `BeginTry` ends its block and SSA requires `holderDef` to dominate every use (`def`), so when the single
				// write runs in `holderBlock` after `holderDef` (with no intervening `BeginTry`) it must precede `def` in
				// every other block, and `writeBeforeDef` ensures it precedes `def` when `defBlock == holderBlock`.
				var ordered = holderBlock >= 0 && defBlock >= 0 && writeBlock == holderBlock && holderBeforeWrite
					&& !tryAfterHolder && (defBlock != holderBlock || writeBeforeDef);
				var dc = deadClosures;
				if (!escaped && ordered && writes == 1 && stored.exists() && dc != null) {
					for (i in 0...body.bindingCount()) {
						if (dc.indexOf((body.resolve(body.bindingValue(i)):Int)) >= 0) {
							escaped = true;
							break;
						}
					}
					for (block in 0...body.blockCount()) {
						if (escaped)
							break;
						var scan = body.firstRow(block);
						while (scan >= 0) {
							for (index in 0...body.operandCount(scan)) {
								if (dc.indexOf((body.resolve(body.operand(scan, index)):Int)) >= 0) {
									escaped = true;
									break;
								}
							}
							if (escaped)
								break;
							scan = body.nextRow(scan);
						}
					}
				}
				if (!escaped && ordered && writes == 1 && stored.exists())
					def = (stored:Int) < body.valueLimit() ? body.definingRow(stored) : -1;
				else
					def = -1;
			}
		}
		if (def < 0)
			return -1;
		return switch body.opcode(def) {
			case IrOpcode.StaticClosure, IrOpcode.InstanceClosure: def;
			default: -1;
		};
	}

	/** Rewrites `CallClosure` at `row` of `block` whose target is `StaticClosure` or `InstanceClosure` at `def` into a direct `Call`. */
	static function devirtualizeClosureCall(body:IrBody, block:Int, row:Int, def:Int):Int {
		var where = body.position(row), output = body.output(row), count = body.operandCount(row);
		body.beginRow();
		if (body.opcode(def) == IrOpcode.InstanceClosure)
			body.pushOperand(body.resolve(body.operand(def, 0)));
		for (index in 1...count)
			body.pushOperand(body.resolve(body.operand(row, index)));
		var direct = body.endRow(IrOpcode.Call, output, body.aux(def), where);
		body.linkBefore(block, row, direct);
		body.removeRow(block, row);
		return direct;
	}

	/**
	 * Removes unused `StaticClosure` rows and unused `InstanceClosure` rows whose receiver is a fresh allocation (so removing
	 * them cannot drop a null check), freeing captured closure environments for scalar replacement. Returns whether any
	 * `InstanceClosure` was removed.
	 */
	static function removeDeadClosures(body:IrBody, scratch:IrPassScratch):Bool {
		var used = scratch.marked, removedInstanceClosure = false;
		used.clear();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (index in 0...body.operandCount(row))
					used.add(body.operand(row, index));
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			used.add(body.bindingValue(index));
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), output = body.output(row);
				if (output.exists() && !used.has(output))
					switch body.opcode(row) {
						case IrOpcode.StaticClosure:
							body.removeRow(block, row);
						case IrOpcode.InstanceClosure:
							var receiver = body.operand(row, 0),
								def = (receiver:Int) < body.valueLimit() ? body.definingRow(receiver) : -1;
							if (def >= 0
								&& (body.opcode(def) == IrOpcode.NewObject || body.opcode(def) == IrOpcode.ValueInit)) {
								body.removeRow(block, row);
								removedInstanceClosure = true;
							}
						default:
					}
				row = next;
			}
		}
		return removedInstanceClosure;
	}

	/** Value receivers are non-null values; reference receivers must retain the method call's null check. */
	function needsReceiverCheck(body:IrBody, call:Int):Bool
		return needsReceiverCheckWith(body, call, table);

	static function needsReceiverCheckWith(body:IrBody, call:Int, objectTable:IrObjectTable):Bool {
		if (body.opcode(call) != IrOpcode.MethodCall)
			return false;
		return switch body.valueType(body.operand(call, 0)) {
			case Obj(nameSym): var name = nameSym.name();
				var object = objectTable.get(name);
				object == null || !object.isValue;
			default: true;
		};
	}

	/** Whether a caller's argument can stand for a callee's parameter: the same type, or an object where its base class is taken. */
	static function bindable(actual:IrType, formal:IrType):Bool
		return IrVerifier.sameType(actual, formal) || switch [actual, formal] {
			case [Obj(_), Obj(_)]: true;
			default: false;
		};

	/**
	 * The functions by their depth in the acyclic graph of calls to candidates across components, so that a function of one wave
	 * only inlines callees of the waves before it. There are as many waves as the graph is deep: a function left out of them would
	 * be inlined on the main thread alone.
	 */
	function wavesByDepth(resolved:IrMethodResolution):Array<Array<Int>> {
		var count = functions.length,
			levels:Array<Int> = [for (_ in 0...count) -1],
			inProgress:Array<Bool> = [for (_ in 0...count) false];
		function levelOf(id:Int):Int {
			var known = levels[id];
			// No cycle crosses components. Were there one, a wave leaves a caller of an unfinished callee to the serial pass.
			if (known >= 0 || inProgress[id])
				return known;
			inProgress[id] = true;
			var maxChild = -1, record = edgesOf(id), component = components[id];
			for (site in record.sites) {
				var target = if (site >= 0) functionId(site) else {
					var method = -site - 1,
						callee = resolveMethodReadOnly(resolved, record.receivers[method], record.methods[method]);
					callee == null ? -1 : idOfName(callee);
				};
				if (target >= 0 && components[target] != component && isCandidate(target)) {
					var level = levelOf(target);
					if (level > maxChild)
						maxChild = level;
				}
			}
			return levels[id] = maxChild + 1;
		}
		var waves:Array<Array<Int>> = [];
		for (id in 0...count) {
			var level = levelOf(id);
			while (waves.length <= level)
				waves.push([]);
			waves[level].push(id);
		}
		return waves;
	}

	/**
	 * Cold-build wave-parallel inlining, in the waves of `wavesByDepth`. Both single-threaded and multi-threaded
	 * runs execute the exact same wave order, keeping `.hl` output byte-identical across thread counts.
	 */
	function finishColdWaves(threads:Int):Void {
		final resolved:IrMethodResolution = methodResolution();
		resolved.materializeById(programIndex);
		for (object in program.objects)
			resolved.subtreeOf(object.name);
		var prePackets = packetNames();
		var waves = wavesByDepth(resolved);
		var waveCallees = new IrWaveCopyElisionCallees(idsByKey, pristine, resolved, MaxSubclassWalk),
			workers = [for (_ in 0...threads) new IrWaveWorker(table)],
			workerLock = new std.thread.Mutex(),
			waveBodies:Array<Null<IrBody>> = [],
			waveUnchanged:Array<Bool> = [];
		for (wave in waves) {
			var waveCount = wave.length;
			waveBodies.resize(waveCount);
			waveUnchanged.resize(waveCount);
			for (pos in 0...waveCount) {
				waveBodies[pos] = null;
				waveUnchanged[pos] = false;
			}
			if (threads > 1 && waveCount >= 32) {
				var nextWorker = 0;
				compiler.core.Parallel.forEachWith(waveCount, threads, () -> {
					workerLock.acquire();
					var worker = workers[nextWorker++];
					workerLock.release();
					return worker;
				}, (pos, worker) -> {
					if (finishColdOne(wave[pos], worker, resolved, prePackets, waveCallees)) {
						waveBodies[pos] = worker.lastBody;
						waveUnchanged[pos] = worker.lastUnchanged;
						worker.lastBody = null;
					}
				});
			} else {
				var worker = workers[0];
				for (pos in 0...waveCount)
					if (finishColdOne(wave[pos], worker, resolved, prePackets, waveCallees)) {
						waveBodies[pos] = worker.lastBody;
						waveUnchanged[pos] = worker.lastUnchanged;
						worker.lastBody = null;
					}
			}
			for (pos in 0...waveCount) {
				var body = waveBodies[pos];
				if (body != null) {
					var id = wave[pos];
					done[id] = body;
					finished[id] = true;
					sourceUnchanged[id] = waveUnchanged[pos];
					splices[id] = spliceRuleOf(body);
					waveBodies[pos] = null;
				}
			}
		}
	}

	function resolveMethodReadOnly(resolved:IrMethodResolution, receiver:IrType, method:String):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		return resolved.subtreeSizeReadOnly(typeName) > MaxSubclassWalk
			? null : resolved.uniqueImplementationReadOnly(typeName, method);
	}

	function resolveMethodReadOnlyById(resolved:IrMethodResolution, receiver:IrType, receiverId:SymbolId,
			methodSym:IrSymbol):Null<String> {
		if (!receiver.match(Obj(_)) || receiverId.isNone())
			return null;
		return resolved.subtreeSizeReadOnlyById(receiverId) > MaxSubclassWalk
			? null : resolved.uniqueImplementationReadOnlyById(receiverId, methodSym);
	}

	function finishColdOne(id:Int, worker:IrWaveWorker, resolved:IrMethodResolution,
			prePackets:compiler.core.Symbol.SymbolMap<Bool>, waveCallees:IrWaveCopyElisionCallees):Bool {
		var source = functions[id].encodedBody(),
			scratch = IrPassScratch.worker(),
			canSkipInline = source.name.startsWith("__")
				|| compiler.ir.passes.objects.IrInterfaceDispatch.isEntryKind(source.kind);
		// Pre-scan original rows before mutating `source`: if any inlinable callee is not yet finished, defer to sequential pass.
		var foundInline = false;
		if (allowInline && !canSkipInline) {
			for (block in 0...source.blockCount()) {
				var row = source.firstRow(block);
				while (row >= 0) {
					var op = source.opcode(row);
					if (op == IrOpcode.StaticClosure || op == IrOpcode.InstanceClosure) {
						var target = functionId(source.aux(row));
						if (target >= 0 && components[id] != components[target] && isCandidate(target)
							&& !finished[target])
							return false;
					} else {
						var status = checkWaveCallee(id, source, row, resolved);
						if (status < 0)
							return false;
						if (status > 0)
							foundInline = true;
					}
					row = source.nextRow(row);
				}
			}
		}
		var working = ownsSource(id) ? source.forEditing(scratch.bodyBuilder) : source.thaw(scratch.bodyBuilder),
			body = working,
			before = body.edits;
		if (allowInline) {
			if (!canSkipInline)
				body = inlineCallsWave(id, body, foundInline, worker, resolved, prePackets, waveCallees);
		} else if (profile.packedValueFields)
			IrScalarReplacement.runBody(body, table, scratch, false, true);
		if (loadStoreForwarding)
			IrLoadStoreForwarding.runBody(body, table, scratch);
		if (strengthReduction)
			IrStrengthReduction.runBody(body);
		worker.lastBody = body;
		worker.lastUnchanged = body == working && body.edits == before;
		return true;
	}

	/** Returns -1 if a candidate callee is not finished yet (defer), 0 if not inlinable, 1 if inlinable and ready. */
	function checkWaveCallee(callerId:Int, body:IrBody, row:Int, resolved:IrMethodResolution):Int {
		var id = waveCalleeId(callerId, body, row, resolved);
		if (id < 0)
			return 0;
		if (!finished[id])
			return -1;
		return done[id] != null && splicesAt(splices[id], done[id], body, row) ? 1 : 0;
	}

	function waveCalleeId(callerId:Int, body:IrBody, row:Int, resolved:IrMethodResolution):Int {
		var id = -1;
		switch body.opcode(row) {
			case IrOpcode.Call:
				id = functionId(body.aux(row));
			case IrOpcode.MethodCall:
				var receiver = body.operand(row, 0);
				var target = resolveMethodReadOnlyById(resolved, body.valueType(receiver), body.valueSymbolId(receiver),
					IrSymbol.at(body.aux(row) >> 1));
				if (target != null)
					id = idOfName(target);
			default:
		}
		if (id < 0 || components[callerId] == components[id])
			return -1;
		var original = functions[id], count = body.operandCount(row);
		if (!isCandidate(id) || original.arguments.length != count)
			return -1;
		for (index in 0...count)
			if (!bindable(body.valueType(body.operand(row, index)), original.arguments[index].type))
				return -1;
		return id;
	}

	function calleeOfWave(callerId:Int, body:IrBody, row:Int, resolved:IrMethodResolution):Null<IrBody> {
		var id = waveCalleeId(callerId, body, row, resolved);
		if (id < 0 || !finished[id] || !splicesAt(splices[id], done[id], body, row))
			return null;
		return done[id];
	}

	function inlineCallsWave(callerId:Int, body:IrBody, foundInline:Bool, worker:IrWaveWorker,
			resolved:IrMethodResolution, prePackets:compiler.core.Symbol.SymbolMap<Bool>,
			waveCallees:IrWaveCopyElisionCallees):IrBody {
		var found = foundInline;
		if (!found)
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0 && !found) {
					switch body.opcode(row) {
						case IrOpcode.CallClosure if (closureTarget(body, row) >= 0):
							found = true;
						case IrOpcode.ValueInit:
							var object =
								table.get(compiler.ir.IrTypeTools
								.valueObjectName(body.valueType(body.output(row))));
							if (object != null && object.isValue)
								found = true;
						default:
					}
					row = body.nextRow(row);
				}
				if (found)
					break;
			}
		if (!found && !IrCopyElision.hasCopiesBody(body))
			return body;
		var nextBlock = 0, expanded = false, scratch = IrPassScratch.worker();
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= nextBlock)
				nextBlock = body.blockId(block) + 1;
		var ownRows = body.rowLimit(), index = 0, from = -1, budget = new IrInlineBudget(body);
		while (index < body.blockCount()) {
			var call = -1, callee:Null<IrBody> = null;
			var row = from >= 0 ? from : body.firstRow(index);
			from = -1;
			while (row >= 0) {
				var made = false;
				if (body.opcode(row) == IrOpcode.CallClosure) {
					var def = closureTarget(body, row);
					if (def >= 0) {
						row = devirtualizeClosureCall(body, index, row, def);
						made = true;
					}
				}
				callee = made || row < ownRows ? calleeOfWave(callerId, body, row, resolved) : null;
				if (callee != null && budget.admits(body, index, row, callee, made)) {
					call = row;
					break;
				}
				callee = null;
				row = body.nextRow(row);
			}
			if (callee == null) {
				index++;
				continue;
			}
			budget.take();
			if (isStraightLine(callee)) {
				var before = body.previousRow(call);
				scratch.callExpansion.splice(body, index, call, callee, needsReceiverCheck(body, call));
				// Rescan the block while the budget lasts: a call it passed over may have a fresh argument now. Once it is spent only
				// calls after this one can still be admitted, and a rescan per call would be quadratic in a large block.
				if (budget.spent())
					from = before >= 0 ? body.nextRow(before) : body.firstRow(index);
				continue;
			}
			nextBlock = scratch.callExpansion.expand(body, index, call, callee, nextBlock,
				needsReceiverCheck(body, call));
			budget.onExpand();
			expanded = true;
			index++;
		}
		body.sweepAliases();
		var removedInstanceClosure = removeDeadClosures(body, scratch);
		if (expanded)
			body = IrValuePhiScalarization.runBody(body, table, worker.layout, prePackets, scratch);
		IrScalarReplacement.runBody(body, table, scratch, false, profile.packedValueFields, removedInstanceClosure);
		while (removedInstanceClosure && removeDeadClosures(body, scratch))
			IrScalarReplacement.runBody(body, table, scratch, false, profile.packedValueFields, true);
		IrCopyElision.runBody(body, waveCallees, scratch);
		return body;
	}

	/** How many callers deep `finishMemoizedWaves` follows the readers of a changed function when it counts its work. */
	static inline final DIRTY_READER_DEPTH = 3;

	/**
	 * Memoized wave-parallel inlining for cold compile-server builds and large signature edits (`>= 64` dirty functions):
	 * runs the exact same SCC-acyclic wave layering as `finishColdWaves`, keeps 1-file body edits on the serial path with
	 * zero overhead, freezes bodies and records dependencies on workers, then commits memos on the main thread
	 * in deterministic caller order.
	 */
	function finishMemoizedWaves(threads:Int):Void {
		var queries = this.queries, memos = this.memos;
		if (queries == null || memos == null)
			return;
		// What is inlined again is counted before any memo is verified: a function whose source changed, and one whose memo read
		// the form or the signature of such a function, a few callers deep. A declaration edit changes few sources and the forms
		// of all that splice them; a reader counted here whose callee comes out as it was costs only the waves' preparation.
		var count = functions.length, dirtyCount = 0, forms = queries.forms, callees = queries.callees;
		var dirty:Array<Bool> = [for (_ in 0...count) false];
		for (id in 0...count)
			if (!queries.madeFrom(slots[id], functions[id].version)) {
				dirty[id] = true;
				dirtyCount++;
			}
		var depth = 0, grew = dirtyCount > 0;
		while (grew && dirtyCount < 64 && depth++ < DIRTY_READER_DEPTH) {
			grew = false;
			for (id in 0...count) {
				if (dirty[id])
					continue;
				var slot = slots[id];
				for (position in 0...forms.readsMade(slot)) {
					var read = forms.readMade(slot, position), of = QueryRead.kind(read);
					if (of != forms.index && of != callees.index)
						continue;
					var readSlot = QueryRead.key(read),
						key = of == forms.index ? forms.keyOf(readSlot) : callees.keyOf(readSlot),
						callee = key < 0 ? -1 : idOfKey(key);
					if (callee >= 0 && dirty[callee]) {
						dirty[id] = true;
						dirtyCount++;
						grew = true;
						break;
					}
				}
				if (dirtyCount >= 64)
					break;
			}
		}
		if (dirtyCount < 64)
			return;
		final resolved:IrMethodResolution = methodResolution();
		resolved.materializeById(programIndex);
		resolved.readySubtrees();
		for (parent in subclasses.keys())
			resolved.subtreeOf(parent);
		// A source the session holds decoded is frozen here, before the waves read it. One it holds packed stays packed until a
		// wave is about to inline its function or a caller of it (`decodeSource`): a declaration edit inlines few of them again.
		for (id in 0...count)
			if (functions[id].bodyDecoded())
				sourceBody(functions[id]);
		var prePackets = packetNames();
		var waves = wavesByDepth(resolved);
		var workers = [
			for (_ in 0...threads)
				new IrMemoWaveWorker(objects, subclasses, idsByKey, functions, resolved, MaxSubclassWalk)
		],
			workerLock = new std.thread.Mutex(),
			waveDirty:Array<Int> = [],
			waveResults:Array<Null<IrMemoWaveResult>> = [];
		for (wave in waves) {
			waveDirty.truncate(0);
			for (id in wave) {
				if (finished[id])
					continue;
				if (holds(queries, id)) {
					if (!checkingMemo)
						take(queries, id);
					else
						finish(id);
					continue;
				}
				waveDirty.push(id);
			}
			var dirtyLen = waveDirty.length;
			if (dirtyLen == 0)
				continue;
			if (dirtyLen < 32) {
				for (id in waveDirty)
					finish(id);
				continue;
			}
			// The sources this wave's workers read are decoded on the main thread: each function's own, and those of what it
			// calls when copy elision can run (`ValueInit`). Any held spliceable callee forms referenced by this wave are
			// decoded too; if an inlined callee introduces a `ValueInit` reaching a packed target, `copyCallees.metPacked`
			// falls back to `finish(id)` on the main thread.
			for (id in waveDirty) {
				decodeSource(id);
				if (!allowInline)
					continue;
				var mayCopyElide = functions[id].body.mayContain(IrOpcode.ValueInit);
				var record = edgesOf(id);
				for (site in record.sites) {
					var target = if (site >= 0) functionId(site) else {
						var method = -site - 1,
							callee = resolveMethodReadOnly(resolved, record.receivers[method], record.methods[method]);
						callee == null ? -1 : idOfName(callee);
					};
					if (target >= 0 && mayCopyElide)
						decodeSource(target);
					if (target >= 0 && finished[target] && mayKeepForm(splices[target]) && done[target] == null
						&& heldForms[target] != null)
						finishedForm(target);
				}
			}
			waveResults.resize(dirtyLen);
			for (pos in 0...dirtyLen)
				waveResults[pos] = null;
			var nextWorker = 0;
			compiler.core.Parallel.forEachWith(dirtyLen, threads, () -> {
				workerLock.acquire();
				var worker = workers[nextWorker++];
				workerLock.release();
				return worker;
			}, (pos, worker) -> {
				waveResults[pos] = finishMemoOne(waveDirty[pos], worker, resolved, prePackets);
			});
			for (pos in 0...dirtyLen) {
				var id = waveDirty[pos], res = waveResults[pos];
				waveResults[pos] = null;
				if (res == null)
					finish(id);
				else
					commitMemoWaveResult(id, res, queries, memos);
			}
		}
	}

	/** Holds function `id`'s source decoded and frozen for the workers of the wave about to run. The build's thread only. */
	function decodeSource(id:Int):Void {
		var fn = functions[id], memos = this.memos;
		if (memos != null && !fn.bodyDecoded()) {
			memos.unpack(fn);
			sourceBody(fn);
		}
	}

	function finishMemoOne(id:Int, worker:IrMemoWaveWorker, resolved:IrMethodResolution,
			prePackets:compiler.core.Symbol.SymbolMap<Bool>):Null<IrMemoWaveResult> {
		var source = functions[id].body,
			scratch = IrPassScratch.worker(),
			canSkipInline = source.name.startsWith("__")
				|| compiler.ir.passes.objects.IrInterfaceDispatch.isEntryKind(source.kind);
		// Pre-scan original rows before mutating: if any candidate callee is not yet finished (or not decoded), defer.
		if (allowInline && !canSkipInline) {
			for (block in 0...source.blockCount()) {
				var row = source.firstRow(block);
				while (row >= 0) {
					var op = source.opcode(row);
					if (op == IrOpcode.StaticClosure || op == IrOpcode.InstanceClosure) {
						var target = functionId(source.aux(row));
						if (target >= 0 && components[id] != components[target] && isCandidate(target)) {
							if (!finished[target] || (mayKeepForm(splices[target]) && done[target] == null))
								return null;
						}
					} else {
						var target = waveCalleeId(id, source, row, resolved);
						if (target >= 0
							&& (!finished[target] || (mayKeepForm(splices[target]) && done[target] == null)))
							return null;
					}
					row = source.nextRow(row);
				}
			}
		}
		worker.beginFunction();
		var working = source.thaw(scratch.bodyBuilder),
			body = working,
			before = body.edits;
		if (allowInline) {
			if (!canSkipInline)
				body = inlineCallsMemoWave(id, body, worker, resolved, prePackets);
			if (worker.deferred || worker.copyCallees.metPacked) {
				if (body == working && body.edits == before)
					body.release();
				else
					body.recycle();
				return null;
			}
		} else if (profile.packedValueFields)
			IrScalarReplacement.runBody(body, worker.table, scratch, false, true);
		if (loadStoreForwarding)
			IrLoadStoreForwarding.runBody(body, worker.table, scratch);
		if (strengthReduction)
			IrStrengthReduction.runBody(body);
		var unchanged = body == working && body.edits == before;
		var formBody:Null<IrBody> = null;
		var cleanedBody:Null<IrBody> = null;
		var rule = 0;
		if (!unchanged) {
			if (looksInlinable(id) && (rule = keptRule(body)) != 0) {
				formBody = body.freeze(true, scratch.bodyBuilder);
				cleanedBody = cleanUpKept(body, scratch);
			} else {
				cleanUpPasses(body, scratch);
				cleanedBody = body.freeze(true, scratch.bodyBuilder);
			}
			// The body the passes edited is done with once compacted copies of it are what is kept.
			if (body != formBody && body != cleanedBody)
				body.recycle();
		} else
			body.release();
		return worker.finishFunction(formBody, rule, cleanedBody, unchanged);
	}

	function inlineCallsMemoWave(callerId:Int, body:IrBody, worker:IrMemoWaveWorker, resolved:IrMethodResolution,
			prePackets:compiler.core.Symbol.SymbolMap<Bool>):IrBody {
		var workerTable = worker.table;
		var found = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && !found) {
				if (calleeOfMemoWave(callerId, body, row, resolved, worker) != null)
					found = true;
				row = body.nextRow(row);
			}
			if (found)
				break;
		}
		if (!found)
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0 && !found) {
					switch body.opcode(row) {
						case IrOpcode.CallClosure if (closureTarget(body, row) >= 0):
							found = true;
						case IrOpcode.ValueInit:
							var object =
								workerTable.get(compiler.ir.IrTypeTools
								.valueObjectName(body.valueType(body.output(row))));
							if (object != null && object.isValue)
								found = true;
						default:
					}
					row = body.nextRow(row);
				}
				if (found)
					break;
			}
		if (worker.deferred || (!found && !IrCopyElision.hasCopiesBody(body)))
			return body;
		var nextBlock = 0, expanded = false, scratch = IrPassScratch.worker();
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= nextBlock)
				nextBlock = body.blockId(block) + 1;
		var ownRows = body.rowLimit(), index = 0, from = -1, budget = new IrInlineBudget(body);
		while (index < body.blockCount()) {
			var call = -1, callee:Null<IrBody> = null;
			var row = from >= 0 ? from : body.firstRow(index);
			from = -1;
			while (row >= 0) {
				var made = false;
				if (body.opcode(row) == IrOpcode.CallClosure) {
					var def = closureTarget(body, row);
					if (def >= 0) {
						row = devirtualizeClosureCall(body, index, row, def);
						made = true;
					}
				}
				callee = made || row < ownRows ? calleeOfMemoWave(callerId, body, row, resolved, worker) : null;
				if (callee != null && budget.admits(body, index, row, callee, made)) {
					call = row;
					break;
				}
				callee = null;
				row = body.nextRow(row);
			}
			if (worker.deferred)
				return body;
			if (callee == null) {
				index++;
				continue;
			}
			budget.take();
			if (isStraightLine(callee)) {
				var before = body.previousRow(call);
				scratch.callExpansion.splice(body, index, call, callee,
					needsReceiverCheckWith(body, call, workerTable));
				// Rescan the block while the budget lasts: a call it passed over may have a fresh argument now. Once it is spent only
				// calls after this one can still be admitted, and a rescan per call would be quadratic in a large block.
				if (budget.spent())
					from = before >= 0 ? body.nextRow(before) : body.firstRow(index);
				continue;
			}
			nextBlock = scratch.callExpansion.expand(body, index, call, callee, nextBlock,
				needsReceiverCheckWith(body, call, workerTable));
			budget.onExpand();
			expanded = true;
			index++;
		}
		body.sweepAliases();
		var removedInstanceClosure = removeDeadClosures(body, scratch);
		if (expanded)
			body = IrValuePhiScalarization.runBody(body, workerTable, worker.layout, prePackets, scratch);
		IrScalarReplacement.runBody(body, workerTable, scratch, false, profile.packedValueFields,
			removedInstanceClosure);
		while (removedInstanceClosure && removeDeadClosures(body, scratch))
			IrScalarReplacement.runBody(body, workerTable, scratch, false, profile.packedValueFields, true);
		IrCopyElision.runBody(body, worker.copyCallees, scratch);
		return body;
	}

	function calleeOfMemoWave(callerId:Int, body:IrBody, row:Int, resolved:IrMethodResolution,
			worker:IrMemoWaveWorker):Null<IrBody> {
		var id = -1;
		switch body.opcode(row) {
			case IrOpcode.Call:
				var symbolId = body.aux(row);
				id = functionId(symbolId);
				if (id < 0)
					worker.recordAbsentSymbol(IrSymbol.at(symbolId));
			case IrOpcode.MethodCall:
				var receiver = body.operand(row, 0);
				var target = resolveMethodMemoWaveById(resolved, worker.table, body.valueType(receiver),
					body.valueSymbolId(receiver), IrSymbol.at(body.aux(row) >> 1));
				if (target != null) {
					id = idOfName(target);
					if (id < 0)
						worker.recordAbsentName(target);
				}
			default:
		}
		if (id < 0)
			return null;
		var original = functions[id];
		worker.recordCallee(callerId);
		worker.recordCallee(id);
		if (components[callerId] == components[id])
			return null;
		var count = body.operandCount(row);
		if (!isCandidate(id) || original.arguments.length != count)
			return null;
		for (index in 0...count)
			if (!bindable(body.valueType(body.operand(row, index)), original.arguments[index].type))
				return null;
		// A callee met only in a form spliced here (a closure an inlined `keys()` makes) may be one this build holds, whose form is
		// decoded on the main thread when first read (`finishedForm`): the serial path splices it, so this function is left to it.
		if (!finished[id] || (done[id] == null && mayKeepForm(splices[id]))) {
			worker.deferred = true;
			return null;
		}
		worker.recordForm(id);
		return splicesAt(splices[id], done[id], body, row) ? done[id] : null;
	}

	function resolveMethodMemoWaveById(resolved:IrMethodResolution, workerTable:IrObjectTable, receiver:IrType,
			receiverId:SymbolId, methodSym:IrSymbol):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		var consulted = workerTable.consulted;
		if (consulted != null) {
			var name:Null<String> = typeName;
			while (name != null) {
				var descriptor = workerTable.get(name);
				name = descriptor == null || descriptor.base == null ? null : '${descriptor.base}';
			}
			var sub = resolved.subtreeReadOnly(typeName);
			if (sub != null) {
				for (n in sub)
					consulted.set(n, true);
				return sub.length > MaxSubclassWalk
					? null : resolved.uniqueImplementationReadOnlyById(receiverId, methodSym);
			}
			consulted.set(typeName, true);
			return resolved.uniqueImplementationReadOnlyById(receiverId, methodSym);
		}
		return resolved.subtreeSizeReadOnlyById(receiverId) > MaxSubclassWalk
			? null : resolved.uniqueImplementationReadOnlyById(receiverId, methodSym);
	}

	function recordAbsentCallee(symbol:IrSymbol, queries:IrInlineQueries, memos:IrStageMemos):Void {
		var key = symbol.functionKey(),
			callees = queries.callees,
			slot = callees.slotFor(key);
		if (callees.verifiedIn(slot) != 0 && callees.value(slot).component < 0)
			callees.hold(memos.database, slot);
		else
			callees.put(memos.database, key, IrInlineCallee.ABSENT);
		memos.database.record(callees, slot);
	}

	function commitMemoWaveResult(id:Int, res:IrMemoWaveResult, queries:IrInlineQueries, memos:IrStageMemos):Void {
		var slot = slots[id],
			original = functions[id],
			source = sourceBody(original),
			lastCleaned = queries.cleanedSource(slot, original.version);
		queries.begin(memos.database, slot);
		read(SETTINGS, "");
		var rCallees = res.readCallees;
		if (rCallees != null)
			for (calleeId in rCallees)
				memos.database.record(queries.callees, calleeSlots[calleeId]);
		var rForms = res.readForms;
		if (rForms != null)
			for (calleeId in rForms)
				memos.database.record(queries.forms, slots[calleeId]);
		var aSyms = res.absentSymbols;
		if (aSyms != null)
			for (sym in aSyms)
				recordAbsentCallee(sym, queries, memos);
		var aNames = res.absentNames;
		if (aNames != null)
			for (name in aNames)
				recordAbsentCallee(IrSymbol.of(name), queries, memos);
		var cSources = res.consultedSources;
		if (cSources != null)
			for (sourceName in cSources)
				read(SOURCE, sourceName);
		var cObjects = res.consultedObjects;
		if (cObjects != null)
			for (objectName in cObjects)
				read(OBJECT, objectName);
		var formBody = res.formBody;
		var result:Null<IrBody> = if (res.unchanged)
			source;
		else
			formBody;
		var form = IrInlinedForm.NONE;
		if (result != null)
			form = res.unchanged ? IrInlinedForm.ofSource(original, result) : IrInlinedForm.ofRule(result,
				res.formRule);
		queries.end(memos.database, slot, original.version, res.unchanged, form, false);
		done[id] = result;
		finished[id] = true;
		splices[id] = ruleOfForm(form);
		sourceUnchanged[id] = result != null && result == source;
		if (!res.unchanged) {
			var cleaned = res.cleanedBody;
			if (cleaned != null)
				cleanedForms[id] = IrFunction.ofBody(cleaned, original);
			else if (result != null)
				cleanedForms[id] = IrFunction.ofBody(result, original);
			else
				throw new InternalError('Memoized wave result for ${original.name} had neither form nor cleaned body');
		} else if (lastCleaned != null)
			cleanedForms[id] = keptCleanup(original, lastCleaned);
	}
}

private class IrMemoWaveResult {
	public final formBody:Null<IrBody>;

	/** The splice rule of `formBody` (`IrInliner.spliceRuleOf`), worked out on the worker. */
	public final formRule:Int;

	public final cleanedBody:Null<IrBody>;
	public final unchanged:Bool;
	public final readCallees:Null<Array<Int>>;
	public final readForms:Null<Array<Int>>;
	public final absentSymbols:Null<Array<IrSymbol>>;
	public final absentNames:Null<Array<String>>;
	public final consultedObjects:Null<Array<String>>;
	public final consultedSources:Null<Array<String>>;

	public function new(formBody:Null<IrBody>, formRule:Int, cleanedBody:Null<IrBody>, unchanged:Bool,
			readCallees:Null<Array<Int>>, readForms:Null<Array<Int>>, absentSymbols:Null<Array<IrSymbol>>,
			absentNames:Null<Array<String>>, consultedObjects:Null<Array<String>>,
			consultedSources:Null<Array<String>>) {
		this.formBody = formBody;
		this.formRule = formRule;
		this.cleanedBody = cleanedBody;
		this.unchanged = unchanged;
		this.readCallees = readCallees;
		this.readForms = readForms;
		this.absentSymbols = absentSymbols;
		this.absentNames = absentNames;
		this.consultedObjects = consultedObjects;
		this.consultedSources = consultedSources;
	}
}

private class IrMemoWaveWorker {
	public final table:IrObjectTable;
	public final layout:IrInlineValueLayout;
	public final copyCallees:IrMemoWaveCopyElisionCallees;
	final consultedMap:Map<String, Bool> = [];
	var readCallees:Null<Array<Int>> = null;
	var readForms:Null<Array<Int>> = null;

	/** Whether the function being inlined met a callee whose form a worker cannot read, which leaves it to the serial path. */
	public var deferred = false;

	var absentSymbols:Null<Array<IrSymbol>> = null;
	var absentNames:Null<Array<String>> = null;

	public function new(objects:Map<String, IrObject>, subclasses:Map<String, Array<String>>, idsByKey:Array<Int>,
			functions:Array<IrFunction>, resolved:IrMethodResolution,
			maxWalk:Int) {
		table = new IrObjectTable(objects, subclasses);
		table.consulted = consultedMap;
		layout = new IrInlineValueLayout(table);
		copyCallees = new IrMemoWaveCopyElisionCallees(idsByKey, functions, resolved, table, maxWalk);
	}

	public function beginFunction():Void {
		deferred = false;
		consultedMap.clear();
		readCallees = null;
		readForms = null;
		absentSymbols = null;
		absentNames = null;
		copyCallees.consultedSources = null;
		copyCallees.metPacked = false;
	}

	public inline function recordCallee(id:Int):Void {
		var list = readCallees;
		if (list == null) {
			list = [];
			readCallees = list;
		}
		list.push(id);
	}

	public inline function recordForm(id:Int):Void {
		var list = readForms;
		if (list == null) {
			list = [];
			readForms = list;
		}
		list.push(id);
	}

	public inline function recordAbsentSymbol(sym:IrSymbol):Void {
		var list = absentSymbols;
		if (list == null) {
			list = [];
			absentSymbols = list;
		}
		list.push(sym);
	}

	public inline function recordAbsentName(name:String):Void {
		var list = absentNames;
		if (list == null) {
			list = [];
			absentNames = list;
		}
		list.push(name);
	}

	public function finishFunction(formBody:Null<IrBody>, formRule:Int, cleanedBody:Null<IrBody>,
			unchanged:Bool):IrMemoWaveResult {
		var objs:Null<Array<String>> = null;
		for (key in consultedMap.keys()) {
			if (objs == null)
				objs = [];
			objs.push(key);
		}
		var result = new IrMemoWaveResult(formBody, formRule, cleanedBody, unchanged, readCallees, readForms,
			absentSymbols,
			absentNames, objs, copyCallees.consultedSources);
		readCallees = null;
		readForms = null;
		absentSymbols = null;
		absentNames = null;
		copyCallees.consultedSources = null;
		return result;
	}
}

private class IrMemoWaveCopyElisionCallees implements IrCopyElisionCallees {
	final idsByKey:Array<Int>;
	final functions:Array<IrFunction>;
	final resolved:IrMethodResolution;
	final workerTable:IrObjectTable;
	final maxWalk:Int;
	public var consultedSources:Null<Array<String>> = null;

	/**
	 * Whether copy elision asked for the source of a function the session holds packed, which only the build's thread decodes:
	 * the function being inlined is then left to the serial path, and what was worked out of it is dropped.
	 */
	public var metPacked = false;

	public function new(idsByKey:Array<Int>, functions:Array<IrFunction>, resolved:IrMethodResolution,
			workerTable:IrObjectTable, maxWalk:Int) {
		this.idsByKey = idsByKey;
		this.functions = functions;
		this.resolved = resolved;
		this.workerTable = workerTable;
		this.maxWalk = maxWalk;
	}

	public function bodyOf(name:String):Null<IrBody> {
		var symbol = IrSymbol.known(name);
		if (symbol == null)
			return null;
		var key = symbol.givenFunctionKey();
		if (key < 0 || key >= idsByKey.length)
			return null;
		var id = idsByKey[key];
		if (id < 0)
			return null;
		var fn = functions[id];
		if (!fn.bodyDecoded()) {
			metPacked = true;
			return null;
		}
		return fn.body;
	}

	public function resolveMethod(receiver:IrType, method:String):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		var consulted = workerTable.consulted;
		if (consulted != null) {
			var name:Null<String> = typeName;
			while (name != null) {
				var descriptor = workerTable.get(name);
				name = descriptor == null || descriptor.base == null ? null : '${descriptor.base}';
			}
			var sub = resolved.subtreeReadOnly(typeName);
			if (sub != null) {
				for (n in sub)
					consulted.set(n, true);
				return sub.length > maxWalk ? null : resolved.uniqueImplementationReadOnly(typeName, method);
			}
			consulted.set(typeName, true);
			return resolved.uniqueImplementationReadOnly(typeName, method);
		}
		return resolved.subtreeSizeReadOnly(typeName) > maxWalk
			? null : resolved.uniqueImplementationReadOnly(typeName, method);
	}

	public function consult(name:String):Void {
		var symbol = IrSymbol.known(name);
		if (symbol == null)
			return;
		var key = symbol.givenFunctionKey();
		if (key < 0 || key >= idsByKey.length || idsByKey[key] < 0)
			return;
		var list = consultedSources;
		if (list == null) {
			list = [];
			consultedSources = list;
		}
		list.push(name);
	}
}

private class IrWaveWorker {
	public final layout:IrInlineValueLayout;
	public var lastBody:Null<IrBody> = null;
	public var lastUnchanged = false;

	public function new(table:IrObjectTable) {
		layout = new IrInlineValueLayout(table);
	}
}

private class IrWaveCopyElisionCallees implements IrCopyElisionCallees {
	final idsByKey:Array<Int>;
	final pristine:Array<Null<IrBody>>;
	final resolved:IrMethodResolution;
	final maxWalk:Int;

	public function new(idsByKey:Array<Int>, pristine:Array<Null<IrBody>>, resolved:IrMethodResolution, maxWalk:Int) {
		this.idsByKey = idsByKey;
		this.pristine = pristine;
		this.resolved = resolved;
		this.maxWalk = maxWalk;
	}

	public function bodyOf(name:String):Null<IrBody> {
		var symbol = IrSymbol.known(name);
		if (symbol == null)
			return null;
		var key = symbol.givenFunctionKey();
		if (key < 0 || key >= idsByKey.length)
			return null;
		var id = idsByKey[key];
		if (id < 0)
			return null;
		var known = pristine[id];
		if (known == null)
			throw new InternalError('Copy elision read the source body of $name, which the inliner edits in place');
		return known;
	}

	public function resolveMethod(receiver:IrType, method:String):Null<String> {
		var typeName = switch receiver {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return null;
		};
		return resolved.subtreeSizeReadOnly(typeName) > maxWalk
			? null : resolved.uniqueImplementationReadOnly(typeName, method);
	}

	public function consult(name:String):Void {}
}

/**
 * What one function's source calls, for the inliner's call graph (`IrInliner.computeComponents`): its calls in row order, each the
 * callee's symbol id, or for a method call `-(index + 1)` into the receivers and methods; its size, whether it has a value copy,
 * and whether it may be inlined at all by its name and size. It depends on the function alone, so a session keeps it while it is given the same function (the components' step,
 * `IrWalkMemo`).
 */
class IrCallEdges {
	static final EMPTY_INTS:std.collections.ReadonlyArray<Int> = [];
	static final EMPTY_TYPES:std.collections.ReadonlyArray<IrType> = [];
	static final EMPTY_STRINGS:std.collections.ReadonlyArray<String> = [];

	public var sites(default, null):std.collections.ReadonlyArray<Int> = EMPTY_INTS;
	public var receivers(default, null):std.collections.ReadonlyArray<IrType> = EMPTY_TYPES;
	public var methods(default, null):std.collections.ReadonlyArray<String> = EMPTY_STRINGS;
	public var size(default, null) = 0;
	public var copies(default, null) = false;

	/**
	 * Whether the function looks small enough to inline by its name and its source alone (`IrInliner.looksInlinable`), and may be
	 * spliced at all, as no dispatch or adapter entry is, nor a struct's shared boxing helper (`IrInliner.isCandidate`); neither counts the program's entry point.
	 */
	public var inlinable(default, null) = false;

	public var candidate(default, null) = false;

	/** The function's parameter types (`IrInliner.parameterTypes`), worked out once; null until then. */
	public var parameters:Null<Array<Int>> = null;

	function new() {}

	public static function read(body:IrBody):IrCallEdges {
		var edges = new IrCallEdges(), name = body.name;
		edges.size = body.instructionCount();
		edges.inlinable = !name.startsWith("__")
			&& edges.size <= (body.inlineHint ? IrInliner.HintBudget : IrInliner.SmallBudget) * 2;
		edges.candidate = edges.inlinable && !IrTypedDispatch.isDispatchOrEntry(body.kind)
			&& !compiler.ir.passes.values.IrValueInterfaceBoxes.isWrap(name);
		// The sites, at most one a row, copied out at their number.
		var arena = IrScratchArena.worker(),
			mark = arena.save(),
			sites = arena.alloc<Int>(body.rowLimit()),
			siteCount = 0,
			receivers:Null<Array<IrType>> = null,
			methods:Null<Array<String>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ValueInit if (!edges.copies && IrCopyElision.isValueCopyRow(body, row)):
						edges.copies = true;
					case IrOpcode.Call, IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						sites.set(siteCount++, body.aux(row));
					case IrOpcode.MethodCall:
						if (receivers == null) {
							receivers = [];
							methods = [];
						}
						sites.set(siteCount++, -receivers.length - 1);
						receivers.push(body.valueType(body.operand(row, 0)));
						if (methods != null)
							methods.push(body.symbol(row).name);
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (siteCount > 0) {
			var kept:Array<Int> = [];
			kept.resize(siteCount);
			for (index in 0...siteCount)
				kept[index] = sites.get(index);
			edges.sites = kept;
		}
		IrScratchArena.release(arena, mark);
		if (receivers != null)
			edges.receivers = receivers;
		if (methods != null)
			edges.methods = methods;
		return edges;
	}

	/** Writes `edges` for the query store: a callee by its name, a receiver's type through the segment's identities. */
	public static function write(edges:IrCallEdges, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(edges.size);
		output.flag(edges.copies);
		output.flag(edges.inlinable);
		output.flag(edges.candidate);
		output.count(edges.sites.length);
		for (site in edges.sites) {
			output.flag(site >= 0);
			if (site >= 0)
				output.text(IrSymbol.at(site).name);
			else
				output.int(-site - 1);
		}
		output.count(edges.methods.length);
		for (index in 0...edges.methods.length) {
			output.int(table.typeIndex(edges.receivers[index]));
			output.text(edges.methods[index]);
		}
	}

	public static function readStored(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrCallEdges {
		var edges = new IrCallEdges();
		edges.size = input.int();
		edges.copies = input.flag();
		edges.inlinable = input.flag();
		edges.candidate = input.flag();
		var siteCount = input.count();
		if (siteCount > 0)
			edges.sites = [for (_ in 0...siteCount) input.flag() ? IrSymbol.of(input.text()).id : -input.int() - 1];
		var methodCount = input.count();
		if (methodCount > 0) {
			var receivers:Array<IrType> = [], methods:Array<String> = [];
			for (_ in 0...methodCount) {
				receivers.push(table.typeAt(input.int()));
				methods.push(input.text());
			}
			edges.receivers = receivers;
			edges.methods = methods;
		}
		return edges;
	}

	/** Whether `edges` makes no calls, so the function is always a singleton SCC and inert to `IrInliner.COMPONENTS`. */
	public static inline function inert(edges:IrCallEdges):Bool
		return edges.sites.length == 0;

	public static function same(left:IrCallEdges, right:IrCallEdges):Bool
		return sameCalls(left, right) && left.size == right.size && left.copies == right.copies
			&& left.inlinable == right.inlinable && left.candidate == right.candidate;

	/**
	 * Whether `other` names the same calls, which is all the call graph's components are worked out from (the components' step
	 * compares a function's summaries by it); the size and copies are read from the summary each build settles.
	 */
	public static function sameCalls(left:IrCallEdges, right:IrCallEdges):Bool {
		if (left.sites.length != right.sites.length || left.methods.length != right.methods.length)
			return false;
		for (index in 0...left.sites.length)
			if (left.sites[index] != right.sites[index])
				return false;
		for (index in 0...left.methods.length)
			if (left.methods[index] != right.methods[index]
				|| !IrVerifier.sameType(left.receivers[index], right.receivers[index]))
				return false;
		return true;
	}
}
