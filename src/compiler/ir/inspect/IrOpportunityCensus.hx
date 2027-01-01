package compiler.ir.inspect;

import compiler.core.JsonText;
import compiler.core.ErrorStream;
import std.json.JsonWriter;
import compiler.ir.analysis.IrLoopBounds;
import compiler.ir.analysis.IrLoopBounds.IrLoopBoundsTables;
import compiler.ir.IrBodyGraph;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.IrIntrinsic;
import compiler.ir.passes.IrInliner;
import compiler.ir.passes.objects.IrGenericOwnerErasure;

private typedef CensusAllocation = {
	final value:Int;
	final type:String;
	final local:Bool;
	final reason:String;
}
typedef CensusOpcode = {
	final opcode:String;
	final count:Int;
}
private typedef GraphSite = {
	final kind:String;
	final builder:String;
	final value:Int;
	final depth:Int;
	final scope:String;
}
private typedef CensusRow = {
	final graphs:Array<GraphSite>;
	final name:String;
	final counts:Array<Int>;
	final weighted:Array<Float>;
	final allocations:Array<CensusAllocation>;
	final histogram:Array<CensusOpcode>;
}

/** Read-only post-pass census. Weights are static 8^natural-loop-depth, not measured execution counts. */
class IrOpportunityCensus {
	public static function addOpcode(histogram:Map<String, Int>, opcode:String):Void
		histogram.set(opcode, (histogram.get(opcode) ?? 0) + 1);

	public static function sortedHistogram(histogram:Map<String, Int>):Array<CensusOpcode> {
		var names = [for (name in histogram.keys()) name];
		std.Comparison.sort(names);
		return [for (name in names) {
			opcode: name, count: histogram.get(name) ?? 0
		}];
	}

	// Anonymous object fields can be enumerated in different orders on HashLink. Construct JSON in a fixed order so
	// diagnostic output is reproducible, including the per-opcode and allocation records.
	public static function encodeHistogram(histogram:Array<CensusOpcode>):String {
		var out = JsonText.writer();
		writeHistogram(out, histogram);
		return out.toString();
	}

	public static function writeHistogram(out:JsonWriter, histogram:Array<CensusOpcode>):Void {
		out.beginArray();
		for (entry in histogram)
			out.beginObject().name("opcode").string(entry.opcode).name("count").int(entry.count).endObject();
		out.endArray();
	}

	static function writeCounts(out:JsonWriter, counts:Array<Int>):Void {
		out.beginArray();
		for (count in counts)
			out.int(count);
		out.endArray();
	}

	static function writeWeights(out:JsonWriter, weights:Array<Float>):Void {
		out.beginArray();
		for (weight in weights)
			out.float(weight);
		out.endArray();
	}

	static function encodeRow(row:CensusRow):String {
		var out = JsonText.writer().beginObject();
		out.name("name").string(row.name).name("counts");
		writeCounts(out, row.counts);
		out.name("weighted");
		writeWeights(out, row.weighted);
		out.name("allocations").beginArray();
		for (entry in row.allocations) {
			out.beginObject().name("value").int(entry.value).name("type").string(entry.type);
			out.name("local").bool(entry.local).name("reason").string(entry.reason).endObject();
		}
		out.endArray().name("graphs").beginArray();
		for (site in row.graphs) {
			out.beginObject().name("kind").string(site.kind).name("builder").string(site.builder);
			out.name("value").int(site.value).name("depth").int(site.depth).name("scope").string(site.scope)
				.endObject();
		}
		out.endArray().name("histogram");
		writeHistogram(out, row.histogram);
		return out.endObject().toString();
	}

	static final labels:Array<String> = [
		"arrayReads",
		"arrayWrites",
		"countedAccesses",
		"repeatedLoads",
		"loopConversions",
		"allocations",
		"localAllocations",
		"loopInvariantComputations",
		"constantDivMod",
		"unusedResults",
		"loopObjectOrClosureAllocations",
		"constantBranches",
		"jumpsToEmptyJumps",
		"unusedPureResults",
		"receiverChecksOnFreshValues",
		"sameTypeSafeCasts",
		"overwrittenFieldStores",
		"smallDirectCalls",
		// Field accesses by receiver kind (docs/design/STRUCTURE_VALUES.md, slice 1): a structure's record ($anon:), with
		// the stores into a record this function just made counted apart (the representation never guards those), a class
		// instance, and calls through an erased generic owner's accessor.
		"structureFieldReads",
		"structureFieldWrites",
		"structureConstructorStores",
		"classFieldReads",
		"classFieldWrites",
		"erasedOwnerCalls"
	];

