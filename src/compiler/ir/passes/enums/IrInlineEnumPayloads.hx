package compiler.ir.passes.enums;

import compiler.core.Symbol.SymbolTable;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.ir.analysis.IrEnumEscapeReach;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrBodyBuilder;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.IrObjectTable;
import compiler.ir.IrOpcode;
import compiler.ir.IrPassScratch;
import compiler.ir.IrProgramIndex;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIdentity;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.IrValueId;
import compiler.ir.passes.values.IrInlineValueLayout;
import compiler.ir.passes.values.IrInlineValueLayout.IrInlineValueSlot;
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
 * Flattens value-struct parameters of boxed enum constructors inline into the enum's payload slots
 * (ADR 0035, step 3), including enums that escape to `Dynamic`. Runs before `value-constructors` and `scalar-arguments`,
 * so `MakeEnum` reads only the struct's leaf fields (no longer escaping the struct) and `EnumField` reconstructs a local
 * `ValueInit` that scalar replacement eliminates whenever it stays non-escaping.
 *
 * `Type.enumParameters`, `Type.enumEq`, and `Type.createEnum` already go through compiler-generated `MakeEnum`/`EnumField`
 * helpers that this pass rewrites. For runtime `Std.string` (`__std_string`), this pass wraps `__std_string` to dispatch
 * flattened enums (and boxed enums/arrays that can hold them) through logical enum stringifiers so physical flattened
 * fields are never exposed. Boxed enums that cross true FFI/host boundaries (`cNatives`, external natives, `@:expose`, or
 * the entry point signature) keep their original constructor parameters unchanged.
 */
class IrInlineEnumPayloads extends IrFunctionPass {
	/** Each function's payload-escape record (`IrEnumPayloadEscapeRecord`). */
	@:processWide("a contribution's declaration, only ever read")
	public static final ESCAPES =
		new compiler.ir.reuse.IrStageMemos.IrContributionKey<IrEnumPayloadEscapeRecord>("ir-enum-payload-escapes",
		IrEnumPayloadEscapeRecord.same,
		IrEnumPayloadEscapeRecord.write, IrEnumPayloadEscapeRecord.readStored);

	/** The escape reach of the inline-payload choice, a session's walk (`IrEnumEscapeReach.collectWalked`). */
	@:processWide("a step's declaration, only ever read")
	public static final REACH =
		new IrWalkKey<compiler.ir.analysis.IrEnumEscapeReach.IrEscapeResults>("inline-enum-payloads-reach",
		IrEnumEscapeReach.escapeResultsCodec(), false);

	/** The eligible boxed enums, a session's step whose summary of a function is what it lets escape. */
	@:processWide("a step's declaration, only ever read")
	public static final CHOICE =
		IrStepKey.withValues("inline-enum-payloads-choice", IrEnumPayloadEscapeRecord.same, ESCAPES,
		compiler.ir.reuse.IrStageMemos.IrResultCodec.nameSet(), IrEnumPayloadEscapeRecord.inert,
		ReadsProviders, IgnoresInertMethods, compiler.ir.analysis.IrEnumEscapeReach.inertMethodSignature);

	public static inline final STD_STRING_WRAPPER_NAME = "$enum-payload-std-string";
	static inline final ENUM_TEXT_PREFIX = "$enum-payload-text:";
	static inline final ARRAY_TEXT_NAME = "$enum-payload-array-text";

	// Summary bits.
	static inline final SUMMARY_ENUM_OPS = 1;
	static inline final SUMMARY_STD_STRING = 2;

	// Helper request kinds.
	static inline final REQ_STD_STRING_WRAPPER = 0;

	/** The fact of one enum's flattened layout (interned text), or 0 when the enum is not flattened. */
	static inline final PLAN = 0;

	/** Whether any boxed enum is flattened (1 or 0), by the empty key: a function touching none reads only this. */
	static inline final ANY_PLANNED = 1;

	/** The fact of the value objects' layouts (`IrInlineValueLayout.declarationsFact`). */
	static inline final LAYOUTS = 2;

