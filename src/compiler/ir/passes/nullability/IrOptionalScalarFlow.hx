package compiler.ir.passes.nullability;

import std.text.StringBuilder;
import compiler.ir.IrFieldStorage;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.IrTypeIds;
import compiler.ir.IrPosition;
import compiler.ir.IrOpcode;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.gen.IrGenerator;
import compiler.ir.IrProgramIndex;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.analysis.IrMethodResolution;
import compiler.ir.IrObjectTable;
import compiler.ir.IrProviders;
import compiler.ir.IrSymbol;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.core.Provides.ProviderOperation;
import compiler.ir.Ir;
import compiler.ir.IrTypeIdentity;
import compiler.ir.passes.values.IrInlineValueLayout.IrInlineValueSlot;
import compiler.ir.passes.nullability.IrOptionalValueFlow.IrOptionalHelpers;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWalkTables;
import compiler.ir.reuse.IrStepKey;
import compiler.ir.reuse.IrResultCodec.IrStepCodec;
import compiler.ir.reuse.IrWarmRecords.IrOptionalScalarFlowCache;
import runtime.EnumOf;

private typedef OptionalAlias = {
	final root:Int;
	final path:Array<String>;
	final typeName:String;
}
private typedef OptionalClosure = {
	final name:String;

	/** The receiver bound to an instance closure; -1 for a static one. */
	final receiver:IrValueId;
}

/**
 * Scalar components for optional values that do not need a boxed representation, per function (`IrFunctionPass`). A function's
 * summary says whether its types name a nullable object at all (`NULLABLE_OBJECTS`) and whether it calls an optional value
 * helper (`CALLS_HELPERS`). Its rewrite reads, for each nullable object its signature and values have, whether the object is a
 * value class (`VALUE`); for a function with an optional value, also whether there is any candidate (`ANY`) and then whether
 * each function it calls is one and the signature its scalar form is called by (`CANDIDATE`), what it reads of the classes it
 * touches (`OBJECT`), of the values' slots (`LAYOUT`, per value), of the methods it resolves (`METHOD`, `UNIQUE`) and of the
 * callees it passes a place to (`CALLEE`). It asks for the copy, box and unbox helpers the function it hands on calls, the
 * receiver checks and the component wrappers. `finish` adds the candidates' scalar forms, the receiver checks and the helpers,
 * each derived (`IrFunctionStages.derived`) from what it reads the same way. The choice stays the whole fixpoint, kept as a
 * session step (`CHOICE`): its rewrites, not its run, are what scale with the program, and they read it per callee.
 */
class IrOptionalScalarFlow extends IrFunctionPass {
	public static inline final PREFIX = "$optional-scalar:";
	public static inline final WRAPPER = "$optional-components:";

	static inline final STAGE = "optional-scalar-flow";

	// Facts.

	/** Whether an object, by name, is a value class: 1 or 0. */
	static inline final VALUE = 0;

	/**
	 * The fact of a function by name: 0 when it is not a candidate, else what a call of it reads of the choice, interned: the
	 * types of its arguments and result, which its scalar form's signature is made from.
	 */
	static inline final CANDIDATE = 1;

	/** The declaration of a class, by name (`objectText`): its base, whether it is a value and its fields. */
	static inline final OBJECT = 2;

	/** The slots of an optional value, by the value's name. */
	static inline final LAYOUT = 3;

	/** The method a class resolves a name to, by class and method name. */
	static inline final METHOD = 4;

	/** The one implementation every subclass of a class has of a method, by class and method name. */
	static inline final UNIQUE = 5;

	/** What passing a place to a function reads of it (`calleeText`), by its name. */
	static inline final CALLEE = 6;

	/**
	 * The fact of the choice as a whole, by the empty key: 1 when there is any candidate, else 0. A rewrite reads it before any
	 * call's `CANDIDATE` or the method resolution of a call that may run one, and reads neither while there is none.
	 */
	static inline final ANY = 7;

	// Requests, besides the optional value helpers (`IrOptionalHelpers`).

	/** The component wrapper of a value class. */
	static inline final WRAPPER_REQUEST = 3;

	/** The receiver check of a class. */
	static inline final CHECK = 4;

	// Summaries.
	static inline final NULLABLE_OBJECTS = 1;
	static inline final CALLS_HELPERS = 2;

	final index:IrProgramIndex;
	final declarations:Array<IrObject>;
	var objects:Null<IrObjectTable> = null;
	var layouts:Null<IrInlineValueLayout> = null;
	final wrappers = new SymbolMap<IrObject>();
	var candidates = new SymbolMap<IrFunction>();

	/** The stage's input functions by name, made when first looked up. */
	var inputIndex:Null<IrFunctionIndex> = null;

	/** The receiver checks asked for, by name, with the class each checks. */
	final receiverChecks:Map<String, String> = [];
	var resolution:Null<IrMethodResolution> = null;
	public var updatedDeclarations:Null<Array<IrObject>> = null;
	final helpers = new IrOptionalHelpers();

	// What the pass reads the functions' bodies with.
	final builder:Null<IrBodyBuilder>;

	/** The functions in program order, for the candidates' scalar forms (`finish`). */
	var originals:Array<IrFunction> = [];

	/** The candidates in program order, for their scalar forms (`finish`): a few of `originals`, each with `NULLABLE_OBJECTS`. */
	final ordered:Array<IrFunction> = [];

	/** The choice of the candidates, by name: a step kept with the store while the candidate functions and tables hold. */
	@:processWide("a step's declaration, only ever read")
	public static final CHOICE =
		new IrStepKey<IrOptionalCandidateRead, Map<String, Bool>>("optional-scalar-flow-choice",
		IrOptionalCandidateRead.same,
		new IrStepCodec<IrOptionalCandidateRead, Map<String, Bool>>(IrOptionalCandidateRead.write,
		IrOptionalCandidateRead.read, writeChoice, readChoice), null, null, read -> read.candidate == null,
		ReadsProviders, IgnoresMethods);

	static function writeChoice(choice:Map<String, Bool>, _:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var names = [for (name in choice.keys()) name];
		output.int(names.length);
		for (name in names)
			output.text(name);
	}

	static function readChoice(_:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):Map<String, Bool> {
		var choice:Map<String, Bool> = [];
		for (_ in 0...input.int())
			choice.set(input.text(), true);
		return choice;
	}

	final program:Null<IrProgram>;
	final stageMemos:Null<IrStageMemos>;

	/** By candidate's symbol, the version of the function its scalar form is made from. */
	final versions = new SymbolMap<Int>();

	/** What the rewrite or helper being made reads through (`record`); null in the whole-program step. */
	var reading:Null<IrFactReader> = null;

	/** Whether `CHOICE` was reused from cache on this run, and callee snapshot cache state. */
	var choiceKept = false;
	var cacheHit:Null<IrOptionalScalarFlowCache> = null;
	var pendingCache:Null<IrOptionalScalarFlowCache> = null;

	/** Whether there is any candidate, set once they are chosen (`ANY`). */
	var anyCandidate = false;

	/** Whether the rewrite or helper being made read yet whether there is any candidate (`ANY`). */
	var anyRead = false;

	/** The wrappers and receiver checks the rewrite being made asked for, so each is asked for once. */
	var askedNow:Map<String, Bool> = [];

	/** With `stageMemos`, the session's memo derives the scalar forms and helpers (`IrFunctionStages.derived`). */
	public function new(index:IrProgramIndex, ?builder:IrBodyBuilder, ?stageMemos:IrStageMemos,
			?program:IrProgram) {
		this.index = index;
		declarations = index.objects();
		this.builder = builder;
		this.stageMemos = stageMemos;
		this.program = program;
	}

	function objectsMap():IrObjectTable {
		var known = objects;
		if (known != null)
			return known;
		var built = IrObjectTable.ofIndex(index);
		objects = built;
		return built;
	}

	function resolutionTable():IrMethodResolution {
		var known = resolution;
		if (known != null)
			return known;
		var built = IrMethodResolution.of(index);
		resolution = built;
		return built;
	}

	function layoutsTable():IrInlineValueLayout {
		var known = layouts;
		if (known != null)
			return known;
		var built = new IrInlineValueLayout(objectsMap());
		layouts = built;
		return built;
	}

	/**
	 * `originals` with their optional values in scalar slots, followed by the scalar forms, receiver checks and helpers they call,
	 * without a memo; the wrappers join the declarations. Read as their bodies.
	 */
	public function rewrite(originals:Array<IrFunction>):Array<IrFunction> {
		return IrFunctionStages.apply(STAGE, this, originals);
	}

	static function nullableObject(type:IrType):Null<String>
		return switch type {
			case Nullable(Obj(nameSym)): var name = nameSym.name();
				name;
			default: null;
		};

	override public function parallelSummarize():Bool
		return true;

	override public function parallelMemoizedSummarize():Bool
		return true;

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool {
		var sameO = stage.sameObjects(declarations);
		var token:Dynamic = cacheHit != null ? cacheHit : (pendingCache != null ? pendingCache : this);
		var sameExtra = stage.sameExtra(token);
		return cacheHit != null && sameO && !signaturesChanged && sameExtra;
	}

	override public function skipsEmptySummary():Bool
		return true;

