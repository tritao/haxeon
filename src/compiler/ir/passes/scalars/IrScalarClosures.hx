package compiler.ir.passes.scalars;

import std.text.StringBuilder;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrDeclarationEquality;
import compiler.ir.IrFunction;
import compiler.ir.IrInstructions;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrProgramIndex.IrClassTables;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.analysis.IrScratchArena;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumEscapes;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.nullability.IrOptionalValueFlow;
import compiler.ir.passes.objects.IrCheckedDynamicCasts;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValueInterfaceBoxes;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.passes.values.IrInlineValueLayout.IrInlineValueSlot;
import std.memory.Arena.ArenaSlice;

/** HashLink's scalar argument/result convention applied to typed, non-erased closures. */
class IrScalarClosures extends compiler.ir.pipeline.IrFunctionPass {
	/** What each function's rows do with closures (`IrClosureUses`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final USES = new compiler.ir.reuse.IrContributionKey<IrClosureUses>("ir-closure-uses",
		IrClosureUses.same, IrClosureUses.write,
		IrClosureUses.readStored);

	/** The candidate closure types chosen over the program, memoized across builds by `USES`. */
	@:processWide("a step's declaration, only ever read")
	public static final CHOICE = compiler.ir.reuse.IrStepKey.withValues("scalar-closure-choice",
		IrClosureUses.same, USES,
		new compiler.ir.reuse.IrResultCodec<Array<IrType>>((types, table, output) -> {
			output.count(types.length);
			for (type in types)
				output.int(table.typeIndex(type));
		}, (table, input) -> [for (_ in 0...input.count()) table.typeAt(input.int())]),
			uses -> uses.inert(), ReadsProviders, IgnoresMethods);

	/**
	 * The runtime symbol of every closure receiver query: whether a closure's target is a probe's, and then its receiver. Each closure
	 * type declares its own native for it (with its own argument types and an opaque name); consumers recognize one by this symbol.
	 */
	public static inline final RECEIVER_QUERY = "__closure_receiver_if_match";

	static inline final STAGE = "scalar-closures";

	/** The stages the adapters' interface boxes and checked casts are derived in. */
	static inline final BOX_STAGE = "scalar-closure-boxes";

	static inline final CAST_STAGE = "scalar-closure-casts";

	/**
	 * The fact of a function type, by its key: 0 when it is no candidate, else its scalar ABI as text (`abi`), the physical type
	 * and the fields its value arguments and result pass as, interned.
	 */
	static inline final CANDIDATE = 0;

	/** The fact of an object name: the inline enum stored as that object, interned; 0 for none. */
	static inline final INLINE_ENUM = 1;

	/** The fact of an object name: the optional value class wrapped by `$optional-components:V`, interned; 0 for none. */
	static inline final OPTIONAL_COMPONENTS = 2;

	/** The fact of an object name: the scalar held by `$nullable-scalar:result:S`, interned; 0 for none. */
	static inline final NULLABLE_RESULT = 3;

	/** The fact of a value object name: its flattened layout text, interned. */
	static inline final VALUE_LAYOUT = 4;

	// Summary bits: the function does something with closures; it is not only reachable, so its signature is seen outside.
	static inline final USES_CLOSURES = 1;

	static inline final EXPOSED = 2;

	// Helper kinds (`request`): each is made for a closure type.
	static inline final ERASURE = 0;
	static inline final RESTORATION = 1;
	static inline final SIGNATURE_CHECK = 2;

	@:processWide("an empty array, only ever read")
	static final NO_KEYS:Array<String> = [];

	final program:IrProgram;
	var objectsCache:Null<IrObjectTable> = null;
	var inlineEnumsCache:Null<Map<String, String>> = null;
	var optionalComponentsCache:Null<Map<String, String>> = null;
	var nullableResultsCache:Null<Map<String, IrType>> = null;
	var layoutsCache:Null<IrInlineValueLayout> = null;
	final candidates:Map<String, IrType> = [];
	var keptChoice = false;
	final excluded:Map<String, Bool> = [];
	final erasures:Map<String, {maker:String, environment:String}> = [];
	final restorations:Map<String, String> = [];
	final signatureChecks:Map<String, String> = [];

	/** The erased-call adapters asked for, by closure type, each made and rewritten in `finish`. */
	final erasedCalls:Array<IrType> = [];

	final generatedMakers:Array<IrFunction> = [];
	final generatedObjects:Array<IrObject> = [];

	/** By closure type key, the digest its helpers are named by. */
	final suffixes:Map<String, String> = [];

	/** How many operands read each value id of the function `IrClosureUses.read` is reading, its storage kept from one to the next. */
	final useCounts:Array<Int> = [];

	final scratch:IrPassScratch;
	final stageMemos:Null<compiler.ir.reuse.IrStageMemos>;

	/** By type id, the keys of the function types the type names where `changesType` looks, or null when not known yet. */
	final functionKeys:Array<Null<Array<String>>> = [];

	/** By value id, the type a `TypeValue` row of the function being rewritten names, before the rewrite. */
	final typeValues:Map<Int, IrType> = [];

	/**
	 * Rewrites `program`'s functions as bodies (docs/design/IR_CORE_COLUMNS.md, migration). A function that changes becomes its
	 * edited body: owned by the next stage: edited in place, or a copy when a cache holds the body.
	 */
	public static function rewrite(program:IrProgram, ?scratch:IrPassScratch):Void
		program.functions = compiler.ir.pipeline.IrFunctionStages.apply(STAGE,
			new IrScalarClosures(program, scratch == null ? new IrPassScratch() : scratch),
			program.functions);

	/**
	 * The scalar closure ABI per function (`IrFunctionPass`). The candidate closure types are chosen over the whole program from
	 * what each function's rows do with closures (`IrClosureUses`, one record per version in a session); the rewrite of a function
	 * reads, for each function type its types name, the type's scalar ABI (`CANDIDATE`), and asks for the adapters it calls
	 * (`request`), so a session keeps it while those ABIs hold. The adapters are derived (`IrFunctionStages.derived`) from the
	 * closure type their name digests, reading its ABI and the inline enums they box (`INLINE_ENUM`); the interface boxes and
	 * checked casts they need are derived from them in stages of their own.
	 */
	public function new(program:IrProgram, scratch:IrPassScratch,
			?stageMemos:compiler.ir.reuse.IrStageMemos) {
		this.program = program;
		this.stageMemos = stageMemos;
		this.scratch = scratch;
	}

	function objectsMap():IrObjectTable {
		var known = objectsCache;
		if (known != null)
			return known;
		var built = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		objectsCache = built;
		return built;
	}

	function inlineEnumMap():Map<String, String> {
		var known = inlineEnumsCache;
		if (known != null)
			return known;
		var built:Map<String, String> = [];
		for (declaration in program.enums)
			if (declaration.inlineStorage != null)
				built.set(declaration.inlineStorage, declaration.name);
		inlineEnumsCache = built;
		return built;
	}

	function optionalComponentsMap():Map<String, String> {
		var known = optionalComponentsCache;
		if (known != null)
			return known;
		var built:Map<String, String> = [];
		for (object in program.objects)
			if (object.optionalComponents != null)
				built.set(object.name, object.optionalComponents);
		optionalComponentsCache = built;
		return built;
	}

	function nullableResultMap():Map<String, IrType> {
		var known = nullableResultsCache;
		if (known != null)
			return known;
		var built:Map<String, IrType> = [];
		for (object in program.objects)
			if (object.nullableResult != null)
				built.set(object.name, object.nullableResult);
		nullableResultsCache = built;
		return built;
	}

	function hasLogicalBoundaryCarriers():Bool
		return !Maps.isEmpty(optionalComponentsMap()) || !Maps.isEmpty(nullableResultMap());

	function layoutsTable():IrInlineValueLayout {
		var known = layoutsCache;
		if (known != null)
			return known;
		var built = new IrInlineValueLayout(objectsMap());
		layoutsCache = built;
		return built;
	}

	override public function prepareParallel():Void {
		if (!Maps.isEmpty(candidates) || hasLogicalBoundaryCarriers()) {
			objectsMap();
			inlineEnumMap();
			optionalComponentsMap();
			nullableResultMap();
			layoutsTable();
		}
		var total = IrTypeIds.given();
		if (functionKeys.length < total)
			functionKeys.resize(total);
		for (id in 0...total)
			if (functionKeys[id] == null) {
				var found:Array<String> = [];
				addFunctionKeys(IrTypeIds.type(id), found);
				functionKeys[id] = found.length == 0 ? NO_KEYS : found;
			}
	}