	/** Whether `__std_string` calls must be rewritten to the logical enum stringifier wrapper (1 or 0). */
	static inline final HAS_STD_STRING = 3;

	final program:IrProgram;
	final reflectableObjects:Null<Array<String>>;
	final builder:IrBodyBuilder;
	final stageMemos:Null<IrStageMemos>;
	final isHashLink:Bool;
	final objects:IrObjectTable;
	final table:IrObjectTable;
	final layouts:IrInlineValueLayout;
	final declarations:() -> Int;
	final plans:Map<String, EnumPayloadPlan> = [];
	var factSignature = "0";
	var hasStdStringNative = false;
	var needsStdStringWrapper = false;

	/** The program with flattened enum cases, once `finish` runs; the program itself when none are flattened. */
	public var projected(default, null):Null<IrProgram> = null;

	public function new(program:IrProgram, reflectableObjects:Null<Array<String>>, builder:IrBodyBuilder,
			stageMemos:Null<IrStageMemos>, isHashLink = true) {
		this.program = program;
		this.reflectableObjects = reflectableObjects;
		this.builder = builder;
		this.stageMemos = stageMemos;
		this.isHashLink = isHashLink;
		var index = IrProgramIndex.of(program);
		table = IrObjectTable.ofIndex(index);
		objects = table;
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
						case Obj(nameSym) if (values.exists(nameSym.name())):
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
			case Obj(nameSym): var name = nameSym.name();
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

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool
		return stage.sameLayoutPrint(factSignature);

	/** The run `prepareRun` was told of, while it prepares: the choice's walk then settles the positions that changed alone. */
	var stageRun:Null<compiler.ir.pipeline.IrFunctionPass.IrStageRun> = null;

	override public function prepareRun(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex,
			run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):Void {
		stageRun = run;
		prepare(functions, summaries, names);
		stageRun = null;
	}

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		factSignature = "0";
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
				escapes = ESCAPES.of(known),
				kept = memo.kept(known.database, program, functions, choiceInputs(), [],
					fn -> escapes.made(fn, IrEnumPayloadEscapeRecord.of), stageRun);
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
		if (!Maps.isEmpty(plans)) {
			for (native in program.natives)
				if (native.name == "__std_string") {
					hasStdStringNative = true;
					break;
				}
			var keys = [for (name in plans.keys()) name];
			keys.sort(Reflect.compare);
			var parts = [for (key in keys) {
				var plan = plans.get(key);
				key + "=" + (plan == null ? "" : plan.signature);
			}];
			factSignature = "1:" + (hasStdStringNative ? "1" : "0") + ":" + declarations() + ":" + parts.join("\n");
		}
	}

	function choiceInputs():Array<String>
		return [IrInlineValueLayout.valueDeclarations(program.objects)];

	public static function isOpaqueStorageNative(name:String):Bool
		return IrArrayRuntimeNatives.isStorage(name)
			|| name == "__reference_equal";

	/** Same as `isOpaqueStorageNative`, using `IrSymbol.flags` to avoid probing the array-storage string map. */
	public static inline function isOpaqueStorageSymbol(symbol:IrSymbol):Bool
		return symbol.hasFlag(IrSymbol.FLAG_ARRAY_STORAGE)
			|| symbol.name == "__reference_equal";

