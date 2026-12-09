package compiler.ir.passes.enums;

import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.ir.analysis.IrEnumEscapeReach;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPassScratch;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrValueId;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrInlineValueLayout.IrInlineValueSlot;
import compiler.ir.passes.values.IrValueInterfaceBoxes;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrStageMemos.IrStepKey;
import compiler.ir.reuse.IrStageMemos.IrWalkKey;
import compiler.ir.reuse.IrWalkMemo;

/** Flattened layout of one constructor case of a boxed enum whose struct payloads are held inline. */
private typedef EnumCasePlan = {
	final expandedParams:Array<IrType>;
	final paramStart:Array<Int>;
	final paramSlots:Array<Null<Array<IrInlineValueSlot>>>;
	final changed:Bool;
}

/** Flattened layout of all constructor cases of an eligible boxed enum. */
private typedef EnumPayloadPlan = {
	final cases:Array<EnumCasePlan>;
	final signature:String;
}

/**
 * Flattens value-struct parameters of non-escaping boxed enum constructors inline into the enum's payload slots
 * (ADR 0035, step 3). Runs before `value-constructors` and `scalar-arguments`, so `MakeEnum` reads only the struct's
 * leaf fields (no longer escaping the struct) and `EnumField` reconstructs a local `ValueInit` that scalar replacement
 * eliminates whenever it stays non-escaping.
 *
 * Boxed enums that escape to `Dynamic`, reflection, natives, or exposed boundaries keep their original constructor
 * parameters unchanged.
 */
@:nullSafety(Strict)
class IrInlineEnumPayloads extends IrFunctionPass {
	/** The escape reach of the inline-payload choice, a session's walk (`IrEnumEscapeReach.collectWalked`). */
	@:processWide("a step's declaration, only ever read")
	public static final REACH =
		new IrWalkKey<compiler.ir.analysis.IrEnumEscapeReach.IrEscapeResults>("inline-enum-payloads-reach");

	/** The eligible boxed enums, a session's step whose summary of a function is what it lets escape. */
	@:processWide("a step's declaration, only ever read")
	public static final CHOICE =
		new IrStepKey<IrEnumPayloadEscapeRecord, Map<String, Bool>>("inline-enum-payloads-choice",
		IrEnumPayloadEscapeRecord.same);

	/** The fact of one enum's flattened layout (interned text), or 0 when the enum is not flattened. */
	static inline final PLAN = 0;

	/** Whether any boxed enum is flattened (1 or 0), by the empty key: a function touching none reads only this. */
	static inline final ANY_PLANNED = 1;

	/** The fact of the value objects' layouts (`IrInlineValueLayout.declarationsFact`). */
	static inline final LAYOUTS = 2;

	final program:IrProgram;
	final reflectableObjects:Null<Array<String>>;
	final builder:IrBodyBuilder;
	final stageMemos:Null<IrStageMemos>;
	final objects:Map<String, IrObject>;
	final table:IrObjectTable;
	final layouts:IrInlineValueLayout;
	final declarations:() -> Int;
	final plans:Map<String, EnumPayloadPlan> = [];

	/** The program with flattened enum cases, once `finish` runs; the program itself when none are flattened. */
	public var projected(default, null):Null<IrProgram> = null;

	public function new(program:IrProgram, reflectableObjects:Null<Array<String>>, builder:IrBodyBuilder,
			stageMemos:Null<IrStageMemos>) {
		this.program = program;
		this.reflectableObjects = reflectableObjects;
		this.builder = builder;
		this.stageMemos = stageMemos;
		objects = IrProgramIndex.of(program).objectsByName();
		table = IrObjectTable.of(objects);
		layouts = new IrInlineValueLayout(table);
		declarations = IrInlineValueLayout.declarationsFact(program.objects, stageMemos);
	}

