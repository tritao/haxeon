package compiler.ir.passes.cleanup;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrValueId;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionPass.IrStageRun;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrWarmRecords.IrCreatedTypes;

/**
 * One way a function lets the program create a type, read from the function alone: it makes `type` or takes one from a cast, a
 * native call or a catch, or lets one in through its signature when code outside the program can call it; with `callee`, the
 * result of a call could hold one, which counts while the callee is no function of the program; and with no `type`, it creates
 * types by reflection, which makes every type created. Reachability, which functions the program defines and the class and
 * interface closure belong to the run that reads these.
 */
class IrTypeCreation {
	static final REFLECTION = new IrTypeCreation(null, null);

	public final type:Null<String>;
	public final callee:Null<IrSymbol>;

	function new(type:Null<String>, callee:Null<IrSymbol>) {
		this.type = type;
		this.callee = callee;
	}

	/** What tells one from another: no name holds a line break, and none is empty. */
	public static function text(creation:IrTypeCreation):String {
		var type = creation.type, callee = creation.callee;
		return type == null ? "" : callee == null ? type : callee.name + "\n" + type;
	}

	/** The creation `text` tells of. */
	public static function ofText(text:String):IrTypeCreation {
		if (text == "")
			return REFLECTION;
		var parts = text.splitOnce("\n");
		return parts == null ? new IrTypeCreation(text, null) : new IrTypeCreation(parts.after,
			IrSymbol.of(parts.before));
	}

	static inline function isReflectionCreate(callee:String):Bool
		return callee.startsWith("__reflect_create")
			|| callee.startsWith("__type_create")
			|| callee.startsWith("Type.create");

	/**
	 * Adds to `made` the creation of `name`, through `callee` when given. NewObject often names the same class as its output, and
	 * a function calls one callee many times: the list stays as long as the rows that differ from the one before.
	 */
	static function add(made:Array<IrTypeCreation>, name:String, callee:Null<IrSymbol>):Void {
		if (made.length > 0) {
			var last = made[made.length - 1];
			if (last.type == name && last.callee == callee)
				return;
		}
		made.push(new IrTypeCreation(name, callee));
	}

	/** Adds to `made` the creation, through `callee` when given, of each type `type` names. */
	static function addNamed(made:Array<IrTypeCreation>, type:IrType, callee:Null<IrSymbol>):Void
		switch type {
			case Enum(nameSym), EnumTag(nameSym), Obj(nameSym), Virtual(nameSym): var name = nameSym.name();
				add(made, name, callee);
			case Nullable(inner), Array(inner), Iterator(inner):
				addNamed(made, inner, callee);
			case Function(args, res):
				for (arg in args)
					addNamed(made, arg, callee);
				addNamed(made, res, callee);
			default:
		}

	public static function read(fn:IrFunction):std.collections.ReadonlyArray<IrTypeCreation> {
		var made:Array<IrTypeCreation> = [];
		if (fn.retention != Reachable)
			for (arg in fn.arguments)
				addNamed(made, arg.type, null);
		var body = fn.encodedBody();
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.MakeEnum:
					add(made, body.symbol(row).name, null);
				case IrOpcode.NewObject:
					add(made, body.symbol(row).name, null);
					var out = body.output(row);
					if (out.exists())
						addNamed(made, body.valueType(out), null);
				case IrOpcode.SafeCast | IrOpcode.ExactCast | IrOpcode.CNativeCall | IrOpcode.TypeValue
					| IrOpcode.TypeDescriptor | IrOpcode.Catch | IrOpcode.ValueInit | IrOpcode.MemoryLoad:
					var out = body.output(row);
					if (out.exists())
						addNamed(made, body.valueType(out), null);
				case IrOpcode.Call:
					var callee = body.symbol(row);
					if (isReflectionCreate(callee.name))
						return [REFLECTION];
					// A function the program does not define (an extern or a native) could return an instance of the enum or
					// class: whether it defines this one is the reading run's to say.
					var out = body.output(row);
					if (out.exists())
						addNamed(made, body.valueType(out), callee);
				default:
			}
		return made;
	}
}

