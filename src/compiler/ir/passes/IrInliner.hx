package compiler.ir.passes;

import compiler.core.ColdIntPool;
import compiler.core.IntColumn;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrArgEscapeSummary;
import compiler.ir.analysis.IrMethodResolution;
import compiler.ir.analysis.IrScratchArena;
import compiler.ir.codec.IrFunctionStateEquality;
import compiler.ir.inspect.IrInstrumentation;
import compiler.ir.inspect.IrInstrumentation.IrInstrumentationScope;
import compiler.ir.passes.IrInlinePolicy.IrInlineBudget;
import compiler.ir.passes.IrInlineQueries.IrInlinerScratch;
import compiler.ir.passes.cleanup.IrCopyElision;
import compiler.ir.passes.cleanup.IrDeadTryRegions;
import compiler.ir.passes.cleanup.IrLoadStoreForwarding;
import compiler.ir.passes.cleanup.IrStrengthReduction;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.passes.scalars.IrScalarReplacement;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValuePhiScalarization;
import compiler.ir.pipeline.IrFunctionPass.IrFactSource;
import compiler.ir.pipeline.TargetProfile;
import compiler.ir.reuse.IrStageFacts;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStepKey;
import compiler.query.ComputedQueryKind;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryRead;
import std.text.StringBuilder;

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
 * Inlines small callees into their callers. See docs/design/INLINING_AND_VALUE_TYPES.md.
 *
 * The pass never mutates a function it was given: cached IR is shared between compiles and transaction snapshots, so a
 * caller that changes is rebuilt as a new IrFunction and unchanged callers keep their identity. Decisions depend only
 * on IR content, never on the order of `program.functions`, so an incremental build matches a clean one.
 */