	/** Fast O(enums) check: whether `program` has any boxed enum case with a value-struct parameter. */
	public static function hasCandidates(program:IrProgram):Bool {
		if (program.enums.length == 0 || program.objects.length == 0)
			return false;
		var values:Null<Map<String, Bool>> = null;
		for (object in program.objects)
			if (object.isValue && object.nativeLayout == null) {
				if (values == null)
					values = [];
				values.set(object.name, true);
			}
		if (values == null)
			return false;
		for (entry in program.enums) {
			if (entry.inlineStorage != null || IrEnumTagStorage.eligible(entry))
				continue;
			for (enumCase in entry.cases)
				for (param in enumCase.params)
					switch param {
						case Obj(name) if (values.exists(name)):
							return true;
						default:
					}
		}
		return false;
	}

	/** `program` with eligible boxed enum struct payloads flattened, without a session memo. */
	public static function run(program:IrProgram, ?reflectableObjects:Array<String>, ?scratch:IrPassScratch):IrProgram {
		var pass = new IrInlineEnumPayloads(program, reflectableObjects,
			scratch == null ? new IrBodyBuilder() : scratch.bodyBuilder, null);
		IrFunctionStages.apply("inline-enum-payloads", pass, program.functions);
		return pass.result();
	}

	/** The projected program (`projected`) of a finished run. */
	public function result():IrProgram {
		var made = projected;
		if (made == null)
			throw new InternalError("The inline enum payloads pass has not finished");
		return made;
	}

	function flattenableSlots(type:IrType):Null<Array<IrInlineValueSlot>>
		return switch type {
			case Obj(name):
				var object = objects.get(name);
				if (object == null || !object.isValue || object.nativeLayout != null)
					return null;
				var slots = layouts.slots(type);
				if (slots.length == 0)
					return null;
				for (slot in slots)
					if (slot.isPresence || slot.nativeLayout != null)
						return null;
				slots;
			default: null;
		};

	function buildPlan(entry:IrEnum):Null<EnumPayloadPlan> {
		if (entry.inlineStorage != null || IrEnumTagStorage.eligible(entry))
			return null;
		var casePlans:Array<EnumCasePlan> = [], anyChanged = false;
		for (enumCase in entry.cases) {
			var expanded:Array<IrType> = [],
				starts:Array<Int> = [],
				caseSlots:Array<Null<Array<IrInlineValueSlot>>> = [],
				caseChanged = false;
			for (param in enumCase.params) {
				starts.push(expanded.length);
				var slots = flattenableSlots(param);
				caseSlots.push(slots);
				if (slots != null) {
					caseChanged = true;
					for (slot in slots)
						expanded.push(slot.declared);
				} else
					expanded.push(param);
			}
			if (caseChanged)
				anyChanged = true;
			casePlans.push({
				expandedParams: expanded,
				paramStart: starts,
				paramSlots: caseSlots,
				changed: caseChanged
			});
		}
		if (!anyChanged)
			return null;
		var sigParts:Array<String> = [];
		for (i in 0...casePlans.length) {
			var cp = casePlans[i];
			sigParts.push(i + ":" + [for (p in cp.expandedParams) IrTypeIdentity.text(p)].join(","));
		}
		return {cases: casePlans, signature: sigParts.join(";")};
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		var candidatePlans:Map<String, EnumPayloadPlan> = [];
		for (entry in program.enums) {
			var plan = buildPlan(entry);
			if (plan != null)
				candidatePlans.set(entry.name, plan);
		}
		if (Maps.isEmpty(candidatePlans))
			return;
		var known = stageMemos, chosen:Map<String, Bool>;
		if (known == null)
			chosen = choose(candidatePlans, functions, names, null);
		else {
			var memo = CHOICE.of(known),
				kept = memo.kept(known.database, program, functions, choiceInputs(), [],
					fn -> IrEnumPayloadEscapeRecord.of(fn, builder));
			if (kept != null) {
				chosen = kept;
				if (known.checks && !sameMap(chosen, choose(candidatePlans, functions, names, null)))
					throw new InternalError('--check-reuse: inline-enum-payloads reused a choice that differs from walking the program now');
			} else {
				memo.begin(known.database);
				chosen = choose(candidatePlans, functions, names, memo);
				memo.end(known.database, chosen);
			}
		}
		for (name in chosen.keys()) {
			var plan = candidatePlans.get(name);
			if (plan != null)
				plans.set(name, plan);
		}
	}