	static function isExternalNative(native:IrNative):Bool
		return native.library != "haxeon_runtime";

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
		var externalNatives:Map<String, Bool> = [];
		var roots:Array<Int> = [], rooted:Array<Bool> = [];
		function escape(type:IrType):Void
			roots.push(IrTypeIds.id(type));
		function escapeId(id:Int):Void {
			while (rooted.length <= id)
				rooted.push(false);
			if (!rooted[id]) {
				rooted[id] = true;
				roots.push(id);
			}
		}
		for (n in program.cNatives) {
			for (a in n.arguments)
				IrEnumEscapeReach.addNativeRoot(roots, a);
			IrEnumEscapeReach.addNativeRoot(roots, n.result);
		}
		for (n in program.natives)
			if (isExternalNative(n)) {
				externalNatives.set(n.name, true);
				for (a in n.arguments)
					IrEnumEscapeReach.addNativeRoot(roots, a);
				IrEnumEscapeReach.addNativeRoot(roots, n.result);
			}
		var reach = new IrEnumEscapeReach(program, _ -> false);
		for (fn in functions) {
			var record = memo != null ? memo.summary(fn) : IrEnumPayloadEscapeRecord.of(fn);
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
				var name = callees[index], type = arguments[index * 2 + 1];
				if (rooted.length > type && rooted[type])
					continue;
				if (externalNatives.exists(name))
					escapeId(type);
			}
			var closures = record.closures, index = 0;
			while (index < closures.length) {
				reach.closureEnvironment(closures[index], closures[index + 1]);
				index += 2;
			}
		}
		if (roots.length > 0)
			for (id in reach.collectWalked(REACH, roots, _ -> false, memo == null ? null : stageMemos).keys())
				eligible.remove(id.name());
		return eligible;
	}

	override public function summarize(fn:IrFunction):Int {
		var body = fn.encodedBody();
		var flags = 0;
		if (body.mayContain(IrOpcode.MakeEnum) || body.mayContain(IrOpcode.EnumField))
			flags |= SUMMARY_ENUM_OPS;
		if (body.mayContain(IrOpcode.Call)) {
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.Call && body.symbol(row).name == "__std_string") {
						flags |= SUMMARY_STD_STRING;
						return flags;
					}
					row = body.nextRow(row);
				}
			}
		}
		return flags;
	}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (kind == REQ_STD_STRING_WRAPPER)
			needsStdStringWrapper = true;
		else
			throw new InternalError('Unknown inline-enum-payloads helper request $kind');
	}

	override public function fact(kind:Int, key:String):Int
		return switch kind {
			case ANY_PLANNED: Maps.isEmpty(plans) ? 0 : 1;
			case LAYOUTS: declarations();
			case PLAN:
				var plan = plans.get(key), known = stageMemos;
				plan == null || known == null ? 0 : known.stageFacts.intern(plan.signature);
			case HAS_STD_STRING: !Maps.isEmpty(plans) && hasStdStringNative ? 1 : 0;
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
		var touchesPlan = false, rewritesStdString = false;
		if ((summary & SUMMARY_STD_STRING) != 0) {
			reader.read(HAS_STD_STRING, "");
			if (hasStdStringNative) {
				rewritesStdString = true;
				reader.request(REQ_STD_STRING_WRAPPER, Dyn, null);
			}
		}
		if ((summary & SUMMARY_ENUM_OPS) != 0)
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
								case Enum(enumNameSym): var enumName = enumNameSym.name();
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
		if (!touchesPlan && !rewritesStdString)
			return fn;
		if (touchesPlan)
			reader.read(LAYOUTS, "");
		return IrFunction.ofOwnedBody(rewriteBody(body, touchesPlan, rewritesStdString));
	}

	function rewriteBody(body:IrBody, touchesPlan:Bool, rewritesStdString:Bool):IrBody {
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
					case IrOpcode.Call if (rewritesStdString && body.symbol(row).name == "__std_string"):
						for (index in 0...body.operandCount(row))
							builder.operandId(body.operand(row, index));
						builder.row(IrOpcode.Call, body.output(row), IrSymbol.of(STD_STRING_WRAPPER_NAME).id, where);
					case IrOpcode.MakeEnum if (touchesPlan):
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
					case IrOpcode.EnumField if (touchesPlan):
						var input = body.operand(row, 0),
							enumName = switch body.valueType(input) {
								case Enum(nameSym): var name = nameSym.name();
									name;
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
			case Obj(valueSym): var value = valueSym.name();
				value;
			default: throw new InternalError('Expected value object for inline enum payload field "$name"');
		};
		var object = table.get(ownerName);
		if (object != null)
			for (field in object.fields)
				if (field.name == name)
					return field;
		throw new InternalError('Missing field "$name" on value object "$ownerName"');
	}

	override public function keepsPlaces():Bool
		return true;

	override public function finish(rewritten:Array<IrFunction>):Array<IrFunction> {
		if (Maps.isEmpty(plans)) {
			projected = program;
			return rewritten;
		}
		var result = program.copy();
		result.enums = [for (entry in program.enums) {
			var plan = plans.get(entry.name);
			plan == null ? entry : {
				name: entry.name,
				cases: [for (i in 0...entry.cases.length) {
					name: entry.cases[i].name,
					params: plan.cases[i].expandedParams
				}],
				isRecursive: entry.isRecursive,
				inlineStorage: entry.inlineStorage,
				declaration: entry.declaration
			};
		}];
		var functions = rewritten;
		if (needsStdStringWrapper && hasStdStringNative) {
			var stringified = collectStringifiedEnums();
			var natives = result.natives.copy();
			ensureRuntimeNative(natives, "__std_is_exact_type", [Dyn, TypeRef], Bool);
			ensureRuntimeNative(natives, "__string_concat", [Bytes, Bytes], Bytes);
			if (isHashLink) {
				ensureRuntimeNative(natives, "__std_is_of_type", [Dyn, TypeRef], Bool);
				ensureRuntimeNative(natives, "__reflect_array_length", [Dyn], I32);
				ensureRuntimeNative(natives, "__reflect_array_get", [Dyn, I32], Dyn);
			}
			result.natives = natives;
			var enumsByName = IrProgramIndex.of(program).enumsByName();
			functions = rewritten.copy();
			for (enumName in stringified) {
				var entry = enumsByName.get(enumName);
				if (entry != null)
					functions.push(buildEnumTextFunction(entry, plans.get(enumName), enumsByName));
			}
			if (isHashLink)
				functions.push(buildArrayTextFunction());
			functions.push(buildStdStringWrapper(stringified));
		}
		result.functions = functions;
		projected = result;
		return functions;
	}

	static function ensureRuntimeNative(natives:Array<IrNative>, name:String, arguments:Array<IrType>,
			result:IrType):Void {
		for (native in natives)
			if (native.name == name)
				return;
		natives.push({
			name: name,
			library: "haxeon_runtime",
			symbol: name,
			arguments: arguments,
			result: result
		});
	}

	/**
	 * Whether `type` mentions an inline-enum storage object (`$inline-enum:...`). Such enums never escape to `Dynamic`
	 * (otherwise `IrInlineEnumEligibility` would have kept them boxed), so they must not be dispatched from
	 * `$enum-payload-std-string` where `ToDyn` would try to box an inline-enum packet.
	 */
	function mentionsInlineEnum(type:IrType, visited:Map<String, Bool>):Bool
		return switch type {
			case Obj(nameSym): var name = nameSym.name();
				if (visited.exists(name))
					return false;
				visited.set(name, true);
				var object = objects.get(name);
				if (object != null) {
					if (object.inlineEnum != null)
						return true;
					if (object.isValue)
						for (field in object.fields)
							if (mentionsInlineEnum(IrTypeTools.valueType(field.type), visited))
								return true;
				}
				false;
			case Array(inner) | Iterator(inner) | Nullable(inner):
				mentionsInlineEnum(inner, visited);
			default: false;
		};

	function enumMentionsInlineEnum(entry:IrEnum):Bool {
		var visited:Map<String, Bool> = [];
		for (enumCase in entry.cases)
			for (param in enumCase.params)
				if (mentionsInlineEnum(param, visited))
					return true;
		return false;
	}

	/**
	 * All boxed enums that `$enum-payload-std-string` must format logically: every flattened enum, plus every
	 * non-flattened boxed enum whose cases can transitively hold a flattened enum or `Dyn` (so nested `Std.string`
	 * never falls back to raw `hl_to_string` on a flattened child).
	 */
	function collectStringifiedEnums():Array<String> {
		var included:Map<String, Bool> = [];
		var enumsByName = IrProgramIndex.of(program).enumsByName();
		for (name in plans.keys()) {
			var entry = enumsByName.get(name);
			if (entry != null && !enumMentionsInlineEnum(entry))
				included.set(name, true);
		}
		function mayReachIncluded(type:IrType):Bool
			return switch type {
				case Dyn: true;
				case Enum(nameSym): var name = nameSym.name();
					included.exists(name);
				case Array(inner) | Iterator(inner) | Nullable(inner): mayReachIncluded(inner);
				default: false;
			};
		var changed = true;
		while (changed) {
			changed = false;
			for (entry in program.enums) {
				if (included.exists(entry.name) || entry.inlineStorage != null || IrEnumTagStorage.eligible(entry)
					|| enumMentionsInlineEnum(entry))
					continue;
				var reaches = false;
				for (enumCase in entry.cases) {
					for (param in enumCase.params)
						if (mayReachIncluded(param)) {
							reaches = true;
							break;
						}
					if (reaches)
						break;
				}
				if (reaches) {
					included.set(entry.name, true);
					changed = true;
				}
			}
		}
		var names = [for (name in included.keys()) name];
		names.sort(Reflect.compare);
		return names;
	}

	function buildEnumTextFunction(entry:IrEnum, plan:Null<EnumPayloadPlan>,
			enumsByName:Map<String, IrEnum>):IrFunction {
		var fn = new IrBuilder(),
			input = fn.argument("value", Enum(SymbolTable.intern(entry.name)));
		if (entry.cases.length == 0) {
			fn.returnValue(fn.constString(""));
			return fn.finish(ENUM_TEXT_PREFIX + entry.name, Bytes, GeneratedHelper);
		}
		var index = entry.cases.length > 1 ? fn.enumIndex(input) : null;
		for (caseIndex in 0...entry.cases.length) {
			var isLast = caseIndex == entry.cases.length - 1;
			var matched = isLast ? null : fn.createBlock(),
				next = isLast ? null : fn.createBlock();
			if (index != null && matched != null && next != null) {
				fn.branch(fn.equal(index, fn.constInt(caseIndex)), matched, next);
				fn.select(matched);
			}
			var enumCase = entry.cases[caseIndex],
				casePlan = plan == null ? null : plan.cases[caseIndex];
			if (enumCase.params.length == 0)
				fn.returnValue(fn.constString(enumCase.name));
			else {
				var line = fn.constString(enumCase.name + "(");
				for (paramIndex in 0...enumCase.params.length) {
					if (paramIndex > 0)
						line = fn.call("__string_concat", [line, fn.constString(",")], Bytes);
					var paramType = enumCase.params[paramIndex],
						valueType = IrTypeTools.valueType(paramType),
						slots = casePlan == null ? null : casePlan.paramSlots[paramIndex],
						physStart = casePlan == null ? paramIndex : casePlan.paramStart[paramIndex];
					var paramValue:IrValue;
					if (slots == null)
						paramValue = fn.enumField(input, caseIndex, physStart, valueType);
					else {
						var structName = switch valueType {
							case Obj(nameSym): var name = nameSym.name();
								name;
							default: throw new InternalError('Expected value object for enum stringifier of "${entry.name}"');
						};
						var reconstructed = fn.valueInit(structName);
						for (offset in 0...slots.length) {
							var slot = slots[offset],
								leaf = fn.enumField(input, caseIndex, physStart + offset, slot.type),
								target = reconstructed,
								targetType = valueType;
							for (position in 0...slot.path.length - 1) {
								var field = fieldOf(targetType, slot.path[position]),
									fieldType = IrTypeTools.valueType(field.type);
								target = fn.fieldGet(target, field.name, fieldType);
								targetType = fieldType;
							}
							fn.fieldSet(target, slot.path[slot.path.length - 1], leaf);
						}
						paramValue = reconstructed;
					}
					var part = formatValue(fn, paramValue, valueType, enumsByName);
					line = fn.call("__string_concat", [line, part], Bytes);
				}
				line = fn.call("__string_concat", [line, fn.constString(")")], Bytes);
				fn.returnValue(line);
			}
			if (next != null)
				fn.select(next);
		}
		return fn.finish(ENUM_TEXT_PREFIX + entry.name, Bytes, GeneratedHelper);
	}

	function formatValue(fn:IrBuilder, value:IrValue, type:IrType, enumsByName:Map<String, IrEnum>):IrValue
		return switch type {
			case Dyn:
				fn.call(STD_STRING_WRAPPER_NAME, [value], Bytes);
			case EnumTag(tagNameSym): var tagName = tagNameSym.name();
				formatEnumTag(fn, value, tagName, enumsByName);
			default:
				fn.call(STD_STRING_WRAPPER_NAME, [fn.toDyn(value)], Bytes);
		};

	function formatEnumTag(fn:IrBuilder, value:IrValue, tagName:String, enumsByName:Map<String, IrEnum>):IrValue {
		var tagEnum = enumsByName.get(tagName);
		if (tagEnum == null)
			throw new InternalError('Missing tag enum declaration "$tagName" for enum stringifier');
		var isNull = fn.createBlock(),
			present = fn.createBlock(),
			done = fn.createBlock(),
			inputs:Array<IrPhiInput> = [];
		fn.branch(fn.equal(value, fn.constNull(EnumTag(SymbolTable.intern(tagName)))), isNull, present);
		fn.select(isNull);
		inputs.push({block: isNull.id, value: fn.constString("null")});
		fn.jump(done);
		fn.select(present);
		if (tagEnum.cases.length == 0) {
			inputs.push({block: present.id, value: fn.constString("")});
			fn.jump(done);
		} else if (tagEnum.cases.length == 1) {
			inputs.push({block: present.id, value: fn.constString(tagEnum.cases[0].name)});
			fn.jump(done);
		} else {
			var tagIndex = fn.enumIndex(value);
			for (caseIndex in 0...tagEnum.cases.length) {
				var isLast = caseIndex == tagEnum.cases.length - 1;
				if (isLast) {
					inputs.push({block: fn.currentBlock().id, value: fn.constString(tagEnum.cases[caseIndex].name)});
					fn.jump(done);
				} else {
					var matched = fn.createBlock(), next = fn.createBlock();
					fn.branch(fn.equal(tagIndex, fn.constInt(caseIndex)), matched, next);
					fn.select(matched);
					inputs.push({block: matched.id, value: fn.constString(tagEnum.cases[caseIndex].name)});
					fn.jump(done);
					fn.select(next);
				}
			}
		}
		fn.select(done);
		return fn.phi(Bytes, inputs);
	}

	function buildArrayTextFunction():IrFunction {
		var fn = new IrBuilder(),
			input = fn.argument("value", Dyn),
			length = fn.call("__reflect_array_length", [input], I32),
			zero = fn.constInt(0),
			one = fn.constInt(1),
			entryBlock = fn.currentBlock(),
			header = fn.createBlock(),
			bodyBlock = fn.createBlock(),
			addComma = fn.createBlock(),
			afterComma = fn.createBlock(),
			exitBlock = fn.createBlock(),
			initial = fn.constString("[");
		fn.jump(header);
		fn.select(header);
		var indexInputs:Array<IrPhiInput> = [{block: entryBlock.id, value: zero}],
			textInputs:Array<IrPhiInput> = [{block: entryBlock.id, value: initial}],
			index = fn.phi(I32, indexInputs),
			text = fn.phi(Bytes, textInputs);
		fn.branch(fn.less(index, length), bodyBlock, exitBlock);
		fn.select(bodyBlock);
		fn.branch(fn.less(zero, index), addComma, afterComma);
		fn.select(addComma);
		var withComma = fn.call("__string_concat", [text, fn.constString(",")], Bytes);
		fn.jump(afterComma);
		fn.select(afterComma);
		var prefix = fn.phi(Bytes, [
			{block: bodyBlock.id, value: text},
			{block: addComma.id, value: withComma}
		]);
		var element = fn.call("__reflect_array_get", [input, index], Dyn),
			part = fn.call(STD_STRING_WRAPPER_NAME, [element], Bytes),
			updated = fn.call("__string_concat", [prefix, part], Bytes),
			nextIndex = fn.add(index, one);
		indexInputs.push({block: afterComma.id, value: nextIndex});
		textInputs.push({block: afterComma.id, value: updated});
		fn.jump(header);
		fn.select(exitBlock);
		fn.returnValue(fn.call("__string_concat", [text, fn.constString("]")], Bytes));
		return fn.finish(ARRAY_TEXT_NAME, Bytes, GeneratedHelper);
	}

	function buildStdStringWrapper(stringified:Array<String>):IrFunction {
		var fn = new IrBuilder(),
			input = fn.argument("value", Dyn),
			isNull = fn.createBlock(),
			nonNull = fn.createBlock();
		fn.branch(fn.equal(input, fn.constNull(Dyn)), isNull, nonNull);
		fn.select(isNull);
		fn.returnValue(fn.call("__std_string", [input], Bytes));
		fn.select(nonNull);
		for (enumName in stringified) {
			var matched = fn.createBlock(), next = fn.createBlock();
			fn.branch(fn.call("__std_is_exact_type", [input, fn.typeValue(Enum(SymbolTable.intern(enumName)))], Bool),
				matched, next);
			fn.select(matched);
			fn.returnValue(fn.call(ENUM_TEXT_PREFIX + enumName,
				[fn.safeCast(input, Enum(SymbolTable.intern(enumName)))], Bytes));
			fn.select(next);
		}
		if (isHashLink) {
			var isArray = fn.createBlock(), fallback = fn.createBlock();
			fn.branch(fn.call("__std_is_of_type", [input, fn.typeValue(Array(Dyn))], Bool), isArray, fallback);
			fn.select(isArray);
			fn.returnValue(fn.call(ARRAY_TEXT_NAME, [input], Bytes));
			fn.select(fallback);
		}
		fn.returnValue(fn.call("__std_string", [input], Bytes));
		return fn.finish(STD_STRING_WRAPPER_NAME, Bytes, GeneratedHelper);
	}
}

