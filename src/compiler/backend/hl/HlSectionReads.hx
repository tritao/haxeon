package compiler.backend.hl;

import compiler.backend.hl.HlCode.HlNative;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlSectionWriter.HlSectionEntry;
import compiler.backend.hl.HlWriter.HlSectionIndices;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.core.Symbol.SymbolMap;
import compiler.core.WideDigest;

/**
 * The values a section's encoding read (`HlSectionWriter.readOwn`, `readNamed`), recorded in order; then checked against what a later
 * build reads in the same order, which reads the same while `same` holds and `complete` says every value was read again.
 */
@:allow(compiler.backend.hl)
class HlSectionReads {
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_INTS:Array<Int> = [];
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_FLOATS:Array<Float> = [];
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_STRINGS:Array<String> = [];
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_TYPES:Array<HlTypeDef> = [];
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_OBJECTS:Array<HlFunction> = [];

	var ints:Array<Int> = EMPTY_INTS;
	var floats:Array<Float> = EMPTY_FLOATS;
	var strings:Array<String> = EMPTY_STRINGS;
	var types:Array<HlTypeDef> = EMPTY_TYPES;
	var objects:Array<HlFunction> = EMPTY_OBJECTS;
	var checking = false;
	var digest:Null<WideDigest> = null;
	var digestOnly = false;
	var labelMap:Null<Map<Int, Int>> = null;
	var anchorMap:Null<Map<Int, Int>> = null;
	var intAt = 0;
	var floatAt = 0;
	var stringAt = 0;
	var typeAt = 0;
	var objectAt = 0;

	public var same(default, null) = true;
	public var exactObjects(default, null) = true;

	public function new() {}

	/** Reads to record into, with room for as many as `last` holds: a section encoded again reads about as much as it did. */
	public static function withRoomOf(last:Null<HlSectionReads>):HlSectionReads {
		var made = new HlSectionReads();
		if (last != null) {
			if (last.ints.length > 0) {
				made.ints = [];
				made.ints.reserve(last.ints.length);
			}
			if (last.floats.length > 0) {
				made.floats = [];
				made.floats.reserve(last.floats.length);
			}
			if (last.strings.length > 0) {
				made.strings = [];
				made.strings.reserve(last.strings.length);
			}
			if (last.types.length > 0) {
				made.types = [];
				made.types.reserve(last.types.length);
			}
			if (last.objects.length > 0) {
				made.objects = [];
				made.objects.reserve(last.objects.length);
			}
		}
		return made;
	}

	public inline function isChecking():Bool
		return checking;

	/** Records into arrays while also feeding `d` (when non-null) to build a process-independent fingerprint. */
	public function recordWith(d:Null<WideDigest>):Void {
		checking = false;
		digest = d;
		digestOnly = false;
		same = true;
		if (d == null) {
			labelMap = null;
			anchorMap = null;
		}
	}

	/** Feeds `d` directly without recording into arrays or allocating local type tables (`isChecking() == true`). */
	public function digestOnlyWith(d:WideDigest):Void {
		checking = true;
		digest = d;
		digestOnly = true;
		same = true;
	}

	/** Starts checking the recorded values, from the first. */
	public function check():Void {
		checking = true;
		digest = null;
		digestOnly = false;
		same = true;
		exactObjects = true;
		intAt = 0;
		floatAt = 0;
		stringAt = 0;
		typeAt = 0;
		objectAt = 0;
	}

	/** How many functions were read (`object`), and the one read at `index`: the section's functions, in order. */
	public inline function functions():Int
		return objects.length;

	public inline function functionAt(index:Int):HlFunction
		return objects[index];

	public function complete():Bool
		return same && intAt == ints.length && floatAt == floats.length && stringAt == strings.length
			&& typeAt == types.length && objectAt == objects.length;

