package compiler.hl;

import compiler.core.InternalError;
import compiler.hl.HlCode.HlTypeDef;
import compiler.hl.HlFunction.HlInstruction;
import compiler.hl.HlType.HlValueKind;

/**
 * What of a module is new since one already validated whose tables it extends, with its functions in the same places
 * (`HlSectionWriter.continues`): the types and globals from `types` and `globals` on, and the functions at the positions `changed`
 * names. Every other entry, function index and native is the validated module's.
 */
typedef HlValidatedPrefix = {
	final types:Int;
	final globals:Int;
	final changed:Null<Array<Int>>;
}

/** Validates an in-memory HashLink module before serialization. */
class HlValidator {
	/** Validates `code`, or with `since`, what it adds to a module validated before; `checkReuse` validates all of it. */
	public static function validate(code:HlCode, ?cache:HlValidationMarks, checkReuse:Bool = false,
			?since:HlValidatedPrefix):Void {
		if (code.types.length == 0)
			throw new InternalError("HL module has no types");
		var known = checkReuse ? null : since;
		for (index in (known == null ? 0 : known.types)...code.types.length) {
			switch code.types[index] {
				case EnumTag(boxedType, cacheGlobals):
					requireType(code, boxedType, "enum tag boxed type");
					switch code.types[boxedType] {
						case Enum(_, _, constructors):
							if (constructors.length != cacheGlobals.length)
								throw new InternalError("Enum tag case count mismatch");
							for (i in 0...constructors.length) {
								var global = cacheGlobals[i];
								if (constructors[i].params.length != 0 || global < 0 || global >= code.globals.length
									|| code.globals[global] != boxedType)
									throw new InternalError("Invalid enum tag case global");
							}
						default: throw new InternalError("Enum tag requires a boxed enum descriptor");
					}
				case Flavored(kind, value):
					if (!((kind == HlType.Ui8 || kind == HlType.Ui16) && value == HlValueKind.Signed)
						&& !((kind == HlType.I32 || kind == HlType.I64) && value == HlValueKind.Unsigned))
						throw new InternalError('Invalid flavored HashLink type $kind ($value)');
				case Simple(kind):
					if (kind == HlType.Ref || kind == HlType.Null || kind == HlType.Packed || kind == HlType.EnumTag)
						throw new InternalError('HashLink type $kind requires a parameter');
				case Parameterized(kind, parameter):
					if (kind != HlType.Ref && kind != HlType.Null && kind != HlType.Packed)
						throw new InternalError('Unsupported parameterized HashLink type $kind');
					requireType(code, parameter, "parameterized type argument");
				case Abstract(name):
					requireString(code, name, "abstract name");
				case Enum(name, global, constructors):
					requireString(code, name, "enum name");
					if (global < 0)
						throw new InternalError('Invalid enum global $global');
					for (constructor in constructors) {
						requireString(code, constructor.name, "enum constructor name");
						for (param in constructor.params)
							requireType(code, param, "enum constructor parameter");
					}
				case Function(arguments, result), Method(arguments, result):
					for (argument in arguments)
						requireType(code, argument, "function type argument");
					requireType(code, result, "function type result");
				case Object(name, base, global, fields, methods, _, _, _):
					requireString(code, name, "object name");
					if (base >= 0)
						requireType(code, base, "object base");
					if (global > code.globals.length && global != 0)
						throw new InternalError('Invalid object global $global');
					for (field in fields) {
						requireString(code, field.name, "object field name");
						requireType(code, field.type, "object field type");
					}
					for (method in methods) {
						requireString(code, method.name, "object method name");
						requireFunctionIndex(code, method.functionIndex, "object method");
						if (method.prototype < 0 && method.prototype != HlCode.TYPED_METHOD_PROTOTYPE)
							throw new InternalError('Invalid object method prototype ${method.prototype}');
						if (method.prototype == HlCode.TYPED_METHOD_PROTOTYPE
							&& !StringTools.startsWith(code.strings[method.name], "$typed-method:"))
							throw new InternalError("Invalid private typed method key");
					}
				case Structure(name, global, fields, methods, _):
					requireString(code, name, "structure name");
					if (global > code.globals.length && global != 0)
						throw new InternalError('Invalid structure global $global');
					for (field in fields) {
						requireString(code, field.name, "structure field name");
						requireType(code, field.type, "structure field type");
					}
					for (method in methods) {
						requireString(code, method.name, "structure method name");
						requireFunctionIndex(code, method.functionIndex, "structure method");
						if (method.prototype < 0)
							throw new InternalError('Invalid structure method prototype ${method.prototype}');
					}
				case Virtual(name, fields):
					requireString(code, name, "virtual identity");
					for (field in fields) {
						requireString(code, field.name, "virtual field name");
						requireType(code, field.type, "virtual field type");
					}
			}
		}
		for (global in (known == null ? 0 : known.globals)...code.globals.length)
			requireType(code, code.globals[global], "global");
		validateFunctions(code, cache, known == null ? null : known.changed);
		validateDebug(code, cache, checkReuse);
	}