	function choiceInputs():Array<String> {
		var inputs:Array<String> = [IrInlineValueLayout.valueDeclarations(program.objects)];
		var reflectable = reflectableObjects;
		if (reflectable != null)
			for (name in reflectable)
				inputs.push(name);
		return inputs;
	}

	public static function isOpaqueStorageNative(name:String):Bool
		return IrArrayRuntimeNatives.isStorage(name)
			|| StringTools.startsWith(name, "__map_")
			|| name == "__reference_equal";

	static function isAnonymousReflectionHelper(name:String):Bool
		return StringTools.startsWith(name, "$dynamic-structure:")
			|| StringTools.endsWith(name, ".__string")
			&& compiler.semantic.SemanticSignature.isAnonymousName(name.substr(0, name.length - 9));

	static function sameMap(left:Map<String, Bool>, right:Map<String, Bool>):Bool {
		for (name in left.keys())
			if (!right.exists(name))
				return false;
		for (name in right.keys())
			if (!left.exists(name))
				return false;
		return true;
	}

	function choose(candidatePlans:Map<String, EnumPayloadPlan>, functions:Array<IrFunction>, names:IrFunctionIndex,
			memo:Null<IrWalkMemo<IrEnumPayloadEscapeRecord, Map<String, Bool>>>):Map<String, Bool> {
		var eligible:Map<String, Bool> = [for (name in candidatePlans.keys()) name => true];
		var natives = [for (n in program.natives) n.name => n];
		var roots:Array<IrType> = [], rooted:Array<Bool> = [];
		function escape(type:IrType):Void
			roots.push(type);
		function escapeId(id:Int):Void {
			while (rooted.length <= id)
				rooted.push(false);
			if (!rooted[id]) {
				rooted[id] = true;
				roots.push(IrTypeIds.type(id));
			}
		}
		for (n in program.cNatives) {
			for (a in n.arguments)
				IrEnumEscapeReach.addNativeRoot(roots, a);
			IrEnumEscapeReach.addNativeRoot(roots, n.result);
		}
		for (n in program.natives)
			if (!IrArrayRuntimeNatives.isStorage(n.name)) {
				for (a in n.arguments)
					IrEnumEscapeReach.addNativeRoot(roots, a);
				IrEnumEscapeReach.addNativeRoot(roots, n.result);
			}
		var reach = new IrEnumEscapeReach(program, _ -> false);
		for (fn in functions) {
			// Synthesized anonymous-record `__string` and `$dynamic-structure:` helpers are only reachable if the
			// anonymous record itself escapes to Dynamic (which `reach` already traces from the escaping record).
			if (isAnonymousReflectionHelper(fn.name))
				continue;
			var record = memo != null ? memo.summary(fn) : IrEnumPayloadEscapeRecord.of(fn, builder);
			for (id in record.kindTypes)
				escape(IrTypeIds.type(id));
			if (fn.retention == Expose || fn.name == program.entryPoint) {
				if (memo != null)
					memo.signature(fn);
				for (a in fn.arguments)
					escape(a.type);
				escape(fn.result);
			}
			for (id in record.escaped)
				escapeId(id);
			var callees = record.callees, arguments = record.arguments;
			for (index in 0...callees.length) {
				var name = callees[index], position = arguments[index * 2], type = arguments[index * 2 + 1];
				if (rooted.length > type && rooted[type])
					continue;
				if (natives.exists(name) && !isOpaqueStorageNative(name))
					escapeId(type);
				else {
					var target = names.get(name);
					if (target != null && memo != null)
						memo.signature(target);
					if (target != null && position < target.arguments.length && switch target.arguments[position].type {
						case Dyn: true;
						default: false;
					})
						escapeId(type);
				}
			}
			var closures = record.closures, index = 0;
			while (index < closures.length) {
				reach.closureEnvironment(closures[index], closures[index + 1]);
				index += 2;
			}
			var stores = record.mapStores;
			index = 0;
			while (index < stores.length) {
				reach.mapContent(stores[index], stores[index + 1], stores[index + 2]);
				index += 3;
			}
		}
		var reflectionUsed = IrObjectReflection.usedByProgram(program);
		if (reflectionUsed) {
			var reflectable = reflectableObjects;
			if (reflectable != null)
				for (name in reflectable)
					escape(Obj(name));
			for (object in program.objects)
				if (object.isValue
					|| compiler.semantic.SemanticSignature.isAnonymousName(object.name)
					|| StringTools.startsWith(object.name, IrValueInterfaceBoxes.BOX_PREFIX))
					escape(Obj(object.name));
			for (name in reach.collectWalked(REACH, roots, _ -> false, memo == null ? null : stageMemos).keys())
				eligible.remove(name);
		} else {
			// Without object reflection (`Reflect.field`), passing an ordinary class instance through `Dynamic`
			// (such as `ObjectMap` or a generic callback) cannot expose enums inside its fields to `Std.string` or
			// `Type.enumParameters` — only `Enum`, `Array`, `Iterator`, `Nullable`, and anonymous records (whose
			// synthesized `__string` prints their fields) transitively expose enum payloads.
			var enumsByName = IrProgramIndex.of(program).enumsByName();
			var seenEnums:Map<String, Bool> = [], seenAnons:Map<String, Bool> = [];
			var pending:Array<IrType> = roots.copy();
			while (pending.length > 0) {
				var current = pending.pop();
				if (current == null)
					break;
				switch current {
					case Enum(name):
						if (!seenEnums.exists(name)) {
							seenEnums.set(name, true);
							eligible.remove(name);
							var decl = enumsByName.get(name);
							if (decl != null)
								for (c in decl.cases)
									for (p in c.params)
										pending.push(p);
						}
					case Array(inner) | Iterator(inner) | Nullable(inner):
						pending.push(inner);
					case Obj(name) if (compiler.semantic.SemanticSignature.isAnonymousName(name)):
						if (!seenAnons.exists(name)) {
							seenAnons.set(name, true);
							var obj = objects.get(name);
							if (obj != null)
								for (f in obj.fields)
									pending.push(f.type);
						}
					default:
				}
			}
		}
		return eligible;
	}

