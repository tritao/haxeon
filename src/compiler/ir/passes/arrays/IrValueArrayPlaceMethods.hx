package compiler.ir.passes.arrays;

import compiler.core.JsonText;
import compiler.core.InternalError;
import compiler.core.JsonValues;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.Ir;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrValueId;
import compiler.ir.passes.arrays.IrValueArrayProgramRewrite.IrValueArrayRequests;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionIndex.IrFunctionColumn;
import compiler.ir.IrVerifier;

typedef IrValueArrayMethodRequest = {
	final name:String;
	final receiverType:IrType;
	final method:String;
	final path:Array<String>;
}

private typedef ArrayOptionalScalar = {
	final present:IrValueId;
	final payload:IrValueId;
}

/** A generated element read or write of the projection at `path`, of type `type`. */
private typedef ArrayPlaceAccessor = {
	final name:String;
	final type:IrType;
	final path:Array<String>;
}

private typedef ArrayFreshField = {
	final value:IrValueId;
	final fields:Null<Map<String, ArrayFreshField>>;

	/** Whether the field is present, for an optional value; -1 for a field that is not optional. */
	final present:IrValueId;
}

/** Rewrite a value method's receiver as an array and index, keeping each field access on the live place. */
class IrValueArrayPlaceMethods {
	static inline final PREFIX = "$value-array:method:";

	final objects:IrObjectTable;
	final element:IrType;
	final helpers:IrValueArraySlotHelpers;

	public final requests:Array<IrValueArrayMethodRequest> = [];

	/** By the name of each place method `generate` made, the version of the function it specialized (`IrFunction.version`). */
	public final originVersions:Map<String, Int> = [];

	/** Original function names specialized into place methods during `emit`. */
	public final originNames:Array<String> = [];

	final requested:Map<String, Bool> = [];
	final valueWrites:Map<String, ArrayPlaceAccessor> = [];
	final scalarReads:Map<String, ArrayPlaceAccessor> = [];

	/** Writes the specialized methods. */
	final builder = new IrBodyBuilder();
	var finished = false;

	/** Told each method and accessor a rewrite asks for (`IrValueArrayRequests`), while a memoized rewrite runs. */
	public var observer:Null<IrValueArrayRequests> = null;

	public function new(objects:IrObjectTable, element:IrType, helpers:IrValueArraySlotHelpers) {
		this.objects = objects;
		this.element = element;
		this.helpers = helpers;
	}

	/** Queue an entry point; nested value calls add their own requests while the queue is generated. */
	public function method(receiverType:IrType, method:String, path:Array<String>):String {
		if (finished)
			throw new InternalError("Array place methods have already been generated");
		return request(receiverType, method, path);
	}

	/** Store a separately evaluated struct value into an element projection. */
	public function valueSetter(type:IrType, path:Array<String>):String {
		if (finished || (!isValue(type) && !isNullableScalar(type)))
			throw new InternalError("Invalid array place value setter");
		var observe = observer;
		if (observe != null)
			observe.valueSetter(type, path);
		var encoded = std.encoding.Base64.encode(std.bytes.Bytes
			.ofString(placeIdentity(std.encoding.Base64.encode(IrTypeCodec.encode(type)), path))),
			name = IrValueArrayElements.PREFIX + "place-write:" + encoded + ":"
				+ std.encoding.Base64.encode(IrTypeCodec.encode(element));
		if (!valueWrites.exists(name))
			valueWrites.set(name, {name: name, type: type, path: path.copy()});
		return name;
	}

	/** Read a value or nullable scalar projection whole after the generated boundary is expanded. */
	public function scalarGetter(type:IrType, path:Array<String>):String {
		if (finished || (!isValue(type) && !isNullableScalar(type)))
			throw new InternalError("Invalid array place value getter");
		var observe = observer;
		if (observe != null)
			observe.scalarGetter(type, path);
		var encoded = std.encoding.Base64.encode(std.bytes.Bytes
			.ofString(placeIdentity(std.encoding.Base64.encode(IrTypeCodec.encode(type)), path))),
			name = IrValueArrayElements.PREFIX + "place-read:" + encoded + ":"
				+ std.encoding.Base64.encode(IrTypeCodec.encode(element));
		if (!scalarReads.exists(name))
			scalarReads.set(name, {name: name, type: type, path: path.copy()});
		return name;
	}

	/** The methods and accessors asked for, the methods specialized from `functions`, which are indexed only when one was. */
	public function generate(functions:Array<IrFunction>, ?column:IrFunctionColumn):Array<IrFunction> {
		var result:Array<IrFunction> = [];
		emit(functions, (name, origin, build) -> result.push(build()), column);
		return result;
	}

