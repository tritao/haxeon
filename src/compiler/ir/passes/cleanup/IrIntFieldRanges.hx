package compiler.ir.passes.cleanup;

import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrValueId;
import std.Int64;

/**
 * Sound bounded `I32` interval analysis over the final IR program that rewrites
 * `IrOpcode.Mod(a, b)` to `IrOpcode.UnsignedMod(a, b)` whenever `a >= 0` and `b > 0`
 * are provably guaranteed without 32-bit signed overflow.
 *
 * Tracks `I32` instance fields on ordinary managed classes (`nativeLayout == null && !isValue`)
 * and `I32` static fields, seeded with their zero-initialization range `[0, 0]`. Any field
 * reachable by a non-class `FieldSet`, `StructureSet`, or reflective write is invalidated
 * to `TOP` (`[INT32_MIN, INT32_MAX]`).
 */
class IrIntFieldRanges {
	static inline final I32_MIN = -2147483648;
	static inline final I32_MAX = 2147483647;
	static inline final MAX_FIELD_ITERATIONS = 8;
	static inline final MAX_LOCAL_ITERATIONS = 6;
	static inline final MAX_BASE_DEPTH = 256;

	static final MIN64 = Int64.ofInt(I32_MIN);
	static final MAX64 = Int64.ofInt(I32_MAX);

	final objects:Array<IrObject>;
	final objectIndices:SymbolMap<Int> = new SymbolMap();
	final bases:Array<Int> = [];
	final fieldSlotBase:Array<Int> = [];
	final fieldMin:Array<Int> = [];
	final fieldMax:Array<Int> = [];
	final fieldTrackable:Array<Bool> = [];
	final fieldNameLookup:Array<SymbolMap<Int>> = [];
	final slotsByFieldName:SymbolMap<Array<Int>> = new SymbolMap();

	final globalIndices:SymbolMap<Int> = new SymbolMap();
	final globalMin:Array<Int> = [];
	final globalMax:Array<Int> = [];
	final globalTrackable:Array<Bool> = [];

	var valMin:Array<Int> = [];
	var valMax:Array<Int> = [];
	var valHas:Array<Bool> = [];
	var valIsI32:Array<Bool> = [];
	var phiChanged:Array<Bool> = [];

	function new(program:IrProgram) {
		this.objects = program.objects;
		for (i in 0...objects.length) {
			var obj = objects[i];
			objectIndices.set(SymbolTable.intern(obj.name), i);
			bases.push(-1);
		}
		for (i in 0...objects.length) {
			var base = objects[i].base;
			if (base != null) {
				var baseIdx = objectIndices.get(SymbolTable.intern(base));
				if (baseIdx != null)
					bases[i] = baseIdx;
			}
		}
		for (i in 0...objects.length) {
			var obj = objects[i];
			var objTrackable = obj.nativeLayout == null && !obj.isValue;
			var nameMap = new SymbolMap<Int>();
			fieldNameLookup.push(nameMap);
			fieldSlotBase.push(fieldMin.length);
			for (field in obj.fields) {
				var slot = fieldMin.length;
				var fId = SymbolTable.intern(field.name);
				nameMap.set(fId, slot);
				var byName = slotsByFieldName.get(fId);
				if (byName == null) {
					byName = [];
					slotsByFieldName.set(fId, byName);
				}
				byName.push(slot);
				var trackable = objTrackable && field.nativeLayout == null && field.type.match(I32);
				fieldTrackable.push(trackable);
				if (trackable) {
					fieldMin.push(0);
					fieldMax.push(0);
				} else {
					fieldMin.push(I32_MIN);
					fieldMax.push(I32_MAX);
				}
			}
		}
		for (i in 0...program.staticFields.length) {
			var sf = program.staticFields[i];
			globalIndices.set(SymbolTable.intern(sf.name), i);
			var trackable = sf.type.match(I32);
			globalTrackable.push(trackable);
			if (trackable) {
				globalMin.push(0);
				globalMax.push(0);
			} else {
				globalMin.push(I32_MIN);
				globalMax.push(I32_MAX);
			}
		}
	}

