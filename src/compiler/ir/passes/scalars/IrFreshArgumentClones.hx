package compiler.ir.passes.scalars;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrReceiverCheck;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.TypeKey;
import compiler.ir.analysis.IrArgEscapeSummary;
import compiler.ir.passes.scalars.IrEscapeSroa.IrBodyEscapeSroa;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import runtime.NumberText;
import std.text.StringBuilder;

/**
 * What a function reads of one of its parameters that it only reads or passes on to functions that only read it in turn: the
 * fields of an object, or the tag and the payload fields of an enum, in the order a clone takes them (`IrFreshArgumentClones`).
 */
private class ReadSlots {
	/** The parameter's index. */
	public final parameter:Int;

	public final isEnum:Bool;
	public final isArray:Bool;

	/** The type id of the parameter. */
	public final typeId:Int;

	/** The type id of the enum's tag when the function reads it, else -1 (always -1 for an object). */
	public var tagType = -1;

	/** Per slot: the field's symbol for an object; the constructor for an enum, or the index for an array (-1 for length). */
	public final keys:Array<Int> = [];

	/** Per slot of an enum: the payload field's index (0 for an object). */
	public final fields:Array<Int> = [];

	/** Per slot: the type id of the value read. */
	public final types:Array<Int> = [];

	/** Whether the function passes the parameter on to calls (`PassedCall`), which a clone makes calls of clones. */
	public var passesOn = false;

	public function new(parameter:Int, isEnum:Bool, typeId:Int) {
		this.parameter = parameter;
		this.isEnum = isEnum;
		this.isArray = switch IrTypeIds.type(typeId) {
			case Array(_): true;
			default: false;
		};
		this.typeId = typeId;
	}

	/** The slot of `key` and `field`, or -1. */
	public function slot(key:Int, field:Int):Int {
		for (index in 0...keys.length)
			if (keys[index] == key && fields[index] == field)
				return index;
		return -1;
	}

	/** How many arguments the parameter becomes in a clone. */
	public inline function width():Int
		return keys.length + (tagType >= 0 ? 1 : 0);

	public function copy():ReadSlots {
		var copied = new ReadSlots(parameter, isEnum, typeId);
		copied.tagType = tagType;
		for (index in 0...keys.length) {
			copied.keys.push(keys[index]);
			copied.fields.push(fields[index]);
			copied.types.push(types[index]);
		}
		copied.passesOn = passesOn;
		return copied;
	}
}

/** A direct call that passes on parameters of the function it is in that a clone may take apart (`LocalShape`). */
private class PassedCall {
	public final callee:String;

	public final arity:Int;

	/** By operand: the parameter of the calling function it is, seen through transparent casts, when a clone may take that apart; else -1. */
	public final parameters:Array<Int>;

	public function new(callee:String, parameters:Array<Int>) {
		this.callee = callee;
		this.arity = parameters.length;
		this.parameters = parameters;
	}
}

/**
 * What a function's body says of the parameters a clone may take apart (`IrParameterReads`), with the object table's say: those
 * it only reads or passes on to direct calls, what it reads of each itself, and the calls it passes them to. What it reads through
 * those calls as well is its `ReadShape` (`IrFreshArgumentClones.shapeAt`).
 */
private class LocalShape {
	public final arity:Int;

	/** By parameter, in index order: what the body reads of it. */
	public final parameters:Array<ReadSlots>;

	/** The calls that pass on one of `parameters`, in row order. */
	public final calls:Array<PassedCall>;

	public function new(arity:Int, parameters:Array<ReadSlots>, calls:Array<PassedCall>) {
		this.arity = arity;
		this.parameters = parameters;
		this.calls = calls;
	}

	/** Whether a clone may take parameter `index` apart, as far as the body alone says. */
	public function has(index:Int):Bool {
		for (slots in parameters)
			if (slots.parameter == index)
				return true;
		return false;
	}
}

/** What a function reads of each parameter a clone may take apart, through the calls it passes them to (`IrFreshArgumentClones.shapeAt`). */
private class ReadShape {
	public final arity:Int;

	/** By parameter, in index order. */
	public final parameters:Array<ReadSlots>;

	/** What the function's body reads (`IrFreshArgumentClones.localOf`), with the calls it passes parameters on to. */
	public final local:LocalShape;

	/** How many calls a parameter is passed on through at most (`IrFreshArgumentClones.shapeAt`). */
	public final budget:Int;

	public function new(local:LocalShape, budget:Int, parameters:Array<ReadSlots>) {
		this.arity = local.arity;
		this.local = local;
		this.budget = budget;
		this.parameters = parameters;
	}

	public function of(parameter:Int):Null<ReadSlots> {
		for (slots in parameters)
			if (slots.parameter == parameter)
				return slots;
		return null;
	}

	/** Whether a clone that takes apart the parameters of `mask` calls clones in turn. */
	public function passesOn(mask:Int):Bool {
		for (slots in parameters)
			if (slots.passesOn && mask & (1 << slots.parameter) != 0)
				return true;
		return false;
	}
}

/** A function's shapes by the number of calls they may pass a parameter through (`IrFreshArgumentClones.shapeAt`). */
private class ShapeMemo {
	public final shapes:Array<Null<ReadShape>> = [];

	/** A bit per number worked out. */
	public var known = 0;

	public function new() {}
}

/**
 * What a function's body says of the object, enum and array parameters it only reads or passes on to direct calls
 * (`IrArgEscapeSummary.readOrPassArgMask`): what it reads of each, and the calls it passes them to. It is the part of
 * `IrFreshArgumentClones`' shapes the body alone decides, kept per function version (`IrFreshArgumentClones.READS`), so a build
 * works out the shapes of the functions it did not change without reading their bodies; the object table decides the rest.
 */
class IrParameterReads {
	/** The entries of a parameter in `parameters`. */
	public static inline final STRIDE = 5;

	/** The record of a function no clone may be made of, shared. */
	@:processWide("an empty record, only ever read")
	public static final NONE = new IrParameterReads(-1);

	/** The function's arity; -1 for `NONE`. */
	public final arity:Int;

	/**
	 * Per parameter, in index order, `STRIDE` entries: its index, its type id, the type id of its tag when the body reads it (else
	 * -1), the first of its reads in `reads` and how many there are.
	 */
	public final parameters:Array<Int> = [];

	/** Per read, three entries: the field's symbol (an object's) or the constructor (an enum's), the payload field (0 for an object), the type id read. */
	public final reads:Array<Int> = [];

	/** The callee of each call that passes on a parameter, in row order. */
	public final callees:Array<String> = [];

	/** Per call of `callees`, its operand count, then by operand the parameter it passes on, seen through transparent casts, or -1. */
	public final operands:Array<Int> = [];

	/** `text`, once worked out: a record never changes once made. */
	var printed:Null<String> = null;

	public function new(arity:Int) {
		this.arity = arity;
	}

	/**
	 * The record as text, the value of its fact (`IrFreshArgumentClones.BODY`): names and type keys only, so it is the same in
	 * every process, and two records read the same exactly when their texts are equal.
	 */
	public function text():String {
		var known = printed;
		if (known != null)
			return known;
		var text = new StringBuilder(), entry = 0;
		text.append('$arity');
		while (entry < parameters.length) {
			var typeId = parameters[entry + 1], tag = parameters[entry + 2], first = parameters[entry + 3];
			text.append("|");
			text.append('${parameters[entry]}');
			text.append(":");
			text.append(TypeKey.of(IrTypeIds.type(typeId)).toString());
			if (tag >= 0) {
				text.append(":tag=");
				text.append(TypeKey.of(IrTypeIds.type(tag)).toString());
			}
			for (read in first...first + parameters[entry + 4]) {
				var at = read * 3;
				text.append(",");
				text.append(numericKeys(typeId) ? '${reads[at]}' : IrSymbol.at(reads[at]).name);
				text.append(".");
				text.append('${reads[at + 1]}');
				text.append("=");
				text.append(TypeKey.of(IrTypeIds.type(reads[at + 2])).toString());
			}
			entry += STRIDE;
		}
		var at = 0;
		for (callee in callees) {
			var count = operands[at++];
			text.append(">");
			text.append(callee);
			for (_ in 0...count) {
				text.append(",");
				text.append('${operands[at++]}');
			}
		}
		var made = text.toString();
		printed = made;
		return made;
	}