	/** `fn`'s body, encoded when it has none; in a compile that keeps no session its objects go. */
	function bodyOf(fn:IrFunction):IrBody {
		var body = fn.encodedBody();
		return body;
	}

	/** What the choice reads of a function: what it does with closures (`USES`), and its signature when it is not only reachable (`EXPOSED`). */
	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function parallelSummarize():Bool
		return stageMemos == null;

	override public function readsFactValues():Bool
		return false;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var sameTables = stage.sameTables(program);
		return keptChoice && sameTables && !summariesChanged && !signaturesChanged;
	}

	override public function usesParallelIndex():Bool
		return false;

	override public function summarize(fn:IrFunction):Int {
		var counts = stageMemos == null ? IrPassScratch.worker().firstInts : useCounts;
		return (IrClosureUses.of(fn, scratch, counts, stageMemos).events.length > 0 ? USES_CLOSURES : 0)
			| (fn.retention != Reachable ? EXPOSED : 0);
	}

	/** The run `prepareRun` was told of, while it prepares: the choice's walk then settles the positions that changed alone. */
	var stageRun:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun> = null;

	/** The input functions given to `prepare` (their names match `finishAppended`'s `rewritten`). */
	var preparedFunctions:Array<IrFunction> = [];

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex, run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		stageRun = run;
		prepare(functions, summaries, names);
		stageRun = null;
	}

	/** The candidate closure types: what each function does with closures (by its summary), decided against the program. */
	override public function prepare(inputs:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex):Void {
		preparedFunctions = inputs;
		var memos = stageMemos;
		if (memos != null) {
			var walk = CHOICE.of(memos),
				chosen = walk.kept(memos.database, program, inputs, [program.entryPoint], [],
					fn -> IrClosureUses.of(fn, scratch, useCounts, memos), stageRun);
			if (chosen != null) {
				keptChoice = true;
				for (type in chosen)
					candidates.set(key(type), type);
				return;
			}
			walk.begin(memos.database);
			computeCandidates(inputs, summaries, names, walk);
			var list = [for (type in candidates) type];
			list.sort((a, b) -> std.Comparison.compare(key(a), key(b)));
			walk.end(memos.database, list);
			return;
		}
		computeCandidates(inputs, summaries, names, null);
	}

	function computeCandidates(inputs:Array<IrFunction>, summaries:Array<Int>,
			names:compiler.ir.pipeline.IrFunctionIndex,
			walk:Null<compiler.ir.reuse.IrWalkMemo<IrClosureUses, Array<IrType>>>):Void {
		for (native in program.natives) {
			for (type in native.arguments)
				excludeNested(type);
			excludeNested(native.result);
		}
		for (native in program.cNatives) {
			for (type in native.arguments)
				excludeNested(type);
			excludeNested(native.result);
		}
		// Closure fields, interface methods, enum payloads, and statics choose their scalar ABI from their declared
		// type rather than from whether a closure of that type survived pruning.
		for (object in program.objects)
			for (field in object.fields)
				noteNested(field.type);
		for (entry in program.interfaces)
			for (method in entry.methods) {
				for (argument in method.arguments)
					noteNested(argument);
				noteNested(method.result);
			}
		for (entry in program.enums)
			for (item in entry.cases)
				for (param in item.params)
					noteNested(param);
		for (field in program.staticFields)
			noteNested(field.type);
		if (walk != null)
			walk.presence(program.entryPoint);
		var entry = names.get(program.entryPoint);
		if (entry != null) {
			if (walk != null)
				walk.signature(entry);
			excludeSignature(entry);
		}
		var read:Null<Array<Null<IrClosureUses>>> = null;
		if (stageMemos == null) {
			var using = [for (position in 0...inputs.length) if (summaries[position] & USES_CLOSURES != 0) position],
				uses = compiler.ir.pipeline.IrColdReads.each([for (position in using) inputs[position]], () -> 0,
					(fn, _) -> IrClosureUses.of(fn, scratch, IrPassScratch.worker().firstInts, null));
			read = [];
			read.resize(inputs.length);
			for (at in 0...using.length)
				read[using[at]] = uses[at];
		}
		var session = stageMemos;
		if (walk != null && session != null)
			IrClosureUses.readAhead(inputs, session);
		for (position in 0...inputs.length) {
			var fn = inputs[position], summary = summaries[position];
			if (summary & EXPOSED != 0) {
				if (walk != null)
					walk.signature(fn);
				excludeSignature(fn);
			}
			if (walk == null && summary & USES_CLOSURES == 0)
				continue;
			var given = read == null ? null : read[position],
				uses = walk != null ? walk.summary(fn) : given ?? IrClosureUses.of(fn, scratch, useCounts, stageMemos),
				events = uses.events,
				index = 0;
			if (events.length == 0)
				continue;
			while (index < events.length) {
				var type = IrTypeIds.type(events[index + 1]);
				switch events[index] {
					case IrClosureUses.NOTE:
						note(type);
					case IrClosureUses.EXCLUDE:
						excludeNested(type);
					case IrClosureUses.STATIC:
						if (note(type)) {
							var clone = IrScalarArguments.PREFIX + uses.names[events[index + 2]];
							if (walk != null)
								walk.presence(clone);
							if (!names.exists(clone))
								excluded.set(key(type), true);
						}
					default:
						if (note(type)) {
							if (isValue(IrTypeIds.type(events[index + 3])))
								excluded.set(key(type), true);
							else {
								var clone = IrScalarArguments.PREFIX + uses.names[events[index + 2]];
								if (walk != null)
									walk.presence(clone);
								if (!names.exists(clone))
									excluded.set(key(type), true);
							}
						}
				}
				index += events[index] == IrClosureUses.INSTANCE ? 4 : events[index] == IrClosureUses.STATIC ? 3 : 2;
			}
		}
		for (name in excluded.keys())
			candidates.remove(name);
	}

	override public function fact(kind:Int, key:String):Int {
		if (kind == INLINE_ENUM) {
			var name = inlineEnumMap().get(key);
			return name == null ? 0 : intern(name);
		}
		if (kind == OPTIONAL_COMPONENTS) {
			var name = optionalComponentsMap().get(key);
			return name == null ? 0 : intern(name);
		}
		if (kind == NULLABLE_RESULT) {
			var scalar = nullableResultMap().get(key);
			return scalar == null ? 0 : intern(IrTypeIdentity.text(scalar));
		}
		if (kind == VALUE_LAYOUT)
			return intern(layoutsTable().layoutText(key));
		var type = candidates.get(key);
		return type == null ? 0 : intern(abi(type));
	}

	/** A number for `text` in the session's facts; without a session nothing is checked again, so any number does. */
	function intern(text:String):Int {
		var known = stageMemos;
		return known == null ? 1 : known.stageFacts.intern(text);
	}

	/**
	 * What a rewrite or an adapter reads of the candidate `type`: its physical type, and for each value argument and a value result
	 * the slots it passes as, each with its path and the physical types of the fields along it.
	 */
	function abi(type:IrType):String {
		var text = new StringBuilder();
		text.append(key(mapType(type)));
		switch type {
			case Function(arguments, result):
				for (index in 0...arguments.length)
					if (isValue(arguments[index])) {
						text.append("|" + index);
						addSlots(text, arguments[index]);
					}
				if (isValue(result)) {
					text.append("|result");
					addSlots(text, result);
				}
			default:
		}
		return text.toString();
	}

	function addSlots(text:StringBuilder, type:IrType):Void
		for (slot in slots(type)) {
			text.append(":" + slot.path.join(".") + "=" + key(mapType(slot.type)));
			var logical = type;
			for (part in slot.path) {
				var field = fieldOf(logical, part);
				text.append("," + key(mapType(IrTypeTools.valueType(field.type))));
				logical = IrTypeTools.valueType(field.type);
			}
		}

	/** Reads the ABI of every function type `type` names where `mapType` looks. */
	function readTypeKeys(type:IrType, reader:compiler.ir.reuse.IrFactReader):Void {
		var keys = [];
		addFunctionKeys(type, keys);
		for (name in keys)
			reader.read(CANDIDATE, name);
	}

	static function addFunctionKeys(type:IrType, keys:Array<String>):Void
		switch type {
			case Function(arguments, result):
				var name = key(type);
				if (keys.indexOf(name) < 0)
					keys.push(name);
				for (argument in arguments)
					addFunctionKeys(argument, keys);
				addFunctionKeys(result, keys);
			case Array(element), Iterator(element), Nullable(element):
				addFunctionKeys(element, keys);
			default:
		}

	function readTypeFacts(id:Int, reader:compiler.ir.reuse.IrFactReader):Void {
		if (id < 0)
			return;
		if (reader.isRecording()) {
			var keys = id < functionKeys.length ? functionKeys[id] : null;
			if (keys != null) {
				for (name in keys)
					reader.read(CANDIDATE, name);
				return;
			}
			var local:Array<String> = [];
			addFunctionKeys(IrTypeIds.type(id), local);
			for (name in local)
				reader.read(CANDIDATE, name);
			return;
		}
		var keys = id < functionKeys.length ? functionKeys[id] : null;
		if (keys == null) {
			keys = [];
			addFunctionKeys(IrTypeIds.type(id), keys);
			while (functionKeys.length <= id)
				functionKeys.push(null);
			functionKeys[id] = keys;
		}
		for (name in keys)
			reader.read(CANDIDATE, name);
	}

	override public function transform(fn:IrFunction, summary:Int, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		var body = bodyOf(fn);
		if (stageMemos != null) {
			readTypeFacts(body.result, reader);
			for (value in 0...body.valueLimit())
				readTypeFacts(body.valueTypeId(IrValueId.of(value)), reader);
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.TypeValue)
						readTypeFacts(body.aux(row), reader);
					row = body.nextRow(row);
				}
			}
		}
		return !Maps.isEmpty(candidates) || hasLogicalBoundaryCarriers() ? rewriteFunction(fn, body, reader) : fn;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		switch kind {
			case ERASURE:
				ensureErasure(type);
			case RESTORATION:
				ensureRestoration(type);
			case SIGNATURE_CHECK:
				ensureSignatureCheck(type);
			default:
				throw new InternalError('Unknown scalar closure helper kind $kind');
		}

	function note(type:IrType):Bool {
		return switch type {
			case Function(arguments, result): var found = isValue(result),
				valid = scalarizable(result);
				for (argument in arguments) {
					if (isValue(argument))
						found = true;
					if (!scalarizable(argument))
						valid = false;
				}
				if (found && valid) candidates.set(key(type), type);
				found && valid;
			default: false;
		};
	}

	function noteNested(type:IrType):Void
		switch type {
			case Function(arguments, result):
				note(type);
				for (argument in arguments)
					noteNested(argument);
				noteNested(result);
			case Array(element), Iterator(element), Nullable(element):
				noteNested(element);
			default:
		}

	/** Excludes the closure types of `fn`'s signature, which callers outside the program may see. */
	function excludeSignature(fn:IrFunction):Void {
		for (argument in fn.arguments)
			excludeNested(argument.type);
		excludeNested(fn.result);
	}

	function excludeNested(type:IrType):Void {
		switch type {
			case Function(arguments, result):
				excluded.set(key(type), true);
				for (argument in arguments)
					excludeNested(argument);
				excludeNested(result);
			case Array(element), Iterator(element), Nullable(element):
				excludeNested(element);
			default:
		}
	}

	function scalarizable(type:IrType):Bool {
		if (!isValue(type))
			return true;
		for (slot in slots(type)) {
			if (slot.isPresence)
				return false;
			// A recursively self-referential closure layout needs a recursive ABI type, not an eager expansion.
			switch slot.type {
				case Function(_, _):
					return false;
				default:
			}
		}
		return true;
	}

	override public function keepsPlaces():Bool
		return true;

	override public function finishAppends():Bool
		return true;

	/** The adapters made for the candidates' mapped types (`finishAppends`). */
	override public function finishAppended(rewritten:std.collections.ReadonlyArray<IrFunction>,
			run:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun>):Array<IrFunction> {
		if (Maps.isEmpty(candidates) && !hasLogicalBoundaryCarriers())
			return [];
		var generated:Array<IrFunction> = [],
			generatedIndex = 0;
		// Rewriting an adapter can ask for more.
		while (generatedIndex < erasedCalls.length)
			generated.push(erasedCall(erasedCalls[generatedIndex++]));
		mapTables();
		if (generated.length == 0 && generatedMakers.length == 0)
			return [];
		var missingBoxes:Map<String, Bool> = [], missingUnboxes:Map<String, Bool> = [];
		if (!Maps.isEmpty(optionalComponentsMap())) {
			var existing:Map<String, Bool> = [for (fn in preparedFunctions) fn.name => true];
			var optMap = optionalComponentsMap();
			for (type in erasedCalls)
				switch type {
					case Function(arguments, result):
						for (arg in arguments)
							switch arg {
								case Obj(nameSym):
									var v = optMap.get(nameSym.name());
									if (v != null) {
										if (!existing.exists(IrOptionalValueFlow.boxName(v)))
											missingBoxes.set(v, true);
										if (!existing.exists(IrOptionalValueFlow.unboxName(v)))
											missingUnboxes.set(v, true);
									}
								default:
							}
						switch result {
							case Obj(nameSym):
								var v = optMap.get(nameSym.name());
								if (v != null) {
									if (!existing.exists(IrOptionalValueFlow.boxName(v)))
										missingBoxes.set(v, true);
									if (!existing.exists(IrOptionalValueFlow.unboxName(v)))
										missingUnboxes.set(v, true);
								}
							default:
						}
					default:
				}
		}
		if (!Maps.isEmpty(missingBoxes) || !Maps.isEmpty(missingUnboxes)) {
			var helpers = IrOptionalValueFlow.appendHelpers([], program.objects, [], missingBoxes, missingUnboxes,
				(name, valueName, make) -> helper(name, reader -> {
					reader.read(VALUE_LAYOUT, valueName);
					make();
				}));
			for (fn in helpers)
				generated.push(fn);
		}
		// The adapters' interface boxes and checked casts are derived from each adapter's version, so a kept adapter keeps them.
		generated = IrValueInterfaceBoxes.rewriteDerived(BOX_STAGE, generated.concat(generatedMakers),
			IrProgramIndex.of(program), preparedFunctions, stageMemos, scratch.bodyBuilder, program.createdClasses,
			made -> {
				if (made.length > 0) {
					var next = program.objects.copy();
					for (box in made)
						next.push(box);
					program.objects = next;
				}
			});
		generated = IrCheckedDynamicCasts.rewriteBodies(CAST_STAGE, generated, IrProgramIndex.of(program), false,
			preparedFunctions,
			false,
			false, program.natives, scratch.bodyBuilder, stageMemos);
		if (generated.length > 0) {
			var hasTypeTest = false;
			for (native in program.natives)
				if (native.name == "__std_is_of_type") {
					hasTypeTest = true;
					break;
				}
			if (!hasTypeTest)
				program.natives.push({
					name: "__std_is_of_type",
					library: "haxeon_runtime",
					symbol: "__std_is_of_type",
					arguments: [Dyn, TypeRef],
					result: Bool
				});
			// The adapters box sized results and arguments by width; this stage runs after the assembler declared the
			// natives the program's own calls need.
			IrInstructions.declareSizedBoxes(program.natives);
		}
		return generated;
	}

	/** The program with the candidates' types mapped, the adapters made and the rewritten functions. */
	override public function finish(rewritten:Array<IrFunction>):Array<IrFunction> {
		var result = super.finish(rewritten);
		program.functions = result;
		return result;
	}

	/**
	 * Gives the program its declarations with the candidates' types mapped and the adapters' environment objects after its own
	 * (`IrScalarClosureTables`). A session keeps them while what they are made from is the same, so an edit that changes no
	 * declaration hands later stages the objects of the last build, and what is kept over those (`IrProgramIndex`) holds.
	 */
	function mapTables():Void {
		var memos = stageMemos, types = [for (name in candidates.keys()) name];
		std.Comparison.sort(types);
		var kept = memos == null ? null : memos.scalarClosureTables.get();
		if (kept != null && !kept.reads(program, types, generatedObjects))
			kept = null;
		var tables = kept != null && memos != null && !memos.checks ? kept : mappedTables(types);
		if (kept != null && tables != kept && !tables.same(kept))
			throw new InternalError("--check-reuse: the scalar closures reused declarations that differ from mapping them now");
		if (memos != null && tables != kept)
			memos.scalarClosureTables.set(tables);
		tables.give(program);
	}

	/** Each declaration mapped on its own: one that names no candidate type is kept as it is. */
	function mappedTables(types:Array<String>):IrScalarClosureTables {
		var objects = [for (object in program.objects) mapObject(object)];
		for (object in generatedObjects)
			objects.push(object);
		return new IrScalarClosureTables(program, types, generatedObjects, objects,
			[for (entry in program.interfaces) mapInterface(entry)], [for (entry in program.enums) mapEnum(entry)],
			[for (field in program.staticFields) mapStaticField(field)]);
	}

	function mapObject(object:IrObject):IrObject {
		var changes = false;
		for (field in object.fields)
			if (changesType(field.type))
				changes = true;
		return if (!changes) object else IrObjectTools.withFields(object, [for (field in object.fields)
			{
				name: field.name,
				type: mapType(field.type),
				nativeLayout: field.nativeLayout
			}]);
	}

	function mapInterface(entry:IrInterface):IrInterface {
		var changes = false;
		for (method in entry.methods)
			if (changesType(method.result) || changesAny(method.arguments))
				changes = true;
		return if (!changes) entry else {
			name: entry.name,
			bases: entry.bases,
			methods: [for (method in entry.methods)
				{
					name: method.name,
					arguments: [for (argument in method.arguments) mapType(argument)],
					result: mapType(method.result)
				}]
		};
	}

	function mapEnum(entry:IrEnum):IrEnum {
		var changes = false;
		for (item in entry.cases)
			if (changesAny(item.params))
				changes = true;
		return if (!changes) entry else {
			name: entry.name,
			isRecursive: entry.isRecursive,
			inlineStorage: entry.inlineStorage,
			declaration: entry.declaration,
			cases: [for (item in entry.cases)
				{
					name: item.name, params: [for (type in item.params) mapType(type)]
				}]
		};
	}

	/** A static field's type as a value's: its declared integer width widened (`IrTypeTools.valueType`), then mapped. */
	function mapStaticField(field:IrStaticField):IrStaticField
		return !IrTypeTools.declaresWidth(field.type) && !changesType(field.type) ? field : {
			name: field.name,
			type: mapType(IrTypeTools.valueType(field.type))
		};

	function isLogicalBoundaryCarrier(type:IrType):Bool
		return switch type {
			case Obj(nameSym):
				var name = nameSym.name();
				optionalComponentsMap().exists(name) || nullableResultMap().exists(name);
			default: false;
		};

	/** An ordinary function can still need a boundary bridge for scalar or nullable-carrier callback arguments/results. */
	function needsBoundaryAdapter(type:IrType):Bool
		return switch type {
			case Function(arguments, result): candidates.exists(key(type))
				|| arguments.any(isLogicalBoundaryCarrier) || isLogicalBoundaryCarrier(result)
				|| arguments.any(needsBoundaryAdapter) || needsBoundaryAdapter(result);
			case Nullable(inner): needsBoundaryAdapter(inner);
			default: false;
		};

	function inlineEnum(type:IrType, reader:compiler.ir.reuse.IrFactReader):Null<String>
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				reader.read(INLINE_ENUM, name) == 0 ? null : inlineEnumMap().get(name);
			default: null;
		};

	function optionalComponents(type:IrType, reader:compiler.ir.reuse.IrFactReader):Null<String>
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				reader.read(OPTIONAL_COMPONENTS, name) == 0 ? null : optionalComponentsMap().get(name);
			default: null;
		};

	function nullableResultScalar(type:IrType, reader:compiler.ir.reuse.IrFactReader):Null<IrType>
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				reader.read(NULLABLE_RESULT, name) == 0 ? null : nullableResultMap().get(name);
			default: null;
		};

	function toDynamic(builder:IrBuilder, value:IrValue, type:IrType, reader:compiler.ir.reuse.IrFactReader):IrValue {
		var optValue = optionalComponents(type, reader);
		if (optValue != null) {
			var nullableType:IrType = Nullable(Obj(SymbolTable.intern(optValue)));
			var boxed = builder.call(IrOptionalValueFlow.boxName(optValue), [value], nullableType);
			return builder.toDyn(boxed, Dyn);
		}
		var nullScalar = nullableResultScalar(type, reader);
		if (nullScalar != null) {
			var present = builder.fieldGet(value, IrNullableScalarFlow.RESULT_PRESENT, Bool),
				payload = builder.fieldGet(value, IrNullableScalarFlow.RESULT_PAYLOAD, nullScalar),
				yes = builder.createBlock(),
				no = builder.createBlock(),
				done = builder.createBlock();
			builder.branch(present, yes, no);
			builder.select(no);
			var nil = builder.constNull(Dyn), noBlock = builder.currentBlock().id;
			builder.jump(done);
			builder.select(yes);
			var boxed = IrInstructions.toDynSized(builder, payload, nullScalar), yesBlock = builder.currentBlock().id;
			builder.jump(done);
			builder.select(done);
			return builder.phi(Dyn, [{block: noBlock, value: nil}, {block: yesBlock, value: boxed}]);
		}
		switch type {
			case EnumTag(nameSym): var name = nameSym.name();
				return builder.call(IrEnumTagStorage.boxName(name), [value], Dyn);
			default:
		}
		var enumName = inlineEnum(type, reader);
		return enumName == null ? IrInstructions.toDynSized(builder, value,
			type) : builder.call(IrInlineEnumEscapes.boxName(enumName), [value], Dyn);
	}

	function fromDynamic(builder:IrBuilder, value:IrValue, type:IrType, reader:compiler.ir.reuse.IrFactReader):IrValue {
		var optValue = optionalComponents(type, reader);
		if (optValue != null) {
			var nullableType:IrType = Nullable(Obj(SymbolTable.intern(optValue)));
			var checked = builder.safeCast(value, nullableType);
			return builder.call(IrOptionalValueFlow.unboxName(optValue), [checked], type);
		}
		var nullScalar = nullableResultScalar(type, reader);
		if (nullScalar != null) {
			var pair = builder.valueInit(IrNullableScalarFlow.resultObjectName(nullScalar)),
				present = builder.createBlock(),
				done = builder.createBlock();
			builder.branch(builder.equal(value, builder.constNull(Dyn)), done, present);
			builder.select(present);
			var unboxed = builder.safeCast(value, nullScalar);
			builder.fieldSet(pair, IrNullableScalarFlow.RESULT_PRESENT, builder.constBool(true));
			builder.fieldSet(pair, IrNullableScalarFlow.RESULT_PAYLOAD, unboxed);
			builder.jump(done);
			builder.select(done);
			return pair;
		}
		switch type {
			case EnumTag(nameSym): var name = nameSym.name();
				return builder.call(IrEnumTagStorage.unboxName(name), [value], type);
			default:
		}
		var enumName = inlineEnum(type, reader);
		return enumName == null ? builder.safeCast(value,
			IrTypeTools.valueType(type)) : builder.call(IrInlineEnumEscapes.unboxName(enumName), [value], type);
	}

	function mapType(type:IrType):IrType
		return switch type {
			case Function(arguments, result) if (candidates.exists(key(type))):
				var physical:Array<IrType> = [];
				for (argument in arguments)
					if (isValue(argument))
						for (slot in slots(argument))
							physical.push(mapType(slot.type));
					else
						physical.push(mapType(argument));
				var resultSlots = isValue(result) ? slots(result) : [];
				if (resultSlots.length > 1)
					physical.push(IrHlFrameStorage.AREA);
				Function(physical, resultSlots.length > 0 ? mapType(resultSlots[0].type) : mapType(result));
			case Function(arguments, result): Function([for (argument in arguments) mapType(argument)],
				mapType(result));
			case Array(element): Array(mapType(element));
			case Iterator(element): Iterator(mapType(element));
			case Nullable(element): Nullable(mapType(element));
			default: type;
		};

	/** The exact recursive type boundary rewritten by mapType. */
	function changesType(type:IrType):Bool
		return switch type {
			case Function(arguments, result): candidates.exists(key(type)) || changesAny(arguments)
				|| changesType(result);
			case Array(element), Iterator(element), Nullable(element): changesType(element);
			default: false;
		};

	/** Whether `changesType` holds for one of `types`: a loop, as `mapTables` asks it of every declaration of the program. */
	function changesAny(types:Array<IrType>):Bool {
		for (type in types)
			if (changesType(type))
				return true;
		return false;
	}

	/** Whether a type `body` holds changes or needs a boundary adapter at Dynamic/cast sites. */
	function needsRewrite(body:IrBody):Bool {
		if (changesType(IrTypeIds.type(body.result)))
			return true;
		for (value in 0...body.valueLimit()) {
			var id = IrValueId.of(value);
			if (body.valueTypeId(id) >= 0) {
				var type = body.valueType(id);
				if (changesType(type) || needsBoundaryAdapter(type))
					return true;
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.TypeValue) {
					var type = body.typeOperand(row);
					if (changesType(type) || needsBoundaryAdapter(type))
						return true;
				}
				row = body.nextRow(row);
			}
		}
		return false;
	}

	function rewriteFunction(fn:IrFunction, source:IrBody, reader:compiler.ir.reuse.IrFactReader):IrFunction {
		if (!needsRewrite(source))
			return fn;
		var workerBuilder = IrBodyBuilder.worker(),
			edit = IrBodyEdit.open(source, workerBuilder),
			body = edit.acquire(workerBuilder),
			limit = body.valueLimit(),
			cacheSuffix = stageMemos != null && !reader.isRecording();
		var localTypeValues:Null<Map<Int, IrType>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.TypeValue) {
					if (localTypeValues == null)
						localTypeValues = [];
					localTypeValues.set(body.output(row), body.typeOperand(row));
				}
				row = body.nextRow(row);
			}
		}
		// The rows read the types as they were; the values' types change once every row is rewritten.
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var following = body.nextRow(row), where = body.position(row);
				switch body.opcode(row) {
					case IrOpcode.Call if (body.operandCount(row) == 2
						&& body.symbol(row).name == "__closure_is_of_type"):
						var tested = localTypeValues == null ? null : localTypeValues.get(body.operand(row, 1));
						if (tested != null && needsBoundaryAdapter(tested)) {
							reader.request(SIGNATURE_CHECK, tested);
							body.beginRow();
							body.pushOperand(body.operand(row, 0));
							var check = body.endRow(IrOpcode.Call, body.output(row),
								IrSymbol.of(signatureCheckName(tested, cacheSuffix)).id,
								where);
							body.linkAfter(block, row, check);
							body.removeRow(block, row);
						}
					case IrOpcode.ToDyn if (needsBoundaryAdapter(body.valueType(body.operand(row, 0)))):
						var input = body.operand(row, 0),
							type = body.valueType(input),
							boxed = body.newValue("$scalar-closure:erased", body.typeId(erasedType(type)));
						reader.request(ERASURE, type);
						body.beginRow();
						body.pushOperand(input);
						body.linkBefore(block, row,
							body.endRow(IrOpcode.Call, boxed, IrSymbol.of(erasureName(type, cacheSuffix)).id, where));
						body.setOperand(row, 0, boxed);
					case IrOpcode.SafeCast if (restoresFromDynamic(body, row)):
						var type = body.valueType(body.output(row));
						reader.request(RESTORATION, type);
						body.setOperation(row, IrOpcode.Call, IrSymbol.of(restorationName(type, cacheSuffix)).id);
					case IrOpcode.StaticClosure if (candidates.exists(key(body.valueType(body.output(row))))):
						body.setAux(row, IrSymbol.of(IrScalarArguments.PREFIX + body.symbol(row).name).id);
					case IrOpcode.InstanceClosure if (candidates.exists(key(body.valueType(body.output(row))))):
						body.setAux(row, IrSymbol.of(IrScalarArguments.PREFIX + body.symbol(row).name).id);
					case IrOpcode.CallClosure if (candidates.exists(key(body.valueType(body.operand(row, 0))))):
						expandCall(body, block, row);
					case IrOpcode.TypeValue:
						body.setAux(row, body.typeId(mapType(body.typeOperand(row))));
					default:
				}
				row = following;
			}
		}
		for (value in 0...limit) {
			var id = IrValueId.of(value), type = body.valueTypeId(id);
			if (type >= 0)
				body.setValueType(id, body.typeId(mapType(IrTypeIds.type(type))));
		}
		body.setResult(body.typeId(mapType(IrTypeIds.type(body.result))));
		return IrFunction.ofOwnedBody(edit.take());
	}

	/** Whether the cast at `row` takes a closure that needs a boundary adapter back from `Dyn`. */
	function restoresFromDynamic(body:IrBody, row:Int):Bool
		return switch body.valueType(body.operand(row, 0)) {
			case Dyn: needsBoundaryAdapter(body.valueType(body.output(row)));
			default: false;
		};

	/**
	 * Replaces the closure call at `row` by one that passes each value argument's fields and, for a value result, a reference
	 * per field that the callee stores through, the result made again from them after it.
	 */
	function expandCall(body:IrBody, block:Int, row:Int):Void {
		var where = body.position(row),
			out = body.output(row),
			closure = body.operand(row, 0),
			outType = body.valueType(out),
			expanded:Array<IrValueId> = [];
		for (index in 1...body.operandCount(row)) {
			var argument = body.operand(row, index), argumentType = body.valueType(argument);
			if (!isValue(argumentType)) {
				expanded.push(argument);
				continue;
			}
			for (slot in slots(argumentType)) {
				var current = argument, logical = argumentType;
				for (part in slot.path) {
					var field = fieldOf(logical, part),
						leaf = body.newValue("$scalar-closure:field",
							body.typeId(mapType(IrTypeTools.valueType(field.type))));
					body.beginRow();
					body.pushOperand(current);
					body.linkBefore(block, row, body.endRow(IrOpcode.FieldGet, leaf, IrSymbol.of(part).id, where));
					current = leaf;
					logical = IrTypeTools.valueType(field.type);
				}
				expanded.push(current);
			}
		}
		var resultSlots = isValue(outType) ? slots(outType) : [], area = IrValueId.of(-1);
		if (resultSlots.length > 1) {
			var size = body.newValue("$scalar-closure:result-size", body.typeId(I32));
			body.beginRow();
			body.linkBefore(block, row,
				body.endRow(IrOpcode.ConstInt, size, (resultSlots.length - 1) * IrHlFrameStorage.SLOT_BYTES, where));
			area = body.newValue("$scalar-closure:results", body.typeId(IrHlFrameStorage.AREA));
			body.beginRow();
			body.pushOperand(size);
			body.linkBefore(block, row,
				body.endRow(IrOpcode.Call, area, IrSymbol.of(IrHlFrameStorage.RESULT_AREA).id, where));
			expanded.push(area);
		}
		var output = out;
		if (resultSlots.length > 0)
			output = body.newValue("$scalar-closure:result", body.typeId(mapType(resultSlots[0].type)));
		body.beginRow();
		body.pushOperand(closure);
		for (value in expanded)
			body.pushOperand(value);
		var call = body.endRow(IrOpcode.CallClosure, output, 0, where);
		body.linkAfter(block, row, call);
		body.removeRow(block, row);
		if (resultSlots.length == 0)
			return;
		var after = call;
		inline function add(made:Int):Void {
			body.linkAfter(block, after, made);
			after = made;
		}
		body.beginRow();
		add(body.endRow(IrOpcode.ValueInit, out, 0, where));
		for (index in 0...resultSlots.length) {
			var slot = resultSlots[index],
				leaf = index == 0 ? output : body.newValue("$scalar-closure:result", body.typeId(mapType(slot.type))),
				current = out,
				logical = outType;
			if (index > 0) {
				var offset = body.newValue("$scalar-closure:result-offset", body.typeId(I32));
				body.beginRow();
				add(body.endRow(IrOpcode.ConstInt, offset, (index - 1) * IrHlFrameStorage.SLOT_BYTES, where));
				body.beginRow();
				body.pushOperand(area);
				body.pushOperand(offset);
				add(body.endRow(IrOpcode.Call, leaf, IrSymbol.of(IrHlFrameStorage.AREA_LOAD).id, where));
			}
			for (position in 0...slot.path.length - 1) {
				var part = slot.path[position],
					field = fieldOf(logical, part),
					child = body.newValue(part, body.typeId(mapType(IrTypeTools.valueType(field.type))));
				body.beginRow();
				body.pushOperand(current);
				add(body.endRow(IrOpcode.FieldGet, child, IrSymbol.of(part).id, where));
				current = child;
				logical = IrTypeTools.valueType(field.type);
			}
			body.beginRow();
			body.pushOperand(current);
			body.pushOperand(leaf);
			add(body.endRow(IrOpcode.FieldSet, IrValueId.of(-1), IrSymbol.of(slot.path[slot.path.length - 1]).id,
				where));
		}
	}

	/** The digest the adapters of the closure type whose key is `signature` are named by. */
	function suffixOf(signature:String, cache = true):String {
		var known = suffixes.get(signature);
		if (known == null) {
			var digest = compiler.core.TextDigest.sha256(signature);
			known = digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(32));
			if (cache)
				suffixes.set(signature, known);
		}
		return known;
	}

	/**
	 * The adapter `name`, which `make` makes from the closure type the name digests: derived (`IrFunctionStages.derived`), so a
	 * session keeps it while the ABIs and inline enums it read hold. What it adds to the program besides itself (objects, natives,
	 * the adapters it calls) is added by its caller, every run.
	 */
	function helper(name:String, make:(compiler.ir.reuse.IrFactReader) -> IrFunction):IrFunction {
		var known = stageMemos;
		return compiler.ir.pipeline.IrFunctionStages.derived(STAGE, name, this,
			compiler.ir.pipeline.IrFunctionStages.FROM_NAME, known, scratch.bodyBuilder, make);
	}

	static function callableOf(type:IrType):IrType
		return switch type {
			case Nullable(inner): inner;
			default: type;
		};

	function signatureCheckName(type:IrType, cache = true):String
		return "$scalar-closure:signature-check:" + suffixOf(key(callableOf(type)), cache && stageMemos != null);

	function erasureName(type:IrType, cache = true):String
		return switch type {
			case Nullable(_): "$scalar-closure:erase-nullable:" + suffixOf(key(type), cache && stageMemos != null);
			default: "$scalar-closure:erase:" + suffixOf(key(type), cache && stageMemos != null);
		};

	function restorationName(type:IrType, cache = true):String
		return switch type {
			case Nullable(_): "$scalar-closure:restore-nullable:" + suffixOf(key(type), cache && stageMemos != null);
			default: "$scalar-closure:restore:" + suffixOf(key(type), cache && stageMemos != null);
		};

	static function logicalOf(type:IrType, what:String):{arguments:Array<IrType>, result:IrType} {
		switch type {
			case Function(arguments, result):
				return {arguments: arguments, result: result};
			default:
				throw new InternalError('Scalar closure $what requires a function');
		}
	}

	/** The closure type a receiver query compares with: `type` taking the environment `environment` first. */
	static function probeOf(type:IrType, environment:String, what:String):IrType
		return switch type {
			case Function(args, result): Function([Obj(SymbolTable.intern(environment))].concat(args), result);
			default: throw new InternalError('Expected $what closure');
		};

	/** A scalar closure escapes through a signature-specific adapter; only that target proves its original type. */
	function ensureSignatureCheck(type:IrType):String {
		var callable = callableOf(type), signatureKey = key(callable), existing = signatureChecks.get(signatureKey);
		if (existing != null)
			return existing;
		var suffix = suffixOf(signatureKey),
			name = "$scalar-closure:signature-check:" + suffix,
			environment = "$scalar-closure:environment:" + suffix,
			wrapper = "$scalar-closure:erased-call:" + suffix;
		signatureChecks.set(signatureKey, name);
		ensureErasure(callable);
		var probeType = probeOf(erasedType(callable), environment, "erased"),
			query = receiverQuery("$scalar-closure:receiver:signature:" + suffix, Dyn, probeType);
		generatedMakers.push(helper(name, reader -> {
			var b = new IrBuilder(),
				closure = b.argument("closure", Dyn),
				probe = b.staticClosure(wrapper, probeType),
				found = b.call(query, [closure, probe], Dyn);
			b.returnValue(b.equal(b.equal(found, b.constNull(Dyn)), b.constBool(false)));
			b.finish(name, Bool, ScalarClosure(callable, SignatureCheck));
		}));
		return name;
	}

	/** Materialize a boxed closure only at a real Dynamic escape, keeping null and ordinary typed calls unchanged. */
	function ensureErasure(type:IrType):{maker:String, environment:String} {
		var signature = key(type), existing = erasures.get(signature);
		if (existing != null)
			return existing;
		switch type {
			case Nullable(inner):
				if (!(switch inner {
					case Function(_, _): true;
					default: false;
				}))
					throw new InternalError("Nullable scalar closure erasure requires a function");
				var innerErasure = ensureErasure(inner),
					maker = "$scalar-closure:erase-nullable:" + suffixOf(signature),
					result = {
						maker: maker,
						environment: innerErasure.environment
					};
				erasures.set(signature, result);
				generatedMakers.push(helper(maker, reader -> {
					var outputType = erasedType(type),
						b = new IrBuilder(),
						source = b.argument("closure", type),
						absent = b.createBlock(),
						present = b.createBlock();
					b.branch(b.equal(source, b.constNull(type)), absent, present);
					b.select(absent);
					b.returnValue(b.constNull(outputType));
					b.select(present);
					b.returnValue(b.safeCast(b.call(innerErasure.maker, [b.safeCast(source, inner)], erasedType(inner)),
						outputType));
					b.finish(maker, outputType, ScalarClosure(type, Erase));
				}));
				return result;
			case Function(_, _):
			default:
				throw new InternalError("Scalar closure erasure requires a function");
		}
		var suffix = suffixOf(signature),
			environment = "$scalar-closure:environment:" + suffix,
			maker = "$scalar-closure:erase:" + suffix,
			result = {
				maker: maker,
				environment: environment
			};
		erasures.set(signature, result);
		ensureRestoration(type);
		erasedCalls.push(type);
		generatedObjects.push({
			name: environment,
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "closure", type: mapType(type)}],
			methods: []
		});
		var restoredEnvironment = "$scalar-closure:restored-environment:" + suffix,
			restoredWrapper = IrScalarArguments.PREFIX + "$scalar-closure:restored-call:" + suffix,
			query = receiverQuery("$scalar-closure:receiver:typed:" + suffix, mapType(type),
				probeOf(mapType(type), restoredEnvironment, "scalar"));
		generatedMakers.push(helper(maker, reader -> {
			readTypeKeys(type, reader);
			var physical = mapType(type),
				make = new IrBuilder(),
				source = make.argument("closure", physical),
				missing = make.createBlock(),
				present = make.createBlock();
			make.branch(make.equal(source, make.constNull(physical)), missing, present);
			make.select(missing);
			make.returnValue(make.constNull(erasedType(type)));
			make.select(present);
			var probe = make.staticClosure(restoredWrapper, probeOf(physical, restoredEnvironment, "scalar")),
				found = make.call(query, [source, probe], Dyn),
				allocate = make.createBlock(),
				unwrap = make.createBlock();
			make.branch(make.equal(found, make.constNull(Dyn)), allocate, unwrap);
			make.select(unwrap);
			make.returnValue(make.fieldGet(make.safeCast(found, Obj(SymbolTable.intern(restoredEnvironment))),
				"closure",
				erasedType(type)));
			make.select(allocate);
			var captured = make.newObject(environment);
			make.fieldSet(captured, "closure", source);
			make.returnValue(make.instanceClosure("$scalar-closure:erased-call:" + suffix, captured,
				erasedType(type)));
			make.finish(maker, erasedType(type), ScalarClosure(type, Erase));
		}));
		return result;
	}

	/** The erased-call adapter of the closure type `type`: it takes its arguments as `Dyn`, rewritten to the type's ABI. */
	function erasedCall(type:IrType):IrFunction {
		var suffix = suffixOf(key(type)),
			wrapper = "$scalar-closure:erased-call:" + suffix,
			environment = "$scalar-closure:environment:" + suffix;
		return helper(wrapper, reader -> {
			readTypeKeys(type, reader);
			var logical = logicalOf(type, "erasure"),
				body = new IrBuilder(),
				receiver = body.argument("receiver", Obj(SymbolTable.intern(environment))),
				arguments = [for (index in 0...logical.arguments.length) body.argument('argument$index', Dyn)],
				adapted = [for (index in 0...logical.arguments.length)
					(switch (logical.arguments[index]) {
						case Dyn: true;
						default: false;
					})
						? arguments[index] : fromDynamic(body, arguments[index], logical.arguments[index], reader)],
						closure = body.fieldGet(receiver, "closure", type),
						call = body.callClosure(closure, adapted, logical.result);
			body.returnValue((switch (logical.result) {
				case Void: true;
				default: false;
			}) ? body.constNull(Dyn) : (switch (logical.result) {
				case Dyn: true;
				default: false;
			}) ? call : toDynamic(body, call, logical.result, reader));
			var fn = body.finish(wrapper, Dyn, ScalarClosure(type, ErasedCall));
			rewriteFunction(fn, bodyOf(fn), reader);
		});
	}

	function receiverQuery(name:String, first:IrType, second:IrType):String {
		if (!program.natives.any(native -> native.name == name))
			program.natives.push({
				name: name,
				library: "haxeon_runtime",
				symbol: RECEIVER_QUERY,
				arguments: [first, second],
				result: Dyn
			});
		return name;
	}

	function erasedType(type:IrType):IrType
		return switch type {
			case Function(arguments, _): Function([for (_ in arguments) Dyn], Dyn);
			case Nullable(inner): Nullable(erasedType(inner));
			default: throw new InternalError("Scalar closure erasure requires a function");
		};

	/** A function arriving from Dynamic keeps its boxed ABI behind one scalar-call adapter. */
	function ensureRestoration(type:IrType):String {
		var signatureKey = key(type),
			existing = restorations.get(signatureKey);
		if (existing != null)
			return existing;
		switch type {
			case Nullable(inner):
				if (!(switch inner {
					case Function(_, _): true;
					default: false;
				}))
					throw new InternalError("Nullable scalar closure restoration requires a function");
				var innerMaker = ensureRestoration(inner),
					maker = "$scalar-closure:restore-nullable:" + suffixOf(signatureKey);
				restorations.set(signatureKey, maker);
				generatedMakers.push(helper(maker, reader -> {
					var b = new IrBuilder(),
						original = b.argument("closure", Dyn),
						missing = b.createBlock(),
						present = b.createBlock();
					b.branch(b.equal(original, b.constNull(Dyn)), missing, present);
					b.select(missing);
					b.returnValue(b.constNull(type));
					b.select(present);
					b.returnValue(b.safeCast(b.call(innerMaker, [original], inner), type));
					b.finish(maker, type, ScalarClosure(type, Restore));
				}));
				return maker;
			case Function(_, _):
			default:
				throw new InternalError("Scalar closure restoration requires a function");
		}
		var suffix = suffixOf(signatureKey),
			environment = "$scalar-closure:restored-environment:" + suffix,
			wrapper = IrScalarArguments.PREFIX + "$scalar-closure:restored-call:" + suffix,
			maker = "$scalar-closure:restore:" + suffix,
			logical = logicalOf(type, "restoration");
		restorations.set(signatureKey, maker);
		ensureErasure(type);
		generatedObjects.push({
			name: environment,
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "closure", type: erasedType(type)}],
			methods: []
		});
		// The adapters the restored call passes its arguments and result through.
		for (argument in logical.arguments)
			if (needsBoundaryAdapter(argument))
				ensureErasure(argument);
		if (needsBoundaryAdapter(logical.result))
			ensureRestoration(logical.result);
		generatedMakers.push(helper(wrapper, reader -> restoredCall(type, wrapper, environment, reader)));
		var erasedEnvironment = "$scalar-closure:environment:" + suffix,
			erasedWrapper = "$scalar-closure:erased-call:" + suffix,
			probeType = probeOf(erasedType(type), erasedEnvironment, "erased"),
			query = receiverQuery("$scalar-closure:receiver:erased:" + suffix, Dyn, probeType);
		generatedMakers.push(helper(maker, reader -> {
			readTypeKeys(type, reader);
			var make = new IrBuilder(),
				boxed = make.argument("closure", Dyn),
				missing = make.createBlock(),
				present = make.createBlock(),
				physical = mapType(type);
			make.branch(make.equal(boxed, make.constNull(Dyn)), missing, present);
			make.select(missing);
			make.returnValue(make.constNull(physical));
			make.select(present);
			var probe = make.staticClosure(erasedWrapper, probeType),
				found = make.call(query, [boxed, probe], Dyn),
				allocate = make.createBlock(),
				unwrap = make.createBlock();
			make.branch(make.equal(found, make.constNull(Dyn)), allocate, unwrap);
			make.select(unwrap);
			make.returnValue(make.fieldGet(make.safeCast(found, Obj(SymbolTable.intern(erasedEnvironment))), "closure",
				physical));
			make.select(allocate);
			var decoded = make.safeCast(boxed, erasedType(type)),
				captured = make.newObject(environment);
			make.fieldSet(captured, "closure", decoded);
			make.returnValue(make.instanceClosure(wrapper, captured, physical));
			make.finish(maker, physical, ScalarClosure(type, Restore));
		}));
		return maker;
	}

	/** The restored-call adapter of the closure type `type`: the scalar ABI's call, made on the boxed closure it holds. */
	function restoredCall(type:IrType, wrapper:String, environment:String,
			reader:compiler.ir.reuse.IrFactReader):IrFunction {
		readTypeKeys(type, reader);
		var scalarOwn = candidates.exists(key(type)),
			logical = logicalOf(type, "restoration"),
			call = new IrBuilder(),
			receiver = call.argument("receiver", Obj(SymbolTable.intern(environment))),
			arguments:Array<IrValue> = [];
		for (index in 0...logical.arguments.length) {
			var argument = logical.arguments[index];
			if (!scalarOwn || !isValue(argument)) {
				arguments.push(call.argument('argument$index', mapType(argument)));
				continue;
			}
			var name = switch argument {
				case Obj(valueSym): var value = valueSym.name();
					value;
				default: throw new InternalError("Invalid scalar closure argument");
			}, record = call.valueInit(name);
			for (slot in slots(argument)) {
				var scalar = call.argument('argument$index.' + slot.path.join("."), mapType(slot.type)),
					current = record,
					currentType = argument;
				for (position in 0...slot.path.length - 1) {
					var part = slot.path[position],
						field = fieldOf(currentType, part);
					current = call.fieldGet(current, part, mapType(IrTypeTools.valueType(field.type)));
					currentType = IrTypeTools.valueType(field.type);
				}
				call.fieldSet(current, slot.path[slot.path.length - 1], scalar);
			}
			arguments.push(record);
		}
		var resultSlots = scalarOwn && isValue(logical.result) ? slots(logical.result) : [],
			resultArea = resultSlots.length > 1 ? call.argument("results", IrHlFrameStorage.AREA) : null;
		var closure = call.fieldGet(receiver, "closure", erasedType(type)),
			erasedArguments = [for (index in 0...arguments.length) {
				var argument = arguments[index], logicalType = logical.arguments[index];
				if (needsBoundaryAdapter(logicalType)) {
					var erased = call.call(erasureName(logicalType), [argument], erasedType(logicalType));
					call.toDyn(erased);
				} else (switch (argument.type) {
					case Dyn: true;
					default: false;
				}) ? argument : toDynamic(call, argument, logicalType, reader);
			}],
				erasedResult = call.callClosure(closure, erasedArguments, Dyn),
				result = (switch (logical.result) {
			case Void: true;
			default: false;
		}) ? call.constVoid() : (switch (logical.result) {
			case Dyn: true;
			default: false;
		}) ? erasedResult : needsBoundaryAdapter(logical.result) ? call.call(restorationName(logical.result),
			[erasedResult],
			mapType(logical.result)) : fromDynamic(call, erasedResult, logical.result, reader);
		if (resultSlots.length == 0)
			call.returnValue(result);
		else {
			var leaves:Array<IrValue> = [];
			for (index in 0...resultSlots.length) {
				var slot = resultSlots[index],
					current = result,
					currentType = logical.result;
				for (part in slot.path) {
					var field = fieldOf(currentType, part);
					current = call.fieldGet(current, part, mapType(IrTypeTools.valueType(field.type)));
					currentType = IrTypeTools.valueType(field.type);
				}
				leaves.push(current);
			}
			for (index in 1...leaves.length) {
				var area = resultArea;
				if (area == null)
					throw new InternalError("A scalar closure's results have no area");
				call.call(IrHlFrameStorage.AREA_STORE, [
					area,
					call.constInt((index - 1) * IrHlFrameStorage.SLOT_BYTES),
					leaves[index]
				],
					Void);
			}
			call.returnValue(leaves[0]);
		}
		return call.finish(wrapper, resultSlots.length == 0 ? mapType(logical.result) : mapType(resultSlots[0].type),
			ScalarClosure(type, RestoredCall));
	}

	function isValue(type:IrType):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = objectsMap().get(name);
				object != null && object.isValue;
			default: false;
		};

	function slots(type:IrType):Array<IrInlineValueSlot>
		return layoutsTable().slots(type);

	function fieldOf(type:IrType, name:String):IrObjectField {
		var objectName = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: throw new InternalError("Invalid scalar closure field owner");
		}, object = objectsMap().get(objectName);
		if (object != null)
			for (field in object.fields)
				if (field.name == name)
					return field;
		throw new InternalError('Missing scalar closure field $objectName.$name');
	}

	public static function functionType(type:IrType):Null<IrType>
		return switch type {
			case Function(_, _): type;
			case Nullable(inner): switch inner {
					case Function(_, _): inner;
					default: null;
				};
			default: null;
		};

	static function key(type:IrType):String
		return IrTypeIdentity.text(type);
}