/**
 * What a function lets escape to true FFI/host boundaries (`cNatives`, external non-runtime natives, or explicit
 * boxing opcodes), for `IrInlineEnumPayloads`. `Dynamic` escapes, `Std.string`, `Type.enumParameters`, `Type.enumEq`,
 * `Type.createEnum`, and `Reflect` are safe and no longer block flattening.
 */
class IrEnumPayloadEscapeRecord {
	static final NONE = new IrEnumPayloadEscapeRecord();

	public final escaped:Array<Int> = [];
	public final callees:Array<String> = [];
	public final arguments:Array<Int> = [];
	public final closures:Array<Int> = [];
	public final kindTypes:Array<Int> = [];

	function new() {}

	/** Whether `record` gives `IrInlineEnumPayloads.CHOICE` nothing (`IrWalkMemo.inertWhen`). */
	public static function inert(record:IrEnumPayloadEscapeRecord):Bool
		return record == NONE || (record.escaped.length == 0 && record.callees.length == 0
			&& record.closures.length == 0 && record.kindTypes.length == 0);

	public static function of(fn:IrFunction):IrEnumPayloadEscapeRecord {
		var record = read(fn.encodedBody());
		var types:Null<Array<Int>> = switch fn.kind {
			case EnumTagAdapter(type, _): [IrTypeIds.id(type)];
			default: null;
		};
		if (types == null)
			return record;
		var own = record == NONE ? new IrEnumPayloadEscapeRecord() : record;
		for (type in types)
			own.kindTypes.push(type);
		return own;
	}

