package compiler.backend.hl;

/** Structural comparison of two lowered functions: type, slot, registers, opcodes, debug locations and assignments. */
class HlFunctionEquality {
	/**
	 * Null when the functions are the same; otherwise the first difference. Without `indexed`, the indices of table entries
	 * (constants, types, globals, functions, debug names) and the slot are not compared: two functions lowered in builds that
	 * number their tables apart are the same code when the rest is the same and those indices name the same entries, which the
	 * caller compares (`HlSectionWriter`), as it does their debug locations, which are not compared then either.
	 */
	public static function difference(a:HlFunction, b:HlFunction, indexed:Bool = true):Null<String> {
		if (indexed && a.type != b.type)
			return 'type ${a.type} and ${b.type}';
		if (indexed && a.functionIndex != b.functionIndex)
			return 'slot ${a.functionIndex} and ${b.functionIndex}';
		if (a.registerCount != b.registerCount)
			return 'register counts ${a.registerCount} and ${b.registerCount}';
		if (indexed) {
			var aRegisters = a.registers, bRegisters = b.registers;
			for (index in 0...aRegisters.length)
				if (aRegisters[index] != bRegisters[index])
					return 'register $index is type ${aRegisters[index]} and ${bRegisters[index]}';
		}
		// Two functions are the same when their labels correspond one to one, whatever numbers they have.
		var left = a.body, right = b.body;
		if (left.length != right.length)
			return 'opcode counts ${left.length} and ${right.length}';
		var forward:Map<Int, Int> = [], backward:Map<Int, Int> = [];
		for (index in 0...left.length)
			if (!sameAt(left, right, index, forward, backward, indexed))
				return 'opcode $index is ${left.decodeAt(index)} and ${right.decodeAt(index)}';
		if (indexed) {
			var aLocs = a.debugLocations, bLocs = b.debugLocations;
			if (aLocs.length != bLocs.length)
				return 'debug location counts ${aLocs.length} and ${bLocs.length}';
			for (index in 0...aLocs.length) {
				var x = aLocs[index], y = bLocs[index];
				if (x != y
					&& (x.anchor != y.anchor || x.line != y.line || x.column != y.column || x.endLine != y.endLine
					|| x.endColumn != y.endColumn
					|| x.generatedText != y.generatedText || x.start != y.start || x.end != y.end
					|| x.flags != y.flags || !compiler.backend.hl.HlFunction.HlDebugLocation.sameFrames(x, y)))
					return 'debug location $index differs';
			}
			if (!sameInlineVariables(a.inlineVariables, b.inlineVariables))
				return 'inline variables differ';
		}
		var aAssign = a.packedDebugAssignments, bAssign = b.packedDebugAssignments;
		if (aAssign.length != bAssign.length)
			return 'debug assignment counts ${Math.trunc(aAssign.length / 3)} and ${Math.trunc(bAssign.length / 3)}';
		var at = 0;
		while (at < aAssign.length) {
			if ((indexed && aAssign[at] != bAssign[at]) || aAssign[at + 1] != bAssign[at + 1]
				|| aAssign[at + 2] != bAssign[at + 2])
				return 'debug assignment ${Math.trunc(at / 3)} differs';
			at += 3;
		}
		return null;
	}

	static function sameInlineVariables(a:std.collections.ReadonlyArray<Int>,
			b:std.collections.ReadonlyArray<Int>):Bool {
		if (a.length != b.length)
			return false;
		var at = 0;
		while (at < a.length) {
			if (a[at + 1] != b[at + 1] || a[at + 2] != b[at + 2] || a[at + 3] != b[at + 3]
				|| !compiler.backend.hl.HlFunction.HlDebugLocation
				.sameFrames(compiler.backend.hl.HlFunction.HlDebugLocation.fromInt(a[at]),
				compiler.backend.hl.HlFunction.HlDebugLocation.fromInt(b[at])))
				return false;
			at += compiler.backend.hl.HlFunction.INLINE_VARIABLE_STRIDE;
		}
		return true;
	}