	public static function same(left:IrParameterReads, right:IrParameterReads):Bool
		return left == right || (left.arity == right.arity && IrTypeIds.sameList(left.parameters, right.parameters)
			&& IrTypeIds.sameList(left.reads, right.reads) && IrTypeIds.sameList(left.operands, right.operands)
			&& left.callees.join(",") == right.callees.join(","));

	static function numericKeys(typeId:Int):Bool
		return switch IrTypeIds.type(typeId) {
			case Enum(_), Array(_): true;
			default: false;
		}

	/** Writes `reads` for the query store: each type through the segment's identities, each field by its name. */
	public static function write(reads:IrParameterReads, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		var parameters = reads.parameters;
		output.int(reads.arity);
		output.count(Math.trunc(parameters.length / STRIDE));
		var entry = 0;
		while (entry < parameters.length) {
			var typeId = parameters[entry + 1], tag = parameters[entry + 2], first = parameters[entry + 3];
			output.int(parameters[entry]);
			output.int(table.typeIndex(IrTypeIds.type(typeId)));
			output.int(tag < 0 ? -1 : table.typeIndex(IrTypeIds.type(tag)));
			output.count(parameters[entry + 4]);
			for (read in first...first + parameters[entry + 4]) {
				var at = read * 3;
				if (numericKeys(typeId))
					output.int(reads.reads[at]);
				else
					output.text(IrSymbol.at(reads.reads[at]).name);
				output.int(reads.reads[at + 1]);
				output.int(table.typeIndex(IrTypeIds.type(reads.reads[at + 2])));
			}
			entry += STRIDE;
		}
		output.count(reads.callees.length);
		var at = 0;
		for (callee in reads.callees) {
			var count = reads.operands[at++];
			output.text(callee);
			output.count(count);
			for (_ in 0...count)
				output.int(reads.operands[at++]);
		}
	}

	/** Reads what `write` wrote. */
	public static function read(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrParameterReads {
		var reads = new IrParameterReads(input.int()), count = input.count();
		for (_ in 0...count) {
			var index = input.int();
			var typeId = IrTypeIds.id(table.typeAt(input.int()));
			var tagIndex = input.int();
			var tag = tagIndex < 0 ? -1 : IrTypeIds.id(table.typeAt(tagIndex));
			var length = input.count(), first = Math.trunc(reads.reads.length / 3);
			for (_ in 0...length) {
				var key = numericKeys(typeId) ? input.int() : IrSymbol.of(input.text()).id;
				var field = input.int();
				var type = IrTypeIds.id(table.typeAt(input.int()));
				reads.reads.push(key);
				reads.reads.push(field);
				reads.reads.push(type);
			}
			for (value in [index, typeId, tag, first, length])
				reads.parameters.push(value);
		}
		var calls = input.count();
		for (_ in 0...calls) {
			reads.callees.push(input.text());
			var operands = input.count();
			reads.operands.push(operands);
			for (_ in 0...operands)
				reads.operands.push(input.int());
		}
		return reads;
	}
}

/**
 * Calls that pass a fresh allocation to a function that only reads it, redirected to a copy of the function that takes what it
 * reads instead: escape SRoA (`IrEscapeSroa`, in `IrPostInlineCleanup`, the next stage) then removes the allocation. A `NewObject`,
 * `MakeEnum` or fixed-size array can stay local to its function except for calls that only read it. Each such
 * call goes instead to the clone `$fresh-arguments:MASK:NAME` of its callee, which takes, in place of each parameter of `MASK`, the
 * object fields, enum tag and payloads, or array length and constant-index elements it reads. The caller reads them just
 * before the call. The callee itself stays for every other caller; one clone serves every call that takes the same parameters apart.
 *
 * A callee only reads a parameter when every use reads it (`IrArgEscapeSummary.readOrPassArgMask`) or passes it on to a direct call
 * of a function that only reads it in turn, through at most `MaxPassDepth` calls (`shapeAt`). Direct recursion preserving all
 * candidate arguments adds no reads (`forwardsUnchanged`). Other cycles exhaust the budget. What a parameter
 * passed on is read for is what the callee reads of it and what its callees read; the clone passes each callee's clone the values
 * that one reads (`passOn`), and asks for it.
 *
 * A fresh object can also escape in a later block. In that case only calls in its allocating block may take scalar
 * arguments. The block starts with a new instance on every visit, and every use there must still pass the local checks.
 * A subsequent publication cannot affect the earlier calls. Escape SRoA can move the allocation into the publishing arm.
 *
 * At each specialized call only the caller holds the allocation, and the callee and every function it passes it on to only read it, so
 * nothing can change a field between the caller's read and the callee's; a direct call runs the function it names, with no
 * dispatch, and a method, closure or native call is never a pass; a fresh allocation is never null, so the clone's null
 * comparisons are false and its receiver checks go. An enum's payload is immutable; the clone gets a zero for the fields of the
 * constructors the allocation is not.
 *
 * Runs after the inliner, so a callee is seen with its helpers inlined and a caller with its constructors inlined, and only where
 * escape SRoA prunes debug bindings (not for development metadata or live patching, but in `@:noGc` functions: `NO_GC_STAGE`). In a session the rewrite of a caller reads, as
 * facts, what each callee it redirects reads (`SHAPE`), through the calls it passes the parameter on to, and whether escape SRoA
 * takes the allocation's class apart (`OBJECT`); a clone is derived from its callee's version, and, when it calls clones in turn,
 * the callee's shape (`IrFunctionStages.derived`).
 */
class IrFreshArgumentClones extends IrFunctionPass {
	public static inline final STAGE = "fresh-argument-clones";

	/** The stage of a build that is not a release: the calls of `@:noGc` functions alone (`IrPostInlineCleanup.NO_GC_STAGE`). */
	public static inline final NO_GC_STAGE = "no-gc-argument-clones";

	/** The clones' names: `PREFIX + mask + ":" + callee`. */
	public static inline final PREFIX = "$fresh-arguments:";

	/** The fact of a function by name: what it reads of the parameters a clone may take apart, interned (`shapeText`); 0 for none. */
	static inline final SHAPE = 0;

	/** The fact of a class by name: 1 when escape SRoA takes an object of it apart (`IrBodyEscapeSroa.replaceableClass`), else 2. */
	static inline final OBJECT = 1;

	/**
	 * The fact of a function by name: what its body reads of its parameters and the calls it passes them to (`IrParameterReads`),
	 * interned (`IrParameterReads.text`); 0 for none. A clone that calls clones reads it of each function whose clone it calls.
	 */
	static inline final BODY = 2;

	// What a value is to `planCalls`: no allocation; an allocation no call passes yet; one only direct calls pass, all of them
	// to a parameter their callee only reads so far; and one that escapes otherwise or that a callee does not only read.
	static inline final NONE = 0;
	static inline final FRESH = 1;
	static inline final PASSED = 2;
	static inline final REJECTED = 3;

	// An object may escape in another block. Only specialize calls in its allocating
	// block, where this instance is still fresh on every visit, including in loops.
	static inline final HOME_ONLY = 4;

	/** The only helper a rewrite asks for: the clone its name gives. */
	static inline final CLONE = 0;

	/**
	 * The most values a clone takes for one parameter: past that, passing them costs more than the allocation saves. An enum's are
	 * the payload fields of every constructor the callee reads, of which the caller passes zeros for all but one.
	 */
	static inline final MaxSlots = 12;

	/** The most arguments a clone takes. */
	static inline final MaxArguments = 32;

	/** The most calls a parameter is passed on through: past that, or around a remaining cycle, the allocation stays. */
	static inline final MaxPassDepth = 4;

	/** The largest callee cloned, in instructions: a clone is a copy of all of it. */
	static inline final MaxInstructions = 600;