/**
 * A program's declarations as the scalar closure ABI maps them, and what they were made from: the declarations before, the
 * candidate types by their keys, and the adapters' environment objects. The lists are its own, since a later stage may add to a
 * program's.
 */
class IrScalarClosureTables {
	final objectsIn:Array<IrObject>;
	final interfacesIn:Array<IrInterface>;
	final enumsIn:Array<IrEnum>;
	final staticsIn:Array<IrStaticField>;
	final types:Array<String>;
	final environments:Array<IrObject>;

	final objects:Array<IrObject>;
	final interfaces:Array<IrInterface>;
	final enums:Array<IrEnum>;
	final staticFields:Array<IrStaticField>;

	public function new(program:IrProgram, types:Array<String>, environments:Array<IrObject>, objects:Array<IrObject>,
			interfaces:Array<IrInterface>, enums:Array<IrEnum>, staticFields:Array<IrStaticField>) {
		objectsIn = program.objects.copy();
		interfacesIn = program.interfaces.copy();
		enumsIn = program.enums.copy();
		staticsIn = program.staticFields.copy();
		this.types = types;
		this.environments = environments;
		this.objects = objects;
		this.interfaces = interfaces;
		this.enums = enums;
		this.staticFields = staticFields;
	}

	/** Whether these were made from `program`'s declarations as they are now, for the same candidates and environments. */
	public function reads(program:IrProgram, types:Array<String>, environments:Array<IrObject>):Bool
		return IrClassTables.sameElements(this.types, types)
			&& IrDeclarationEquality.sameObjects(this.environments, environments)
			&& IrDeclarationEquality.sameObjects(objectsIn, program.objects)
			&& IrDeclarationEquality.sameInterfaces(interfacesIn, program.interfaces)
			&& IrDeclarationEquality.sameEnums(enumsIn, program.enums)
			&& IrDeclarationEquality.sameStaticFields(staticsIn, program.staticFields);