	public static function report(program:IrProgram, allowInline:Bool, enabled = false):Void {
		if (!enabled)
			return;
		var rows:Array<CensusRow> = [],
			totals:Array<Int> = [for (_ in labels) 0],
			weights:Array<Float> = [for (_ in labels) 0.0];
		var pureCalls = IrLoopBounds.pureNativeCalls(program.natives),
			objects = IrObjectTable.ofIndex(IrProgramIndex.of(program));
		var inlineMode = allowInline;
		var smallFunctions:Map<String, Bool> = [];
		for (fn in program.functions) {
			var budget = fn.inlineHint ? IrInliner.HintBudget : IrInliner.SmallBudget;
			var body = fn.encodedBody();
			if (body.blockCount() == 1
				&& instructionCount(body, 0) <= budget
				&& fn.name != program.entryPoint
				&& !fn.name.startsWith("__")) {
				var recursive = false;
				forEachInstruction(body, 0, row -> switch body.opcode(row) {
					case IrOpcode.Call if (body.symbol(row).name == fn.name):
						recursive = true;
					case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch:
						recursive = true;
					default:
				});
				if (!recursive)
					smallFunctions.set(fn.name, true);
			}
		}
		var lifetimes = new IrGraphLifetime(program);
		for (fn in program.functions) {
			var row = inspect(fn, pureCalls, objects, inlineMode, smallFunctions, lifetimes);
			rows.push(row);
			for (i in 0...labels.length) {
				totals[i] += row.counts[i];
				weights[i] += row.weighted[i];
			}
		}
		rows.sort((a, b) -> std.Comparison.compare(a.name, b.name));
		for (row in rows)
			ErrorStream.write("IR_CENSUS " + encodeRow(row) + "\n");
		var total = JsonText.writer().beginObject();
		total.name("name").string("TOTAL").name("labels").strings(labels).name("counts");
		writeCounts(total, totals);
		total.name("weighted");
		writeWeights(total, weights);
		ErrorStream.write("IR_CENSUS " + total.endObject().toString() + "\n");
	}

