package compiler.ir.passes.enums;

import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Provides.ProviderOperation;
import compiler.core.Provides.ProviderOperations;
import compiler.ir.gen.IrGenerator;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBody;
import compiler.ir.model.IrBodyBuilder;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrDeclarationEquality;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrObjectTable;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.IrProgramIndex;
import compiler.ir.model.IrSymbol;
import compiler.ir.model.IrTypeIdentity;
import compiler.ir.model.IrTypeIds;
import compiler.ir.model.IrTypeTools;
import compiler.ir.model.IrValueId;
import compiler.ir.model.TypeKey;
import compiler.ir.passes.enums.IrInlineEnumEligibility.IrInlineEnumUses;
import compiler.ir.passes.enums.IrInlineEnumEligibility.IrInlineEnumUsesScratch;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget;
import compiler.ir.passes.values.IrValueLaneReference;
import compiler.ir.pipeline.IrFunctionIndex;
import compiler.ir.pipeline.IrFunctionPass;
import compiler.ir.pipeline.IrFunctionStages;
import compiler.ir.reuse.IrFactReader;
import compiler.ir.reuse.IrStageMemos;
import compiler.ir.reuse.IrWalkTables;

/**
 * Select one program-wide representation, then lower eligible enum values to their lane packets. On IR bodies
 * (docs/design/IR_CORE_COLUMNS.md, migration): a function that mentions a selected enum is edited in place, on a copy when a cache
 * holds its body; the helpers, dispatchers and escape adapters it adds are built as functions and encoded.
 */
@:nullSafety(Strict)
class IrInlineEnumLowering {
	final planner:IrInlineEnumLayout;
	final selectedShapes:Map<String, compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumShape>;
	final eligibility:IrInlineEnumEligibility;
	final helper:(name:String, enumName:String, constructor:Int, field:Int, reader:Null<IrFactReader>) -> String;

	/** Makes the helper `name` (`run`'s `helper`), for its rows to take the place of a call of it (`spliced`). */
	final make:(name:String, enumName:String, constructor:Int, field:Int) -> IrFunction;

	/** By name, the body of each helper made for `spliced`: one a call takes the rows of, or null for one it calls. */
	final straight:Map<String, Null<IrBody>> = [];

	final values:Map<String, Bool>;
	final contracts:Map<String, Bool>;
	final mapped:IrType->IrType;
	final containsMapped:IrType->Bool;

	/** By type id: 1 when the type contains a selected enum, 0 when not, -1 not known yet. */
	final mentions:Array<Int> = [];

	/**
	 * The demotion of the structure accesses to fields of a selected enum, which a record stores inline after this stage
	 * (`IrStructureDemotion`); null when the stage runs on no pipeline's program.
	 */
	public var structures:Null<compiler.ir.passes.objects.IrStructureDemotion> = null;

	/** How a shape's record stores a field, for `structures` (`IrStructureDemotion.storageCode`). */
	public var structureStorage:(String, String) -> Int = (_, _) -> 0;

	/** By type id: the id of the type with its selected enums as their value packets, or -1 not known yet. */
	final mappedIds:Array<Int> = [];

	/** True during parallel cold runs once `mentions`, `mappedIds` and `straight` are frozen for read-only worker access. */
	var frozenCaches = false;

	function new(planner:IrInlineEnumLayout,
			selectedShapes:Map<String, compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumShape>,
			eligibility:IrInlineEnumEligibility,
			@:escaping helper:(name:String, enumName:String, constructor:Int, field:Int,
		reader:Null<IrFactReader>) -> String,
			@:escaping make:(name:String, enumName:String, constructor:Int, field:Int) -> IrFunction,
			values:Map<String, Bool>,
			contracts:Map<String, Bool>, @:escaping mapped:IrType->IrType, @:escaping containsMapped:IrType->Bool) {
		this.planner = planner;
		this.selectedShapes = selectedShapes;
		this.eligibility = eligibility;
		this.helper = helper;
		this.make = make;
		this.values = values;
		this.contracts = contracts;
		this.mapped = mapped;
		this.containsMapped = containsMapped;
	}