	/** What each function's body reads of its parameters, by version (`IrParameterReads`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final READS =
		new compiler.ir.reuse.IrContributionKey<IrParameterReads>("ir-parameter-reads",
		IrParameterReads.same, IrParameterReads.write, IrParameterReads.read);

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return make(program, context, false);

	/** `NO_GC_STAGE`'s factory. */
	public static function noGcStage(program:IrProgram, context:IrPipelineContext):IrFunctionPass
		return make(program, context, true);

	static function make(program:IrProgram, context:IrPipelineContext, noGcOnly:Bool):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var stats = HostEnv.variable("HAXEON_IR_ESCAPE_SROA_STATS");
		return new IrFreshArgumentClones(program.objects, objects, context.passScratch, context.stageMemos,
			stats != null && !stats.isEmpty() && stats != "0", noGcOnly);
	}

	/** The function `name` is a clone of, or null when it is no clone. */
	public static function originalName(name:String):Null<String> {
		if (!name.startsWith(PREFIX))
			return null;
		var rest = name.removePrefix(PREFIX), colon = rest.find(":");
		return colon == null ? null : rest.slice(rest.indexAfter(colon));
	}

	final objects:IrObjectTable;
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final statsEnabled:Bool;
	final noGcOnly:Bool;
	var names:Null<IrFunctionIndex> = null;

	/** The objects as the stage was given them, which its facts read (`factsUnchanged`). */
	final objectList:Array<IrObject>;

	/** The functions as the stage was given them (`prepare`). */
	var inputs:Null<Array<IrFunction>> = null;

	/** By function name, what its body reads (`localOf`); null for a function no clone may be made of. */
	final locals:Map<String, Null<LocalShape>> = [];

	/** By function name, what it reads through the calls it passes parameters on to (`shapeAt`). */
	final shapes:Map<String, ShapeMemo> = [];

	/** The clones the rewrites asked for, by name. */
	final wanted:Map<String, Bool> = [];

	/** By value of the function being planned: what it is to `planCalls` (`NONE`, `FRESH`, `PASSED`, `REJECTED`). */
	final allocationStates:Array<Int> = [];

	/** By allocation of the function being planned: the block that makes it. */
	final allocationHomes:Array<Int> = [];

	// Larger arrays must fit the same distinct-read budget across the caller and every callee together.
	final sparseReads:Map<Int, Array<Int>> = [];

	/** The calls `planCalls` planned, in row order, and the mask of the operands each takes apart. */
	final planRows:Array<Int> = [];

	final planMasks:Array<Int> = [];

	var redirectedCalls = 0;
	var redirectedFunctions = 0;

	/**
	 * Outside a session the calls are planned on the IR threads, each thread's by an instance of its own, which works out the shapes it
	 * asks for: a shape is a function of the bodies the stage was given alone. The instances no thread holds now, under `planners`.
	 */
	final idle:Array<IrFreshArgumentClones> = [];

	final planners = new std.thread.Mutex();