	public static function write(record:IrEnumPayloadEscapeRecord, table:compiler.ir.codec.IrFunctionTable,
			output:compiler.query.QueryStore.QueryStoreWriter):Void {
		compiler.ir.reuse.IrStageMemos.IrSummaryItems.writeTypeIds(record.escaped, table, output);
		output.int(record.callees.length);
		for (index in 0...record.callees.length) {
			output.text(record.callees[index]);
			output.int(record.arguments[index * 2]);
			output.int(table.typeIndex(IrTypeIds.type(record.arguments[index * 2 + 1])));
		}
		compiler.ir.reuse.IrStageMemos.IrSummaryItems.writeTypeIds(record.closures, table, output);
		compiler.ir.reuse.IrStageMemos.IrSummaryItems.writeTypeIds(record.kindTypes, table, output);
	}

	public static function readStored(table:compiler.ir.codec.IrFunctionTable,
			input:compiler.query.QueryStore.QueryStoreReader):IrEnumPayloadEscapeRecord {
		var escaped = compiler.ir.reuse.IrStageMemos.IrSummaryItems.readTypeIds(table, input),
			calleeCount = input.count(),
			callees:Array<String> = [],
			arguments:Array<Int> = [];
		for (_ in 0...calleeCount) {
			callees.push(input.text());
			arguments.push(input.int());
			arguments.push(IrTypeIds.id(table.typeAt(input.int())));
		}
		var closures = compiler.ir.reuse.IrStageMemos.IrSummaryItems.readTypeIds(table, input),
			kindTypes = compiler.ir.reuse.IrStageMemos.IrSummaryItems.readTypeIds(table, input);
		if (escaped.length + callees.length + closures.length + kindTypes.length == 0)
			return NONE;
		var record = new IrEnumPayloadEscapeRecord();
		for (id in escaped)
			record.escaped.push(id);
		for (name in callees)
			record.callees.push(name);
		for (arg in arguments)
			record.arguments.push(arg);
		for (id in closures)
			record.closures.push(id);
		for (id in kindTypes)
			record.kindTypes.push(id);
		return record;
	}

