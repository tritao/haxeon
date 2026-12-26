import compiler.Frontend;
import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.backend.hl.HlValidator;
import compiler.backend.hl.lower.HlLower;

/**
 * Every instruction that can run while a trap is active lies between the trap and its handler, as the HashLink JIT assumes
 * (it keeps a try's registers for the catch over that range). Lowered try/catch code satisfies it; an instruction of the try
 * moved past the handler, reached by a jump out and returning by a jump back, is rejected.
 */
class HlTrapRegionMain {
	static function main():Void {
		var code =
			HlLower.lower(Frontend.compile("
			@:noInline function fail(n:Int):Int { if (n > 1) throw 'stop'; return n; }
			function main():Int {
				var total = 0;
				try {
					total = fail(1) + 1;
					total = fail(2) + total;
				} catch (e:String) {
					total += 40;
				}
				return total;
			}
		"));
		HlValidator.validate(code, null, false);
		Sys.println("PASS: lowered try/catch keeps its protected instructions between the trap and its handler");

		var tampered = false;
		for (fnIndex in 0...code.functions.length) {
			var fn = code.functions[fnIndex];
			var trap = -1;
			for (index in 0...fn.opcodes.length)
				switch fn.opcodes[index] {
					case Trap(_, _, _) if (trap < 0):
						trap = index;
					default:
				}
			if (trap < 0)
				continue;
			// The first call inside the try runs out of line, after everything else, and jumps back.
			var moved = -1;
			for (index in trap + 1...fn.opcodes.length)
				switch fn.opcodes[index] {
					case Call1(_, _, _), Call2(_, _, _, _), CallN(_, _, _) if (moved < 0):
						moved = index;
					default:
				}
			var opcodes = fn.opcodes,
				instruction = opcodes[moved],
				back = 0;
			for (opcode in opcodes)
				switch opcode {
					case Label(id) if (id >= back):
						back = id + 1;
					default:
				}
			var out = back + 1;
			opcodes[moved] = HlInstruction.Jump(out);
			opcodes.insert(moved + 1, HlInstruction.Label(back));
			opcodes.push(HlInstruction.Label(out));
			opcodes.push(instruction);
			opcodes.push(HlInstruction.Jump(back));
			// One debug location per instruction: the moved one keeps its own.
			var locations = fn.debugLocations;
			if (locations.length > 0) {
				var edited = locations.copy(), location = edited[moved];
				edited.insert(moved + 1, location);
				for (_ in 0...3)
					edited.push(location);
				locations = edited;
			}
			code.functions[fnIndex] = new compiler.backend.hl.HlFunction(fn.type, fn.functionIndex, fn.registers,
				opcodes,
				locations, fn.debugAssignments);
			tampered = true;
			break;
		}
		expect(tampered, "the program has a function with a trap");
		var rejected = false;
		try
			HlValidator.validate(code, null, false)
		catch (error:Dynamic)
			rejected = Std.string(error).indexOf("is not between it and its handler") >= 0;
		expect(rejected, "an instruction of the try placed after its handler is rejected");
		Sys.println("PASS: an instruction that runs inside a trap but lies past its handler is rejected");

		verifyReleaseCleanup();
	}

	/**
	 * Release HL lowering eliminates self-moves, dead constant loads left by fused jumps and `Incr`/`Decr`,
	 * and fuses boolean equality branches into `JumpTrue`/`JumpFalse` while keeping validation intact.
	 */
	static function verifyReleaseCleanup():Void {
		var program =
			Frontend.compile("
			@:noInline function work(n:Int, s:Null<String>, flag:Bool):Int {
				var count = 0;
				if (s != null) count++;
				if (flag == false) count += 2;
				for (i in 0...n)
					if ((i & 1) == 0) count++;
				return count;
			}
			function main():Int return work(10, 'ok', false) + work(5, null, true);
		");
		var indices:Map<String, Int> = [];
		var code = HlLower.lowerStableMeasured(program, new compiler.backend.hl.incremental.HlSymbolTable(), indices,
			null, null, 0, false).code;
		HlValidator.validate(code, null, false);
		var workIndex = indices.get(Frontend.functionName("work"));
		expect(workIndex != null, "work function present in lowered release module");
		var foundWork = false;
		for (fn in code.functions) {
			for (op in fn.opcodes)
				switch op {
					case Move(dst, src):
						expect(dst != src, "release lowering must eliminate self-moves");
					default:
				}
			if (fn.functionIndex != workIndex)
				continue;
			foundWork = true;
			var hasJumpNull = false, hasIncr = false, hasJumpBool = false;
			for (index in 0...fn.opcodes.length) {
				switch fn.opcodes[index] {
					case LoadNull(_):
						throw "dead LoadNull left in work";
					case JumpNull(_, _) | JumpNotNull(_, _):
						hasJumpNull = true;
					case Incr(_) | Decr(_):
						hasIncr = true;
						if (index > 0)
							switch fn.opcodes[index - 1] {
								case LoadInt(_, _): throw "dead LoadInt left before Incr/Decr";
								default:
							}
					case JumpTrue(_, _) | JumpFalse(_, _):
						hasJumpBool = true;
					default:
				}
			}
			expect(hasJumpNull && hasIncr && hasJumpBool,
				"expected work function to emit null jump, bool jump, and Incr without dead loads");
		}
		expect(foundWork, "work function found in release module");
		verifyNoFallthroughConditionalJump();
		Sys.println("PASS: release HL cleanup strips self-moves, dead constant loads, and fuses boolean branches");
	}

	/**
	 * Deleting a dead pure definition (such as an unused boolean result) between a conditional jump and its target
	 * label must also eliminate the now fall-through conditional jump, so HashLink JIT never sees a zero-offset
	 * conditional branch onto a loop header `OLabel`.
	 */
	static function verifyNoFallthroughConditionalJump():Void {
		var program =
			Frontend.compile("
			@:noInline function scan(items:Array<Null<String>>):Int {
				var i = 0, seen = 0;
				while (i < items.length) {
					var cur = items[i++];
					var unused = cur != null;
					if (cur != null) seen++;
				}
				return seen;
			}
			function main():Int return scan(['a', null, 'b']);
		");
		var indices:Map<String, Int> = [];
		var code = HlLower.lowerStableMeasured(program, new compiler.backend.hl.incremental.HlSymbolTable(), indices,
			null, null, 0, false).code;
		HlValidator.validate(code, null, false);
		for (fn in code.functions) {
			var ops = fn.opcodes;
			for (i in 0...ops.length) {
				var target = switch ops[i] {
					case Jump(l) | JumpTrue(_, l) | JumpFalse(_, l) | JumpNull(_, l) | JumpNotNull(_, l)
						| JumpSignedLessOrEqual(_, _, l) | JumpSignedLess(_, _, l) | JumpUnsignedLess(_, _, l)
						| JumpEqual(_, _, l) | JumpSignedGreaterOrEqual(_, _, l) | JumpUnsignedGreaterOrEqual(_, _, l)
						| JumpSignedGreater(_, _, l) | JumpNotEqual(_, _, l) | JumpNotLess(_, _, l)
						| JumpNotGreaterOrEqual(_, _, l): l;
					default: -1;
				};
				if (target < 0)
					continue;
				var next = i + 1;
				while (next < ops.length)
					switch ops[next] {
						case Label(id):
							if (id == target)
								throw 'fall-through jump at $i to immediately following label $target';
							next++;
						default:
							break;
					}
			}
		}
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
