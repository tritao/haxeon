package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmFunctionMemo;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmValueLayout;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBodyCursor;
import compiler.ir.IrBodyEdit;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.IrVerifier;
import compiler.ir.analysis.IrReachability;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrValuePhiScalarization;
import runtime.NumberText;
import runtime.ValueText;
import std.text.StringBuilder;

/** Source signature retained while a direct function uses scalar Wasm parameters and results. */
typedef WasmScalarSignature = {
	final arguments:Array<IrType>;
	final result:IrType;
	final mutatesReceiver:Bool;
	final throwsReceiver:Bool;
	final receiverId:Int;
}

typedef WasmScalarVirtualTarget = {
	final typeName:String;
	final clone:String;
}
typedef WasmScalarVirtual = {
	final signature:WasmScalarSignature;
	final targets:Array<WasmScalarVirtualTarget>;
}

/** Expands direct value calls before field flattening. Dynamic and method boundaries retain their reference ABI. */
class WasmScalarAbi {
	public static inline final RETURN_MARKER = compiler.ir.IrIntrinsic.WASM_SCALAR_RETURN;
	public static inline final RESULT_FIELD_PREFIX = "$wasm:scalar-result:";
	public static inline final RETHROW_MARKER = compiler.ir.IrIntrinsic.WASM_SCALAR_RETHROW;

	public final signatures:SymbolMap<WasmScalarSignature> = new SymbolMap();

	/** Function types whose typed closure calls use the scalar ABI without an adapter. */
	public final scalarClosures:SymbolMap<Bool> = new SymbolMap();

	public final scalarVirtuals:SymbolMap<WasmScalarVirtual> = new SymbolMap();

	final program:IrProgram;
	final values:WasmValueLayout;
	final objects:SymbolMap<IrObject>;
	final methodClones:SymbolMap<String> = new SymbolMap();
	final receiverSafe:SymbolMap<Bool> = new SymbolMap();
	final valueMethods:SymbolMap<Bool> = new SymbolMap();
	final directClones:SymbolMap<String> = new SymbolMap();
	final originals:SymbolMap<IrFunction>;
	final roots:Array<String>;
	final planningBoundaries:Bool;
	final boundariesAdapted:Bool;

	/** What `splitIslandJoins` works with, made when a function first needs it. */
	var joinObjects:Null<IrObjectTable> = null;

	final joinScratch = new IrPassScratch();

	public function new(program:IrProgram, ?exports:Array<String>, planningBoundaries:Bool = false,
			boundariesAdapted:Bool = false, planClosures:Bool = true, ?knownValues:WasmValueLayout) {
		this.program = program;
		this.planningBoundaries = planningBoundaries;
		this.boundariesAdapted = boundariesAdapted;
		values = knownValues != null ? knownValues : new WasmValueLayout(program);
		objects = values.objectMap();
		var hasValueObjects = false;
		for (object in program.objects)
			if (object.isValue) {
				hasValueObjects = true;
				break;
			}
		originals = new SymbolMap<IrFunction>();
		roots = exports == null ? [] : exports.copy();
		if (!hasValueObjects)
			return;
		for (fn in program.functions)
			originals.set(fn.symbol.symbolId(), fn);
		var instanceMethods = new SymbolMap<Bool>();
		for (object in program.objects)
			if (object.isValue) {
				for (method in object.methods)
					instanceMethods.set(method.functionName.symbolId(), true);
			}
		for (fn in program.functions)
			if (isUnlistedValueMethod(fn))
				instanceMethods.set(fn.symbol.symbolId(), true);
		// An optional-flow clone of a value method still mutates its receiver. Treating it as an ordinary
		// direct function would pass the receiver by value and silently discard its writes.
		for (fn in program.functions)
			switch fn.kind {
				case OptionalScalar(original, _) if (instanceMethods.exists(SymbolTable.intern(original))):
					instanceMethods.set(fn.symbol.symbolId(), true);
				default:
			}
		for (fn in program.functions) {
			var declared = compiler.ir.passes.scalars.IrScalarAbiEligibility.permits(fn.kind, true)
				&& !instanceMethods.exists(fn.symbol.symbolId());
			if (!declared)
				continue;
			var args = [for (argument in fn.arguments) argument.type],
				hasValue = values.isValue(fn.result),
				safe = scalarizable(fn.result);
			for (argument in args) {
				if (values.isValue(argument))
					hasValue = true;
				if (!scalarizable(argument))
					safe = false;
			}
			if (hasValue && safe) {
				var name = "$wasm:scalar-function:" + fn.name.byteLength() + ":" + fn.name;
				directClones.set(fn.symbol.symbolId(), name);
				signatures.set(SymbolTable.intern(name), {
					arguments: args,
					result: fn.result,
					mutatesReceiver: false,
					throwsReceiver: false,
					receiverId: -1
				});
			}
		}
		// Boundary planning only needs `scalarClosures` (which reads `directClones` and `values`, not method clones or virtuals).
		if (planningBoundaries) {
			if (planClosures)
				planScalarClosures();
			return;
		}
		var methodNames:Array<String> = [];
		for (object in program.objects)
			if (object.isValue) {
				for (method in object.methods)
					methodNames.push(method.functionName.name);
			}
		for (fn in program.functions)
			if (isUnlistedValueMethod(fn))
				methodNames.push(fn.name);
		for (fn in program.functions)
			if ((switch fn.kind {
				case OptionalScalar(_, _): true;
				default: false;
			}) && instanceMethods.exists(fn.symbol.symbolId()))
				methodNames.push(fn.name);
		for (name in methodNames)
			valueMethods.set(SymbolTable.intern(name), true);
		var candidates = new SymbolMap<Bool>();
		for (name in methodNames) {
			var fn = originalOf(name);
			if (fn == null || fn.arguments.length == 0 || !values.isValue(fn.arguments[0].type)
				|| !scalarizable(fn.result))
				continue;
			var safe = true;
			for (argument in fn.arguments)
				if (!scalarizable(argument.type))
					safe = false;
			if (safe)
				candidates.set(fn.symbol.symbolId(), true);
		}
		// A scalar method must not publish a reference to its receiver. Starting with every candidate handles recursion.
		var changed = true;
		while (changed) {
			changed = false;
			for (name in methodNames) {
				var id = SymbolTable.intern(name);
				if (candidates.exists(id)) {
					var fn = originalOf(name);
					if (fn == null || !receiverDoesNotEscape(fn.encodedBody(), candidates)) {
						candidates.remove(id);
						changed = true;
					}
				}
			}
		}
		var safeCandidates = new SymbolMap<Bool>();
		for (name in methodNames) {
			var id = SymbolTable.intern(name);
			if (candidates.exists(id))
				safeCandidates.set(id, true);
		}
		changed = true;
		while (changed) {
			changed = false;
			for (name in methodNames) {
				var id = SymbolTable.intern(name);
				if (safeCandidates.exists(id)) {
					var fn = originalOf(name);
					if (fn == null || !safeReceiver(fn.encodedBody(), safeCandidates)) {
						safeCandidates.remove(id);
						changed = true;
					}
				}
			}
		}
		for (name in methodNames) {
			var id = SymbolTable.intern(name);
			if (safeCandidates.exists(id))
				receiverSafe.set(id, true);
		}
		var throwing = new SymbolMap<Bool>();
		for (name in methodNames) {
			var id = SymbolTable.intern(name);
			if (candidates.exists(id)) {
				var fn = originalOf(name);
				if (!safeCandidates.exists(id) || (fn != null && directlyThrows(fn.encodedBody())))
					throwing.set(id, true);
			}
		}
		changed = true;
		while (changed) {
			changed = false;
			for (name in methodNames) {
				var id = SymbolTable.intern(name);
				if (candidates.exists(id) && !throwing.exists(id)) {
					var fn = originalOf(name);
					if (fn != null && callsThrowingMethod(fn.encodedBody(), throwing)) {
						throwing.set(id, true);
						changed = true;
					}
				}
			}
		}
		for (name in methodNames) {
			var id = SymbolTable.intern(name);
			if (candidates.exists(id) && !methodClones.exists(id)) {
				var fn = originalOf(name);
				if (fn == null)
					throw new InternalError('Missing scalar method "$name"');
				var args = [for (argument in fn.arguments) argument.type],
					clone = "$wasm:scalar-method:" + name.byteLength() + ":" + name;
				methodClones.set(id, clone);
				signatures.set(SymbolTable.intern(clone), {
					arguments: args,
					result: fn.result,
					mutatesReceiver: true,
					throwsReceiver: throwing.exists(id),
					receiverId: fn.arguments[0].id
				});
			}
		}
		planScalarVirtuals();
		if (planClosures)
			planScalarClosures();
	}

