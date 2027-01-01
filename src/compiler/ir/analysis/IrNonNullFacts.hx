package compiler.ir.analysis;

import compiler.core.QualifiedName;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.ir.IrBody;
import compiler.ir.IrBodyGraph;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;

import compiler.ir.Ir;
import compiler.ir.IrPassScratch.IrNonNullScratch;
import compiler.ir.IrPassScratch.IrValueMarks;
import std.memory.Arena;
import std.memory.Arena.ArenaSlice;

/** Must facts at instruction entry; SSA values are never invalidated by a call or a store. */
class IrNonNullFacts {
	/**
	 * The rows of the scratch the analysis ran in: per block id, where its run of words starts in `provenWords` (-1 for a block
	 * with no proven receiver) and how long it is, a bit per instruction index whose receiver is proven non-null.
	 */
	final rows:IrNonNullScratch;

	/**
	 * The facts of `fn`, by block id and instruction index, from the analysis of its body (`analyzeBody`); one that has none is
	 * encoded for it. `objectNamed` looks up the class its first argument names (`isMethodReceiver`); `fields` and `arguments` are
	 * as `analyzeBody` takes them.
	 */
	public function new(fn:IrFunction, ?objectNamed:(String) -> Null<IrObject>,
			?fields:(SymbolId) -> SymbolMap<Bool>, ?arguments:std.collections.ReadonlyArray<Int>,
			?returns:(SymbolId) -> Bool, ?globals:(SymbolId) -> Bool) {
		var body = fn.encodedBody(),
			tables = new IrNonNullScratch(),
			receiverClass = receiverClass(body),
			receiver = receiverClass != null && objectNamed != null
				&& isMethodReceiver(body, objectNamed(receiverClass)),
			proven = analyzeBody(body, new IrBodyGraph().reset(body), tables, receiver, fields, arguments, returns,
				globals),
			blockCount = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= blockCount)
				blockCount = body.blockId(block) + 1;
		var provenStart = IrPassScratch.filledInts(tables.provenStart, blockCount, -1),
			provenLength = IrPassScratch.filledInts(tables.provenLength, blockCount, 0),
			provenWords = tables.provenWords;
		provenWords.truncate(0);
		for (block in 0...body.blockCount()) {
			var terminator = body.terminatorRow(block), count = 0, row = body.firstRow(block), start = -1;
			while (row >= 0 && row != terminator) {
				count++;
				row = body.nextRow(row);
			}
			row = body.firstRow(block);
			for (index in 0...count) {
				if (proven.has(row)) {
					if (start < 0) {
						var length = ((count - 1) >>> 5) + 1;
						start = provenWords.length;
						for (_ in 0...length)
							provenWords.push(0);
						provenStart[body.blockId(block)] = start;
						provenLength[body.blockId(block)] = length;
					}
					provenWords[start + (index >>> 5)] |= 1 << (index & 31);
				}
				row = body.nextRow(row);
			}
		}
		rows = tables;
	}

	public function has(block:Int, index:Int):Bool {
		var rows = this.rows;
		if (block < 0 || block >= rows.provenStart.length)
			return false;
		var start = rows.provenStart[block], word = index >>> 5;
		return start >= 0 && word < rows.provenLength[block]
			&& (rows.provenWords[start + word] & (1 << (index & 31))) != 0;
	}

	/**
	 * The analysis on a body: the rows whose receiver is proven non-null on entry, marked in `scratch.provenRows` (cleared first),
	 * which holds them until it is next given to an analysis. `graph` is the body's. With `receiver`, the first argument is
	 * non-null on entry (`isMethodReceiver`). `fields` gives the fields never null once constructed on a receiver of a class
	 * (`IrNonNullFields.fieldsOf`): a value read from one is non-null. `arguments` are the indices of the arguments never null on
	 * entry (`IrNonNullFields.argumentsOf`), which only the whole program proves.
	 */
	public static function analyzeBody(body:IrBody, graph:IrBodyGraph,
			scratch:IrNonNullScratch,
			receiver = false, ?fields:(SymbolId) -> SymbolMap<Bool>,
			?arguments:std.collections.ReadonlyArray<Int>, ?returns:(SymbolId) -> Bool, ?globals:(SymbolId) -> Bool,
			?packedField:(SymbolId, SymbolId, SymbolId) -> Bool):IrValueMarks {
		scratch.provenRows.clear();
		var any = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (checkedRow(body, row).exists() || isStringEqualCall(body, row)) {
					any = true;
					break;
				}
				row = body.nextRow(row);
			}
			if (any)
				break;
		}
		if (any)
			new NonNullBodyFlow(body, graph, scratch, receiver, fields, arguments, returns, globals, packedField).run();
		return scratch.provenRows;
	}

	static inline function isStringEqualCall(body:IrBody, row:Int):Bool
		return body.opcode(row) == IrOpcode.Call && body.operandCount(row) == 2
			&& (body.symbol(row).flags & IrSymbol.FLAG_STRING_EQUAL) != 0;

	/** Safe casts whose input is already non-null. Observing a cast does not establish a fact for later rows. */
	public static function provenCastInputs(body:IrBody, graph:IrBodyGraph, scratch:IrNonNullScratch):IrValueMarks {
		scratch.provenRows.clear();
		new NonNullBodyFlow(body, graph, scratch, false, null, null, null, null).run(true);
		return scratch.provenRows;
	}

	/**
	 * Runs intra-procedural non-null flow on `body` (no inter-procedural field or argument assumptions), calling
	 * `visit(block, row, query)` before each non-terminator row and before each `Return` terminator. `query.isNonNull(value)`
	 * is valid only during `visit`.
	 */
	public static function walkFlow(body:IrBody, graph:IrBodyGraph, scratch:IrNonNullScratch, receiver:Bool,
			visit:(Int, Int, IrNonNullFlowQuery) -> Void):Void
		new NonNullBodyFlow(body, graph, scratch, receiver, null, null, null, null).runWithVisitor(visit);

	/**
	 * Whether `body`'s first argument is a receiver that is never null: `body` is a method or the constructor of `object`, a class,
	 * or a lambda and `object` its environment. Haxe checks the receiver of a method call at the call (a dereference, a receiver
	 * check, a dispatch that matched its class), so a method is never entered with a null `this`; nor is a constructor, which runs on
	 * the object just made or on its subclass's `this`; nor a lambda, whose closure binds the environment made for it. `object` is
	 * the object the first argument's type names, as the caller looks it up.
	 */
	public static function isMethodReceiver(body:IrBody, object:Null<IrObject>):Bool {
		if (object == null || object.isValue || body.argumentCount() == 0)
			return false;
		switch body.valueType(body.argument(0)) {
			case Obj(nameSym) if (nameSym.name() == object.name):
			default:
				return false;
		}
		if (body.kind == SourceLambda)
			return object.name.startsWith(compiler.semantic.LambdaName.ENVIRONMENT_PREFIX);
		if (QualifiedName.isMember(body.name, object.name, "new"))
			return true;
		for (method in object.methods)
			if (method.functionName.name == body.name)
				return true;
		return false;
	}

	/** The class `body`'s first argument names, the one `isMethodReceiver` asks about; null for any other first argument. */
	public static function receiverClass(body:IrBody):Null<String>
		return body.argumentCount() == 0 ? null : switch body.valueType(body.argument(0)) {
			case Obj(nameSym): var name = nameSym.name();
				name;
			default: null;
		};

	/** The `SymbolId` of the class `body`'s first argument names, or `SymbolId.NONE` for any other first argument. */
	public static inline function receiverClassId(body:IrBody):SymbolId
		return body.argumentCount() == 0
			? compiler.core.Symbol.SymbolId.NONE : switch body.valueType(body.argument(0)) {
				case Obj(_): body.valueSymbolId(body.argument(0));
				default: compiler.core.Symbol.SymbolId.NONE;
			};

	/** The receiver `row` dereferences or checks, or a value that does not exist. */
	public static function checkedRow(body:IrBody, row:Int):IrValueId
		return switch body.opcode(row) {
			case IrOpcode.NullCheck:
				body.operandCount(row) == 1 ? body.operand(row, 0) : IrValueId.of(-1);
			case IrOpcode.Call:
				var count = body.operandCount(row);
				if (count == 0)
					return IrValueId.of(-1);
				if ((body.symbol(row).flags & IrSymbol.FLAG_READS_ARRAY) != 0)
					body.operand(row, 0);
				else
					IrValueId.of(-1);
			case IrOpcode.FieldGet, IrOpcode.FieldSet, IrOpcode.MethodCall, IrOpcode.InstanceClosure,
				IrOpcode.CallClosure,
				IrOpcode.ArrayGet, IrOpcode.ArraySet, IrOpcode.SpanGet, IrOpcode.ArraySize, IrOpcode.IteratorNew,
				IrOpcode.IteratorHasNext, IrOpcode.IteratorNext, IrOpcode.EnumIndex,
				IrOpcode.EnumField: body.operand(row, 0);
			default: IrValueId.of(-1);
		};
}