	/**
	 * `program` with its selected enums lowered, reading the functions' bodies and encoding a function that has none; a function
	 * it changes or makes is owned by the next stage.
	 */
	public static function run(program:IrProgram, target:IrValueLaneTarget, canonicalObjects:Array<IrObject>,
			?reflectableObjects:Array<String>, ?builder:IrBodyBuilder, ?stageMemos:IrStageMemos,
			?scratch:compiler.ir.model.IrPassScratch, ?createdClasses:Map<String, Bool>,
			?interfaceBoxes:Map<String, Bool>):IrProgram {
		var usedReflection = IrObjectReflection.usedByProgram(program);
		var cache = stageMemos != null && !stageMemos.checks ? stageMemos.inlineEnumLoweringCache : null;
		if (cache != null && stageMemos != null
			&& cache.rollbacks == stageMemos.database.rollbacks
			&& cache.entryPoint == program.entryPoint
			&& cache.target == target
			&& cache.hasScratch == (scratch != null)
			&& cache.usedReflection == usedReflection
			&& cache.functionsIn.length == program.functions.length
			&& IrDeclarationEquality.sameEnums(cache.enumsIn, program.enums)
			&& IrDeclarationEquality.sameObjects(cache.objectsIn, program.objects)
			&& IrDeclarationEquality.sameInterfaces(cache.interfacesIn, program.interfaces)
			&& IrDeclarationEquality.sameStaticFields(cache.staticsIn, program.staticFields)
			&& IrDeclarationEquality.sameNatives(cache.nativesIn, program.natives)
			&& IrDeclarationEquality.sameCNatives(cache.cNativesIn, program.cNatives)
			&& IrDeclarationEquality.sameObjects(cache.canonicalObjects, canonicalObjects)
			&& IrDeclarationEquality.sameStringArrays(cache.reflectableObjects, reflectableObjects)
			&& IrDeclarationEquality.sameNameSet(cache.createdClasses, createdClasses)
			&& IrDeclarationEquality.sameNameSet(cache.interfaceBoxes, interfaceBoxes)) {
			var dirty = findPassthroughDirty(program.functions, cache.functionsIn, cache.allowedNames,
				cache.sensitiveTypedNames);
			if (dirty != null) {
				if (Maps.isEmpty(cache.allowedNames))
					return program;
				var db = stageMemos.database;
				if (cache.derivedSlots.length > 0) {
					var derivedKind = stageMemos.sharedStage("ir-derived", true).functions;
					for (slot in cache.derivedSlots)
						derivedKind.hold(db, slot);
				}
				stageMemos.stageFacts.markStageLive(db, IrInlineEnumLoweringPass.STAGE);
				stageMemos.stageFacts.markStageLive(db, IrInlineEnumLoweringPass.STAGE + ":helpers");
				if (cache.hasTypedDispatchAtLowering)
					stageMemos.stageFacts.markStageLive(db, IrTypedDispatch.AT_LOWERING.name + ":helpers");
				var outFunctions = cache.functionsOut.copy();
				for (index in dirty)
					outFunctions[index] = program.functions[index];
				var cachedResult = new IrProgram(program.entryPoint);
				cachedResult.enums = cache.enumsOut;
				cachedResult.natives = cache.nativesOut.copy();
				cachedResult.cNatives = program.cNatives;
				cachedResult.keepFacts(program);
				cachedResult.interfaces = cache.interfacesOut;
				cachedResult.staticFields = cache.staticsOut;
				cachedResult.objects = cache.objectsOut;
				cachedResult.functions = outFunctions;
				IrProgramIndex.of(cachedResult).adopt(cache.outputIndex);
				return cachedResult;
			}
		}
		var canCache = stageMemos != null && !stageMemos.checks;
		var cacheEnumsIn = canCache ? program.enums.copy() : null;
		var cacheObjectsIn = canCache ? program.objects.copy() : null;
		var cacheInterfacesIn = canCache ? program.interfaces.copy() : null;
		var cacheStaticsIn = canCache ? program.staticFields.copy() : null;
		var cacheNativesIn = canCache ? program.natives.copy() : null;
		var cacheCNativesIn = canCache ? program.cNatives.copy() : null;
		var cacheCanonical = canCache ? canonicalObjects.copy() : null;
		var cacheReflectable = canCache && reflectableObjects != null ? reflectableObjects.copy() : null;
		var cacheFunctionsIn = canCache ? program.functions.copy() : null;
		var objectsByName = IrProgramIndex.of(program).objectsByName();
		var planner = new IrInlineEnumLayout(program.enums, program.objects, target == HashLink ? 64 : 32, target,
			canonicalObjects, false, null, stageMemos, objectsByName);
		var eligibility = new IrInlineEnumEligibility(program, planner, reflectableObjects, builder, stageMemos);
		if (Maps.isEmpty(eligibility.allowed)) {
			if (canCache && stageMemos != null && cacheEnumsIn != null && cacheObjectsIn != null
				&& cacheInterfacesIn != null && cacheStaticsIn != null && cacheNativesIn != null
				&& cacheCNativesIn != null && cacheCanonical != null && cacheFunctionsIn != null) {
				stageMemos.inlineEnumLoweringCache = {
					rollbacks: stageMemos.database.rollbacks,
					entryPoint: program.entryPoint,
					target: target,
					hasScratch: scratch != null,
					enumsIn: cacheEnumsIn,
					objectsIn: cacheObjectsIn,
					interfacesIn: cacheInterfacesIn,
					staticsIn: cacheStaticsIn,
					nativesIn: cacheNativesIn,
					cNativesIn: cacheCNativesIn,
					canonicalObjects: cacheCanonical,
					reflectableObjects: cacheReflectable,
					usedReflection: usedReflection,
					createdClasses: createdClasses == null ? null : createdClasses.copy(),
					interfaceBoxes: interfaceBoxes == null ? null : interfaceBoxes.copy(),
					functionsIn: cacheFunctionsIn,
					allowedNames: [],
					sensitiveTypedNames: [],
					calledWordNatives: [],
					enumsOut: program.enums,
					objectsOut: program.objects,
					interfacesOut: program.interfaces,
					staticsOut: program.staticFields,
					nativesOut: program.natives,
					functionsOut: program.functions,
					derivedSlots: [],
					hasTypedDispatchAtLowering: false,
					outputIndex: IrProgramIndex.of(program)
				};
			}
			return program;
		}
		planner = new IrInlineEnumLayout(program.enums, program.objects, target == HashLink ? 64 : 32, target,
			canonicalObjects, false, eligibility.allowed, stageMemos, objectsByName, planner.sharedDecisionPlanner());
		function storage(name:String):compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumShape {
			var shape = planner.shape(name);
			if (shape == null)
				throw new InternalError('Missing selected inline enum storage "$name"');
			return shape;
		}
		var selectedStorage:Map<String, String> = [],
			selectedShapes:Map<String, compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumShape> = [];
		for (entry in program.enums)
			if (eligibility.allowed.exists(entry.name)) {
				var shape = storage(entry.name);
				selectedStorage.set(entry.name, shape.valueObject.name);
				selectedShapes.set(entry.name, shape);
			} else
				planner.shape(entry.name);
		function containsMapped(type:IrType):Bool
			return switch type {
				case Enum(name): selectedShapes.exists(name);
				case Array(inner), Iterator(inner), Nullable(inner): containsMapped(inner);
				case Function(arguments, result): Lambda.exists(arguments, containsMapped) || containsMapped(result);
				default: false;
			};
		function willMap(type:IrType):Bool
			return switch type {
				case Enum(name): selectedShapes.exists(name);
				case Array(_), Iterator(_): false;
				case Function(arguments, result):
					if (willMap(result))
						true;
					else {
						var found = false;
						for (argument in arguments)
							if (willMap(argument)) {
								found = true;
								break;
							}
						found;
					}
				case Nullable(inner): willMap(inner);
				default: false;
			};
		function mapped(type:IrType):IrType
			return switch type {
				case Enum(name):
					var shape = selectedShapes.get(name);
					shape == null ? type : Obj(shape.valueObject.name);
				case Array(_), Iterator(_): type;
				case Function(arguments, result):
					willMap(type) ? Function([for (argument in arguments) mapped(argument)], mapped(result)) : type;
				case Nullable(inner):
					willMap(inner) ? Nullable(mapped(inner)) : type;
				default: type;
			};
		var result = new IrProgram(program.entryPoint);
		var enumsChanged = false;
		for (entry in program.enums)
			if (entry.inlineStorage != selectedStorage.get(entry.name)) {
				enumsChanged = true;
				break;
			}
		result.enums = !enumsChanged ? program.enums : [for (entry in program.enums) {
			var nextStorage = selectedStorage.get(entry.name);
			entry.inlineStorage == nextStorage ? entry : {
				name: entry.name,
				cases: entry.cases,
				isRecursive: entry.isRecursive,
				inlineStorage: nextStorage
			};
		}];
		result.natives = program.natives.copy();
		result.cNatives = program.cNatives;
		result.keepFacts(program);
		var rewrittenInterfaces:Null<Array<IrInterface>> = null;
		for (index in 0...program.interfaces.length) {
			var entry = program.interfaces[index], changed = false;
			for (method in entry.methods) {
				if (willMap(method.result)) {
					changed = true;
					break;
				}
				for (argument in method.arguments)
					if (willMap(argument)) {
						changed = true;
						break;
					}
				if (changed)
					break;
			}
			if (changed) {
				if (rewrittenInterfaces == null)
					rewrittenInterfaces = program.interfaces.slice(0, index);
				rewrittenInterfaces.push({
					name: entry.name,
					bases: entry.bases,
					methods: [for (method in entry.methods)
						{
							name: method.name,
							arguments: [for (argument in method.arguments) mapped(argument)],
							result: mapped(method.result)
						}]
				});
			} else if (rewrittenInterfaces != null)
				rewrittenInterfaces.push(entry);
		}
		result.interfaces = rewrittenInterfaces == null ? program.interfaces : rewrittenInterfaces;
		var rewrittenStatics:Null<Array<IrStaticField>> = null;
		for (index in 0...program.staticFields.length) {
			var field = program.staticFields[index];
			switch IrTypeTools.valueType(field.type) {
				case Enum(name) if (planner.shape(name) != null):
					if (rewrittenStatics == null)
						rewrittenStatics = program.staticFields.slice(0, index);
					for (leaf in storage(name).valueObject.fields)
						rewrittenStatics.push({
							name: globalLeaf(field.name, leaf.name),
							type: IrValueLaneReference.isCarrier(leaf.type) ? Dyn : leaf.type
						});
				default:
					var valueType = IrTypeTools.valueType(field.type);
					if (IrTypeTools.declaresWidth(field.type) || willMap(valueType)) {
						if (rewrittenStatics == null)
							rewrittenStatics = program.staticFields.slice(0, index);
						rewrittenStatics.push({name: field.name, type: mapped(valueType)});
					} else if (rewrittenStatics != null)
						rewrittenStatics.push(field);
			}
		}
		result.staticFields = rewrittenStatics == null ? program.staticFields : rewrittenStatics;
		var rewrittenObjects:Null<Array<IrObject>> = null;
		for (index in 0...program.objects.length) {
			var object = program.objects[index], fields = object.fields, changed = false;
			for (field in fields)
				if (willMap(field.type)) {
					changed = true;
					break;
				}
			if (changed) {
				if (rewrittenObjects == null)
					rewrittenObjects = program.objects.slice(0, index);
				rewrittenObjects.push({name: object.name,
					isValue: object.isValue,
					nativeLayout: object.nativeLayout,
					base: object.base,
					interfaces: object.interfaces,
					methods: object.methods,
					fields: [for (field in fields) {
						!willMap(field.type) ? field : {
							name: field.name,
							type: mapped(field.type),
							nativeLayout: field.nativeLayout
						};
					}]});
			} else if (rewrittenObjects != null)
				rewrittenObjects.push(object);
		}
		var generatedObjects = planner.generatedObjects();
		result.objects = rewrittenObjects == null
			? (generatedObjects.length == 0 ? program.objects : program.objects.concat(generatedObjects))
			: (generatedObjects.length == 0 ? rewrittenObjects : rewrittenObjects.concat(generatedObjects));
		IrProgramIndex.of(result).adopt(program.index);
		var table = IrObjectTable.of(IrProgramIndex.of(result).objectsByName());
		// The helper `name` for `enumName`'s `constructor` and `field`; negative ones name the null value and tag reads (`lower`).
		function helper(name:String, enumName:String, constructor:Int, field:Int):IrFunction {
			var shape = storage(enumName),
				access = new IrInlineEnumCaseAccess(shape, table),
				b = new IrBuilder();
			var value:IrValue;
			if (constructor == -2)
				value = access.nullValue(b);
			else if (field == -1)
				value = access.construct(b, constructor, [
					for (index in 0...shape.cases[constructor].parameters.length)
						b.argument('p$index', shape.cases[constructor].parameters[index])
				]);
			else {
				var input = b.argument('value', Obj(shape.valueObject.name));
				if (field == -3)
					value = b.equal(b.fieldGet(input, "tag", I32), b.constInt(0));
				else if (field == -2) {
					var tag = b.fieldGet(input, 'tag', I32),
						missing = b.createBlock(),
						present = b.createBlock();
					b.branch(b.equal(tag, b.constInt(0)), missing, present);
					b.select(missing);
					b.throwValue(b.toDyn(b.constString('Null access')));
					b.select(present);
					value = b.sub(tag, b.constInt(1));
				} else
					value = access.field(b, input, constructor, field);
			}
			b.returnValue(value);
			return b.finish(name, value.type, Provider(TypeKey.of(Enum(enumName)),
				ProviderOperations.detailed(ProviderOperation.InlineEnumHelper, name)));
		}
		var pass:Null<IrInlineEnumLoweringPass> = null;
		var lowering = new IrInlineEnumLowering(planner, selectedShapes, eligibility,
			(name, enumName, constructor, field, reader) -> {
				var current = pass;
				if (current != null)
					current.ask(name, enumName, constructor, field, reader);
				return name;
			},
				helper,
				[for (object in result.objects) if (object.isValue) object.name => true],
				[for (entry in result.interfaces) entry.name => true], mapped, containsMapped);
		if (scratch != null) {
			lowering.structures = new compiler.ir.passes.objects.IrStructureDemotion(scratch);
			lowering.structureStorage = (shape,
				field) -> compiler.ir.passes.objects.IrStructureDemotion.storageCode(false,
				compiler.ir.passes.nullability.IrNullableScalarFlow.splitScalar(objectsByName, shape, field));
		}
		// What the lowering of a function and the helpers read of the program besides the enums a function names: the selected
		// enums' declarations and storage, the value objects and the interfaces.
		function layout():String {
			var parts:Array<String> = [];
			for (entry in program.enums)
				if (eligibility.allowed.exists(entry.name)) {
					var shape = storage(entry.name);
					parts.push('enum ${entry.name} ${shape.valueObject.name}');
					for (item in entry.cases)
						parts.push('case ${item.name} '
							+ [for (param in item.params) IrTypeIdentity.text(param)].join(","));
					for (item in shape.cases)
						parts.push('lanes ' + [for (param in item.parameters) IrTypeIdentity.text(param)].join(","));
				}
			parts.push(compiler.ir.passes.values.IrInlineValueLayout.valueDeclarations(result.objects));
			for (entry in result.interfaces)
				parts.push('interface ${entry.name}');
			return parts.join("\n");
		}
		var lowered = new IrInlineEnumLoweringPass(lowering, builder, stageMemos, layout, helper,
			eligibility.keptFromMemo);
		pass = lowered;
		result.functions = IrFunctionStages.run(IrInlineEnumLoweringPass.STAGE, lowered, program.functions, stageMemos,
			builder);
		var made = lowered.helpers();
		// The functions lowered here call their typed dispatchers already (`lower`); the others did before.
		var dispatched = result.functions.length;
		if (made.length > 0) {
			if (result.functions == program.functions)
				result.functions = result.functions.copy();
			for (fn in made)
				result.functions.push(fn);
		}
		IrTypedDispatch.generate(result.functions, IrProgramIndex.of(result), IrTypedDispatch.AT_LOWERING,
			stageMemos, null, createdClasses, interfaceBoxes);
		var extraStart = dispatched + made.length;
		var hadTypedDispatchAtLowering = result.functions.length > extraStart;
		if (hadTypedDispatchAtLowering)
			made = made.concat(result.functions.slice(extraStart));
		// Lane-array reflection bridges use the logical enum adapter even when this source has no escape.
		var escapes = IrInlineEnumEscapes.functions(result.enums, table, planner, lowered.derive);
		if (escapes.length > 0) {
			if (result.functions == program.functions)
				result.functions = result.functions.copy();
			for (fn in escapes)
				result.functions.push(fn);
		}
		// The word access natives the functions call: the lowered functions' as their rewrite asked for them, the rest read here.
		for (fn in made.concat(escapes))
			for (name in lowered.nativesOf(fn))
				lowered.called.set(name, true);
		var existing = [for (native in result.natives) native.name => true];
		for (native in IrInlineEnumWordAccess.natives())
			if (lowered.called.exists(native.name) && !existing.exists(native.name))
				result.natives.push(native);
		var resultIndex = IrProgramIndex.of(result);
		if (canCache && stageMemos != null && cacheEnumsIn != null && cacheObjectsIn != null
			&& cacheInterfacesIn != null && cacheStaticsIn != null && cacheNativesIn != null
			&& cacheCNativesIn != null && cacheCanonical != null && cacheFunctionsIn != null) {
			var derivedQueries = stageMemos.sharedStage("ir-derived", true),
				derivedKind = derivedQueries.functions,
				derivedSlots:Array<Int> = [];
			for (fn in lowered.helpers()) {
				var slot = derivedKind.slotOf(derivedQueries.sharedKey(IrInlineEnumLoweringPass.STAGE,
					fn.symbol.functionKey()));
				if (slot >= 0)
					derivedSlots.push(slot);
			}
			for (fn in escapes) {
				var slot = derivedKind.slotOf(derivedQueries.sharedKey(IrInlineEnumLoweringPass.STAGE,
					fn.symbol.functionKey()));
				if (slot >= 0)
					derivedSlots.push(slot);
			}
			var typedCache = stageMemos.typedDispatchCaches.get(IrTypedDispatch.AT_LOWERING.name),
				sensitiveTypedNames:Map<String, Bool> = [];
			if (typedCache != null) {
				for (slot in typedCache.derivedSlots)
					derivedSlots.push(slot);
				for (name in typedCache.sensitiveNames.keys())
					sensitiveTypedNames.set(name, true);
			}
			resultIndex.objectsByName();
			resultIndex.interfacesByName();
			resultIndex.enumsByName();
			stageMemos.inlineEnumLoweringCache = {
				rollbacks: stageMemos.database.rollbacks,
				entryPoint: program.entryPoint,
				target: target,
				hasScratch: scratch != null,
				enumsIn: cacheEnumsIn,
				objectsIn: cacheObjectsIn,
				interfacesIn: cacheInterfacesIn,
				staticsIn: cacheStaticsIn,
				nativesIn: cacheNativesIn,
				cNativesIn: cacheCNativesIn,
				canonicalObjects: cacheCanonical,
				reflectableObjects: cacheReflectable,
				usedReflection: usedReflection,
				createdClasses: createdClasses == null ? null : createdClasses.copy(),
				interfaceBoxes: interfaceBoxes == null ? null : interfaceBoxes.copy(),
				functionsIn: cacheFunctionsIn,
				allowedNames: eligibility.allowed.copy(),
				sensitiveTypedNames: sensitiveTypedNames,
				calledWordNatives: lowered.called.copy(),
				enumsOut: result.enums,
				objectsOut: result.objects,
				interfacesOut: result.interfaces,
				staticsOut: result.staticFields,
				nativesOut: result.natives.copy(),
				functionsOut: result.functions.copy(),
				derivedSlots: derivedSlots,
				hasTypedDispatchAtLowering: hadTypedDispatchAtLowering || typedCache != null,
				outputIndex: resultIndex
			};
		}
		return result;
	}