	/** The function indices, and the code of the functions at `positions`, or of every function. */
	static function validateFunctions(code:HlCode, cache:Null<HlValidationMarks>, positions:Null<Array<Int>>):Void {
		// Indices are dense, so which are taken is an array by index, not a map.
		var functionIndices:Array<Bool> = [];
		functionIndices.resize(code.natives.length + code.functions.length);
		for (native in code.natives) {
			requireType(code, native.type, 'native', native.functionIndex);
			requireString(code, native.library, 'native library');
			requireString(code, native.name, 'native name');
			addFunctionIndex(functionIndices, native.functionIndex);
		}
		// A sectioned build's functions keep the indices of the builds that lowered them: each is checked with this module's.
		var relocations = code.relocations,
			remap = relocations == null ? null : new compiler.hl.incremental.HlSymbolRequest.HlRemap();
		for (position in 0...code.functions.length) {
			var fn = code.functions[position],
				type = relocations == null ? fn.type : relocations.functionTypes[position],
				index = relocations == null ? fn.functionIndex : relocations.functionIndices[position];
			requireType(code, type, 'function', index);
			addFunctionIndex(functionIndices, index);
		}
		if (positions != null) {
			for (position in positions)
				validateFunction(code, position, cache, functionIndices, remap);
		} else {
			for (position in 0...code.functions.length)
				validateFunction(code, position, cache, functionIndices, remap);
		}
		if (!isFunctionIndex(functionIndices, code.entryPoint))
			throw new InternalError('Entry point ${code.entryPoint} is not a function');
	}

	/** Validates the code of the function at `position`, unless `cache` marked it validated. */
	static function validateFunction(code:HlCode, position:Int, cache:Null<HlValidationMarks>,
			functionIndices:Array<Bool>, remap:Null<compiler.hl.incremental.HlSymbolRequest.HlRemap>):Void {
		var kept = code.functions[position], relocations = code.relocations;
		if (cache != null && kept.validated)
			return;
		var fn = relocations == null || remap == null ? kept : relocations.materialize(position, remap);
		if (fn.debugLocations.length != 0 && fn.debugLocations.length != fn.opcodes.length)
			throw new InternalError('Debug location count does not match opcodes in function ${fn.functionIndex}');
		for (location in fn.debugLocations)
			if (location.anchor < 0 || location.line < 0)
				throw new InternalError('Invalid debug location in function ${fn.functionIndex}');
		for (registerType in fn.registers)
			requireType(code, registerType, 'register in function', fn.functionIndex);
		validateInstructions(code, fn, functionIndices);
		if (cache != null)
			kept.validated = true;
	}