	/**
	 * Whether `fn` is a value's method that its class's table does not name: a specialization, a method with a default that a value
	 * cannot leave out, whose table entry is the one that fills it (`DefaultArgumentsEntry`), or the copy of either that takes its
	 * nullable scalars, structs or fresh arguments split, also when the method itself was pruned since every caller has a copy. Its writes to the receiver are the caller's to see, as those of a method in the table are.
	 */
	function isUnlistedValueMethod(fn:IrFunction):Bool
		return switch fn.kind {
			case Ordinary, GenericSpecialization(_), DefaultArgumentsEntry, NullableScalarArguments(_),
				FreshArguments(_),
				OptionalScalar(_, _):
				fn.arguments.length > 0 && fn.arguments[0].name == "this" && values.isValue(fn.arguments[0].type);
			default: false;
		};

	function scalarizable(type:IrType):Bool {
		if (!values.isValue(type))
			return true;
		for (slot in values.leaves(type))
			if (slot.isPresence)
				return false;
		return true;
	}

	public static function virtualKey(receiver:IrType, method:String):String
		return ValueText.of(receiver) + ":" + method.byteLength() + ":" + method;

	function planScalarVirtuals():Void {
		var index = IrProgramIndex.of(program), seen = new SymbolMap<Bool>();
		for (fn in program.functions) {
			var body = fn.encodedBody();
			for (row in body.rows()) {
				if (body.opcode(row) != IrOpcode.MethodCall)
					continue;
				var receiver = body.valueType(body.operand(row, 0));
				if (values.isValue(receiver))
					continue;
				var method = body.symbol(row).name, keyId = SymbolTable.intern(virtualKey(receiver, method));
				if (seen.exists(keyId))
					continue;
				seen.set(keyId, true);
				var possible:std.collections.ReadonlyArray<IrObject> = switch receiver {
					case Obj(nameSym): var name = nameSym.name();
						index.subtypesOf(name);
					case Virtual(nameSym): var name = nameSym.name();
						index.implementorsOf(name);
					default: [];
				};
				var targets:Array<WasmScalarVirtualTarget> = [],
					arguments:Null<Array<IrType>> = null,
					result:IrType = body.valueType(body.output(row)),
					valid = possible.length > 0,
					hasValue = values.isValue(result);
				for (object in possible) {
					if (object.isValue) {
						valid = false;
						break;
					}
					var original = index.findMethod(object.name, method),
						clone = original == null ? null : directClones.get(SymbolTable.intern(original)),
						target = original == null ? null : originalOf(original);
					if (clone == null || target == null) {
						valid = false;
						break;
					}
					if (target.arguments.length == 0 || !IrVerifier.sameType(target.result, result)) {
						valid = false;
						break;
					}
					var params = [for (argument in target.arguments.slice(1)) argument.type];
					if (arguments == null)
						arguments = params;
					else if (arguments.length != params.length) {
						valid = false;
						break;
					} else
						for (position in 0...params.length)
							if (!IrVerifier.sameType(arguments[position], params[position]))
								valid = false;
					for (type in params)
						if (values.isValue(type))
							hasValue = true;
					var cloneName:String = clone;
					targets.push({typeName: object.name, clone: cloneName});
				}
				if (valid && hasValue && arguments != null) {
					var signatureArgs:Array<IrType> = arguments;
					targets.sort((left, right) -> depth(right.typeName) - depth(left.typeName));
					scalarVirtuals.set(keyId, {
						signature: {
							arguments: signatureArgs,
							result: result,
							mutatesReceiver: false,
							throwsReceiver: false,
							receiverId: -1
						},
						targets: targets
					});
				}
			}
		}
	}