/** Read-only view of the values proven non-null on entry to the current row during `IrNonNullFacts.walkFlow`. */
interface IrNonNullFlowQuery {
	function isNonNull(value:IrValueId):Bool;
}

/** The analysis of one body: per row, whether its receiver is proven non-null on entry. */
private class NonNullBodyFlow implements IrNonNullFlowQuery {
	final body:IrBody;
	final graph:IrBodyGraph;
	final scratch:IrNonNullScratch;
	final positions:Array<Int>;
	final receiver:Bool;
	final fields:Null<(SymbolId) -> SymbolMap<Bool>>;

	/** The indices of the arguments non-null on entry besides the receiver, or null for none. */
	final arguments:Null<std.collections.ReadonlyArray<Int>>;

	/** Whether a direct call to a function returns a non-null value, or null when unavailable. */
	final returns:Null<(SymbolId) -> Bool>;

	/** Whether a static field (`GlobalGet`) is proven non-null, or null when unavailable. */
	final globals:Null<(SymbolId) -> Bool>;

	/** Whether a `FieldGet(owner, field)` producing `outType` reads an inline packed value field (never null). */
	final packedField:Null<(SymbolId, SymbolId, SymbolId) -> Bool>;

	/** Per value id, whether it is read from a field never null once constructed. */
	final fromFields:Array<Bool>;