	public function new(objectList:Array<IrObject>, objects:IrObjectTable, scratch:IrPassScratch,
			memos:Null<IrStageMemos> = null, statsEnabled:Bool = false, noGcOnly:Bool = false) {
		this.objectList = objectList;
		this.objects = objects;
		this.scratch = scratch;
		this.memos = memos;
		this.statsEnabled = statsEnabled;
		this.noGcOnly = noGcOnly;
	}

	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.NewObject, IrOpcode.MakeEnum, IrOpcode.Call];

	override public function hasSummary():Bool
		return noGcOnly;

	override public function skipsEmptySummary():Bool
		return noGcOnly;

	override public function parallel():Bool
		return memos == null && !statsEnabled;

	override public function usesParallelIndex():Bool
		return true;

	override public function appendsOnly():Bool
		return true;

	override public function finishAppends():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return noGcOnly && fn.isNoGc() ? 1 : 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		this.names = names;
		inputs = functions;
	}

	/**
	 * Whether every fact is what the stage's last run read: the objects are the same, and each function given as another object
	 * than last run's body reads the same as before (`IrParameterReads`), which takes the changed functions alone. A function's shape
	 * is worked out from the bodies of the functions it passes parameters on to (`shapeAt`), so when no changed body reads
	 * otherwise no shape changed. A build that edits a function's body without changing what it reads of its parameters or what it
	 * passes them to so brings no fact up to date. The run asks with `summariesChanged` set only where it brings every fact anyway
	 * (this pass has no summaries): then this only records the objects.
	 */
	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool {
		var sameObjects = stage.sameObjects(objectList);
		var run = stage.lastRunState(null), last = run == null ? null : run.lastInput;

		var now = inputs;
		if (!sameObjects || summariesChanged || last == null || now == null)
			return false;
		if (last.length != now.length)
			return false;
		for (index in 0...now.length) {
			var before = last.at(index), after = now[index];
			if (before != after
				&& (before.name != after.name || !IrParameterReads.same(readsOf(before), readsOf(after))))
				return false;
		}
		return true;
	}

	override public function fact(kind:Int, key:String):Int {
		return switch kind {
			case SHAPE:
				var shape = shapeOf(key), known = memos;
				shape == null ? 0 : known == null ? 1 : known.stageFacts.intern(shapeText(shape));
			case OBJECT:
				IrBodyEscapeSroa.replaceableClass(key, objects) ? 1 : 2;
			case BODY:
				var fn = functionNamed(key), reads = fn == null ? IrParameterReads.NONE : readsOf(fn), known = memos;
				reads.arity < 0 ? 0 : known == null ? 1 : known.stageFacts.intern(reads.text());
			default:
				throw new InternalError('Unknown fact kind $kind of $STAGE');
		}
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (noGcOnly && summary == 0)
			return fn;
		if (!fn.mayContain(IrOpcode.Call) || (!fn.mayContain(IrOpcode.NewObject)
			&& !fn.mayContain(IrOpcode.MakeEnum) && !fn.mayContain(IrOpcode.ConstInt)))
			return fn;
		if (!parallel())
			return redirected(fn, reader, scratch.bodyBuilder, false);
		planners.acquire();
		var planner = idle.pop();
		planners.release();
		if (planner == null) {
			planner = new IrFreshArgumentClones(objectList, objects, scratch, null, false, noGcOnly);
			planner.names = names;
		}
		var made = planner.redirected(fn, reader, compiler.ir.IrBodyBuilder.worker(), true);
		planners.acquire();
		idle.push(planner);
		planners.release();
		return made;
	}

	/** `fn` with its calls that pass a fresh allocation to a function that only reads it going to clones, or `fn` when it has none. */
	function redirected(fn:IrFunction, reader:IrFactReader, builder:compiler.ir.IrBodyBuilder,
			copyOnEdit:Bool):IrFunction {
		var body = fn.encodedBody();
		if (planCalls(body, reader) == 0)
			return fn;
		// Parallel workers concurrently inspect other functions' bodies via `parameterReads`; thaw a copy rather than
		// mutating an unfrozen input body in place.
		var edited = copyOnEdit ? body.thaw(builder) : body.forEditing(builder);
		if (edited != body)
			planCalls(edited, reader);
		for (plan in 0...planRows.length)
			reader.request(CLONE, Void, cloneName(planMasks[plan], edited.symbol(planRows[plan]).name));
		if (statsEnabled) {
			redirectedCalls += planRows.length;
			redirectedFunctions++;
		}
		applyCalls(edited);
		return IrFunction.ofOwnedBody(edited);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (kind != CLONE || name == null)
			throw new InternalError('$STAGE asks only for the clones its calls go to');
		wanted.set(name, true);
	}

	/**
	 * The rewritten functions, then the clones the rewrites asked for, by name: with the clones those clones ask for in turn, for
	 * the calls they pass a parameter taken apart on to (`passOn`), until none asks for another.
	 */
	override public function finishAppended(rewritten:std.collections.ReadonlyArray<IrFunction>,
			run:Null<IrStageRun>):Array<IrFunction> {
		var published = new compiler.core.Symbol.SymbolMap<IrFunction>(), names:Array<String> = [];
		while (true) {
			var pending = [for (name in wanted.keys()) {
				var id = compiler.core.Symbol.SymbolTable.known(name);
				if (id.isNone() || !published.exists(id)) name;
			}];
			if (pending.length == 0)
				break;
			std.Comparison.sort(pending);
			for (name in pending) {
				published.set(compiler.core.Symbol.SymbolTable.intern(name), publish(name));
				names.push(name);
			}
		}
		if (statsEnabled) {
			var passing = 0;
			for (name in names) {
				var callee = originalName(name), shape = callee == null ? null : shapeOf(callee);
				if (shape != null && shape.passesOn(maskOf(name)))
					passing++;
			}
			ErrorStream.write('IR_FRESH_ARGUMENTS calls=$redirectedCalls functions=$redirectedFunctions clones=${names.length} passing=$passing\n');
		}
		if (names.length == 0)
			return [];
		std.Comparison.sort(names);
		var clones:Array<IrFunction> = [];
		for (name in names) {
			var id = compiler.core.Symbol.SymbolTable.known(name);
			var fn = id.isNone() ? null : published.get(id);
			if (fn != null)
				clones.push(fn);
		}
		return clones;
	}

	static inline function cloneName(mask:Int, callee:String):String
		return PREFIX + mask + ":" + callee;

	/** The mask of the clone `name` (`cloneName`). */
	static function maskOf(name:String):Int {
		var rest = name.removePrefix(PREFIX), colon = rest.find(":");
		return NumberText.parseIntPrefix(colon == null ? rest : rest.slice(rest.startIndex(), colon)) ?? 0;
	}

	/**
	 * The clone `name`, derived from its callee's version, and from the bodies of the functions whose clones it calls when it calls
	 * any (`BODY`). The object table decides only whether a parameter is in a shape at all; the slots of one that is come from the
	 * bodies of the function and of those it passes it on to. A call asks for a clone only of parameters in the shape it read
	 * (`SHAPE`), so the name's mask and the callee's body fix a clone that calls no clone, and its memo reads no fact: a fact read
	 * here is brought up to date, so worked out again, on every build. One that calls clones passes each the values its function and
	 * the functions it passes them on to read (`passOn`), so it reads what each of those bodies reads (`readPassedBodies`), which a
	 * build that changed none of them takes as it was.
	 */
	function publish(name:String):IrFunction {
		var callee = originalName(name), source = callee == null ? null : functionNamed(callee);
		if (callee == null || source == null)
			throw new InternalError('$STAGE asked for $name, whose callee is not in the program');
		final resolvedCallee = callee;
		final resolvedSource = source;
		var mask = maskOf(name);
		return IrFunctionStages.derived(STAGE, name, this, resolvedSource.version, memos, scratch.bodyBuilder,
			reader -> {
				var shape = shapeOf(resolvedCallee);
				if (shape == null)
					throw new InternalError('$STAGE asked for $name, but $resolvedCallee reads nothing a clone may take');
				if (shape.passesOn(mask))
					readPassedBodies(reader, shape, mask, []);
				IrFunction.ofOwnedBody(clone(resolvedSource.encodedBody(), name, mask, shape, reader));
			});
	}

	/**
	 * Reads the body fact (`BODY`) of each function `shape`'s function passes a parameter of `mask` on to, and of each function those
	 * pass it on to in turn: the bodies that fix the values the clones a clone calls take. `read` holds the functions read.
	 */
	function readPassedBodies(reader:IrFactReader, shape:ReadShape, mask:Int, read:Map<String, Bool>):Void {
		for (call in shape.local.calls) {
			var passed = 0;
			for (operand in 0...call.arity) {
				var parameter = call.parameters[operand];
				if (parameter >= 0 && mask & (1 << parameter) != 0 && shape.of(parameter) != null)
					passed |= 1 << operand;
			}
			if (passed == 0)
				continue;
			if (!read.exists(call.callee)) {
				read.set(call.callee, true);
				reader.read(BODY, call.callee);
			}
			var target = shapeAt(call.callee, shape.budget - 1);
			if (target != null)
				readPassedBodies(reader, target, passed, read);
		}
	}

	function functionNamed(name:String):Null<IrFunction> {
		var index = names;
		return index == null ? null : index.find(name);
	}

	// What a callee reads.

	/** What the function `name` reads of the parameters a clone may take apart; null when it has none or no clone may be made of it. */
	inline function shapeOf(name:String):Null<ReadShape>
		return shapeAt(name, MaxPassDepth);

	/**
	 * What the function `name` reads of the parameters a clone may take apart when a parameter may be passed on through at most
	 * `budget` calls: those its body only reads or passes on (`localOf`) whose every call passes it to a parameter its callee reads
	 * within `budget - 1`, with what the body reads of each and what those callees read. A parameter read through more calls,
	 * or around a remaining cycle, is left out, whatever the order the shapes are asked for in: each is a function of the bodies alone. One
	 * left out at a budget is left out at every smaller one, and one in at a budget has the same slots at every larger one.
	 */
	function shapeAt(name:String, budget:Int):Null<ReadShape> {
		var local = localOf(name);
		if (local == null)
			return null;
		if (local.calls.length == 0)
			budget = 0;
		var memo = shapes.get(name);
		if (memo == null)
			shapes.set(name, memo = new ShapeMemo());
		if (memo.known & (1 << budget) != 0)
			return memo.shapes[budget];
		var shape = passedShape(local, budget);
		if (memo.shapes.length <= budget)
			memo.shapes.resize(budget + 1);
		memo.shapes[budget] = shape;
		memo.known |= 1 << budget;
		return shape;
	}

	/** `shapeAt`'s shape of the function whose body reads `local`, at `budget`. */
	function passedShape(local:LocalShape, budget:Int):Null<ReadShape> {
		var parameters:Array<ReadSlots> = [];
		for (own in local.parameters) {
			var slots = own.copy();
			if (passesThrough(local, slots, budget) && slots.keys.length <= MaxSlots) {
				sortSlots(slots);
				parameters.push(slots);
			}
		}
		return parameters.length == 0 ? null : new ReadShape(local, budget, parameters);
	}

	/**
	 * `shape` as text, the value of its fact (`SHAPE`): names and type keys only, so it is the same in every process. It is what a
	 * call of the function reads to go to a clone: the parameters a clone may take apart, and the values it takes of each.
	 */
	static function shapeText(shape:ReadShape):String {
		var text = new StringBuilder();
		text.append('${shape.arity}');
		for (slots in shape.parameters)
			addSlotsText(text, slots);
		return text.toString();
	}

	/**
	 * Adds to `slots`, which a body reads of its parameter, what each call it passes the parameter to reads of it (`local.calls`);
	 * false when a call passes it to a callee that does not only read it within `budget - 1` further calls, reads it as another
	 * kind or type, or reads a field its class does not have, or when the callee's clone could take more than `MaxArguments`
	 * (`cloneWidth`).
	 */
	function passesThrough(local:LocalShape, slots:ReadSlots, budget:Int):Bool {
		for (call in local.calls) {
			var checked = false;
			for (operand in 0...call.arity) {
				if (call.parameters[operand] != slots.parameter)
					continue;
				if (budget == 0 || operand >= IrArgEscapeSummary.MAX_ARGUMENTS)
					return false;
				var taken = passedTo(call, operand, budget - 1);
				if (taken == null || !takeOn(slots, taken) || (!checked && cloneWidth(call, budget - 1) > MaxArguments))
					return false;
				checked = true;
				slots.passesOn = true;
			}
		}
		return true;
	}

	/**
	 * The most arguments the clone `call` goes to in a clone of its caller can take: the callee's own, and for each operand that
	 * passes on a parameter the caller's clone may take apart, the values its callee reads of it within `budget` calls, or
	 * `MaxSlots` and a tag when it may read it within a larger one. That bounds every clone a clone of the caller calls, and a
	 * larger budget never makes it larger, so a parameter a shape takes at a budget it takes at every larger one. An operand whose
	 * callee's body does not only read or pass on its parameter is never taken apart (`localOf`), so it adds nothing.
	 */
	function cloneWidth(call:PassedCall, budget:Int):Int {
		var width = call.arity, callee = localOf(call.callee);
		if (callee == null || callee.arity != call.arity)
			return width;
		for (operand in 0...call.arity)
			if (call.parameters[operand] >= 0 && callee.has(operand)) {
				var taken = passedTo(call, operand, budget);
				width += taken == null ? MaxSlots : taken.width() - 1;
			}
		return width;
	}

	/** What the callee of `call` reads of its parameter `operand`, through at most `budget` calls; null when it does not only read it. */
	function passedTo(call:PassedCall, operand:Int, budget:Int):Null<ReadSlots> {
		var shape = shapeAt(call.callee, budget);
		return shape == null || shape.arity != call.arity ? null : shape.of(operand);
	}

	/** Adds what `taken` reads of the parameter passed on to `slots`; false when it reads the value as another kind or type. */
	function takeOn(slots:ReadSlots, taken:ReadSlots):Bool {
		if (taken.isEnum != slots.isEnum || taken.isArray != slots.isArray
			|| ((slots.isEnum || slots.isArray) && taken.typeId != slots.typeId))
			return false;
		if (taken.tagType >= 0) {
			if (slots.tagType >= 0 && slots.tagType != taken.tagType)
				return false;
			slots.tagType = taken.tagType;
		}
		// A callee whose parameter has the parameter's own class read only fields the class has.
		var className = slots.isEnum || taken.typeId == slots.typeId ? null : switch IrTypeIds.type(slots.typeId) {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: return false;
		}
		for (slot in 0...taken.keys.length) {
			if (className != null && !hasField(className, IrSymbol.at(taken.keys[slot]).name))
				return false;
			if (!addSlot(slots, taken.keys[slot], taken.fields[slot], taken.types[slot]))
				return false;
		}
		return true;
	}

	/** What the function `name`'s body reads of the parameters a clone may take apart (`localShape`), worked out once a run. */
	function localOf(name:String):Null<LocalShape> {
		if (locals.exists(name))
			return locals.get(name);
		var fn = functionNamed(name), local = fn == null ? null : localShape(name, readsOf(fn));
		locals.set(name, local);
		return local;
	}

	/** What `fn`'s body reads of its parameters (`parameterReads`): in a session the record its version keeps (`READS`). */
	function readsOf(fn:IrFunction):IrParameterReads {
		var session = memos;
		return session == null || fn.version == 0 ? parameterReads(fn) : READS.of(session).made(fn, parameterReads);
	}

	/**
	 * What a function whose body reads `reads` reads of the parameters a clone may take apart itself, and the calls it passes them to.
	 * A parameter is left out when its class is not one escape SRoA takes apart, a value read of it has a type escape SRoA does not
	 * keep as a scalar (`IrBodyEscapeSroa.supportedFieldType`), or a field its class does not have, or when it reads more than
	 * `MaxSlots` values.
	 */
	function localShape(name:String, reads:IrParameterReads):Null<LocalShape> {
		var parameters:Array<ReadSlots> = [], entry = 0;
		while (entry < reads.parameters.length) {
			var slots = ownSlots(reads, entry);
			if (slots != null)
				parameters.push(slots);
			entry += IrParameterReads.STRIDE;
		}
		if (parameters.length == 0)
			return null;
		var calls:Array<PassedCall> = [], at = 0;
		for (callee in reads.callees) {
			var count = reads.operands[at++], operands:Null<Array<Int>> = null;
			for (operand in 0...count) {
				var parameter = reads.operands[at + operand];
				for (slots in parameters)
					if (slots.parameter == parameter) {
						if (operands == null)
							operands = [for (_ in 0...count) -1];
						operands[operand] = parameter;
						break;
					}
			}
			at += count;
			if (operands != null
				&& !(callee == name && count == reads.arity && forwardsUnchanged(parameters, operands)))
				calls.push(new PassedCall(callee, operands));
		}
		return new LocalShape(reads.arity, parameters, calls);
	}

	/**
	 * A self-call that passes each candidate exactly once in its original position needs the same slots for
	 * every clone mask. Its reads are already in this body, including reads through other callees. Omit just
	 * this dependency from the analysis. `passOn` still emits the call, targeting the same clone.
	 */
	static function forwardsUnchanged(parameters:Array<ReadSlots>, operands:Array<Int>):Bool {
		for (slots in parameters)
			if (operands[slots.parameter] != slots.parameter)
				return false;
		for (index in 0...operands.length)
			if (operands[index] >= 0 && operands[index] != index)
				return false;
		return true;
	}

	/** The slots of the parameter at `entry` of `reads` (`localShape`), or null when a clone may not take it apart. */
	function ownSlots(reads:IrParameterReads, entry:Int):Null<ReadSlots> {
		var typeId = reads.parameters[entry + 1], className:Null<String> = null, isEnum = false;
		switch IrTypeIds.type(typeId) {
			case Obj(nameSym): var name = nameSym.name();
				var declared = objects.get(name);
				if (declared == null || declared.isValue)
					return null;
				className = name;
			case Enum(_):
				isEnum = true;
			case Array(element):
				// A dynamic or nullable view can require a storage conversion at the original read.
				if (IrTypeTools.isDynamic(element) || !IrBodyEscapeSroa.supportedFieldType(element, objects))
					return null;
			default:
				return null;
		}
		var first = reads.parameters[entry + 3], count = reads.parameters[entry + 4];
		if (count > MaxSlots)
			return null;
		var slots = new ReadSlots(reads.parameters[entry], isEnum, typeId);
		slots.tagType = reads.parameters[entry + 2];
		for (read in first...first + count) {
			var at = read * 3, key = reads.reads[at], type = reads.reads[at + 2];
			if (!IrBodyEscapeSroa.supportedFieldType(IrTypeIds.type(type), objects)
				|| (className != null && !hasField(className, IrSymbol.at(key).name)))
				return null;
			slots.keys.push(key);
			slots.fields.push(reads.reads[at + 1]);
			slots.types.push(type);
		}
		sortSlots(slots);
		return slots;
	}

	/**
	 * What `fn`'s body reads of the object, enum and array parameters it only reads or passes on (`IrArgEscapeSummary.readOrPassArgMask`),
	 * and the calls it passes them to (`IrParameterReads`), when it is small enough to copy and its signature is an ordinary one.
	 * A parameter is left out when the body reads it as a value of another kind, or one of its values as two types.
	 */
	static function parameterReads(fn:IrFunction):IrParameterReads {
		if (fn.kind.match(FreshArguments(_)))
			return IrParameterReads.NONE;
		for (argument in fn.arguments)
			if (IrHlFrameStorage.isArea(argument.type) || IrValueLaneReference.isCarrier(argument.type))
				return IrParameterReads.NONE;
		var body = fn.encodedBody(), mask = IrArgEscapeSummary.readOrPassArgMask(body);
		if (mask == 0 || body.instructionCount() > MaxInstructions)
			return IrParameterReads.NONE;
		var reads = new IrParameterReads(body.argumentCount());
		for (index in 0...body.argumentCount())
			if (mask & (1 << index) != 0)
				readParameter(body, index, reads);
		if (reads.parameters.length == 0)
			return IrParameterReads.NONE;
		readCalls(body, reads);
		return reads;
	}

	/** Adds what `body` reads itself of its parameter `index` to `reads`, unless it reads it as another kind or a value as two types. */
	static function readParameter(body:IrBody, index:Int, reads:IrParameterReads):Void {
		var parameter = body.argument(index), isEnum = false, isArray = false;
		switch body.valueType(parameter) {
			case Obj(_):
			case Enum(_):
				isEnum = true;
			case Array(_):
				isArray = true;
			default:
				return;
		}
		var first = Math.trunc(reads.reads.length / 3), tag = -1;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (isArray && (opcode == IrOpcode.Upcast || opcode == IrOpcode.ExactCast)
					&& IrArgEscapeSummary.rootOf(body, body.operand(row, 0)) == parameter) {
					reads.reads.truncate(first * 3);
					return;
				}
				if ((opcode == IrOpcode.FieldGet || opcode == IrOpcode.EnumIndex || opcode == IrOpcode.EnumField
					|| opcode == IrOpcode.ArrayGet || opcode == IrOpcode.ArraySize)
					&& IrArgEscapeSummary.rootOf(body, body.operand(row, 0)) == parameter) {
					var type = body.valueTypeId(body.output(row)), kept = switch opcode {
						case IrOpcode.EnumIndex if (isEnum):
							var same = tag < 0 || tag == type;
							tag = type;
							same;
						case IrOpcode.ArraySize if (isArray): addRead(reads, first, -1, 0, type);
						case IrOpcode.ArrayGet if (isArray):
							addRead(reads, first, IrArgEscapeSummary.constantIndex(body, row), 0, type);
						case IrOpcode.FieldGet if (!isEnum && !isArray): addRead(reads, first, body.aux(row), 0, type);
						case IrOpcode.EnumField if (isEnum): addRead(reads, first, body.auxInt(row, 0),
							body.auxInt(row, 1),
							type);
						default: false;
					}
					if (!kept) {
						reads.reads.truncate(first * 3);
						return;
					}
				}
				row = body.nextRow(row);
			}
		}
		for (value in [index, body.valueTypeId(parameter), tag, first, Math.trunc(reads.reads.length / 3) - first])
			reads.parameters.push(value);
	}

	/** Adds the read of `key` and `field` as `type` to the reads of `reads` from `first`; false when it is read as another type too. */
	static function addRead(reads:IrParameterReads, first:Int, key:Int, field:Int, type:Int):Bool {
		var at = first * 3;
		while (at < reads.reads.length) {
			if (reads.reads[at] == key && reads.reads[at + 1] == field)
				return reads.reads[at + 2] == type;
			at += 3;
		}
		reads.reads.push(key);
		reads.reads.push(field);
		reads.reads.push(type);
		return true;
	}

	/** Adds to `reads` the direct calls of `body` that pass on one of its parameters, in row order. */
	static function readCalls(body:IrBody, reads:IrParameterReads):Void {
		var receiverCheck = IrReceiverCheck.symbol();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (IrArgEscapeSummary.passesOn(body, row, opcode, receiverCheck)) {
					var count = body.operandCount(row), start = reads.operands.length, passes = false;
					reads.operands.push(count);
					for (index in 0...count) {
						var root = IrArgEscapeSummary.rootOf(body, body.operand(row, index)), parameter = -1, entry = 0;
						while (entry < reads.parameters.length) {
							if (body.argument(reads.parameters[entry]) == root) {
								parameter = reads.parameters[entry];
								passes = true;
								break;
							}
							entry += IrParameterReads.STRIDE;
						}
						reads.operands.push(parameter);
					}
					if (passes)
						reads.callees.push(body.symbol(row).name);
					else
						reads.operands.truncate(start);
				}
				row = body.nextRow(row);
			}
		}
	}

	/** Adds `slots` to a shape's text: its parameter, kind, tag and slots, by names and type keys. */
	static function addSlotsText(text:StringBuilder, slots:ReadSlots):Void {
		text.append("|");
		text.append('${slots.parameter}');
		if (slots.isEnum || slots.isArray) {
			text.append(slots.isArray ? ":a=" : ":e=");
			text.append(TypeKey.of(IrTypeIds.type(slots.typeId)).toString());
			if (slots.tagType >= 0) {
				text.append(":tag=");
				text.append(TypeKey.of(IrTypeIds.type(slots.tagType)).toString());
			}
		} else
			text.append(":o");
		for (slot in 0...slots.keys.length) {
			text.append(",");
			if (slots.isEnum || slots.isArray) {
				text.append('${slots.keys[slot]}');
				text.append(".");
				text.append('${slots.fields[slot]}');
			} else
				text.append(IrSymbol.at(slots.keys[slot]).name);
			text.append("=");
			text.append(TypeKey.of(IrTypeIds.type(slots.types[slot])).toString());
		}
	}

	/** Adds the slot of `key` and `field` read as `type` to `slots`; false when it is read as another type too or `type` is not kept as a scalar. */
	function addSlot(slots:ReadSlots, key:Int, field:Int, type:Int):Bool {
		var known = slots.slot(key, field);
		if (known >= 0)
			return slots.types[known] == type;
		if (!IrBodyEscapeSroa.supportedFieldType(IrTypeIds.type(type), objects))
			return false;
		slots.keys.push(key);
		slots.fields.push(field);
		slots.types.push(type);
		return true;
	}

	/** Orders `slots` by field name (an object's) or by constructor and payload index (an enum's), the same in every process. */
	static function sortSlots(slots:ReadSlots):Void {
		var order = [for (index in 0...slots.keys.length) index];
		if (slots.isArray)
			order.sort((a, b) -> std.Comparison.compare(slots.keys[a], slots.keys[b]));
		else if (slots.isEnum)
			order.sort((a, b) -> slots.keys[a] != slots.keys[b]
				? slots.keys[a] - slots.keys[b] : slots.fields[a] - slots.fields[b]);
		else
			order.sort((a, b) -> std.Comparison.compare(IrSymbol.at(slots.keys[a]).name,
				IrSymbol.at(slots.keys[b]).name));
		var keys = [for (index in order) slots.keys[index]],
			fields = [for (index in order) slots.fields[index]],
			types = [for (index in order) slots.types[index]];
		for (index in 0...order.length) {
			slots.keys[index] = keys[index];
			slots.fields[index] = fields[index];
			slots.types[index] = types[index];
		}
	}

	/** Whether class `name` or one of its bases declares a field `field`. */
	function hasField(name:String, field:String):Bool {
		var current = objects.get(name), depth = 0;
		while (current != null && depth++ < 64) {
			for (declared in current.fields)
				if (declared.name == field)
					return true;
			var base = current.base;
			current = base == null ? null : objects.get(base);
		}
		return false;
	}

	// Callers.

	function rejectUse(body:IrBody, root:Int, block:Int):Int {
		var home = allocationHomes[root];
		return (home != block && !body.mayContain(IrOpcode.BeginTry)
			&& body.opcode(body.definingRow(IrValueId.of(root))) == IrOpcode.NewObject
			&& body.opcode(body.terminatorRow(home)) == IrOpcode.Branch) ? HOME_ONLY : REJECTED;
	}

	inline function eligible(root:Int, block:Int):Bool
		return allocationStates[root] == PASSED || (allocationStates[root] == HOME_ONLY
			&& allocationHomes[root] == block);

	/** Records the fact in a session; outside one nothing asks for it, and the reader would work it out on the stage's own instance. */
	inline function note(reader:IrFactReader, kind:Int, key:String):Void
		if (memos != null)
			reader.read(kind, key);

	/**
	 * Plan direct calls whose arguments can be replaced by the fields the callee reads.
	 * First check local uses, then object layouts and callee facts. A rejection outside the
	 * allocating block can narrow eligibility to that block, never widen it. Build the final
	 * masks only after checking every call, independent of block order.
	 */
	function planCalls(body:IrBody, reader:IrFactReader):Int {
		var limit = body.valueLimit(), allocations = 0;
		sparseReads.clear();
		var states = IrPassScratch.filledInts(allocationStates, limit, NONE), homes = allocationHomes;
		if (homes.length < limit)
			homes.resize(limit);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), output:Int = body.output(row);
				if (output >= 0 && (opcode == IrOpcode.NewObject || opcode == IrOpcode.MakeEnum
					|| (opcode == IrOpcode.Call && body.symbol(row).hasFlag(IrSymbol.FLAG_ALLOCATES_ARRAY)
					&& IrArgEscapeSummary.freshAllocation(body, IrValueId.of(output),
					IrBodyEscapeSroa.MAX_SAFE_LENGTH).exists()))) {
					if (opcode == IrOpcode.Call && arrayLength(body, row) > IrEscapeSroa.MAX_ARRAY_LEN)
						sparseReads.set(output, []);
					states[output] = FRESH;
					homes[output] = block;
					allocations++;
				}
				row = body.nextRow(row);
			}
		}
		if (allocations == 0)
			return 0;
		// A direct call marks an allocation passed. Other escapes restrict where it can be specialized.
		var receiverCheck = IrReceiverCheck.symbol(), handlers = body.mayContain(IrOpcode.BeginTry), passed = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), count = body.operandCount(row);
				for (index in 0...count) {
					var root:Int = IrArgEscapeSummary.rootOf(body, body.operand(row, index));
					if (root < 0 || root >= limit || states[root] == NONE || states[root] == REJECTED)
						continue;
					var def = body.definingRow(IrValueId.of(root)), isEnum = body.opcode(def) == IrOpcode.MakeEnum;
					if (body.opcode(def) == IrOpcode.Call && (opcode == IrOpcode.Upcast || opcode == IrOpcode.ExactCast
						|| ((opcode == IrOpcode.ArrayGet || opcode == IrOpcode.ArraySet)
						&& !localAccessFits(body, row, root, def))))
						states[root] = REJECTED;
					else if (handlers && !isEnum && homes[root] != block)
						states[root] = REJECTED;
					else if (opcode == IrOpcode.Call && body.aux(row) != receiverCheck) {
						if (states[root] == FRESH)
							states[root] = PASSED;
						if (eligible(root, block))
							passed++;
					} else if (IrArgEscapeSummary.escapes(body, row, opcode, index, count, receiverCheck)
						|| (isEnum && opcode == IrOpcode.EnumField && body.auxInt(row, 0) != body.auxInt(def, 1)))
						states[root] = rejectUse(body, root, block);
				}
				row = body.nextRow(row);
			}
		}
		if (passed == 0)
			return 0;
		// What escape SRoA needs of the allocation, and of each call that passes it.
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var output:Int = body.output(row);
				if (body.opcode(row) == IrOpcode.NewObject && output >= 0 && eligible(output, block)) {
					switch body.valueType(IrValueId.of(output)) {
						case Obj(nameSym): var name = nameSym.name();
							note(reader, OBJECT, name);
							if (!IrBodyEscapeSroa.replaceableClass(name, objects))
								states[output] = REJECTED;
						default:
							states[output] = REJECTED;
					}
				}
				row = body.nextRow(row);
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && body.aux(row) != receiverCheck)
					checkCall(body, block, row, reader, states);
				row = body.nextRow(row);
			}
		}
		var plans = 0;
		planRows.truncate(0);
		planMasks.truncate(0);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call && body.aux(row) != receiverCheck) {
					var mask = 0;
					for (index in 0...body.operandCount(row)) {
						var root:Int = IrArgEscapeSummary.rootOf(body, body.operand(row, index));
						if (root >= 0 && root < limit && eligible(root, block))
							mask |= 1 << index;
					}
					if (mask != 0) {
						planRows.push(row);
						planMasks.push(mask);
						plans++;
					}
				}
				row = body.nextRow(row);
			}
		}
		return plans;
	}

	/**
	 * Rejects each allocation (`states`) the call at `row` of `body` passes that its callee does not only read, or reads as another
	 * kind (an enum for an object), or past `IrArgEscapeSummary.MAX_ARGUMENTS`, or past `MaxArguments` arguments of the clone, in
	 * operand order.
	 */
	function checkCall(body:IrBody, block:Int, row:Int, reader:IrFactReader, states:Array<Int>):Void {
		var shape:Null<ReadShape> = null,
			read = false,
			count = body.operandCount(row),
			limit = states.length,
			width = count;
		for (index in 0...count) {
			var root:Int = IrArgEscapeSummary.rootOf(body, body.operand(row, index));
			if (root < 0 || root >= limit || !eligible(root, block))
				continue;
			if (!read) {
				var callee = body.symbol(row).name;
				note(reader, SHAPE, callee);
				shape = shapeOf(callee);
				read = true;
			}
			var slots = (shape == null || shape.arity != count
				|| index >= IrArgEscapeSummary.MAX_ARGUMENTS) ? null : shape.of(index);
			if (slots == null
				|| slots.isEnum != (body.opcode(body.definingRow(IrValueId.of(root))) == IrOpcode.MakeEnum)
				|| !arrayReadsFit(body, IrValueId.of(root), slots)
				|| width + slots.width() - 1 > MaxArguments)
				states[root] = rejectUse(body, root, block);
			else
				width += slots.width() - 1;
		}
	}

	// The allocation scan admitted only calls with a constant length.
	static inline function arrayLength(body:IrBody, def:Int):Int
		return body.aux(body.definingRow(body.resolve(body.operand(def, 0))));

	function localAccessFits(body:IrBody, row:Int, root:Int, def:Int):Bool {
		var index = IrArgEscapeSummary.constantIndex(body, row);
		if (index < 0 || index >= arrayLength(body, def))
			return false;
		var reads = sparseReads.get(root);
		return reads == null || body.opcode(row) == IrOpcode.ArraySet || IrBodyEscapeSroa.trackRead(reads, index);
	}

	// Moving a conditional read before the call must never introduce a bounds exception.
	// Only fresh constant-length arrays get here. All calls using one must be read-only.
	function arrayReadsFit(body:IrBody, root:IrValueId, slots:ReadSlots):Bool {
		var def = body.definingRow(root);
		if (body.opcode(def) != IrOpcode.Call)
			return !slots.isArray;
		if (!slots.isArray || body.valueTypeId(root) != slots.typeId)
			return false;
		var length = arrayLength(body, def), reads = sparseReads.get(root);
		for (index in slots.keys)
			if (index >= length || (index >= 0 && reads != null && !IrBodyEscapeSroa.trackRead(reads, index)))
				return false;
		return true;
	}

	/** Replaces each planned call of `body` (`planRows`) by a call of its clone, reading what the clone takes of each allocation just before it. */
	function applyCalls(body:IrBody):Void {
		var plan = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0 && plan < planRows.length) {
				var next = body.nextRow(row);
				if (row == planRows[plan])
					redirect(body, block, row, next, planMasks[plan++]);
				row = next;
			}
		}
	}

	function redirect(body:IrBody, block:Int, row:Int, next:Int, mask:Int):Void {
		var callee = body.symbol(row).name, shape = shapeOf(callee);
		if (shape == null)
			throw new InternalError('$STAGE planned a call of $callee, which reads nothing a clone may take');
		var where = body.position(row), output = body.output(row), operands:Array<IrValueId> = [];
		inline function emit(made:Int):Void
			body.linkBefore(block, next, made);
		for (index in 0...body.operandCount(row)) {
			var value = body.operand(row, index);
			var slots = mask & (1 << index) != 0 ? shape.of(index) : null;
			if (slots == null) {
				operands.push(value);
				continue;
			}
			if (slots.isArray) {
				for (slot in 0...slots.keys.length) {
					var key = slots.keys[slot];
					var read = body.newValue("$element", slots.types[slot]);
					var offset = IrValueId.of(-1);
					if (key >= 0) {
						offset = body.newValue("$index", body.typeId(I32));
						body.beginRow();
						emit(body.endRow(IrOpcode.ConstInt, offset, key, where));
					}
					body.beginRow();
					body.pushOperand(value);
					if (key >= 0)
						body.pushOperand(offset);
					emit(body.endRow(key < 0 ? IrOpcode.ArraySize : IrOpcode.ArrayGet, read, 0, where));
					operands.push(read);
				}
				continue;
			}
			if (!slots.isEnum) {
				for (slot in 0...slots.keys.length) {
					var read = body.newValue(IrSymbol.at(slots.keys[slot]).name, slots.types[slot]);
					body.beginRow();
					body.pushOperand(value);
					emit(body.endRow(IrOpcode.FieldGet, read, slots.keys[slot], where));
					operands.push(read);
				}
				continue;
			}
			var made = body.definingRow(IrArgEscapeSummary.rootOf(body, value)), constructor = body.auxInt(made, 1);
			if (slots.tagType >= 0) {
				var tag = body.newValue("$tag", slots.tagType);
				body.beginRow();
				emit(body.endRow(IrOpcode.ConstInt, tag, constructor, where));
				operands.push(tag);
			}
			for (slot in 0...slots.keys.length) {
				var read = body.newValue("$payload", slots.types[slot]);
				if (slots.keys[slot] == constructor) {
					body.beginRow();
					body.pushOperand(value);
					var start = body.pushInt(constructor);
					body.pushInt(slots.fields[slot]);
					emit(body.endRow(IrOpcode.EnumField, read, start, where));
				} else
					emit(IrStoreNormalization.zeroRow(body, read, IrTypeIds.type(slots.types[slot]), where));
				operands.push(read);
			}
		}
		body.removeRow(block, row);
		body.beginRow();
		for (operand in operands)
			body.pushOperand(operand);
		emit(body.endRow(IrOpcode.Call, output, IrSymbol.of(cloneName(mask, callee)).id, where));
	}

	// Clones.

	static function slotValue(slotValues:Map<Int, Array<Int>>, parameter:Int, slot:Int):Int {
		var values = slotValues.get(parameter);
		return values == null || slot < 0 || slot >= values.length ? -1 : values[slot];
	}

	/**
	 * The clone `name` of `source`, whose shape is `shape`: each parameter of `mask` becomes the values `shape` says it reads, each
	 * read of it the argument for that value, each comparison of it with null false; its receiver checks and casts go, and each
	 * call that passes it on becomes a call of the callee's clone (`passOn`), which `reader` asks for.
	 */
	function clone(source:IrBody, name:String, mask:Int, shape:ReadShape, reader:IrFactReader):IrBody {
		var builder = scratch.bodyBuilder, next = source.valueLimit();
		builder.startFrom(source);
		builder.clearArguments();
		// By source value: the clone's value a read of a taken parameter becomes; -2 for a row the clone drops.
		var substitution = IrPassScratch.filledInts([], next, -1),
			taken:Map<Int, ReadSlots> = [],
			slotValues:Map<Int, Array<Int>> = [],
			tags:Map<Int, Int> = [];
		for (index in 0...source.argumentCount()) {
			var argument = source.argument(index), slots = mask & (1 << index) != 0 ? shape.of(index) : null;
			if (slots == null) {
				builder.addArgument(argument);
				continue;
			}
			taken.set(argument, slots);
			var base = source.valueName(argument);
			if (slots.tagType >= 0) {
				var tag = IrValueId.of(next++);
				builder.defineValue(tag, base + ".$tag", slots.tagType);
				builder.addArgument(tag);
				tags.set(argument, tag);
			}
			var values = [];
			for (slot in 0...slots.keys.length) {
				var value = IrValueId.of(next++);
				builder.defineValue(value, base + "."
					+ ((slots.isEnum
					|| slots.isArray) ? slots.keys[slot] + "." + slots.fields[slot] : IrSymbol.at(slots.keys[slot])
					.name), slots.types[slot]);
				builder.addArgument(value);
				values.push((value:Int));
			}
			slotValues.set(argument, values);
		}
		// The rows that read a taken parameter, decided before any is copied: a phi may read a value defined later in block order.
		var dropped:Map<Int, Bool> = [],
			falses:Map<Int, Bool> = [],
			passes:Map<Int, Bool> = [],
			receiverCheck = IrReceiverCheck.symbol();
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				var opcode = source.opcode(row);
				if (IrArgEscapeSummary.passesOn(source, row, opcode, receiverCheck)) {
					for (index in 0...source.operandCount(row))
						if (taken.exists(IrArgEscapeSummary.rootOf(source, source.operand(row, index))))
							passes.set(row, true);
					row = source.nextRow(row);
					continue;
				}
				for (index in 0...source.operandCount(row)) {
					var root:Int = IrArgEscapeSummary.rootOf(source, source.operand(row, index));
					var slots = taken.get(root);
					if (slots == null)
						continue;
					var output = source.output(row), read = switch opcode {
						case IrOpcode.ArraySize: slotValue(slotValues, root, slots.slot(-1, 0));
						case IrOpcode.ArrayGet: slotValue(slotValues, root,
							slots.slot(IrArgEscapeSummary.constantIndex(source, row), 0));
						case IrOpcode.FieldGet: slotValue(slotValues, root, slots.slot(source.aux(row), 0));
						case IrOpcode.EnumField: slotValue(slotValues, root,
							slots.slot(source.auxInt(row, 0), source.auxInt(row, 1)));
						case IrOpcode.EnumIndex: tags.get(root) ?? -1;
						case IrOpcode.Equal, IrOpcode.Upcast, IrOpcode.ExactCast: 0;
						case IrOpcode.Call if (source.aux(row) == receiverCheck): 0;
						default: -1;
					}
					if (read < 0)
						throw new InternalError('$STAGE: ${source.name} uses parameter $root in a ${opcode.name()} row its shape lacks');
					switch opcode {
						case IrOpcode.Equal:
							falses.set(row, true);
						case IrOpcode.FieldGet, IrOpcode.EnumField, IrOpcode.EnumIndex, IrOpcode.ArrayGet,
							IrOpcode.ArraySize:
							substitution[output] = read;
							dropped.set(row, true);
						default:
							dropped.set(row, true);
					}
				}
				row = source.nextRow(row);
			}
		}
		for (block in 0...source.blockCount()) {
			builder.beginBlock(source.blockId(block));
			var row = source.firstRow(block);
			while (row >= 0) {
				if (falses.exists(row))
					builder.row(IrOpcode.ConstBool, source.output(row), 0, source.position(row));
				else if (passes.exists(row))
					passOn(source, row, substitution, taken, slotValues, tags, reader);
				else if (!dropped.exists(row))
					builder.copyRow(source, row, substitution);
				row = source.nextRow(row);
			}
		}
		for (index in 0...source.bindingCount()) {
			var value:Int = source.bindingValue(index);
			if (taken.exists(IrArgEscapeSummary.rootOf(source, IrValueId.of(value))))
				continue;
			var replaced = value < substitution.length && substitution[value] >= 0 ? substitution[value] : value;
			builder.copyBinding(source, index, IrValueId.of(replaced));
		}
		return builder.finishAs(name, FreshArguments(source.name), source.result, false, Reachable,
			source.nonNullMask & IrBody.NO_GC);
	}

	/**
	 * Copies the call at `row` of `source`, which passes on a parameter the clone takes apart (`taken`), as a call of its callee's
	 * clone of the operands that are such parameters: each passes the values that clone takes of it, of the ones the clone being
	 * made takes (`slotValues`, `tags`), which hold all of them (`passesThrough`). `reader` asks for the callee's clone.
	 */
	function passOn(source:IrBody, row:Int, substitution:Array<Int>, taken:Map<Int, ReadSlots>,
			slotValues:Map<Int, Array<Int>>, tags:Map<Int, Int>, reader:IrFactReader):Void {
		var builder = scratch.bodyBuilder, callee = source.symbol(row).name, target = shapeOf(callee), mask = 0;
		for (index in 0...source.operandCount(row)) {
			var value:Int = source.operand(row, index),
				root:Int = IrArgEscapeSummary.rootOf(source, IrValueId.of(value)),
				slots = taken.get(root);
			if (slots == null) {
				builder.operandId(IrValueId.of((value < substitution.length
					&& substitution[value] >= 0) ? substitution[value] : value));
				continue;
			}
			var into = target == null ? null : target.of(index);
			if (into == null)
				throw new InternalError('$STAGE: ${source.name} passes a parameter it takes apart to $callee, which does not only read it');
			mask |= 1 << index;
			if (into.tagType >= 0)
				builder.operandId(IrValueId.of(tags.get(root) ?? -1));
			for (slot in 0...into.keys.length) {
				var passed = slotValue(slotValues, root, slots.slot(into.keys[slot], into.fields[slot]));
				if (passed < 0)
					throw new InternalError('$STAGE: ${source.name} takes no value $callee reads of a parameter it passes on');
				builder.operandId(IrValueId.of(passed));
			}
		}
		var clone = cloneName(mask, callee);
		reader.request(CLONE, Void, clone);
		builder.row(IrOpcode.Call, source.output(row), builder.symbolId(clone), source.position(row));
	}
}
