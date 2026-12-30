import compiler.Frontend;
import compiler.backend.BackendTarget;
import compiler.backend.hl.HlBackend;
import compiler.backend.hl.HlBody;
import compiler.backend.hl.HlBody.HlBodyBuilder;
import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.backend.hl.HlOp;
import compiler.backend.hl.HlValidator;
import compiler.backend.hl.HlWriter;
import compiler.backend.hl.lower.HlLower;
import compiler.backend.hl.lower.HlRegisterAllocation;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.ValueText;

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
		println("PASS: lowered try/catch keeps its protected instructions between the trap and its handler");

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
			rejected = ValueText.of(error).contains("is not between it and its handler");
		expect(rejected, "an instruction of the try placed after its handler is rejected");
		println("PASS: an instruction that runs inside a trap but lies past its handler is rejected");

		verifyReleaseCleanup();
		verifyFallthroughConditionalJumps();
		verifyDynamicToDynMerge();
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
		println("PASS: release HL cleanup strips self-moves, dead constant loads, and fuses boolean branches");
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

	/**
	 * When dead-load removal empties both arms of a comparison diamond (e.g. a dead `token == null` right before a
	 * loop header), `cleanup` must not leave a zero-offset conditional jump: HashLink's JIT (`jit_regs.c`) flushes
	 * `PHI_NEXT` moves after `JCOND`, so a taken zero-offset conditional jump skips loop-entry phi initialization.
	 * Pure fall-through conditional jumps are removed, while potentially side-effecting object/dynamic comparison jumps
	 * retain a spacer op so their offset stays non-zero.
	 */
	static function verifyFallthroughConditionalJumps():Void {
		var alloc = new HlRegisterAllocation();

		// 1. Pure dead null-check diamond directly before a loop header: JumpNull + dead LoadBools + dead Jump/Labels
		// must all collapse so no zero-offset conditional jump remains.
		var pureBody = new HlBodyBuilder();
		pureBody.emit(HlOp.LoadInt, 2, 0);
		pureBody.emit(HlOp.JumpNull, 0, 1);
		pureBody.emit(HlOp.LoadBool, 3, 0);
		pureBody.emit(HlOp.Jump, 2);
		pureBody.emit(HlOp.Label, 1);
		pureBody.emit(HlOp.LoadBool, 3, 1);
		pureBody.emit(HlOp.Label, 2);
		pureBody.emit(HlOp.Label, 3);
		pureBody.emit(HlOp.Incr, 2);
		pureBody.emit(HlOp.JumpSignedLess, 2, 1, 3);
		pureBody.emit(HlOp.Return, 2);
		// regs: 0=obj arg, 1=i32 arg, 2=i32 counter, 3=bool dead
		alloc.cleanup(pureBody, [10, 1, 1, 3], 2, [], null, 1, 2);
		for (index in 0...pureBody.length) {
			var op:HlOp = pureBody.opcodes[index];
			expect(op != HlOp.JumpNull, "fall-through JumpNull must be removed when both arms become empty");
		}
		assertNoZeroOffsetConditionalJump(pureBody.finish(), "pure dead null-check diamond");

		// 2. Potentially side-effecting comparison jump (`JumpEqual` on non-integer types): JumpEqual stays, and
		// cleanup preserves a dead spacer op so the jump offset remains non-zero.
		var impureBody = new HlBodyBuilder();
		impureBody.emit(HlOp.JumpEqual, 0, 1, 1);
		impureBody.emit(HlOp.LoadBool, 2, 0);
		impureBody.emit(HlOp.Jump, 2);
		impureBody.emit(HlOp.Label, 1);
		impureBody.emit(HlOp.LoadBool, 2, 1);
		impureBody.emit(HlOp.Label, 2);
		impureBody.emit(HlOp.Return, 0);
		// regs: 0=obj arg, 1=obj arg, 2=bool dead
		alloc.cleanup(impureBody, [99, 99, 3], 2, [], null, 1, 2);
		var hasJumpEqual = false;
		for (index in 0...impureBody.length)
			if (impureBody.opcodes[index] == HlOp.JumpEqual)
				hasJumpEqual = true;
		expect(hasJumpEqual, "potentially impure object JumpEqual must be preserved");
		assertNoZeroOffsetConditionalJump(impureBody.finish(), "impure comparison diamond");

		// 3. End-to-end release lowering + HL JIT execution of a dead null-check diamond before a loop with an
		// initialized loop counter (the exact shape from ModuleReachability.finish / publishFunctionsOneShot).
		var program =
			Frontend.compile("
			class Token {
				public var cancelled:Bool;
				public function new(cancelled:Bool) this.cancelled = cancelled;
				public function check():Void {
					if (cancelled)
						throw 'cancelled';
				}
			}
			@:noInline function scan(items:Array<Int>, token:Null<Token>):Int {
				var total = 0;
				var unused = token == null;
				for (item in items) {
					if (token != null)
						token.check();
					total += item;
				}
				return total;
			}
			function main():Int {
				var items = [10, 11, 21];
				var a = scan(items, null);
				var b = scan(items, new Token(false));
				return a == 42 && b == 42 ? 42 : 1;
			}
		");
		var code = HlLower.lowerStableMeasured(program, new compiler.backend.hl.incremental.HlSymbolTable(),
			new Map<String, Int>(), null, null, 0, false).code;
		HlValidator.validate(code, null, false);
		for (fn in code.functions)
			assertNoZeroOffsetConditionalJump(fn.body, 'function #${fn.functionIndex}');
		var path = SuiteOutput.path("hl-fallthrough-cond-jump.hl");
		var bytes = new HlBackend().compile(program, {
			target: BackendTarget.HashLink,
			debugNames: false,
			developmentMetadata: false
		}).bytes;
		HostFiles.writeBytes(path, bytes);
		var status = ProcessStatus.run(TestHashLink.vm(), [path]);
		expect(status == 42, 'expected HL VM exit 42 for dead null-check before loop, got $status');
		println("PASS: release HL cleanup never leaves a zero-offset conditional jump before a loop header");
	}

	/**
	 * Converting an already-dynamic HL value (`Array`, `Obj`, `Enum`, etc.) to `Dynamic` at the fall-through edge of a
	 * merge block or before a loop header must lower to `UnsafeCast`/`Move` rather than `ToDyn`: HashLink's JIT
	 * lowers `OToDyn` on dynamic types to a zero-instruction register alias, causing `split_block` to merge all
	 * incoming edges into the `OToDyn` block and clobber the merged register (the `TomlParser.Table.toDynamic` bug).
	 */
	static function verifyDynamicToDynMerge():Void {
		var program =
			Frontend.compile("
			enum Entry {
				Value(value:Dynamic);
				Child(table:Tbl);
				Tables(tables:Array<Tbl>);
			}
			class Tbl {
				public final names:Array<String> = [];
				public final entries:Map<String, Entry> = new Map<String, Entry>();
				public function new() {}
				public function add(name:String, entry:Entry):Void {
					names.push(name);
					entries.set(name, entry);
				}
				@:noInline public function toDynamic():Dynamic {
					var result:Dynamic = {};
					for (name in names)
						runtime.DynamicAccess.setField(result, name, switch entries.get(name) {
							case Value(value): value;
							case Child(table): table.toDynamic();
							case Tables(tables): [for (table in tables) table.toDynamic()];
							case null: null;
						});
					return result;
				}
			}
			@:noInline function pick(tag:Int, val:Dynamic, arr:Array<Int>):Array<Dynamic> {
				var out:Array<Dynamic> = [];
				for (i in 0...1) {
					var v:Dynamic = if (tag == 0) {
						val;
					} else if (tag == 1) {
						null;
					} else {
						var res:Array<Dynamic> = [];
						for (x in arr)
							res.push(x);
						res;
					};
					out.push(v);
				}
				return out;
			}
			@:noInline function beforeLoop(arr:Array<Int>):Int {
				var d:Dynamic = arr;
				var sum = 0;
				for (x in arr) {
					if (x == 2)
						d = 99;
					sum += x;
				}
				return d == 99 ? sum : -1;
			}
			function main():Int {
				var root = new Tbl();
				root.add('version', Value(1));
				root.add('name', Value('ok'));
				var child = new Tbl();
				child.add('k', Value(7));
				root.add('child', Child(child));
				root.add('list', Tables([child]));
				var doc:Dynamic = root.toDynamic();
				if (runtime.DynamicAccess.field(doc, 'version') != 1)
					return 2;
				if (runtime.DynamicAccess.field(doc, 'name') != 'ok')
					return 3;
				if (runtime.DynamicAccess.field(runtime.DynamicAccess.field(doc, 'child'), 'k') != 7)
					return 4;
				var list:Array<Dynamic> = runtime.DynamicAccess.field(doc, 'list');
				if (list == null || list.length != 1 || runtime.DynamicAccess.field(list[0], 'k') != 7)
					return 5;
				var p0 = pick(0, 123, [1, 2]);
				if (p0[0] != 123)
					return 6;
				var p1 = pick(1, 123, [1, 2]);
				if (p1[0] != null)
					return 7;
				var p2 = pick(2, 123, [1, 2]);
				var arr2:Array<Dynamic> = p2[0];
				if (arr2 == null || arr2.length != 2 || arr2[1] != 2)
					return 8;
				if (beforeLoop([1, 2, 3]) != 6)
					return 9;
				return 42;
			}
		");
		var path = SuiteOutput.path("hl-dynamic-todyn-merge.hl");
		var bytes = new HlBackend().compile(program, {
			target: BackendTarget.HashLink,
			debugNames: false,
			developmentMetadata: false
		}).bytes;
		HostFiles.writeBytes(path, bytes);
		var status = ProcessStatus.run(TestHashLink.vm(), [path]);
		expect(status == 42, 'expected HL VM exit 42 for dynamic ToDyn merge/loop repro, got $status');
		println("PASS: dynamic ToDyn conversions before merge points and loop headers lower safely");
	}

	static function assertNoZeroOffsetConditionalJump(body:HlBody, label:String):Void {
		var positions = HlWriter.layoutBody(body);
		var labelPos = new Map<Int, Int>();
		for (index in 0...body.length)
			if (body.opcode(index) == HlOp.Label)
				labelPos.set(body.argA(index), positions[index]);
		for (index in 0...body.length) {
			var op = body.opcode(index);
			if (op == HlOp.Jump || op == HlOp.Trap || op == HlOp.Switch)
				continue;
			var target = HlWriter.jumpTargetAt(body, index);
			if (target < 0)
				continue;
			var targetPos = labelPos.get(target);
			if (targetPos == null)
				throw 'missing label L$target in $label';
			var offset = targetPos - (positions[index] + 1);
			expect(offset != 0, 'zero-offset conditional jump ($op -> L$target) at $index in $label');
		}
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