	static function sameAt(left:HlBody, right:HlBody, index:Int, forward:Map<Int, Int>, backward:Map<Int, Int>,
			indexed:Bool):Bool {
		var op = left.opcode(index);
		if (op != right.opcode(index))
			return false;
		var la = left.argA(index),
			lb = left.argB(index),
			lc = left.argC(index),
			ld = left.argD(index),
			ra = right.argA(index),
			rb = right.argB(index),
			rc = right.argC(index),
			rd = right.argD(index);
		return switch op {
			case HlOp.LoadInt | HlOp.LoadFloat | HlOp.LoadString | HlOp.LoadType | HlOp.GlobalGet | HlOp.Call0
				| HlOp.StaticClosure:
				la == ra && (!indexed || lb == rb);
			case HlOp.GlobalSet:
				(!indexed || la == ra) && lb == rb;
			case HlOp.Call1 | HlOp.InstanceClosure | HlOp.New | HlOp.AllocArray:
				la == ra && (!indexed || lb == rb) && lc == rc;
			case HlOp.DynGet:
				la == ra && lb == rb && (!indexed || lc == rc);
			case HlOp.Call2:
				la == ra && (!indexed || lb == rb) && lc == rc && ld == rd;
			case HlOp.CallN:
				la == ra && (!indexed || lb == rb) && samePool(left, right, lc, ld, rc, rd);
			case HlOp.CallClosure | HlOp.CallMethod | HlOp.MakeEnum:
				la == ra && lb == rb && samePool(left, right, lc, ld, rc, rd);
			case HlOp.Trap:
				la == ra && sameLabel(lb, rb, forward, backward) && lc == rc;
			case HlOp.JumpNull | HlOp.JumpTrue | HlOp.JumpFalse | HlOp.JumpNotNull:
				la == ra && sameLabel(lb, rb, forward, backward);
			case HlOp.JumpSignedLessOrEqual | HlOp.JumpSignedLess | HlOp.JumpUnsignedLess | HlOp.JumpEqual
				| HlOp.JumpSignedGreaterOrEqual | HlOp.JumpUnsignedGreaterOrEqual | HlOp.JumpSignedGreater
				| HlOp.JumpNotEqual | HlOp.JumpNotLess | HlOp.JumpNotGreaterOrEqual:
				la == ra && lb == rb && sameLabel(lc, rc, forward, backward);
			case HlOp.Jump | HlOp.Label:
				sameLabel(la, ra, forward, backward);
			// The reader or writer, the record type and the name are table entries; the field is the record's own.
			case HlOp.StructGet | HlOp.StructSet:
				la == ra && lb == rb && left.pool[lc + 2] == right.pool[rc + 2]
					&& (!indexed || samePool(left, right, lc, ld, rc, rd));
			case HlOp.Switch:
				if (la != ra || ld != rd) false else {
					var matched = true;
					for (offset in 0...ld)
						if (!sameLabel(left.pool[lc + offset], right.pool[rc + offset], forward, backward)) {
							matched = false;
							break;
						}
					matched;
				}
			default:
				la == ra && lb == rb && lc == rc && ld == rd;
		};
	}

	static function samePool(left:HlBody, right:HlBody, lStart:Int, lCount:Int, rStart:Int, rCount:Int):Bool {
		if (lCount != rCount)
			return false;
		for (offset in 0...lCount)
			if (left.pool[lStart + offset] != right.pool[rStart + offset])
				return false;
		return true;
	}

	static function sameLabel(a:Int, b:Int, forward:Map<Int, Int>, backward:Map<Int, Int>):Bool {
		var mapped = forward.get(a), origin = backward.get(b);
		if (mapped == null && origin == null) {
			forward.set(a, b);
			backward.set(b, a);
			return true;
		}
		return mapped == b && origin == a;
	}
}