	public function int(value:Int):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				d.int(value);
			return;
		}
		if (!checking) {
			if (ints == EMPTY_INTS)
				ints = [];
			ints.push(value);
			if (d != null)
				d.int(value);
		} else {
			if (intAt >= ints.length || ints[intAt] != value)
				same = false;
			intAt++;
		}
	}

	/** Floats by their bits, as the module pools them. */
	public function float(value:Float):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				digestFloat(value, d);
			return;
		}
		if (!checking) {
			if (floats == EMPTY_FLOATS)
				floats = [];
			floats.push(value);
			if (d != null)
				digestFloat(value, d);
		} else {
			if (floatAt >= floats.length || !sameBits(floats[floatAt], value))
				same = false;
			floatAt++;
		}
	}

	static inline function digestFloat(value:Float, d:WideDigest):Void {
		var bits = runtime.FloatBits.toInt64(value);
		d.int(bits.low);
		d.int(bits.high);
	}

	static function sameBits(left:Float, right:Float):Bool
		return HlSymbolTable.sameFloat(left, right)
			|| (Math.isNaN(left) && Math.isNaN(right)
			&& runtime.FloatBits.toInt64(left) == runtime.FloatBits.toInt64(right));

	public function string(value:String):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				d.string(value);
			return;
		}
		if (!checking) {
			if (strings == EMPTY_STRINGS)
				strings = [];
			strings.push(value);
			if (d != null)
				d.string(value);
		} else {
			if (stringAt >= strings.length || strings[stringAt] != value)
				same = false;
			stringAt++;
		}
	}

	public function type(value:HlTypeDef):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				digestType(value, d);
			return;
		}
		if (!checking) {
			if (types == EMPTY_TYPES)
				types = [];
			types.push(value);
			if (d != null)
				digestType(value, d);
		} else {
			if (typeAt >= types.length || !HlSymbolTable.sameType(types[typeAt], value))
				same = false;
			typeAt++;
		}
	}

	/** Checks dense `value`, mapped through `local`, against the next recorded section-local type without allocating. */
	public function localType(value:HlTypeDef, local:HlSectionIndices):Void {
		if (digestOnly) {
			var d = digest;
			if (d != null)
				digestLocalType(value, local, d);
			return;
		}
		if (typeAt >= types.length || !sameLocalType(types[typeAt], value, local))
			same = false;
		typeAt++;
	}

	static function digestType(value:HlTypeDef, d:WideDigest):Void
		switch value {
			case Simple(kind):
				d.int(0);
				d.int(kind);
			case Flavored(kind, flavor):
				d.int(1);
				d.int(kind);
				d.int(flavor);
			case EnumTag(boxed, cacheGlobals):
				d.int(2);
				d.int(boxed);
				d.int(cacheGlobals.length);
				for (global in cacheGlobals)
					d.int(global);
			case Parameterized(kind, parameter):
				d.int(3);
				d.int(kind);
				d.int(parameter);
			case Abstract(name):
				d.int(4);
				d.int(name);
			case Function(arguments, result):
				d.int(5);
				d.int(arguments.length);
				for (argument in arguments)
					d.int(argument);
				d.int(result);
			case Method(arguments, result):
				d.int(6);
				d.int(arguments.length);
				for (argument in arguments)
					d.int(argument);
				d.int(result);
			case Object(name, base, global, fields, methods, bindings, classId, interfaces):
				d.int(7);
				d.int(name);
				d.int(base);
				d.int(global);
				d.int(fields.length);
				for (field in fields) {
					d.int(field.name);
					d.int(field.type);
				}
				d.int(methods.length);
				for (method in methods) {
					d.int(method.name);
					d.int(method.functionIndex);
					d.int(method.prototype);
				}
				d.int(bindings.length);
				for (entry in bindings)
					d.int(entry);
				d.int(classId);
				d.int(interfaces.length);
				for (iface in interfaces)
					d.int(iface);
			case Structure(name, global, fields, methods, bindings, interfaces):
				d.int(8);
				d.int(name);
				d.int(global);
				d.int(fields.length);
				for (field in fields) {
					d.int(field.name);
					d.int(field.type);
				}
				d.int(methods.length);
				for (method in methods) {
					d.int(method.name);
					d.int(method.functionIndex);
					d.int(method.prototype);
				}
				d.int(bindings.length);
				for (entry in bindings)
					d.int(entry);
				d.int(interfaces.length);
				for (iface in interfaces)
					d.int(iface);
			case Virtual(name, fields):
				d.int(9);
				d.int(name);
				d.int(fields.length);
				for (field in fields) {
					d.int(field.name);
					d.int(field.type);
				}
			case Enum(name, global, constructors):
				d.int(10);
				d.int(name);
				d.int(global);
				d.int(constructors.length);
				for (constructor in constructors) {
					d.int(constructor.name);
					d.int(constructor.params.length);
					for (param in constructor.params)
						d.int(param);
				}
		}

	static function digestLocalType(dense:HlTypeDef, local:HlSectionIndices, d:WideDigest):Void {
		var localTypes = local.types,
			localStrings = local.strings,
			localGlobals = local.globals,
			localFunctions = local.functions;
		switch dense {
			case Simple(kind):
				d.int(0);
				d.int(kind);
			case Flavored(kind, flavor):
				d.int(1);
				d.int(kind);
				d.int(flavor);
			case EnumTag(boxed, cacheGlobals):
				d.int(2);
				d.int(localTypes[boxed]);
				d.int(cacheGlobals.length);
				for (global in cacheGlobals)
					d.int(localGlobals[global]);
			case Parameterized(kind, parameter):
				d.int(3);
				d.int(kind);
				d.int(localTypes[parameter]);
			case Abstract(name):
				d.int(4);
				d.int(localStrings[name]);
			case Function(arguments, result):
				d.int(5);
				d.int(arguments.length);
				for (argument in arguments)
					d.int(localTypes[argument]);
				d.int(localTypes[result]);
			case Method(arguments, result):
				d.int(6);
				d.int(arguments.length);
				for (argument in arguments)
					d.int(localTypes[argument]);
				d.int(localTypes[result]);
			case Object(name, base, global, fields, methods, bindings, classId, interfaces):
				d.int(7);
				d.int(localStrings[name]);
				d.int(base < 0 ? -1 : localTypes[base]);
				d.int(global > 0 ? localGlobals[global - 1] + 1 : 0);
				d.int(fields.length);
				for (field in fields) {
					d.int(localStrings[field.name]);
					d.int(localTypes[field.type]);
				}
				d.int(methods.length);
				for (method in methods) {
					d.int(localStrings[method.name]);
					d.int(localFunctions[method.functionIndex]);
					d.int(method.prototype);
				}
				d.int(bindings.length);
				for (index in 0...bindings.length)
					d.int(index % 2 == 1 ? localFunctions[bindings[index]] : bindings[index]);
				d.int(classId);
				d.int(interfaces.length);
				for (iface in interfaces)
					d.int(localTypes[iface]);
			case Structure(name, global, fields, methods, bindings, interfaces):
				d.int(8);
				d.int(localStrings[name]);
				d.int(global > 0 ? localGlobals[global - 1] + 1 : 0);
				d.int(fields.length);
				for (field in fields) {
					d.int(localStrings[field.name]);
					d.int(localTypes[field.type]);
				}
				d.int(methods.length);
				for (method in methods) {
					d.int(localStrings[method.name]);
					d.int(localFunctions[method.functionIndex]);
					d.int(method.prototype);
				}
				d.int(bindings.length);
				for (index in 0...bindings.length)
					d.int(index % 2 == 1 ? localFunctions[bindings[index]] : bindings[index]);
				d.int(interfaces.length);
				for (iface in interfaces)
					d.int(localTypes[iface]);
			case Virtual(name, fields):
				d.int(9);
				d.int(localStrings[name]);
				d.int(fields.length);
				for (field in fields) {
					d.int(localStrings[field.name]);
					d.int(localTypes[field.type]);
				}
			case Enum(name, global, constructors):
				d.int(10);
				d.int(localStrings[name]);
				d.int(global > 0 ? localGlobals[global - 1] + 1 : 0);
				d.int(constructors.length);
				for (constructor in constructors) {
					d.int(localStrings[constructor.name]);
					d.int(constructor.params.length);
					for (param in constructor.params)
						d.int(localTypes[param]);
				}
		}
	}

	static function sameLocalType(recorded:HlTypeDef, dense:HlTypeDef, local:HlSectionIndices):Bool {
		var localTypes = local.types,
			localStrings = local.strings,
			localGlobals = local.globals,
			localFunctions = local.functions;
		return switch [recorded, dense] {
			case [Simple(a), Simple(b)]: a == b;
			case [Flavored(a, aValue), Flavored(b, bValue)]: a == b && aValue == bValue;
			case [EnumTag(a, aGlobals), EnumTag(b, bGlobals)]:
				a == localTypes[b] && sameMappedInts(aGlobals, bGlobals, localGlobals);
			case [Parameterized(a, aParameter), Parameterized(b, bParameter)]:
				a == b && aParameter == localTypes[bParameter];
			case [Abstract(a), Abstract(b)]: a == localStrings[b];
			case [Function(aArguments, a), Function(bArguments, b)] | [Method(aArguments, a), Method(bArguments, b)]:
				a == localTypes[b] && sameMappedInts(aArguments, bArguments, localTypes);
			case [
				Object(aName, aBase, aGlobal, aFields, aMethods, aBindings, aClass, aInterfaces),
				Object(bName, bBase, bGlobal, bFields, bMethods, bBindings, bClass, bInterfaces)
			]:
				aName == localStrings[bName] && aBase == (bBase < 0 ? -1 : localTypes[bBase])
					&& aGlobal == (bGlobal > 0 ? localGlobals[bGlobal - 1] + 1 : 0) && aClass == bClass
					&& sameMappedFields(aFields, bFields, localStrings, localTypes)
					&& sameMappedMethods(aMethods, bMethods, localStrings, localFunctions)
					&& sameMappedBindings(aBindings, bBindings, localFunctions)
					&& sameMappedInts(aInterfaces, bInterfaces, localTypes);
			case [
				Structure(aName, aGlobal, aFields, aMethods, aBindings, aInterfaces),
				Structure(bName, bGlobal, bFields, bMethods, bBindings, bInterfaces)
			]:
				aName == localStrings[bName] && aGlobal == (bGlobal > 0 ? localGlobals[bGlobal - 1] + 1 : 0)
					&& sameMappedFields(aFields, bFields, localStrings, localTypes)
					&& sameMappedMethods(aMethods, bMethods, localStrings, localFunctions)
					&& sameMappedBindings(aBindings, bBindings, localFunctions)
					&& sameMappedInts(aInterfaces, bInterfaces, localTypes);
			case [Virtual(aName, aFields), Virtual(bName, bFields)]:
				aName == localStrings[bName] && sameMappedFields(aFields, bFields, localStrings, localTypes);
			case [Enum(aName, aGlobal, aConstructors), Enum(bName, bGlobal, bConstructors)]:
				if (aName != localStrings[bName] || aGlobal != (bGlobal > 0 ? localGlobals[bGlobal - 1] + 1 : 0)
					|| aConstructors.length != bConstructors.length)
					false;
				else {
					var ok = true;
					for (index in 0...aConstructors.length)
						if (aConstructors[index].name != localStrings[bConstructors[index].name]
							|| !sameMappedInts(aConstructors[index].params, bConstructors[index].params, localTypes)) {
							ok = false;
							break;
						}
					ok;
				}
			default: false;
		};
	}

	static function sameMappedInts(recorded:Array<Int>, dense:Array<Int>, map:Array<Int>):Bool {
		if (recorded.length != dense.length)
			return false;
		for (index in 0...recorded.length)
			if (recorded[index] != map[dense[index]])
				return false;
		return true;
	}

	static function sameMappedFields(recorded:Array<compiler.backend.hl.HlCode.HlObjectField>,
			dense:Array<compiler.backend.hl.HlCode.HlObjectField>, strings:Array<Int>, types:Array<Int>):Bool {
		if (recorded.length != dense.length)
			return false;
		for (index in 0...recorded.length)
			if (recorded[index].name != strings[dense[index].name]
				|| recorded[index].type != types[dense[index].type])
				return false;
		return true;
	}

	static function sameMappedMethods(recorded:Array<compiler.backend.hl.HlCode.HlObjectMethod>,
			dense:Array<compiler.backend.hl.HlCode.HlObjectMethod>, strings:Array<Int>, functions:Array<Int>):Bool {
		if (recorded.length != dense.length)
			return false;
		for (index in 0...recorded.length)
			if (recorded[index].name != strings[dense[index].name]
				|| recorded[index].functionIndex != functions[dense[index].functionIndex]
				|| recorded[index].prototype != dense[index].prototype)
				return false;
		return true;
	}

	static function sameMappedBindings(recorded:Array<Int>, dense:Array<Int>, functions:Array<Int>):Bool {
		if (recorded.length != dense.length)
			return false;
		for (index in 0...recorded.length)
			if (recorded[index] != (index % 2 == 1 ? functions[dense[index]] : dense[index]))
				return false;
		return true;
	}

	/**
	 * A function: the same object is the same code, and so is one lowered again to the same code up to the indices of what it
	 * names and the anchors its locations count from, which the reads after it compare (`HlSectionWriter.readNamed`). With
	 * `spans` the locations' columns and ranges are encoded too.
	 */
	public function object(value:HlFunction, spans:Bool):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				digestObject(value, spans, d);
			return;
		}
		if (!checking) {
			if (objects == EMPTY_OBJECTS)
				objects = [];
			objects.push(value);
			if (d != null)
				digestObject(value, spans, d);
		} else {
			if (objectAt >= objects.length)
				same = false;
			else if (objects[objectAt] != value) {
				exactObjects = false;
				if (!sameCode(objects[objectAt], value, spans))
					same = false;
			}
			objectAt++;
		}
	}

	/**
	 * Feeds `fn`'s structure into `d` with canonicalized label and anchor numbers and without dense table indices (which
	 * `readNamed` digests in section-local indices), matching `sameCode(a, b, spans)` without process-local ids.
	 */
	function digestObject(fn:HlFunction, spans:Bool, d:WideDigest):Void {
		d.int(fn.registers.length);
		var body = fn.body;
		d.int(body.length);
		var nextLabel = 0;
		var labels = labelMap;
		if (labels == null) {
			labels = [];
			labelMap = labels;
		}
		inline function canonicalLabel(label:Int):Int {
			var mapped = labels.get(label);
			var result:Int;
			if (mapped == null) {
				result = nextLabel++;
				labels.set(label, result);
			} else {
				result = mapped;
			}
			return result;
		}
		for (index in 0...body.length) {
			var op = body.opcode(index);
			d.int(op);
			var a = body.argA(index),
				b = body.argB(index),
				c = body.argC(index),
				dd = body.argD(index);
			switch op {
				case HlOp.LoadInt | HlOp.LoadFloat | HlOp.LoadString | HlOp.LoadType | HlOp.GlobalGet | HlOp.Call0
					| HlOp.StaticClosure:
					d.int(a);
				case HlOp.GlobalSet:
					d.int(b);
				case HlOp.Call1 | HlOp.InstanceClosure | HlOp.New | HlOp.AllocArray:
					d.int(a);
					d.int(c);
				case HlOp.DynGet:
					d.int(a);
					d.int(b);
				case HlOp.Call2:
					d.int(a);
					d.int(c);
					d.int(dd);
				case HlOp.CallN:
					d.int(a);
					d.int(dd);
					for (offset in 0...dd)
						d.int(body.pool[c + offset]);
				case HlOp.CallClosure | HlOp.CallMethod | HlOp.MakeEnum:
					d.int(a);
					d.int(b);
					d.int(dd);
					for (offset in 0...dd)
						d.int(body.pool[c + offset]);
				case HlOp.Trap:
					d.int(a);
					d.int(canonicalLabel(b));
					d.int(c);
				case HlOp.JumpNull | HlOp.JumpTrue | HlOp.JumpFalse | HlOp.JumpNotNull:
					d.int(a);
					d.int(canonicalLabel(b));
				case HlOp.JumpSignedLessOrEqual | HlOp.JumpSignedLess | HlOp.JumpUnsignedLess | HlOp.JumpEqual
					| HlOp.JumpSignedGreaterOrEqual | HlOp.JumpUnsignedGreaterOrEqual | HlOp.JumpSignedGreater
					| HlOp.JumpNotEqual | HlOp.JumpNotLess | HlOp.JumpNotGreaterOrEqual:
					d.int(a);
					d.int(b);
					d.int(canonicalLabel(c));
				case HlOp.Jump | HlOp.Label:
					d.int(canonicalLabel(a));
				case HlOp.Switch:
					d.int(a);
					d.int(dd);
					for (offset in 0...dd)
						d.int(canonicalLabel(body.pool[c + offset]));
				default:
					d.int(a);
					d.int(b);
					d.int(c);
					d.int(dd);
			}
		}
		if (nextLabel > 0)
			labels.clear();
		var anchors = anchorMap;
		if (anchors == null) {
			anchors = [];
			anchorMap = anchors;
		}
		fn.digestDebugLocations(d, anchors, spans);
		var assignments = fn.packedDebugAssignments;
		d.int(Math.trunc(assignments.length / 3));
		var at = 0;
		while (at < assignments.length) {
			d.int(assignments[at + 1]);
			d.int(assignments[at + 2]);
			at += 3;
		}
	}

	static function sameCode(a:HlFunction, b:HlFunction, spans:Bool):Bool {
		if (HlFunctionEquality.difference(a, b, false) != null)
			return false;
		var x = a.debugLocations, y = b.debugLocations;
		if (x.length != y.length)
			return false;
		var forward:Map<Int, Int> = [], backward:Map<Int, Int> = [];
		for (index in 0...x.length) {
			var p = x[index], q = y[index];
			if (!sameAnchor(p, q, forward, backward) || p.line != q.line
				|| (spans
				&& (p.column != q.column || p.endLine != q.endLine || p.endColumn != q.endColumn || p.start != q.start
				|| p.end != q.end || p.flags != q.flags || p.generatedText != q.generatedText
				|| !sameFrames(p, q, forward, backward))))
				return false;
		}
		if (!spans)
			return true;
		var a1 = a.inlineVariables, b1 = b.inlineVariables;
		if (a1.length != b1.length)
			return false;
		var at = 0;
		while (at < a1.length) {
			if (a1[at + 1] != b1[at + 1] || a1[at + 2] != b1[at + 2] || a1[at + 3] != b1[at + 3]
				|| !sameFrames(compiler.backend.hl.HlFunction.HlDebugLocation.fromInt(a1[at]),
				compiler.backend.hl.HlFunction.HlDebugLocation.fromInt(b1[at]), forward, backward))
				return false;
			at += HlFunction.INLINE_VARIABLE_STRIDE;
		}
		return true;
	}

	/** Whether the anchors of `p` and `q` correspond as every other pair's have. */
	static function sameAnchor(p:compiler.backend.hl.HlFunction.HlDebugLocation,
			q:compiler.backend.hl.HlFunction.HlDebugLocation, forward:Map<Int, Int>, backward:Map<Int, Int>):Bool {
		var mapped = forward.get(p.anchor), origin = backward.get(q.anchor);
		if (mapped == null && origin == null) {
			forward.set(p.anchor, q.anchor);
			backward.set(q.anchor, p.anchor);
			return true;
		}
		return mapped == q.anchor && origin == p.anchor;
	}

	/** `HlDebugLocation.sameFrames` across builds: the calls' anchors correspond, not match. */
	static function sameFrames(p:compiler.backend.hl.HlFunction.HlDebugLocation,
			q:compiler.backend.hl.HlFunction.HlDebugLocation, forward:Map<Int, Int>, backward:Map<Int, Int>):Bool {
		while (p.isInlined()) {
			if (!q.isInlined() || p.inlinedFunction() != q.inlinedFunction())
				return false;
			p = p.inlinedAt();
			q = q.inlinedAt();
			if (p.located != q.located)
				return false;
			if (p.located
				&& (!sameAnchor(p, q, forward, backward) || p.line != q.line || p.column != q.column
				|| p.endLine != q.endLine || p.endColumn != q.endColumn || p.start != q.start || p.end != q.end
				|| p.generatedText != q.generatedText))
				return false;
		}
		return !q.isInlined();
	}
}

