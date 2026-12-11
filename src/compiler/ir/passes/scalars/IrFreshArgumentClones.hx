package compiler.ir.passes.scalars;

import compiler.core.InternalError;
import compiler.ir.analysis.IrArgEscapeSummary;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrValueId;
import compiler.ir.model.TypeKey;
import compiler.ir.names.IrReceiverCheck;
import compiler.ir.passes.scalars.IrEscapeSroa.IrBodyEscapeSroa;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.pipeline.IrPipelineContext;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;

/**
 * What a function reads of one of its parameters that it only reads (`IrArgEscapeSummary.readOnlyArgMask`): the fields of an
 * object, or the tag and the payload fields of an enum, in the order a clone takes them (`IrFreshArgumentClones`).
 */
private class ReadSlots {
	/** The parameter's index. */
	public final parameter:Int;

	public final isEnum:Bool;

	/** The type id of the enum's tag when the function reads it, else -1 (always -1 for an object). */
	public var tagType = -1;

	/** Per slot: the field's symbol for an object; the constructor for an enum. */
	public final keys:Array<Int> = [];

	/** Per slot of an enum: the payload field's index (0 for an object). */
	public final fields:Array<Int> = [];

	/** Per slot: the type id of the value read. */
	public final types:Array<Int> = [];

	public function new(parameter:Int, isEnum:Bool) {
		this.parameter = parameter;
		this.isEnum = isEnum;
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
}

/** What a function reads of each parameter a clone may take apart (`IrFreshArgumentClones.shapeOf`). */
private class ReadShape {
	public final arity:Int;

	/** By parameter, in index order. */
	public final parameters:Array<ReadSlots>;

	/** The shape as text, the value of its fact: names and type keys only, so it is the same in every process. */
	public final text:String;

	public function new(arity:Int, parameters:Array<ReadSlots>, text:String) {
		this.arity = arity;
		this.parameters = parameters;
		this.text = text;
	}

	public function of(parameter:Int):Null<ReadSlots> {
		for (slots in parameters)
			if (slots.parameter == parameter)
				return slots;
		return null;
	}
}

/**
 * Calls that pass a fresh allocation to a function that only reads it, redirected to a copy of the function that takes what it
 * reads instead: escape SRoA (`IrEscapeSroa`, in `IrPostInlineCleanup`, the next stage) then removes the allocation. A `NewObject` or
 * `MakeEnum` that stays local to its function (`IrArgEscapeSummary.escapes`) but for calls that pass it for a parameter the callee
 * only reads (`IrArgEscapeSummary.readOnlyArgMask`) still needs a heap object while those calls take it; no backend allocates a
 * reference object on the stack. Such a call goes instead to the clone `$fresh-arguments:MASK:NAME` of its callee, which takes, in
 * place of each parameter of `MASK`, the fields it reads of the object, or the tag and payload fields it reads of the enum; the
 * caller reads them of its allocation just before the call. The callee itself stays for every other caller; one clone serves every
 * call that takes the same parameters apart.
 *
 * Sound: nothing but the caller holds the allocation, and the callee only reads it, so nothing can change a field between the
 * caller's read and the callee's; a fresh allocation is never null, so the clone's null comparisons are false and its receiver
 * checks go. An enum's payload is immutable; the clone gets a zero for the fields of the constructors the allocation is not.
 *
 * Runs after the inliner, so a callee is seen with its helpers inlined and a caller with its constructors inlined, and only where
 * escape SRoA prunes debug bindings (not for development metadata or live patching). In a session the rewrite of a caller reads, as
 * facts, what each callee it redirects reads (`SHAPE`) and whether escape SRoA takes the allocation's class apart (`OBJECT`); a clone
 * is derived from its callee's version and shape (`IrFunctionStages.derived`).
 */
@:nullSafety(Strict)
class IrFreshArgumentClones extends IrFunctionPass {
	public static inline final STAGE = "fresh-argument-clones";

	/** The clones' names: `PREFIX + mask + ":" + callee`. */
	public static inline final PREFIX = "$fresh-arguments:";

	/** The fact of a function by name: what it reads of the parameters a clone may take apart, interned (`ReadShape.text`); 0 for none. */
	static inline final SHAPE = 0;