	/** Runs whole-program `I32` range analysis and rewrites provably non-negative `Mod` rows to `UnsignedMod`. */
	public static function run(program:IrProgram, ?scratch:IrPassScratch, ?rewrittenIndices:Array<Int>):Int {
		var hasAnyMod = false;
		for (fn in program.functions) {
			if (fn.mayContain(IrOpcode.Mod)) {
				hasAnyMod = true;
				break;
			}
		}
		if (!hasAnyMod)
			return 0;

		var analysis = new IrIntFieldRanges(program);
		analysis.invalidateEscapedWrites(program.functions);
		analysis.solveFields(program.functions);
		var rewritten = analysis.rewriteProgram(program, scratch, rewrittenIndices);
		var statsEnv = HostEnv.variable("HAXEON_IR_INT_RANGES_STATS");
		if (statsEnv != null && !statsEnv.isEmpty() && statsEnv != "0") {
			var trackedFields = 0;
			for (t in analysis.fieldTrackable)
				if (t) trackedFields++;
			ErrorStream.write('IR_INT_RANGES rewritten=$rewritten trackedFields=$trackedFields totalFields=${analysis.fieldTrackable.length}\n');
		}
		return rewritten;
	}

	function invalidateFieldSlot(slot:Int):Void {
		fieldMin[slot] = I32_MIN;
		fieldMax[slot] = I32_MAX;
		fieldTrackable[slot] = false;
	}

	function invalidateFieldByName(fId:SymbolId):Void {
		var slots = slotsByFieldName.get(fId);
		if (slots == null)
			return;
		for (slot in slots)
			invalidateFieldSlot(slot);
	}

	function invalidateAllInstanceFields():Void {
		for (slot in 0...fieldTrackable.length)
			invalidateFieldSlot(slot);
	}

	function resolveFieldSlot(ownerId:SymbolId, fId:SymbolId):Int {
		if (ownerId.isNone())
			return -1;
		var idx = objectIndices.get(ownerId);
		var depth = 0;
		while (idx != null && idx >= 0 && depth++ < MAX_BASE_DEPTH) {
			var found = fieldNameLookup[idx].get(fId);
			if (found != null)
				return found;
			idx = bases[idx];
		}
		return -1;
	}

	static inline function isReflectiveWrite(symbol:String):Bool
		return switch symbol {
			case "__reflect_set_field", "__reflect_delete_field", "__reflect_object_set_field": true;
			default: false;
		};

