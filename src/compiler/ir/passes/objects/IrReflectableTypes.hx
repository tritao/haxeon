package compiler.ir.passes.objects;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIds;
import compiler.ir.IrTypeTools;
import compiler.ir.gen.IrMethodReferences;
import compiler.ir.passes.enums.IrArrayRuntimeNatives;
import compiler.ir.pipeline.IrFunctionIndex;

/**
 * Whole-program dynamic-escape reachability for `IrObjectReflection`.
 *
 * Determines which compiled object layouts (`IrObject`) can possibly reach `__reflect_object_*` /
 * `__reflect_*` as a `Dynamic` value at run time, so reflection dispatchers are generated only for
 * escaping layouts and their transitive reach instead of every class in the program.
 *
 * Soundness invariants:
 * 1. Direct escape roots: `ToDyn`, `SafeCast` targeting `Dyn`, `Throw`/`Rethrow`, `@:expose` and
 *    entry-point signatures, and reached non-storage native / C-native signatures.
 * 2. Conversion flow: `ToVirtual`, `Upcast`, and non-`Dyn` `SafeCast` targeting `Structure`/`Virtual`
 *    record `dst -> src` edges (unwrapping `Nullable`). On `StructureGet`/`StructureSet`, every
 *    non-exact source flowing into that `Structure(shape)` is rooted (because the fallback path
 *    reads/writes via `DynamicAccess`).
 * 3. Subtype propagation: an escaping `Obj(Base)` pulls in all subclasses of `Base`; an escaping
 *    `Virtual(I)` pulls in all sub-interfaces of `I` and all objects implementing `I` (including
 *    value-interface boxes, whose `boxedValue` payload is also pulled in).
 * 4. Transitive value reach: an escaping `Obj(A)` pulls in all declared field types across `A`'s
 *    base chain (or its `boxedValue` payload) and all method return types (`Reflect.field(a, "m")`).
 *    `Array(T)`, `Iterator(T)`, `Nullable(T)` pull in `T`; `Enum(E)`/`EnumTag(E)` pull in all case
 *    parameter types; `Function(_, res)` pulls in `res` (for `Reflect.callMethod`).
 * 5. Dynamic class instantiation: if `__type_class_create` or `__type_class_create_empty` is
 *    reached alongside `__type_resolve_class`, conservatively returns all `reflectable` objects.
 *    If reached without `__type_resolve_class`, roots every `Obj` named by `TypeValue` or
 *    `TypeDescriptor`.
 */