	/** Registers each requested place method and accessor with its origin version (or null) and lazy builder. */
	public function emit(functions:Array<IrFunction>,
			add:(name:String, origin:Null<Int>, build:() -> IrFunction) -> Void, ?column:IrFunctionColumn):Void {
		if (finished)
			throw new InternalError("Array place methods have already been generated");
		if (requests.length > 0) {
			var index = 0, originals = new IrFunctionIndex("value-array-rewrite", functions, column);
			while (index < requests.length) {
				var entry = requests[index++],
					originalName = resolveMethod(entry.receiverType, entry.method, originals),
					original = originals.get(originalName);
				if (original == null)
					throw new InternalError('Missing array place method "$originalName"');
				var source:IrFunction = original;
				originVersions.set(entry.name, source.version);
				originNames.push(source.name);
				add(entry.name, source.version, () -> specialize(Provider(element,
					ProviderOperations.detailed(ProviderOperation.ValueArrayMethod, entry.name)), entry.name, source,
					entry.path));
			}
		}
		var writes = [for (request in valueWrites) request];
		writes.sort(byName);
		var reads = [for (request in scalarReads) request];
		reads.sort(byName);
		var bridge:Null<IrValueArrayBridge> = null;
		function bridgeFor():IrValueArrayBridge {
			var known = bridge;
			if (known == null)
				bridge = known = new IrValueArrayBridge(element, element, objects, helpers);
			return known;
		}
		for (request in reads)
			add(request.name, null, () -> {
				var name = request.name,
					builder = new IrBuilder(),
					array = builder.argument("array", Array(element)),
					position = builder.argument("index", I32);
				builder.call(helpers.checker(request.path, !isNullable(request.type)), [array, position], Void);
				builder.returnValue(bridgeFor().readValue(builder, array, position, request.type, request.path));
				builder.finish(name, request.type,
					Provider(element, ProviderOperations.detailed(ProviderOperation.ValueArrayPlaceRead, name)));
			});
		for (request in writes)
			add(request.name, null, () -> {
				var name = request.name,
					builder = new IrBuilder(),
					array = builder.argument("array", Array(element)),
					position = builder.argument("index", I32),
					value = builder.argument("value", request.type);
				builder.call(helpers.checker(request.path, false), [array, position], Void);
				bridgeFor().writeValue(builder, array, position, value, request.type, request.path);
				builder.returnValue(builder.constVoid());
				builder.finish(name, Void,
					Provider(element, ProviderOperations.detailed(ProviderOperation.ValueArrayPlaceWrite, name)));
			});
		finished = true;
	}

	/** Names of all place methods and accessors requested so far, without building their bodies. */
	public function requestedNames():Array<String> {
		var names:Array<String> = [];
		for (request in requests)
			names.push(request.name);
		for (request in valueWrites)
			names.push(request.name);
		for (request in scalarReads)
			names.push(request.name);
		return names;
	}

	static function byName(a:ArrayPlaceAccessor, b:ArrayPlaceAccessor):Int
		return std.Comparison.compare(a.name, b.name);