	var words = 0;
	var hasRows = false;
	var activeFacts:Array<Int> = [];

	public inline function isNonNull(value:IrValueId):Bool
		return words > 0 && has(activeFacts, value);

	public function new(body:IrBody, graph:IrBodyGraph, scratch:IrNonNullScratch,
			receiver:Bool,
			fields:Null<(SymbolId) -> SymbolMap<Bool>>, arguments:Null<std.collections.ReadonlyArray<Int>>,
			returns:Null<(SymbolId) -> Bool>, globals:Null<(SymbolId) -> Bool>,
			?packedField:(SymbolId, SymbolId, SymbolId) -> Bool) {
		this.receiver = receiver;
		this.fields = fields;
		this.arguments = arguments;
		this.returns = returns;
		this.globals = globals;
		this.packedField = packedField;
		fromFields = scratch.fromFields;
		this.body = body;
		this.graph = graph;
		this.scratch = scratch;
		positions = scratch.positions;
	}

	inline function query(row:Int, casts:Bool):IrValueId
		return casts ? (body.opcode(row) == IrOpcode.SafeCast ? body.operand(row, 0) : IrValueId.of(-1))
			: IrNonNullFacts.checkedRow(body, row);

	/**
	 * Whether `row`'s null checks are proven redundant under `facts`: its checked receiver (or cast input), or for a
	 * `__string_equal` call, both string operands. Unlike `checkedRow`, `__string_equal` never establishes non-nullness
	 * in `transfer` because it accepts null operands without throwing.
	 */
	inline function rowProven(row:Int, casts:Bool, facts:Array<Int>, hasStringEqual:Bool):Bool {
		var checked = query(row, casts);
		if (checked.exists())
			return has(facts, checked);
		if (!casts && hasStringEqual && body.opcode(row) == IrOpcode.Call && body.operandCount(row) == 2
			&& (body.symbol(row).flags & IrSymbol.FLAG_STRING_EQUAL) != 0)
			return has(facts, body.operand(row, 0)) && has(facts, body.operand(row, 1));
		return false;
	}