	static function validateDebug(code:HlCode, cache:Null<HlValidationMarks>, checkReuse:Bool):Void {
		var debugSections:Map<String, Bool> = [];
		for (section in code.debugSections) {
			if (section.kind <= 0 || section.version <= 0 || section.flags < 0
				|| section.flags & HlWriter.COMPRESSED != 0
				|| !section.hasPayload())
				throw new InternalError("Invalid HLB debug section");
			var key = section.kind + ":" + section.version;
			if (debugSections.exists(key))
				throw new InternalError('Duplicate HLB debug section $key');
			debugSections.set(key, true);
		}
		var snapshotHashes:Map<Int, Bool> = [];
		for (snapshot in code.sourceSnapshots) {
			if (snapshot.sourceHash == 0
				|| snapshotHashes.exists(snapshot.sourceHash)
				|| (cache == null || !cache.isSnapshotValidated(snapshot.content, snapshot.sourceHash))
				&& hashBytes(snapshot.content) != snapshot.sourceHash)
				throw new InternalError("Invalid source snapshot");
			if (cache != null)
				cache.markSnapshotValidated(snapshot.content, snapshot.sourceHash);
			snapshotHashes.set(snapshot.sourceHash, true);
		}
		if (cache != null)
			cache.retainSnapshots([for (snapshot in code.sourceSnapshots) snapshot.content]);
		if (code.sourceSnapshots.length > 0) {
			// Both sides come from the same model in the same process, so comparing the encodings repeats the encoding of every source
			// snapshot twice per build for nothing; it is a consistency check, kept for a compile that checks its reuse.
			var checking = checkReuse,
				encoded = checking ? HlWriter.encodeSourceSnapshots(code.sourceSnapshots) : null,
				found = false;
			for (section in code.debugSections)
				if (section.kind == HlWriter.SOURCE_SNAPSHOTS && section.version == 1) {
					if (checking && !section.payload.equals(encoded))
						throw new InternalError("HLB source snapshot section does not match its model");
					found = true;
				}
			if (!found)
				throw new InternalError("Missing HLB source snapshot section");
		}
	}

	static function hashBytes(bytes:haxe.io.Bytes):Int {
		var hash:Int = cast 0x811C9DC5;
		for (index in 0...bytes.length)
			hash = (hash ^ bytes.get(index)) * 16777619;
		return hash;
	}

	static function addFunctionIndex(indices:Array<Bool>, index:Int):Void {
		if (index < 0)
			throw new InternalError('Negative function index $index');
		if (isFunctionIndex(indices, index))
			throw new InternalError('Duplicate function index $index');
		if (index >= indices.length)
			indices.resize(index + 1);
		indices[index] = true;
	}

	static inline function isFunctionIndex(indices:Array<Bool>, index:Int):Bool
		return index >= 0 && index < indices.length && indices[index];