/**
 * Folds `x == null` / `x != null` branches for enums and reference classes that no reachable function in the program
 * can ever instantiate.
 *
 * - Enums are sealed (no subclasses), so if no reachable code executes `MakeEnum`, casts from `Dynamic`, receives the
 *   enum across a native/extern boundary, or accepts it through an entry/exported signature, every value of that enum
 *   type is guaranteed to be `null` at runtime.
 * - Reference classes (`!obj.isValue && obj.nativeLayout == null`) follow the same rule with superclass propagation:
 *   marking a class created also marks every transitive superclass created, so a base class is folded only when neither
 *   it nor any subclass can be instantiated.
 *
 * Runs right before `entry-prune` using `dispatch-walk`'s reached function set so `entry-prune` immediately drops
 * dead optional-feature subtrees (such as `Button` -> `Icon`/`IconData` or unused UI overlays/helpers) and their
 * metadata across all targets.
 */
class IrUninstantiatedTypeNulls extends IrFunctionPass {
	public static inline final STAGE = "uninstantiated-type-nulls";

	/** How each function lets the program create a type (`IrTypeCreation`). */
	@:processWide("a step's declaration, only ever read")
	public static final CREATIONS =
		new compiler.ir.reuse.IrContributionSummary.IrSummaryKey<IrTypeCreation>("type-creations",
		new compiler.ir.reuse.IrSummaryItems<IrTypeCreation>((_, _, _) -> {},
		(_, _, text) -> IrTypeCreation.ofText(text)));

	static inline final TYPE_CREATED = 0;
	static inline final CLASS_CREATED = 1;
	static inline final INTERFACE_CREATED = 2;

	/**
	 * In a session, the creations of the reached functions as a summary of its database (`database`): a run reads the functions
	 * that are new to it and takes the rest as kept.
	 */
	final creations:Null<compiler.ir.reuse.IrContributionSummary<IrTypeCreation>>;

	final database:Null<compiler.query.QueryDatabase>;

	/** The session's memos, whose missed creations are read on the IR threads; null outside a session. */
	final memos:Null<compiler.ir.reuse.IrStageMemos>;

	/** In a session, what the last run worked out (`IrCreatedTypes`), which holds while nothing it was worked out from changed. */
	final held:Null<compiler.ir.reuse.IrWarmCache<IrCreatedTypes>>;

	var createdTypes:Map<String, Bool> = [];
	var allTypesCreated = false;

	/** The declarations by name as the run's step read them (`prepare`): the index's own maps, which nothing writes. */
	var objectsByName:Map<String, IrObject> = [];

	var interfacesByName:Map<String, IrInterface> = [];

	final scratch:IrPassScratch;
	final reached:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	final index:compiler.ir.IrProgramIndex;

	public function new(scratch:IrPassScratch, reached:Null<compiler.core.Symbol.SymbolMap<Bool>>,
			index:compiler.ir.IrProgramIndex, ?database:compiler.query.QueryDatabase,
			?creations:compiler.ir.reuse.IrContributionSummary<IrTypeCreation>,
			?held:compiler.ir.reuse.IrWarmCache<IrCreatedTypes>,
			?memos:compiler.ir.reuse.IrStageMemos) {
		this.held = held;
		this.memos = memos;
		this.database = database;
		this.creations = creations;
		this.scratch = scratch;
		this.reached = reached;
		this.index = index;
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function makesRequests():Bool
		return false;

	// Only branches can be rewritten. Even a branchless function can create a type,
	// so preparation collects contributions independently of the rewrite filter.
	override public function rewrites():Null<Array<IrOpcode>>
		return [IrOpcode.Branch];

	override public function hasSummary():Bool
		return false;

	override public function summarize(fn:IrFunction):Int
		return 0;

	/**
	 * Takes the last run's types when that run's functions, their names and the declarations are this one's but for bodies that
	 * create the same between them. The names matter as a call of a function the program does not define creates what it returns.
	 */
	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:IrStageRun):Void {
		var held = this.held, kept = creations, database = this.database, changed = run.changed;
		if (held == null || kept == null || database == null) {
			prepare(functions, summaries, names);
			return;
		}
		var last = held.get();
		if (last != null && (changed == null || last.run != run.since || last.reached != reached
			|| last.objects != index.objectsByName() || last.interfaces != index.interfacesByName()))
			last = null;
		// The summary keeps what a build that fails gave it, so what undoes that build must leave no types to go on from.
		held.changeInPlace();
		if (last != null && changed != null && !database.checkReuse) {
			for (place in changed) {
				var fn = functions[place];
				if (reached == null || reached.exists(fn.symbol.symbolId()))
					kept.update(database, fn, IrTypeCreation.read, IrTypeCreation.text);
			}
			if (kept.changedAt(database) == last.changedAt) {
				last.run = run.number;
				objectsByName = last.objects;
				interfacesByName = last.interfaces;
				createdTypes = last.types;
				allTypesCreated = last.all;
				return;
			}
		}
		prepare(functions, summaries, names);
		var changedAt = kept.changedAt(database);
		if (database.checkReuse && last != null && last.changedAt == changedAt
			&& (last.all != allTypesCreated || (!last.all && !sameNames(last.types, createdTypes))))
			throw new compiler.core.InternalError("--check-reuse: the types held as created differ from those the program creates");
		held.set({
			run: run.number,
			reached: reached,
			objects: objectsByName,
			interfaces: interfacesByName,
			changedAt: changedAt,
			types: createdTypes,
			all: allTypesCreated
		});
	}