	/**
	 * `fn`, a value method, with its receiver made an array and an index: `fn`'s rows copied into a new body, each access through
	 * the receiver's place made an access of the element's slots, a value built only to be stored into the place kept as its
	 * fields, and each nullable scalar read from the place kept as its presence and payload.
	 */
	public function specialize(kind:compiler.ir.IrFunction.IrFunctionKind, name:String, fn:IrFunction,
			path:Array<String>):IrFunction {
		var source = fn.encodedBody();
		if (source.argumentCount() == 0 || !isValue(source.valueType(source.argument(0))))
			throw new InternalError('Array place method "$name" has no value receiver');
		var rows = builder, limit = source.valueLimit(), madeTypes:Array<IrType> = [];
		rows.startFrom(source);
		rows.clearArguments();
		function define(label:String, type:IrType):IrValueId {
			var id = IrValueId.of(limit + madeTypes.length);
			madeTypes.push(type);
			rows.defineValue(id, label, IrTypeIds.id(type));
			return id;
		}
		// The type of a value of the method or of one this specialization made.
		function typeOf(value:IrValueId):IrType {
			var id:Int = value;
			return id >= limit ? madeTypes[id - limit] : source.valueType(value);
		}
		var receiver = source.argument(0),
			array = define("$array-place", Array(element)),
			index = define("$array-index", I32),
			aliases:Map<Int, Array<String>> = [(receiver:Int) => path.copy()],
			nulls:Map<Int, Bool> = [],
			fresh:Map<Int, Bool> = [];
		rows.addArgument(array);
		rows.addArgument(index);
		for (position in 1...source.argumentCount())
			rows.addArgument(source.argument(position));
		// The path of a value a guard found among the aliases.
		function aliasPath(id:Int):Array<String> {
			var path = aliases.get(id);
			if (path == null)
				throw new InternalError('Missing array place alias $id');
			return path;
		}
		// The rows of each block, in order: a row's position in its block is its index here.
		var blockRows:Array<Array<Int>> = [for (block in 0...source.blockCount()) {
			var list:Array<Int> = [], row = source.firstRow(block);
			while (row >= 0) {
				list.push(row);
				row = source.nextRow(row);
			}
			list;
		}];
		var changed = true;
		while (changed) {
			changed = false;
			for (list in blockRows)
				for (row in list) {
					var out = source.output(row);
					switch source.opcode(row) {
						case IrOpcode.ConstNull:
							nulls.set(out, true);
						case IrOpcode.ValueInit if (isValue(typeOf(out))):
							fresh.set(out, true);
						case IrOpcode.FieldGet | IrOpcode.SafeCast:
							var input = source.operand(row, 0);
							if (aliases.exists(input) && isValue(typeOf(out)) && !aliases.exists(out)) {
								aliases.set(out, source.opcode(row) == IrOpcode.FieldGet ? aliasPath(input)
									.concat([source.symbol(row).name]) : aliasPath(input));
								changed = true;
							}
						default:
					}
				}
		}
		// Non-receiver aliases that feed a Phi must be materialized at their definition instead of before the Phi.
		var receiverInPhi = false;
		var phiDropped:Null<Map<Int, Bool>> = null;
		for (list in blockRows)
			for (row in list)
				if (source.opcode(row) == IrOpcode.Phi)
					for (operand in 0...source.operandCount(row)) {
						var input = source.operand(row, operand);
						if (!aliases.exists(input))
							continue;
						if (input == receiver)
							receiverInPhi = true;
						else {
							if (phiDropped == null)
								phiDropped = [];
							phiDropped.set(input, true);
						}
					}
		if (phiDropped != null) {
			for (id in phiDropped.keys())
				aliases.remove(id);
			changed = true;
			while (changed) {
				changed = false;
				for (list in blockRows)
					for (row in list) {
						var opcode = source.opcode(row), out = source.output(row);
						if ((opcode == IrOpcode.FieldGet || opcode == IrOpcode.SafeCast) && aliases.exists(out)
							&& !aliases.exists(source.operand(row, 0))) {
							aliases.remove(out);
							changed = true;
						}
					}
			}
		}
		// A freshly built value used only as a source for this place can remain a set of SSA field snapshots. Restrict
		// the current analysis to one block so writes and the copy are observed in their original order.
		var freshHomes:Map<Int, {block:Int, position:Int}> = [],
			virtualFresh:Map<Int, Bool> = [],
			copiedFresh:Map<Int, Bool> = [],
			freshLinks:Array<{child:Int, parent:Int}> = [];
		for (block in 0...blockRows.length)
			for (position in 0...blockRows[block].length) {
				var row = blockRows[block][position], out = source.output(row);
				if (source.opcode(row) == IrOpcode.ValueInit && isValue(typeOf(out))) {
					freshHomes.set(out, {block: block, position: position});
					virtualFresh.set(out, true);
				}
			}
		// Optional wrappers of fresh values can also remain components when every use stores them in a fresh parent.
		var optionalHomes:Map<Int, {block:Int, position:Int, child:Int}> = [],
			optionalCandidates:Map<Int, Bool> = [],
			optionalUsed:Map<Int, Bool> = [];
		for (block in 0...blockRows.length)
			for (position in 0...blockRows[block].length) {
				var row = blockRows[block][position], out = source.output(row);
				if (source.opcode(row) == IrOpcode.ToDyn && freshHomes.exists(source.operand(row, 0))
					&& isNullable(typeOf(out)) && isValue(typeOf(out))) {
					optionalHomes.set(out, {block: block, position: position, child: source.operand(row, 0)});
					optionalCandidates.set(out, true);
				}
			}
		// Whether row `row` stores `input` as the value of a field (`FieldSet`'s second operand).
		inline function storesValue(row:Int, input:IrValueId):Bool
			return source.opcode(row) == IrOpcode.FieldSet && source.operand(row, 1) == input;
		for (block in 0...blockRows.length)
			for (position in 0...blockRows[block].length) {
				var row = blockRows[block][position];
				for (operand in 0...source.operandCount(row)) {
					var input = source.operand(row, operand), home = optionalHomes.get(input);
					if (home == null)
						continue;
					var allowed = block == home.block && position > home.position && storesValue(row, input)
						&& freshHomes.exists(source.operand(row, 0));
					if (allowed)
						optionalUsed.set(input, true);
					else
						optionalCandidates.remove(input);
				}
			}
		for (id in [for (id in optionalCandidates.keys()) id])
			if (!optionalUsed.exists(id))
				optionalCandidates.remove(id);
		for (list in blockRows)
			for (row in list)
				if (source.opcode(row) == IrOpcode.FieldSet && optionalCandidates.exists(source.operand(row, 1))) {
					var home = optionalHomes.get(source.operand(row, 1));
					if (home == null)
						throw new InternalError('Missing optional array value ${source.operand(row, 1)}');
					freshLinks.push({child: home.child, parent: source.operand(row, 0)});
				}
		for (block in 0...blockRows.length)
			for (position in 0...blockRows[block].length) {
				var row = blockRows[block][position];
				for (operand in 0...source.operandCount(row)) {
					var input = source.operand(row, operand), home = freshHomes.get(input);
					if (home == null)
						continue;
					var allowed = block == home.block && position > home.position;
					if (allowed)
						allowed = switch source.opcode(row) {
							case IrOpcode.FieldSet:
								var owner = source.operand(row, 0), value = source.operand(row, 1);
								if (owner == input && value != input)
									true;
								else if (value == input && aliases.exists(owner)) {
									copiedFresh.set(input, true);
									true;
								} else if (value == input && owner != input && freshHomes.exists(owner)) {
									freshLinks.push({child: input, parent: owner});
									true;
								} else
									false;
							case IrOpcode.ToDyn: optionalCandidates.exists(source.output(row));
							default: false;
						};
					if (!allowed)
						virtualFresh.remove(input);
				}
			}
		changed = true;
		while (changed) {
			changed = false;
			for (link in freshLinks)
				if (virtualFresh.exists(link.child) && !virtualFresh.exists(link.parent)) {
					virtualFresh.remove(link.child);
					changed = true;
				}
		}
		changed = true;
		while (changed) {
			changed = false;
			for (link in freshLinks)
				if (copiedFresh.exists(link.parent) && !copiedFresh.exists(link.child)) {
					copiedFresh.set(link.child, true);
					changed = true;
				}
		}
		for (id in [for (id in virtualFresh.keys()) id])
			if (!copiedFresh.exists(id))
				virtualFresh.remove(id);
		// Nullable scalar reads are snapshots. Carry their presence and payload through joins as separate SSA values,
		// including null and scalar constructors that feed a lane write or a join with a lane read.
		var needed:Map<Int, Bool> = [],
			optionalScalars:Map<Int, ArrayOptionalScalar> = [];
		// The presence and payload of a nullable scalar a guard found among the snapshots.
		function scalarParts(id:Int):ArrayOptionalScalar {
			var parts = optionalScalars.get(id);
			if (parts == null)
				throw new InternalError('Missing nullable scalar array place components of $id');
			return parts;
		}
		for (list in blockRows)
			for (row in list)
				switch source.opcode(row) {
					case IrOpcode.FieldGet if (aliases.exists(source.operand(row, 0))
						&& isNullableScalar(typeOf(source.output(row)))):
						needed.set(source.output(row), true);
					case IrOpcode.FieldSet if ((aliases.exists(source.operand(row, 0))
						|| virtualFresh.exists(source.operand(row, 0)))
						&& isNullableScalar(typeOf(source.operand(row, 1)))):
						needed.set(source.operand(row, 1), true);
					default:
				}
		changed = true;
		while (changed) {
			changed = false;
			for (list in blockRows)
				for (row in list) {
					var out = source.output(row);
					if (source.opcode(row) != IrOpcode.Phi || !isNullableScalar(typeOf(out)))
						continue;
					var related = needed.exists(out);
					for (operand in 0...source.operandCount(row))
						if (needed.exists(source.operand(row, operand)))
							related = true;
					if (!related)
						continue;
					if (!needed.exists(out)) {
						needed.set(out, true);
						changed = true;
					}
					for (operand in 0...source.operandCount(row))
						if (!needed.exists(source.operand(row, operand))) {
							needed.set(source.operand(row, operand), true);
							changed = true;
						}
				}
		}
		// Keep only nullable scalars whose producers and consumers are all component-safe, and drop any virtualFresh
		// that stores an unsupported nested value or non-component nullable scalar.
		for (position in 0...source.argumentCount())
			needed.remove(source.argument(position));
		var hasNeeded = false;
		for (_ in needed.keys()) {
			hasNeeded = true;
			break;
		}
		var hasVirtualFresh = false;
		for (_ in virtualFresh.keys()) {
			hasVirtualFresh = true;
			break;
		}
		if (hasNeeded || hasVirtualFresh) {
			changed = true;
			while (changed) {
				changed = false;
				if (hasNeeded)
					for (list in blockRows)
						for (row in list) {
							var opcode = source.opcode(row), out = source.output(row);
							if (out.exists() && needed.exists(out)) {
								var inner = scalarInner(typeOf(out));
								var validProducer = switch opcode {
									case IrOpcode.ToDyn: IrTypeIdentity.same(typeOf(source.operand(row, 0)), inner);
									case IrOpcode.FieldGet: aliases.exists(source.operand(row, 0));
									case IrOpcode.ConstNull: true;
									case IrOpcode.Phi:
										var allInputs = true;
										for (operand in 0...source.operandCount(row))
											if (!needed.exists(source.operand(row, operand))) {
												allInputs = false;
												break;
											}
										allInputs;
									default: false;
								};
								if (!validProducer) {
									needed.remove(out);
									changed = true;
								}
							}
							for (operand in 0...source.operandCount(row)) {
								var input = source.operand(row, operand);
								if (!needed.exists(input))
									continue;
								var validUse = switch opcode {
									case IrOpcode.FieldSet:
										var owner = source.operand(row, 0), value = source.operand(row, 1);
										value == input && owner != input
											&& (aliases.exists(owner) || virtualFresh.exists(owner));
									case IrOpcode.SafeCast:
										operand == 0 && IrTypeIdentity.same(typeOf(out), scalarInner(typeOf(input)));
									case IrOpcode.Equal:
										(operand == 0 && nulls.exists(source.operand(row, 1)))
											|| (operand == 1 && nulls.exists(source.operand(row, 0)));
									case IrOpcode.Phi:
										out.exists() && needed.exists(out);
									default: false;
								};
								if (!validUse) {
									needed.remove(input);
									changed = true;
								}
							}
						}
				if (hasVirtualFresh) {
					for (list in blockRows)
						for (row in list) {
							if (source.opcode(row) != IrOpcode.FieldSet)
								continue;
							var owner = source.operand(row, 0), value = source.operand(row, 1);
							if (!virtualFresh.exists(owner))
								continue;
							var fieldOk = true;
							if (isNullableScalar(typeOf(value)))
								fieldOk = needed.exists(value);
							else if (isValue(typeOf(value))) {
								if (isNullable(typeOf(value))) {
									if (!nulls.exists(value)) {
										var optHome = optionalHomes.get(value);
										fieldOk = optionalCandidates.exists(value) && optHome != null
											&& virtualFresh.exists(optHome.child);
									}
								} else
									fieldOk = virtualFresh.exists(value);
							}
							if (!fieldOk) {
								virtualFresh.remove(owner);
								changed = true;
							}
						}
					for (link in freshLinks)
						if (virtualFresh.exists(link.child) && !virtualFresh.exists(link.parent)) {
							virtualFresh.remove(link.child);
							changed = true;
						}
					for (id in [for (id in optionalCandidates.keys()) id]) {
						var optHome = optionalHomes.get(id);
						if (optHome == null || !virtualFresh.exists(optHome.child)) {
							optionalCandidates.remove(id);
							changed = true;
						}
					}
				}
			}
		}
		for (list in blockRows)
			for (row in list) {
				var output = source.output(row);
				if (!output.exists() || !needed.exists(output))
					continue;
				var inner = scalarInner(typeOf(output));
				var payload:IrValueId = switch source.opcode(row) {
					case IrOpcode.ToDyn if (IrTypeIdentity.same(typeOf(source.operand(row, 0)), inner))
						: source.operand(row, 0);
					case IrOpcode.FieldGet if (aliases.exists(source.operand(row, 0)))
						: define("$array-optional-payload", inner);
					case IrOpcode.ConstNull | IrOpcode.Phi: define("$array-optional-payload", inner);
					default: throw new InternalError('Unsupported nullable scalar array place producer ${source.opcode(row)}');
				};
				optionalScalars.set(output, {present: define("$array-optional-present", Bool), payload: payload});
			}

		function call(output:IrValueId, callee:String, operands:Array<IrValueId>, where:IrPosition):Void {
			for (operand in operands)
				rows.operandId(operand);
			rows.row(IrOpcode.Call, output, IrSymbol.of(callee).id, where);
		}
		function constBool(output:IrValueId, state:Bool, where:IrPosition):Void
			rows.row(IrOpcode.ConstBool, output, state ? 1 : 0, where);
		function zero(output:IrValueId, where:IrPosition):Void
			switch typeOf(output) {
				case I32, I64: rows.row(IrOpcode.ConstInt, output, 0, where);
				case F32, F64: rows.row(IrOpcode.ConstFloat, output, rows.float(0), where);
				case Bool: rows.row(IrOpcode.ConstBool, output, 0, where);
				default: throw new InternalError('Invalid optional scalar payload ${typeOf(output)}');
			}
		function defaultValue(output:IrValueId, where:IrPosition):Void
			switch typeOf(output) {
				case I32, I64, F32, F64, Bool: zero(output, where);
				case TypeRef: rows.row(IrOpcode.TypeValue, output, IrTypeIds.id(Dyn), where);
				default: rows.row(IrOpcode.ConstNull, output, 0, where);
			}
		function materializeAlias(value:IrValueId, where:IrPosition):IrValueId {
			if (!aliases.exists(value))
				return value;
			var type = typeOf(value), result = define("$array-place-value", type);
			call(result, scalarGetter(type, aliasPath(value)), [array, index], where);
			return result;
		}
		function equal(output:IrValueId, left:IrValueId, right:IrValueId, where:IrPosition):Void {
			rows.operandId(left);
			rows.operandId(right);
			rows.row(IrOpcode.Equal, output, 0, where);
		}
		// A phi of `parts` of the inputs of phi row `row`.
		function phi(row:Int, output:IrValueId, part:(ArrayOptionalScalar) -> IrValueId, where:IrPosition):Void {
			var start = rows.poolStart();
			for (operand in 0...source.operandCount(row)) {
				var input = source.operand(row, operand), components = optionalScalars.get(input);
				if (components == null)
					throw new InternalError('Missing nullable scalar phi input $input');
				rows.int(source.auxInt(row, operand));
				rows.operandId(part(components));
			}
			rows.row(IrOpcode.Phi, output, start, where);
		}
		// Writes `values` into the slots `slots` of the element.
		function writeSlots(slots:Array<Int>, values:Array<IrValueId>, where:IrPosition):Void
			for (position in 0...slots.length)
				call(define("$array-place-copy-write", Void), helpers.setter(slots[position]), [
					array,
					index,
					values[position]
				],
					where);

		var freshFields:Map<Int, Map<String, ArrayFreshField>> = [],
			optionalFresh:Map<Int, ArrayFreshField> = [],
			substitution:Null<Array<Int>> = null,
			receiverMaterialized = IrValueId.of(-1);
		for (block in 0...blockRows.length) {
			rows.beginBlock(source.blockId(block));
			var needsEntryCheck = block == 0;
			for (row in blockRows[block]) {
				var opcode = source.opcode(row), out = source.output(row), where = source.position(row);
				if (needsEntryCheck && opcode != IrOpcode.Phi) {
					call(define("$array-place-check", Void), helpers.checker(path, true), [array, index],
						IrPosition.generated("array-place-receiver"));
					if (receiverInPhi)
						receiverMaterialized = materializeAlias(receiver, IrPosition.generated("array-place-receiver"));
					needsEntryCheck = false;
				}
				inline function operand(position:Int):IrValueId
					return source.operand(row, position);
				var handled = true;
				switch opcode {
					case IrOpcode.ValueInit if (virtualFresh.exists(out)):
						freshFields.set(out, []);
					case IrOpcode.ToDyn if (optionalCandidates.exists(out) && virtualFresh.exists(operand(0))):
						var nested = freshFields.get(operand(0)),
							present = define("$array-optional-struct-present", Bool);
						if (nested == null)
							throw new InternalError('Missing optional constructed array value');
						constBool(present, true, where);
						optionalFresh.set(out, {value: out, fields: nested.copy(), present: present});
					case IrOpcode.FieldSet if (virtualFresh.exists(operand(0))):
						var owner = operand(0),
							value = operand(1),
							field = source.symbol(row).name,
							fields = freshFields.get(owner);
						if (fields == null)
							throw new InternalError('Missing constructed array value');
						var nested = virtualFresh.exists(value) ? freshFields.get(value) : null;
						if (virtualFresh.exists(value) && nested == null)
							throw new InternalError('Missing nested constructed array value');
						var optional = optionalFresh.get(value);
						if (optional != null)
							fields.set(field, optional);
						else if (isValue(typeOf(value)) && isNullable(typeOf(value)) && nulls.exists(value)) {
							var absent = define("$array-optional-struct-absent", Bool);
							constBool(absent, false, where);
							fields.set(field, {value: value, fields: [], present: absent});
						} else
							fields.set(field, {
								value: value,
								fields: nested == null ? null : nested.copy(),
								present: IrValueId.of(-1)
							});
					case IrOpcode.ConstNull if (optionalScalars.exists(out)):
						var value = scalarParts(out);
						constBool(value.present, false, where);
						zero(value.payload, where);
					case IrOpcode.ToDyn if (optionalScalars.exists(out)):
						constBool(scalarParts(out).present, true, where);
					case IrOpcode.Phi if (optionalScalars.exists(out)):
						var value = scalarParts(out);
						phi(row, value.present, parts -> parts.present, where);
						phi(row, value.payload, parts -> parts.payload, where);
					case IrOpcode.FieldGet if (aliases.exists(operand(0))):
						var fieldPath = aliasPath(operand(0)).concat([source.symbol(row).name]);
						call(define("$array-place-check", Void), helpers.checker(fieldPath, false), [array, index],
							where);
						if (isValue(typeOf(out))) {
							if (!aliases.exists(out))
								call(out, scalarGetter(typeOf(out), fieldPath), [array, index], where);
						} else if (optionalScalars.exists(out)) {
							var snapshot = scalarParts(out);
							call(snapshot.present, helpers.getter(helpers.slot(fieldPath, true)), [array, index],
								where);
							call(snapshot.payload, helpers.getter(helpers.slot(fieldPath, false, true)), [array, index],
								where);
						} else if (isNullableScalar(typeOf(out)))
							call(out, scalarGetter(typeOf(out), fieldPath), [array, index], where);
						else
							call(out, helpers.getter(helpers.slot(fieldPath)), [array, index], where);
					case IrOpcode.FieldSet if (aliases.exists(operand(0))):
						var value = operand(1), fieldPath = aliasPath(operand(0)).concat([source.symbol(row).name]);
						call(define("$array-place-check", Void), helpers.checker(fieldPath, false), [array, index],
							where);
						var ignored = define("$array-place-write", Void);
						var aliasedCopies = isValue(typeOf(value)) && aliases.exists(value)
							? helpers.tryCopySlots(aliasPath(value), fieldPath) : null;
						if (aliasedCopies != null) {
							var sourcePath = aliasPath(value),
								values:Array<IrValueId> = [];
							call(define("$array-place-source-check", Void), helpers.checker(sourcePath, false), [
								array,
								index
							],
								where);
							// Read all leaves first: the source and destination can share the same array element.
							for (copy in aliasedCopies) {
								var leaf = define("$array-place-copy", copy.type);
								call(leaf, helpers.getter(copy.source), [array, index], where);
								values.push(leaf);
							}
							writeSlots([for (copy in aliasedCopies) copy.target], values, where);
						} else if (isValue(typeOf(value)) && virtualFresh.exists(value)) {
							var fields = freshFields.get(value),
								slots = helpers.subtree(fieldPath),
								sourceValues:Array<IrValueId> = [];
							if (fields == null)
								throw new InternalError('Missing constructed array value');
							for (entry in slots) {
								var relative = entry.slot.path.slice(fieldPath.length);
								if (relative.length == 0)
									throw new InternalError('Optional constructed array value requires component specialization');
								var field:Null<ArrayFreshField> = null, currentFields = fields;
								for (part in 0...relative.length) {
									field = currentFields.get(relative[part]);
									if (field == null)
										break;
									if (part + 1 < relative.length) {
										var nestedFields = field.fields;
										if (nestedFields == null)
											throw new InternalError('Nested constructed array value requires component specialization');
										currentFields = nestedFields;
									}
								}
								if (field == null) {
									// NewObject zero-initializes every field, including optional presence and reference slots.
									var initial = define("$array-place-default", entry.slot.type);
									defaultValue(initial, where);
									sourceValues.push(initial);
									continue;
								}
								var fieldValue = field.value,
									scalar = optionalScalars.get(fieldValue),
									none = IrValueId.of(-1),
									leaf = entry.slot.isPresence ? (field.present.exists() ? field.present : scalar
										== null ? none : scalar.present) : entry.slot.nullablePayload
										? (scalar == null ? none : scalar.payload) : fieldValue;
								if (!leaf.exists())
									throw new InternalError('Constructed array field "${relative[0]}" requires component specialization');
								if (!IrVerifier.sameType(typeOf(leaf), entry.slot.type))
									throw new InternalError('Constructed array field "${relative[0]}" requires component specialization');
								sourceValues.push(leaf);
							}
							writeSlots([for (entry in slots) entry.index], sourceValues, where);
						} else if (isValue(typeOf(value)) && !isNullable(typeOf(value)) && !aliases.exists(value)) {
							var slots = helpers.subtree(fieldPath), direct = slots.length > 0;
							if (direct)
								for (entry in slots)
									if (entry.slot.isPresence || entry.slot.nullablePayload) {
										direct = false;
										break;
									}
							if (direct) {
								var sourceValues:Array<IrValueId> = [];
								for (entry in slots) {
									var current = value, currentType = typeOf(value);
									for (part in entry.slot.path.slice(fieldPath.length)) {
										var type = fieldType(currentType, part),
											leaf = define("$array-place-source", type);
										rows.operandId(current);
										rows.row(IrOpcode.FieldGet, leaf, IrSymbol.of(part).id, where);
										current = leaf;
										currentType = type;
									}
									if (!IrVerifier.sameType(currentType, entry.slot.type))
										throw new InternalError('Incompatible value source for array place');
									sourceValues.push(current);
								}
								writeSlots([for (entry in slots) entry.index], sourceValues, where);
							} else
								call(ignored, valueSetter(typeOf(value), fieldPath), [array, index, value], where);
						} else if (isValue(typeOf(value))) {
							var actual = materializeAlias(value, where);
							call(ignored, valueSetter(typeOf(value), fieldPath), [array, index, actual], where);
						} else if (isNullableScalar(typeOf(value))) {
							var snapshot = optionalScalars.get(value);
							if (snapshot != null)
								call(ignored, helpers.optionalSetter(fieldPath, scalarInner(typeOf(value))),
									[array, index, snapshot.present, snapshot.payload], where);
							else if (nulls.exists(value)) {
								var inner = scalarInner(typeOf(value)),
									absent = define("$array-optional-absent", Bool),
									empty = define("$array-optional-empty", inner);
								constBool(absent, false, where);
								zero(empty, where);
								call(ignored, helpers.optionalSetter(fieldPath, inner), [array, index, absent, empty],
									where);
							} else
								call(ignored, valueSetter(typeOf(value), fieldPath), [array, index, value], where);
						} else
							call(ignored, helpers.setter(helpers.slot(fieldPath)), [array, index, value], where);
					case IrOpcode.SafeCast if (optionalScalars.exists(operand(0))):
						var snapshot = scalarParts(operand(0));
						call(out, helpers.requireScalar(typeOf(out)), [snapshot.present, snapshot.payload], where);
					case IrOpcode.Equal if ((optionalScalars.exists(operand(0)) && nulls.exists(operand(1)))
						|| (optionalScalars.exists(operand(1)) && nulls.exists(operand(0)))):
						var target = nulls.exists(operand(0)) && optionalScalars.exists(operand(1)) ? operand(1)
							: optionalScalars.exists(operand(0)) ? operand(0) : operand(1),
							snapshot = scalarParts(target),
							no = define("$array-optional-false", Bool);
						constBool(no, false, where);
						equal(out, snapshot.present, no, where);
					case IrOpcode.SafeCast if (aliases.exists(operand(0)) && aliases.exists(out)):
						// The cast's output is the place again: a check stands for the cast, and the rows that read it read the place.
						call(define("$array-place-check", Void),
							helpers.checker(aliasPath(operand(0)), !isNullable(typeOf(out))), [array, index], where);
					case IrOpcode.Equal if ((aliases.exists(operand(0)) && nulls.exists(operand(1)))
						|| (aliases.exists(operand(1)) && nulls.exists(operand(0)))):
						var alias = aliases.exists(operand(0)) ? operand(0) : operand(1);
						if (!isNullable(typeOf(alias)))
							constBool(out, false, where);
						else {
							var present = define("$array-place-present", Bool), no = define("$array-place-false", Bool);
							call(present, helpers.getter(helpers.slot(aliasPath(alias), true)), [array, index], where);
							constBool(no, false, where);
							equal(out, present, no, where);
						}
					case IrOpcode.MethodCall if (aliases.exists(operand(0))):
						var args = [array, index];
						for (position in 1...source.operandCount(row))
							args.push(materializeAlias(operand(position), where));
						call(out, request(typeOf(operand(0)), source.symbol(row).name, aliasPath(operand(0))), args,
							where);
					// A specialization's method, an optional-field storage helper, or the body of a default-arguments entry.
					case IrOpcode.Call if ((source.kind.match(DefaultArgumentsEntry)
						|| compiler.semantic.GeneratedNames.isSpecialization(source.symbol(row).name)
						|| source.symbol(row).hasFlag(IrSymbol.FLAG_OPTIONAL_FIELD))
						&& source.operandCount(row) > 0 && aliases.exists(operand(0))):
						var args = [array, index];
						for (position in 1...source.operandCount(row))
							args.push(materializeAlias(operand(position), where));
						call(out, request(typeOf(operand(0)), source.symbol(row).name, aliasPath(operand(0))), args,
							where);
					default:
						handled = false;
				}
				if (handled)
					continue;
				var substituted = false;
				for (position in 0...source.operandCount(row)) {
					var input = operand(position);
					if (optionalScalars.exists(input))
						throw new InternalError(opcode.isTerminator()
							? 'Array place receiver escapes through a terminator'
							: 'Nullable scalar snapshot escapes through $opcode');
					if (virtualFresh.exists(input))
						throw new InternalError(opcode.isTerminator()
							? 'Array place receiver escapes through a terminator'
							: 'Constructed array value escapes through $opcode');
					if (aliases.exists(input)) {
						var id:Int = input;
						var table = substitution;
						if (table == null)
							substitution = table = [];
						if (id >= table.length || table[id] < 0) {
							while (table.length <= id)
								table.push(-1);
							table[id] = opcode == IrOpcode.Phi && input == receiver
								&& receiverMaterialized.exists()
								? receiverMaterialized : materializeAlias(input, where);
							substituted = true;
						}
					}
				}
				rows.copyRow(source, row, substituted ? substitution : null);
				if (substituted && substitution != null)
					for (position in 0...substitution.length)
						substitution[position] = -1;
			}
			if (needsEntryCheck)
				call(define("$array-place-check", Void), helpers.checker(path, true), [array, index],
					IrPosition.generated("array-place-receiver"));
		}
		for (position in 0...source.bindingCount()) {
			var value = source.bindingValue(position);
			if (!aliases.exists(value) && !optionalScalars.exists(value) && !virtualFresh.exists(value)
				&& !optionalFresh.exists(value))
				rows.copyBinding(source, position, value);
		}
		return IrFunction.ofOwnedBody(rows.finishAs(name, kind, source.result, source.inlineHint, source.retention,
			source.nonNullMask & IrBody.FUNCTION_MARKS));
	}