	/** Invalidates any instance field that may be written through dynamic, structural, or reflective paths. */
	function invalidateEscapedWrites(functions:Array<IrFunction>):Void {
		for (fn in functions) {
			var hasFieldSet = fn.mayContain(IrOpcode.FieldSet);
			var hasStructSet = fn.mayContain(IrOpcode.StructureSet);
			var hasCall = fn.mayContain(IrOpcode.Call);
			if (!hasFieldSet && !hasStructSet && !hasCall)
				continue;
			var body = fn.encodedBody();
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var op = body.opcode(row);
					if (op == IrOpcode.FieldSet) {
						var sym = body.symbol(row);
						var recv = body.resolve(body.operand(row, 0));
						var slot = -1;
						switch body.valueType(recv) {
							case Obj(ownerId):
								slot = resolveFieldSlot(ownerId, sym.symbolId());
							default:
						}
						if (slot < 0)
							invalidateFieldByName(sym.symbolId());
					} else if (op == IrOpcode.StructureSet) {
						invalidateFieldByName(body.symbol(row).symbolId());
					} else if (op == IrOpcode.Call) {
						var callee = body.symbol(row).name;
						if (isReflectiveWrite(callee)) {
							if (body.operandCount(row) >= 2) {
								var nameDef = body.definingRow(body.resolve(body.operand(row, 1)));
								if (nameDef >= 0 && body.opcode(nameDef) == IrOpcode.ConstString)
									invalidateFieldByName(SymbolTable.intern(body.string(nameDef)));
								else {
									invalidateAllInstanceFields();
									return;
								}
							} else {
								invalidateAllInstanceFields();
								return;
							}
						}
					}
					row = body.nextRow(row);
				}
			}
		}
	}

	function solveFields(functions:Array<IrFunction>):Void {
		var writers:Array<IrFunction> = [];
		for (fn in functions) {
			if (fn.mayContain(IrOpcode.FieldSet) || fn.mayContain(IrOpcode.GlobalSet))
				writers.push(fn);
		}
		if (writers.length == 0)
			return;

		var iter = 0;
		while (iter < MAX_FIELD_ITERATIONS) {
			var changed = false;
			var isLast = iter == MAX_FIELD_ITERATIONS - 1;
			for (fn in writers) {
				var body = fn.encodedBody();
				analyzeBody(body);
				if (joinFieldWrites(body, isLast))
					changed = true;
			}
			if (!changed)
				break;
			iter++;
		}
	}

	function joinFieldWrites(body:IrBody, widenIfGrowing:Bool):Bool {
		var i32 = body.typeId(I32);
		var changed = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == IrOpcode.FieldSet && body.operandCount(row) == 2) {
					var val = body.resolve(body.operand(row, 1));
					if (body.valueTypeId(val) == i32) {
						var recv = body.resolve(body.operand(row, 0));
						switch body.valueType(recv) {
							case Obj(ownerId):
								var slot = resolveFieldSlot(ownerId, body.symbol(row).symbolId());
								if (slot >= 0 && fieldTrackable[slot] && valHas[val]) {
									var nMin = valMin[val] < fieldMin[slot] ? valMin[val] : fieldMin[slot];
									var nMax = valMax[val] > fieldMax[slot] ? valMax[val] : fieldMax[slot];
									if (nMin != fieldMin[slot] || nMax != fieldMax[slot]) {
										if (widenIfGrowing) {
											invalidateFieldSlot(slot);
										} else {
											fieldMin[slot] = nMin;
											fieldMax[slot] = nMax;
										}
										changed = true;
									}
								}
							default:
						}
					}
				} else if (op == IrOpcode.GlobalSet && body.operandCount(row) == 1) {
					var val = body.resolve(body.operand(row, 0));
					if (body.valueTypeId(val) == i32) {
						var gSlot = globalIndices.get(body.symbol(row).symbolId());
						if (gSlot != null && globalTrackable[gSlot] && valHas[val]) {
							var nMin = valMin[val] < globalMin[gSlot] ? valMin[val] : globalMin[gSlot];
							var nMax = valMax[val] > globalMax[gSlot] ? valMax[val] : globalMax[gSlot];
							if (nMin != globalMin[gSlot] || nMax != globalMax[gSlot]) {
								if (widenIfGrowing) {
									globalMin[gSlot] = I32_MIN;
									globalMax[gSlot] = I32_MAX;
									globalTrackable[gSlot] = false;
								} else {
									globalMin[gSlot] = nMin;
									globalMax[gSlot] = nMax;
								}
								changed = true;
							}
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		return changed;
	}

	function ensureValueBuffers(count:Int):Void {
		if (valMin.length < count) {
			valMin.resize(count, I32_MIN);
			valMax.resize(count, I32_MAX);
			valHas.resize(count, false);
			valIsI32.resize(count, false);
			phiChanged.resize(count, false);
		}
	}

	inline function setRange(v:Int, lo:Int, hi:Int):Bool {
		if (!valHas[v]) {
			valHas[v] = true;
			valMin[v] = lo;
			valMax[v] = hi;
			return true;
		}
		if (valMin[v] != lo || valMax[v] != hi) {
			valMin[v] = lo;
			valMax[v] = hi;
			return true;
		}
		return false;
	}

	inline function setTop(v:Int):Bool
		return setRange(v, I32_MIN, I32_MAX);

	function analyzeBody(body:IrBody):Void {
		var count = body.valueLimit();
		ensureValueBuffers(count);
		var i32 = body.typeId(I32);
		for (v in 0...count) {
			var isInt = body.valueTypeId(IrValueId.of(v)) == i32;
			valIsI32[v] = isInt;
			valHas[v] = isInt;
			valMin[v] = I32_MIN;
			valMax[v] = I32_MAX;
			phiChanged[v] = false;
		}
		// Reset phi and defined instruction outputs to bottom so local fixed-point converges tightly.
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists() && valIsI32[out])
					valHas[out] = false;
				row = body.nextRow(row);
			}
		}

		for (iter in 0...MAX_LOCAL_ITERATIONS) {
			var changed = false;
			var isLast = iter == MAX_LOCAL_ITERATIONS - 1;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var out = body.output(row);
					if (out.exists() && valIsI32[out]) {
						var op = body.opcode(row);
						var rowChanged = evalRow(body, row, op, out, i32);
						if (rowChanged) {
							changed = true;
							if (op == IrOpcode.Phi)
								phiChanged[out] = true;
						}
						if (isLast && op == IrOpcode.Phi && rowChanged)
							setTop(out);
					}
					row = body.nextRow(row);
				}
			}
			if (!changed)
				break;
		}
	}

	function evalRow(body:IrBody, row:Int, op:IrOpcode, out:Int, i32:Int):Bool {
		return switch op {
			case IrOpcode.ConstInt:
				var c = body.aux(row);
				setRange(out, c, c);
			case IrOpcode.ArraySize, IrOpcode.StringLength, IrOpcode.EnumIndex:
				setRange(out, 0, I32_MAX);
			case IrOpcode.StringByteAt:
				setRange(out, 0, 255);
			case IrOpcode.FieldGet:
				if (body.operandCount(row) >= 1) {
					var recv = body.resolve(body.operand(row, 0));
					switch body.valueType(recv) {
						case Obj(ownerId):
							var slot = resolveFieldSlot(ownerId, body.symbol(row).symbolId());
							if (slot >= 0 && fieldTrackable[slot])
								setRange(out, fieldMin[slot], fieldMax[slot]);
							else
								setTop(out);
						default:
							setTop(out);
					}
				} else {
					setTop(out);
				}
			case IrOpcode.GlobalGet:
				var gSlot = globalIndices.get(body.symbol(row).symbolId());
				if (gSlot != null && globalTrackable[gSlot])
					setRange(out, globalMin[gSlot], globalMax[gSlot]);
				else
					setTop(out);
			case IrOpcode.Add:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						var lo = Int64.add(Int64.ofInt(valMin[a]), Int64.ofInt(valMin[b]));
						var hi = Int64.add(Int64.ofInt(valMax[a]), Int64.ofInt(valMax[b]));
						if (Int64.compare(lo, MIN64) >= 0 && Int64.compare(hi, MAX64) <= 0)
							setRange(out, Int64.toInt(lo), Int64.toInt(hi));
						else
							setTop(out);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.Sub:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						var lo = Int64.sub(Int64.ofInt(valMin[a]), Int64.ofInt(valMax[b]));
						var hi = Int64.sub(Int64.ofInt(valMax[a]), Int64.ofInt(valMin[b]));
						if (Int64.compare(lo, MIN64) >= 0 && Int64.compare(hi, MAX64) <= 0)
							setRange(out, Int64.toInt(lo), Int64.toInt(hi));
						else
							setTop(out);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.Mul:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						var a0 = Int64.ofInt(valMin[a]), a1 = Int64.ofInt(valMax[a]);
						var b0 = Int64.ofInt(valMin[b]), b1 = Int64.ofInt(valMax[b]);
						var p1 = Int64.mul(a0, b0), p2 = Int64.mul(a0, b1);
						var p3 = Int64.mul(a1, b0), p4 = Int64.mul(a1, b1);
						var lo = min64(min64(p1, p2), min64(p3, p4));
						var hi = max64(max64(p1, p2), max64(p3, p4));
						if (Int64.compare(lo, MIN64) >= 0 && Int64.compare(hi, MAX64) <= 0)
							setRange(out, Int64.toInt(lo), Int64.toInt(hi));
						else
							setTop(out);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.Mod, IrOpcode.UnsignedMod:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						if (valMin[a] >= 0 && valMin[b] > 0) {
							setRange(out, 0, valMax[b] - 1);
						} else {
							setTop(out);
						}
					} else false;
				} else setTop(out);
			case IrOpcode.Div, IrOpcode.UnsignedDiv:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						if (valMin[a] >= 0 && valMin[b] > 0)
							setRange(out, 0, valMax[a]);
						else
							setTop(out);
					} else false;
				} else setTop(out);
			case IrOpcode.BitAnd:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						if (valMin[b] >= 0) {
							setRange(out, 0, valMax[b]);
						} else if (valMin[a] >= 0) {
							setRange(out, 0, valMax[a]);
						} else {
							setTop(out);
						}
					} else false;
				} else setTop(out);
			case IrOpcode.BitOr, IrOpcode.BitXor:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]) {
						if (valMin[a] >= 0 && valMin[b] >= 0)
							setRange(out, 0, I32_MAX);
						else
							setTop(out);
					} else false;
				} else setTop(out);
			case IrOpcode.ShiftRight:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]
						&& valMin[b] == valMax[b] && valMin[b] >= 0 && valMin[b] < 32) {
						var sh = valMin[b];
						setRange(out, valMin[a] >> sh, valMax[a] >> sh);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.UnsignedShiftRight:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b] && valMin[b] == valMax[b]) {
						var sh = valMin[b] & 31;
						if (sh == 0)
							setRange(out, valMin[a], valMax[a]);
						else
							setRange(out, 0, (-1) >>> sh);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.ShiftLeft:
				if (body.operandCount(row) == 2) {
					var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
					if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]
						&& valMin[b] == valMax[b] && valMin[b] >= 0 && valMin[b] < 32) {
						var mult = Int64.ofInt(1 << valMin[b]);
						var lo = Int64.mul(Int64.ofInt(valMin[a]), mult);
						var hi = Int64.mul(Int64.ofInt(valMax[a]), mult);
						if (Int64.compare(lo, MIN64) >= 0 && Int64.compare(hi, MAX64) <= 0)
							setRange(out, Int64.toInt(lo), Int64.toInt(hi));
						else
							setTop(out);
					} else if (valHas[a] && valHas[b]) setTop(out);
					else false;
				} else setTop(out);
			case IrOpcode.Phi:
				var lo = 1, hi = 0, any = false;
				for (i in 0...body.operandCount(row)) {
					var src = body.resolve(body.operand(row, i));
					if (!valIsI32[src]) {
						lo = I32_MIN;
						hi = I32_MAX;
						any = true;
						break;
					}
					if (valHas[src]) {
						if (!any) {
							lo = valMin[src];
							hi = valMax[src];
							any = true;
						} else {
							if (valMin[src] < lo) lo = valMin[src];
							if (valMax[src] > hi) hi = valMax[src];
						}
					}
				}
				any ? setRange(out, lo, hi) : false;
			case IrOpcode.Select:
				if (body.operandCount(row) == 3) {
					var t = body.resolve(body.operand(row, 1)), f = body.resolve(body.operand(row, 2));
					if (valIsI32[t] && valIsI32[f] && valHas[t] && valHas[f])
						setRange(out, valMin[t] < valMin[f] ? valMin[t] : valMin[f],
							valMax[t] > valMax[f] ? valMax[t] : valMax[f]);
					else if (valHas[t] && valHas[f]) setTop(out);
					else false;
				} else setTop(out);
			default:
				setTop(out);
		};
	}

	static inline function min64(a:Int64, b:Int64):Int64
		return Int64.compare(a, b) <= 0 ? a : b;

	static inline function max64(a:Int64, b:Int64):Int64
		return Int64.compare(a, b) >= 0 ? a : b;

	function rewriteProgram(program:IrProgram, scratch:Null<IrPassScratch>, ?rewrittenIndices:Array<Int>):Int {
		var total = 0;
		for (i in 0...program.functions.length) {
			var fn = program.functions[i];
			if (!fn.mayContain(IrOpcode.Mod))
				continue;
			var body = fn.encodedBody();
			analyzeBody(body);
			var candidates = findRewritableMods(body);
			if (candidates.length == 0)
				continue;
			var s = scratch != null ? scratch : IrPassScratch.worker();
			var edited = body.forEditing(s.bodyBuilder);
			var rewritten = rewriteMods(edited, candidates);
			if (rewritten > 0) {
				edited.freeze(false);
				program.functions[i] = IrFunction.ofOwnedBody(edited, fn);
				if (rewrittenIndices != null)
					rewrittenIndices.push(i);
				total += rewritten;
			}
		}
		return total;
	}

	function findRewritableMods(body:IrBody):Array<Int> {
		var outs:Array<Int> = [];
		var i32 = body.typeId(I32);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Mod && body.operandCount(row) == 2) {
					var out = body.output(row);
					if (out.exists() && body.valueTypeId(out) == i32) {
						var a = body.resolve(body.operand(row, 0)), b = body.resolve(body.operand(row, 1));
						if (valIsI32[a] && valIsI32[b] && valHas[a] && valHas[b]
							&& valMin[a] >= 0 && valMin[b] > 0) {
							outs.push(out);
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		return outs;
	}

	static function rewriteMods(body:IrBody, targetOutputs:Array<Int>):Int {
		var targetSet = new Map<Int, Bool>();
		for (out in targetOutputs)
			targetSet.set(out, true);
		var count = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var next = body.nextRow(row);
				var out = body.output(row);
				if (out.exists() && targetSet.exists(out) && body.opcode(row) == IrOpcode.Mod
					&& body.operandCount(row) == 2) {
					var left = body.resolve(body.operand(row, 0)),
						right = body.resolve(body.operand(row, 1)),
						where = body.position(row);
					body.beginRow();
					body.pushOperand(left);
					body.pushOperand(right);
					var unsignedRow = body.endRow(IrOpcode.UnsignedMod, out, 0, where);
					body.removeRow(block, row);
					body.linkBefore(block, next, unsignedRow);
					count++;
				}
				row = next;
			}
		}
		return count;
	}
}