	static function typeContainsSelectedEnum(type:IrType, allowed:Map<String, Bool>):Bool
		return switch type {
			case Enum(name): allowed.exists(name);
			case Array(inner), Iterator(inner), Nullable(inner): typeContainsSelectedEnum(inner, allowed);
			case Function(arguments, result):
				var found = typeContainsSelectedEnum(result, allowed);
				if (!found)
					for (argument in arguments)
						if (typeContainsSelectedEnum(argument, allowed)) {
							found = true;
							break;
						}
				found;
			default: false;
		};

	static function bodyMentionsAnySelected(body:IrBody, allowed:Map<String, Bool>, cache:Map<Int, Bool>):Bool {
		if (Maps.isEmpty(allowed))
			return false;
		inline function idMentions(id:Int):Bool {
			var found = false;
			if (id >= 0) {
				var known = cache.get(id);
				if (known != null)
					found = known;
				else {
					found = typeContainsSelectedEnum(IrTypeIds.type(id), allowed);
					cache.set(id, found);
				}
			}
			return found;
		}
		if (idMentions(body.result))
			return true;
		for (index in 0...body.argumentCount())
			if (idMentions(body.valueTypeId(body.argument(index))))
				return true;
		for (index in 0...body.bindingCount())
			if (idMentions(body.valueTypeId(body.bindingValue(index))))
				return true;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists() && idMentions(body.valueTypeId(out)))
					return true;
				for (index in 0...body.operandCount(row))
					if (idMentions(body.valueTypeId(body.operand(row, index))))
						return true;
				if (body.opcode(row) == IrOpcode.TypeValue && idMentions(body.aux(row)))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	static function sameWordNativeCalls(left:IrBody, right:IrBody):Bool {
		var leftCalls:Null<Array<String>> = null, rightCalls:Null<Array<String>> = null;
		inline function collect(body:IrBody, out:Null<Array<String>>):Null<Array<String>> {
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.Call) {
						var name = body.symbol(row).name;
						if (IrInlineEnumLoweringPass.isWordNative(name)) {
							if (out == null)
								out = [name];
							else if (out.indexOf(name) < 0)
								out.push(name);
						}
					}
					row = body.nextRow(row);
				}
			}
			return out;
		}
		leftCalls = collect(left, leftCalls);
		rightCalls = collect(right, rightCalls);
		if (leftCalls == null && rightCalls == null)
			return true;
		if (leftCalls == null || rightCalls == null)
			return false;
		if (leftCalls.length != rightCalls.length)
			return false;
		for (name in leftCalls)
			if (rightCalls.indexOf(name) < 0)
				return false;
		return true;
	}

	static function sameTypedDispatchRequests(left:IrFunction, right:IrFunction):Bool {
		var leftReqs = IrTypedDispatch.readRequests(left), rightReqs = IrTypedDispatch.readRequests(right);
		if (leftReqs.length != rightReqs.length)
			return false;
		for (index in 0...leftReqs.length)
			if (IrTypedDispatch.requestText(leftReqs[index]) != IrTypedDispatch.requestText(rightReqs[index]))
				return false;
		return true;
	}

	/**
	 * Returns the dirty function indices when every changed function is passthrough-equivalent for inline enum
	 * lowering (same declaration, same escape uses, mentions no selected enum, same word-native calls and same
	 * `AT_LOWERING` typed dispatch requests), or null otherwise.
	 */
	static function findPassthroughDirty(functions:Array<IrFunction>, prevFunctions:Array<IrFunction>,
			allowed:Map<String, Bool>, sensitiveTypedNames:Map<String, Bool>):Null<Array<Int>> {
		var dirty:Array<Int> = [],
			typeCache:Null<Map<Int, Bool>> = null,
			usesScratch:Null<IrInlineEnumUsesScratch> = null;
		for (index in 0...functions.length) {
			var fn = functions[index], prev = prevFunctions[index];
			if (fn == prev)
				continue;
			if (dirty.length >= 64)
				return null;
			if (fn.symbol.functionKey() != prev.symbol.functionKey()
				|| !IrWalkTables.sameDeclaration(fn, prev)
				|| sensitiveTypedNames.exists(fn.name))
				return null;
			if (usesScratch == null)
				usesScratch = new IrInlineEnumUsesScratch();
			var fnBody = fn.encodedBody(), prevBody = prev.encodedBody();
			if (!IrInlineEnumUses.same(IrInlineEnumUses.read(fnBody, usesScratch),
				IrInlineEnumUses.read(prevBody, usesScratch)))
				return null;
			if (!Maps.isEmpty(allowed)) {
				if (typeCache == null)
					typeCache = [];
				if (bodyMentionsAnySelected(fnBody, allowed, typeCache)
					|| bodyMentionsAnySelected(prevBody, allowed, typeCache))
					return null;
			}
			if (!sameWordNativeCalls(fnBody, prevBody) || !sameTypedDispatchRequests(fn, prev))
				return null;
			dirty.push(index);
		}
		return dirty;
	}

	static function globalLeaf(name:String, field:String):String
		return "$inline-enum-global:" + name.length + ":" + name + ":" + field;

	/** Pre-populates type and straight-helper caches so parallel cold workers only read them. */
	public function prepareParallel():Void {
		var total = IrTypeIds.given();
		mentions.resize(total);
		mappedIds.resize(total);
		for (id in 0...total) {
			var has = containsMapped(IrTypeIds.type(id));
			mentions[id] = has ? 1 : 0;
			mappedIds[id] = has ? IrTypeIds.id(mapped(IrTypeIds.type(id))) : id;
		}
		for (enumName => shape in selectedShapes) {
			straightBody(IrInlineEnumCaseAccess.HELPER_PREFIX + 'null:$enumName', enumName, -2, -1);
			straightBody(IrInlineEnumCaseAccess.HELPER_PREFIX + 'index:$enumName', enumName, -1, -2);
			straightBody(IrInlineEnumCaseAccess.HELPER_PREFIX + "is-null:" + enumName, enumName, -1, -3);
			for (constructor in 0...shape.cases.length) {
				straightBody(IrInlineEnumCaseAccess.HELPER_PREFIX + 'construct:$enumName:$constructor', enumName,
					constructor, -1);
				for (field in 0...shape.cases[constructor].parameters.length)
					straightBody(IrInlineEnumCaseAccess.HELPER_PREFIX + 'field:$enumName:$constructor:$field', enumName,
						constructor, field);
			}
		}
		frozenCaches = true;
	}

	/** `fn` (whose body is `body`) lowered: itself when no position of it mentions a selected enum. */
	public function lower(fn:IrFunction, body:IrBody, builder:Null<IrBodyBuilder>,
			?reader:IrFactReader):IrFunction {
		if (!mentionsSelected(body))
			return fn;
		var structures = this.structures;
		if (structures != null) {
			var demoted = structures.demote(fn,
				(body, row) -> mentionsId(IrTypeIds.id(compiler.ir.passes.objects.IrStructureDemotion.accessedType(body,
				row))), structureStorage, builder != null);
			if (demoted != fn) {
				fn = demoted;
				body = demoted.encodedBody();
			}
		}
		var edited = body.forEditing(builder);
		rewrite(edited, reader);
		return IrFunction.ofOwnedBody(edited);
	}

	function mentionsId(id:Int):Bool {
		if (id < mentions.length && mentions[id] >= 0)
			return mentions[id] == 1;
		if (frozenCaches)
			return containsMapped(IrTypeIds.type(id));
		if (id >= mentions.length) {
			var from = mentions.length;
			mentions.resize(id + 1);
			for (index in from...id + 1)
				mentions[index] = -1;
		}
		mentions[id] = containsMapped(IrTypeIds.type(id)) ? 1 : 0;
		return mentions[id] == 1;
	}

	inline function mentionsValue(body:IrBody, value:IrValueId):Bool
		return mentionsId(body.valueTypeId(value));

	function mappedId(id:Int):Int {
		if (id < mappedIds.length && mappedIds[id] >= 0)
			return mappedIds[id];
		if (frozenCaches)
			return mentionsId(id) ? IrTypeIds.id(mapped(IrTypeIds.type(id))) : id;
		if (id >= mappedIds.length) {
			var from = mappedIds.length;
			mappedIds.resize(id + 1);
			for (index in from...id + 1)
				mappedIds[index] = -1;
		}
		mappedIds[id] = mentionsId(id) ? IrTypeIds.id(mapped(IrTypeIds.type(id))) : id;
		return mappedIds[id];
	}

	/** Whether a position the function names holds a type with a selected enum: its arguments, result, bindings, rows and descriptors. */
	function mentionsSelected(body:IrBody):Bool {
		if (mentionsId(body.result))
			return true;
		for (index in 0...body.argumentCount())
			if (mentionsValue(body, body.argument(index)))
				return true;
		for (index in 0...body.bindingCount())
			if (mentionsValue(body, body.bindingValue(index)))
				return true;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var out = body.output(row);
				if (out.exists() && mentionsValue(body, out))
					return true;
				for (index in 0...body.operandCount(row))
					if (mentionsValue(body, body.operand(row, index)))
						return true;
				if (body.opcode(row) == IrOpcode.TypeValue && mentionsId(body.aux(row)))
					return true;
				row = body.nextRow(row);
			}
		}
		return false;
	}

	function storage(name:String):compiler.ir.passes.enums.IrInlineEnumLayout.IrInlineEnumShape {
		var shape = selectedShapes.get(name);
		if (shape == null)
			throw new InternalError('Missing selected inline enum storage "$name"');
		return shape;
	}

	/**
	 * The body of the helper `name` when a call of it can take its rows (`rewrite`'s `useHelper`): one block that ends in the
	 * return of a value, whose rows' auxiliary fields hold no pool entry. Null for any other.
	 */
	function straightBody(name:String, enumName:String, constructor:Int, field:Int):Null<IrBody> {
		if (straight.exists(name))
			return straight.get(name);
		var body = make(name, enumName, constructor, field).encodedBody(), found:Null<IrBody> = body;
		if (body.blockCount() != 1)
			found = null;
		else {
			var row = body.firstRow(0);
			while (row >= 0) {
				var opcode = body.opcode(row), last = body.nextRow(row) < 0;
				switch opcode.aux() {
					case Plain, TypeId, SymbolId, SymbolFlag:
					default: found = null;
				}
				if ((opcode == IrOpcode.Return) != last || last && body.operandCount(row) != 1)
					found = null;
				row = body.nextRow(row);
			}
		}
		if (!frozenCaches)
			straight.set(name, found);
		return found;
	}

	/** Whether the enum `name` is lowered to a value packet. */
	/** The text of what the eligibility let the closures of the function `name` carry. */
	public function callablePrint(name:String):String {
		var callable = eligibility.callableDescriptors.get(name);
		if (callable == null)
			return "";
		var values = [for (value in callable.keys()) value];
		values.sort((a, b) -> a - b);
		return values.join(",");
	}

	public function isSelected(name:String):Bool
		return selectedShapes.exists(name);

	inline function selected(type:IrType):Null<String>
		return switch type {
			case Enum(name) if (selectedShapes.exists(name)): name;
			default: null;
		};

	/**
	 * Lowers `body` in place. The rows are read with their types as they were, which change last.
	 */
	function rewrite(body:IrBody, reader:Null<IrFactReader>):Void {
		var limit = body.valueLimit(), name = body.name;
		var nulls:Map<Int, Bool> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.ConstNull)
					nulls.set(body.output(row), true);
				row = body.nextRow(row);
			}
		}
		inline function fresh(type:IrType):IrValueId
			return body.newValue("$enum-value-load", body.typeId(type));
		function link(block:Int, before:Int, opcode:IrOpcode, output:IrValueId, aux:Int, provenance:IrPosition):Int {
			var row = body.endRow(opcode, output, aux, provenance);
			body.linkBefore(block, before, row);
			return row;
		}
		function symbol(name:String):Int
			return IrSymbol.of(name).id;
		var none = IrValueId.of(-1);
		// The row `row`, whose operands are the arguments of the helper `name`, becomes the helper's rows when it has them in one
		// block (`straightBody`): a construction or a read is a few rows, not a function every later stage keeps. Else a call of it.
		function useHelper(block:Int, row:Int, helperName:String, enumName:String, constructor:Int, field:Int):Void {
			var source = straightBody(helperName, enumName, constructor, field);
			if (source == null) {
				body.setOperation(row, IrOpcode.Call, symbol(helper(helperName, enumName, constructor, field, reader)));
				return;
			}
			var where = body.position(row), values = [for (_ in 0...source.valueLimit()) -1];
			for (index in 0...source.argumentCount())
				values[source.argument(index)] = body.operand(row, index);
			var item = source.firstRow(0);
			while (item >= 0) {
				if (source.opcode(item) == IrOpcode.Return) {
					body.alias(body.output(row), IrValueId.of(values[source.operand(item, 0)]));
					break;
				}
				var output = source.output(item), made = none;
				if (output.exists()) {
					made = body.newValue(source.valueName(output), source.valueTypeId(output));
					values[output] = made;
				}
				body.beginRow();
				for (index in 0...source.operandCount(item))
					body.pushOperand(IrValueId.of(values[source.operand(item, index)]));
				link(block, row, source.opcode(item), made, source.aux(item), where);
				item = source.nextRow(item);
			}
			body.removeRow(block, row);
		}
		// A copy of a value packet read from `raw` into `output`, before `before`; each row reading `raw` is listed in `reads`,
		// followed by `raw`.
		function copyLoad(block:Int, before:Int, output:IrValueId, raw:IrValueId, enumName:String,
				provenance:IrPosition, ?reads:Array<Int>):Void {
			var shape = storage(enumName), origin = provenance.asGenerated(IrGenerator.ValueCopyReason);
			body.beginRow();
			link(block, before, IrOpcode.ValueInit, output, 0, origin);
			for (field in shape.valueObject.fields) {
				var leaf = fresh(IrTypeTools.valueType(field.type));
				body.beginRow();
				body.pushOperand(raw);
				var read = link(block, before, IrOpcode.FieldGet, leaf, symbol(field.name), origin);
				if (reads != null) {
					reads.push(read);
					reads.push(raw);
				}
				body.beginRow();
				body.pushOperand(output);
				body.pushOperand(leaf);
				link(block, before, IrOpcode.FieldSet, none, symbol(field.name), origin);
			}
		}
		// Mirror the frontend's existing struct parameter copies after making enum parameters physical values: every read of
		// such an argument reads its copy, made at the start of the first block.
		var start = body.blockCount() > 0 ? body.firstRow(0) : -1, argumentReads:Null<Array<Int>> = null;
		for (index in 0...body.argumentCount()) {
			var argument = body.argument(index), enumName = selected(body.valueType(argument));
			if (enumName == null)
				continue;
			if (argumentReads == null)
				argumentReads = [];
			var copied = fresh(mapped(body.valueType(argument)));
			body.alias(argument, copied);
			copyLoad(0, start, copied, argument, enumName, IrPosition.generated(IrGenerator.ValueCopyReason),
				argumentReads);
		}
		var callable = eligibility.callableDescriptors.get(name);
		for (block in 0...body.blockCount()) {
			var row = block == 0 ? start : body.firstRow(block);
			while (row >= 0) {
				var following = body.nextRow(row), opcode = body.opcode(row), out = body.output(row);
				switch opcode {
					case IrOpcode.FieldGet:
						var enumName = selected(body.valueType(out));
						if (enumName != null) {
							var raw = fresh(mapped(body.valueType(out)));
							body.beginRow();
							body.pushOperand(body.operand(row, 0));
							link(block, row, IrOpcode.FieldGet, raw, body.aux(row), body.position(row));
							copyLoad(block, row, out, raw, enumName, body.position(row));
							body.removeRow(block, row);
						}
					case IrOpcode.GlobalGet:
						var enumName = selected(body.valueType(out));
						if (enumName != null) {
							var global = body.symbol(row).name,
								origin = body.position(row).asGenerated(IrGenerator.ValueCopyReason);
							body.beginRow();
							link(block, row, IrOpcode.ValueInit, out, 0, origin);
							for (field in storage(enumName).valueObject.fields) {
								var leaf = fresh(IrTypeTools.valueType(field.type));
								if (IrValueLaneReference.isCarrier(IrTypeTools.valueType(field.type))) {
									var raw = fresh(Dyn);
									body.beginRow();
									link(block, row, IrOpcode.GlobalGet, raw, symbol(globalLeaf(global, field.name)),
										origin);
									body.beginRow();
									body.pushOperand(raw);
									link(block, row, IrOpcode.Call, leaf, symbol(IrValueLaneReference.PACK), origin);
								} else {
									body.beginRow();
									link(block, row, IrOpcode.GlobalGet, leaf, symbol(globalLeaf(global, field.name)),
										origin);
								}
								body.beginRow();
								body.pushOperand(out);
								body.pushOperand(leaf);
								link(block, row, IrOpcode.FieldSet, none, symbol(field.name), origin);
							}
							body.removeRow(block, row);
						}
					case IrOpcode.GlobalSet:
						var value = body.operand(row, 0), enumName = selected(body.valueType(value));
						if (enumName != null) {
							var global = body.symbol(row).name,
								provenance = body.position(row),
								leaves:Array<Int> = [];
							for (field in storage(enumName).valueObject.fields) {
								var leaf = fresh(IrTypeTools.valueType(field.type));
								body.beginRow();
								body.pushOperand(value);
								link(block, row, IrOpcode.FieldGet, leaf, symbol(field.name), provenance);
								if (IrValueLaneReference.isCarrier(IrTypeTools.valueType(field.type))) {
									var raw = fresh(Dyn);
									body.beginRow();
									body.pushOperand(leaf);
									link(block, row, IrOpcode.Call, raw, symbol(IrValueLaneReference.UNPACK),
										provenance);
									leaf = raw;
								}
								leaves.push(symbol(globalLeaf(global, field.name)));
								leaves.push(leaf);
							}
							// Snapshot every leaf before publishing any part of the assignment.
							var index = 0;
							while (index < leaves.length) {
								body.beginRow();
								body.pushOperand(IrValueId.of(leaves[index + 1]));
								link(block, row, IrOpcode.GlobalSet, none, leaves[index], provenance);
								index += 2;
							}
							body.removeRow(block, row);
						}
					case IrOpcode.MakeEnum:
						var enumName = body.symbol(row).name, constructor = body.auxInt(row, 1);
						if (selectedShapes.exists(enumName))
							useHelper(block, row,
								IrInlineEnumCaseAccess.HELPER_PREFIX + 'construct:$enumName:$constructor',
								enumName, constructor, -1);
					case IrOpcode.ConstNull:
						var enumName = selected(body.valueType(out));
						if (enumName != null)
							useHelper(block, row, IrInlineEnumCaseAccess.HELPER_PREFIX + 'null:$enumName', enumName, -2,
								-1);
					case IrOpcode.EnumField:
						var enumName = selected(body.valueType(body.operand(row, 0)));
						if (enumName != null) {
							var constructor = body.auxInt(row, 0), field = body.auxInt(row, 1);
							useHelper(block, row,
								IrInlineEnumCaseAccess.HELPER_PREFIX + 'field:$enumName:$constructor:$field',
								enumName, constructor, field);
						}
					case IrOpcode.EnumIndex:
						var enumName = selected(body.valueType(body.operand(row, 0)));
						if (enumName != null)
							useHelper(block, row, IrInlineEnumCaseAccess.HELPER_PREFIX + 'index:$enumName', enumName,
								-1,
								-2);
					case IrOpcode.Equal
						if (nulls.exists(body.operand(row, 0)) || nulls.exists(body.operand(row, 1))):
						var operand = nulls.exists(body.operand(row, 0)) ? body.operand(row, 1) : body.operand(row, 0),
							enumName = selected(body.valueType(operand));
						if (enumName != null) {
							// The test of the one operand that is not the null literal, as a call of the helper's form.
							body.beginRow();
							body.pushOperand(operand);
							var test = link(block, row, IrOpcode.Equal, out, 0, body.position(row));
							body.removeRow(block, row);
							useHelper(block, test, IrInlineEnumCaseAccess.HELPER_PREFIX + "is-null:" + enumName,
								enumName,
								-1, -3);
						}
					case IrOpcode.ToDyn, IrOpcode.SafeCast, IrOpcode.Equal:
						checkEscape(body, row);
					case IrOpcode.TypeValue:
						if (callable != null && callable.exists(out))
							body.setAux(row, mappedId(body.aux(row)));
					case IrOpcode.Throw:
						if (mentionsValue(body, body.operand(row, 0)))
							throw new InternalError('Unsupported inline enum throw passed eligibility');
					default:
				}
				row = following;
			}
		}
		// The arguments' copies read the arguments themselves.
		body.sweepAliases();
		if (argumentReads != null) {
			var index = 0;
			while (index < argumentReads.length) {
				body.setOperand(argumentReads[index], 0, IrValueId.of(argumentReads[index + 1]));
				index += 2;
			}
		}
		for (value in 0...limit) {
			var id = body.valueTypeId(IrValueId.of(value));
			if (id >= 0 && mappedId(id) != id)
				body.setValueType(IrValueId.of(value), mappedId(id));
		}
		if (mappedId(body.result) != body.result)
			body.setResult(mappedId(body.result));
		IrTypedDispatch.rewriteBodyValueCalls(body, type -> switch type {
			case Obj(name): values.exists(name);
			default: false;
		}, name -> contracts.exists(name), true);
	}

	/** The Dynamic and checked boundaries eligibility let through, which never carry a selected enum unadapted. */
	function checkEscape(body:IrBody, row:Int):Void {
		if (body.opcode(row) == IrOpcode.SafeCast
			&& IrInlineEnumEligibility.IrInlineEnumUses.foreignMethodCast(body, row))
			return;
		var opcode = body.opcode(row),
			value = body.valueType(body.operand(row, 0)),
			out = body.valueType(body.output(row));
		inline function container(type:IrType):Bool
			return switch type {
				case Array(_), Iterator(_): true;
				default: false;
			};
		inline function isDyn(type:IrType):Bool
			return switch type {
				case Dyn: true;
				default: false;
			};
		if (opcode == IrOpcode.ToDyn && selected(value) != null)
			throw new InternalError("Eligible enum unexpectedly escapes to Dynamic");
		if (opcode == IrOpcode.SafeCast && selected(out) != null)
			throw new InternalError("Eligible enum unexpectedly enters from Dynamic");
		// Container casts keep their logical descriptor; the shared array pass installs lane storage. The container header is the
		// reference escape; do not box its elements.
		if ((opcode == IrOpcode.SafeCast && container(out)) || (opcode == IrOpcode.ToDyn && container(value)))
			return;
		if (opcode == IrOpcode.Equal)
			switch value {
				case Function(_, _):
					return;
				default:
			}
		// Scalar closure lowering boxes enum arguments only in this Dynamic boundary adapter; the paired closure adapter restores
		// the physical enum packet after its logical signature check.
		if ((opcode == IrOpcode.ToDyn && eligibility.supportsCallableEscape(value))
			|| (opcode == IrOpcode.SafeCast && isDyn(value) && eligibility.supportsCallableEscape(out)))
			return;
		if (containsMapped(value) || containsMapped(out))
			throw new InternalError('Unsupported inline enum escape passed eligibility: row $row of ${body.name}');
	}
}