	static function noVisit(_:Int, _:Int, _:IrNonNullFlowQuery):Void {}

	public function run(casts = false):Void
		runCore(casts, false, noVisit);

	public function runWithVisitor(visit:(Int, Int, IrNonNullFlowQuery) -> Void):Void
		runCore(false, true, visit);

	function runCore(casts:Bool, hasVisitor:Bool, visit:(Int, Int, IrNonNullFlowQuery) -> Void):Void {
		var arena = IrScratchArena.worker(), mark = arena.save();
		analyze(casts, hasVisitor, visit, arena);
		IrScratchArena.release(arena, mark);
	}

	/** The analysis; the facts by block, the largest tables of it, are in `arena`. */
	function analyze(casts:Bool, hasVisitor:Bool, visit:(Int, Int, IrNonNullFlowQuery) -> Void, arena:Arena):Void {
		var valueCount = body.valueLimit(), blockCount = 0;
		for (block in 0...body.blockCount())
			if (body.blockId(block) >= blockCount)
				blockCount = body.blockId(block) + 1;
		filledInts(positions, valueCount, -1);
		var count = 0;
		for (index in 0...body.argumentCount()) {
			var arg = body.argument(index);
			if (positions[arg] < 0 && !IrTypeIds.isScalarId(body.valueTypeId(arg)))
				positions[arg] = count++;
		}
		var nulls = arena.allocBytes(valueCount),
			tests = arena.alloc<Int>(valueCount),
			fresh = scratch.fresh,
			catchBlocks:Null<Array<Bool>> = null,
			hasConstNull = false,
			hasEqual = false,
			hasRefIdentity = false,
			hasStringEqual = false,
			hasConstBool = false;
		nulls.fill(0);
		tests.fill(-1);
		fresh.truncate(0);
		if (receiver)
			fresh.push(body.argument(0));
		var given = arguments;
		if (given != null)
			for (index in given)
				if (index < body.argumentCount())
					fresh.push(body.argument(index));
		var lookup = fields;
		filledBools(fromFields, valueCount, false);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0 && row != terminator) {
				var out = body.output(row);
				if (out.exists() && positions[out] < 0 && !IrTypeIds.isScalarId(body.valueTypeId(out)))
					positions[out] = count++;
				switch body.opcode(row) {
					case IrOpcode.ConstNull:
						nulls.set(out, 1);
						hasConstNull = true;
					case IrOpcode.ConstBool:
						hasConstBool = true;
					case IrOpcode.NewObject, IrOpcode.NewArray, IrOpcode.ValueInit, IrOpcode.StaticClosure,
						IrOpcode.InstanceClosure,
						IrOpcode.ConstString, IrOpcode.MakeEnum, IrOpcode.TypeValue, IrOpcode.TypeDescriptor:
						fresh.push(out);
					case IrOpcode.ToDyn if (IrTypeIds.isScalarId(body.valueTypeId(body.operand(row, 0)))):
						fresh.push(out);
					case IrOpcode.ExactTypeTest:
						tests.set(out, nonNullWhen(body.operand(row, 0), true));
					case IrOpcode.Call:
						var sym = body.symbol(row);
						if ((sym.flags & IrSymbol.FLAG_REFERENCE_IDENTITY) != 0)
							hasRefIdentity = true;
						else if ((sym.flags & IrSymbol.FLAG_STRING_EQUAL) != 0)
							hasStringEqual = true;
						if (out.exists()
							&& ((sym.flags & IrSymbol.FLAG_NON_NULL_RETURN) != 0
							|| (returns != null && !IrTypeIds.isScalarId(body.valueTypeId(out))
							&& returns(sym.symbolId())))) {
							fromFields[out] = true;
							fresh.push(out);
						}
					case IrOpcode.Equal:
						hasEqual = true;
					case IrOpcode.FieldGet if (lookup != null || packedField != null):
						var objVal = body.operand(row, 0);
						switch body.valueType(objVal) {
							case Obj(_):
								var ownerId = body.valueSymbolId(objVal);
								if (!ownerId.isNone()) {
									var fieldId = body.symbol(row).symbolId();
									var nonNullField = lookup != null && lookup(ownerId).exists(fieldId);
									if (!nonNullField && packedField != null) {
										switch body.valueType(out) {
											case Obj(_):
												nonNullField = packedField(ownerId, fieldId, body.valueSymbolId(out));
											default:
										}
									}
									if (nonNullField) {
										fromFields[out] = true;
										fresh.push(out);
									}
								}
							default:
						}
					case IrOpcode.GlobalGet if (globals != null && !IrTypeIds.isScalarId(body.valueTypeId(out))
						&& globals(body.symbol(row).symbolId())):
						fromFields[out] = true;
						fresh.push(out);
					case IrOpcode.ArrayGet if (IrBody.nonNullElement(body.aux(row))):
						fresh.push(out);
					case IrOpcode.BeginTry:
						if (catchBlocks == null)
							catchBlocks = [for (_ in 0...blockCount) false];
						var handler = body.auxInt(row, 0);
						if (handler >= 0 && handler < blockCount)
							catchBlocks[handler] = true;
					case IrOpcode.Catch:
						if (catchBlocks == null)
							catchBlocks = [for (_ in 0...blockCount) false];
						catchBlocks[body.blockId(block)] = true;
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (count == 0) {
			if (hasVisitor) {
				words = 0;
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block), terminator = body.terminatorRow(block);
					while (row >= 0 && row != terminator) {
						visit(block, row, this);
						row = body.nextRow(row);
					}
					if (terminator >= 0 && body.opcode(terminator) == IrOpcode.Return)
						visit(block, terminator, this);
				}
			}
			return;
		}
		if ((hasConstNull && (hasEqual || hasRefIdentity)) || hasStringEqual) {
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block), terminator = body.terminatorRow(block);
				while (row >= 0 && row != terminator) {
					var opcode = body.opcode(row);
					if (opcode == IrOpcode.Equal && hasConstNull) {
						var left = body.operand(row, 0), right = body.operand(row, 1);
						if (isNull(nulls, left))
							tests.set(body.output(row), nonNullWhen(right, false));
						else if (isNull(nulls, right))
							tests.set(body.output(row), nonNullWhen(left, false));
					} else if (opcode == IrOpcode.Call && body.operandCount(row) == 2) {
						var flags = body.symbol(row).flags;
						if (hasConstNull && (flags & IrSymbol.FLAG_REFERENCE_IDENTITY) != 0) {
							var left = body.operand(row, 0), right = body.operand(row, 1);
							if (isNull(nulls, left))
								tests.set(body.output(row), nonNullWhen(right, false));
							else if (isNull(nulls, right))
								tests.set(body.output(row), nonNullWhen(left, false));
						} else if (hasStringEqual && (flags & IrSymbol.FLAG_STRING_EQUAL) != 0) {
							var left = body.operand(row, 0),
								right = body.operand(row, 1),
								leftDef = body.definingRow(left),
								rightDef = body.definingRow(right);
							if (leftDef >= 0 && body.opcode(leftDef) == IrOpcode.ConstString) {
								tests.set(body.output(row), nonNullWhen(right, true));
							} else if (rightDef >= 0 && body.opcode(rightDef) == IrOpcode.ConstString) {
								tests.set(body.output(row), nonNullWhen(left, true));
							}
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		if (hasEqual && hasConstBool) {
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block), terminator = body.terminatorRow(block);
				while (row >= 0 && row != terminator) {
					if (body.opcode(row) == IrOpcode.Equal) {
						var left = body.operand(row, 0),
							right = body.operand(row, 1),
							leftDef = body.definingRow(left),
							rightDef = body.definingRow(right);
						if (leftDef >= 0 && body.opcode(leftDef) == IrOpcode.ConstBool && testOf(tests, right) >= 0) {
							// Compared with false, the test holds on the other branch.
							tests.set(body.output(row), tests.get(right) ^ (body.aux(leftDef) != 0 ? 0 : 1));
						} else if (rightDef >= 0 && body.opcode(rightDef) == IrOpcode.ConstBool && testOf(tests,
							left) >= 0) {
							// Compared with false, the test holds on the other branch.
							tests.set(body.output(row), tests.get(left) ^ (body.aux(rightDef) != 0 ? 0 : 1));
						}
					}
					row = body.nextRow(row);
				}
			}
		}
		words = (count + 31) >>> 5;
		var before = filledInts(scratch.before, words, 0), after = filledInts(scratch.after, words, 0);
		if (body.blockCount() == 1 && catchBlocks == null && graph.predecessorCount(body.blockId(0)) == 0) {
			var facts = before, proven = scratch.provenRows, noRows = arena.alloc<Int>(0);
			enter(facts);
			activeFacts = facts;
			var id = body.blockId(0), row = body.firstRow(0), terminator = body.terminatorRow(0);
			while (row >= 0 && row != terminator) {
				if (hasVisitor)
					visit(0, row, this);
				else if (rowProven(row, casts, facts, hasStringEqual))
					proven.add(row);
				transfer(row, facts, id, false, noRows, tests);
				row = body.nextRow(row);
			}
			if (hasVisitor && terminator >= 0 && body.opcode(terminator) == IrOpcode.Return)
				visit(0, terminator, this);
			return;
		}
		// A block is walked again only when what it starts from may have changed: an edge into it changed what it carries. The
		// walk that reaches the fixed point is the last one of each block; without a visitor, the rows it proves are kept there.
		var incoming = arena.alloc<Int>(hasVisitor ? blockCount * words : 0),
			outgoing = arena.alloc<Int>(blockCount * words),
			pending = arena.allocBytes(blockCount),
			rank = arena.alloc<Int>(blockCount),
			blockProvenStart = arena.alloc<Int>(blockCount),
			blockProvenCount = arena.alloc<Int>(blockCount),
			blockProven = scratch.blockProven,
			order = graph.order;
		hasRows = true;
		if (hasVisitor)
			incoming.fill(0);
		outgoing.fill(0);
		pending.fill(0);
		rank.fill(-1);
		blockProvenStart.fill(0);
		blockProvenCount.fill(0);
		blockProven.truncate(0);
		for (index in 0...order.length) {
			var id = order[index];
			rank.set(id, index);
			pending.set(id, 1);
			for (word in 0...words)
				outgoing.set(id * words + word,
					word == words - 1 && (count & 31) != 0 ? -1 >>> (32 - (count & 31)) : -1);
		}
		var entry = body.blockId(0), again = true;
		while (again) {
			again = false;
			for (id in order) {
				if (pending.get(id) == 0)
					continue;
				pending.set(id, 0);
				var isCatch = catchBlocks != null && catchBlocks[id];
				var predecessors = graph.predecessorCount(id);
				if (!isCatch && id != entry && predecessors > 0) {
					var first = graph.predecessor(id, 0);
					loadEdge(after, first, edgeFact(first, id, tests), outgoing);
					for (i in 1...predecessors) {
						var pred = graph.predecessor(id, i);
						intersectEdge(after, pred, edgeFact(pred, id, tests), outgoing);
					}
				} else {
					clear(after);
					enter(after);
					if (isCatch)
						for (value in fresh)
							set(after, value, true);
				}
				if (hasVisitor)
					for (word in 0...words)
						incoming.set(id * words + word, after[word]);
				var block = graph.indexOf(id),
					row = body.firstRow(block),
					terminator = body.terminatorRow(block),
					provenFrom = blockProven.length;
				while (row >= 0 && row != terminator) {
					if (!hasVisitor && rowProven(row, casts, after, hasStringEqual))
						blockProven.push(row);
					transfer(row, after, id, !isCatch, outgoing, tests);
					row = body.nextRow(row);
				}
				blockProvenStart.set(id, provenFrom);
				blockProvenCount.set(id, blockProven.length - provenFrom);
				var base = id * words, changed = false;
				for (word in 0...words)
					if (outgoing.get(base + word) != after[word]) {
						outgoing.set(base + word, after[word]);
						changed = true;
					}
				if (changed)
					for (i in 0...graph.successorCount(id)) {
						var successor = graph.successor(id, i);
						if (pending.get(successor) == 0) {
							pending.set(successor, 1);
							// One this walk has passed waits for the next.
							if (rank.get(successor) <= rank.get(id))
								again = true;
						}
					}
			}
		}
		var facts = before, proven = scratch.provenRows;
		activeFacts = facts;
		if (!hasVisitor) {
			for (id in order) {
				var start = blockProvenStart.get(id);
				for (index in start...start + blockProvenCount.get(id))
					proven.add(blockProven[index]);
			}
			// An unreachable block starts from nothing.
			for (block in 0...body.blockCount()) {
				var id = body.blockId(block);
				if (graph.isReachable(id))
					continue;
				var isCatch = catchBlocks != null && catchBlocks[id];
				clear(facts);
				var row = body.firstRow(block), terminator = body.terminatorRow(block);
				while (row >= 0 && row != terminator) {
					if (rowProven(row, casts, facts, hasStringEqual))
						proven.add(row);
					transfer(row, facts, id, !isCatch, outgoing, tests);
					row = body.nextRow(row);
				}
			}
			return;
		}
		for (block in 0...body.blockCount()) {
			var id = body.blockId(block), isCatch = catchBlocks != null && catchBlocks[id];
			if (graph.isReachable(id))
				for (word in 0...words)
					facts[word] = incoming.get(id * words + word);
			else
				clear(facts);
			var row = body.firstRow(block), terminator = body.terminatorRow(block);
			while (row >= 0 && row != terminator) {
				visit(block, row, this);
				transfer(row, facts, id, !isCatch, outgoing, tests);
				row = body.nextRow(row);
			}
			if (terminator >= 0 && body.opcode(terminator) == IrOpcode.Return)
				visit(block, terminator, this);
		}
	}