	/** Whether `other` maps the declarations as these do (`--check-reuse`). */
	public function same(other:IrScalarClosureTables):Bool
		return IrDeclarationEquality.sameObjects(objects, other.objects)
			&& IrDeclarationEquality.sameInterfaces(interfaces, other.interfaces)
			&& IrDeclarationEquality.sameEnums(enums, other.enums)
			&& IrDeclarationEquality.sameStaticFields(staticFields, other.staticFields);

	/** Gives `program` the mapped declarations, in lists a later stage may add to. */
	public function give(program:IrProgram):Void {
		program.objects = objects.copy();
		program.interfaces = interfaces.copy();
		program.enums = enums.copy();
		program.staticFields = staticFields.copy();
	}
}

/**
 * What one function's rows do with closures, for the scalar closure ABI's choice (`IrScalarClosures.prepare`), by type ids: the
 * types it notes as candidates (`NOTE`: closures it calls, turns `Dyn` or takes back from `Dyn`), the types it
 * excludes with what they nest (`EXCLUDE`), and the closures it makes of functions by name (`STATIC`, `INSTANCE` with the
 * receiver's type), whose candidacy depends on the program. It depends on the body alone, so a session keeps it by the function,
 * with the store (`IrScalarClosures.USES`).
 */
class IrClosureUses {
	public static inline final NOTE = 0;
	public static inline final EXCLUDE = 1;
	public static inline final STATIC = 2;
	public static inline final INSTANCE = 3;