	static function validateInstructions(code:HlCode, fn:HlFunction, functionIndices:Array<Bool>):Void {
		var labels = collectLabels(fn);
		for (position in 0...fn.opcodes.length) {
			var instruction = fn.opcodes[position];
			switch instruction {
				case Move(destination, source):
					requireRegister(fn, destination);
					requireRegister(fn, source);
				case LoadInt(destination, constant):
					requireRegister(fn, destination);
					if (constant < 0 || constant >= code.ints.length)
						throw new InternalError('Invalid integer constant $constant in function ${fn.functionIndex}');
				case LoadFloat(destination, constant):
					requireRegister(fn, destination);
					if (constant < 0 || constant >= code.floats.length)
						throw new InternalError('Invalid float constant $constant in function ${fn.functionIndex}');
				case LoadString(destination, constant):
					requireRegister(fn, destination);
					requireString(code, constant, 'function', fn.functionIndex);
				case LoadBool(destination, _):
					requireRegister(fn, destination);
				case LoadNull(destination):
					requireRegister(fn, destination);
				case LoadType(destination, type):
					requireRegister(fn, destination);
					requireType(code, type, 'type literal in function', fn.functionIndex);
				case ToDyn(destination, source), GetType(destination, source), GetTID(destination, source):
					requireRegister(fn, destination);
					requireRegister(fn, source);
				case ToSFloat(destination, source), ToUFloat(destination, source):
					requireRegister(fn, destination);
					requireRegister(fn, source);
				case ToInt(destination, source):
					requireRegister(fn, destination);
					requireRegister(fn, source);
				case StackArea(destination, size):
					requireRegister(fn, destination);
					if (size <= 0)
						throw new InternalError('Invalid stack area size $size');
				case SafeCast(destination, source), UnsafeCast(destination, source), Ref(destination, source),
					Unref(destination, source),
					Setref(destination, source):
					requireRegister(fn, destination);
					requireRegister(fn, source);
				case RefOffset(destination, source, index):
					requireRegister(fn, destination);
					requireRegister(fn, source);
					requireRegister(fn, index);
				case Trap(destination, target, _):
					requireRegister(fn, destination);
					if (!labels.exists(target))
						throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
				case EndTrap(destination, _):
					requireRegister(fn, destination);
				case GlobalGet(destination, global):
					requireRegister(fn, destination);
					requireGlobal(code, global, 'function', fn.functionIndex);
				case GlobalSet(global, source):
					requireGlobal(code, global, 'function', fn.functionIndex);
					requireRegister(fn, source);
				case Add(destination, left, right):
					requireRegister(fn, destination);
					requireRegister(fn, left);
					requireRegister(fn, right);
				case Sub(destination, left, right):
					requireRegister(fn, destination);
					requireRegister(fn, left);
					requireRegister(fn, right);
				case Mul(destination, left, right), Div(destination, left, right):
					requireRegister(fn, destination);
					requireRegister(fn, left);
					requireRegister(fn, right);
				case Mod(destination, left, right), BitAnd(destination, left, right), BitXor(destination, left, right),
					BitOr(destination, left, right),
					ShiftLeft(destination, left, right), ShiftRight(destination, left, right),
					UnsignedShiftRight(destination, left, right), UnsignedDiv(destination, left, right),
					UnsignedMod(destination, left, right):
					requireRegister(fn, destination);
					requireRegister(fn, left);
					requireRegister(fn, right);
				case Call0(destination, functionIndex):
					requireRegister(fn, destination);
					requireCallable(functionIndices, functionIndex, fn.functionIndex);
				case Call1(destination, functionIndex, argument):
					requireRegister(fn, destination);
					requireRegister(fn, argument);
					requireCallable(functionIndices, functionIndex, fn.functionIndex);
				case Call2(destination, functionIndex, argument1, argument2):
					requireRegister(fn, destination);
					requireRegister(fn, argument1);
					requireRegister(fn, argument2);
					requireCallable(functionIndices, functionIndex, fn.functionIndex);
				case CallN(destination, functionIndex, arguments):
					requireRegister(fn, destination);
					requireCallable(functionIndices, functionIndex, fn.functionIndex);
					for (argument in arguments)
						requireRegister(fn, argument);
				case StaticClosure(destination, functionIndex):
					requireRegister(fn, destination);
					requireCallable(functionIndices, functionIndex, fn.functionIndex);
				case InstanceClosure(destination, functionIndex, receiver):
					requireRegister(fn, destination);
					requireRegister(fn, receiver);
					requireCallable(functionIndices, functionIndex, fn.functionIndex);
				case CallClosure(destination, closure, arguments):
					requireRegister(fn, destination);
					requireRegister(fn, closure);
					for (argument in arguments)
						requireRegister(fn, argument);
				case ToVirtual(destination, source):
					requireRegister(fn, destination);
					requireRegister(fn, source);
				case CallMethod(destination, method, arguments):
					requireRegister(fn, destination);
					if (method < 0)
						throw new InternalError('Invalid object method $method in function ${fn.functionIndex}');
					for (argument in arguments)
						requireRegister(fn, argument);
				case New(destination, type, _):
					requireRegister(fn, destination);
					requireType(code, type, 'object allocation in function', fn.functionIndex);
				case FieldGet(destination, object, field):
					requireRegister(fn, destination);
					requireRegister(fn, object);
					if (field < 0)
						throw new InternalError('Invalid object field $field in function ${fn.functionIndex}');
				case FieldSet(object, field, source):
					requireRegister(fn, object);
					requireRegister(fn, source);
					if (field < 0)
						throw new InternalError('Invalid object field $field in function ${fn.functionIndex}');
				case ArrayGet(destination, array, index):
					requireRegister(fn, destination);
					requireRegister(fn, array);
					requireRegister(fn, index);
				case ArraySet(array, index, source):
					requireRegister(fn, array);
					requireRegister(fn, index);
					requireRegister(fn, source);
				case GetI8(destination, pointer, offset), GetI16(destination, pointer, offset),
					GetMem(destination, pointer, offset):
					requireRegister(fn, destination);
					requireRegister(fn, pointer);
					requireRegister(fn, offset);
				case SetI8(pointer, offset, source), SetI16(pointer, offset, source), SetMem(pointer, offset, source):
					requireRegister(fn, pointer);
					requireRegister(fn, offset);
					requireRegister(fn, source);
				case ArraySize(destination, array), RefData(destination, array):
					requireRegister(fn, destination);
					requireRegister(fn, array);
				case MakeEnum(destination, constructor, arguments):
					requireRegister(fn, destination);
					if (constructor < 0)
						throw new InternalError('Invalid enum constructor $constructor in function ${fn.functionIndex}');
					for (argument in arguments)
						requireRegister(fn, argument);
				case EnumIndex(destination, value):
					requireRegister(fn, destination);
					requireRegister(fn, value);
				case EnumField(destination, value, constructor, field):
					requireRegister(fn, destination);
					requireRegister(fn, value);
					if (constructor < 0 || field < 0)
						throw new InternalError('Invalid enum field ${constructor}.${field} in function ${fn.functionIndex}');
				case JumpSignedLessOrEqual(left, right, target):
					requireRegister(fn, left);
					requireRegister(fn, right);
					if (!labels.exists(target))
						throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
				case JumpSignedLess(left, right, target), JumpUnsignedLess(left, right, target),
					JumpEqual(left, right, target), JumpNotEqual(left, right, target), JumpNotLess(left, right, target),
					JumpNotGreaterOrEqual(left, right, target), JumpSignedGreaterOrEqual(left, right, target),
					JumpSignedGreater(left, right, target), JumpUnsignedGreaterOrEqual(left, right, target):
					requireRegister(fn, left);
					requireRegister(fn, right);
					if (!labels.exists(target))
						throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
				case JumpNull(value, target), JumpNotNull(value, target):
					requireRegister(fn, value);
					if (!labels.exists(target))
						throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
				case JumpTrue(condition, target), JumpFalse(condition, target):
					requireRegister(fn, condition);
					if (!labels.exists(target))
						throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
				case Jump(target):
					if (!labels.exists(target))
						throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
				case Switch(value, targets):
					requireRegister(fn, value);
					if (targets.length == 0)
						throw new InternalError('Empty switch in function ${fn.functionIndex}');
					for (target in targets)
						if (!labels.exists(target))
							throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
						else if (labels.get(target) <= position)
							throw new InternalError('Switch target $target is not after the switch in function ${fn.functionIndex}');
				case Label(_):
				case Return(register):
					requireRegister(fn, register);
				case NullCheck(register), Throw(register), Rethrow(register):
					requireRegister(fn, register);
			}
		}
		validateTrapRegions(fn, labels);
	}