	/** Sets the facts that hold on entry: the receiver and the arguments known non-null. */
	function enter(facts:Array<Int>):Void {
		if (receiver)
			set(facts, body.argument(0), true);
		var given = arguments;
		if (given != null)
			for (index in given)
				if (index < body.argumentCount())
					set(facts, body.argument(index), true);
	}

	static function isNull(nulls:ArenaSlice<UInt8>, value:Int):Bool
		return value >= 0 && value < nulls.length && nulls.get(value) != 0;

	function position(value:Int):Int
		return value >= 0 && value < positions.length ? positions[value] : -1;

	function has(facts:Array<Int>, value:Int):Bool {
		var index = position(value);
		return index >= 0 && (facts[index >>> 5] & (1 << (index & 31))) != 0;
	}

	function set(facts:Array<Int>, value:Int, present:Bool):Void {
		var index = position(value);
		if (index < 0)
			return;
		if (present)
			facts[index >>> 5] |= 1 << (index & 31);
		else
			facts[index >>> 5] &= ~(1 << (index & 31));
	}

	function clear(facts:Array<Int>):Void
		for (word in 0...words)
			facts[word] = 0;

	function hasRow(block:Int):Bool
		return hasRows && graph.isReachable(block);

	function loadEdge(facts:Array<Int>, from:Int, fact:Int, outgoing:ArenaSlice<Int>):Void {
		if (hasRow(from))
			for (word in 0...words)
				facts[word] = outgoing.get(from * words + word);
		else
			clear(facts);
		if (fact >= 0)
			set(facts, fact, true);
	}