	/** Entries: kind, type id, then for `STATIC` a name's index in `names`, for `INSTANCE` that and the receiver's type id. */
	public final events:Array<Int> = [];

	public var names(default, null):Array<String> = [];

	/** The record of a function that does nothing with closures, shared. */
	@:processWide("an empty record, only ever read")
	static final NONE = new IrClosureUses();

	function new() {}

	/** Reads on the IR threads the uses of those of `functions` the session does not keep (`IrFunctionValues.readAhead`). */
	public static function readAhead(functions:Array<IrFunction>, stageMemos:compiler.ir.reuse.IrStageMemos):Void
		IrScalarClosures.USES.of(stageMemos)
			.readAhead(functions, stageMemos, () -> fn -> read(fn.encodedBody(), IrPassScratch.worker().firstInts));

	public static function of(fn:IrFunction, scratch:IrPassScratch, useCounts:Array<Int>,
			stageMemos:Null<compiler.ir.reuse.IrStageMemos>):IrClosureUses {
		if (stageMemos == null || fn.version == 0)
			return read(fn.encodedBody(), useCounts);
		return IrScalarClosures.USES.of(stageMemos).made(fn, fn -> read(fn.encodedBody(), useCounts));
	}

	public inline function inert():Bool
		return events.length == 0;