	static function inspect(fn:IrFunction, pureCalls:Map<Int, Bool>, objects:IrObjectTable, allowInline:Bool,
			?smallFunctions:Map<String, Bool>, ?lifetimes:IrGraphLifetime):CensusRow {
		var graphs:Array<GraphSite> = [];
		var body = fn.encodedBody(),
			bounds = new IrLoopBounds(new IrLoopBoundsTables(pureCalls), body, new IrBodyGraph().reset(body)),
			definitions:Map<Int, Int> = [],
			allocations:Array<CensusAllocation> = [];
		for (block in 0...body.blockCount())
			forEachInstruction(body, block, row -> {
				var output = body.output(row);
				if (output.exists())
					definitions.set(output, row);
			});
		inline function definedBy(value:IrValueId):Null<IrOpcode> {
			var row = definitions.get(value);
			return row == null ? null : body.opcode(row);
		}
		var counts:Array<Int> = [for (_ in labels) 0],
			weighted:Array<Float> = [for (_ in labels) 0.0],
			opcodes:Map<String, Int> = [],
			used:Map<Int, Bool> = [],
			fresh:Map<Int, Bool> = [];
		var blocks:Map<Int, Int> = [for (block in 0...body.blockCount()) body.blockId(block) => block];
		for (row in body.rows()) {
			for (index in 0...body.operandCount(row))
				used.set(body.operand(row, index), true);
			if (body.opcode(row) == IrOpcode.NewObject)
				fresh.set(body.output(row), true);
		}
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block),
				depth = bounds.depth(id),
				weight = Math.pow(8, depth),
				seen:Map<String, Bool> = [],
				lastStore:Null<String> = null;
			var count = function(category:Int):Void {
				counts[category]++;
				weighted[category] += weight;
			};
			forEachInstruction(body, block, row -> {
				var opcode = body.opcode(row), output = body.output(row), graphLifetimes = lifetimes;
				if (graphLifetimes != null && (opcode == IrOpcode.Call || opcode == IrOpcode.Phi)) {
					var kind = graphLifetimes.siteKind(fn, row);
					if (kind != null) {
						var siteKind:String = kind;
						var builder = opcode == IrOpcode.Call && graphLifetimes.isBuilder(body.symbol(row).name)
							? body.symbol(row).name : fn.name;
						graphs.push({
							kind: siteKind,
							builder: builder,
							value: output,
							depth: depth,
							scope: graphLifetimes.classify(fn, block, output)
						});
					}
				}
				inline function operand(index:Int):IrValueId
					return body.operand(row, index);
				switch opcode {
					case IrOpcode.FieldGet:
						switch receiverKind(body.valueType(operand(0))) {
							case 1: count(18);
							case 2: count(21);
							default:
						}
					case IrOpcode.FieldSet:
						switch receiverKind(body.valueType(operand(0))) {
							case 1: count(fresh.exists(operand(0)) ? 20 : 19);
							case 2: count(22);
							default:
						}
					case IrOpcode.Call if (IrGenericOwnerErasure.isOperation(body.symbol(row).name)):
						count(23);
					default:
				}
				switch opcode {
					case IrOpcode.FieldSet:
						var key = operand(0) + ":" + body.symbol(row).name;
						if (key == lastStore)
							count(16);
						lastStore = key;
					case IrOpcode.Call:
						var small = smallFunctions;
						if (small != null && body.symbol(row).name != fn.name
							&& small.exists(body.symbol(row).name))
							count(17);
						lastStore = null;
					default:
						if (!pureUnusedResult(opcode))
							lastStore = null;
				}
				addOpcode(opcodes, opcode.name());
				if (output.exists() && !used.exists(output)) {
					count(9);
					if (pureUnusedResult(opcode))
						count(13);
				}
				if (depth > 0 && (opcode == IrOpcode.NewObject || opcode == IrOpcode.InstanceClosure))
					count(10);
				switch opcode {
					case IrOpcode.Call if (body.symbol(row).intrinsic() == IrIntrinsic.ReceiverCheck
						&& body.operandCount(row) == 1):
						switch definedBy(operand(0)) {
							case IrOpcode.NewObject, IrOpcode.ValueInit, IrOpcode.StaticClosure,
								IrOpcode.InstanceClosure:
								count(14);
							default:
						}
					case IrOpcode.SafeCast if (compiler.ir.IrTypeIdentity.same(body.valueType(output),
						body.valueType(operand(0)))):
						count(15);
					default:
				}
				switch opcode {
					case IrOpcode.ArrayGet, IrOpcode.ArraySet:
						count(opcode == IrOpcode.ArrayGet ? 0 : 1);
						if (bounds.proven(operand(0), operand(1), id))
							count(2);
					case IrOpcode.ToDyn, IrOpcode.SafeCast, IrOpcode.ToVirtual, IrOpcode.IntToFloat,
						IrOpcode.FloatToInt,
						IrOpcode.FloatToFloat, IrOpcode.IntToInt64, IrOpcode.Int64ToInt, IrOpcode.Int64ToFloat:
						if (depth > 0)
							count(4);
					case IrOpcode.NewObject, IrOpcode.ValueInit:
						count(5);
						if (localUses(body, output))
							count(6);
						allocations.push(allocationInfo(body, output, objects, allowInline));
					case IrOpcode.Call if (body.symbol(row).name.startsWith("__array_alloc_")):
						count(5);
						if (localUses(body, output))
							count(6);
						allocations.push(allocationInfo(body, output, objects, allowInline));
					default:
				}
				if ((pureArithmetic(opcode)
					&& bounds.invariantInputs([for (index in 0...body.operandCount(row)) operand(index)], id))
					|| constantField(body, bounds, definitions, row, id, pureCalls))
					count(7);
				switch opcode {
					case IrOpcode.Div, IrOpcode.Mod:
						var divisor = definitions.get(operand(1));
						var value:Null<Float> = divisor == null ? null : switch body.opcode(divisor) {
							case IrOpcode.ConstInt: body.aux(divisor);
							case IrOpcode.ConstFloat: body.float(divisor);
							default: null;
						};
						if (value != null && value != 0 && !isPowerOfTwo(value))
							count(8);
					default:
				}
				// Conservative block-local duplicate scan: any store or code-running operation clears all facts.
				var key:Null<String> = switch opcode {
					case IrOpcode.FieldGet: "f:" + operand(0) + ":" + body.symbol(row).name;
					case IrOpcode.ArrayGet: "a:" + operand(0) + ":" + operand(1);
					default: null;
				};
				if (key != null) {
					if (seen.exists(key))
						count(3);
					seen.set(key, true);
				}
				switch opcode {
					case IrOpcode.Call, IrOpcode.CNativeCall, IrOpcode.CallClosure, IrOpcode.MethodCall,
						IrOpcode.FieldSet,
						IrOpcode.ArraySet, IrOpcode.MemoryStore, IrOpcode.GlobalSet, IrOpcode.BeginTry, IrOpcode.EndTry,
						IrOpcode.Catch, IrOpcode.SafeCast, IrOpcode.ToDyn, IrOpcode.ToVirtual:
						seen = [];
					default:
				}
			});
			var terminator = body.terminatorRow(block);
			if (terminator >= 0)
				switch body.opcode(terminator) {
					case IrOpcode.Branch, IrOpcode.Switch:
						if (definedBy(body.operand(terminator, 0)) == IrOpcode.ConstBool)
							count(11);
					case IrOpcode.Jump:
						var next = blocks.get(body.aux(terminator));
						if (next != null && next != block) {
							var first = body.firstRow(next), last = body.terminatorRow(next);
							if (last >= 0 && first == last && body.opcode(last) == IrOpcode.Jump)
								count(12);
						}
					default:
				}
		}
		return {
			name: fn.name,
			counts: counts,
			weighted: weighted,
			allocations: allocations,
			graphs: graphs,
			histogram: sortedHistogram(opcodes)
		};
	}

	/** Calls `visit` on each row of `block` but its terminator. */
	static inline function forEachInstruction(body:IrBody, block:Int, visit:(Int) -> Void):Void {
		var terminator = body.terminatorRow(block), row = body.firstRow(block);
		while (row >= 0 && row != terminator) {
			visit(row);
			row = body.nextRow(row);
		}
	}

	/** How many rows of `block` are not its terminator. */
	static function instructionCount(body:IrBody, block:Int):Int {
		var count = 0;
		forEachInstruction(body, block, _ -> count++);
		return count;
	}

	/** 1 for a structure's record, 2 for a class instance, 0 for any other receiver. */
	static function receiverKind(type:IrType):Int
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				compiler.semantic.SemanticSignature.isAnonymousName(name) ? 1 : 2;
			case Nullable(Obj(nameSym)): var name = nameSym.name();
				compiler.semantic.SemanticSignature.isAnonymousName(name) ? 1 : 2;
			default: 0;
		};

	static function pureArithmetic(opcode:IrOpcode):Bool
		return switch opcode {
			case IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.Div, IrOpcode.Mod, IrOpcode.BitAnd, IrOpcode.BitOr,
				IrOpcode.BitXor, IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight, IrOpcode.Less,
				IrOpcode.LessEqual, IrOpcode.Equal: true;
			default: false;
		};

	/** Conservative diagnostic subset: no memory, allocation, calls, comparisons or division. */
	static function pureUnusedResult(opcode:IrOpcode):Bool
		return switch opcode {
			case IrOpcode.ValueInit, IrOpcode.Phi, IrOpcode.ConstVoid, IrOpcode.ConstInt, IrOpcode.ConstInt64,
				IrOpcode.ConstFloat,
				IrOpcode.ConstBool,
				IrOpcode.ConstNull, IrOpcode.Add, IrOpcode.Sub, IrOpcode.Mul, IrOpcode.BitAnd, IrOpcode.BitOr,
				IrOpcode.BitXor,
				IrOpcode.ShiftLeft, IrOpcode.ShiftRight, IrOpcode.UnsignedShiftRight: true;
			default: false;
		};

	/** Finite normal and subnormal powers, regardless of reciprocal eligibility. */
	static function isPowerOfTwo(value:Float):Bool {
		var bits = std.bytes.Bytes.alloc(8);
		bits.setDouble(0, value);
		var rawHigh = bits.getInt32(4), low = bits.getInt32(0);
		var exponent = (rawHigh >>> 20) & 2047, high = rawHigh & 1048575;
		if (exponent == 2047)
			return false;
		if (exponent != 0)
			return high == 0 && low == 0;
		return high != 0 ? low == 0 && (high & (high - 1)) == 0 : low != 0 && (low & (low - 1)) == 0;
	}

	/** Count only a constant scalar field of a fresh, unpublished object, initialized outside every loop. */
	static function constantField(body:IrBody, bounds:IrLoopBounds, definitions:Map<Int, Int>, row:Int, at:Int,
			pureCalls:Map<Int, Bool>):Bool {
		if (bounds.depth(at) == 0 || body.opcode(row) != IrOpcode.FieldGet)
			return false;
		switch body.valueType(body.output(row)) {
			case I32, F64, Bool:
			default: return false;
		}
		var receiver = body.operand(row, 0), field = body.symbol(row).name, definition = definitions.get(receiver);
		if (definition == null
			|| (body.opcode(definition) != IrOpcode.NewObject && body.opcode(definition) != IrOpcode.ValueInit))
			return false;
		if (!localUses(body, receiver))
			return false;
		var writes = 0, initialized:Null<Int> = null;
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block), current = body.firstRow(block);
			while (current >= 0 && current != terminator) {
				switch body.opcode(current) {
					case IrOpcode.FieldSet if (body.operand(current, 0) == receiver
						&& body.symbol(current).name == field):
						writes++;
						var stored = definitions.get(body.operand(current, 1));
						switch stored == null ? null : body.opcode(stored) {
							case IrOpcode.ConstInt, IrOpcode.ConstInt64, IrOpcode.ConstFloat, IrOpcode.ConstBool,
								IrOpcode.ConstString:
								initialized = body.blockId(block);
							default: return false;
						}
					case IrOpcode.Call if (pureCalls.exists(body.symbol(current).id)):
					case IrOpcode.Call, IrOpcode.CNativeCall, IrOpcode.MethodCall, IrOpcode.CallClosure,
						IrOpcode.MemoryStore,
						IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch:
						return false;
					default:
				}
				current = body.nextRow(current);
			}
		}
		return writes == 1 && initialized != null && bounds.depth(initialized) == 0
			&& bounds.dominates(initialized, at);
	}

	static function allocationInfo(body:IrBody, value:IrValueId, objects:IrObjectTable,
			allowInline:Bool):CensusAllocation {
		var escape = localUseFailure(body, value), local = escape == null, type = body.valueType(value);
		var kind = switch type {
			case Array(_): "arrays are not scalar-replacement candidates";
			case Obj(nameSym): var name = nameSym.name();
				var object = objects.get(name);
				if (object == null) "object layout unavailable";
				else if (!object.isValue) "ordinary heap objects are not scalar-replacement candidates";
				else if (!allowInline) "scalar replacement does not run with inlining disabled";
				else {
					var nested = false, handlers = false;
					for (field in object.fields) {
						var child = switch IrTypeTools.valueType(field.type) {
							case Obj(childNameSym): var childName = childNameSym.name();
								objects.get(childName);
							default: null;
						};
						if (child != null && child.isValue)
							nested = true;
					}
					for (row in body.rows())
						switch body.opcode(row) {
							case IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.Catch: handlers = true;
							default:
						}
					if (nested)
						"inline value-class fields prevent scalar replacement";
					else if (!local)
						"non-field use prevents scalar replacement";
					else if (handlers)
						"handler regions restrict scalar replacement to single-block objects";
					else
						"remaining value-class candidate requires inspection";
				}
			default: "unsupported allocation type";
		};
		return {
			value: value,
			type: compiler.ir.IrTypeIdentity.text(type),
			local: local,
			reason: kind + (escape == null ? "" : "; locality not proven: " + escape)
		};
	}

	public static function constructorName(value:String):String {
		var end = value.find("(");
		return end == null ? value : value.slice(value.startIndex(), end);
	}

	static function localUses(body:IrBody, value:IrValueId):Bool
		return localUseFailure(body, value) == null;

	/** Direct field/element uses remain local; report the first unsupported use in row order. */
	static function localUseFailure(body:IrBody, value:IrValueId):Null<String> {
		for (row in body.rows()) {
			var opcode = body.opcode(row), count = body.operandCount(row);
			if (opcode == IrOpcode.Phi) {
				for (index in 0...count)
					if (body.operand(row, index) == value)
						return "phi alias";
				continue;
			}
			for (index in 0...count)
				if (body.operand(row, index) == value) {
					inline function at(i:Int):IrValueId
						return body.operand(row, i);
					var local = switch opcode {
						case IrOpcode.FieldGet, IrOpcode.ArraySize: at(0) == value;
						case IrOpcode.FieldSet, IrOpcode.ArrayGet: at(0) == value && at(1) != value;
						case IrOpcode.ArraySet: at(0) == value && at(1) != value && at(2) != value;
						default: false;
					};
					if (!local)
						return opcode.name();
				}
		}
		return null;
	}
}