	function intersectEdge(facts:Array<Int>, from:Int, fact:Int, outgoing:ArenaSlice<Int>):Void {
		var factIndex = fact >= 0 ? position(fact) : -1,
			factWord = factIndex < 0 ? -1 : factIndex >>> 5,
			factBit = factIndex < 0 ? 0 : 1 << (factIndex & 31),
			row = hasRow(from);
		for (word in 0...words) {
			var along = row ? outgoing.get(from * words + word) : 0;
			if (word == factWord)
				along |= factBit;
			facts[word] &= along;
		}
	}

	function transfer(row:Int, facts:Array<Int>, block:Int, allowPhi:Bool, outgoing:ArenaSlice<Int>,
			tests:ArenaSlice<Int>):Void {
		var receiver = IrNonNullFacts.checkedRow(body, row), opcode = body.opcode(row);
		// A dereference that completed proves its receiver non-null: on every target a null receiver throws.
		if (receiver.exists())
			set(facts, receiver, true);
		switch opcode {
			case IrOpcode.NewObject, IrOpcode.NewArray, IrOpcode.ValueInit, IrOpcode.StaticClosure,
				IrOpcode.InstanceClosure,
				IrOpcode.ConstString, IrOpcode.MakeEnum, IrOpcode.TypeValue, IrOpcode.TypeDescriptor:
				set(facts, body.output(row), true);
			case IrOpcode.ToDyn:
				var operand = body.operand(row, 0);
				if (IrTypeIds.isScalarId(body.valueTypeId(operand)) || has(facts, operand))
					set(facts, body.output(row), true);
			case IrOpcode.Call if (body.output(row).exists() && fromFields[body.output(row)]):
				set(facts, body.output(row), true);
			case IrOpcode.FieldGet, IrOpcode.GlobalGet if (fromFields[body.output(row)]):
				set(facts, body.output(row), true);
			case IrOpcode.ArrayGet if (IrBody.nonNullElement(body.aux(row))):
				set(facts, body.output(row), true);
			// A cast of a non-null value is non-null: it returns the value or throws.
			case IrOpcode.Upcast, IrOpcode.ExactCast, IrOpcode.SafeCast:
				if (has(facts, body.operand(row, 0)))
					set(facts, body.output(row), true);
			case IrOpcode.Select:
				if (has(facts, body.operand(row, 1)) && has(facts, body.operand(row, 2)))
					set(facts, body.output(row), true);
			case IrOpcode.Phi if (allowPhi && body.operandCount(row) > 0):
				var all = true;
				for (input in 0...body.operandCount(row))
					if (!edgeHas(body.auxInt(row, input), block, body.operand(row, input), outgoing, tests)) {
						all = false;
						break;
					}
				set(facts, body.output(row), all);
			default:
		}
	}