	public static function same(left:IrEnumPayloadEscapeRecord, right:IrEnumPayloadEscapeRecord):Bool
		return left == right
			|| (IrTypeIds.sameList(left.escaped, right.escaped) && IrObjectTools.sameNames(left.callees, right.callees)
			&& IrTypeIds.sameList(left.arguments, right.arguments) && IrTypeIds.sameList(left.closures, right.closures)
			&& IrTypeIds.sameList(left.kindTypes, right.kindTypes));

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
		var dynSource:Null<Map<Int, Int>> = null;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.ToDyn:
						if (dynSource == null)
							dynSource = [];
						dynSource.set((body.output(row):Int), body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.TypeValue:
						if (dynSource == null)
							dynSource = [];
						dynSource.set((body.output(row):Int), body.aux(row));
					default:
				}
				row = body.nextRow(row);
			}
		}
		function operandTypeId(op:IrValueId):Int {
			var type = body.valueTypeId(op), sources = dynSource;
			if (!leads(IrTypeIds.type(type)) && sources != null) {
				var source = sources.get((op:Int));
				if (source != null)
					return source;
			}
			return type;
		}
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				switch body.opcode(row) {
					case IrOpcode.Call:
						var sym = body.symbol(row), name = sym.name, count = body.operandCount(row);
						var isStorage = IrInlineEnumPayloads.isOpaqueStorageSymbol(sym);
						if (!isStorage)
							for (index in 0...count) {
								var type = operandTypeId(body.operand(row, index));
								if (!leads(IrTypeIds.type(type)))
									continue;
								if (!record.hasArgument(name, index, type)) {
									record.callees.push(name);
									record.arguments.push(index);
									record.arguments.push(type);
								}
							}
					case IrOpcode.CNativeCall:
						for (index in 0...body.operandCount(row))
							record.escapeType(operandTypeId(body.operand(row, index)));
					case IrOpcode.InstanceClosure:
						record.closures.push(body.valueTypeId(body.output(row)));
						record.closures.push(body.valueTypeId(body.operand(row, 0)));
					default:
				}
				row = body.nextRow(row);
			}
		}
		return record.escaped.length + record.callees.length + record.closures.length == 0
			? NONE : record;
	}
}