	override public function summarize(fn:IrFunction):Int {
		var body = fn.encodedBody();
		return body.mayContain(IrOpcode.MakeEnum) || body.mayContain(IrOpcode.EnumField) ? 1 : 0;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void
		throw new InternalError("inline-enum-payloads asks for no helper");

	override public function fact(kind:Int, key:String):Int
		return switch kind {
			case ANY_PLANNED: Maps.isEmpty(plans) ? 0 : 1;
			case LAYOUTS: declarations();
			case PLAN:
				var plan = plans.get(key), known = stageMemos;
				plan == null || known == null ? 0 : known.stageFacts.intern(plan.signature);
			default: 0;
		};

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		if (summary == 0)
			return fn;
		if (Maps.isEmpty(plans)) {
			reader.read(ANY_PLANNED, "");
			return fn;
		}
		var body = fn.encodedBody();
		var touchesPlan = false;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.MakeEnum:
						var enumName = body.symbol(row).name;
						reader.read(PLAN, enumName);
						var plan = plans.get(enumName);
						if (plan != null && plan.cases[body.auxInt(row, 1)].changed)
							touchesPlan = true;
					case IrOpcode.EnumField:
						switch body.valueType(body.operand(row, 0)) {
							case Enum(enumName):
								reader.read(PLAN, enumName);
								var plan = plans.get(enumName);
								if (plan != null && plan.cases[body.auxInt(row, 0)].changed)
									touchesPlan = true;
							default:
						}
					default:
				}
				row = body.nextRow(row);
			}
		}
		if (!touchesPlan)
			return fn;
		reader.read(LAYOUTS, "");
		return IrFunction.ofOwnedBody(rewriteBody(body));
	}

	function rewriteBody(body:IrBody):IrBody {
		builder.startFrom(body);
		var nextId = body.valueLimit();
		inline function fresh(name:String, type:IrType):IrValueId {
			var id = IrValueId.of(nextId++);
			builder.defineValue(id, name, IrTypeIds.id(type));
			return id;
		}
		for (block in 0...body.blockCount()) {
			builder.beginBlock(body.blockId(block));
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row), where = body.position(row);
				switch op {
					case IrOpcode.MakeEnum:
						var enumName = body.symbol(row).name,
							constructor = body.auxInt(row, 1),
							plan = plans.get(enumName),
							casePlan = plan == null ? null : plan.cases[constructor];
						if (casePlan == null || !casePlan.changed) {
							builder.copyRow(body, row);
							row = body.nextRow(row);
							continue;
						}
						var expanded:Array<IrValueId> = [];
						for (index in 0...body.operandCount(row)) {
							var arg = body.operand(row, index), slots = casePlan.paramSlots[index];
							if (slots == null) {
								expanded.push(arg);
								continue;
							}
							var argName = body.valueName(arg), argType = body.valueType(arg);
							for (slot in slots) {
								var current = arg, currentType = argType;
								for (part in slot.path) {
									var field = fieldOf(currentType, part),
										leaf = fresh(argName + "." + part, IrTypeTools.valueType(field.type));
									builder.operandId(current);
									builder.row(IrOpcode.FieldGet, leaf, IrSymbol.of(part).id, where);
									current = leaf;
									currentType = IrTypeTools.valueType(field.type);
								}
								expanded.push(current);
							}
						}
						for (operand in expanded)
							builder.operandId(operand);
						var start = builder.int(body.auxInt(row, 0));
						builder.int(constructor);
						builder.row(IrOpcode.MakeEnum, body.output(row), start, where);
					case IrOpcode.EnumField:
						var input = body.operand(row, 0),
							enumName = switch body.valueType(input) {
								case Enum(name): name;
								default: "";
							},
								constructor = body.auxInt(row, 0),
								fieldIndex = body.auxInt(row, 1),
								plan = plans.get(enumName),
								casePlan = plan == null ? null : plan.cases[constructor];
						if (casePlan == null || !casePlan.changed) {
							builder.copyRow(body, row);
							row = body.nextRow(row);
							continue;
						}
						var startIndex = casePlan.paramStart[fieldIndex],
							slots = casePlan.paramSlots[fieldIndex],
							out = body.output(row);
						if (slots == null) {
							builder.operandId(input);
							var aux = builder.int(constructor);
							builder.int(startIndex);
							builder.row(IrOpcode.EnumField, out, aux, where);
						} else {
							var outType = body.valueType(out), outName = body.valueName(out);
							builder.row(IrOpcode.ValueInit, out, 0, where);
							for (offset in 0...slots.length) {
								var slot = slots[offset],
									leaf = fresh(outName + "." + slot.path.join("."), slot.type);
								builder.operandId(input);
								var aux = builder.int(constructor);
								builder.int(startIndex + offset);
								builder.row(IrOpcode.EnumField, leaf, aux, where);
								var target = out, targetType = outType;
								for (position in 0...slot.path.length - 1) {
									var field = fieldOf(targetType, slot.path[position]),
										child = fresh(field.name, IrTypeTools.valueType(field.type));
									builder.operandId(target);
									builder.row(IrOpcode.FieldGet, child, IrSymbol.of(field.name).id, where);
									target = child;
									targetType = IrTypeTools.valueType(field.type);
								}
								builder.operandId(target);
								builder.operandId(leaf);
								builder.row(IrOpcode.FieldSet, -1, IrSymbol.of(slot.path[slot.path.length - 1]).id,
									where);
							}
						}
					default:
						builder.copyRow(body, row);
				}
				row = body.nextRow(row);
			}
		}
		for (index in 0...body.bindingCount())
			builder.copyBinding(body, index, body.bindingValue(index));
		return builder.finishFrom(body);
	}

	function fieldOf(ownerType:IrType, name:String):IrObjectField {
		var ownerName = switch ownerType {
			case Obj(value): value;
			default: throw new InternalError('Expected value object for inline enum payload field "$name"');
		};
		var object = table.get(ownerName);
		if (object != null)
			for (field in object.fields)
				if (field.name == name)
					return field;
		throw new InternalError('Missing field "$name" on value object "$ownerName"');
	}

	override public function finish(rewritten:Array<IrFunction>):Array<IrFunction> {
		if (Maps.isEmpty(plans)) {
			projected = program;
			return rewritten;
		}
		var result = program.copy();
		result.functions = rewritten;
		result.enums = [for (entry in program.enums) {
			var plan = plans.get(entry.name);
			plan == null ? entry : {
				name: entry.name,
				cases: [for (i in 0...entry.cases.length) {
					name: entry.cases[i].name,
					params: plan.cases[i].expandedParams
				}],
				isRecursive: entry.isRecursive,
				inlineStorage: entry.inlineStorage
			};
		}];
		projected = result;
		return rewritten;
	}
}