/**
 * What a section was collected from, in the indices of the run of builds whose tables it was collected from
 * (`HlRelocations.chain`): the types and globals it owns, the functions it imports with the type each had, and the natives it
 * names in order of first use; its functions are what its encoding read of them (`HlSectionReads.functionAt`). A build of the
 * same run checks these to keep the section without collecting it (`HlSectionWriter.unchanged`).
 */
typedef HlCollected = {
	final chain:Int;
	final ownedTypes:Array<Int>;

	/** The definitions of `ownedTypes`, which a later build can define otherwise in their slots. */
	final ownedDefinitions:Array<HlTypeDef>;

	/** The lifetime groups of `ownedTypes`, by position; null when none names one. */
	final ownedGroups:Null<Array<Null<String>>>;

	/** What `HlSectionWriter.sharedGroups` was: the groups of the shared definitions it may define. */
	final sharedGroups:String;

	final ownedGlobals:Array<Int>;
	final imports:Array<Int>;
	final importTypes:Array<Int>;
	final nativeOrder:Array<String>;
	final lazyGlobals:Array<String>;
}

/**
 * What each section owns, while a write that goes on from another's lists moves entries between sections: it copies the lists it
 * changes, as a write that fails leaves the others as they were, and marks their sections.
 */
@:allow(compiler.backend.hl)
class HlOwnedLists {
	final lists:Array<Array<Int>>;
	final marks:Array<Bool>;
	final copied:Map<Int, Bool> = [];