/**
 * The lowering of each function (`IrInlineEnumLowering.lower`), per function (`IrFunctionPass`). The rewrite reads, for each enum
 * its types name, whether it is lowered (`SELECTED`); one that names a lowered enum also reads the print of what a lowering reads
 * of the program (`LAYOUT`: the selected enums' declarations and storage, the value objects, the interfaces) and of what the
 * eligibility let its closures carry (`CALLABLE`). It asks for the enum helpers it calls, by name, and for the word access natives
 * the function it hands on calls (by their place in `IrInlineEnumWordAccess.natives`, with no name). The helpers and the escape
 * adapters are derived (`IrFunctionStages.derived`), reading `LAYOUT`.
 */
@:nullSafety(Strict)
class IrInlineEnumLoweringPass extends IrFunctionPass {
	public static inline final STAGE = "inline-enum-lowering";

	static inline final SELECTED = 0;

	static inline final LAYOUT = 1;

	static inline final CALLABLE = 2;

	/** A helper request's kind is its constructor and its field, each plus 3, in this many bits and the rest. */
	static inline final CONSTRUCTOR_BITS = 15;

	final lowering:IrInlineEnumLowering;
	final builder:Null<IrBodyBuilder>;
	final stageMemos:Null<IrStageMemos>;
	final layout:() -> String;
	final helper:(name:String, enumName:String, constructor:Int, field:Int) -> IrFunction;
	final eligibilityKept:Bool;
	var cachedLayoutPrint:Null<String> = null;
	var cachedLayoutFactId:Int = 0;