	/** The fact of a class by name: 1 when escape SRoA takes an object of it apart (`IrBodyEscapeSroa.replaceableClass`), else 2. */
	static inline final OBJECT = 1;

	// What a value is to `planCalls`: no allocation; an allocation no call passes yet; one only direct calls pass, all of them
	// to a parameter their callee only reads so far; and one that escapes otherwise or that a callee does not only read.
	static inline final NONE = 0;
	static inline final FRESH = 1;
	static inline final PASSED = 2;
	static inline final REJECTED = 3;

	/** The only helper a rewrite asks for: the clone its name gives. */
	static inline final CLONE = 0;

	/** The most values a clone takes for one parameter: past that, passing them costs more than the allocation saves. */
	static inline final MaxSlots = 8;

	/** The most arguments a clone takes, with every parameter a clone may take apart taken apart. */
	static inline final MaxArguments = 32;

	/** The largest callee cloned, in instructions: a clone is a copy of all of it. */
	static inline final MaxInstructions = 600;

	/** Pipeline stage factory (`IrPipeline.target`). */
	public static function stage(program:IrProgram, context:IrPipelineContext):IrFunctionPass {
		var objects = context.scalarObjects;
		if (objects == null)
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var stats = Sys.getEnv("HAXEON_IR_ESCAPE_SROA_STATS");
		return new IrFreshArgumentClones(program.objects, objects, context.passScratch, context.stageMemos,
			stats != null && stats.length > 0 && stats != "0");
	}

	/** The function `name` is a clone of, or null when it is no clone. */
	public static function originalName(name:String):Null<String> {
		if (!StringTools.startsWith(name, PREFIX))
			return null;
		var colon = name.indexOf(":", PREFIX.length);
		return colon < 0 ? null : name.substr(colon + 1);
	}

	final objects:IrObjectTable;
	final scratch:IrPassScratch;
	final memos:Null<IrStageMemos>;
	final statsEnabled:Bool;
	var names:Null<IrFunctionIndex> = null;

	/** The objects as the stage was given them, which its facts read (`factsUnchanged`). */
	final objectList:Array<IrObject>;

	/** The functions as the stage was given them (`prepare`). */
	var inputs:Null<Array<IrFunction>> = null;

	/** By function name, what it reads (`shapeOf`); null for a function no clone may be made of. */
	final shapes:Map<String, Null<ReadShape>> = [];

	/** The clones the rewrites asked for, by name. */
	final wanted:Map<String, Bool> = [];

	/** By value of the function being planned: what it is to `planCalls` (`NONE`, `FRESH`, `PASSED`, `REJECTED`). */
	final allocationStates:Array<Int> = [];

	/** By allocation of the function being planned: the block that makes it. */
	final allocationHomes:Array<Int> = [];

	/** The calls `planCalls` planned, in row order, and the mask of the operands each takes apart. */
	final planRows:Array<Int> = [];

	final planMasks:Array<Int> = [];

	var redirectedCalls = 0;
	var redirectedFunctions = 0;

	public function new(objectList:Array<IrObject>, objects:IrObjectTable, scratch:IrPassScratch,
			memos:Null<IrStageMemos> = null, statsEnabled:Bool = false) {
		this.objectList = objectList;
		this.objects = objects;
		this.scratch = scratch;
		this.memos = memos;
		this.statsEnabled = statsEnabled;
	}

	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.NewObject, IrOpcode.MakeEnum];

	override public function hasSummary():Bool
		return false;