/**
 * What a function lets escape to Dynamic, reflection, natives, or exposed boundaries, for `IrInlineEnumPayloads`.
 * Unlike `IrTagEscapeRecord`, `EnumIndex` is not an escape: reading a constructor's tag does not observe payload layout.
 */
@:nullSafety(Strict)
private class IrEnumPayloadEscapeRecord {
	static final NONE = new IrEnumPayloadEscapeRecord();

	public final escaped:Array<Int> = [];
	public final callees:Array<String> = [];
	public final arguments:Array<Int> = [];
	public final closures:Array<Int> = [];
	public final mapStores:Array<Int> = [];
	public final kindTypes:Array<Int> = [];

	function new() {}

	public static function of(fn:IrFunction, builder:IrBodyBuilder):IrEnumPayloadEscapeRecord {
		var record = read(fn.encodedBody());
		var types:Null<Array<Int>> = switch fn.kind {
			case EnumDynamicUnbox(type) | EnumTagAdapter(type, _): [IrTypeIds.id(type)];
			default: null;
		};
		if (types == null)
			return record;
		var own = record == NONE ? new IrEnumPayloadEscapeRecord() : record;
		for (type in types)
			own.kindTypes.push(type);
		return own;
	}

	public static function same(left:IrEnumPayloadEscapeRecord, right:IrEnumPayloadEscapeRecord):Bool
		return left == right
			|| IrTypeIds.sameList(left.escaped, right.escaped) && IrObjectTools.sameNames(left.callees, right.callees)
			&& IrTypeIds.sameList(left.arguments, right.arguments) && IrTypeIds.sameList(left.closures, right.closures)
			&& IrTypeIds.sameList(left.mapStores, right.mapStores)
			&& IrTypeIds.sameList(left.kindTypes, right.kindTypes);