	static function sameNames(left:Map<String, Bool>, right:Map<String, Bool>):Bool {
		var more = 0;
		for (name in left.keys()) {
			if (!right.exists(name))
				return false;
			more++;
		}
		for (_ in right.keys())
			more--;
		return more == 0;
	}

	/** The facts read the created types and the declarations, which are the last run's objects when it held. */
	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageQueries, summariesChanged:Bool,
			signaturesChanged:Bool):Bool
		return stage.sameExtra(createdTypes);

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		var createdTypes = this.createdTypes = [];
		allTypesCreated = false;
		var objectsByName = this.objectsByName = index.objectsByName();
		var interfacesByName = this.interfacesByName = index.interfacesByName();
		function markInterfaceCreated(name:String):Void {
			if (createdTypes.exists(name))
				return;
			createdTypes.set(name, true);
			var declared = interfacesByName.get(name);
			if (declared != null)
				for (base in declared.bases)
					markInterfaceCreated(base);
		}
		function markCreated(name:String):Void {
			if (createdTypes.exists(name))
				return;
			if (interfacesByName.exists(name)) {
				markInterfaceCreated(name);
				return;
			}
			var cur:Null<String> = name;
			while (cur != null && !createdTypes.exists(cur)) {
				createdTypes.set(cur, true);
				var declared = objectsByName.get(cur);
				if (declared == null)
					break;
				for (implemented in declared.interfaces)
					markInterfaceCreated(implemented);
				cur = declared.base;
			}
		}
		// Value and native-layout objects can exist without NewObject; conservatively mark any interfaces they implement.
		for (obj in index.objects())
			if ((obj.isValue || obj.nativeLayout != null) && obj.interfaces.length > 0)
				for (iface in obj.interfaces)
					markInterfaceCreated(iface);
		var reachedFunctions = functions, reached = this.reached;
		if (reached != null)
			reachedFunctions = [for (fn in functions) if (reached.exists(fn.symbol.symbolId())) fn];
		var kept = creations, database = this.database;
		var made:std.collections.ReadonlyArray<IrTypeCreation> = kept == null || database == null
			? creationsOf(reachedFunctions)
			: kept.collect(database, reachedFunctions, IrTypeCreation.read, IrTypeCreation.text, database.checkReuse,
			"type creations", null, memos);
		for (creation in made) {
			var type = creation.type, callee = creation.callee;
			if (type == null) {
				allTypesCreated = true;
				return;
			}
			if (callee == null || names.findSymbol(callee) == null)
				markCreated(type);
		}
	}

	/** What each of `functions` creates, outside a session. */
	static function creationsOf(functions:Array<IrFunction>):Array<IrTypeCreation>
		return compiler.ir.pipeline.IrColdReads.all(functions, () -> 0, (fn, _) -> IrTypeCreation.read(fn));

	override public function fact(kind:Int, key:String):Int {
		// A declaration can become ineligible for folding without its callers changing.
		if ((kind == CLASS_CREATED && !foldableClass(key))
			|| (kind == INTERFACE_CREATED && !interfacesByName.exists(key)))
			return 1;
		return allTypesCreated || createdTypes.exists(key) ? 1 : 0;
	}

	/** Whether `name` is a reference class, which exists only once something makes it: not a value or one of a native layout. */
	function foldableClass(name:String):Bool {
		var declared = objectsByName.get(name);
		return declared != null && !declared.isValue && declared.nativeLayout == null;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var source = fn.encodedBody(), found = false;
		for (block in 0...source.blockCount())
			if (folded(source, block, reader) >= 0)
				found = true;
		if (!found)
			return fn;
		var workerScratch = IrPassScratch.worker();
		var edit = IrBodyEdit.open(source, workerScratch.bodyBuilder),
			body = edit.acquire(workerScratch.bodyBuilder);
		while (true) {
			var changed = false;
			for (block in 0...body.blockCount()) {
				var target = folded(body, block, reader);
				if (target < 0)
					continue;
				var terminator = body.terminatorRow(block);
				body.beginRow();
				var jump = body.endRow(IrOpcode.Jump, IrValueId.of(-1), target, body.position(terminator));
				body.linkAfter(block, terminator, jump);
				body.removeRow(block, terminator);
				changed = true;
			}
			if (!changed)
				break;
			IrUnreachableBlocks.removeBody(body, workerScratch);
		}
		if (!edit.hasEdits()) {
			edit.discard();
			return fn;
		}
		return IrFunction.ofOwnedBody(edit.take(), fn);
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {}

	override public function keepsPlaces():Bool
		return true;

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;

	function folded(body:IrBody, block:Int, reader:IrFactReader):Int {
		var terminator = body.terminatorRow(block);
		if (terminator < 0 || body.opcode(terminator) != IrOpcode.Branch)
			return -1;
		var value = knownBool(body, body.operand(terminator, 0), reader, 0);
		return value == -1 ? -1 : body.successor(terminator, value == 1 ? 0 : 1);
	}

	function isGuaranteedNull(body:IrBody, value:IrValueId, reader:IrFactReader):Bool {
		var row = body.definingRow(value);
		if (row >= 0 && body.opcode(row) == IrOpcode.ConstNull)
			return true;
		return switch body.valueType(value) {
			case Enum(nameSym) | EnumTag(nameSym) | Nullable(Enum(nameSym))
				| Nullable(EnumTag(nameSym)): var name = nameSym.name();
				reader.read(TYPE_CREATED,
					name) == 0;
			case Obj(nameSym): var name = nameSym.name();
				reader.read(CLASS_CREATED, name) == 0;
			case Virtual(nameSym): var name = nameSym.name();
				reader.read(INTERFACE_CREATED, name) == 0;
			default: false;
		};
	}

	/**
	 * Evaluates Bool values whose result is known because every value of an uninstantiated enum or reference class
	 * type is `null`. Walks through `Equal` and trivial/uniform `Phi` nodes so `lowerNullableEnumEqualityFlags`'s
	 * join block folds as soon as its non-null predecessor is removed.
	 */
	function knownBool(body:IrBody, value:IrValueId, reader:IrFactReader, depth:Int):Int {
		if (depth > 4)
			return -1;
		var row = body.definingRow(value);
		if (row < 0)
			return -1;
		return switch body.opcode(row) {
			case IrOpcode.ConstBool:
				body.aux(row) != 0 ? 1 : 0;
			case IrOpcode.Phi:
				var count = body.operandCount(row);
				if (count <= 0)
					return -1;
				var first = knownBool(body, body.operand(row, 0), reader, depth + 1);
				if (first == -1)
					return -1;
				for (i in 1...count)
					if (knownBool(body, body.operand(row, i), reader, depth + 1) != first)
						return -1;
				first;
			case IrOpcode.Equal:
				var left = body.operand(row, 0), right = body.operand(row, 1);
				if (isGuaranteedNull(body, left, reader) && isGuaranteedNull(body, right, reader))
					return 1;
				if (body.valueType(left) != Bool || body.valueType(right) != Bool)
					return -1;
				var leftValue = knownBool(body, left, reader, depth + 1);
				if (leftValue == -1)
					return -1;
				var rightValue = knownBool(body, right, reader, depth + 1);
				rightValue == -1 ? -1 : (leftValue == rightValue ? 1 : 0);
			default: -1;
		};
	}
}