	override public function summarize(fn:IrFunction):Int {
		var summary = nullableObject(fn.result) != null ? NULLABLE_OBJECTS : 0;
		for (arg in fn.arguments)
			if (nullableObject(arg.type) != null)
				summary |= NULLABLE_OBJECTS;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists() && nullableObject(body.valueType(out)) != null)
					summary |= NULLABLE_OBJECTS;
				if (body.opcode(row) == compiler.ir.IrOpcode.Call
					&& IrOptionalHelpers.isHelper(body.symbol(row).name))
					summary |= CALLS_HELPERS;
				row = body.nextRow(row);
			}
		}
		return summary;
	}

	/** The run `prepareRun` was told of, while it prepares: the choice's walk then settles the positions that changed alone. */
	var stageRun:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun> = null;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex, run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		stageRun = run;
		prepare(functions, summaries, names);
		stageRun = null;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		originals = functions;
		var known = stageMemos,
			tables = program,
			memo:Null<compiler.ir.reuse.IrWalkMemo<IrOptionalCandidateRead, Map<String, Bool>>> = null,
			kept:Null<Map<String, Bool>> = null;
		if (known != null && tables != null) {
			var step = CHOICE.of(known);
			kept = step.kept(known.database, tables, functions, [], [], candidateRead, stageRun);
			memo = step;
		}
		if (kept != null) {
			choiceKept = true;
			for (index in 0...functions.length) {
				var fn = functions[index];
				if (summaries[index] & NULLABLE_OBJECTS != 0 && kept.exists(fn.name)) {
					candidates.set(fn.symbol.symbolId(), fn);
					ordered.push(fn);
				}
			}
			if (known != null && known.checks) {
				var now = new SymbolMap<IrFunction>();
				chooseCandidates(functions, summaries, now, null);
				if (!sameCandidateSymbols(now, candidates))
					throw new InternalError('--check-reuse: the optional scalar flow reused a choice that differs from choosing now');
			}
		} else {
			if (memo != null && known != null)
				memo.begin(known.database);
			chooseCandidates(functions, summaries, candidates, memo);
			// A candidate is chosen among the functions with nullable objects alone.
			for (index in 0...functions.length)
				if (summaries[index] & NULLABLE_OBJECTS != 0 && candidates.exists(functions[index].symbol.symbolId()))
					ordered.push(functions[index]);
			if (memo != null && known != null) {
				var saved:Map<String, Bool> = [];
				for (fn in candidates)
					saved.set(fn.name, true);
				memo.end(known.database, saved);
			}
		}
		anyCandidate = !candidates.isEmpty();
		if (known != null)
			for (fn in candidates)
				versions.set(fn.symbol.symbolId(), fn.version);
		if (known != null && !known.checks) {
			var cache = known.optionalScalarFlowCache.get();
			if (choiceKept && cache != null
				&& cache.functionsIn.length == functions.length
				&& IrWalkTables.sameObjectList(cache.declarationsIn, declarations)
				&& sameCandidateNames(cache.candidates, candidates)) {
				var ok = true, dirty:Null<Array<Int>> = null;
				var run = stageRun;
				var fastChanged = run != null && run.since != 0 && cache.preparedRun == run.since ? run.changed : null;
				var scanCount = fastChanged != null ? fastChanged.length : functions.length;
				for (pos in 0...scanCount) {
					var i = fastChanged != null ? fastChanged[pos] : pos;
					var fn = functions[i], prev = cache.functionsIn[i];
					if (fn != prev) {
						if (fn.symbol.functionKey() != prev.symbol.functionKey()
							|| !IrWalkTables.sameDeclaration(fn, prev)
							|| snapshotOnlyReceiver(fn, false) != snapshotOnlyReceiver(prev, false)
							|| snapshotOnlyReceiver(fn, true) != snapshotOnlyReceiver(prev, true)) {
							ok = false;
							break;
						}
						if (dirty == null)
							dirty = [];
						dirty.push(i);
					}
				}
				if (ok) {
					known.optionalScalarFlowCache.changeInPlace();
					if (dirty != null)
						for (idx in dirty)
							cache.functionsIn[idx] = functions[idx];
					cache.preparedRun = run == null ? 0 : run.number;
					cacheHit = cache;
					return;
				}
			}
			var savedCandidates = new SymbolMap<Bool>();
			for (id in candidates.keys())
				savedCandidates.set(id, true);
			pendingCache = {
				preparedRun: stageRun == null ? 0 : stageRun.number,
				declarationsIn: declarations.copy(),
				functionsIn: functions.copy(),
				candidates: savedCandidates
			};
			known.optionalScalarFlowCache.set(pendingCache);
		}
	}

	function mayBeCandidate(fn:IrFunction):Bool {
		if (fn.kind.match(OptionalScalar(_, _)))
			return false;
		if (optional(fn.result) != null)
			return true;
		for (arg in fn.arguments)
			if (optional(arg.type) != null)
				return true;
		return false;
	}

	function candidateRead(fn:IrFunction):IrOptionalCandidateRead
		return mayBeCandidate(fn) ? new IrOptionalCandidateRead(fn) : IrOptionalCandidateRead.NONE;

	function chooseCandidates(functions:Array<IrFunction>, summaries:Array<Int>, chosen:SymbolMap<IrFunction>,
			memo:Null<compiler.ir.reuse.IrWalkMemo<IrOptionalCandidateRead, Map<String, Bool>>>):Void {
		for (index in 0...functions.length) {
			var fn = functions[index];
			if (memo != null)
				memo.summary(fn);
			if (summaries[index] & NULLABLE_OBJECTS == 0 || !mayBeCandidate(fn))
				continue;
			chosen.set(fn.symbol.symbolId(), fn);
		}
		var saved = chosen == candidates ? null : candidates.copy();
		if (saved != null) {
			candidates.clear();
			for (id => fn in chosen)
				candidates.set(id, fn);
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (fn in functions) {
				var fnId = fn.symbol.symbolId();
				if (chosen.exists(fnId) && !eligible(fn)) {
					chosen.remove(fnId);
					if (saved != null)
						candidates.remove(fnId);
					changed = true;
				}
			}
		}
		if (saved != null) {
			candidates.clear();
			for (id => fn in saved)
				candidates.set(id, fn);
		}
	}

	static function sameCandidateSymbols(left:SymbolMap<IrFunction>, right:SymbolMap<IrFunction>):Bool {
		for (id in left.keys())
			if (!right.exists(id))
				return false;
		for (id in right.keys())
			if (!left.exists(id))
				return false;
		return true;
	}

	static function sameCandidateNames(left:SymbolMap<Bool>, right:SymbolMap<IrFunction>):Bool {
		for (id in left.keys())
			if (!right.exists(id))
				return false;
		for (id in right.keys())
			if (!left.exists(id))
				return false;
		return true;
	}

	override public function fact(kind:Int, key:String):Int {
		// What the fact is computed from is not what the rewrite being made reads.
		var current = reading;
		reading = null;
		var value = switch kind {
			case VALUE: isValueName(key) ? 1 : 0;
			case ANY: anyCandidate ? 1 : 0;
			case CANDIDATE:
				var keyId = SymbolTable.known(key),
					called = keyId.isNone() ? null : candidates.get(keyId),
					known = stageMemos;
				// Without a session a read is answered here and checked by nothing, so no text is made for it.
				called == null ? 0 : known == null ? 1 : known.stageFacts.intern(candidateText(called));
			case _:
				var known = stageMemos;
				known == null ? 0 : known.stageFacts.intern(switch kind {
					case OBJECT: objectText(key);
					case LAYOUT: [for (slot in slots(key)) slotText(slot)].join("\n");
					case METHOD:
						var parts = key.split("\n");
						resolutionTable().find(parts[0], parts[1]) ?? "";
					case UNIQUE:
						var parts = key.split("\n");
						resolutionTable().uniqueImplementation(parts[0], parts[1]) ?? "";
					case _: calleeText(key);
				});
		};
		reading = current;
		return value;
	}

	/** Records the fact of `kind` and `key` for the rewrite or helper being made. */
	inline function record(kind:Int, key:String):Void {
		var current = reading;
		if (current != null)
			current.read(kind, key);
	}

	/** Asks for the helper of `kind` for `name` once for the rewrite or helper being made. */
	function ask(kind:Int, name:String):Void {
		var current = reading;
		if (current != null && !askedNow.exists(kind + ":" + name)) {
			askedNow.set(kind + ":" + name, true);
			current.request(kind, Obj(SymbolTable.intern(name)));
		}
	}

	/** `make` run with `reader` as what it reads through. */
	function readingWith<T>(reader:IrFactReader, make:() -> T):T {
		reading = reader;
		askedNow = [];
		anyRead = false;
		var made = make();
		reading = null;
		return made;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary == 0)
			return fn;
		return readingWith(reader, () -> {
			var result = fn;
			if (summary & NULLABLE_OBJECTS != 0) {
				var signature = optional(fn.result) != null;
				for (arg in fn.arguments)
					if (optional(arg.type) != null)
						signature = true;
				if (signature) {
					if (canForward(fn) && isCandidate(fn.name))
						result = forwarder(fn);
				} else if (hasOptional(fn) && eligible(fn))
					result = scalarForm(fn, false);
			}
			// The helpers the function calls: the rewritten one's are read from its body, which the stages after this one read.
			if (result != fn || summary & CALLS_HELPERS != 0)
				helpers.scan(result.encodedBody(), reader);
			result;
		});
	}

	/** Value-class methods keep their body for `IrValueArrayPlaceMethods`, and typed interface dispatchers keep theirs as `DynamicDispatch` providers. */
	function canForward(fn:IrFunction):Bool {
		switch fn.kind {
			case Provider(_, operation) if (IrProviders.hasBase(operation, ProviderOperation.DynamicDispatch)):
				return false;
			default:
		}
		if (fn.arguments.length > 0)
			switch fn.arguments[0].type {
				case Obj(nameSym) if (isValueName(nameSym.name())):
					return false;
				default:
			}
		return true;
	}

	/** Replaces a candidate's boxed-ABI original with a forwarding stub to its `$optional-scalar:` clone. */
	function forwarder(fn:IrFunction):IrFunction {
		var b = new IrBuilder(),
			callArgs:Array<IrValue> = [];
		for (arg in fn.arguments) {
			var param = b.argument(arg.name, arg.type),
				valueName = optional(arg.type);
			if (valueName != null) {
				ask(WRAPPER_REQUEST, valueName);
				declareWrapper(valueName);
				callArgs.push(b.call(IrOptionalValueFlow.unboxName(valueName), [param],
					Obj(SymbolTable.intern(WRAPPER + valueName))));
			} else
				callArgs.push(param);
		}
		var resultName = optional(fn.result),
			callResultType = resultName != null ? Obj(SymbolTable.intern(WRAPPER + resultName)) : fn.result,
			called = b.call(PREFIX + fn.name, callArgs, callResultType);
		if (resultName != null) {
			ask(WRAPPER_REQUEST, resultName);
			declareWrapper(resultName);
			b.returnValue(b.call(IrOptionalValueFlow.boxName(resultName), [called], fn.result));
		} else
			b.returnValue(called);
		return b.finish(fn.name, fn.result, fn.kind, null, fn.inlineHint, fn.retention, fn.nonNullMask);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		var value = switch type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: throw new InternalError("An optional scalar request names no class");
		};
		switch kind {
			case WRAPPER_REQUEST: declareWrapper(value);
			case CHECK: receiverChecks.set(receiverCheckName(value), value);
			default: helpers.add(kind, value);
		}
	}

	/** A function derived from `input` (`IrFunctionStages.derived`), made by `make` reading through the reader it is given. */
	function derive(name:String, input:Int, make:() -> IrFunction):IrFunction
		return IrFunctionStages.derived(STAGE, name, this, input, stageMemos, builder,
			reader -> readingWith(reader, () -> {
				var made = make();
				helpers.scan(made.encodedBody(), reader);
				made;
			}));

	override public function finish(rewritten:Array<IrFunction>):Array<IrFunction> {
		var made:Array<IrFunction> = [];
		for (fn in ordered)
			made.push(derive(PREFIX + fn.name, versions.get(fn.symbol.symbolId()) ?? 0, () -> scalarForm(fn, true)));
		var checked = [for (name => typeName in receiverChecks) {
			name: name, typeName: typeName
		}];
		checked.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		for (entry in checked)
			made.push(derive(entry.name, IrFunctionStages.FROM_NAME,
				() -> receiverCheckFunction(entry.name, entry.typeName)));
		var wrapped = [for (declared in wrappers) declared];
		wrapped.sort((a, b) -> std.Comparison.compare(a.optionalComponents ?? a.name, b.optionalComponents ?? b.name));
		var targetDeclarations = declarations;
		if (wrapped.length > 0) {
			targetDeclarations = program != null && stageMemos != null ? declarations.copy() : declarations;
			for (declared in wrapped)
				targetDeclarations.push(declared);
			updatedDeclarations = targetDeclarations;
		}
		var combined = made.length == 0 ? rewritten : rewritten.concat(made);
		return helpers.append(combined, targetDeclarations,
			(name, value, make) -> derive(name, IrFunctionStages.FROM_NAME, () -> {
				// A helper reads its value's slots and the declarations of the values it holds.
				record(LAYOUT, value);
				for (held in heldValues(value))
					record(OBJECT, held);
				make();
			}));
	}

	/** `name` and the values it holds, by value or as optional values, transitively. */
	function heldValues(name:String):Array<String> {
		var found = [name], index = 0;
		while (index < found.length) {
			var object = objectsMap().get(found[index++]);
			if (object != null)
				for (field in object.fields)
					switch IrTypeTools.valueType(field.type) {
						case Obj(heldSym), Nullable(Obj(heldSym)) if (isValueName(heldSym.name())
							&& found.indexOf(heldSym.name()) < 0): var held = heldSym.name();
							found.push(held);
						default:
					}
		}
		return found;
	}

	/** The text of what a rewrite reads of class `name` (`OBJECT`): whether it is a value, its base and its fields. */
	function objectText(name:String):String {
		var object = objectsMap().get(name);
		if (object == null)
			return "";
		var parts = ['${object.isValue} ${object.base}'];
		for (field in object.fields)
			parts.push('${field.name} ${compiler.ir.IrTypeIdentity.text(field.type)} ${field.nativeLayout}');
		return parts.join("\n");
	}

	static function slotText(slot:IrInlineValueSlot):String
		return '${slot.path.join(".")} ${compiler.ir.IrTypeIdentity.text(slot.type)} ${slot.isPresence} '
			+ '${slot.nativeLayout} ${compiler.ir.IrTypeIdentity.text(slot.declared)}';

	/** The text of what passing a place to the function `name` reads of it (`canPassAliases`). */
	function calleeText(name:String):String {
		var called = inputs().get(name);
		if (called == null)
			return "";
		var parts = [
			'${IrProviders.passesAliases(called)} ${snapshotOnlyReceiver(called)} ${snapshotOnlyReceiver(called, true)}'
		];
		for (argument in called.arguments)
			parts.push('${argument.name} ${compiler.ir.IrTypeIdentity.text(argument.type)}');
		return parts.join("\n");
	}

	/** The stage's input functions by name. */
	function inputs():IrFunctionIndex {
		var known = inputIndex;
		if (known == null)
			inputIndex = known = new IrFunctionIndex(STAGE, originals);
		return known;
	}

	/** Whether `name` is a candidate, read as a fact. */
	function isCandidate(name:String):Bool {
		if (!mayCall())
			return false;
		record(CANDIDATE, name);
		var id = SymbolTable.known(name);
		return !id.isNone() && candidates.exists(id);
	}

	/**
	 * Whether a call may run a candidate: while a function is rewritten, whether there is any (`ANY`, read once per rewrite), so
	 * a rewrite reads no call's candidacy while there is none; always while the candidates are chosen.
	 */
	function mayCall():Bool {
		var current = reading;
		if (current == null)
			return true;
		if (!anyRead) {
			anyRead = true;
			current.read(ANY, "");
		}
		return anyCandidate;
	}

	/** What a call of the candidate `fn` reads of it (`CANDIDATE`): the argument and result types its scalar form takes. */
	static function candidateText(fn:IrFunction):String {
		var text = new StringBuilder();
		for (argument in fn.arguments) {
			text.append(IrTypeIdentity.text(argument.type));
			text.append("\n");
		}
		text.append(IrTypeIdentity.text(fn.result));
		return text.toString();
	}

	/** The declaration of class `name`, read as a fact. */
	function declaration(name:String):Null<IrObject> {
		record(OBJECT, name);
		return objectsMap().get(name);
	}

	/** The function `name` a place is passed to, read as a fact. */
	function callee(name:String):Null<IrFunction> {
		record(CALLEE, name);
		return inputs().get(name);
	}

	/** Whether `name` is a value class. */
	function isValueName(name:String):Bool {
		record(VALUE, name);
		var object = objectsMap().get(name);
		return object != null && object.isValue;
	}

	/** Whether `type` is the value class `optionalType` holds when present. */
	function holds(optionalType:IrType, type:IrType):Bool {
		var name = optional(optionalType);
		return name != null && EnumOf.enumEq(type, Obj(SymbolTable.intern(name)));
	}

	/** Whether a call of the closure `binding` passes a candidate's values or an alias. */
	function closureInvolved(binding:Null<OptionalClosure>, args:Array<IrValueId>, alias:Map<Int, OptionalAlias>):Bool
		return binding != null && (isCandidate(binding.name) || hasAlias(args, alias));

	function optional(type:IrType):Null<String>
		return switch type {
			case Nullable(Obj(nameSym)) if (isValueName(nameSym.name())): var name = nameSym.name();
				name;
			default: null;
		};

	/** Whether `fn` has an optional value. */
	function hasOptional(fn:IrFunction):Bool {
		for (arg in fn.arguments)
			if (optional(arg.type) != null)
				return true;
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists() && optional(body.valueType(out)) != null)
					return true;
				row = body.nextRow(row);
			}
		}
		return optional(fn.result) != null;
	}

	function slots(name:String):Array<IrInlineValueSlot> {
		record(LAYOUT, name);
		return layoutsTable().slots(Nullable(Obj(SymbolTable.intern(name))));
	}

	public static function wrapperName(name:String):String
		return WRAPPER + name;

	/** The component wrapper of `name`, asked for so a rewrite reused declares it too. */
	function wrapper(name:String):IrObject {
		ask(WRAPPER_REQUEST, name);
		return declareWrapper(name);
	}

	function declareWrapper(name:String):IrObject {
		var id = SymbolTable.intern(name);
		var known = wrappers.get(id);
		if (known != null)
			return known;
		var fields:Array<IrObjectField> = [];
		var shape = slots(name);
		for (i in 0...shape.length)
			fields.push({name: "$slot" + i, type: shape[i].type});
		var made:IrObject = {
			name: wrapperName(name),
			isValue: true,
			base: null,
			interfaces: [],
			fields: fields,
			methods: [],
			optionalComponents: name
		};
		wrappers.set(id, made);
		return made;
	}

	function closureBindings(body:IrBody, rows:Array<Int>):Map<Int, OptionalClosure> {
		var result:Map<Int, OptionalClosure> = [];
		for (row in rows)
			switch body.opcode(row) {
				case IrOpcode.StaticClosure:
					result.set(body.output(row), {name: body.symbol(row).name, receiver: IrValueId.of(-1)});
				case IrOpcode.InstanceClosure:
					result.set(body.output(row), {name: body.symbol(row).name, receiver: body.operand(row, 0)});
				default:
			}
		return result;
	}

	/**
	 * The class of each value whose own class is known, by value id: an object made here, and every value object, as nothing extends
	 * a value class. A value object in an array's element is left out: a method called on it works on the element itself, which
	 * `IrValueArrayPlaceMethods` finds by the method call.
	 */
	function exactTypes(body:IrBody, rows:Array<Int>):Map<Int, String> {
		var result = valueTypes(body, rows), changed = true;
		while (changed) {
			changed = false;
			for (row in rows) {
				var out = body.output(row);
				if (!out.exists() || result.exists(out))
					continue;
				switch body.opcode(row) {
					case IrOpcode.NewObject:
						result.set(out, body.symbol(row).name);
						changed = true;
					case IrOpcode.ValueInit:
						result.set(out, compiler.ir.IrTypeTools.valueObjectName(body.valueType(out)));
						changed = true;
					case IrOpcode.Upcast, IrOpcode.ExactCast:
						var name = result.get(body.operand(row, 0));
						if (name != null) {
							result.set(out, name);
							changed = true;
						}
					case IrOpcode.Phi if (body.operandCount(row) > 0):
						var name:Null<String> = null, same = true;
						for (index in 0...body.operandCount(row)) {
							var type = result.get(body.operand(row, index));
							if (type == null || (name != null && name != type))
								same = false;
							else
								name = type;
						}
						if (same && name != null) {
							result.set(out, name);
							changed = true;
						}
					default:
				}
			}
		}
		return result;
	}

	/** The value class of each value object of `body` that is no array element's place (`exactTypes`). */
	function valueTypes(body:IrBody, rows:Array<Int>):Map<Int, String> {
		var elements:Map<Int, Bool> = [], changed = true;
		for (row in rows)
			if (body.output(row).exists()
				&& body.position(row).generatedReason() == IrGenerator.ArrayValuePlaceReason)
				elements.set(body.output(row), true);
		while (changed) {
			changed = false;
			for (row in rows)
				switch body.opcode(row) {
					case IrOpcode.FieldGet | IrOpcode.SafeCast | IrOpcode.ToDyn | IrOpcode.Upcast | IrOpcode.ExactCast
						| IrOpcode.Phi if (!elements.exists(body.output(row))):
						for (index in 0...body.operandCount(row))
							if (elements.exists(body.operand(row, index))) {
								elements.set(body.output(row), true);
								changed = true;
								break;
							}
					default:
				}
		}
		var result:Map<Int, String> = [];
		function add(value:IrValueId):Void
			switch body.valueType(value) {
				case Obj(nameSym) if (!elements.exists(value) && isValueName(nameSym.name())):
					result.set(value, nameSym.name());
				default:
			}
		for (index in 0...body.argumentCount())
			add(body.argument(index));
		for (row in rows)
			if (body.output(row).exists())
				add(body.output(row));
		return result;
	}

	function method(typeName:Null<String>, name:String):Null<String> {
		if (typeName == null)
			return null;
		record(METHOD, typeName + "\n" + name);
		return resolutionTable().find(typeName, name);
	}

	/** Resolve class dispatch only when every possible subclass has the same implementation. */
	function resolvedMethod(exact:Map<Int, String>, receiver:IrValueId, receiverType:IrType, name:String):Null<String> {
		if (exact.exists(receiver))
			return method(exact.get(receiver), name);
		var typeName = switch receiverType {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: return null;
		};
		var root = declaration(typeName);
		if (root == null || root.isValue)
			return null;
		record(UNIQUE, typeName + "\n" + name);
		return resolutionTable().uniqueImplementation(typeName, name);
	}

	function hasCandidateMethod(exact:Map<Int, String>, receiver:IrValueId, receiverType:IrType, name:String):Bool {
		if (!mayCall())
			return false;
		var target = resolvedMethod(exact, receiver, receiverType, name);
		return target != null && isCandidate(target);
	}

	static function receiverCheckName(typeName:String):String
		return "$optional-scalar:check-receiver:" + typeName;

	/** The receiver check of `typeName`, asked for. */
	function receiverCheck(typeName:String):String {
		ask(CHECK, typeName);
		var name = receiverCheckName(typeName);
		receiverChecks.set(name, typeName);
		return name;
	}

	/** The receiver check `name` of `typeName`: made of its name alone. */
	static function receiverCheckFunction(name:String, typeName:String):IrFunction {
		var b = new IrBuilder(),
			receiver = b.argument("receiver", Obj(SymbolTable.intern(typeName)));
		var missing = b.createBlock(), present = b.createBlock();
		b.branch(b.equal(receiver, b.constNull(receiver.type)), missing, present);
		b.select(missing);
		b.throwValue(b.toDyn(b.constString("Null access")));
		b.select(present);
		b.returnValue(b.constVoid());
		return b.finish(name, Void, Provider(Obj(SymbolTable.intern(typeName)), ProviderOperation.ReceiverCheck));
	}

	/** The rows of `body`, linked, in block order. */
	static function rowsOf(body:IrBody):Array<Int> {
		var rows:Array<Int> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				rows.push(row);
				row = body.nextRow(row);
			}
		}
		return rows;
	}

	/** Whether a value of `type` can be a place: a value class, or an optional one. */
	function isPlaceType(type:IrType):Bool
		return switch type {
			case Obj(nameSym) if (isValueName(nameSym.name())): true;
			case Nullable(Obj(_)) if (optional(type) != null): true;
			default: false;
		};

	/** Array-backed mutable places retain their identity until the lane-place rewrite. */
	function arrayPlaceValues(body:IrBody, rows:Array<Int>):Map<Int, Bool> {
		var places:Map<Int, Bool> = [], nulls:Map<Int, Bool> = [];
		for (row in rows) {
			var out = body.output(row),
				generated = body.position(row).generatedReason() == IrGenerator.ArrayValuePlaceReason;
			switch body.opcode(row) {
				case IrOpcode.ConstNull:
					nulls.set(out, true);
				case IrOpcode.ArrayGet if (generated && optional(body.valueType(out)) != null):
					places.set(out, true);
				case IrOpcode.Call if (generated && body.symbol(row).name == "__array_get_any"
					&& body.operandCount(row) == 2
					&& switch body.valueType(body.operand(row, 0)) {
						case Array(element): optional(element) != null;
						default: false;
					}): places.set(out, true);
				default:
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (row in rows)
				switch body.opcode(row) {
					case IrOpcode.SafeCast | IrOpcode.ToDyn | IrOpcode.FieldGet:
						var out = body.output(row);
						if (places.exists(body.operand(row, 0)) && !places.exists(out)
							&& isPlaceType(body.valueType(out))) {
							places.set(out, true);
							changed = true;
						}
					case IrOpcode.Equal:
						var left = body.operand(row, 0), right = body.operand(row, 1);
						if (places.exists(left) && nulls.exists(right) && !places.exists(right)) {
							places.set(right, true);
							changed = true;
						}
						if (places.exists(right) && nulls.exists(left) && !places.exists(left)) {
							places.set(left, true);
							changed = true;
						}
					default:
				}
		}
		return places;
	}

	function aliases(body:IrBody, rows:Array<Int>, places:Map<Int, Bool>):Map<Int, OptionalAlias> {
		var result:Map<Int, OptionalAlias> = [], changed = true;
		while (changed) {
			changed = false;
			for (row in rows) {
				var out = body.output(row);
				switch body.opcode(row) {
					case IrOpcode.SafeCast if (!places.exists(body.operand(row, 0))):
						var source = body.operand(row, 0), name = optional(body.valueType(source));
						if (name != null && IrTypeIdentity.same(body.valueType(out), Obj(SymbolTable.intern(name)))
							&& !result.exists(out)) {
							// Haxe's checker types a literal's field by its value's declared type, not by the test above.
							result.set(out, {root: source, path: [], typeName: (name: String)});
							changed = true;
						}
					case IrOpcode.FieldGet if (result.exists(body.operand(row, 0))):
						switch body.valueType(out) {
							case Obj(nameSym) if (isValueName(nameSym.name()) && !result.exists(out)):
								var parent:OptionalAlias = cast result.get(body.operand(row, 0));
								result.set(out, {
									root: parent.root,
									path: parent.path.concat([body.symbol(row).name]),
									typeName: parent.typeName
								});
								changed = true;
							default:
						}
					default:
				}
			}
		}
		return result;
	}

	function physicalField(type:IrType, symbol:IrSymbol):Null<{path:Array<String>, presence:Bool}> {
		switch symbol.request {
			case OptionalPlace(Present(field, path)):
				var declared = declaredField(type, field);
				if (declared != null && optional(IrTypeTools.valueType(declared.type)) != null)
					return {path: [field].concat(path), presence: true};
				return null;
			case OptionalPlace(Value(field, path)):
				var declared = declaredField(type, field);
				if (declared != null && optional(IrTypeTools.valueType(declared.type)) != null)
					return {path: [field].concat(path), presence: false};
				return null;
			default:
		}
		var physicalName = symbol.name;
		var name:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: return null;
		};
		while (name != null) {
			var object = declaration(name);
			if (object == null)
				return null;
			for (field in object.fields) {
				var child = optional(IrTypeTools.valueType(field.type));
				if (child != null)
					for (slot in slots(child))
						if (IrInlineValueLayout.slotName(field.name, slot.path, slot.isPresence) == physicalName)
							return {path: [field.name].concat(slot.path), presence: slot.isPresence};
			}
			name = object.base;
		}
		return null;
	}

	function declaredField(type:IrType, field:String):Null<IrObjectField> {
		var name:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: return null;
		};
		while (name != null) {
			var object = declaration(name);
			if (object == null)
				return null;
			for (entry in object.fields)
				if (entry.name == field)
					return entry;
			name = object.base;
		}
		return null;
	}

	function inlineOptionalField(ownerType:IrType, field:String, type:IrType):Bool {
		var declared = declaredField(ownerType, field);
		return declared != null && optional(declared.type) != null
			&& IrTypeIdentity.same(IrTypeTools.valueType(declared.type), type);
	}

	static function hasAlias(arguments:Array<IrValueId>, aliases:Map<Int, OptionalAlias>):Bool {
		for (argument in arguments)
			if (aliases.exists(argument))
				return true;
		return false;
	}

	/** The operands of row `row` from `from` on. */
	static function operandsFrom(body:IrBody, row:Int, from:Int):Array<IrValueId>
		return [for (index in from...body.operandCount(row)) body.operand(row, index)];

	/**
	 * A receiver that is only read can be reconstructed from optional components without changing place semantics. A method called
	 * on it, or on a value it holds, is asked the same; `asked` names those already being asked, whose writes are found there.
	 */
	function snapshotOnlyReceiver(fn:IrFunction, allowWrites:Bool = false, ?asked:Array<String>):Bool {
		var body = fn.encodedBody();
		if (body.argumentCount() == 0 || !body.isThisValue(body.argument(0)))
			return false;
		var rows = rowsOf(body), roots:Map<Int, Bool> = [(body.argument(0):Int) => true], changed = true;
		while (changed) {
			changed = false;
			for (row in rows)
				if (body.opcode(row) == IrOpcode.FieldGet && roots.exists(body.operand(row, 0))
					&& !roots.exists(body.output(row)))
					switch body.valueType(body.output(row)) {
						case Obj(nameSym) if (isValueName(nameSym.name())):
							roots.set(body.output(row), true);
							changed = true;
						default:
					}
		}
		for (row in rows)
			for (index in 0...body.operandCount(row))
				if (roots.exists(body.operand(row, index)))
					switch body.opcode(row) {
						case IrOpcode.FieldGet:
						case IrOpcode.FieldSet if (allowWrites && roots.exists(body.operand(row, 0))
							&& !roots.exists(body.operand(row, 1))):
						case IrOpcode.MethodCall | IrOpcode.Call if (index == 0):
							var name = body.symbol(row).name,
								target = body.opcode(row) == IrOpcode.Call
									? name : aliasMethod(body.valueType(body.operand(row, 0)), name),
								path = (asked ?? []).concat([fn.name]);
							if (target == null)
								return false;
							for (other in 1...body.operandCount(row))
								if (roots.exists(body.operand(row, other)))
									return false;
							if (path.indexOf(target) < 0) {
								var called = callee(target);
								if (called == null || !snapshotOnlyReceiver(called, allowWrites, path))
									return false;
							}
						default:
							return false;
					}
		return true;
	}

	function aliasMethod(receiverType:IrType, name:String):Null<String>
		return switch receiverType {
			case Obj(typeNameSym): var typeName = typeNameSym.name();
				method(typeName, name);
			default: null;
		};

	/** Whether `body` may pass `arguments` to the function `name` when some are places (`aliases`): it only reads them. */
	function canPassAliases(body:IrBody, name:String, arguments:Array<IrValueId>, aliases:Map<Int, OptionalAlias>,
			terminalReceiver:Bool = false):Bool {
		if (!hasAlias(arguments, aliases))
			return true;
		var called = callee(name);
		if (called == null)
			return false;
		if (called.symbol.hasFlag(IrSymbol.FLAG_SYNTHETIC) && !IrProviders.passesAliases(called))
			return false;
		var formals = called.encodedBody();
		if (formals.argumentCount() != arguments.length)
			return false;
		for (index in 0...arguments.length)
			if (aliases.exists(arguments[index])) {
				var formal = formals.argument(index);
				if ((formals.isThisValue(formal) && !snapshotOnlyReceiver(called, terminalReceiver))
					|| !IrTypeIdentity.same(formals.valueType(formal), body.valueType(arguments[index])))
					return false;
			}
		return true;
	}

	function eligible(fn:IrFunction):Bool {
		var body = fn.encodedBody(),
			rows = rowsOf(body),
			places = arrayPlaceValues(body, rows),
			nulls:Map<Int, Bool> = [],
			values:Map<Int, Bool> = [],
			alias = aliases(body, rows, places),
			bindings = closureBindings(body, rows),
			exact = exactTypes(body, rows);
		for (index in 0...body.argumentCount())
			if (optional(body.valueType(body.argument(index))) != null)
				values.set(body.argument(index), true);
		for (row in rows) {
			var out = body.output(row);
			if (out.exists() && optional(body.valueType(out)) != null && !places.exists(out))
				values.set(out, true);
			if (body.opcode(row) == IrOpcode.ConstNull && optional(body.valueType(out)) != null)
				nulls.set(out, true);
		}
		inline function operand(row:Int, index:Int):IrValueId
			return body.operand(row, index);
		inline function typeOf(value:IrValueId):IrType
			return body.valueType(value);
		for (row in rows) {
			var opcode = body.opcode(row), out = body.output(row);
			if (opcode.isTerminator()) {
				if (body.operandCount(row) == 0 || opcode == IrOpcode.Switch)
					continue;
				var value = operand(row, 0);
				switch opcode {
					case IrOpcode.Return if (values.exists(value)):
						if (optional(fn.result) == null)
							return false;
					case IrOpcode.Throw | IrOpcode.Rethrow if (values.exists(value)):
					case IrOpcode.Return | IrOpcode.Throw | IrOpcode.Rethrow | IrOpcode.Branch
						if (alias.exists(value) || values.exists(value)):
						return false;
					default:
				}
				continue;
			}
			var involved = out.exists() && values.exists(out);
			for (index in 0...body.operandCount(row))
				if (values.exists(operand(row, index)) || alias.exists(operand(row, index)))
					involved = true;
			if (!involved)
				continue;
			switch opcode {
				case IrOpcode.ConstNull if (values.exists(out)):
				case IrOpcode.Phi if (values.exists(out)):
					for (index in 0...body.operandCount(row))
						if (!values.exists(operand(row, index))
							|| !IrTypeIdentity.same(typeOf(operand(row, index)), typeOf(out)))
							return false;
				case IrOpcode.Phi:
					return false;
				case IrOpcode.FieldGet if (values.exists(out) && !alias.exists(operand(row, 0))):
				case IrOpcode.FieldGet if (alias.exists(operand(row, 0))):
					var ownerType = typeOf(operand(row, 0)), sym = body.symbol(row), field = sym.name;
					if (physicalField(ownerType, sym) == null && declaredField(ownerType, field) == null)
						return false;
					var declaration = declaredField(ownerType, field);
					if (declaration != null)
						switch declaration.type {
							case Nullable(Obj(_)) if (optional(declaration.type) == null): return false;
							default:
						}
				case IrOpcode.FieldSet if (alias.exists(operand(row, 0)) && !alias.exists(operand(row, 1))):
					var ownerType = typeOf(operand(row, 0)),
						sym = body.symbol(row),
						field = sym.name,
						physical = physicalField(ownerType, sym),
						declared = declaredField(ownerType, field);
					if (physical == null && declared == null)
						return false;
					if (physical == null && declared != null)
						switch declared.type {
							case Obj(nameSym) if (isValueName(nameSym.name())): return false;
							case Nullable(Obj(_)) if (optional(declared.type) == null): return false;
							default:
						}
				case IrOpcode.FieldSet if (!alias.exists(operand(row, 0)) && values.exists(operand(row, 1))):
				case IrOpcode.ToDyn if (values.exists(out) && holds(typeOf(out), typeOf(operand(row, 0)))):
				case IrOpcode.SafeCast if (alias.exists(out) && values.exists(operand(row, 0))):
				case IrOpcode.Equal if ((values.exists(operand(row, 0)) && nulls.exists(operand(row, 1)))
					|| (values.exists(operand(row, 1)) && nulls.exists(operand(row, 0)))):
				case IrOpcode.Call if (body.symbol(row).request.match(OptionalValue(_, 0)) && values.exists(out)
					&& body.operandCount(row) == 1 && values.exists(operand(row, 0))):
				case IrOpcode.Call if (isCandidate(body.symbol(row).name)
					|| hasAlias(operandsFrom(body, row, 0), alias)):
					if (!canPassAliases(body, body.symbol(row).name, operandsFrom(body, row, 0), alias))
						return false;
				case IrOpcode.CallClosure if (closureInvolved(bindings.get(operand(row, 0)), operandsFrom(body, row, 1),
					alias)):
					var binding = bindings.get(operand(row, 0)), args = operandsFrom(body, row, 1);
					if (binding != null
						&& !canPassAliases(body, binding.name,
						binding.receiver.exists() ? [binding.receiver].concat(args) : args,
						alias))
						return false;
				case IrOpcode.MethodCall if (alias.exists(operand(row, 0))):
					var target = aliasMethod(typeOf(operand(row, 0)), body.symbol(row).name);
					if (target == null
						|| !canPassAliases(body, target, operandsFrom(body, row, 0), alias, body.aux(row) & 1 != 0))
						return false;
				case IrOpcode.MethodCall if (!alias.exists(operand(row, 0))
					&& (hasCandidateMethod(exact, operand(row, 0), typeOf(operand(row, 0)), body.symbol(row).name)
					|| hasAlias(operandsFrom(body, row, 1), alias))):
					var target = resolvedMethod(exact, operand(row, 0), typeOf(operand(row, 0)), body.symbol(row).name);
					if (target == null || !canPassAliases(body, target, operandsFrom(body, row, 0), alias))
						return false;
				default:
					// Unsupported reference-representation operations remain explicit box/unbox boundaries.
					for (index in 0...body.operandCount(row))
						if (alias.exists(operand(row, index)))
							return false;
			}
		}
		return true;
	}

	/**
	 * `fn` with its optional values in scalar slots: as the candidate's scalar form when `clone`. Made by editing a copy of `fn`'s
	 * body in place (or the body itself, when no cache holds it and it is not cloned): each optional value becomes its slots,
	 * each read through a place becomes a read of its root's slots, and an optional value that leaves for code that holds it
	 * boxed is boxed there and unboxed when it comes back.
	 */
	function scalarForm(fn:IrFunction, clone:Bool):IrFunction {
		var source = fn.encodedBody(),
			rows = rowsOf(source),
			places = arrayPlaceValues(source, rows),
			alias = aliases(source, rows, places),
			bindings = closureBindings(source, rows),
			exact = exactTypes(source, rows);
		var resultName = optional(fn.result),
			resultType = IrTypeIds.id(resultName == null
				? fn.result : Obj(SymbolTable.intern(wrapper(resultName).name)));
		var body = clone ? source.thawAs(PREFIX + fn.name, OptionalScalar(fn.name, fn.kind), resultType,
			source.inlineHint,
			Reachable,
			builder) : IrBodyEdit.acquireBody(source, builder);
		if (!clone)
			body.setResult(resultType);
		inline function typeOf(value:IrValueId):IrType
			return body.valueType(value);
		function define(label:String, type:IrType):IrValueId
			return body.newValue(label, body.typeId(type));
		// The copy's rows: a compacted copy numbers them anew (value ids stay).
		rows = rowsOf(body);
		var starts = [for (index in 0...body.blockCount()) body.firstRow(index)];
		var types:Map<Int, String> = [], components:Map<Int, Array<IrValueId>> = [], nulls:Map<Int, Bool> = [];
		function component(id:IrValueId):Array<IrValueId> {
			var result = components.get(id);
			if (result == null)
				throw new InternalError('Missing optional scalar components for $id');
			return result;
		}
		function typeName(id:IrValueId):String {
			var name = types.get(id);
			if (name == null)
				throw new InternalError('Missing optional scalar type for $id');
			return name;
		}
		function allocate(value:IrValueId):Void {
			var name = optional(typeOf(value));
			if (name == null || places.exists(value) || components.exists(value))
				return;
			types.set(value, name);
			components.set(value, [for (slot in slots(name)) define("$optional-slot", slot.type)]);
		}
		for (index in 0...body.argumentCount())
			allocate(body.argument(index));
		for (row in rows) {
			var out = body.output(row);
			if (out.exists())
				allocate(out);
			if (body.opcode(row) == IrOpcode.ConstNull && optional(typeOf(out)) != null)
				nulls.set(out, true);
		}
		// The closure bound to `id`, a value a guard found among the bindings.
		function bindingOf(id:IrValueId):OptionalClosure {
			var binding = bindings.get(id);
			if (binding == null)
				throw new InternalError('Missing optional closure binding for $id');
			return binding;
		}
		var holders:Map<Int, IrValueId> = [];
		for (row in rows)
			if (body.opcode(row) == IrOpcode.FieldSet && alias.exists(body.operand(row, 0))) {
				var root = (cast alias.get(body.operand(row, 0)):OptionalAlias).root;
				if (!holders.exists(root))
					holders.set(root,
						define("$optional-place", Obj(SymbolTable.intern(wrapper(typeName(IrValueId.of(root))).name))));
			}

		// Where the next rows go: before row `at` of block `block` (-1: at the block's end), at position `where`.
		var block = 0, at = -1, where = IrPosition.generated("optional-scalar-flow");
		function emit(opcode:IrOpcode, output:IrValueId, aux:Int, operands:Array<IrValueId>):Void {
			body.beginRow();
			for (operand in operands)
				body.pushOperand(operand);
			body.linkBefore(block, at, body.endRow(opcode, output, aux, where));
		}
		inline function none():IrValueId
			return IrValueId.of(-1);
		function fieldGet(output:IrValueId, owner:IrValueId, field:String):Void
			emit(IrOpcode.FieldGet, output, IrSymbol.of(field).id, [owner]);
		function fieldSet(owner:IrValueId, field:String, value:IrValueId):Void
			emit(IrOpcode.FieldSet, none(), IrSymbol.of(field).id, [owner, value]);
		function call(output:IrValueId, name:String, arguments:Array<IrValueId>):Void
			emit(IrOpcode.Call, output, IrSymbol.of(name).id, arguments);
		function constBool(output:IrValueId, state:Bool):Void
			emit(IrOpcode.ConstBool, output, state ? 1 : 0, []);
		function zero(output:IrValueId):Void
			switch typeOf(output) {
				case Bool: emit(IrOpcode.ConstBool, output, 0, []);
				case I32, I64: emit(IrOpcode.ConstInt, output, 0, []);
				case F32, F64: emit(IrOpcode.ConstFloat, output, body.addFloat(0.0), []);
				default: emit(IrOpcode.ConstNull, output, 0, []);
			}
		function install(id:IrValueId):Void {
			var holder = holders.get(id);
			if (holder == null)
				return;
			var parts = component(id);
			emit(IrOpcode.ValueInit, holder, 0, []);
			for (i in 0...parts.length)
				fieldSet(holder, "$slot" + i, parts[i]);
		}
		function partsAt(id:IrValueId):Array<IrValueId> {
			var holder = holders.get(id);
			if (holder == null)
				return component(id);
			var shape = slots(typeName(id)), parts:Array<IrValueId> = [];
			for (i in 0...shape.length) {
				var value = define("$optional-current", shape[i].type);
				fieldGet(value, holder, "$slot" + i);
				parts.push(value);
			}
			return parts;
		}
		function slotIndex(rootName:String, path:Array<String>, presence:Bool):Int {
			var shape = slots(rootName);
			for (i in 0...shape.length)
				if (shape[i].isPresence == presence && IrOptionalValueFlow.samePath(shape[i].path, path))
					return i;
			throw new InternalError('Missing optional scalar slot ${path.join(".")}');
		}
		function storeSlot(holder:IrValueId, name:String, index:Int, value:IrValueId):Void {
			var slot = slots(name)[index],
				native = IrFieldStorage.scalar(slot.declared, slot.nativeLayout),
				type = typeOf(value),
				bits = switch type {
					case I32: 32;
					case I64: 64;
					default: 0;
				};
			if (native != null && bits > 0 && native.size > 0 && native.size * 8 < bits) {
				var shift = define("$optional-shift", I32),
					shifted = define("$optional-truncate", type),
					result = define("$optional-extend", type);
				emit(IrOpcode.ConstInt, shift, bits - native.size * 8, []);
				emit(IrOpcode.ShiftLeft, shifted, 0, [value, shift]);
				emit(native.signed ? IrOpcode.ShiftRight : IrOpcode.UnsignedShiftRight, result, 0, [shifted, shift]);
				value = result;
			} else if (type.match(F32)) {
				var wide = define("$optional-f64", F64), rounded = define("$optional-f32", F32);
				emit(IrOpcode.FloatToFloat, wide, 0, [value]);
				emit(IrOpcode.FloatToFloat, rounded, 0, [wide]);
				value = rounded;
			}
			fieldSet(holder, "$slot" + index, value);
		}
		function field(type:IrType, name:String):IrObjectField {
			var owner:Null<String> = switch type {
				case Obj(valueSym): var value = valueSym.name();
					value;
				default: throw new InternalError("Invalid value field owner");
			};
			while (owner != null) {
				var object = declaration(owner);
				if (object == null)
					break;
				for (candidate in object.fields)
					if (candidate.name == name)
						return candidate;
				owner = object.base;
			}
			throw new InternalError('Missing value field $name');
		}
		function aliasValue(value:IrValueId):IrValueId {
			var a:OptionalAlias = cast alias.get(value), root = partsAt(IrValueId.of(a.root));
			function build(name:String, path:Array<String>):IrValueId {
				var result = define("$optional-alias-copy", Obj(SymbolTable.intern(name))), object = declaration(name);
				if (object == null)
					throw new InternalError('Missing optional alias value "$name"');
				emit(IrOpcode.ValueInit, result, 0, []);
				for (entry in object.fields) {
					var pathField = path.concat([entry.name]), child = optional(entry.type);
					if (child != null) {
						for (slot in slots(child))
							fieldSet(result, IrInlineValueLayout.slotName(entry.name, slot.path, slot.isPresence),
								root[slotIndex(a.typeName, pathField.concat(slot.path), slot.isPresence)]);
					} else
						switch entry.type {
							case Obj(childNameSym) if (isValueName(childNameSym.name())): var childName =
								childNameSym.name();
								fieldSet(result, entry.name, build(childName, pathField));
							default:
								fieldSet(result, entry.name, root[slotIndex(a.typeName, pathField, false)]);
						}
				}
				return result;
			}
			return switch typeOf(value) {
				case Obj(nameSym): var name = nameSym.name();
					build(name, a.path);
				default: throw new InternalError("Invalid optional alias value");
			};
		}
		function readValue(value:IrValueId, name:String, output:Array<IrValueId>):Void {
			constBool(output[0], true);
			var shape = slots(name);
			for (index in 1...shape.length) {
				var slot = shape[index], current = value;
				for (partIndex in 0...slot.path.length) {
					var part = slot.path[partIndex],
						declared = field(typeOf(current), part),
						last = partIndex == slot.path.length - 1;
					if (optional(declared.type) != null) {
						fieldGet(output[index], current,
							IrInlineValueLayout.slotName(part, slot.path.slice(partIndex + 1), slot.isPresence));
						break;
					}
					if (last)
						fieldGet(output[index], current, part);
					else {
						var child = define("$optional-child", IrTypeTools.valueType(declared.type));
						fieldGet(child, current, part);
						current = child;
					}
				}
			}
		}
		function aggregate(name:String, parts:Array<IrValueId>):IrValueId {
			var target = define("$optional-components", Obj(SymbolTable.intern(wrapper(name).name)));
			emit(IrOpcode.ValueInit, target, 0, []);
			for (i in 0...parts.length)
				fieldSet(target, "$slot" + i, parts[i]);
			return target;
		}
		function box(value:IrValueId):IrValueId {
			var name = typeName(value),
				packed = aggregate(name, partsAt(value)),
				result = define("$optional-boxed", typeOf(value));
			call(result, IrOptionalValueFlow.boxName(name), [packed]);
			return result;
		}
		function unbox(value:IrValueId, output:IrValueId):Void {
			var name = typeName(output),
				packed = define("$optional-unboxed", Obj(SymbolTable.intern(wrapper(name).name)));
			call(packed, IrOptionalValueFlow.unboxName(name), [value]);
			var parts = component(output);
			for (i in 0...parts.length)
				fieldGet(parts[i], packed, "$slot" + i);
		}
		function emitCall(output:IrValueId, name:String, arguments:Array<IrValueId>):Void {
			var expanded = [
				for (argument in arguments)
					components.exists(argument) ? aggregate(typeName(argument), partsAt(argument)) : argument
			];
			if (components.exists(output)) {
				var result = define("$optional-result", Obj(SymbolTable.intern(wrapper(typeName(output)).name)));
				call(result, PREFIX + name, expanded);
				var parts = component(output);
				for (i in 0...parts.length)
					fieldGet(parts[i], result, "$slot" + i);
			} else
				call(output, PREFIX + name, expanded);
		}
		// The arguments of a boundary call: places copied out, optional values boxed.
		function boundaryArguments(arguments:Array<IrValueId>):Array<IrValueId>
			return [
				for (argument in arguments)
					alias.exists(argument) ? aliasValue(argument) : components.exists(argument)
					? box(argument) : argument
			];
		// A call of code that holds optional values boxed: its result unboxed into `output`'s slots when it has them.
		function boundaryCall(opcode:IrOpcode, output:IrValueId, aux:Int, operands:Array<IrValueId>):Void {
			if (components.exists(output)) {
				var boxed = define("$optional-boundary-result", typeOf(output));
				emit(opcode, boxed, aux, operands);
				unbox(boxed, output);
			} else
				emit(opcode, output, aux, operands);
		}

		// The optional arguments become their wrappers, read into their slots (and the place holders) at the entry.
		var arguments:Array<IrValueId> = [];
		block = 0;
		at = body.firstRow(0);
		for (index in 0...body.argumentCount()) {
			var argument = body.argument(index), name = optional(typeOf(argument));
			if (name == null) {
				arguments.push(argument);
				continue;
			}
			var aggregate = define(body.valueName(argument), Obj(SymbolTable.intern(wrapper(name).name))),
				parts = component(argument);
			arguments.push(aggregate);
			for (i in 0...parts.length)
				fieldGet(parts[i], aggregate, "$slot" + i);
			install(argument);
		}
		body.setArguments(arguments);

		// A phi's input held in a place is read from its holder at the end of the block it comes from.
		var readParts:Map<String, Array<IrValueId>> = [];
		for (row in rows)
			if (body.opcode(row) == IrOpcode.Phi && components.exists(body.output(row)))
				for (index in 0...body.operandCount(row)) {
					var input = body.operand(row, index);
					if (!holders.exists(input))
						continue;
					block = body.blockIndex(body.auxInt(row, index));
					at = body.terminatorRow(block);
					where = body.position(row);
					readParts.set(row + ":" + index, partsAt(input));
				}

		for (blockIndex in 0...body.blockCount()) {
			block = blockIndex;
			// From the block's first row before the entry's and the phis' reads were linked in: those need nothing.
			var phiInstall:Array<{id:IrValueId, where:IrPosition}> = [], installed = false, row = starts[blockIndex];
			while (row >= 0) {
				var following = body.nextRow(row), opcode = body.opcode(row), out = body.output(row);
				at = row;
				where = body.position(row);
				if (opcode != IrOpcode.Phi && !installed) {
					var here = where;
					for (entry in phiInstall) {
						where = entry.where;
						install(entry.id);
					}
					where = here;
					installed = true;
				}
				inline function operand(index:Int):IrValueId
					return body.operand(row, index);
				var keep = false;
				switch opcode {
					case IrOpcode.Return | IrOpcode.Throw | IrOpcode.Rethrow if (components.exists(operand(0))):
						var value = operand(0);
						body.setOperand(row, 0,
							opcode == IrOpcode.Return ? aggregate(typeName(value), partsAt(value)) : box(value));
						keep = true;
					case IrOpcode.ConstNull if (components.exists(out)):
						for (part in component(out))
							zero(part);
					case IrOpcode.Phi if (components.exists(out)):
						var parts = component(out), sources:Array<Array<IrValueId>> = [];
						for (index in 0...body.operandCount(row)) {
							var read = readParts.get(row + ":" + index);
							sources.push(read != null ? read : component(operand(index)));
						}
						for (i in 0...parts.length) {
							body.beginRow();
							var start = -1;
							for (index in 0...sources.length) {
								var pooled = body.pushInt(body.auxInt(row, index));
								if (start < 0)
									start = pooled;
								body.pushOperand(sources[index][i]);
							}
							body.linkBefore(block, at, body.endRow(IrOpcode.Phi, parts[i], start, where));
						}
						if (holders.exists(out))
							phiInstall.push({id: out, where: where});
					case IrOpcode.FieldGet if (alias.exists(operand(0))):
						var owner = operand(0),
							sym = body.symbol(row),
							name = sym.name,
							a:OptionalAlias = cast alias.get(owner),
							physical = physicalField(typeOf(owner), sym),
							path = a.path.concat([name]),
							root = partsAt(IrValueId.of(a.root));
						if (physical != null)
							body.alias(out,
								root[slotIndex(a.typeName, a.path.concat(physical.path), physical.presence)]);
						else if (components.exists(out)) {
							var shape = slots(typeName(out)), parts = component(out);
							for (i in 0...parts.length)
								body.alias(parts[i],
									root[slotIndex(a.typeName, path.concat(shape[i].path), shape[i].isPresence)]);
						} else if (!alias.exists(out))
							body.alias(out, root[slotIndex(a.typeName, path, false)]);
					case IrOpcode.FieldGet if (components.exists(out) && inlineOptionalField(typeOf(operand(0)),
						body.symbol(row).name, typeOf(out))):
						var shape = slots(typeName(out)), parts = component(out);
						for (i in 0...parts.length)
							fieldGet(parts[i], operand(0),
								IrInlineValueLayout.slotName(body.symbol(row).name, shape[i].path,
								shape[i].isPresence));
					case IrOpcode.FieldSet if (alias.exists(operand(0))):
						var owner = operand(0),
							value = operand(1),
							sym = body.symbol(row),
							name = sym.name,
							a:OptionalAlias = cast alias.get(owner),
							physical = physicalField(typeOf(owner), sym),
							path = a.path.concat([name]),
							holder = holders.get(a.root);
						// Every alias that is written to has a holder for its root (made above).
						if (holder == null)
							throw new InternalError('Missing optional place holder for ${a.root}');
						if (components.exists(value)) {
							var shape = slots(typeName(value)), parts = partsAt(value);
							for (i in 0...parts.length)
								storeSlot(holder, a.typeName,
									slotIndex(a.typeName, path.concat(shape[i].path), shape[i].isPresence),
									parts[i]);
						} else if (physical != null)
							storeSlot(holder, a.typeName,
								slotIndex(a.typeName, a.path.concat(physical.path), physical.presence), value);
						else
							storeSlot(holder, a.typeName, slotIndex(a.typeName, path, false), value);
					case IrOpcode.FieldSet if (components.exists(operand(1)) && inlineOptionalField(typeOf(operand(0)),
						body.symbol(row).name, typeOf(operand(1)))):
						var shape = slots(typeName(operand(1))), parts = partsAt(operand(1));
						for (i in 0...parts.length)
							fieldSet(operand(0),
								IrInlineValueLayout.slotName(body.symbol(row).name, shape[i].path, shape[i].isPresence),
								parts[i]);
					case IrOpcode.ToDyn if (components.exists(out)):
						var parts = component(out), name = typeName(out), value = operand(0);
						if (alias.exists(value)) {
							constBool(parts[0], true);
							var shape = slots(name),
								a:OptionalAlias = cast alias.get(value),
								root = partsAt(IrValueId.of(a.root));
							for (i in 1...parts.length)
								body.alias(parts[i],
									root[slotIndex(a.typeName, a.path.concat(shape[i].path), shape[i].isPresence)]);
						} else
							readValue(value, name, parts);
					case IrOpcode.SafeCast if (alias.exists(out)):
					case IrOpcode.Equal if ((components.exists(operand(0)) || components.exists(operand(1)))
						&& (nulls.exists(operand(0)) || nulls.exists(operand(1)))):
						var value = nulls.exists(operand(0)) ? operand(1) : operand(0),
							no = define("$optional-absent", Bool);
						constBool(no, false);
						emit(IrOpcode.Equal, out, 0, [partsAt(value)[0], no]);
					case IrOpcode.Call if (body.symbol(row).request.match(OptionalValue(_, 0))
						&& components.exists(out)
						&& body.operandCount(row) == 1 && components.exists(operand(0))):
						var from = partsAt(operand(0)), to = component(out);
						for (i in 0...to.length)
							body.alias(to[i], from[i]);
					case IrOpcode.CallClosure if (bindings.exists(operand(0))
						&& isCandidate(bindingOf(operand(0)).name)):
						var binding = bindingOf(operand(0)), args = operandsFrom(body, row, 1);
						if (binding.receiver.exists())
							args.unshift(binding.receiver);
						emitCall(out, binding.name,
							[for (argument in args) alias.exists(argument) ? aliasValue(argument) : argument]);
					case IrOpcode.Call if (isCandidate(body.symbol(row).name)):
						emitCall(out, body.symbol(row).name,
							[for (argument in operandsFrom(body, row, 0)) alias.exists(argument)
							? aliasValue(argument) : argument]);
					case IrOpcode.MethodCall if (!alias.exists(operand(0))
						&& hasCandidateMethod(exact, operand(0), typeOf(operand(0)), body.symbol(row).name)):
						var receiver = operand(0),
							name = body.symbol(row).name,
							resolved = resolvedMethod(exact, receiver, typeOf(receiver), name);
						if (resolved == null)
							throw new InternalError('The candidate method $name has no implementation');
						// Method arguments have already been evaluated; preserve the null error at the original call.
						if (!exact.exists(receiver))
							switch typeOf(receiver) {
								case Obj(typeNameSym): var typeName = typeNameSym.name();
									call(define("$optional-receiver-check", Void),
										receiverCheck(typeName), [receiver]);
								default:
							}
						emitCall(out, resolved,
							[for (argument in operandsFrom(body, row, 0)) alias.exists(argument)
							? aliasValue(argument) : argument]);
					case IrOpcode.Call if (hasAlias(operandsFrom(body, row, 0), alias)):
						boundaryCall(IrOpcode.Call, out, body.aux(row), boundaryArguments(operandsFrom(body, row, 0)));
					case IrOpcode.MethodCall if (alias.exists(operand(0))):
						var target = aliasMethod(typeOf(operand(0)), body.symbol(row).name);
						if (target != null && isCandidate(target))
							emitCall(out, target,
								[for (argument in operandsFrom(body, row, 0)) alias.exists(argument)
								? aliasValue(argument) : argument]);
						else {
							var actual = boundaryArguments(operandsFrom(body, row, 1));
							boundaryCall(IrOpcode.MethodCall, out, body.aux(row),
								[aliasValue(operand(0))].concat(actual));
						}
					case IrOpcode.CallClosure if (bindings.exists(operand(0))
						&& !bindingOf(operand(0)).receiver.exists()
						&& callee(bindingOf(operand(0)).name) != null && !hasAlias(operandsFrom(body, row, 1), alias)):
						var boxed = [
							for (argument in operandsFrom(body, row, 1))
								components.exists(argument) ? box(argument) : argument
						];
						boundaryCall(IrOpcode.Call, out, IrSymbol.of(bindingOf(operand(0)).name).id, boxed);
					case IrOpcode.CallClosure if (bindings.exists(operand(0))
						&& hasAlias(operandsFrom(body, row, 1), alias)):
						var binding = bindingOf(operand(0)), args = operandsFrom(body, row, 1);
						if (binding.receiver.exists())
							args.unshift(binding.receiver);
						boundaryCall(IrOpcode.Call, out, IrSymbol.of(binding.name).id, boundaryArguments(args));
					case IrOpcode.MethodCall if (!alias.exists(operand(0))
						&& hasAlias(operandsFrom(body, row, 1), alias)):
						var actual = boundaryArguments(operandsFrom(body, row, 1));
						boundaryCall(IrOpcode.MethodCall, out, body.aux(row), [operand(0)].concat(actual));
					default:
						// Optional values read here are boxed first; an optional result comes back boxed and is unboxed.
						keep = true;
						var boxed:Map<Int, IrValueId> = [];
						for (index in 0...body.operandCount(row)) {
							var input = operand(index);
							if (components.exists(input)) {
								var made = boxed.get(input);
								if (made == null)
									boxed.set(input, made = box(input));
								body.setOperand(row, index, made);
							}
						}
						if (out.exists() && components.exists(out)) {
							keep = false;
							boundaryCall(opcode, out, body.aux(row), operandsFrom(body, row, 0));
						}
				}
				if (!keep)
					body.removeRow(blockIndex, row);
				if (opcode != IrOpcode.Phi && out.exists() && components.exists(out)) {
					at = following;
					install(out);
				}
				row = following;
			}
			if (!installed) {
				at = -1;
				for (entry in phiInstall) {
					where = entry.where;
					install(entry.id);
				}
			}
		}

		// The bindings of values that became slots or places go; the others read what their values stand for now.
		var binding = body.bindingCount();
		while (binding-- > 0) {
			var value = body.bindingValue(binding);
			if (components.exists(value) || alias.exists(value))
				body.removeBinding(binding);
		}
		body.sweepAliases();
		// Remove unobserved static closures after their calls become direct. An optimized-out debug binding does not keep an
		// allocation alive.
		var used:Map<Int, Bool> = [], removed:Map<Int, Bool> = [];
		for (row in rowsOf(body))
			for (index in 0...body.operandCount(row))
				used.set(body.operand(row, index), true);
		for (blockIndex in 0...body.blockCount()) {
			var row = body.firstRow(blockIndex);
			while (row >= 0) {
				var following = body.nextRow(row);
				if (body.opcode(row) == IrOpcode.StaticClosure && !used.exists(body.output(row))) {
					removed.set(body.output(row), true);
					body.removeRow(blockIndex, row);
				}
				row = following;
			}
		}
		binding = body.bindingCount();
		while (binding-- > 0)
			if (removed.exists(body.bindingValue(binding)))
				body.removeBinding(binding);
		return IrFunction.ofOwnedBody(body);
	}
}

/** What the candidate choice of `IrOptionalScalarFlow` reads of one function: the function when its signature names an optional value, else nothing. */
class IrOptionalCandidateRead {
	@:processWide("a shared immutable marker")
	public static final NONE = new IrOptionalCandidateRead(null);

	public final candidate:Null<IrFunction>;

	public function new(candidate:Null<IrFunction>)
		this.candidate = candidate;

	public static function same(left:IrOptionalCandidateRead, right:IrOptionalCandidateRead):Bool
		return left.candidate == right.candidate;

	/** Writes the candidate by its version: the store's own function after a restart (`read`). */
	public static function write(value:IrOptionalCandidateRead, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var candidate = value.candidate;
		table.version(candidate == null ? 0 : candidate.version, output);
	}

	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrOptionalCandidateRead {
		var candidate = table.loadedFunction(input);
		return candidate == null ? NONE : new IrOptionalCandidateRead(candidate);
	}
}