	function hasArgument(name:String, index:Int, type:Int):Bool {
		for (entry in 0...callees.length)
			if (arguments[entry * 2 + 1] == type && arguments[entry * 2] == index && callees[entry] == name)
				return true;
		return false;
	}

	static function leads(type:IrType):Bool
		return switch type {
			case Enum(_), EnumTag(_), Nullable(_), Array(_), Iterator(_), Function(_, _), Obj(_), Virtual(_),
				Abstract(_):
				true;
			default:
				false;
		};

	function escape(body:IrBody, value:IrValueId):Void
		escapeType(body.valueTypeId(value));

	function escapeType(id:Int):Void
		if (leads(IrTypeIds.type(id)) && escaped.indexOf(id) < 0)
			escaped.push(id);

	static function read(body:IrBody):IrEnumPayloadEscapeRecord {
		var record = new IrEnumPayloadEscapeRecord();
		// A `ToDyn` or `TypeValue` whose only uses are typed array-storage natives or map setters (tracked separately
		// via `mapStores`) is container transport/allocation, not a Dynamic/reflection escape that observes enum payloads.
		var deferredSource:Null<Map<Int, Int>> = null;
		var deferredEscaped:Null<Map<Int, Bool>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ToDyn:
						if (deferredSource == null)
							deferredSource = [];
						deferredSource.set((body.output(row):Int), body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.TypeValue:
						if (deferredSource == null)
							deferredSource = [];
						deferredSource.set((body.output(row):Int), body.aux(row));
					default:
				}
				row = body.nextRow(row);
			}
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				var storageTransport = false;
				switch op {
					case IrOpcode.EnumDynamicBox | IrOpcode.EnumDynamicView | IrOpcode.EnumTagBox
						| IrOpcode.EnumTagUnbox
						| IrOpcode.InlineEnumBox | IrOpcode.InlineEnumUnbox:
						record.escapeType(body.aux(row));
					case IrOpcode.ToVirtual | IrOpcode.Throw | IrOpcode.Rethrow:
						record.escape(body, body.operand(row, 0));
					case IrOpcode.Call:
						var name = body.symbol(row).name, count = body.operandCount(row);
						var isStorage = IrInlineEnumPayloads.isOpaqueStorageNative(name);
						var isMapSet = count >= 3 && IrEnumEscapeReach.mapSetter(name);
						storageTransport = isStorage || isMapSet;
						if (!isStorage && !isMapSet)
							for (index in 0...count) {
								var type = body.valueTypeId(body.operand(row, index));
								if (!leads(IrTypeIds.type(type)))
									continue;
								if (!record.hasArgument(name, index, type)) {
									record.callees.push(name);
									record.arguments.push(index);
									record.arguments.push(type);
								}
							}
						if (isMapSet) {
							record.mapStores.push(body.valueTypeId(body.operand(row, 0)));
							record.mapStores.push(body.valueTypeId(body.operand(row, 1)));
							record.mapStores.push(body.valueTypeId(body.operand(row, count - 1)));
						}
					case IrOpcode.CNativeCall:
						for (index in 0...body.operandCount(row))
							record.escape(body, body.operand(row, index));
					case IrOpcode.CallClosure:
						switch body.valueType(body.operand(row, 0)) {
							case Dyn: for (index in 1...body.operandCount(row))
								record.escape(body, body.operand(row, index));
							default:
						}
					case IrOpcode.InstanceClosure:
						record.closures.push(body.valueTypeId(body.output(row)));
						record.closures.push(body.valueTypeId(body.operand(row, 0)));
					default:
				}
				if (deferredSource != null && !storageTransport && op != IrOpcode.SafeCast) {
					for (index in 0...body.operandCount(row)) {
						var opId:Int = body.operand(row, index);
						if (deferredSource.exists(opId)) {
							if (deferredEscaped == null)
								deferredEscaped = [];
							deferredEscaped.set(opId, true);
						}
					}
				}
				row = body.nextRow(row);
			}
		}
		if (deferredSource != null && deferredEscaped != null)
			for (id in deferredEscaped.keys()) {
				var src = deferredSource.get(id);
				if (src != null)
					record.escapeType(src);
			}
		return record.escaped.length + record.callees.length + record.closures.length + record.mapStores.length == 0
			? NONE : record;
	}
}