	/** By name, the helpers asked for: the enum, the constructor and the field. */
	final wanted:Map<String, {enumName:String, constructor:Int, field:Int}> = [];
	final natives:Array<String> = WORD_NATIVE_NAMES;

	@:processWide("names of a fixed list, only ever read")
	static final WORD_NATIVE_NAMES:Array<String> = [for (native in IrInlineEnumWordAccess.natives()) native.name];

	/** Whether `name` is one of the word access natives inserted by inline enum lowering. */
	public static inline function isWordNative(name:String):Bool
		return WORD_NATIVE_NAMES.indexOf(name) >= 0;

	/** The word access natives a function calls (`nativesOf`), by name, kept with the store. */
	@:processWide("a contribution's declaration, only ever read")
	public static final WORD_NATIVES =
		new compiler.ir.reuse.IrStageMemos.IrContributionKey<haxe.ds.ReadOnlyArray<String>>("ir-word-natives",
		IrObjectTools.sameNames, (names, _, output) -> {
			output.int(names.length);
			for (name in names)
				output.text(name);
		}, (_, input) -> [for (_ in 0...input.int()) input.text()]);

	/** By type id, the enums the type names where the lowering looks, or null when not known yet. */
	final enumNames:Array<Null<Array<String>>> = [];

	/** The word access natives the functions call. */
	public final called:Map<String, Bool> = [];