@:allow(compiler.ir.passes)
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

	/** Instructions of the largest callee a C build leaves its C compiler to inline (`IrInlineBudget.leftToC`). */
	public static inline final CCalleeBudget = 8;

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
	final release:Bool;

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
			?lastLayout:IrInlineLayout, ?edges:Array<Null<IrCallEdges>>, release:Bool = false) {
		this.allowInline = options.inlining;
		this.release = release;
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
			this.settings = IrInlinePolicy.settingsText(entryPoint, profile, allowInline, loadStoreForwarding,
				strengthReduction, release);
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
				for (i in 0...record.siteCount()) {
					var site = record.siteAt(i);
					var target = if (site >= 0) {
						functionId(site);
					} else {
						var method = -site - 1,
							callee = resolveMethod(record.receiverAt(method), record.methodNameAt(method));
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
			for (i in 0...record.siteCount()) {
				var site = record.siteAt(i);
				if (site >= 0) {
					var target = functionId(site);
					if (target >= 0)
						calls.push(target);
				} else {
					var method = -site - 1,
						callee = resolveMethod(record.receiverAt(method), record.methodNameAt(method)),
						target = callee == null ? -1 : idOfName(callee);
					if (target >= 0)
						calls.push(target);
				}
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

	/** What an object fact says of `name`: its description and its direct subclasses; an object not in the program has its own. */
	function objectText(name:String):String {
		var object = objects.get(name);
		if (object == null)
			return "absent " + name;
		var text = IrInlinePolicy.describe(object), children = subclasses.get(name);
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
			?passScratch:IrPassScratch, ?changes:compiler.ir.pipeline.IrFunctionStages.IrStageChanges,
			release:Bool = false):Array<String> {
		var settings = options == null ? new compiler.CompileOptions() : options;
		var received = changes == null ? 0 : changes.producer;
		if (stageMemos != null && !settings.checkReuse && instrument == null) {
			var fastResult = runFast(program, profile, settings, stageMemos, passScratch, changes, release);
			if (fastResult != null)
				return fastResult;
		}
		if (changes != null)
			changes.clear();
		var inliner = new IrInliner(program, profile, settings, stageMemos, passScratch, null, null, null, release),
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
			IrInlineWave.finishColdWaves(inliner, threads);
		else if (inliner.memoizes && unique && threads > 1 && inputFunctions.length >= 64)
			IrInlineWave.finishMemoizedWaves(inliner, threads);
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
			changes:Null<compiler.ir.pipeline.IrFunctionStages.IrStageChanges>, release:Bool):Null<Array<String>> {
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
		var wantSettings = IrInlinePolicy.settingsText(program.entryPoint, profile, options.inlining,
			options.loadStoreForwarding, options.strengthReduction, release);
		if (layout.settings != wantSettings
			|| !sameEnumArray(layout.enums, program.enums)
			|| !IrInlinePolicy.describedAlike(layout.objects, program.objects))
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
				for (i in 0...record.siteCount()) {
					var site = record.siteAt(i);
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
							receiver = record.receiverAt(method),
							typeName = switch receiver {
								case Obj(nameSym): nameSym.name();
								default: null;
							},
								callee = (typeName == null
								|| resolved.subtreeSizeReadOnly(typeName) > MaxSubclassWalk) ? null
								: resolved.uniqueImplementationReadOnly(typeName, record.methodNameAt(method));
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

		var inliner = new IrInliner(program, profile, options, stageMemos, passScratch, last, layout, edges, release);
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

	/** Cleanup after keeping an inline form. Delegated to `IrInlinePolicy.cleanUpKept`. */
	static inline function cleanUpKept(working:IrBody, scratch:IrPassScratch):Null<IrBody>
		return IrInlinePolicy.cleanUpKept(working, scratch);

	static inline function cleanUpPasses(body:IrBody, scratch:IrPassScratch):Void
		IrInlinePolicy.cleanUpPasses(body, scratch);

	/** Run cleanup without publishing a result. Null means the original function can be reused. */
	function cleanUpUnfrozen(fn:IrFunction, inlined:IrBody, scratch:IrPassScratch):Null<IrBody> {
		var edit = IrBodyEdit.open(inlined, scratch.bodyBuilder);
		IrInlinePolicy.cleanUpPasses(edit.acquire(scratch.bodyBuilder), scratch);
		var id = idOfKey(fn.symbol.givenFunctionKey());
		if (id >= 0 && sourceUnchanged[id] && !edit.hasEdits()) {
			edit.discard();
			return null;
		}
		return edit.take();
	}

	function cleanUpWith(fn:IrFunction, inlined:IrBody, scratch:IrPassScratch):IrFunction {
		var body = cleanUpUnfrozen(fn, inlined, scratch);
		if (body == null) {
			var own = fn.body;
			if (!own.frozen)
				own.freeze(false, null, memoizes);
			return fn;
		}
		return IrFunction.ofBody(IrBodyEdit.publishBody(inlined, inlined.frozen, body, memoizes, scratch.bodyBuilder),
			fn);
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
				for (i in 0...record.siteCount()) {
					var site = record.siteAt(i);
					var target = if (site >= 0) functionId(site) else {
						var method = -site - 1,
							callee = IrInlineWave.resolveMethodReadOnly(resolved, record.receiverAt(method),
								record.methodNameAt(method));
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
		return IrBodyEdit.acquireBody(source, passScratch.bodyBuilder, false, memoizes || !ownsSource(id));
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

	/** Whether `form` gets the budget of an `inline` function (`IrInlinePolicy.hinted`). */
	public static inline function hinted(form:IrBody):Bool
		return IrInlinePolicy.hinted(form);

	/** Whether `form` is a lambda of the source, or its copy in another call ABI (`IrInlinePolicy.isLambda`). */
	public static inline function isLambda(form:IrBody):Bool
		return IrInlinePolicy.isLambda(form);

	/** Whether a lambda `form` is small enough to copy where its closure stays (`IrInlinePolicy.fitsCopied`). */
	public static inline function fitsCopied(form:IrBody):Bool
		return IrInlinePolicy.fitsCopied(form);

	/** Which calls may splice `form`, an inlined form (`IrInlinePolicy.spliceRuleOf`). */
	public static inline function spliceRuleOf(form:IrBody):Int
		return IrInlinePolicy.spliceRuleOf(form);

	static inline function ruleOfForm(form:IrInlinedForm):Int
		return IrInlinePolicy.ruleOfForm(form);

	static inline function splicesAt(rule:Int, form:Null<IrBody>, body:IrBody, row:Int):Bool
		return IrInlinePolicy.splicesAt(rule, form, body, row);

	static inline function mayKeepForm(rule:Int):Bool
		return IrInlinePolicy.mayKeepForm(rule);

	/** Within the allocation budget, records which arguments stay local (`IrInlinePolicy.allocationMaskOf`). */
	public static inline function allocationMaskOf(form:IrBody):Int
		return IrInlinePolicy.allocationMaskOf(form);

	/** Whether a caller may splice `form`, an inlined form (`IrInlinePolicy.spliceableForm`). */
	public static inline function spliceableForm(form:IrBody):Bool
		return IrInlinePolicy.spliceableForm(form);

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
		else if (unchanged) {
			var source = sourceBody(original);
			IrBodyEdit.discardBody(source, source.frozen, body);
			source;
		} else if (looksInlinable(id) && (rule = keptRule(body)) != 0)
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
			if (!IrInlinePolicy.bindable(body.valueType(body.operand(row, index)), original.arguments[index].type))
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
		return IrInlinePolicy.fits(fn);

	static inline function keptRule(form:IrBody):Int
		return IrInlinePolicy.keptRule(form);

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
						case IrOpcode.CallClosure if (IrInlinePolicy.closureTarget(body, row) >= 0):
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
		var didWork = found || IrCopyElision.hasCopiesBody(body);
		var expanded = false, removedInstanceClosure = false;
		if (didWork) {
			var nextBlock = 0;
			for (block in 0...body.blockCount())
				if (body.blockId(block) >= nextBlock)
					nextBlock = body.blockId(block) + 1;
			// Only the body's own rows are call sites: rows spliced in are a callee's final form, its calls already decided by the callee.
			var ownRows = body.rowLimit(),
				index = 0,
				from = -1,
				budget = new IrInlineBudget(body, profile.cInlinesCalls);
			while (index < body.blockCount()) {
				var call = -1, callee:Null<IrBody> = null;
				var row = from >= 0 ? from : body.firstRow(index);
				from = -1;
				while (row >= 0) {
					var made = false, moves = false;
					if (body.opcode(row) == IrOpcode.CallClosure) {
						var def = IrInlinePolicy.closureTarget(body, row);
						if (def >= 0) {
							moves = IrInlinePolicy.usedOnce(body, body.output(def));
							row = IrInlinePolicy.devirtualizeClosureCall(body, index, row, def);
							made = true;
						}
					}
					callee = made || row < ownRows ? calleeOf(body, row) : null;
					if (callee != null && budget.admits(body, index, row, callee, made, moves)) {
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
				if (IrInlinePolicy.isStraightLine(callee)) {
					var before = body.previousRow(call);
					// Splice into the calling block: no new block, no phi. Rescan the block for the caller's own calls after it.
					passScratch.callExpansion.splice(body, index, call, callee, needsReceiverCheck(body, call),
						profile.inlineRecords);
					// Rescan the block while the budget lasts: a call it passed over may have a fresh argument now. Once it is spent only
					// calls after this one can still be admitted, and a rescan per call would be quadratic in a large block.
					if (budget.spent())
						from = before >= 0 ? body.nextRow(before) : body.firstRow(index);
					continue;
				}
				nextBlock = passScratch.callExpansion.expand(body, index, call, callee, nextBlock,
					needsReceiverCheck(body, call), profile.inlineRecords);
				budget.onExpand();
				expanded = true;
				// Continue with the first inlined block, which holds no call site of the caller's own.
				index++;
			}
			body.sweepAliases();
			IrInlinePolicy.foldClosureNullTests(body);
			removedInstanceClosure = IrInlinePolicy.removeDeadClosures(body, passScratch);
		}
		if (release && IrInlinePolicy.selfInlineOnce(body, table, passScratch, profile, (b, r) -> {
			var receiver = b.operand(r, 0);
			return resolveMethodById(b.valueType(receiver), b.valueSymbolId(receiver),
				IrSymbol.at(b.aux(r) >> 1)) == b.name;
		})) {
			expanded = true;
			didWork = true;
		}
		if (!didWork)
			return body;
		if (expanded)
			body = IrValuePhiScalarization.runBody(body, table, phiLayout(), packetNames(), passScratch);
		takeApart(body, table, passScratch, removedInstanceClosure, expanded);
		IrCopyElision.runBody(body, this, passScratch);
		return body;
	}

	/**
	 * Takes apart what inlining left behind in `body`: the objects only read and written through their fields, closure
	 * environments among them once their closures are gone (`removedInstanceClosure`), and, after an `expanded` callee, the
	 * `try` regions of its cleanups that nothing can throw in any more (ADR 0028). Removing a region frees what its handlers
	 * held, so it is followed by the replacement again.
	 */
	function takeApart(body:IrBody, objectTable:IrObjectTable, scratch:IrPassScratch, removedInstanceClosure:Bool,
			expanded:Bool):Void {
		var valueFields = profile.packedValueFields;
		IrScalarReplacement.runBody(body, objectTable, scratch, false, valueFields, removedInstanceClosure);
		while (removedInstanceClosure && IrInlinePolicy.removeDeadClosures(body, scratch))
			IrScalarReplacement.runBody(body, objectTable, scratch, false, valueFields, true);
		if (expanded && IrDeadTryRegions.runBody(body, objectTable, scratch))
			IrScalarReplacement.runBody(body, objectTable, scratch, false, valueFields, removedInstanceClosure);
	}
	/** Value receivers are non-null values; reference receivers must retain the method call's null check. */
	function needsReceiverCheck(body:IrBody, call:Int):Bool
		return IrInlinePolicy.needsReceiverCheckWith(body, call, table);
}

/**
 * What one function's source calls, for the inliner's call graph (`IrInliner.computeComponents`): its calls in row order, each the
 * callee's symbol id, or for a method call `-(index + 1)` into the receivers and methods; its size, whether it has a value copy,
 * and whether it may be inlined at all by its name and size. It depends on the function alone, so a session keeps it while it is given the same function (the components' step,
 * `IrWalkMemo`).
 */
class IrCallEdges {
	static inline final HEADER_SIZE = 2;
	static inline final FLAG_COPIES = 1;
	static inline final FLAG_INLINABLE = 2;
	static inline final FLAG_CANDIDATE = 4;

	/**
	 * Packed slice `[sitesLen, methodsLen, sites..., (receiverTypeId, methodSymbolId)...]`, or null when no calls.
	 */
	var data:Null<IntColumn> = null;

	/** Offset into `data` once packed into `ColdIntPool`, or -1 when `data` is a standalone unpacked `IntColumn`. */
	var dataStart = 0;

	public var size(default, null) = 0;
	var flags = 0;

	public var copies(get, never):Bool;
	public var inlinable(get, never):Bool;
	public var candidate(get, never):Bool;

	inline function get_copies():Bool
		return (flags & FLAG_COPIES) != 0;

	inline function get_inlinable():Bool
		return (flags & FLAG_INLINABLE) != 0;

	inline function get_candidate():Bool
		return (flags & FLAG_CANDIDATE) != 0;

	/** The function's parameter types (`IrInliner.parameterTypes`), worked out once; null until then. */
	public var parameters:Null<Array<Int>> = null;

	function new() {}

	inline function base():Int
		return dataStart < 0 ? 0 : dataStart;

	public inline function siteCount():Int {
		var col = data;
		return col == null ? 0 : col[base()];
	}

	public inline function siteAt(index:Int):Int {
		var col = data;
		return col == null ? 0 : col[base() + HEADER_SIZE + index];
	}

	public inline function methodCount():Int {
		var col = data;
		return col == null ? 0 : col[base() + 1];
	}

	public inline function receiverAt(index:Int):IrType {
		var col = data, b = base();
		return IrTypeIds.type(col == null ? 0 : col[b + HEADER_SIZE + col[b] + index * 2]);
	}

	public inline function methodNameAt(index:Int):String {
		var col = data, b = base();
		return SymbolId.fromInt(col == null ? 0 : col[b + HEADER_SIZE + col[b] + index * 2 + 1]).name();
	}

	/** Moves unpacked `data` into `pool` so it leaves the GC heap for `ColdArena` at idle. */
	public function packCold(pool:ColdIntPool):Void {
		var col = data;
		if (col == null || dataStart >= 0)
			return;
		pool.appendSlice(col, 0, col.length);
		col.release();
		data = pool.lastChunk;
		dataStart = pool.lastStart;
	}

	public static function read(body:IrBody):IrCallEdges {
		var edges = new IrCallEdges(), name = body.name;
		edges.size = body.instructionCount();
		var inlinable = !name.startsWith("__") && (body.nonNullMask & IrBody.NO_INLINE) == 0
			&& edges.size <= (IrInliner.hinted(body) ? IrInliner.HintBudget : IrInliner.SmallBudget) * 2;
		var candidate = inlinable && !IrTypedDispatch.isDispatchOrEntry(body.kind)
			&& !compiler.ir.passes.values.IrValueInterfaceBoxes.isWrap(name);
		var flags = (inlinable ? FLAG_INLINABLE : 0) | (candidate ? FLAG_CANDIDATE : 0);
		// The sites, at most one a row, copied out at their number.
		var arena = IrScratchArena.worker(),
			mark = arena.save(),
			sites = arena.alloc<Int>(body.rowLimit()),
			siteCount = 0,
			methodPairs:Null<Array<Int>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ValueInit if ((flags & FLAG_COPIES) == 0 && IrCopyElision.isValueCopyRow(body, row)):
						flags |= FLAG_COPIES;
					case IrOpcode.Call, IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
						sites.set(siteCount++, body.aux(row));
					case IrOpcode.MethodCall:
						if (methodPairs == null)
							methodPairs = [];
						sites.set(siteCount++, -(methodPairs.length >> 1) - 1);
						methodPairs.push(body.valueTypeId(body.operand(row, 0)));
						methodPairs.push(body.symbol(row).symbolId().toInt());
					default:
				}
				row = body.nextRow(row);
			}
		}
		edges.flags = flags;
		var methodInts = methodPairs == null ? 0 : methodPairs.length;
		if (siteCount > 0 || methodInts > 0) {
			var size = HEADER_SIZE + siteCount + methodInts;
			var col = new IntColumn();
			col.reserve(size);
			col.resize(size);
			col[0] = siteCount;
			col[1] = methodInts >> 1;
			for (index in 0...siteCount)
				col[HEADER_SIZE + index] = sites.get(index);
			if (methodPairs != null)
				for (index in 0...methodInts)
					col[HEADER_SIZE + siteCount + index] = methodPairs[index];
			edges.data = col;
			edges.dataStart = -1;
		}
		IrScratchArena.release(arena, mark);
		return edges;
	}

	/** Writes `edges` for the query store: a callee by its name, a receiver's type through the segment's identities. */
	public static function write(edges:IrCallEdges, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		output.int(edges.size);
		output.flag(edges.copies);
		output.flag(edges.inlinable);
		output.flag(edges.candidate);
		var sCount = edges.siteCount();
		output.count(sCount);
		for (index in 0...sCount) {
			var site = edges.siteAt(index);
			output.flag(site >= 0);
			if (site >= 0)
				output.text(IrSymbol.at(site).name);
			else
				output.int(-site - 1);
		}
		var mCount = edges.methodCount();
		output.count(mCount);
		for (index in 0...mCount) {
			output.int(table.typeIndex(edges.receiverAt(index)));
			output.text(edges.methodNameAt(index));
		}
	}

	public static function readStored(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrCallEdges {
		var edges = new IrCallEdges();
		edges.size = input.int();
		var flags = 0;
		if (input.flag())
			flags |= FLAG_COPIES;
		if (input.flag())
			flags |= FLAG_INLINABLE;
		if (input.flag())
			flags |= FLAG_CANDIDATE;
		edges.flags = flags;
		var siteCount = input.count();
		var sites:Null<Array<Int>> = siteCount > 0 ? [
			for (_ in 0...siteCount)
				input.flag() ? IrSymbol.of(input.text()).id : -input.int() - 1
		] : null;
		var methodCount = input.count();
		if (siteCount > 0 || methodCount > 0) {
			var size = HEADER_SIZE + siteCount + methodCount * 2;
			var col = new IntColumn();
			col.reserve(size);
			col.resize(size);
			col[0] = siteCount;
			col[1] = methodCount;
			if (sites != null)
				for (i in 0...siteCount)
					col[HEADER_SIZE + i] = sites[i];
			var at = HEADER_SIZE + siteCount;
			for (_ in 0...methodCount) {
				col[at++] = IrTypeIds.id(table.typeAt(input.int()));
				col[at++] = SymbolTable.intern(input.text()).toInt();
			}
			edges.data = col;
			edges.dataStart = -1;
		}
		return edges;
	}

	/** Whether `edges` makes no calls, so the function is always a singleton SCC and inert to `IrInliner.COMPONENTS`. */
	public static inline function inert(edges:IrCallEdges):Bool
		return edges.siteCount() == 0;

	public static function same(left:IrCallEdges, right:IrCallEdges):Bool
		return sameCalls(left, right) && left.size == right.size && left.flags == right.flags;

	/**
	 * Whether `other` names the same calls, which is all the call graph's components are worked out from (the components' step
	 * compares a function's summaries by it); the size and copies are read from the summary each build settles.
	 */
	public static function sameCalls(left:IrCallEdges, right:IrCallEdges):Bool {
		if (left == right)
			return true;
		var ld = left.data, rd = right.data;
		if (ld == null || rd == null)
			return ld == rd;
		var lb = left.base(), rb = right.base();
		var sCount = ld[lb], mCount = ld[lb + 1];
		if (sCount != rd[rb] || mCount != rd[rb + 1])
			return false;
		var total = sCount + mCount * 2;
		for (index in 0...total)
			if (ld[lb + HEADER_SIZE + index] != rd[rb + HEADER_SIZE + index])
				return false;
		return true;
	}
}