	/**
	 * The HashLink JIT takes a trap to be active from its `Trap` to its handler in instruction order: it keeps the registers a
	 * try writes for the catch while it emits that range, and pops the trap when it reaches the handler. So every instruction
	 * that can run while a trap is active lies between the two. This walks what runs from each `Trap` until the `EndTrap` that
	 * closes it (inner traps counted; an inner handler runs with the outer trap still active). The fork's loader checks the
	 * same (`hl_validate_trap_regions` in vendor/hashlink/src/code.c).
	 */
	static function validateTrapRegions(fn:HlFunction, labels:Map<Int, Int>):Void {
		for (position in 0...fn.opcodes.length)
			switch fn.opcodes[position] {
				case Trap(_, target, _):
					function label(target:Int):Int
						return labels.get(target)
							?? throw new InternalError('Unknown label $target in function ${fn.functionIndex}');
					var handler = label(target);
					if (handler <= position)
						throw new InternalError('Trap handler $target is not after its trap in function ${fn.functionIndex}');
					var depthAt:Map<Int, Int> = [], work:Array<Int> = [], depths:Array<Int> = [];
					function reach(at:Int, depth:Int):Void {
						if (at <= position || at >= handler)
							throw new InternalError('Instruction $at runs inside the trap at $position but is not between it and its handler $target '
								+ 'in function ${fn.functionIndex}');
						if (!depthAt.exists(at)) {
							depthAt.set(at, depth);
							work.push(at);
							depths.push(depth);
						}
					}
					reach(position + 1, 0);
					while (true) {
						var at = work.pop() ?? break, depth = depths.pop() ?? break, instruction = fn.opcodes[at];
						switch instruction {
							case Return(_), Throw(_), Rethrow(_):
							case Jump(next):
								reach(label(next), depth);
							case Trap(_, inner, _):
								reach(label(inner), depth);
								reach(at + 1, depth + 1);
							case EndTrap(_, _):
								if (depth > 0)
									reach(at + 1, depth - 1);
							default:
								for (next in HlWriter.jumpTargets(instruction))
									reach(label(next), depth);
								reach(at + 1, depth);
						}
					}
				default:
			}
	}