	public function new(lowering:IrInlineEnumLowering, builder:Null<IrBodyBuilder>,
			stageMemos:Null<IrStageMemos>,
			@:escaping layout:() -> String,
			@:escaping helper:(name:String, enumName:String, constructor:Int, field:Int) -> IrFunction,
			eligibilityKept:Bool = false) {
		this.lowering = lowering;
		this.builder = builder;
		this.stageMemos = stageMemos;
		this.layout = layout;
		this.helper = helper;
		this.eligibilityKept = eligibilityKept;
	}

	/** The lowering asks for the helper `name` (`IrInlineEnumLowering.helper`); `constructor` and `field` are at least -3. */
	public function ask(name:String, enumName:String, constructor:Int, field:Int, reader:Null<IrFactReader>):Void {
		var kind = (constructor + 3) | (field + 3) << CONSTRUCTOR_BITS;
		if (reader == null)
			throw new InternalError('The inline enum helper $name is asked for outside a rewrite');
		reader.request(kind, Enum(enumName), name);
	}

	/** The helpers asked for, by name, derived. */
	public function helpers():Array<IrFunction> {
		var names = [for (name in wanted.keys()) name];
		names.sort(Reflect.compare);
		var made:Array<IrFunction> = [];
		for (name in names) {
			var found = wanted.get(name);
			if (found != null) {
				var wish:{enumName:String, constructor:Int, field:Int} = found;
				made.push(derive(name, () -> helper(name, wish.enumName, wish.constructor, wish.field)));
			}
		}
		return made;
	}