	function edgeFact(from:Int, to:Int, tests:ArenaSlice<Int>):Int {
		if (!graph.contains(from))
			return -1;
		var term = body.terminatorRow(graph.indexOf(from));
		if (term >= 0 && body.opcode(term) == IrOpcode.Branch) {
			var condition = body.operand(term, 0), yes = body.auxInt(term, 0), no = body.auxInt(term, 1);
			var test = testOf(tests, condition);
			if (yes != no && test >= 0 && ((test & 1) != 0 ? yes : no) == to)
				return test >> 1;
		}
		return -1;
	}

	function edgeHas(from:Int, to:Int, value:Int, outgoing:ArenaSlice<Int>, tests:ArenaSlice<Int>):Bool {
		if (hasRow(from)) {
			var index = position(value);
			if (index >= 0 && (outgoing.get(from * words + (index >>> 5)) & (1 << (index & 31))) != 0)
				return true;
		}
		return edgeFact(from, to, tests) == value && value >= 0;
	}

	/** What a condition tells by its value: `value` is not null when it is `onTrue`. In a table of them, -1 is a condition that tells nothing. */
	static inline function nonNullWhen(value:Int, onTrue:Bool):Int
		return (value << 1) | (onTrue ? 1 : 0);

	static function testOf(tests:ArenaSlice<Int>, condition:Int):Int
		return condition >= 0 && condition < tests.length ? tests.get(condition) : -1;

	static inline function filledInts(values:Array<Int>, count:Int, value:Int):Array<Int>
		return IrPassScratch.filledInts(values, count, value);

	static inline function filledBools(values:Array<Bool>, count:Int, value:Bool):Array<Bool>
		return IrPassScratch.filledBools(values, count, value);
}