	/** What a generated access's name encodes: its type or method, then the path, as `[head,[path...]]`. */
	static function placeIdentity(head:String, path:Array<String>):String
		return JsonText.writer().beginArray().string(head).strings(path).endArray().toString();

	function request(receiverType:IrType, method:String, path:Array<String>):String {
		var observe = observer;
		if (observe != null)
			observe.method(receiverType, method, path);
		var encoded = std.encoding.Base64.encode(std.bytes.Bytes.ofString(placeIdentity(method, path))),
			name = PREFIX + std.encoding.Base64.encode(IrTypeCodec.encode(element)) + ":" + encoded;
		if (!requested.exists(name)) {
			requested.set(name, true);
			requests.push({
				name: name,
				receiverType: receiverType,
				method: method,
				path: path.copy()
			});
		}
		return name;
	}

	/** The method that `name`, as `request` makes one, or a copy of it in another ABI, was made of; null for any other name. */
	public static function methodOf(name:String):Null<String> {
		if (!name.contains(PREFIX))
			return null;
		var colon = name.findLast(":"),
			encoded = colon == null ? name : name.slice(name.indexAfter(colon)),
			parts = JsonValues.present(JsonValues.parse(std.encoding.Base64.decode(encoded).unwrap().toString()));
		return parts == null ? null : JsonValues.text(JsonValues.items(parts)[0]);
	}