	/** The helper `name`, which `make` makes from the program's layout alone: derived in a session. */
	public function derive(name:String, make:() -> IrFunction):IrFunction {
		var known = stageMemos;
		return IrFunctionStages.derived(STAGE, name, this, IrFunctionStages.FROM_NAME, known,
			builder, reader -> {
				reader.read(LAYOUT, "");
				make();
			});
	}

	override public function parallel():Bool
		return true;

	override public function parallelMemoized():Bool
		return true;

	override public function readsFactValues():Bool
		return false;

	override public function prepareParallel():Void
		lowering.prepareParallel();

	override public function hasSummary():Bool
		return false;

	override public function hasPrepare():Bool
		return stageMemos == null;

	override public function usesParallelIndex():Bool
		return false;

	override public function appendsOnly():Bool
		return true;

	override public function factsUnchanged(stage:compiler.ir.reuse.IrStageMemos.IrStageQueries,
			summariesChanged:Bool, signaturesChanged:Bool):Bool {
		var print = layoutPrint();
		var sameLayout = stage.sameLayoutPrint(print);
		return eligibilityKept && sameLayout;
	}

	function layoutPrint():String {
		var known = cachedLayoutPrint;
		if (known == null)
			cachedLayoutPrint = known = layout();
		return known;
	}

