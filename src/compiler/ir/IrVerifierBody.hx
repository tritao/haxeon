package compiler.ir;

import compiler.core.Provides.ProviderOperation;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier.IrSignature;
import compiler.ir.IrVerifier.IrVerifyObjects;
import compiler.ir.IrVerifier.IrVerifyProgram;
import compiler.ir.IrVerifier.IrVerifyTable;
import compiler.ir.IrVerifier.IrVerifyValues;
import compiler.ir.analysis.IrExactTypeFacts;
import compiler.ir.passes.arrays.IrArrayFactory;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.passes.scalars.IrHlFrameStorage;
import compiler.ir.passes.scalars.IrScalarArguments;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.passes.values.IrValueLaneRuntime;

import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrEnum;
import compiler.ir.IrFunction.IrFunctionKind;

/**
 * Function-body verification split from `IrVerifier`: CFG/dominator/SSA/handler checks, scalar-reference use checks,
 * per-opcode instruction verification (`verifyRow`), call/intrinsic checks, and object/method lookup helpers.
 */
@:allow(compiler.ir)
class IrVerifierBody {
	@:allow(compiler.ir.IrVerifyProgram)
	static function verifyFunction(fn:IrFunction, signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyObjects,
			interfaces:IrVerifyTable<IrInterface>, enums:IrVerifyTable<IrEnum>, globals:IrVerifyTable<IrType>,
			scalarFunctions:IrVerifyTable<Bool>, carrierSlots:IrVerifyTable<Bool>, physicalValues:IrVerifyTable<Bool>,
			closureCasts:IrVerifyTable<String>, classIds:IrVerifyTable<Int>):Void {
		if (fn.hasNonNullReturn() && !IrVerifierDecls.validDeclaredNonNullType(fn.result))
			throw new InternalError('IR function ${fn.name} is marked nonNullReturn with non-reference result ${fn.result}');
		if ((fn.nonNullMask & IrBody.NON_NULL_ARGUMENTS) != 0) {
			for (argIndex in 0...30)
				if (fn.hasNonNullArgument(argIndex)) {
					if (argIndex >= fn.arguments.length)
						throw new InternalError('IR function ${fn.name} marks out-of-range argument $argIndex nonNull');
					if (!IrVerifierDecls.validDeclaredNonNullType(fn.arguments[argIndex].type))
						throw new InternalError('IR function ${fn.name} marks non-reference argument $argIndex (${fn.arguments[argIndex].type}) nonNull');
				}
		}
		if (IrHlFrameStorage.isArea(fn.result))
			throw new InternalError("A result area cannot be returned");
		if (IrValueLaneReference.isCarrier(fn.result)
			&& !(carrierSlots.exists(fn.name) && carrierSlots.get(fn.name) == false))
			throw new InternalError("A value lane reference cannot be returned");
		for (arg in fn.arguments)
			if (IrHlFrameStorage.isArea(arg.type)
				&& !IrFunction.isScalarAbiKind(fn.kind))
				throw new InternalError("A result area cannot cross an ordinary function boundary");
			else if (IrValueLaneReference.isCarrier(arg.type)
				&& !IrFunction.isScalarAbiKind(fn.kind)
				&& !(carrierSlots.exists(fn.name) && carrierSlots.get(fn.name) == true))
				throw new InternalError("A value lane reference cannot cross an ordinary function boundary");
		var scratch = IrVerifier.verifyScratch(),
			body = fn.encodedBody(),
			graph = scratch.graph.reset(body),
			values = scratch.values;
		var exact:Null<IrExactTypeFacts> = null;
		verifyReducible(fn, graph);
		if (graph.hasTry)
			verifyHandlers(fn, body);
		values.reset();
		// Lane references and result areas are rare. A function whose arguments and outputs have none of those types has no operand of
		// those types either (an operand has the type of its definition), so the operand scans for them are skipped.
		var lanes = false, areas = false;
		for (argument in fn.arguments) {
			lanes = lanes || IrValueLaneReference.isCarrier(argument.type);
			areas = areas || IrHlFrameStorage.isArea(argument.type);
		}
		for (row in body.rows()) {
			var produced = body.output(row);
			if (produced.exists()) {
				var type = body.valueType(produced);
				lanes = lanes || IrValueLaneReference.isCarrier(type);
				areas = areas || IrHlFrameStorage.isArea(type);
			}
		}
		var entry = body.blockId(0);
		for (index in 0...body.argumentCount())
			values.define(body.argument(index), entry, -1);
		for (id in graph.order) {
			var block = graph.indexOf(id),
				ordinary = false,
				position = 0,
				row = body.firstRow(block),
				terminator = body.terminatorRow(block);
			if (terminator < 0)
				throw new InternalError('Reachable IR block $id has no terminator');
			while (row >= 0) {
				var opcode = body.opcode(row);
				if (opcode.isTerminator() && row != terminator)
					throw new InternalError('IR block $id has a terminator before its end');
				verifyScalarReferenceUse(fn, body, row, scalarFunctions, carrierSlots, physicalValues, signatures,
					closureCasts, lanes, areas);
				switch opcode {
					case IrOpcode.Phi:
						if (ordinary)
							throw new InternalError("IR phis must precede ordinary instructions");
					case IrOpcode.BeginTry:
						ordinary = true;
						if (body.nextRow(row) != terminator)
							throw new InternalError("IR trap entry must end its block");
					default:
						ordinary = true;
				}
				var output = body.output(row);
				if (output.exists())
					values.define(output, id, position);
				position++;
				row = body.nextRow(row);
			}
		}
		for (id in graph.order) {
			var block = graph.indexOf(id), position = 0, row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Phi) {
					var out = body.output(row), count = body.operandCount(row), expected = graph.predecessorCount(id);
					// A phi needs a predecessor to take each input from.
					if (expected == 0 || count != expected)
						throw new InternalError('Phi $out does not cover every predecessor');
					for (input in 0...count) {
						var from = body.auxInt(row, input), repeated = false;
						for (earlier in 0...input)
							if (body.auxInt(row, earlier) == from)
								repeated = true;
						if (!hasEdge(graph, from, id) || repeated)
							throw new InternalError('Invalid phi predecessor $from');
						var value = body.operand(row, input);
						// Used at the end of the block it comes from.
						verifyUse(value, from, END_OF_BLOCK, values, graph);
						if (!IrVerifier.sameType(body.valueType(value), body.valueType(out)))
							throw new InternalError('Wrong phi input type for $out: ${body.valueType(value)} from block $from, phi ${body.valueType(out)}');
					}
				} else
					for (index in 0...body.operandCount(row))
						verifyUse(body.operand(row, index), id, position, values, graph);
				if (body.opcode(row) == IrOpcode.ExactCast) {
					if (exact == null)
						exact = scratch.exact.reset(body, graph);
					verifyExactCast(fn, body, row, id, exact, classIds);
				}
				verifyRow(fn, body, row, signatures, objects, interfaces, enums, globals);
				position++;
				row = body.nextRow(row);
			}
		}
	}

	/**
	 * An exact cast is valid only where a dominating exact-class test, or compare of class ids that are the program's (`classIds`),
	 * proves its operand an object of exactly its class; `blockId` is its block's id, as the facts' dominance reads it.
	 */
	static function verifyExactCast(fn:IrFunction, body:IrBody, row:Int, blockId:Int, exact:IrExactTypeFacts,
			classIds:IrVerifyTable<Int>):Void {
		var expected = switch body.valueType(body.output(row)) {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: null;
		};
		if (expected == null || !exact.isExactly(blockId, body.operand(row, 0), expected, classIds.get))
			throw new InternalError('IR exact cast in ${fn.name} to $expected has no dominating exact-class test of its operand');
	}

	/** A use position after every row of its block: a phi input is used on the edge out of the block it comes from. */
	static inline final END_OF_BLOCK = 0x3fffffff;

	static function hasEdge(graph:IrBodyGraph, from:Int, to:Int):Bool {
		if (!graph.isReachable(from))
			return false;
		for (index in 0...graph.successorCount(from))
			if (graph.successor(from, index) == to)
				return true;
		return false;
	}

	/**
	 * Rejects irreducible control flow: a cycle that can be entered other than through its header. The SSA construction
	 * (`IrSsaVariables`, after Braun et al.) is minimal only on reducible graphs and has no minimization for the others, and
	 * Haxe's structured control flow never makes one, so one here means a lowering went wrong (`DIRECT_SSA.md`).
	 *
	 * In reverse postorder, an edge whose target is not later than its source is a retreating edge, one that closes a cycle; the
	 * graph is reducible exactly when every such edge's target dominates its source, which makes the target the cycle's header.
	 */
	static function verifyReducible(fn:IrFunction, graph:IrBodyGraph):Void {
		var from = graph.irreducibleSource();
		if (from >= 0)
			throw new InternalError('IR function ${fn.name} has irreducible control flow: '
				+ 'the edge from block $from to block ${graph.irreducibleTarget} closes a cycle that block ${graph.irreducibleTarget} does not head');
	}

	/**
	 * Rejects try regions a backend cannot place statically: every path must reach a block under the same innermost handler, an
	 * `EndTry` must end the innermost try, a handler begins with its `Catch` (so it has no phis, which no edge an exception takes
	 * could assign, and takes the exception before anything else can raise one), and the graph stays reducible with an edge from
	 * every block a handler covers. Haxe's try/catch nests, so a body that breaks this was lowered wrong. Wasm lays every handler
	 * out from these facts (`WasmStructurer`).
	 */
	static function verifyHandlers(fn:IrFunction, body:IrBody):Void {
		var graph = IrVerifier.verifyScratch().handlerGraph.reset(body, true);
		if (!graph.staticHandlers)
			throw new InternalError('IR function ${fn.name} has a try region whose active handler differs by path');
		var handler = graph.handlerWithoutCatch();
		if (handler >= 0)
			throw new InternalError('IR function ${fn.name} has handler block $handler, which does not begin with its Catch');
		var from = graph.irreducibleSource();
		if (from >= 0)
			throw new InternalError('IR function ${fn.name} is irreducible with its handler edges: '
				+ 'the edge from block $from to block ${graph.irreducibleTarget} closes a cycle that block ${graph.irreducibleTarget} does not head');
	}

	static function sameCarrierPath(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function requiresLogicalValueAdapter(type:IrType, values:IrVerifyTable<Bool>):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				values.exists(name);
			case Nullable(element), Array(element), Iterator(element): requiresLogicalValueAdapter(element, values);
			case Function(arguments, result):
				var found = requiresLogicalValueAdapter(result, values);
				for (argument in arguments)
					if (requiresLogicalValueAdapter(argument, values))
						found = true;
				found;
			default: IrValueLaneReference.isCarrier(type);
		};

	/**
	 * Whether a cast from Dynamic to a type holding inline values has its adapter elsewhere: a generated closure adapter's cast of
	 * its receiver, or another module's method, which the runtime's check of the cast adapts (`IrInterfaceDispatch.isForeignMethod`,
	 * as the enum storage reads it).
	 */
	static function adaptedElsewhere(fn:IrFunction, body:IrBody, output:IrValueId, input:IrValueId,
			signatures:IrVerifyTable<IrSignature>, closureCasts:IrVerifyTable<String>):Bool
		return isGeneratedClosureAdapterCast(fn, body, output, input, signatures, closureCasts)
			|| compiler.ir.passes.objects.IrInterfaceDispatch.isForeignMethod(body, input);

	/** A generated adapter may cast its erased receiver only at its declared semantic signature. */
	static function isGeneratedClosureAdapterCast(fn:IrFunction, body:IrBody, output:IrValueId, input:IrValueId,
			signatures:IrVerifyTable<IrSignature>, closureCasts:IrVerifyTable<String>):Bool {
		var source:IrType, target:IrType;
		switch fn.kind {
			case ClosureAdapter(s, t):
				source = s;
				target = t;
			default:
				return false;
		}
		if (!IrVerifier.sameType(body.valueType(input), Dyn)
			|| fn.arguments.length == 0
			|| !IrVerifier.sameType(fn.arguments[0].type, Dyn)
			|| !IrVerifier.sameType(body.valueType(output), source))
			return false;
		var actualTarget:IrType = Function([for (index in 1...fn.arguments.length) fn.arguments[index].type],
			fn.result);
		if (!IrVerifier.sameType(target, actualTarget))
			return false;
		var castName = closureCasts.get(IrTypeIdentity.text(source));
		if (castName == null)
			return false;
		var castSignature = signatures.get(castName);
		if (castSignature == null
			|| castSignature.arguments.length != 1
			|| !IrVerifier.sameType(castSignature.arguments[0], Dyn)
			|| !IrVerifier.sameType(castSignature.result, Dyn))
			return false;
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.CallClosure && body.operand(row, 0) == output)
				return true;
		return false;
	}

	static function isGeneratedClosureAdapterValue(fn:IrFunction, body:IrBody, value:IrValueId,
			signatures:IrVerifyTable<IrSignature>):Bool {
		var target:IrType;
		switch fn.kind {
			case ClosureCast(t):
				target = t;
			default:
				return false;
		}
		if (fn.arguments.length != 1
			|| !IrVerifier.sameType(fn.arguments[0].type, Dyn)
			|| !IrVerifier.sameType(fn.result, Dyn)
			|| !IrVerifier.sameType(target, body.valueType(value)))
			return false;
		var targetArguments = switch target {
			case Function(arguments, _): arguments;
			default: return false;
		}, targetResult = switch target {
			case Function(_, result): result;
			default: return false;
		};
		var argument = body.argument(0);
		for (row in body.rows()) {
			if (body.opcode(row) != IrOpcode.InstanceClosure || body.output(row) != value
				|| !castReceiver(body, body.operand(row, 0), argument, signatures))
				continue;
			var adapter = signatures.get(body.symbol(row).name);
			if (adapter == null
				|| adapter.arguments.length != targetArguments.length + 1
				|| !IrVerifier.sameType(adapter.arguments[0], Dyn)
				|| !IrVerifier.sameType(adapter.result, targetResult))
				continue;
			var validKind = switch adapter.kind {
				case ClosureAdapter(_, t), ClosureVarargs(t): IrVerifier.sameType(t, target);
				default: false;
			};
			if (!validKind)
				continue;
			var matches = true;
			for (index in 0...targetArguments.length)
				if (!IrVerifier.sameType(adapter.arguments[index + 1], targetArguments[index]))
					matches = false;
			if (matches)
				return true;
		}
		return false;
	}

	/**
	 * Whether `receiver` is the closure a cast adapts: its argument, or what a Dynamic-to-Dynamic call makes of it (a
	 * backend casts a view as the closure it adapts, `WasmClosureIdentity`).
	 */
	static function castReceiver(body:IrBody, receiver:IrValueId, argument:IrValueId,
			signatures:IrVerifyTable<IrSignature>):Bool {
		if (receiver == argument)
			return true;
		var row = body.definingRow(receiver);
		if (row < 0 || body.opcode(row) != IrOpcode.Call || body.operandCount(row) != 1
			|| body.operand(row, 0) != argument)
			return false;
		var callee = signatures.get(body.symbol(row).name);
		return callee != null && callee.arguments.length == 1 && IrVerifier.sameType(callee.arguments[0], Dyn)
			&& IrVerifier.sameType(callee.result, Dyn);
	}

	/** The name a call row calls, or null for another row. */
	static inline function calleeOf(body:IrBody, row:Int):Null<String>
		return body.opcode(row) == IrOpcode.Call ? body.symbol(row).name : null;

	static function verifyScalarReferenceUse(fn:IrFunction, body:IrBody, row:Int, scalarFunctions:IrVerifyTable<Bool>,
			carrierSlots:IrVerifyTable<Bool>, physicalValues:IrVerifyTable<Bool>, signatures:IrVerifyTable<IrSignature>,
			closureCasts:IrVerifyTable<String>, lanes:Bool, areas:Bool):Void {
		var opcode = body.opcode(row), output = body.output(row);
		switch opcode {
			case IrOpcode.ToDyn:
				var value = body.operand(row, 0), valueType = body.valueType(value);
				if (IrVerifier.sameType(body.valueType(output), Dyn)
					&& !IrValueLaneReference.isCarrier(valueType)
					&& requiresLogicalValueAdapter(valueType, physicalValues)
					&& !isGeneratedClosureAdapterValue(fn, body, value, signatures))
					throw new InternalError("Inline value storage requires a logical Dynamic adapter");
				if (IrScalarArguments.isPrivateClosureType(valueType))
					throw new InternalError("A scalar closure cannot cross a Dynamic boundary without an adapter");
			case IrOpcode.SafeCast:
				var value = body.operand(row, 0),
					valueType = body.valueType(value),
					outputType = body.valueType(output);
				if ((IrVerifier.sameType(outputType, Dyn)
					&& !IrValueLaneReference.isCarrier(valueType)
					&& requiresLogicalValueAdapter(valueType, physicalValues))
					|| (IrVerifier.sameType(valueType, Dyn)
					&& !IrValueLaneReference.isCarrier(outputType)
					&& requiresLogicalValueAdapter(outputType, physicalValues)
					&& !adaptedElsewhere(fn, body, output, value, signatures, closureCasts)))
					throw new InternalError("Inline value storage requires a logical cast adapter");
				if (IrScalarArguments.isPrivateClosureType(outputType)
					|| IrScalarArguments.isPrivateClosureType(valueType))
					throw new InternalError("A scalar closure cannot cross a cast boundary without an adapter");
			case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
				if (IrScalarArguments.isPrivateClosureType(body.valueType(output))
					&& !scalarFunctions.exists(body.symbol(row).name))
					throw new InternalError("A scalar closure must target a verified scalar function");
			default:
		}
		var callee = calleeOf(body, row),
			count = body.operandCount(row),
			intrinsic = opcode == IrOpcode.Call ? body.symbol(row).intrinsic() : IrIntrinsic.NotIntrinsic;
		if (output.exists() && IrValueLaneReference.isCarrier(body.valueType(output))) {
			var made = switch opcode {
				case IrOpcode.ConstNull, IrOpcode.FieldGet, IrOpcode.Phi: true;
				case IrOpcode.Call:
					intrinsic == IrIntrinsic.LaneReferencePack || intrinsic == IrIntrinsic.AreaLoad
						|| callee == IrValueLaneReference.READ
						|| (callee != null && carrierSlots.exists(callee) && carrierSlots.get(callee) == false);
				default: false;
			};
			if (!made)
				throw new InternalError("Only a value lane operation can create a lane reference");
		}
		// A terminator's operand leaves the function or picks a successor: the signature checks cover it.
		var scanned = !opcode.isTerminator();
		if (lanes && scanned && opcode != IrOpcode.Phi)
			for (index in 0...count)
				if (IrValueLaneReference.isCarrier(body.valueType(body.operand(row, index)))) {
					var allowed = switch opcode {
						case IrOpcode.FieldSet: index == 1;
						case IrOpcode.Call:
							(callee != null && scalarFunctions.exists(callee))
								|| (callee != null && carrierSlots.exists(callee) && carrierSlots.get(callee) == true)
								|| (intrinsic == IrIntrinsic.AreaStore && count == 3 && index == 2)
								|| (intrinsic == IrIntrinsic.LaneReferenceUnpack && count == 1)
								|| (callee == IrValueLaneReference.WRITE && count == 4 && index == 3);
						case IrOpcode.CallClosure:
							var closureType = body.valueType(body.operand(row, 0));
							index > 0 && IrScalarArguments.isPrivateClosureType(closureType)
								&& scalarClosureArgument(closureType, body, row, index);
						default: false;
					};
					if (!allowed)
						throw new InternalError("A value lane reference cannot escape its operation");
				}
		if (output.exists() && IrHlFrameStorage.isArea(body.valueType(output))
			&& !(intrinsic == IrIntrinsic.ResultArea && count == 1))
			throw new InternalError("Only a result area operation can create a result area");
		if (areas && scanned)
			for (index in 0...count)
				if (IrHlFrameStorage.isArea(body.valueType(body.operand(row, index)))) {
					var allowed = switch opcode {
						case IrOpcode.Phi:
							throw new InternalError("A result area cannot be merged");
						case IrOpcode.Call:
							(((intrinsic == IrIntrinsic.AreaLoad && count == 2) || (intrinsic == IrIntrinsic.AreaStore
								&& count == 3)) && index == 0)
								|| (callee != null && scalarFunctions.exists(callee));
						case IrOpcode.CallClosure:
							index > 0 && scalarClosureArgument(body.valueType(body.operand(row, 0)), body, row, index);
						default: false;
					};
					if (!allowed)
						throw new InternalError("A result area cannot escape its call");
				}
	}

	/** Whether operand `index` of closure call `row` is an argument the closure's type `type` takes at its type. */
	static function scalarClosureArgument(type:IrType, body:IrBody, row:Int, index:Int):Bool
		return switch type {
			case Function(expected, _):
				var argument = body.operand(row, index), found = false;
				for (other in 1...body.operandCount(row))
					if (body.operand(row, other) == argument && other - 1 < expected.length
						&& IrVerifier.sameType(expected[other - 1], body.valueType(argument)))
						found = true;
				found;
			default: false;
		};

	static function verifyUse(value:IrValueId, block:Int, position:Int, values:IrVerifyValues, graph:IrBodyGraph):Void {
		if (!values.exists(value))
			throw new InternalError('Unknown IR definition $value');
		var definitionBlock = values.blockOf(value),
			definitionPosition = values.positionOf(value);
		if (definitionBlock == block ? definitionPosition >= position : !graph.dominates(definitionBlock, block))
			throw new InternalError('IR value $value does not dominate its use in block $block');
	}

	static function verifyRow(fn:IrFunction, body:IrBody, row:Int, signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyObjects, interfaces:IrVerifyTable<IrInterface>, enums:IrVerifyTable<IrEnum>,
			globals:IrVerifyTable<IrType>):Void {
		var opcode = body.opcode(row), out = body.output(row), outType = out.exists() ? body.valueType(out) : Void;
		// A width type declares a result, a field, an element or a payload; a value is held in its compute type.
		if (IrTypeTools.declaresWidth(outType))
			throw new InternalError('IR value $out (${opcode.name()}) of ${fn.name} has the width type ${IrTypeIdentity.text(outType)}');
		switch opcode {
			case IrOpcode.Phi:
			case IrOpcode.ConstVoid:
				IrVerifier.expect(body, out, Void);
			case IrOpcode.ConstInt:
				switch outType {
					case I32, I64:
					default: throw new InternalError('IR integer constant $out must produce I32 or I64');
				}
			case IrOpcode.ConstInt64:
				IrVerifier.expect(body, out, I64);
			case IrOpcode.ConstFloat:
				switch outType {
					case F32, F64:
					default: throw new InternalError('IR float constant $out must produce F32 or F64');
				}
			case IrOpcode.ConstString:
				IrVerifier.expect(body, out, Bytes);
			case IrOpcode.StaticDataAddress:
				IrVerifier.expect(body, out, I32);
				var length = body.auxInt(row, 0);
				if (length == 0 || (length & 3) != 0)
					throw new InternalError("IR static data must contain complete 32-bit words");
				for (index in 0...length) {
					var byte = body.auxInt(row, 1 + index);
					if (byte < 0 || byte > 255)
						throw new InternalError("IR static data contains a value outside the byte range");
				}
			case IrOpcode.PointerOffset:
				if (body.aux(row) & ~IrBody.ELEMENT_OFFSET != 0)
					throw new InternalError('IR pointer offset has unknown flags ${body.aux(row)}');
				IrVerifier.expect(body, body.operand(row, 0), RawPtr);
				IrVerifier.expect(body, body.operand(row, 1), I32);
				IrVerifier.expect(body, out, RawPtr);
			case IrOpcode.MemoryLoad:
				IrVerifier.expect(body, body.operand(row, 0), RawPtr);
				var size = body.aux(row) >> 1;
				if (size != 1 && size != 2 && size != 4 && size != 8)
					throw new InternalError('Unsupported IR memory load size $size');
			case IrOpcode.SpanGet:
				var spanReceiver = body.operand(row, 0);
				expectSpan(body.valueType(spanReceiver), body.valueSymbolId(spanReceiver), objects);
				IrVerifier.expect(body, body.operand(row, 1), I32);
				var size = body.aux(row) >> 1;
				var fits = switch outType {
					case Bool: size == 1;
					case I32: size == 1 || size == 2 || size == 4;
					case F32: size == 4;
					case I64, F64: size == 8;
					// A pointer is the target's: 8 bytes on HashLink, 4 on Wasm's 32-bit linear memory.
					case RawPtr: size == 4 || size == 8;
					default: false;
				};
				if (!fits)
					throw new InternalError('IR span read $out of $size-byte elements cannot produce its type');
			case IrOpcode.MemoryStore:
				IrVerifier.expect(body, body.operand(row, 0), RawPtr);
				var size = body.aux(row);
				if (size != 1 && size != 2 && size != 4 && size != 8)
					throw new InternalError('Unsupported IR memory store size $size');
			case IrOpcode.ConstBool:
				IrVerifier.expect(body, out, Bool);
			case IrOpcode.ConstNull:
				switch outType {
					case Obj(_):
						var object = objects.shapeById(body.valueSymbolId(out));
						if (object != null && object.inlineEnum != null)
							throw new InternalError("IR inline enum null must use a tag-zero packet");
					default:
				}
				if (!IrVerifier.isReference(outType) && !(switch outType {
					case EnumTag(_): true;
					default: false;
				}))
					throw new InternalError('IR null constant must produce a reference value');
			case IrOpcode.TypeValue:
				IrVerifier.expect(body, out, TypeRef);
			case IrOpcode.ToDyn:
				var valueType = body.valueType(body.operand(row, 0)), nullable = IrVerifier.nullableOf(outType);
				// Boxing a primitive may keep it on record as a nullable of its own type.
				if (!outType.match(Dyn | SharedRef) && !(nullable != null && IrVerifier.sameType(nullable, valueType)))
					throw new InternalError('IR dynamic conversion must produce Dyn, a shared reference or the nullable of its input');
			case IrOpcode.IntToFloat:
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), I32)
					|| !IrVerifier.sameType(outType, F64))
					throw new InternalError("IR Int-to-Float conversion requires I32 input and F64 output");
			case IrOpcode.IntToInt64:
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), I32)
					|| !IrVerifier.sameType(outType, I64))
					throw new InternalError("IR Int-to-Int64 conversion requires I32 input and I64 output");
			case IrOpcode.Int64ToInt:
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), I64)
					|| !IrVerifier.sameType(outType, I32))
					throw new InternalError("IR Int64-to-Int conversion requires I64 input and I32 output");
			case IrOpcode.Int64ToFloat:
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), I64)
					|| !IrVerifier.sameType(outType, F64))
					throw new InternalError("IR Int64-to-Float conversion requires I64 input and F64 output");
			case IrOpcode.FloatToInt:
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), F64)
					|| !IrVerifier.sameType(outType, I32))
					throw new InternalError("IR Float-to-Int conversion requires F64 input and I32 output");
			case IrOpcode.FloatToFloat:
				var valueType = body.valueType(body.operand(row, 0));
				if (!((IrVerifier.sameType(valueType, F64) && IrVerifier.sameType(outType, F32))
					|| (IrVerifier.sameType(valueType, F32)
					&& IrVerifier.sameType(outType, F64))))
					throw new InternalError("IR Float-to-Float conversion requires F64/F32 or F32/F64 types");
			case IrOpcode.SafeCast:
				if (!IrTypeTools.isDynamic(body.valueType(body.operand(row, 0))))
					throw new InternalError('IR safe cast source must be Dyn or a nullable primitive');
			case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Jump, IrOpcode.Unreachable:
			case IrOpcode.Catch:
				if (!IrVerifier.sameType(outType, Dyn))
					throw new InternalError('IR catch value must be Dyn');
			case IrOpcode.GlobalGet:
				var name = body.symbol(row).name;
				var type = globals.get(name);
				if (type == null)
					throw new InternalError('Unknown IR static field "$name"');
				if (!IrVerifier.sameType(outType, type))
					throw new InternalError('Mismatched IR static field "$name" (declared=${IrTypeIdentity.text(type)}, actual=${IrTypeIdentity.text(outType)})');
			case IrOpcode.TypeDescriptor:
				if (!IrVerifier.sameType(outType, Obj(SymbolTable.intern(compiler.core.StdlibNames.TYPE_DESCRIPTOR))))
					throw new InternalError('IR type descriptor of "${body.symbol(row).name}" must be Obj(${compiler.core.StdlibNames.TYPE_DESCRIPTOR})');
			case IrOpcode.GlobalSet:
				var name = body.symbol(row).name;
				var type = globals.get(name);
				if (type == null)
					throw new InternalError('Unknown IR static field "$name"');
				var valueType = body.valueType(body.operand(row, 0));
				if (!IrVerifier.sameType(valueType, type))
					throw new InternalError('Mismatched IR static field "$name" (declared=${IrTypeIdentity.text(type)}, actual=${IrTypeIdentity.text(valueType)})');
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!IrVerifier.sameType(outType, a) || !IrVerifier.sameType(a, b)
					|| (!IrVerifier.sameType(a, I32) && !IrVerifier.sameType(a, I64) && !IrVerifier.sameType(a,
					F32) && !IrVerifier.sameType(a, F64)))
					throw new InternalError("IR arithmetic requires matching numeric values");
			case IrOpcode.Mod:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!IrVerifier.sameType(outType, a) || !IrVerifier.sameType(a, b) || !isInteger(a))
					throw new InternalError("IR modulo requires matching integer values");
			case IrOpcode.BitAnd, IrOpcode.BitXor, IrOpcode.BitOr:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!IrVerifier.sameType(outType, a) || !IrVerifier.sameType(a, b) || !isInteger(a))
					throw new InternalError("IR bitwise operation requires matching integer values");
			case IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!IrVerifier.sameType(outType, a) || !isInteger(a) || !IrVerifier.sameType(b, I32))
					throw new InternalError("IR shift requires an Int or Int64 value and an Int count");
			case IrOpcode.Less, IrOpcode.LessEqual:
				IrVerifier.expect(body, out, Bool);
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!IrVerifier.sameType(a, b)
					|| (!isInteger(a) && !IrVerifier.sameType(a, F32) && !IrVerifier.sameType(a, F64)))
					throw new InternalError('IR ordered comparison requires matching numeric values');
			case IrOpcode.UnsignedLess, IrOpcode.UnsignedLessEqual:
				IrVerifier.expect(body, out, Bool);
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!IrVerifier.sameType(a, b) || !isInteger(a))
					throw new InternalError("IR unsigned comparison requires matching integer values");
			case IrOpcode.UnsignedDiv, IrOpcode.UnsignedMod:
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!IrVerifier.sameType(outType, a) || !IrVerifier.sameType(a, b) || !isInteger(a))
					throw new InternalError("IR unsigned division requires matching integer values");
			case IrOpcode.UnsignedToFloat:
				if (!isInteger(body.valueType(body.operand(row, 0))) || !IrVerifier.sameType(outType, F64))
					throw new InternalError("IR unsigned-to-Float conversion requires an integer input and F64 output");
			case IrOpcode.Equal:
				IrVerifier.expect(body, out, Bool);
				var a = body.valueType(body.operand(row, 0)), b = body.valueType(body.operand(row, 1));
				if (!IrVerifier.sameType(a, b)
					|| (!isInteger(a) && !IrVerifier.sameType(a, F32) && !IrVerifier.sameType(a,
					F64) && !IrVerifier.sameType(a, Bool) && !IrVerifier.isReference(a)
					&& !(switch a {
						case EnumTag(_): true;
						default: false;
					})))
						throw new InternalError('IR equality requires matching primitive or reference values');
			case IrOpcode.Call, IrOpcode.CNativeCall:
				IrVerifierDecls.placeResolved(fn, body, row);
				verifyCall(body, row, opcode == IrOpcode.CNativeCall, outType, signatures, objects, interfaces);
			case IrOpcode.StaticClosure:
				var name = body.symbol(row).name, signature = signatures.get(name);
				if (signature == null)
					throw new InternalError('Unknown IR closure target "$name"');
				if (!IrVerifier.sameType(outType, Function(signature.arguments, signature.result)))
					throw new InternalError('Wrong IR closure type for "$name"');
			case IrOpcode.InstanceClosure:
				var name = body.symbol(row).name, signature = signatures.get(name);
				if (signature == null || signature.arguments.length == 0)
					throw new InternalError('Unknown or receiver-less IR closure target "$name"');
				if (!IrVerifier.compatible(body.valueType(body.operand(row, 0)), signature.arguments[0], objects,
					interfaces))
					throw new InternalError('Wrong IR instance closure receiver type');
				var closureType:IrType = Function(signature.arguments.slice(1), signature.result);
				if (!IrVerifier.sameType(outType, closureType))
					throw new InternalError('Wrong IR instance closure type for "$name"');
			case IrOpcode.CallClosure:
				var closure = body.operand(row, 0),
					closureType = body.valueType(closure),
					count = body.operandCount(row) - 1;
				if (IrVerifier.sameType(closureType, Dyn)) {
					// A call through a Dynamic value: the arguments and the result are Dynamic too.
					for (index in 0...count)
						if (!IrTypeTools.compatible(Dyn, body.valueType(body.operand(row, 1 + index))))
							throw new InternalError('IR dynamic closure call argument must be Dynamic');
					if (!IrVerifier.sameType(outType, Dyn))
						throw new InternalError('IR dynamic closure call must produce a Dynamic value');
				} else {
					var functionType = switch closureType {
						case Function(arguments, result): {arguments: arguments, result: result};
						default: throw new InternalError('IR closure value $closure is not callable');
					};
					if (count != functionType.arguments.length)
						throw new InternalError('Wrong IR closure argument count');
					for (index in 0...count)
						if (!IrVerifier.sameType(body.valueType(body.operand(row, 1 + index)),
							functionType.arguments[index]))
							throw new InternalError('Wrong IR closure argument type');
					if (!IrVerifier.sameType(outType, IrTypeTools.valueType(functionType.result)))
						throw new InternalError('Wrong IR closure result type');
				}
			case IrOpcode.Upcast:
				var valueType = body.valueType(body.operand(row, 0));
				switch outType {
					case Obj(_) if (IrVerifier.compatible(valueType, outType, objects, interfaces)
						&& !IrVerifier.sameType(valueType, outType)):
					default: throw new InternalError('IR upcast from $valueType to $outType is not to a base class');
				}
			case IrOpcode.ExactCast:
				// Where it is valid is checked with the body's facts (`verifyExactCast`); here, what it casts.
				var source = body.valueType(body.operand(row, 0)),
					target = switch outType {
						case Obj(_): objects.shapeById(body.valueSymbolId(out));
						default: null;
					},
						reference = switch source {
					case Obj(_) | Virtual(_) | Structure(_) | Dyn | SharedRef: true;
					default: false;
				};
				if (!reference || target == null || target.isValue)
					throw new InternalError('IR exact cast from $source to $outType is not of a reference to a class');
			case IrOpcode.ClassId:
				if (!IrVerifier.sameType(outType, I32))
					throw new InternalError('IR class id must be an I32, not $outType');
				var valueType = body.valueType(body.operand(row, 0));
				switch valueType {
					case Obj(_), Virtual(_), Structure(_):
					default: throw new InternalError('IR class id of $valueType is not of an object, an interface or a structure value');
				}
			case IrOpcode.ExactTypeTest:
				if (!IrVerifier.sameType(outType, Bool))
					throw new InternalError('IR exact type test must produce Bool, not $outType');
				if (body.operandCount(row) != 2 || !IrVerifier.sameType(body.valueType(body.operand(row, 1)), TypeRef))
					throw new InternalError('IR exact type test requires an operand and a TypeRef');
			case IrOpcode.NullCheck:
				if (out.exists())
					throw new InternalError('IR null check must not produce a value');
				if (body.operandCount(row) != 1)
					throw new InternalError('IR null check requires one operand');
				var checkedType = body.valueType(body.operand(row, 0));
				if (!IrVerifier.isReference(checkedType) && !(switch checkedType {
					case EnumTag(_): true;
					default: false;
				}))
					throw new InternalError("Invalid receiver check");
			case IrOpcode.Select:
				if (body.operandCount(row) != 3)
					throw new InternalError('IR Select requires 3 operands (cond, whenTrue, whenFalse)');
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), Bool))
					throw new InternalError('IR Select condition must be Bool');
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 1)), outType)
					|| !IrVerifier.sameType(body.valueType(body.operand(row, 2)), outType))
					throw new InternalError('IR Select arms must match output type $outType');
				if (body.aux(row) != 0)
					throw new InternalError('IR Select auxiliary field must be 0');
			case IrOpcode.FloatUnary:
				if (body.operandCount(row) != 1)
					throw new InternalError('IR FloatUnary requires 1 operand');
				var valueType = body.valueType(body.operand(row, 0));
				if (!(IrVerifier.sameType(valueType, F64) || IrVerifier.sameType(valueType, F32))
					|| !IrVerifier.sameType(valueType, outType))
					throw new InternalError('IR FloatUnary requires matching F64 or F32 input and output types');
				if (!compiler.ir.IrOpcode.IrFloatUnaryOp.isValid(body.aux(row)))
					throw new InternalError('IR FloatUnary has invalid op ${body.aux(row)}');
			case IrOpcode.RefEqual:
				if (body.operandCount(row) != 2 || !IrVerifier.sameType(outType, Bool))
					throw new InternalError("Invalid reference identity signature");
				if (body.aux(row) != 0)
					throw new InternalError('IR RefEqual auxiliary field must be 0');
				for (index in 0...2) {
					var operand = body.operand(row, index),
						type = body.valueType(operand);
					var valid = switch type {
						case Obj(_): var object = objects.shapeById(body.valueSymbolId(operand));
							object != null && !object.isValue;
						// Managed references retain identity at erased boundaries; the operation never creates a box.
						case Bytes, ManagedBytes, Virtual(_), Structure(_), Dyn, SharedRef, Array(_), Iterator(_),
							Abstract(_): true;
						case Nullable(inner): IrVerifier.isIdentityReference(inner, objects);
						default: false;
					};
					if (!valid)
						throw new InternalError('Reference identity requires class or interface references, got ${IrTypeIdentity.text(type)}');
				}
			case IrOpcode.BitCast:
				if (body.operandCount(row) != 1
					|| !IrVerifier.isValidBitCast(body.valueType(body.operand(row, 0)), outType))
					throw new InternalError('Invalid IR BitCast from ${IrTypeIdentity.text(body.valueType(body.operand(row, 0)))} to ${IrTypeIdentity.text(outType)}');
				if (body.aux(row) != 0)
					throw new InternalError('IR BitCast auxiliary field must be 0');
			case IrOpcode.StringLength:
				if (body.operandCount(row) != 1)
					throw new InternalError('IR StringLength expects 1 operand');
				if (body.aux(row) != 0)
					throw new InternalError('IR StringLength auxiliary field must be 0');
				switch body.valueType(body.operand(row, 0)) {
					case Bytes | Nullable(Bytes):
					default: throw new InternalError('IR StringLength requires a string (Bytes) operand');
				}
				IrVerifier.expect(body, out, I32);
			case IrOpcode.StringByteAt:
				if (body.operandCount(row) != 2)
					throw new InternalError('IR StringByteAt expects 2 operands');
				var aux = body.aux(row);
				if (aux & ~IrBoundsCheckElimination.UNCHECKED_AUX != 0)
					throw new InternalError('IR StringByteAt has invalid aux flags $aux');
				switch body.valueType(body.operand(row, 0)) {
					case Bytes | Nullable(Bytes):
					default: throw new InternalError('IR StringByteAt requires a string (Bytes) operand');
				}
				IrVerifier.expect(body, body.operand(row, 1), I32);
				IrVerifier.expect(body, out, I32);
			case IrOpcode.ToVirtual:
				switch [outType, body.valueType(body.operand(row, 0))] {
					case [Virtual(_), _]:
					// A structure value is an object seen as the structure: a record, another structure, a class or interface instance.
					case [Structure(_), Obj(_) | Structure(_) | Virtual(_)]:
					default: throw new InternalError('IR virtual conversion must produce an interface value, or a structure from an object');
				}
			case IrOpcode.MethodCall:
				var methodName = body.symbol(row).name,
					receiver = body.operand(row, 0),
					objectType = body.valueType(receiver),
					count = body.operandCount(row) - 1,
					signature = methodSignature(objectType, body.valueSymbolId(receiver), methodName, signatures,
						objects, interfaces);
				if (signature == null || signature.arguments.length != count + 1)
					throw new InternalError('Unknown or mismatched IR method "$methodName"');
				if (!IrVerifier.compatible(objectType, signature.arguments[0], objects, interfaces))
					throw new InternalError('Wrong IR method receiver type for "$methodName": got $objectType, expected ${signature.arguments[0]}');
				for (index in 0...count) {
					var argumentType = body.valueType(body.operand(row, 1 + index));
					if (!IrVerifier.compatible(argumentType, signature.arguments[index + 1], objects, interfaces))
						throw new InternalError('Wrong IR method argument type for "$methodName" at argument ${index + 1}: got $argumentType, expected ${signature.arguments[index + 1]}');
				}
				if (!IrVerifier.sameType(outType, IrTypeTools.valueType(signature.result)))
					throw new InternalError('Wrong IR method result type for "$methodName": got $outType, expected ${signature.result}');
			case IrOpcode.NewObject:
				var typeName = body.symbol(row).name;
				if (!isObjectType(outType, typeName))
					throw new InternalError('Unknown or mismatched IR object "$typeName"');
				var object:Null<IrObject> = objects.shapeById(body.valueSymbolId(out));
				if (object == null)
					throw new InternalError('Unknown or mismatched IR object "$typeName"');
				if (object.isValue)
					throw new InternalError('IR object allocation cannot initialize value "$typeName"');
			case IrOpcode.ValueInit:
				var typeName = IrTypeTools.valueObjectName(outType),
					outSym = body.valueSymbolId(out),
					object = outSym.isNone() ? objects.shape(typeName) : objects.shapeById(outSym);
				if (object == null || !object.isValue || !isObjectType(outType, typeName))
					throw new InternalError('Unknown or mismatched IR value "$typeName"');
			case IrOpcode.FieldGet:
				IrVerifierDecls.placeResolved(fn, body, row);
				var fieldName = body.symbol(row).name, objectType = requireObject(body, body.operand(row, 0), objects);
				if (fieldName == IrSymbol.CHECK_FIELD)
					IrVerifier.expect(body, out, I32);
				else {
					var field = findField(objectType, fieldName, objects);
					if (field == null || !IrVerifier.sameType(outType, IrTypeTools.valueType(field.type)))
						throw new InternalError('Unknown or mismatched IR field "${objectType.name}.$fieldName": output=${IrTypeIdentity.text(outType)}, declared=${field == null ? "missing" : IrTypeIdentity.text(field.type)}');
				}
			case IrOpcode.FieldSet:
				IrVerifierDecls.placeResolved(fn, body, row);
				var fieldName = body.symbol(row).name,
					objectType = requireObject(body, body.operand(row, 0), objects),
					field = findField(objectType, fieldName, objects),
					valueType = body.valueType(body.operand(row, 1));
				if (field == null)
					throw new InternalError('Unknown IR field "${objectType.name}.$fieldName"');
				if (!IrVerifier.sameType(IrTypeTools.valueType(field.type), valueType))
					throw new InternalError('Mismatched IR field "${objectType.name}.$fieldName": got $valueType, expected ${field.type}');
			case IrOpcode.StructureGet, IrOpcode.StructureSet:
				// The field as the shape's record declares it: the type every object the value may hold is read or written as.
				var fieldName = IrStructureAccess.fieldName(body, row),
					structReceiver = body.operand(row, 0),
					shape = switch body.valueType(structReceiver) {
						case Structure(nameSym): var name = nameSym.name();
							name;
						default: throw new InternalError('A structure field "$fieldName" accessed on a value that is not a structure');
					},
						record = objects.shapeById(body.valueSymbolId(structReceiver)),
						field = record == null ? null : findField(record, fieldName, objects),
						accessed = opcode == IrOpcode.StructureGet ? outType : body.valueType(body.operand(row, 1));
				if (field == null || !IrVerifier.sameType(accessed, IrTypeTools.valueType(field.type)))
					throw new InternalError('Unknown or mismatched structure field "$shape.$fieldName": accessed as ${IrTypeIdentity.text(accessed)}, declared ${field == null ? "missing" : IrTypeIdentity.text(field.type)}');
			case IrOpcode.ArrayGet:
				var aux = body.aux(row);
				if (aux & ~(IrBoundsCheckElimination.UNCHECKED_AUX | IrBody.NON_NULL_ELEMENT) != 0)
					throw new InternalError('IR array read has invalid aux flags $aux');
				if (IrBody.nonNullElement(aux) && !IrVerifierDecls.validDeclaredNonNullType(outType))
					throw new InternalError('IR array read marks non-reference element $outType nonNull');
				IrVerifier.expect(body, body.operand(row, 1), I32);
				switch body.valueType(body.operand(row, 0)) {
					case Array(element):
						if (!IrVerifier.sameType(outType, IrTypeTools.valueType(element)))
							throw new InternalError('IR array read has the wrong element type');
					default: throw new InternalError('IR array read requires an Array value');
				}
			case IrOpcode.ArraySet:
				var aux = body.aux(row);
				if (aux & ~IrBoundsCheckElimination.UNCHECKED_AUX != 0)
					throw new InternalError('IR array write has invalid aux flags $aux');
				IrVerifier.expect(body, body.operand(row, 1), I32);
				switch body.valueType(body.operand(row, 0)) {
					case Array(element):
						if (!IrVerifier.sameType(body.valueType(body.operand(row, 2)), IrTypeTools.valueType(element)))
							throw new InternalError('IR array write has the wrong element type');
					default: throw new InternalError('IR array write requires an Array value');
				}
			case IrOpcode.NewArray:
				IrVerifier.expect(body, body.operand(row, 0), I32);
				switch body.valueType(out) {
					case Array(_):
					default: throw new InternalError('IR NewArray must produce an Array value');
				}
			case IrOpcode.ArraySize:
				switch body.valueType(body.operand(row, 0)) {
					case Array(_):
					default: throw new InternalError('IR array size requires an Array value');
				}
				IrVerifier.expect(body, out, I32);
			case IrOpcode.IteratorNew:
				switch body.valueType(body.operand(row, 0)) {
					case Array(element): IrVerifier.expect(body, out, Iterator(element));
					default: throw new InternalError('IR iterator creation requires an Array value');
				}
			case IrOpcode.IteratorHasNext:
				switch body.valueType(body.operand(row, 0)) {
					case Iterator(_):
					default: throw new InternalError('IR hasNext requires an Iterator value');
				}
				IrVerifier.expect(body, out, Bool);
			case IrOpcode.IteratorNext:
				switch body.valueType(body.operand(row, 0)) {
					case Iterator(element): IrVerifier.expect(body, out, IrTypeTools.valueType(element));
					default: throw new InternalError('IR next requires an Iterator value');
				}
				if (IrVerifier.sameType(outType, Void))
					throw new InternalError('IR iterator next cannot produce Void');
			case IrOpcode.MakeEnum:
				var typeName = body.symbol(row).name, constructor = body.auxInt(row, 1);
				if (!isEnumType(outType, typeName, enums))
					throw new InternalError('Unknown or mismatched IR enum "$typeName"');
				var enumDecl = enums.getById(body.valueSymbolId(out));
				if (enumDecl == null || constructor < 0 || constructor >= enumDecl.cases.length)
					throw new InternalError('Invalid IR enum constructor "$typeName"');
				var constructorDecl = enumDecl.cases[constructor], count = body.operandCount(row);
				if (constructorDecl.params.length != count)
					throw new InternalError('Invalid IR enum constructor "$typeName"');
				for (index in 0...count) {
					var given = body.valueType(body.operand(row, index)),
						expected = IrTypeTools.valueType(constructorDecl.params[index]);
					if (!IrVerifier.sameType(given, expected))
						throw new InternalError('Wrong IR enum payload type for "$typeName.${constructorDecl.name}" at argument $index: got $given, expected $expected');
				}
			case IrOpcode.EnumIndex:
				IrVerifier.expect(body, out, I32);
				switch body.valueType(body.operand(row, 0)) {
					case Enum(_), EnumTag(_):
					default: throw new InternalError('IR enum index requires an enum value');
				}
			case IrOpcode.EnumField:
				var enumOperand = body.operand(row, 0);
				switch body.valueType(enumOperand) {
					case Enum(_):
					default: throw new InternalError('IR enum field requires an enum value');
				};
				var enumDecl = enums.getById(body.valueSymbolId(enumOperand)),
					constructor = body.auxInt(row, 0),
					field = body.auxInt(row, 1);
				if (enumDecl == null || constructor < 0 || constructor >= enumDecl.cases.length)
					throw new InternalError('Invalid IR enum field constructor');
				var constructorDecl = enumDecl.cases[constructor];
				if (field < 0 || field >= constructorDecl.params.length
					|| !IrVerifier.sameType(outType, IrTypeTools.valueType(constructorDecl.params[field])))
					throw new InternalError('Invalid IR enum field');
			case IrOpcode.Return:
				// A sized result takes its compute type's value (IrTypeTools.valueType).
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), IrTypeTools.valueType(fn.result)))
					throw new InternalError('Wrong return type in ${fn.name}');
			case IrOpcode.Throw, IrOpcode.Rethrow:
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), Dyn))
					throw new InternalError("IR throw value is not Dyn");
			case IrOpcode.Branch:
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), Bool))
					throw new InternalError("IR branch condition is not Bool");
			case IrOpcode.Switch:
				if (!IrVerifier.sameType(body.valueType(body.operand(row, 0)), I32))
					throw new InternalError("IR switch value is not I32");
				if (body.auxInt(row, 1) == 0)
					throw new InternalError("IR switch has no targets");
			default:
				throw new InternalError('Unknown IR opcode ${opcode.name()}');
		}
	}

	/**
	 * A call of `intrinsic` (`IrIntrinsic`), named `name`, against the signature it declares: none is a C native but the frame bytes,
	 * which a target may declare as one.
	 */
	static function verifyIntrinsic(intrinsic:IrIntrinsic, name:String, native:Bool, body:IrBody, row:Int, out:IrType,
			objects:IrVerifyObjects):Void {
		var count = body.operandCount(row);
		inline function argumentType(index:Int):IrType
			return body.valueType(body.operand(row, index));
		if (native && intrinsic != IrIntrinsic.FrameBytes)
			throw new InternalError((switch intrinsic {
				case IrIntrinsic.LaneReferencePack, IrIntrinsic.LaneReferenceUnpack: "A lane reference cast";
				default: "A result area intrinsic";
			}) + " is not a C native");
		switch intrinsic {
			case IrIntrinsic.LaneReferencePack, IrIntrinsic.LaneReferenceUnpack:
				if (count != 1)
					throw new InternalError('Wrong lane reference cast arity');
				if (intrinsic == IrIntrinsic.LaneReferencePack ? !IrValueLaneReference.isCarrier(out)
					|| !IrValueLaneReference.canCarry(argumentType(0))
					: !IrValueLaneReference.isCarrier(argumentType(0))
					|| !IrValueLaneReference.canCarry(out))
					throw new InternalError('Invalid lane reference cast');
			case IrIntrinsic.FrameBytes:
				if (count != 1 || !IrVerifier.sameType(argumentType(0), I32) || !IrVerifier.sameType(out, RawPtr))
					throw new InternalError("Invalid frame bytes intrinsic");
			case IrIntrinsic.ResultArea, IrIntrinsic.AreaStore, IrIntrinsic.AreaLoad:
				var expected = intrinsic == IrIntrinsic.ResultArea ? 1 : intrinsic == IrIntrinsic.AreaStore ? 3 : 2;
				if (count != expected)
					throw new InternalError('Wrong result area intrinsic arity for $name');
				var valid = IrVerifier.sameType(argumentType(intrinsic == IrIntrinsic.ResultArea ? 0 : 1), I32)
					&& (intrinsic == IrIntrinsic.ResultArea
					? IrHlFrameStorage.isArea(out) : IrHlFrameStorage.isArea(argumentType(0)))
					&& (intrinsic != IrIntrinsic.AreaStore || IrVerifier.sameType(out, Void))
					&& (intrinsic != IrIntrinsic.AreaLoad || !IrVerifier.sameType(out, Void));
				if (!valid)
					throw new InternalError('Invalid result area intrinsic type for $name');
			case IrIntrinsic.WasmScalarReturn:
				if (!IrVerifier.sameType(out, Void))
					throw new InternalError('Wasm scalar return "$name" must return Void');
			case IrIntrinsic.WasmScalarRethrow:
				if (count != 2 || !IrVerifier.sameType(argumentType(0), Dyn)
					|| !IrVerifier.sameType(argumentType(1), Bool)
					|| !IrVerifier.sameType(out, Void))
					throw new InternalError('Wasm scalar rethrow "$name" must take (Dyn, Bool) -> Void');
			case IrIntrinsic.NotIntrinsic:
		}
	}

	static inline function isInteger(type:IrType):Bool
		return IrVerifier.sameType(type, I32) || IrVerifier.sameType(type, I64);

	/** A call names its target with a symbol and a C native with its name; both are verified by name. */
	static function verifyCall(body:IrBody, row:Int, native:Bool, out:IrType, signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyObjects, interfaces:IrVerifyTable<IrInterface>):Void {
		var name = body.symbol(row).name, count = body.operandCount(row);
		inline function argumentType(index:Int):IrType
			return body.valueType(body.operand(row, index));
		if (IrArrayFactory.isEmptyRequest(name))
			throw new InternalError('The array factory left the empty array request "$name"');
		var intrinsic = body.symbol(row).intrinsic();
		if (intrinsic != IrIntrinsic.NotIntrinsic) {
			verifyIntrinsic(intrinsic, name, native, body, row, out, objects);
			return;
		}
		var signature = signatures.get(name);
		if (signature == null)
			throw new InternalError('Unknown IR call "$name"');
		if (count != signature.arguments.length)
			throw new InternalError('Wrong IR argument count for "$name"');
		for (index in 0...count)
			if (!IrVerifier.compatible(argumentType(index), signature.arguments[index], objects, interfaces))
				throw new InternalError('Wrong IR argument type for "$name" at argument $index: got ${argumentType(index)}, expected ${signature.arguments[index]}');
		if (!IrVerifier.sameType(out, IrTypeTools.valueType(signature.result))
			&& !IrVerifier.trustedNativeResult(name, out, signature.result))
			throw new InternalError('Wrong IR result type for "$name": got ${IrTypeIdentity.text(out)}, expected ${IrTypeIdentity.text(signature.result)}');
	}

	static function requireObject(body:IrBody, value:IrValueId, objects:IrVerifyObjects):IrObject {
		return switch body.valueType(value) {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.shapeById(body.valueSymbolId(value));
				if (object == null)
					throw new InternalError('Unknown IR object "$name"');
				object;
			default: throw new InternalError('IR value $value is not an object');
		};
	}

	static function isObjectType(type:IrType, name:String):Bool
		return switch type {
			case Obj(valueSym): var value = valueSym.name();
				value == name;
			default: false;
		};

	static function isEnumType(type:IrType, name:String, enums:IrVerifyTable<IrEnum>):Bool
		return switch type {
			case Enum(valueSym): var value = valueSym.name();
				value == name && enums.exists(name);
			case EnumTag(valueSym): var value = valueSym.name();
				value == name && enums.exists(name);
			default: false;
		};

	/**
	 * Requires that `type` is an object whose first fields, its root class's, are a base pointer and a length: the runtime
	 * reads a span by their offsets (HashLink's `vspan`), and the typer makes span reads only of `runtime.memory.Span`.
	 */
	static function expectSpan(type:IrType, symbol:SymbolId, objects:IrVerifyObjects):Void {
		var name = switch type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: throw new InternalError('IR span read of a value of type $type, which is no object');
		};
		var root = objects.whole.getById(symbol);
		while (root != null && root.base != null)
			root = objects.whole.get(root.base);
		if (root == null)
			throw new InternalError('IR span read of "$name", whose classes are not all declared');
		var fields = root.fields;
		if (fields.length < 3 || fields[0].name != "base" || !IrVerifier.sameType(fields[0].type, RawPtr)
			|| fields[1].name != "length" || !IrVerifier.sameType(fields[1].type, I32) || fields[2].name != "owner"
			|| !IrVerifier.sameType(fields[2].type, RawPtr))
			throw new InternalError('IR span read of "$name", which does not begin with base:RawPtr, length:Int and owner:RawPtr as a span does');
	}

	static function findField(object:IrObject, name:String, objects:IrVerifyObjects):Null<IrObjectField> {
		var own = objects.field(object, name);
		if (own != null)
			return own;
		var baseName = object.base;
		if (baseName != null && objects.declared(baseName)) {
			var base = objects.shape(baseName);
			if (base != null)
				return findField(base, name, objects);
		}
		return null;
	}

	/** The signature of the topmost declaration of `name` at or above `objectName`: the physical signature of its slot. */
	static function sameFunctionSlotSignature(a:IrFunction, b:IrFunction):Bool {
		if (a.arguments.length != b.arguments.length || !IrVerifier.sameType(a.result, b.result))
			return false;
		for (index in 1...a.arguments.length)
			if (!IrVerifier.sameType(a.arguments[index].type, b.arguments[index].type))
				return false;
		return true;
	}

	static function slotSignature(objects:IrObjectTable, objectName:String, name:String,
			signature:(String) -> Null<IrSignature>):Null<IrSignature> {
		var found:Null<IrSignature> = null,
			current = objects.get(objectName);
		while (current != null) {
			for (method in current.methods)
				if (method.name == name) {
					var declared = signature(method.functionName.name);
					if (declared != null)
						found = declared;
				}
			current = current.base == null ? null : objects.get(current.base);
		}
		return found;
	}

	/** Whether two methods of one slot agree on everything but their receivers, which are each declaration's own class. */
	static function sameSlotSignature(a:{arguments:Array<IrType>, result:IrType, kind:IrFunctionKind},
			b:{
				arguments:Array<IrType>,
				result:IrType,
				kind:IrFunctionKind
			}):Bool {
		if (a.arguments.length != b.arguments.length || !IrVerifier.sameType(a.result, b.result))
			return false;
		for (index in 1...a.arguments.length)
			if (!IrVerifier.sameType(a.arguments[index], b.arguments[index]))
				return false;
		return true;
	}

	static function findMethodFunction(object:IrObject, name:String, objects:IrVerifyObjects):Null<String> {
		for (method in object.methods)
			if (method.name == name)
				return method.functionName.name;
		var baseName = object.base;
		if (baseName == null || !objects.declared(baseName))
			return null;
		var base = objects.shape(baseName);
		return base == null ? null : findMethodFunction(base, name, objects);
	}

	static function methodSignature(type:IrType, receiverSymbol:SymbolId, name:String,
			signatures:IrVerifyTable<IrSignature>,
			objects:IrVerifyObjects,
			interfaces:IrVerifyTable<IrInterface>):Null<{
				arguments:Array<IrType>,
				result:IrType,
				kind:IrFunctionKind
			}> {
		return switch type {
			case Obj(objectNameSym): var objectName = objectNameSym.name();
				var object = objects.shapeById(receiverSymbol);
				if (object == null)
					throw new InternalError('Unknown IR object "$objectName"');
				var functionName = findMethodFunction(object, name, objects);
				if (functionName == null || !signatures.exists(functionName)) null;
				else signatures.get(functionName);
			case Virtual(interfaceNameSym): var interfaceName = interfaceNameSym.name();
				var interfaceDecl = interfaces.getById(receiverSymbol);
				if (interfaceDecl == null) null;
				else {
					var method = findInterfaceMethod(interfaceDecl, name, interfaces);
					if (method == null)
						null;
					else {
						var arguments:Array<IrType> = [Virtual(SymbolTable.intern(interfaceName))];
						arguments = arguments.concat(method.arguments);
						{
							arguments: arguments, result: method.result, kind: Ordinary
						};
					}
				}
			default: null;
		};
	}

	static function findInterfaceMethod(interfaceDecl:IrInterface, name:String,
			interfaces:IrVerifyTable<IrInterface>):Null<IrInterfaceMethod> {
		for (method in interfaceDecl.methods)
			if (method.name == name)
				return method;
		for (base in interfaceDecl.bases) {
			var baseDecl = interfaces.get(base);
			if (baseDecl != null) {
				var found = findInterfaceMethod(baseDecl, name, interfaces);
				if (found != null)
					return found;
			}
		}
		return null;
	}

	static function requireObjectType(type:IrType, objects:IrVerifyObjects):IrObject {
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.shape(name);
				if (object == null)
					throw new InternalError('Unknown IR object "$name"');
				object;
			default: throw new InternalError("IR method receiver is not an object");
		};
	}
}