	override public function usesParallelIndex():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		this.names = names;
		inputs = functions;
	}

	/**
	 * Whether every fact is what the stage's last run read: the objects are the same, and each function given as another object
	 * than last run reads the same as before (`ReadShape.text`), which takes the changed functions alone. A build that edits a
	 * function's body without changing what it reads of its parameters so brings no fact up to date. The run asks with
	 * `summariesChanged` set only where it brings every fact anyway (this pass has no summaries): then this only records the objects.
	 */
	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool {
		var sameObjects = stage.sameObjects(objectList);
		var last = stage.runState(null).lastInput;
		var now = inputs;
		if (!sameObjects || summariesChanged || last == null || now == null)
			return false;
		if (last.length != now.length)
			return false;
		for (index in 0...now.length) {
			var before = last[index], after = now[index];
			if (before != after && (before.name != after.name || !sameText(readShape(before), shapeOf(after.name))))
				return false;
		}
		return true;
	}

	static function sameText(left:Null<ReadShape>, right:Null<ReadShape>):Bool
		return left == null ? right == null : right != null && left.text == right.text;

	override public function fact(kind:Int, key:String):Int {
		return switch kind {
			case SHAPE:
				var shape = shapeOf(key), known = memos;
				shape == null ? 0 : known == null ? 1 : known.stageFacts.intern(shape.text);
			case OBJECT:
				IrBodyEscapeSroa.replaceableClass(key, objects) ? 1 : 2;
			default:
				throw new InternalError('Unknown fact kind $kind of $STAGE');
		}
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (!fn.mayContain(IrOpcode.Call))
			return fn;
		var body = fn.encodedBody();
		if (planCalls(body, reader) == 0)
			return fn;
		var edited = body.forEditing(scratch.bodyBuilder);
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

	/** The rewritten functions, then the clones the rewrites asked for, by name. */
	override public function finish(rewritten:Array<IrFunction>):Array<IrFunction> {
		var names = [for (name in wanted.keys()) name];
		if (statsEnabled)
			Sys.stderr()
				.writeString('IR_FRESH_ARGUMENTS calls=$redirectedCalls functions=$redirectedFunctions clones=${names.length}\n');
		if (names.length == 0)
			return rewritten;
		names.sort(Reflect.compare);
		rewritten = rewritten.copy();
		for (name in names)
			rewritten.push(publish(name));
		return rewritten;
	}

	static inline function cloneName(mask:Int, callee:String):String
		return PREFIX + mask + ":" + callee;

	/**
	 * The clone `name`, derived from its callee's version alone. The object table decides only whether a parameter is in the
	 * callee's shape at all; the slots of one that is come from the callee's body. A call asks for a clone only of parameters in the
	 * shape it read (`SHAPE`), so the name's mask and the callee's body fix the clone, and the memo reads no fact: a fact read here
	 * would be brought up to date, so the shape read again, for every clone on every build.
	 */
	function publish(name:String):IrFunction {
		var callee = originalName(name), source = callee == null ? null : functionNamed(callee);
		if (callee == null || source == null)
			throw new InternalError('$STAGE asked for $name, whose callee is not in the program');
		var mask = Std.parseInt(name.substring(PREFIX.length, name.indexOf(":", PREFIX.length))) ?? 0;
		return IrFunctionStages.derived(STAGE, name, this, source.version, memos, scratch.bodyBuilder, _ -> {
			var shape = shapeOf(callee);
			if (shape == null)
				throw new InternalError('$STAGE asked for $name, but $callee reads nothing a clone may take');
			IrFunction.ofOwnedBody(clone(source.encodedBody(), name, mask, shape));
		});
	}

	function functionNamed(name:String):Null<IrFunction> {
		var index = names;
		return index == null ? null : index.find(name);
	}

	// What a callee reads.

	/** What the function `name` reads of the parameters a clone may take apart; null when it has none or no clone may be made of it. */
	function shapeOf(name:String):Null<ReadShape> {
		if (shapes.exists(name))
			return shapes.get(name);
		var fn = functionNamed(name), shape = fn == null ? null : readShape(fn);
		shapes.set(name, shape);
		return shape;
	}

	/**
	 * What `fn` reads of the parameters it only reads (`IrArgEscapeSummary.readOnlyArgMask`), when it is small enough to copy and its
	 * signature is an ordinary one. A parameter is left out when a value read of it has a type escape SRoA does not keep as a scalar
	 * (`IrBodyEscapeSroa.supportedFieldType`), or a field its class does not have, or when it reads more than `MaxSlots` values.
	 */
	function readShape(fn:IrFunction):Null<ReadShape> {
		if (StringTools.startsWith(fn.name, PREFIX))
			return null;
		for (argument in fn.arguments)
			if (IrHlFrameStorage.isArea(argument.type) || IrValueLaneReference.isCarrier(argument.type))
				return null;
		var body = fn.encodedBody(), mask = IrArgEscapeSummary.readOnlyArgMask(body);
		if (mask == 0 || body.instructionCount() > MaxInstructions)
			return null;
		var parameters:Array<ReadSlots> = [];
		for (index in 0...body.argumentCount())
			if (mask & (1 << index) != 0) {
				var slots = readSlots(body, index);
				if (slots != null)
					parameters.push(slots);
			}
		if (parameters.length == 0)
			return null;
		var width = body.argumentCount();
		for (slots in parameters)
			width += slots.width() - 1;
		if (width > MaxArguments)
			return null;
		var text = new StringBuf();
		text.add(body.argumentCount());
		for (slots in parameters) {
			text.add("|");
			text.add(slots.parameter);
			if (slots.isEnum) {
				text.add(":e");
				if (slots.tagType >= 0) {
					text.add(":tag=");
					text.add(TypeKey.of(IrTypeIds.type(slots.tagType)).toString());
				}
			} else
				text.add(":o");
			for (slot in 0...slots.keys.length) {
				text.add(",");
				if (slots.isEnum) {
					text.add(slots.keys[slot]);
					text.add(".");
					text.add(slots.fields[slot]);
				} else
					text.add(IrSymbol.at(slots.keys[slot]).name);
				text.add("=");
				text.add(TypeKey.of(IrTypeIds.type(slots.types[slot])).toString());
			}
		}
		return new ReadShape(body.argumentCount(), parameters, text.toString());
	}

	/** What `body` reads of its parameter `index`, which it only reads, or null when a clone may not take it apart (`readShape`). */
	function readSlots(body:IrBody, index:Int):Null<ReadSlots> {
		var parameter = body.argument(index), className:Null<String> = null, isEnum = false;
		switch body.valueType(parameter) {
			case Obj(name):
				var declared = objects.get(name);
				if (declared == null || declared.isValue)
					return null;
				className = name;
			case Enum(_):
				isEnum = true;
			default:
				return null;
		}
		var slots = new ReadSlots(index, isEnum);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				if ((opcode == IrOpcode.FieldGet || opcode == IrOpcode.EnumIndex || opcode == IrOpcode.EnumField)
					&& IrArgEscapeSummary.rootOf(body, body.operand(row, 0)) == parameter) {
					var type = body.valueTypeId(body.output(row));
					switch opcode {
						case IrOpcode.EnumIndex:
							if (slots.tagType >= 0 && slots.tagType != type)
								return null;
							slots.tagType = type;
						case IrOpcode.FieldGet if (!isEnum && className != null):
							if (!addSlot(slots, body.aux(row), 0, type)
								|| !hasField(className, IrSymbol.at(body.aux(row)).name))
								return null;
						case IrOpcode.EnumField if (isEnum):
							if (!addSlot(slots, body.auxInt(row, 0), body.auxInt(row, 1), type))
								return null;
						default:
							return null;
					}
				}
				row = body.nextRow(row);
			}
		}
		if (slots.keys.length > MaxSlots)
			return null;
		sortSlots(slots);
		return slots;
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
		if (slots.isEnum)
			order.sort((a, b) -> slots.keys[a] != slots.keys[b]
				? slots.keys[a] - slots.keys[b] : slots.fields[a] - slots.fields[b]);
		else
			order.sort((a, b) -> Reflect.compare(IrSymbol.at(slots.keys[a]).name, IrSymbol.at(slots.keys[b]).name));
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

	/**
	 * Plans the calls of `body` to redirect (`planRows`, `planMasks`, in row order); gives how many. A call is redirected for each
	 * operand it passes a fresh allocation of `body` that escape SRoA takes apart once no call takes it whole: every use of the
	 * allocation stays local (`IrArgEscapeSummary.escapes`) but direct calls that pass it for a parameter their callee only reads, at
	 * least one such call exists, escape SRoA would take it apart (a class all of whose fields it keeps as scalars, an enum whose
	 * payload is read only for its own constructor), and, in a function with exception handlers, an object's uses are all in its
	 * block. The callees' facts are read only for allocations that stay local but for calls, so a constructor call of an object that
	 * escapes reads nothing.
	 */
	function planCalls(body:IrBody, reader:IrFactReader):Int {
		var limit = body.valueLimit(), allocations = 0;
		var states = IrPassScratch.filledInts(allocationStates, limit, NONE), homes = allocationHomes;
		if (homes.length < limit)
			homes.resize(limit);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row), output:Int = body.output(row);
				if ((opcode == IrOpcode.NewObject || opcode == IrOpcode.MakeEnum) && output >= 0) {
					states[output] = FRESH;
					homes[output] = block;
					allocations++;
				}
				row = body.nextRow(row);
			}
		}
		if (allocations == 0)
			return 0;
		// Each use of an allocation: a direct call marks it passed, any other use that escapes rejects it.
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
					if (handlers && !isEnum && homes[root] != block)
						states[root] = REJECTED;
					else if (opcode == IrOpcode.Call && body.aux(row) != receiverCheck) {
						if (states[root] == FRESH) {
							states[root] = PASSED;
							passed++;
						}
					} else if (IrArgEscapeSummary.escapes(body, row, opcode, index, count, receiverCheck)
						|| isEnum && opcode == IrOpcode.EnumField && body.auxInt(row, 0) != body.auxInt(def, 1))
						states[root] = REJECTED;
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
				if (body.opcode(row) == IrOpcode.NewObject && output >= 0 && states[output] == PASSED) {
					switch body.valueType(IrValueId.of(output)) {
						case Obj(name):
							reader.read(OBJECT, name);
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
					checkCall(body, row, reader, states);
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
						if (root >= 0 && root < limit && states[root] == PASSED)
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
	 * kind (an enum for an object), or past `IrArgEscapeSummary.MAX_ARGUMENTS`.
	 */
	function checkCall(body:IrBody, row:Int, reader:IrFactReader, states:Array<Int>):Void {
		var shape:Null<ReadShape> = null, read = false, count = body.operandCount(row), limit = states.length;
		for (index in 0...count) {
			var root:Int = IrArgEscapeSummary.rootOf(body, body.operand(row, index));
			if (root < 0 || root >= limit || states[root] != PASSED)
				continue;
			if (!read) {
				var callee = body.symbol(row).name;
				reader.read(SHAPE, callee);
				shape = shapeOf(callee);
				read = true;
			}
			var slots = shape == null || shape.arity != count
				|| index >= IrArgEscapeSummary.MAX_ARGUMENTS ? null : shape.of(index);
			if (slots == null
				|| slots.isEnum != (body.opcode(body.definingRow(IrValueId.of(root))) == IrOpcode.MakeEnum))
				states[root] = REJECTED;
		}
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
					emit(IrBodyEscapeSroa.zeroRow(body, read, IrTypeIds.type(slots.types[slot]), where));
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
	 * read of it the argument for that value, each comparison of it with null false; its receiver checks and casts go.
	 */
	function clone(source:IrBody, name:String, mask:Int, shape:ReadShape):IrBody {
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
					+ (slots.isEnum ? slots.keys[slot] + "." + slots.fields[slot] : IrSymbol.at(slots.keys[slot])
					.name), slots.types[slot]);
				builder.addArgument(value);
				values.push((value:Int));
			}
			slotValues.set(argument, values);
		}
		// The rows that read a taken parameter, decided before any is copied: a phi may read a value defined later in block order.
		var dropped:Map<Int, Bool> = [], falses:Map<Int, Bool> = [];
		for (block in 0...source.blockCount()) {
			var row = source.firstRow(block);
			while (row >= 0) {
				var opcode = source.opcode(row);
				for (index in 0...source.operandCount(row)) {
					var root:Int = IrArgEscapeSummary.rootOf(source, source.operand(row, index));
					var slots = taken.get(root);
					if (slots == null)
						continue;
					var output = source.output(row), read = switch opcode {
						case IrOpcode.FieldGet: slotValue(slotValues, root, slots.slot(source.aux(row), 0));
						case IrOpcode.EnumField: slotValue(slotValues, root,
							slots.slot(source.auxInt(row, 0), source.auxInt(row, 1)));
						case IrOpcode.EnumIndex: tags.get(root) ?? -1;
						case IrOpcode.Equal, IrOpcode.Upcast, IrOpcode.ExactCast: 0;
						case IrOpcode.Call if (source.aux(row) == IrReceiverCheck.symbol()): 0;
						default: -1;
					}
					if (read < 0)
						throw new InternalError('$STAGE: ${source.name} uses parameter $root in a ${opcode.name()} row its shape lacks');
					switch opcode {
						case IrOpcode.Equal:
							falses.set(row, true);
						case IrOpcode.FieldGet, IrOpcode.EnumField, IrOpcode.EnumIndex:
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
		return builder.finishAs(name, ScalarArguments, source.result, false, Reachable);
	}
}
