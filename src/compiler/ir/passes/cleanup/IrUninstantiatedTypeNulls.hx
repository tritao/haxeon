package compiler.ir.passes.cleanup;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrValueId;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionPass.IrStageRun;
import compiler.ir.reuse.IrFactReader;
import compiler.query.WrittenQueryKind;

/** Direct contributions only. Reachability and the class/interface closure belong to the current run. */
@:nullSafety(Strict)
class IrTypeCreationCache {
	public var run:Int;
	public final byPosition:Array<Null<Array<String>>>;

	public function new(run:Int, count:Int) {
		this.run = run;
		byPosition = [for (_ in 0...count) null];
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
@:nullSafety(Strict)
class IrUninstantiatedTypeNulls extends IrFunctionPass {
	static final NO_CREATIONS:Array<String> = [];

	static inline final TYPE_CREATED = 0;
	static inline final CLASS_CREATED = 1;
	static inline final INTERFACE_CREATED = 2;

	final cache:Null<WrittenQueryKind<IrTypeCreationCache>>;

	var createdTypes:Map<String, Bool> = [];
	var parentOf:Map<String, String> = [];
	var objectInterfaces:Map<String, Array<String>> = [];
	var interfaceBases:Map<String, Array<String>> = [];
	var foldableClasses:Map<String, Bool> = [];
	var foldableInterfaces:Map<String, Bool> = [];
	var allTypesCreated = false;

	final scratch:IrPassScratch;
	final reached:Null<compiler.core.Symbol.SymbolMap<Bool>>;
	final objects:Array<IrObject>;
	final interfaces:Array<IrInterface>;

	public function new(scratch:IrPassScratch, reached:Null<compiler.core.Symbol.SymbolMap<Bool>>,
			objects:Array<IrObject>, interfaces:Array<IrInterface>, ?cache:WrittenQueryKind<IrTypeCreationCache>) {
		this.cache = cache;
		this.scratch = scratch;
		this.reached = reached;
		this.objects = objects;
		this.interfaces = interfaces;
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function makesRequests():Bool
		return false;

	static inline function isReflectionCreate(callee:String):Bool
		return StringTools.startsWith(callee, "__reflect_create")
			|| StringTools.startsWith(callee, "__type_create")
			|| StringTools.startsWith(callee, "Type.create");

	override public function summarize(fn:IrFunction):Int {
		var hash = 0;
		function mixName(name:String):Void {
			var h = 5381;
			for (i in 0...name.length)
				h = ((h << 5) + h + StringTools.fastCodeAt(name, i)) | 0;
			hash = (hash ^ h) | 0;
			if (hash == 0)
				hash = 1;
		}
		function noteType(type:IrType):Void
			switch type {
				case Enum(name), EnumTag(name), Obj(name), Virtual(name):
					mixName(name);
				case Nullable(inner), Array(inner), Iterator(inner):
					noteType(inner);
				case Function(args, res):
					for (arg in args)
						noteType(arg);
					noteType(res);
				default:
			}
		if (fn.retention != Reachable)
			for (arg in fn.arguments)
				noteType(arg.type);
		var body = fn.encodedBody();
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.MakeEnum:
					mixName(body.symbol(row).name);
				case IrOpcode.NewObject:
					mixName(body.symbol(row).name);
					var out = body.output(row);
					if (out.exists())
						noteType(body.valueType(out));
				case IrOpcode.SafeCast | IrOpcode.ExactCast | IrOpcode.CNativeCall | IrOpcode.TypeValue
					| IrOpcode.TypeDescriptor | IrOpcode.Catch | IrOpcode.ValueInit | IrOpcode.MemoryLoad:
					var out = body.output(row);
					if (out.exists())
						noteType(body.valueType(out));
				case IrOpcode.Call:
					var callee = body.symbol(row).name;
					if (isReflectionCreate(callee) || StringTools.startsWith(callee, "__enum_"))
						mixName("*");
					var out = body.output(row);
					if (out.exists())
						noteType(body.valueType(out));
				default:
			}
		return hash;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		prepareTypes(functions, summaries, names, null);
	}

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:IrStageRun):Void {
		var store = cache;
		if (store == null) {
			prepare(functions, summaries, names);
			return;
		}
		// A delta run preserves the ordered function names, so calls still resolve to the same
		// internal/external boundary. Any other input (including restart) needs a fresh table.
		var state = store.value(0), changed = run.changed;
		if (state == null || changed == null || state.run != run.since) {
			state = new IrTypeCreationCache(run.number, functions.length);
			store.write(0, state);
		} else {
			store.changeInPlace(0);
			for (index in changed)
				state.byPosition[index] = null;
			state.run = run.number;
		}
		prepareTypes(functions, summaries, names, state);
	}

	function prepareTypes(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			state:Null<IrTypeCreationCache>):Void {
		createdTypes = [];
		parentOf = [];
		objectInterfaces = [];
		interfaceBases = [];
		foldableClasses = [];
		foldableInterfaces = [];
		allTypesCreated = false;
		for (iface in interfaces) {
			foldableInterfaces.set(iface.name, true);
			if (iface.bases.length > 0)
				interfaceBases.set(iface.name, iface.bases);
		}
		for (obj in objects) {
			if (obj.base != null)
				parentOf.set(obj.name, obj.base);
			if (obj.interfaces.length > 0)
				objectInterfaces.set(obj.name, obj.interfaces);
			if (!obj.isValue && obj.nativeLayout == null)
				foldableClasses.set(obj.name, true);
		}
		function markInterfaceCreated(ifaceName:String):Void {
			if (createdTypes.exists(ifaceName))
				return;
			createdTypes.set(ifaceName, true);
			var bases = interfaceBases.get(ifaceName);
			if (bases != null)
				for (base in bases)
					markInterfaceCreated(base);
		}
		function markCreated(name:String):Void {
			if (foldableInterfaces.exists(name)) {
				markInterfaceCreated(name);
				return;
			}
			var cur:Null<String> = name;
			while (cur != null && !createdTypes.exists(cur)) {
				createdTypes.set(cur, true);
				var ifaces = objectInterfaces.get(cur);
				if (ifaces != null)
					for (iface in ifaces)
						markInterfaceCreated(iface);
				cur = parentOf.get(cur);
			}
		}
		// Value and native-layout objects can exist without NewObject; conservatively mark any interfaces they implement.
		for (obj in objects)
			if ((obj.isValue || obj.nativeLayout != null) && obj.interfaces.length > 0)
				for (iface in obj.interfaces)
					markInterfaceCreated(iface);
		var recording:Null<Array<String>> = null;
		function contribute(name:String):Void {
			if (state != null) {
				// NewObject often names the same class as its output. Keep collection linear.
				var list = recording;
				if (list == null)
					recording = [name];
				else if (list[list.length - 1] != name)
					list.push(name);
			}
			markCreated(name);
		}
		function markType(type:IrType):Void
			switch type {
				case Enum(name), EnumTag(name), Obj(name), Virtual(name):
					contribute(name);
				case Nullable(inner), Array(inner), Iterator(inner):
					markType(inner);
				case Function(args, res):
					for (arg in args)
						markType(arg);
					markType(res);
				default:
			}
		for (index in 0...functions.length) {
			if (summaries[index] == 0)
				continue;
			var fn = functions[index];
			if (reached != null && !reached.exists(fn.symbol.symbolId()))
				continue;
			if (state != null) {
				var known = state.byPosition[index];
				if (known != null) {
					for (name in known)
						markCreated(name);
					continue;
				}
				recording = null;
			}
			if (fn.retention != Reachable)
				for (arg in fn.arguments)
					markType(arg.type);
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.MakeEnum:
						contribute(body.symbol(row).name);
					case IrOpcode.NewObject:
						contribute(body.symbol(row).name);
						var out = body.output(row);
						if (out.exists())
							markType(body.valueType(out));
					case IrOpcode.SafeCast | IrOpcode.ExactCast | IrOpcode.CNativeCall | IrOpcode.TypeValue
						| IrOpcode.TypeDescriptor | IrOpcode.Catch | IrOpcode.ValueInit | IrOpcode.MemoryLoad:
						var out = body.output(row);
						if (out.exists())
							markType(body.valueType(out));
					case IrOpcode.Call:
						var callee = body.symbol(row).name;
						if (isReflectionCreate(callee)) {
							allTypesCreated = true;
							// Leave this slot unknown. A partial list would miss reflection next run.
							return;
						}
						// Any call to an external/native function (absent from the program's defined functions)
						// could return an instance of the enum or class.
						if (names.find(callee) == null) {
							var out = body.output(row);
							if (out.exists())
								markType(body.valueType(out));
						}
					default:
				}
			if (state != null)
				state.byPosition[index] = recording ?? NO_CREATIONS;
		}
	}

	override public function fact(kind:Int, key:String):Int {
		// A declaration can become ineligible for folding without its callers changing.
		if (kind == CLASS_CREATED && !foldableClasses.exists(key)
			|| kind == INTERFACE_CREATED && !foldableInterfaces.exists(key))
			return 1;
		return allTypesCreated || createdTypes.exists(key) ? 1 : 0;
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var source = fn.encodedBody(), found = false;
		for (block in 0...source.blockCount())
			if (folded(source, block, reader) >= 0)
				found = true;
		if (!found)
			return fn;
		var workerScratch = IrPassScratch.worker();
		var body = source.forEditing(workerScratch.bodyBuilder);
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
		return IrFunction.ofOwnedBody(body, fn);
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
			case Enum(name) | EnumTag(name) | Nullable(Enum(name)) | Nullable(EnumTag(name)): reader.read(TYPE_CREATED,
				name) == 0;
			case Obj(name): reader.read(CLASS_CREATED, name) == 0;
			case Virtual(name): reader.read(INTERFACE_CREATED, name) == 0;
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