	public static function collectLabels(fn:HlFunction):Map<Int, Int> {
		var labels = new Map<Int, Int>();
		var position = 0;
		for (instruction in fn.opcodes) {
			switch instruction {
				case Label(id):
					if (labels.exists(id))
						throw new InternalError('Duplicate label $id in function ${fn.functionIndex}');
					labels.set(id, position);
					position++;
				default:
					position++;
			}
		}
		return labels;
	}

	static function requireCallable(indices:Array<Bool>, callee:Int, caller:Int):Void {
		if (!isFunctionIndex(indices, callee))
			throw new InternalError('Function $caller calls unknown function $callee');
	}

	static function requireFunctionIndex(code:HlCode, index:Int, context:String):Void {
		if (index < 0)
			throw new InternalError('Invalid function index $index for $context');
	}

	static function requireRegister(fn:HlFunction, register:Int):Void {
		if (register < 0 || register >= fn.registers.length)
			throw new InternalError('Invalid register $register in function ${fn.functionIndex}');
	}

	/** `index`, when not -1, completes `context` ("register in function" and 12); the text is made only to report a failure. */
	static function requireType(code:HlCode, type:Int, context:String, index:Int = -1):Void {
		if (type < 0 || type >= code.types.length)
			throw new InternalError('Invalid type $type for ${index == -1 ? context : context + " " + index}');
	}

	/** `index`, when not -1, completes `context` ("register in function" and 12); the text is made only to report a failure. */
	static function requireString(code:HlCode, string:Int, context:String, index:Int = -1):Void {
		if (string < 0 || string >= code.strings.length)
			throw new InternalError('Invalid string $string for ${index == -1 ? context : context + " " + index}');
	}

	/** `index`, when not -1, completes `context` ("register in function" and 12); the text is made only to report a failure. */
	static function requireGlobal(code:HlCode, global:Int, context:String, index:Int = -1):Void {
		if (global < 0 || global >= code.globals.length)
			throw new InternalError('Invalid global $global for ${index == -1 ? context : context + " " + index}');
	}
}