class IrReflectableTypes {
	/**
	 * Filters `reflectable` down to the subset of object layout names reachable from any dynamic
	 * escape root in the program, preserving `reflectable`'s order.
	 */
	public static function filter(objects:Array<IrObject>, interfaces:Array<IrInterface>,
			enums:Array<IrEnum>, functions:Array<IrFunction>, natives:Array<IrNative>,
			cNatives:Array<IrCNative>, entryPoint:String, reflectable:Array<String>,
			?reachedNatives:SymbolMap<Bool>):Array<String> {
		if (reflectable.length == 0)
			return reflectable;

		var createsClass = false;
		var resolvesClass = false;
		for (native in natives) {
			if (native.symbol != IrTypeDescriptors.CLASS_CREATE
				&& native.symbol != IrTypeDescriptors.CLASS_CREATE_EMPTY
				&& native.symbol != IrTypeDescriptors.RESOLVE_CLASS)
				continue;
			if (reachedNatives != null && !isReachedNative(reachedNatives, native.name))
				continue;
			if (native.symbol == IrTypeDescriptors.RESOLVE_CLASS)
				resolvesClass = true;
			else
				createsClass = true;
		}
		if (createsClass && resolvesClass)
			return reflectable;

		// Build declaration tables.
		var objectsById = new SymbolMap<IrObject>();
		var subclasses = new SymbolMap<Array<SymbolId>>();
		var implementers = new SymbolMap<Array<SymbolId>>();
		for (object in objects) {
			var objId = SymbolTable.intern(object.name);
			objectsById.set(objId, object);
			var base = object.base;
			if (base != null) {
				var baseId = SymbolTable.intern(base);
				var children = subclasses.get(baseId);
				if (children == null) {
					children = [];
					subclasses.set(baseId, children);
				}
				children.push(objId);
			}
			for (iface in object.interfaces) {
				var ifaceId = SymbolTable.intern(iface);
				var list = implementers.get(ifaceId);
				if (list == null) {
					list = [];
					implementers.set(ifaceId, list);
				}
				list.push(objId);
			}
		}

		var subInterfaces = new SymbolMap<Array<SymbolId>>();
		for (iface in interfaces) {
			var ifaceId = SymbolTable.intern(iface.name);
			for (base in iface.bases) {
				var baseId = SymbolTable.intern(base);
				var children = subInterfaces.get(baseId);
				if (children == null) {
					children = [];
					subInterfaces.set(baseId, children);
				}
				children.push(ifaceId);
			}
		}

		var enumsById = new SymbolMap<IrEnum>();
		for (decl in enums)
			enumsById.set(SymbolTable.intern(decl.name), decl);

		var functionsByName = new IrFunctionIndex("reflectable-types", functions);

		// Collect roots, conversion edges, structure accesses, and descriptor roots.
		var roots:Array<Int> = [];
		var flowSources:Map<Int, Array<Int>> = [];
		var structureSources:SymbolMap<Array<Int>> = new SymbolMap();
		var structureGets:Array<SymbolId> = [];
		var seenStructureGets = new SymbolMap<Bool>();

		inline function addRoot(typeId:Int):Void
			roots.push(typeId);

		inline function addRootType(type:IrType):Void
			roots.push(IrTypeIds.id(type));

		inline function addFlow(dstType:IrType, srcType:IrType):Void {
			var dst = unwrapNullable(dstType);
			var src = unwrapNullable(srcType);
			var dstId = IrTypeIds.id(dst);
			var srcId = IrTypeIds.id(src);
			if (dstId == srcId)
				return;
			var list = flowSources.get(dstId);
			if (list == null) {
				list = [];
				flowSources.set(dstId, list);
			}
			list.push(srcId);
			switch dst {
				case Structure(shape):
					var sList = structureSources.get(shape);
					if (sList == null) {
						sList = [];
						structureSources.set(shape, sList);
					}
					sList.push(srcId);
				default:
			}
		}

		// Native and C-native signatures.
		for (native in natives) {
			if (IrArrayRuntimeNatives.isStorage(native.name))
				continue;
			if (reachedNatives != null && !isReachedNative(reachedNatives, native.name))
				continue;
			for (argument in native.arguments)
				addRootType(argument);
			addRootType(native.result);
		}
		for (native in cNatives) {
			for (argument in native.arguments)
				switch argument {
					case Abstract(_):
					default: addRootType(argument);
				}
			switch native.result {
				case Abstract(_):
				default: addRootType(native.result);
			}
		}

		var dynId = IrTypeIds.id(Dyn);

		// Scan every function body.
		for (fn in functions) {
			if (fn.retention == Expose || fn.name == entryPoint) {
				for (argument in fn.arguments)
					addRootType(argument.type);
				addRootType(fn.result);
			}
			var body = fn.encodedBody();
			var hasRelevant = body.mayContain(IrOpcode.ToDyn)
				|| body.mayContain(IrOpcode.SafeCast)
				|| body.mayContain(IrOpcode.Throw)
				|| body.mayContain(IrOpcode.Rethrow)
				|| body.mayContain(IrOpcode.ToVirtual)
				|| body.mayContain(IrOpcode.Upcast)
				|| body.mayContain(IrOpcode.StructureGet)
				|| body.mayContain(IrOpcode.StructureSet)
				|| (createsClass && (body.mayContain(IrOpcode.TypeValue)
				|| body.mayContain(IrOpcode.TypeDescriptor)));
			if (!hasRelevant)
				continue;
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var opcode = body.opcode(row);
					switch opcode {
						case IrOpcode.ToDyn, IrOpcode.Throw, IrOpcode.Rethrow:
							addRoot(body.valueTypeId(body.operand(row, 0)));
						case IrOpcode.SafeCast:
							var outType = unwrapNullable(body.valueType(body.output(row)));
							var inVal = body.operand(row, 0);
							var inId = body.valueTypeId(inVal);
							switch outType {
								case Dyn:
									if (inId != dynId)
										addRoot(inId);
								case Structure(_), Virtual(_):
									if (inId != dynId)
										addFlow(outType, body.valueType(inVal));
								default:
							}
						case IrOpcode.ToVirtual, IrOpcode.Upcast:
							addFlow(body.valueType(body.output(row)),
								body.valueType(body.operand(row, 0)));
						case IrOpcode.StructureGet, IrOpcode.StructureSet:
							switch unwrapNullable(body.valueType(body.operand(row, 0))) {
								case Structure(shape):
									if (!seenStructureGets.exists(shape)) {
										seenStructureGets.set(shape, true);
										structureGets.push(shape);
									}
								default:
							}
						case IrOpcode.TypeValue if (createsClass):
							addRootType(body.typeOperand(row));
						case IrOpcode.TypeDescriptor if (createsClass):
							var sym = SymbolTable.known(body.symbol(row).name);
							if (!sym.isNone() && objectsById.exists(sym))
								addRootType(Obj(sym));
						default:
					}
					row = body.nextRow(row);
				}
			}
		}

		// Transitive reachability worklist.
		var seenTypes:Map<Int, Bool> = [];
		var escapedObjects = new SymbolMap<Bool>();
		var expandedObjects = new SymbolMap<Bool>();
		var expandedInterfaces = new SymbolMap<Bool>();
		var expandedEnums = new SymbolMap<Bool>();
		var queue:Array<Int> = [];

		inline function enqueue(typeId:Int):Void {
			if (!seenTypes.exists(typeId)) {
				seenTypes.set(typeId, true);
				queue.push(typeId);
			}
		}

		inline function enqueueType(type:IrType):Void
			enqueue(IrTypeIds.id(type));

		for (typeId in roots)
			enqueue(typeId);

		// For every StructureGet/StructureSet, enqueue every non-exact source flowing into that shape
		// (since non-exact objects take the DynamicAccess fallback path on Wasm).
		for (shape in structureGets) {
			var sources = structureSources.get(shape);
			if (sources == null)
				continue;
			var exactId = IrTypeIds.id(Obj(shape));
			for (srcId in sources)
				if (srcId != exactId)
					enqueue(srcId);
		}

		var cursor = 0;
		while (cursor < queue.length) {
			var typeId = queue[cursor++];
			// Follow conversion flow edges targeting this type.
			var sources = flowSources.get(typeId);
			if (sources != null)
				for (srcId in sources)
					enqueue(srcId);

			var type = IrTypeIds.type(typeId);
			switch type {
				case Nullable(inner), Array(inner), Iterator(inner):
					enqueueType(inner);
				case Function(_, result):
					enqueueType(result);
				case Enum(nameSym), EnumTag(nameSym):
					if (!expandedEnums.exists(nameSym)) {
						expandedEnums.set(nameSym, true);
						var decl = enumsById.get(nameSym);
						if (decl != null)
							for (c in decl.cases)
								for (param in c.params)
									enqueueType(param);
					}
				case Structure(shape):
					if (objectsById.exists(shape))
						enqueueType(Obj(shape));
					var sList = structureSources.get(shape);
					if (sList != null)
						for (srcId in sList)
							enqueue(srcId);
				case Virtual(nameSym):
					if (!expandedInterfaces.exists(nameSym)) {
						expandedInterfaces.set(nameSym, true);
						var subIfaces = subInterfaces.get(nameSym);
						if (subIfaces != null)
							for (subId in subIfaces)
								enqueueType(Virtual(subId));
						var impls = implementers.get(nameSym);
						if (impls != null)
							for (objId in impls)
								enqueueType(Obj(objId));
					}
				case Obj(nameSym):
					if (!escapedObjects.exists(nameSym)) {
						escapedObjects.set(nameSym, true);
						var obj = objectsById.get(nameSym);
						if (obj != null && !expandedObjects.exists(nameSym)) {
							expandedObjects.set(nameSym, true);
							// Value-interface box: its wrapped payload escapes too.
							var boxed = obj.boxedValue;
							if (boxed != null) {
								var boxedId = SymbolTable.intern(boxed);
								enqueueType(Obj(boxedId));
								var boxedObj = objectsById.get(boxedId);
								if (boxedObj != null)
									for (field in boxedObj.fields)
										enqueueType(IrTypeTools.valueType(field.type));
							}
							// Walk base chain for inherited fields (without marking the base class itself).
							var owner:Null<IrObject> = obj;
							while (owner != null) {
								for (field in owner.fields)
									enqueueType(IrTypeTools.valueType(field.type));
								for (method in owner.methods) {
									if (IrMethodReferences.isDynamicSlot(method.name))
										continue;
									var fn = functionsByName.getSymbol(method.functionName);
									if (fn != null)
										enqueueType(fn.result);
								}
								var base = owner.base;
								owner = base == null ? null : objectsById.get(SymbolTable.intern(base));
							}
							// Subclasses can inhabit any variable/field/parameter of this base class.
							var children = subclasses.get(nameSym);
							if (children != null)
								for (childId in children)
									enqueueType(Obj(childId));
						}
					}
				default:
			}
		}

		// Filter `reflectable`, preserving order.
		var result:Array<String> = [];
		for (name in reflectable) {
			var id = SymbolTable.known(name);
			if (!id.isNone() && escapedObjects.exists(id))
				result.push(name);
		}
		return result;
	}

	/**
	 * Whether two versions of the same function produce identical inputs to `filter`,
	 * used by `IrPipeline.objectReflection` to validate its warm-edit cache.
	 */
	public static function sameFunctionContribution(left:IrFunction, right:IrFunction,
			entryPoint:String):Bool {
		if (left == right)
			return true;
		if (left.retention != right.retention)
			return false;
		if (left.retention == Expose || left.name == entryPoint || right.name == entryPoint) {
			if (left.arguments.length != right.arguments.length
				|| IrTypeIds.id(left.result) != IrTypeIds.id(right.result))
				return false;
			for (i in 0...left.arguments.length)
				if (IrTypeIds.id(left.arguments[i].type) != IrTypeIds.id(right.arguments[i].type))
					return false;
		}
		var leftFacts = functionFacts(left.encodedBody());
		var rightFacts = functionFacts(right.encodedBody());
		return IrTypeIds.sameList(leftFacts, rightFacts);
	}

	static function functionFacts(body:IrBody):Array<Int> {
		var hasRelevant = body.mayContain(IrOpcode.ToDyn)
			|| body.mayContain(IrOpcode.SafeCast)
			|| body.mayContain(IrOpcode.Throw)
			|| body.mayContain(IrOpcode.Rethrow)
			|| body.mayContain(IrOpcode.ToVirtual)
			|| body.mayContain(IrOpcode.Upcast)
			|| body.mayContain(IrOpcode.StructureGet)
			|| body.mayContain(IrOpcode.StructureSet)
			|| body.mayContain(IrOpcode.TypeValue)
			|| body.mayContain(IrOpcode.TypeDescriptor);
		if (!hasRelevant)
			return EMPTY_INTS;
		var dynId = IrTypeIds.id(Dyn);
		var facts:Array<Int> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var opcode = body.opcode(row);
				switch opcode {
					case IrOpcode.ToDyn, IrOpcode.Throw, IrOpcode.Rethrow:
						facts.push(1);
						facts.push(body.valueTypeId(body.operand(row, 0)));
					case IrOpcode.SafeCast:
						var outType = unwrapNullable(body.valueType(body.output(row)));
						var inVal = body.operand(row, 0);
						var inId = body.valueTypeId(inVal);
						switch outType {
							case Dyn:
								if (inId != dynId) {
									facts.push(1);
									facts.push(inId);
								}
							case Structure(_), Virtual(_):
								if (inId != dynId) {
									facts.push(2);
									facts.push(IrTypeIds.id(outType));
									facts.push(IrTypeIds.id(unwrapNullable(body.valueType(inVal))));
								}
							default:
						}
					case IrOpcode.ToVirtual, IrOpcode.Upcast:
						var outId = IrTypeIds.id(unwrapNullable(body.valueType(body.output(row))));
						var inId = IrTypeIds.id(unwrapNullable(body.valueType(body.operand(row, 0))));
						if (outId != inId) {
							facts.push(2);
							facts.push(outId);
							facts.push(inId);
						}
					case IrOpcode.StructureGet, IrOpcode.StructureSet:
						switch unwrapNullable(body.valueType(body.operand(row, 0))) {
							case Structure(shape):
								facts.push(3);
								facts.push(shape.toInt());
							default:
						}
					case IrOpcode.TypeValue:
						facts.push(4);
						facts.push(IrTypeIds.id(body.typeOperand(row)));
					case IrOpcode.TypeDescriptor:
						facts.push(5);
						facts.push(body.symbol(row).id);
					default:
				}
				row = body.nextRow(row);
			}
		}
		return facts;
	}

	@:processWide("shared empty list, never mutated")
	static final EMPTY_INTS:Array<Int> = [];

	static inline function isReachedNative(reached:SymbolMap<Bool>, rawName:String):Bool {
		var name = rawName.removePrefix(IrObjectReflection.OPTIONAL_PREFIX);
		var id = SymbolTable.known(name);
		return !id.isNone() && reached.exists(id);
	}

	static function unwrapNullable(type:IrType):IrType {
		var current = type;
		while (true)
			switch current {
				case Nullable(inner): current = inner;
				default: return current;
			}
	}
}