	public function new(lists:Array<Array<Int>>, marks:Array<Bool>) {
		this.lists = lists.copy();
		this.marks = marks;
	}

	/** Moves `entry` from the section `from` to `to`; one below 0 is no section. An entry that stays marks its section. */
	public function move(entry:Int, from:Int, to:Int):Void {
		if (to >= 0)
			marks[to] = true;
		if (from == to)
			return;
		if (from >= 0) {
			marks[from] = true;
			own(from).remove(entry);
		}
		if (to >= 0)
			own(to).push(entry);
	}

	function own(id:Int):Array<Int> {
		if (!copied.exists(id)) {
			copied.set(id, true);
			lists[id] = lists[id].copy();
		}
		return lists[id];
	}

	/** The lists, each in the order of its entries' keys. */
	public function ordered(key:(Int) -> String):Array<Array<Int>> {
		for (id in copied.keys())
			HlSectionWriter.orderByKey(lists[id], key);
		return lists;
	}
}

/**
 * Where a write put everything (`HlSectionWriter.assignHomes`) and what of its module the next write compares with its own to
 * tell which sections may read otherwise (`HlSectionWriter.continueHomes`): the number of the tables it was relocated into and
 * their lengths, the places of its functions, the hashes of the modules' texts, its snapshots, and the sections written, by
 * position. Nothing changes any of it once made: a write that adds to it adds to copies.
 */