	override public function summarize(fn:IrFunction):Int
		return 0;

	override public function prepare(functions:Array<IrFunction>, summaries:Array<Int>, names:IrFunctionIndex):Void {
		if (stageMemos == null)
			lowering.prepareParallel();
	}

	override public function fact(kind:Int, key:String):Int {
		if (kind == SELECTED)
			return lowering.isSelected(key) ? 1 : 0;
		var known = stageMemos;
		if (known == null)
			return 0;
		if (kind == LAYOUT) {
			if (cachedLayoutFactId == 0)
				cachedLayoutFactId = known.stageFacts.intern(layoutPrint());
			return cachedLayoutFactId;
		}
		return known.stageFacts.intern(lowering.callablePrint(key));
	}

	static function addEnums(type:IrType, names:Array<String>):Void
		switch type {
			case Enum(name):
				if (names.indexOf(name) < 0)
					names.push(name);
			case Array(inner), Iterator(inner), Nullable(inner):
				addEnums(inner, names);
			case Function(arguments, result):
				for (argument in arguments)
					addEnums(argument, names);
				addEnums(result, names);
			default:
		}

	function readEnums(id:Int, reader:IrFactReader):Void {
		if (id < 0)
			return;
		if (reader.isRecording()) {
			var names:Array<String> = [];
			addEnums(IrTypeIds.type(id), names);
			for (name in names)
				reader.read(SELECTED, name);
			return;
		}
		var names = id < enumNames.length ? enumNames[id] : null;
		if (names == null) {
			names = [];
			addEnums(IrTypeIds.type(id), names);
			while (enumNames.length <= id)
				enumNames.push(null);
			enumNames[id] = names;
		}
		for (name in names)
			reader.read(SELECTED, name);
	}

	override public function transform(fn:IrFunction, summary:Int, reader:IrFactReader):IrFunction {
		var body = fn.encodedBody();
		if (stageMemos != null) {
			readEnums(body.result, reader);
			for (value in 0...body.valueLimit())
				readEnums(body.valueTypeId(IrValueId.of(value)), reader);
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					if (body.opcode(row) == IrOpcode.TypeValue)
						readEnums(body.aux(row), reader);
					row = body.nextRow(row);
				}
			}
		}
		var result = lowering.lower(fn, body, stageMemos == null || reader.isRecording()
			? IrBodyBuilder.worker() : builder, reader);
		if (result != fn && stageMemos != null) {
			reader.read(LAYOUT, "");
			reader.read(CALLABLE, fn.name);
		}
		scanNatives(result.encodedBody(), reader);
		return result;
	}

	/** The word access natives `body` calls: asked for through `reader` when given, else noted. */
	/** The word access natives `fn` calls: in a session, kept by the function with the store (`WORD_NATIVES`). */
	public function nativesOf(fn:IrFunction):haxe.ds.ReadOnlyArray<String> {
		var session = stageMemos;
		return session == null ? nativesIn(fn) : WORD_NATIVES.of(session).made(fn, nativesIn);
	}

	static function nativesIn(fn:IrFunction):haxe.ds.ReadOnlyArray<String> {
		var body = fn.encodedBody(), found:Array<String> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var name = body.symbol(row).name;
					if (WORD_NATIVE_NAMES.indexOf(name) >= 0 && found.indexOf(name) < 0)
						found.push(name);
				}
				row = body.nextRow(row);
			}
		}
		return found;
	}

	public function scanNatives(body:IrBody, reader:Null<IrFactReader>):Void
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == IrOpcode.Call) {
					var index = natives.indexOf(body.symbol(row).name);
					if (index >= 0) {
						if (reader != null)
							reader.request(index, Void);
						else
							called.set(natives[index], true);
					}
				}
				row = body.nextRow(row);
			}
		}

	override public function request(kind:Int, type:IrType, name:Null<String>):Void {
		if (name == null) {
			called.set(natives[kind], true);
			return;
		}
		var enumName = switch type {
			case Enum(enumName): enumName;
			default: throw new InternalError('The inline enum helper $name is asked for $type');
		};
		wanted.set(name, {
			enumName: enumName,
			constructor: (kind & ((1 << CONSTRUCTOR_BITS) - 1)) - 3,
			field: (kind >> CONSTRUCTOR_BITS) - 3
		});
	}

	override public function finish(functions:Array<IrFunction>):Array<IrFunction>
		return functions;
}