	inline function objectOf(name:String):Null<IrObject> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : objects.get(id);
	}

	inline function originalOf(name:String):Null<IrFunction> {
		var id = SymbolTable.known(name);
		return id.isNone() ? null : originals.get(id);
	}

	function depth(name:String):Int {
		var result = 0, current:Null<String> = name;
		while (current != null) {
			var object = objectOf(current);
			if (object == null)
				break;
			result++;
			current = object.base;
		}
		return result;
	}

	/** Keep closure casts and Dynamic calls on their existing boxed adapter ABI. */
	function planScalarClosures():Void {
		var candidates = new SymbolMap<Bool>(),
			excluded = new SymbolMap<Bool>(),
			castArities:Map<Int, Bool> = [],
			entry = WasmModuleSupport.mainOf(program);
		if (WasmModuleSupport.hasFunction(program, "__init"))
			roots.push("__init");
		var reachable = IrReachability.withGeneratedRuntimeRoots(program, entry, roots);
		// A kept function is still internal; retention alone is not a host ABI boundary.
		for (fn in program.functions)
			if (fn.name == entry || (!planningBoundaries && (roots.indexOf(fn.name) >= 0 || fn.retention == Expose))) {
				for (argument in fn.arguments)
					if (closureArity(argument.type) >= 0)
						excluded.set(SymbolTable.intern(closureKey(argument.type)), true);
				if (closureArity(fn.result) >= 0)
					excluded.set(SymbolTable.intern(closureKey(fn.result)), true);
			}
		for (native in program.natives) {
			// The receiver query only inspects the closure target and cannot call or retain its argument.
			if (native.symbol == "__closure_receiver_if_match")
				continue;
			for (argument in native.arguments)
				if (closureArity(argument) >= 0)
					excluded.set(SymbolTable.intern(closureKey(argument)), true);
			if (closureArity(native.result) >= 0)
				excluded.set(SymbolTable.intern(closureKey(native.result)), true);
		}
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var body = fn.encodedBody();
				for (row in body.rows())
					switch body.opcode(row) {
						case IrOpcode.StaticClosure:
							var type = body.valueType(body.output(row));
							if (noteClosure(type, candidates) && !directClones.exists(body.symbol(row).symbolId()))
								excluded.set(SymbolTable.intern(closureKey(type)), true);
						case IrOpcode.InstanceClosure:
							var type = body.valueType(body.output(row));
							if (noteClosure(type, candidates)
								&& (values.isValue(body.valueType(body.operand(row, 0)))
								|| !directClones.exists(body.symbol(row).symbolId())))
								excluded.set(SymbolTable.intern(closureKey(type)), true);
						case IrOpcode.CallClosure:
							var closure = body.valueType(body.operand(row, 0));
							if (closure.match(Dyn)) {
								if (!planningBoundaries && !boundariesAdapted)
									castArities.set(body.operandCount(row) - 1, true);
							} else
								noteClosure(closure, candidates);
						case IrOpcode.SafeCast:
							var output = body.valueType(body.output(row)),
								input = body.valueType(body.operand(row, 0)),
								targetArity = closureArity(output),
								sourceArity = closureArity(input);
							if (planningBoundaries || boundariesAdapted) {
								if (targetArity >= 0) {
									if (planningBoundaries && input.match(Dyn))
										noteClosure(output, candidates);
									else
										excluded.set(SymbolTable.intern(closureKey(output)), true);
								}
								if (sourceArity >= 0)
									excluded.set(SymbolTable.intern(closureKey(input)), true);
							} else {
								if (targetArity >= 0)
									castArities.set(targetArity, true);
								if (sourceArity >= 0)
									castArities.set(sourceArity, true);
							}
						case IrOpcode.ToDyn:
							if (!planningBoundaries && closureArity(body.valueType(body.operand(row, 0))) >= 0)
								excluded.set(SymbolTable.intern(closureKey(body.valueType(body.operand(row, 0)))),
									true);
						default:
					}
			}
		for (fn in program.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var body = fn.encodedBody();
				for (row in body.rows())
					switch body.opcode(row) {
						// A phi's inputs are checked against its own type, and a terminator's operand against what it leaves to.
						case IrOpcode.Phi:
							var output = body.valueType(body.output(row));
							for (index in 0...body.operandCount(row)) {
								var input = body.valueType(body.operand(row, index));
								if (closureArity(input) >= 0 && !IrVerifier.sameType(input, output))
									excluded.set(SymbolTable.intern(closureKey(input)), true);
							}
						case IrOpcode.Return:
							var value = body.valueType(body.operand(row, 0));
							if (closureArity(value) >= 0 && !IrVerifier.sameType(value, fn.result))
								excluded.set(SymbolTable.intern(closureKey(value)), true);
						case IrOpcode.Throw, IrOpcode.Rethrow:
							var value = body.valueType(body.operand(row, 0));
							if (closureArity(value) >= 0)
								excluded.set(SymbolTable.intern(closureKey(value)), true);
						case IrOpcode.Jump, IrOpcode.Branch, IrOpcode.Switch, IrOpcode.Unreachable:
						default:
							for (index in 0...body.operandCount(row)) {
								var input = body.operand(row, index);
								if (closureArity(body.valueType(input)) >= 0 && !safeClosureUse(body, row, input))
									excluded.set(SymbolTable.intern(closureKey(body.valueType(input))), true);
							}
					}
			}
		for (keyId in candidates.keys())
			if (!excluded.exists(keyId))
				scalarClosures.set(keyId, true);
		if (!Maps.isEmpty(castArities)) {
			// Cast adapters can receive any created signature of the same arity.
			var remove:Array<compiler.core.Symbol.SymbolId> = [];
			for (fn in program.functions)
				if (reachable.exists(fn.symbol.symbolId())) {
					var body = fn.encodedBody();
					for (row in body.rows())
						switch body.opcode(row) {
							case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
								var type = body.valueType(body.output(row));
								if (castArities.exists(closureArity(type)))
									remove.push(SymbolTable.intern(closureKey(type)));
							case IrOpcode.CallClosure:
								var type = body.valueType(body.operand(row, 0));
								if (castArities.exists(closureArity(type)))
									remove.push(SymbolTable.intern(closureKey(type)));
							default:
						}
				}
			for (keyId in remove)
				scalarClosures.remove(keyId);
		}
	}

	/** Whether row `row` of `body` reads the closure `value` where the scalar callable ABI keeps its meaning. */
	function safeClosureUse(body:IrBody, row:Int, value:IrValueId):Bool {
		var type = body.valueType(value), id:Int = value;
		return switch body.opcode(row) {
			case IrOpcode.ToDyn if (planningBoundaries && (body.operand(row, 0):Int) == id): true;
			// A null check reads only whether the closure is there, as a checked cast to a function type does (ADR 0041).
			case IrOpcode.NullCheck: true;
			case IrOpcode.Call:
				var sym = body.symbol(row),
					name = sym.name,
					target = originals.get(sym.symbolId()),
					expected:Null<Array<IrType>> = target == null ? null : [for (arg in target.arguments) arg.type];
				if (expected == null)
					for (native in program.natives)
						if (native.name == name)
							expected = native.arguments;
				if (expected == null) false;
				else {
					var count = body.operandCount(row), safe = count == expected.length;
					if (safe)
						for (index in 0...count)
							if ((body.operand(row, index):Int) == id && !IrVerifier.sameType(type, expected[index]))
								safe = false;
					safe;
				}
			case IrOpcode.MethodCall:
				// A typed virtual call transports the same closure reference. Its scalar callable ABI is safe
				// only when every possible implementation accepts the exact declared signature at that position.
				var index = IrProgramIndex.of(program),
					targets:std.collections.ReadonlyArray<compiler.ir.Ir.IrObject> =
						switch body.valueType(body.operand(row,
						0)) {
							case Obj(nameSym): index.subtypesOf(nameSym.name());
							case Virtual(nameSym): index.implementorsOf(nameSym.name());
							default: [];
						},
							method = body.symbol(row).name,
							count = body.operandCount(row) - 1,
							safe = targets.length > 0;
				for (object in targets) {
					var name = index.findMethod(object.name, method),
						target = name == null ? null : originalOf(name);
					if (target == null || target.arguments.length != count + 1) {
						safe = false;
						break;
					}
					for (position in 0...count)
						if ((body.operand(row, position + 1):Int) == id
							&& !IrVerifier.sameType(type, target.arguments[position + 1].type))
							safe = false;
				}
				safe;
			case IrOpcode.CallClosure:
				switch closureFunction(body.valueType(body.operand(row, 0))) {
					case Function(expected, _):
						var count = body.operandCount(row) - 1, safe = expected.length == count;
						if (safe)
							for (index in 0...count)
								if ((body.operand(row, index + 1):Int) == id
									&& !IrVerifier.sameType(type, expected[index]))
									safe = false;
						safe;
					default: false;
				}
			case IrOpcode.FieldSet if ((body.operand(row, 1):Int) == id):
				var field = lookupField(body.valueType(body.operand(row, 0)), body.symbol(row).name);
				field != null && IrVerifier.sameType(type, IrTypeTools.valueType(field.type));
			case IrOpcode.ArraySet if ((body.operand(row, 2):Int) == id):
				switch body.valueType(body.operand(row, 0)) {
					case Array(element): IrVerifier.sameType(type, element);
					default: false;
				}
			case IrOpcode.GlobalSet if ((body.operand(row, 0):Int) == id):
				var name = body.symbol(row).name, safe = false;
				for (field in program.staticFields)
					if (field.name == name)
						safe = IrVerifier.sameType(type, IrTypeTools.valueType(field.type));
				safe;
			case IrOpcode.Equal: true;
			default: false;
		};
	}

	function lookupField(type:IrType, name:String):Null<IrObjectField> {
		var owner:Null<String> = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: null;
		};
		while (owner != null) {
			var object = objectOf(owner);
			if (object == null)
				return null;
			for (field in object.fields)
				if (field.name == name)
					return field;
			owner = object.base;
		}
		return null;
	}

	function noteClosure(type:IrType, candidates:SymbolMap<Bool>):Bool {
		var signature = closureFunction(type);
		if (signature == null)
			return false;
		return switch signature {
			case Function(arguments, result): var hasValue = values.isValue(result),
				safe = scalarizable(result);
				for (argument in arguments) {
					if (values.isValue(argument))
						hasValue = true;
					if (!scalarizable(argument))
						safe = false;
				}
				if (hasValue && safe) candidates.set(SymbolTable.intern(IrTypeIdentity.text(signature)), true);
				hasValue && safe;
			default: false;
		};
	}

	/** Exclusions and candidates identify the same signature even when a boundary is nullable. */
	static function closureKey(type:IrType):String {
		var signature = closureFunction(type);
		return IrTypeIdentity.text(signature == null ? type : signature);
	}

	static function closureArity(type:IrType):Int
		return switch closureFunction(type) {
			case Function(arguments, _): arguments.length;
			default: -1;
		};

	static function closureFunction(type:IrType):Null<IrType>
		return switch type {
			case Function(_, _): type;
			case Nullable(inner): switch inner {
					case Function(_, _): inner;
					default: null;
				};
			default: null;
		};

	/** Whether `row` is the null check of a struct, which is never null: it reads no place, and `rewriteBody` drops it. */
	function checksValue(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.NullCheck
			&& values.isValue(body.valueType(body.operand(row, 0)));

	/** The receiver may be scalarized when no reference to its place escapes the method. */
	function receiverDoesNotEscape(body:IrBody, candidates:SymbolMap<Bool>):Bool {
		var aliases:Map<Int, Bool> = [(body.argument(0):Int) => true], changed = true;
		while (changed) {
			changed = false;
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.FieldGet) {
					var out:Int = body.output(row);
					if (aliases.exists(body.operand(row, 0)) && values.isValue(body.valueType(body.output(row)))
						&& !aliases.exists(out)) {
						aliases.set(out, true);
						changed = true;
					}
				}
		}
		for (row in body.rows()) {
			var opcode = body.opcode(row), touches = false;
			for (index in 0...body.operandCount(row))
				if (aliases.exists(body.operand(row, index)))
					touches = true;
			if (!touches)
				continue;
			switch opcode {
				case IrOpcode.FieldGet if (aliases.exists(body.operand(row, 0))):
				case IrOpcode.NullCheck if (checksValue(body, row)):
				case IrOpcode.FieldSet if (aliases.exists(body.operand(row, 0))):
					if (aliases.exists(body.operand(row, 1))) {
						var declared = lookupField(body.valueType(body.operand(row, 0)), body.symbol(row).name);
						if (declared == null || !values.isValue(declared.type))
							return false;
					}
				case IrOpcode.Call if (candidates.exists(body.symbol(row).symbolId())
					&& aliases.exists(body.operand(row, 0))):
					for (index in 1...body.operandCount(row))
						if (aliases.exists(body.operand(row, index)))
							return false;
				case IrOpcode.MethodCall if (aliases.exists(body.operand(row, 0))):
					var target = resolveMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name);
					if (target == null || !candidates.exists(SymbolTable.intern(target)))
						return false;
					for (index in 1...body.operandCount(row))
						if (aliases.exists(body.operand(row, index)))
							return false;
				// A phi, a terminator or any other row that reads the receiver publishes it.
				default:
					return false;
			}
		}
		return true;
	}

	/** A receiver can be written back at return when no callback can observe its intermediate state. */
	function safeReceiver(body:IrBody, candidates:SymbolMap<Bool>):Bool {
		// `results` are what calls on the scalar ABI returned: the function's own values, put together from lanes, so reading one
		// (as a defaults entry reads its body's nullable struct to return it) runs nothing and shows no place.
		var aliases:Map<Int, Bool> = [], results:Map<Int, Bool> = [], changed = true;
		for (index in 0...body.argumentCount())
			if (values.isValue(body.valueType(body.argument(index))))
				aliases.set(body.argument(index), true);
		while (changed) {
			changed = false;
			for (row in body.rows()) {
				var out:Int = body.output(row);
				var grows = switch body.opcode(row) {
					case IrOpcode.ValueInit: true;
					case IrOpcode.FieldGet: aliases.exists(body.operand(row, 0));
					default: false;
				};
				if (grows && values.isValue(body.valueType(body.output(row))) && !aliases.exists(out)) {
					aliases.set(out, true);
					changed = true;
				}
				var ownResult = switch body.opcode(row) {
					case IrOpcode.Call: candidates.exists(body.symbol(row).symbolId());
					case IrOpcode.FieldGet: results.exists(body.operand(row, 0));
					default: false;
				};
				if (ownResult && body.output(row).exists() && values.isValue(body.valueType(body.output(row)))
					&& !results.exists(out)) {
					results.set(out, true);
					changed = true;
				}
			}
		}
		for (block in 0...body.blockCount()) {
			if (body.terminatorRow(block) < 0)
				return false;
			var row = body.firstRow(block);
			while (row >= 0) {
				if (!safeReceiverRow(body, row, aliases, results, candidates))
					return false;
				row = body.nextRow(row);
			}
		}
		return true;
	}

	function safeReceiverRow(body:IrBody, row:Int, aliases:Map<Int, Bool>, results:Map<Int, Bool>,
			candidates:SymbolMap<Bool>):Bool {
		switch body.opcode(row) {
			case IrOpcode.Phi:
				for (index in 0...body.operandCount(row))
					if (aliases.exists(body.operand(row, index)))
						return false;
			case IrOpcode.FieldGet, IrOpcode.FieldSet if (aliases.exists(body.operand(row, 0))):
			case IrOpcode.FieldGet if (results.exists(body.operand(row, 0))):
			case IrOpcode.ValueInit if (values.isValue(body.valueType(body.output(row)))):
			case IrOpcode.NullCheck if (checksValue(body, row)):
			case IrOpcode.Call if (candidates.exists(body.symbol(row).symbolId()) && body.operandCount(row) > 0
				&& aliases.exists(body.operand(row, 0))):
			case IrOpcode.MethodCall if (aliases.exists(body.operand(row, 0))):
				var target = resolveMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name);
				if (target == null || !candidates.exists(SymbolTable.intern(target)))
					return false;
			case IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat, IrOpcode.ConstString,
				IrOpcode.ConstBool,
				IrOpcode.ConstNull, IrOpcode.ToDyn, IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd,
				IrOpcode.BitXor, IrOpcode.BitOr, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight,
				IrOpcode.Less, IrOpcode.LessEqual, IrOpcode.Equal, IrOpcode.IntToFloat, IrOpcode.IntToInt64,
				IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat, IrOpcode.FloatToFloat, IrOpcode.FloatUnary,
				IrOpcode.RefEqual, IrOpcode.BitCast, IrOpcode.StringLength, IrOpcode.StringByteAt,
				IrOpcode.Select, IrOpcode.UnsignedLess,
				IrOpcode.UnsignedLessEqual, IrOpcode.UnsignedToFloat:
				for (index in 0...body.operandCount(row))
					if (aliases.exists(body.operand(row, index)))
						return false;
			case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch:
			case IrOpcode.Branch, IrOpcode.Switch if (aliases.exists(body.operand(row, 0))):
				return false;
			case IrOpcode.Return, IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Branch, IrOpcode.Switch, IrOpcode.Jump:
			default:
				return false;
		}
		return true;
	}

	static function directlyThrows(body:IrBody):Bool {
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.Throw || body.opcode(row) == IrOpcode.Rethrow)
				return true;
		return false;
	}

	function callsThrowingMethod(body:IrBody, throwing:SymbolMap<Bool>):Bool {
		for (row in body.rows())
			switch body.opcode(row) {
				case IrOpcode.Call if (throwing.exists(body.symbol(row).symbolId())):
					return true;
				case IrOpcode.MethodCall:
					var receiver = body.valueType(body.operand(row, 0)),
						target = values.isValue(receiver) ? resolveMethod(receiver, body.symbol(row).name) : null;
					if (target != null && throwing.exists(SymbolTable.intern(target)))
						return true;
				default:
			}
		return false;
	}

	/**
	 * Values without an exposed place can defer receiver writes across a reentrant method call: the function's own arguments and
	 * the values it makes, which a call on the scalar ABI does too, as it puts the result together from its lanes. Whether a
	 * method call is on that ABI depends on its receiver's isolation, so those results are added until no call gives another.
	 */
	function isolatedValues(body:IrBody):Map<Int, Bool> {
		var made:Map<Int, Bool> = [], result = isolatedAmong(body, made), changed = true;
		while (changed) {
			changed = false;
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.Call | IrOpcode.MethodCall if (body.output(row).exists()
						&& !made.exists(body.output(row))
						&& values.isValue(body.valueType(body.output(row)))
						&& (body.opcode(row) == IrOpcode.Call || values.isValue(body.valueType(body.operand(row, 0))))
						&& scalarCallee(body, row, result) != null):
						made.set(body.output(row), true);
						changed = true;
					default:
				}
			if (changed)
				result = isolatedAmong(body, made);
		}
		return result;
	}

	/** `isolatedValues`, with `made` the call results known to be the function's own. */
	function isolatedAmong(body:IrBody, made:Map<Int, Bool>):Map<Int, Bool> {
		var roots:Map<Int, Int> = [], valid:Map<Int, Bool> = [], changed = true;
		var bodyId = SymbolTable.known(body.name);
		var isValueMethod = !bodyId.isNone() && valueMethods.exists(bodyId);
		for (index in 0...body.argumentCount()) {
			var argument = body.argument(index), id:Int = argument;
			if (values.isValue(body.valueType(argument))
				&& !(body.valueName(argument) == "this" && isValueMethod)) {
				roots.set(id, id);
				valid.set(id, true);
			}
		}
		for (row in body.rows())
			if (body.opcode(row) == IrOpcode.ValueInit && values.isValue(body.valueType(body.output(row)))) {
				var out:Int = body.output(row);
				roots.set(out, out);
				valid.set(out, true);
			}
		for (id in made.keys()) {
			roots.set(id, id);
			valid.set(id, true);
		}
		while (changed) {
			changed = false;
			for (row in body.rows())
				if (body.opcode(row) == IrOpcode.FieldGet) {
					var root = roots.get(body.operand(row, 0)), out:Int = body.output(row);
					if (root != null && values.isValue(body.valueType(body.output(row))) && !roots.exists(out)) {
						roots.set(out, root);
						changed = true;
					}
				}
		}
		for (row in body.rows()) {
			var opcode = body.opcode(row);
			switch opcode {
				case IrOpcode.Phi:
					for (index in 0...body.operandCount(row)) {
						var input:Int = body.operand(row, index);
						var root = roots.get(input);
						if (root != null)
							valid.set(root, false);
					}
					continue;
				// A value returned whole is written back by its caller; one thrown or branched on is published.
				case IrOpcode.Return, IrOpcode.Jump, IrOpcode.Unreachable:
					continue;
				case IrOpcode.Throw, IrOpcode.Rethrow, IrOpcode.Branch, IrOpcode.Switch:
					var value:Int = body.operand(row, 0);
					var root = roots.get(value);
					if (root != null)
						valid.set(root, false);
					continue;
				default:
			}
			for (index in 0...body.operandCount(row)) {
				var input:Int = body.operand(row, index), root = roots.get(input);
				if (root == null)
					continue;
				var owner:Int = body.operand(row, 0);
				var allowed = switch opcode {
					case IrOpcode.FieldGet if (roots.exists(owner)): true;
					case IrOpcode.FieldSet if (roots.exists(owner)):
						if ((body.operand(row, 1):Int) != input) true;
						else {
							var declared = lookupField(body.valueType(body.operand(row, 0)), body.symbol(row).name);
							declared != null && values.isValue(declared.type);
						}
					case IrOpcode.NullCheck if (checksValue(body, row)): true;
					case IrOpcode.Call if (methodClones.exists(body.symbol(row).symbolId()) && owner == input):
						uniqueRoot(body, row, input, roots);
					case IrOpcode.MethodCall if (owner == input):
						var target = resolveMethod(body.valueType(body.operand(row, 0)), body.symbol(row).name);
						target != null && methodClones.exists(SymbolTable.intern(target))
							&& uniqueRoot(body, row, input, roots);
					default: false;
				};
				if (!allowed)
					valid.set(root, false);
			}
		}
		var result:Map<Int, Bool> = [];
		for (id => root in roots)
			if (valid.get(root) == true)
				result.set(id, true);
		return result;
	}

	/** Whether no operand of `row` after the first shares the root of `input`, its first. */
	static function uniqueRoot(body:IrBody, row:Int, input:Int, roots:Map<Int, Int>):Bool {
		for (index in 1...body.operandCount(row)) {
			var argument:Int = body.operand(row, index);
			if (roots.exists(argument) && roots.get(argument) == roots.get(input))
				return false;
		}
		return true;
	}

	/** The functions that have a copy on this ABI, which every direct call calls in their place. */
	public function copiedFunctions():SymbolMap<Bool> {
		var copied = new SymbolMap<Bool>();
		for (id in directClones.keys())
			copied.set(id, true);
		for (id in methodClones.keys())
			copied.set(id, true);
		return copied;
	}

	/** The methods planned onto this ABI, for a cache of rewrites to tell whether the plan is the one it was made under. */
	public function writeMethodPlan(out:StringBuilder):Void {
		for (id => clone in directClones) {
			out.append("D");
			out.append(id.name());
			out.append("=");
			out.append(clone);
		}
		for (id => clone in methodClones) {
			out.append("M");
			out.append(id.name());
			out.append("=");
			out.append(clone);
		}
		for (id in receiverSafe.keys()) {
			out.append("R");
			out.append(id.name());
		}
		for (id in valueMethods.keys()) {
			out.append("A");
			out.append(id.name());
		}
	}

	/**
	 * The program on this ABI. With memos, a function, and each scalar copy of it, that the last build made under the same plan
	 * is taken from them.
	 */
	public function rewrite(?bodies:WasmFunctionMemo, ?directs:WasmFunctionMemo, ?methods:WasmFunctionMemo):IrProgram {
		var result = new IrProgram(program.entryPoint), builder = new IrBodyBuilder();
		result.natives = program.natives;
		result.cNatives = program.cNatives;
		result.functions = [for (fn in program.functions) {
			bodies?.find(fn) ?? entry(fn, bodies, builder);
		}];
		for (fn in program.functions) {
			var fnId = fn.symbol.symbolId();
			var direct = directClones.get(fnId);
			if (direct != null)
				result.functions.push(clone(fn, direct, directs, builder));
			var method = methodClones.get(fnId);
			if (method != null)
				result.functions.push(clone(fn, method, methods, builder));
		}
		result.objects = program.objects;
		result.interfaces = program.interfaces;
		result.enums = program.enums;
		result.staticFields = program.staticFields;
		result.keepFacts(program);
		return result;
	}

	/** What stands for `fn` under its own name: its forwarder to its direct clone, or itself on this ABI. */
	function entry(fn:IrFunction, memo:Null<WasmFunctionMemo>, builder:IrBodyBuilder):IrFunction {
		var direct = directClones.get(fn.symbol.symbolId()),
			made = direct == null ? rewriteFunction(fn, builder) : forwarder(fn, direct, builder);
		return memo == null ? made : memo.keep(fn, made);
	}

	function clone(fn:IrFunction, name:String, memo:Null<WasmFunctionMemo>, builder:IrBodyBuilder):IrFunction {
		var known = memo?.find(fn);
		if (known != null)
			return known;
		var made = rewriteClone(fn, name, builder);
		return memo == null ? made : memo.keep(fn, made);
	}

	/** `fn` with its calls on the scalar ABI: itself when nothing changes, else a copy, so the program planned from stays as it is. */
	/**
	 * `body`, a `@:noGc` function's, with the structs it joins, from two ways or round a loop, split into a join per field
	 * (`IrValuePhiScalarization.splitJoins`), so that each is a value of its own, which a call takes and returns in lanes and scalar
	 * replacement then takes apart. The pipeline splits only joins of what a function makes itself: what a call returns is an object
	 * until it is on this ABI. Only these functions pay for it, as only they must not allocate (docs/design/NO_GC_ISLANDS.md).
	 */
	function splitIslandJoins(body:IrBody):Bool {
		if ((body.nonNullMask & IrBody.NO_GC) == 0)
			return false;
		var table = joinObjects;
		if (table == null)
			joinObjects = table = IrObjectTable.ofSymbolMap(objects);
		return IrValuePhiScalarization.hasValuePhi(body, table)
			&& IrValuePhiScalarization.splitJoins(body, table, new IrInlineValueLayout(table), joinScratch,
			[]).length > 0;
	}

	function rewriteFunction(fn:IrFunction, builder:IrBodyBuilder):IrFunction {
		if (fn.isNoGc()) {
			var splitEdit = IrBodyEdit.openCopy(fn.encodedBody(), builder),
				split = splitEdit.acquire(builder);
			if (splitIslandJoins(split)) {
				rewriteBody(split, isolatedValues(split));
				return IrFunction.ofOwnedBody(splitEdit.take());
			}
			splitEdit.discard();
		}
		var source = fn.encodedBody(), isolated = isolatedValues(source);
		if (!signatures.exists(fn.symbol.symbolId())) {
			var changes = false;
			for (row in source.rows())
				if (change(source, row, isolated) != KEEP) {
					changes = true;
					break;
				}
			if (!changes)
				return fn;
		}
		var edit = IrBodyEdit.openCopy(source, builder), body = edit.acquire(builder);
		rewriteBody(body, isolated);
		return IrFunction.ofOwnedBody(edit.take());
	}

	/**
	 * The source ABI entry of `fn`, whose direct calls all go to its scalar clone `clone`: a call of the clone, so the body
	 * exists once. Closures and patch publication keep the entry (`retainOriginals`).
	 */
	function forwarder(fn:IrFunction, clone:String, builder:IrBodyBuilder):IrFunction {
		var forward = new IrBuilder(),
			arguments = [for (argument in fn.arguments) forward.argument(argument.name, argument.type)];
		forward.returnValue(forward.call(clone, arguments, fn.result));
		var edit = IrBodyEdit.openCopy(forward.finish(fn.name, fn.result, fn.kind, null, false, fn.retention)
			.encodedBody(), builder),
			body = edit.acquire(builder);
		rewriteBody(body, isolatedValues(body));
		return IrFunction.ofOwnedBody(edit.take());
	}

	/** The scalar clone `name` of `fn`. */
	function rewriteClone(fn:IrFunction, name:String, builder:IrBodyBuilder):IrFunction {
		var source = fn.encodedBody(),
			body = source.thawAs(name, ScalarArguments(fn.name, fn.kind), source.result, fn.inlineHint, Reachable,
				builder);
		splitIslandJoins(body);
		rewriteBody(body, isolatedValues(body));
		return IrFunction.ofOwnedBody(body);
	}

	/** Keep the source ABI entry alongside a reachable scalar clone for closures and patch publication. */
	public function retainOriginals(reachable:compiler.core.Symbol.SymbolMap<Bool>, roots:Array<String>):Bool {
		var added = false;
		var names = [for (id in directClones.keys()) id.name()];
		for (id in methodClones.keys()) {
			var original = id.name();
			if (names.indexOf(original) < 0)
				names.push(original);
		}
		std.Comparison.sort(names);
		for (original in names) {
			var id = SymbolTable.intern(original);
			var clone = directClones.exists(id) ? directClones.get(id) : methodClones.get(id);
			if (clone != null && reachable.exists(SymbolTable.intern(clone))
				&& roots.indexOf(original) < 0) {
				roots.push(original);
				added = true;
			}
		}
		return added;
	}

	public function retainVirtualTargets(lowered:IrProgram, reachable:compiler.core.Symbol.SymbolMap<Bool>,
			roots:Array<String>):Bool {
		var added = false;
		for (fn in lowered.functions)
			if (reachable.exists(fn.symbol.symbolId())) {
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.MethodCall) {
						var vId = SymbolTable.known(virtualKey(body.valueType(body.operand(row, 0)),
							body.symbol(row).name));
						var virtual = vId.isNone() ? null : scalarVirtuals.get(vId);
						if (virtual != null)
							for (target in virtual.targets)
								if (roots.indexOf(target.clone) < 0) {
									roots.push(target.clone);
									added = true;
								}
					}
			}
		return added;
	}

	/** Check the backend-only scalar call and return operations after physical field rewriting. */
	public function validate(lowered:IrProgram, ?memo:WasmFunctionMemo):Void {
		var interfaces:Map<String, IrInterface> = [for (entry in lowered.interfaces) entry.name => entry];
		for (fn in lowered.functions) {
			if (memo != null && memo.find(fn) != null)
				continue;
			var own = signatures.get(fn.symbol.symbolId()),
				handles:Map<Int, Array<IrType>> = [];
			if (own != null) {
				var expected = expandedTypes(own.arguments);
				if (expected.length != fn.arguments.length)
					throw new InternalError('Wrong scalar parameter count in ${fn.name}');
				for (index in 0...expected.length)
					if (!IrVerifier.sameType(expected[index], fn.arguments[index].type))
						throw new InternalError('Wrong scalar parameter type in ${fn.name}');
			}
			var body = fn.encodedBody();
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.Call if (body.symbol(row).name == RETHROW_MARKER):
						var out = body.value(body.output(row)), arguments = body.operandValues(row, 0);
						if ((switch (out.type) {
							case Void: false;
							default: true;
						}) || arguments.length != 2 || (switch (arguments[0].type) {
							case Dyn: false;
							default: true;
						}) || (switch (arguments[1].type) {
							case Bool: false;
							default: true;
						}))
							throw new InternalError('Invalid scalar rethrow in ${fn.name}');
					case IrOpcode.MethodCall
						if (scalarVirtuals.exists(SymbolTable.intern(virtualKey(body.valueType(body.operand(row, 0)),
						body.symbol(row).name)))):
						var out = body.value(body.output(row)),
							receiver = body.value(body.operand(row, 0)),
							method = body.symbol(row).name,
							arguments = body.operandValues(row, 1);
						var virtual = scalarVirtuals.get(SymbolTable.intern(virtualKey(receiver.type, method)));
						if (virtual == null)
							throw new InternalError('Missing scalar virtual method "$method"');
						var expected = expandedTypes(virtual.signature.arguments);
						if (arguments.length != expected.length)
							throw new InternalError('Wrong scalar virtual arity in ${fn.name}');
						for (index in 0...expected.length)
							if (!IrVerifier.compatibleType(arguments[index].type, expected[index], objects,
								interfaces))
								throw new InternalError('Wrong scalar virtual argument $index in ${fn.name}');
						if (values.isValue(virtual.signature.result))
							handles.set(out.id, resultTypes(virtual.signature));
					case IrOpcode.CallClosure
						if (scalarClosures.exists(SymbolTable.intern(IrTypeIdentity.text(body.valueType(body.operand(row,
						0)))))):
						var out = body.value(body.output(row)),
							closure = body.value(body.operand(row, 0)),
							arguments = body.operandValues(row, 1);
						var signature:WasmScalarSignature = switch closure.type {
							case Function(args, result): {
								arguments: args,
								result: result,
								mutatesReceiver: false,
								throwsReceiver: false,
								receiverId: -1
							};
							default: throw new InternalError("Invalid scalar closure type");
						};
						var expected = expandedTypes(signature.arguments);
						if (arguments.length != expected.length)
							throw new InternalError('Wrong scalar closure arity in ${fn.name}');
						for (index in 0...expected.length)
							if (!IrVerifier.compatibleType(arguments[index].type, expected[index], objects,
								interfaces))
								throw new InternalError('Wrong scalar closure argument $index in ${fn.name}');
						if (values.isValue(signature.result))
							handles.set(out.id, resultTypes(signature));
					case IrOpcode.Call if (signatures.exists(body.symbol(row).symbolId())):
						var out = body.value(body.output(row)),
							sym = body.symbol(row),
							name = sym.name,
							arguments = body.operandValues(row, 0);
						var signature = signatures.get(sym.symbolId());
						if (signature == null)
							throw new InternalError('Missing scalar function "$name"');
						var expected = expandedTypes(signature.arguments);
						if (arguments.length != expected.length)
							throw new InternalError('Wrong scalar call arity for "$name"');
						for (index in 0...expected.length)
							if (!IrVerifier.compatibleType(arguments[index].type, expected[index], objects,
								interfaces))
								throw new InternalError('Wrong scalar call argument $index for "$name": got ${arguments[index].type}, expected ${expected[index]}');
						if (signature.mutatesReceiver || values.isValue(signature.result))
							handles.set(out.id, resultTypes(signature));
					case IrOpcode.Call if (body.symbol(row).name == RETURN_MARKER):
						var out = body.value(body.output(row)), arguments = body.operandValues(row, 0);
						if (own == null || (switch (out.type) {
							case Void: false;
							default: true;
						}))
							throw new InternalError('Unexpected scalar return in ${fn.name}');
						var expected = resultTypes(own);
						if (arguments.length != expected.length)
							throw new InternalError('Wrong scalar result count in ${fn.name}');
						for (index in 0...expected.length)
							if (!IrVerifier.sameType(arguments[index].type, expected[index]))
								throw new InternalError('Wrong scalar result type in ${fn.name}');
					default:
				}
			for (row in body.rows())
				switch body.opcode(row) {
					case IrOpcode.FieldGet if (body.symbol(row).name.startsWith(RESULT_FIELD_PREFIX)):
						var out = body.value(body.output(row)),
							owner = body.operand(row, 0),
							name = body.symbol(row).name;
						var fields = handles.get(owner),
							index = NumberText.parseIntPrefix(name.removePrefix(RESULT_FIELD_PREFIX));
						if (fields == null || index == null)
							throw new InternalError('Invalid scalar call result "$name" in ${fn.name}');
						var fieldIndex:Int = index;
						if (fieldIndex < 0
							|| fieldIndex >= fields.length
							|| !IrVerifier.sameType(out.type, fields[fieldIndex]))
							throw new InternalError('Invalid scalar call result "$name" in ${fn.name}');
					default:
				}
			if (memo != null)
				memo.keep(fn, fn);
		}
	}

	function expandedTypes(types:Array<IrType>):Array<IrType> {
		var result:Array<IrType> = [];
		for (type in types)
			if (values.isValue(type))
				for (slot in values.leaves(type))
					result.push(slot.type);
			else
				result.push(type);
		return result;
	}

	public function resultTypes(signature:WasmScalarSignature):Array<IrType> {
		var result:Array<IrType> = [];
		if (signature.mutatesReceiver)
			for (slot in values.leaves(signature.arguments[0]))
				result.push(slot.type);
		if ((switch (signature.result) {
			case Void: false;
			default: true;
		})) {
			if (values.isValue(signature.result))
				for (slot in values.leaves(signature.result))
					result.push(slot.type);
			else // Returned in registers: a sized result in its compute type.
				result.push(IrTypeTools.valueType(signature.result));
		}
		if (signature.throwsReceiver) {
			result.push(Dyn);
			result.push(Bool);
		}
		return result;
	}

	public function isValue(type:IrType):Bool
		return values.isValue(type);

	public function valueTypes(type:IrType):Array<IrType>
		return values.isValue(type) ? [for (slot in values.leaves(type)) slot.type] : [type];

	// What `rewriteBody` does with a row (`change`).
	static inline final KEEP = 0;
	static inline final CLOSURE_TARGET = 1;
	static inline final CLOSURE_CALL = 2;
	static inline final CALL = 3;
	static inline final VIRTUAL_CALL = 4;
	static inline final METHOD_CALL = 5;
	static inline final VALUE_CHECK = 6;

	function change(body:IrBody, row:Int, isolated:Map<Int, Bool>):Int
		return switch body.opcode(row) {
			case IrOpcode.StaticClosure, IrOpcode.InstanceClosure:
				var id = SymbolTable.known(IrTypeIdentity.text(body.valueType(body.output(row))));
				!id.isNone() && scalarClosures.exists(id) ? CLOSURE_TARGET : KEEP;
			case IrOpcode.CallClosure:
				var id = SymbolTable.known(IrTypeIdentity.text(body.valueType(body.operand(row, 0))));
				!id.isNone() && scalarClosures.exists(id) ? CLOSURE_CALL : KEEP;
			case IrOpcode.NullCheck:
				checksValue(body, row) ? VALUE_CHECK : KEEP;
			case IrOpcode.Call:
				scalarCallee(body, row, isolated) != null ? CALL : KEEP;
			case IrOpcode.MethodCall:
				var receiver = body.valueType(body.operand(row, 0));
				var vId = SymbolTable.known(virtualKey(receiver, body.symbol(row).name));
				if (!vId.isNone() && scalarVirtuals.exists(vId)) VIRTUAL_CALL;
				else if (values.isValue(receiver) && scalarCallee(body, row, isolated) != null) METHOD_CALL;
				else KEEP;
			default: KEEP;
		};

	/** The scalar function a direct call or a value method call goes to, or null when it keeps the reference ABI. */
	function scalarCallee(body:IrBody, row:Int, isolated:Map<Int, Bool>):Null<String> {
		if (body.opcode(row) == IrOpcode.MethodCall) {
			var receiver = body.operand(row, 0),
				original = resolveMethod(body.valueType(receiver), body.symbol(row).name);
			if (original == null)
				return null;
			var origId = SymbolTable.known(original);
			if (origId.isNone())
				return null;
			var clone = methodClones.get(origId);
			return clone == null || (!receiverSafe.exists(origId) && !isolated.exists(receiver)) ? null : clone;
		}
		var sym = body.symbol(row), id = sym.symbolId();
		if (directClones.exists(id))
			return directClones.get(id);
		if (methodClones.exists(id))
			return receiverSafe.exists(id) || (body.operandCount(row) > 0 && isolated.exists(body.operand(row, 0)))
				? methodClones.get(id) : null;
		return signatures.exists(id) ? sym.name : null;
	}

	/** Puts `body`'s calls on the scalar ABI, and its own parameters and results when it has a scalar signature. */
	function rewriteBody(body:IrBody, isolated:Map<Int, Bool>):Void {
		var bodyId = SymbolTable.known(body.name);
		var signature = bodyId.isNone() ? null : signatures.get(bodyId), cursor = new IrBodyCursor(body);
		if (body.terminatorRow(0) < 0)
			throw new InternalError('Missing entry terminator in ${body.name}');
		var receiver = body.argumentCount() > 0 ? body.argument(0) : IrValueId.of(-1);
		if (signature != null) {
			var arguments:Array<IrValueId> = [];
			cursor.at(0, body.firstRow(0));
			for (index in 0...body.argumentCount()) {
				var argument = body.argument(index), type = body.valueType(argument);
				if (!values.isValue(type)) {
					arguments.push(argument);
					continue;
				}
				cursor.emit(IrOpcode.ValueInit, argument, 0, []);
				for (slot in values.leaves(type)) {
					var scalar = cursor.value(body.valueName(argument) + ".$field", slot.type);
					arguments.push(scalar);
					writeLeaf(cursor, argument, slot.path, scalar);
				}
			}
			body.setArguments(arguments);
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row), action = change(body, row, isolated);
				if (action == CLOSURE_TARGET) {
					var cloneName = directClones.get(body.symbol(row).symbolId());
					if (cloneName == null)
						throw new InternalError('Missing scalar closure clone for ${body.symbol(row).name}');
					body.setAux(row, IrSymbol.of(cloneName).id);
				} else if (action == VALUE_CHECK) {
					body.removeRow(block, row);
				} else if (action != KEEP) {
					cursor.at(block, row);
					var arguments = [for (index in 0...body.operandCount(row)) body.operand(row, index)];
					if (action == CLOSURE_CALL)
						expandClosureCall(cursor, row);
					else if (action == VIRTUAL_CALL)
						expandVirtualCall(cursor, row);
					else {
						var callee = scalarCallee(body, row, isolated);
						if (callee == null)
							throw new InternalError('Missing scalar callee in ${body.name}');
						expandCall(cursor, body.output(row), callee, arguments);
					}
					body.removeRow(block, row);
				}
				row = next;
			}
			var terminator = body.terminatorRow(block);
			if (signature != null && (signature.mutatesReceiver || values.isValue(signature.result))
				&& terminator >= 0 && body.opcode(terminator) == IrOpcode.Return) {
				cursor.at(block, terminator);
				var parts:Array<IrValueId> = [], value = body.operand(terminator, 0);
				if (signature.mutatesReceiver)
					for (slot in values.leaves(signature.arguments[0]))
						parts.push(readLeaf(cursor, receiver, slot.path));
				if (values.isValue(signature.result))
					for (slot in values.leaves(signature.result))
						parts.push(readLeaf(cursor, value, slot.path));
				else if (!signature.result.match(Void))
					parts.push(value);
				if (signature.throwsReceiver) {
					var exception = cursor.value("$wasm-gc-no-exception", Dyn),
						thrown = cursor.value("$wasm-gc-not-thrown", Bool);
					cursor.emit(IrOpcode.ConstNull, exception, 0, []);
					cursor.emit(IrOpcode.ConstBool, thrown, 0, []);
					parts.push(exception);
					parts.push(thrown);
				}
				var marker = cursor.value("$wasm-gc-return", Void);
				cursor.emit(IrOpcode.Call, marker, IrSymbol.of(RETURN_MARKER).id, parts);
				body.setOperand(terminator, 0, marker);
			}
		}
	}

	/** `arguments`, each value one declared as a value type read out leaf by leaf. */
	function expandArguments(cursor:IrBodyCursor, arguments:Array<IrValueId>,
			declared:Array<IrType>):Array<IrValueId> {
		var expanded:Array<IrValueId> = [];
		for (index in 0...arguments.length) {
			if (!values.isValue(declared[index])) {
				expanded.push(arguments[index]);
				continue;
			}
			for (slot in values.leaves(declared[index]))
				expanded.push(readLeaf(cursor, arguments[index], slot.path));
		}
		return expanded;
	}

	/** Writes each field of the value `out` from the result fields of `handle`, from field `index` on. */
	function unpackResult(cursor:IrBodyCursor, handle:IrValueId, out:IrValueId, index:Int, name:String):Int {
		cursor.emit(IrOpcode.ValueInit, out, 0, []);
		for (slot in values.leaves(cursor.body.valueType(out))) {
			var scalar = cursor.value(name, slot.type);
			cursor.emit(IrOpcode.FieldGet, scalar, resultField(index++), [handle]);
			writeLeaf(cursor, out, slot.path, scalar);
		}
		return index;
	}

	static inline function resultField(index:Int):Int
		return IrSymbol.of(RESULT_FIELD_PREFIX + index).id;

	function expandVirtualCall(cursor:IrBodyCursor, row:Int):Void {
		var body = cursor.body, out = body.output(row), receiver = body.operand(row, 0), method = body.symbol(row).name;
		var virtual = scalarVirtuals.get(SymbolTable.intern(virtualKey(body.valueType(receiver), method)));
		if (virtual == null)
			throw new InternalError('Missing scalar virtual method "$method"');
		var expanded = [receiver].concat(expandArguments(cursor,
			[for (index in 1...body.operandCount(row)) body.operand(row, index)], virtual.signature.arguments)),
			call = IrSymbol.of(method).id << 1;
		if (!values.isValue(virtual.signature.result)) {
			cursor.emit(IrOpcode.MethodCall, out, call, expanded);
			return;
		}
		var handle = cursor.value("$wasm-gc-virtual-result", body.valueType(out));
		cursor.emit(IrOpcode.MethodCall, handle, call, expanded);
		unpackResult(cursor, handle, out, 0, "$wasm-gc-virtual-result-field");
	}

	function expandClosureCall(cursor:IrBodyCursor, row:Int):Void {
		var body = cursor.body, out = body.output(row), closure = body.operand(row, 0);
		var declared = switch body.valueType(closure) {
			case Function(arguments, result): {arguments: arguments, result: result};
			default: throw new InternalError("Scalar closure has no function type");
		};
		var expanded = [closure].concat(expandArguments(cursor,
			[for (index in 1...body.operandCount(row)) body.operand(row, index)], declared.arguments));
		if (!values.isValue(declared.result)) {
			cursor.emit(IrOpcode.CallClosure, out, 0, expanded);
			return;
		}
		var handle = cursor.value("$wasm-gc-closure-result", body.valueType(out));
		cursor.emit(IrOpcode.CallClosure, handle, 0, expanded);
		unpackResult(cursor, handle, out, 0, "$wasm-gc-closure-result-field");
	}

	function expandCall(cursor:IrBodyCursor, out:IrValueId, name:String, arguments:Array<IrValueId>):Void {
		var callee = signatures.get(SymbolTable.intern(name)), body = cursor.body;
		if (callee == null)
			throw new InternalError('Missing scalar Wasm GC signature "$name"');
		var expanded = expandArguments(cursor, arguments, callee.arguments), target = IrSymbol.of(name).id;
		if (!callee.mutatesReceiver && !values.isValue(callee.result)) {
			cursor.emit(IrOpcode.Call, out, target, expanded);
			return;
		}
		var handle = cursor.value("$wasm-gc-result",
			callee.mutatesReceiver ? callee.arguments[0] : body.valueType(out)),
			index = 0;
		cursor.emit(IrOpcode.Call, handle, target, expanded);
		if (callee.mutatesReceiver)
			for (slot in values.leaves(callee.arguments[0])) {
				var scalar = cursor.value("$wasm-gc-receiver-field", slot.type);
				cursor.emit(IrOpcode.FieldGet, scalar, resultField(index++), [handle]);
				writeLeaf(cursor, arguments[0], slot.path, scalar);
			}
		if (callee.throwsReceiver) {
			var resultCount = callee.result.match(Void) ? 0 : values.isValue(callee.result)
				? values.leaves(callee.result)
				.length : 1,
				exception = cursor.value("$wasm-gc-exception", Dyn),
				thrown = cursor.value("$wasm-gc-thrown", Bool),
				check = cursor.value("$wasm-gc-rethrow", Void);
			cursor.emit(IrOpcode.FieldGet, exception, resultField(index + resultCount), [handle]);
			cursor.emit(IrOpcode.FieldGet, thrown, resultField(index + resultCount + 1), [handle]);
			cursor.emit(IrOpcode.Call, check, IrSymbol.of(RETHROW_MARKER).id, [exception, thrown]);
		}
		if (values.isValue(callee.result))
			unpackResult(cursor, handle, out, index, "$wasm-gc-result-field");
		else if (body.valueType(out).match(Void))
			cursor.emit(IrOpcode.ConstVoid, out, 0, []);
		else
			cursor.emit(IrOpcode.FieldGet, out, resultField(index), [handle]);
	}

	function resolveMethod(type:IrType, name:String):Null<String> {
		var object = objectOf(objectName(type));
		if (object == null)
			return null;
		for (method in object.methods)
			if (method.name == name)
				return method.functionName.name;
		return null;
	}

	function readLeaf(cursor:IrBodyCursor, root:IrValueId, path:Array<String>):IrValueId {
		var current = root;
		for (field in path) {
			var declared = findField(cursor.body.valueType(current), field),
				output = cursor.value("$wasm-gc-arg-field", IrTypeTools.valueType(declared.type));
			cursor.emit(IrOpcode.FieldGet, output, IrSymbol.of(field).id, [current]);
			current = output;
		}
		return current;
	}

	function writeLeaf(cursor:IrBodyCursor, root:IrValueId, path:Array<String>, value:IrValueId):Void {
		var current = root;
		for (index in 0...path.length) {
			var field = path[index];
			if (index == path.length - 1)
				cursor.emit(IrOpcode.FieldSet, IrValueId.of(-1), IrSymbol.of(field).id, [current, value]);
			else {
				var declared = findField(cursor.body.valueType(current), field),
					child = cursor.value("$wasm-gc-arg-place", IrTypeTools.valueType(declared.type));
				cursor.emit(IrOpcode.FieldGet, child, IrSymbol.of(field).id, [current]);
				current = child;
			}
		}
	}

	function findField(type:IrType, name:String):IrObjectField {
		var owner = objectName(type), object = objectOf(owner);
		if (object == null)
			throw new InternalError('Missing Wasm GC value "$owner"');
		for (field in object.fields)
			if (field.name == name)
				return field;
		throw new InternalError('Missing Wasm GC value field "$owner.$name"');
	}

	static function objectName(type:IrType):String
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: throw new InternalError('Expected a value object, got $type');
		};

}