@:allow(compiler.backend.hl)
class HlSectionLayout {
	public final serial:Int;
	public final functionIndices:Array<Int>;
	public final functionTypes:Array<Int>;
	public final paths:Array<String>;
	public final ids:SymbolMap<Int>;
	public final functionHomes:Array<Int>;
	public final typeHomes:Array<Int>;
	public final globalHomes:Array<Int>;
	public final types:Int;
	public final globals:Int;
	public final natives:Array<HlNative>;
	public final constants:Int;
	public final functionPositions:Array<Int>;
	public final nativePositions:Array<Int>;
	public final constantOfGlobal:Array<Int>;
	public final valueOfGlobal:Array<Int>;
	public final ownedFunctions:Array<Array<Int>>;
	public final ownedTypes:Array<Array<Int>>;
	public final ownedGlobals:Array<Array<Int>>;
	public final snapshotHomes:Map<Int, Int>;
	public final snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>;
	public final modules:Map<String, Int>;
	public final sections:Array<HlSectionEntry>;

	/** The loader's index of each function (`HlSectionOutput.linkedIndices`). */
	public final linked:Array<Int>;

	/** By type index, its lifetime group (`HlSectionWriter.typeGroups`). */
	public final typeGroups:Array<Null<String>>;

	/** Whether any function in this layout carried debug locations. */
	public final hasDebug:Bool;