	public function resolveMethod(receiverType:IrType, method:String, originals:IrFunctionIndex):String {
		if (originals.exists(method))
			return method;
		var name:Null<String> = switch receiverType {
			case Obj(valueSym), Nullable(Obj(valueSym)): var value = valueSym.name();
				value;
			default: throw new InternalError('Invalid array place method receiver $receiverType');
		};
		while (name != null) {
			var object = objects.get(name);
			if (object == null)
				break;
			for (candidate in object.methods)
				if (candidate.name == method)
					return candidate.functionName.name;
			name = object.base;
		}
		throw new InternalError('Unknown array place method "$method" on $receiverType');
	}

	function isValue(type:IrType):Bool
		return switch type {
			case Obj(nameSym), Nullable(Obj(nameSym)): var name = nameSym.name();
				var object = objects.get(name);
				object != null && object.isValue;
			default: false;
		};

	function fieldType(type:IrType, field:String):IrType {
		var name = switch type {
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: throw new InternalError('Cannot project "$field" from $type');
		};
		var object = objects.get(name);
		if (object == null)
			throw new InternalError('Missing value source "$name"');
		for (candidate in object.fields)
			if (candidate.name == field)
				return candidate.type;
		throw new InternalError('Missing value source field "$name.$field"');
	}

	static function isNullable(type:IrType):Bool
		return switch type {
			case Nullable(_): true;
			default: false;
		};

	static function isNullableScalar(type:IrType):Bool
		return switch type {
			case Nullable(I32), Nullable(I64), Nullable(F32), Nullable(F64), Nullable(Bool): true;
			default: false;
		};

	static function scalarInner(type:IrType):IrType
		return switch type {
			case Nullable(inner) if (isNullableScalar(type)): inner;
			default: throw new InternalError('Not a nullable scalar: $type');
		};
}