	public static function same(left:IrClosureUses, right:IrClosureUses):Bool
		return left == right || (IrTypeIds.sameList(left.events, right.events)
			&& left.names.join(",") == right.names.join(","));

	/** Writes `uses` for the query store, each type through the segment's identities. */
	public static function write(uses:IrClosureUses, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var events = uses.events, index = 0;
		output.count(events.length);
		while (index < events.length) {
			var kind = events[index];
			output.int(kind);
			output.int(table.typeIndex(IrTypeIds.type(events[index + 1])));
			index += 2;
			if (kind == STATIC || kind == INSTANCE)
				output.int(events[index++]);
			if (kind == INSTANCE)
				output.int(table.typeIndex(IrTypeIds.type(events[index++])));
		}
		output.count(uses.names.length);
		for (name in uses.names)
			output.text(name);
	}

	public static function readStored(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrClosureUses {
		var uses = new IrClosureUses(), events = uses.events, count = input.count();
		while (events.length < count) {
			var kind = input.int();
			events.push(kind);
			events.push(IrTypeIds.id(table.typeAt(input.int())));
			if (kind == STATIC || kind == INSTANCE)
				events.push(input.int());
			if (kind == INSTANCE)
				events.push(IrTypeIds.id(table.typeAt(input.int())));
		}
		for (_ in 0...input.count())
			uses.names.push(input.text());
		return uses.sealed();
	}

	/** The record once read: `NONE` when it tells nothing, and with that one's empty names when it names nothing. */
	function sealed():IrClosureUses {
		if (events.length == 0)
			return NONE;
		if (names.length == 0)
			names = NONE.names;
		return this;
	}

	/** Writes an event at `at`, and gives where the next entry goes. */
	static inline function noteEvent(events:ArenaSlice<Int>, at:Int, kind:Int, type:Int):Int {
		events.set(at, kind);
		events.set(at + 1, type);
		return at + 2;
	}

	function named(name:String):Int {
		var index = names.indexOf(name);
		if (index < 0) {
			index = names.length;
			names.push(name);
		}
		return index;
	}

	static function read(body:IrBody, useCounts:Array<Int>):IrClosureUses {
		var uses = new IrClosureUses(), arena = IrScratchArena.worker(), mark = arena.save();
		// The entries, copied out at their number: a row notes two events of two at most, or one of up to four.
		var events = arena.alloc<Int>(body.rowLimit() * 4), count = 0;
		// Most functions make no signature query, and need no map of them.
		var signatureQueries:Null<Map<Int, Bool>> = null,
			counts = IrPassScratch.filledInts(useCounts, body.valueLimit(), 0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				for (input in 0...body.operandCount(row))
					counts[body.operand(row, input)]++;
				if (body.opcode(row) == IrOpcode.Call && body.operandCount(row) == 2
					&& body.symbol(row).name == "__closure_is_of_type") {
					if (signatureQueries == null)
						signatureQueries = [];
					signatureQueries.set(body.operand(row, 1), true);
				}
				row = body.nextRow(row);
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.StaticClosure:
						count = noteEvent(events, count, STATIC, body.valueTypeId(body.output(row)));
						events.set(count++, uses.named(body.symbol(row).name));
					case IrOpcode.InstanceClosure:
						count = noteEvent(events, count, INSTANCE, body.valueTypeId(body.output(row)));
						events.set(count++, uses.named(body.symbol(row).name));
						events.set(count++, body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.CallClosure:
						count = noteEvent(events, count, NOTE, body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.ToDyn:
						var input = body.valueType(body.operand(row, 0)),
							callable = IrScalarClosures.functionType(input);
						if (callable != null)
							count = noteEvent(events, count, NOTE, IrTypeIds.id(callable));
						else
							count = noteEvent(events, count, EXCLUDE, body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.SafeCast:
						var output = body.valueType(body.output(row)),
							input = body.valueType(body.operand(row, 0)),
							callable = IrScalarClosures.functionType(output);
						if (callable != null && (switch (input) {
							case Dyn: true;
							default: false;
						}))
							count = noteEvent(events, count, NOTE, IrTypeIds.id(callable));
						else
							count = noteEvent(events, count, EXCLUDE, body.valueTypeId(body.output(row)));
						count = noteEvent(events, count, EXCLUDE, body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.TypeValue:
						var out:Int = body.output(row);
						if (signatureQueries == null || !signatureQueries.exists(out) || out >= counts.length
							|| counts[out] != 1)
							count = noteEvent(events, count, EXCLUDE, body.aux(row));
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (count > 0) {
			uses.events.resize(count);
			for (index in 0...count)
				uses.events[index] = events.get(index);
		}
		IrScratchArena.release(arena, mark);
		return uses.sealed();
	}
}