	public function new(serial, functionIndices, functionTypes, paths, ids, functionHomes, typeHomes, globalHomes,
			types, globals,
			natives, constants, functionPositions, nativePositions, constantOfGlobal, valueOfGlobal,
			ownedFunctions, ownedTypes, ownedGlobals, snapshotHomes, snapshots, modules, sections, linked, typeGroups,
			hasDebug) {
		this.linked = linked;
		this.typeGroups = typeGroups;
		this.hasDebug = hasDebug;
		this.serial = serial;
		this.functionIndices = functionIndices;
		this.functionTypes = functionTypes;
		this.paths = paths;
		this.ids = ids;
		this.functionHomes = functionHomes;
		this.typeHomes = typeHomes;
		this.globalHomes = globalHomes;
		this.types = types;
		this.globals = globals;
		this.natives = natives;
		this.constants = constants;
		this.functionPositions = functionPositions;
		this.nativePositions = nativePositions;
		this.constantOfGlobal = constantOfGlobal;
		this.valueOfGlobal = valueOfGlobal;
		this.ownedFunctions = ownedFunctions;
		this.ownedTypes = ownedTypes;
		this.ownedGlobals = ownedGlobals;
		this.snapshotHomes = snapshotHomes;
		this.snapshots = snapshots;
		this.modules = modules;
		this.sections = sections;
	}

	/** The lifetime group of the type at `index` when this was written, or null. */
	public function groupOf(index:Int):Null<String>
		return index < typeGroups.length ? typeGroups[index] : null;
}
