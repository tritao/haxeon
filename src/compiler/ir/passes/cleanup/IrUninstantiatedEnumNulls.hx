package compiler.ir.passes.cleanup;

import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrValueId;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.reuse.IrFactReader;

/**
 * Folds `x == null` / `x != null` branches for enums that no reachable function in the pruned program can ever
 * instantiate. Because enums are sealed (no subclasses), if no reachable code executes `MakeEnum`, casts from
 * `Dynamic`, receives the enum from a native/extern boundary, or accepts it through an entry/exported signature,
 * every value of type `Null<E>` is guaranteed to be `null` at runtime.
 *
 * Folding those branches removes dead optional-feature subtrees (such as `Button` -> `Icon`/`IconData` when
 * `IconName` is never constructed) so backend reachability drops them without widget-level workarounds.
 */
@:nullSafety(Strict)
class IrUninstantiatedEnumNulls extends IrFunctionPass {
	static inline final ENUM_CREATED = 0;

	var createdEnums:Map<String, Bool> = [];
	var allEnumsCreated = false;

	final scratch:IrPassScratch;
	final reached:Null<compiler.core.Symbol.SymbolMap<Bool>>;

	public function new(scratch:IrPassScratch, reached:Null<compiler.core.Symbol.SymbolMap<Bool>>) {
		this.scratch = scratch;
		this.reached = reached;
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function makesRequests():Bool
		return false;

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
				case Enum(name), EnumTag(name):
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
				case IrOpcode.SafeCast | IrOpcode.ExactCast | IrOpcode.CNativeCall | IrOpcode.TypeValue
					| IrOpcode.TypeDescriptor | IrOpcode.Catch | IrOpcode.ValueInit:
					var out = body.output(row);
					if (out.exists())
						noteType(body.valueType(out));
				case IrOpcode.Call:
					var callee = body.symbol(row).name;
					if (StringTools.startsWith(callee, "__reflect_create_enum")
						|| StringTools.startsWith(callee, "__enum_"))
						mixName("*");
					var out = body.output(row);
					if (out.exists())
						noteType(body.valueType(out));
				default:
			}
		return hash;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		createdEnums = [];
		allEnumsCreated = false;
		function markType(type:IrType):Void
			switch type {
				case Enum(name), EnumTag(name):
					createdEnums.set(name, true);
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
			if (fn.retention != Reachable)
				for (arg in fn.arguments)
					markType(arg.type);
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.MakeEnum:
						createdEnums.set(body.symbol(row).name, true);
					case IrOpcode.SafeCast | IrOpcode.ExactCast | IrOpcode.CNativeCall | IrOpcode.TypeValue
						| IrOpcode.TypeDescriptor | IrOpcode.Catch | IrOpcode.ValueInit:
						var out = body.output(row);
						if (out.exists())
							markType(body.valueType(out));
					case IrOpcode.Call:
						var callee = body.symbol(row).name;
						if (StringTools.startsWith(callee, "__reflect_create_enum")) {
							allEnumsCreated = true;
							return;
						}
						// Any call to an external/native function (absent from the program's defined functions)
						// could return an enum value.
						if (names.find(callee) == null) {
							var out = body.output(row);
							if (out.exists())
								markType(body.valueType(out));
						}
					default:
				}
		}
	}

	override public function fact(kind:Int, key:String):Int
		return allEnumsCreated || createdEnums.exists(key) ? 1 : 0;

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

	static function folded(body:IrBody, block:Int, reader:IrFactReader):Int {
		var terminator = body.terminatorRow(block);
		if (terminator < 0 || body.opcode(terminator) != IrOpcode.Branch)
			return -1;
		var value = knownBool(body, body.operand(terminator, 0), reader, 0);
		return value == -1 ? -1 : body.successor(terminator, value == 1 ? 0 : 1);
	}

	static function uninstantiatedEnumName(type:IrType):Null<String>
		return switch type {
			case Enum(name) | EnumTag(name) | Nullable(Enum(name)) | Nullable(EnumTag(name)): name;
			default: null;
		};

	static function isGuaranteedNull(body:IrBody, value:IrValueId, reader:IrFactReader):Bool {
		var row = body.definingRow(value);
		if (row >= 0 && body.opcode(row) == IrOpcode.ConstNull)
			return true;
		var enumName = uninstantiatedEnumName(body.valueType(value));
		return enumName != null && reader.read(ENUM_CREATED, enumName) == 0;
	}

	/**
	 * Evaluates Bool values whose result is known because every value of an uninstantiated enum type is `null`.
	 * Walks through `Equal` and trivial/uniform `Phi` nodes so `lowerNullableEnumEqualityFlags`'s join block
	 * folds as soon as its non-null predecessor is removed.
	 */
	static function knownBool(body:IrBody, value:IrValueId, reader:IrFactReader, depth:Int):Int {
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
