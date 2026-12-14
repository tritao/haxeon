package compiler.ir;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.analysis.IrEntryPrune;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrStaticField;

/**
 * Name lookups over one IR program, which the passes and the backends share instead of each making maps of its tables: the objects
 * and interfaces with what is derived from them (virtual dispatch and reachability ask, for each call site, which classes extend or
 * implement a type), the enums, the static fields, the natives, and the functions by the number of their names (`IrFunctionIndex`).
 *
 * Each table is indexed when first asked about, and again when the program holds another array for it or the array grew: a pass
 * that adds declarations or gives the program new tables needs no index of its own, and none can read a table the program no longer
 * holds. A pass that edits an entry of a table in place gives the program the edited table instead.
 */
@:nullSafety(Strict)
class IrProgramIndex {
	/** The program whose tables are indexed, or the assembly's (`IrAssembly`) before there is one: one of the two. */
	final program:Null<IrProgram>;

	final assembly:Null<compiler.ir.pipeline.IrAssembly>;

	/** What an assembly without a table reads as it, the same array each time. */
	final none = new IrNoTables();

	final objectTable = new IrNameTable<IrObject>(object -> object.name);
	final interfaceTable = new IrNameTable<IrInterface>(entry -> entry.name);

	/** The table snapshots the derived lookups below were made from. */
	var objectsSource:Null<Array<IrObject>> = null;
	var objectsCount = -1;
	var interfacesSource:Null<Array<IrInterface>> = null;
	var interfacesCount = -1;

	/** The tables' maps the derived lookups below were made from. */
	var objectMap:Map<String, IrObject> = [];
	var objectMapReady = false;

	var interfaceMap:Map<String, IrInterface> = [];
	var interfaceMapReady = false;

	var objectIdMap:Null<SymbolMap<IrObject>> = null;
	var interfaceIdMap:Null<SymbolMap<IrInterface>> = null;
	var baseIds:Null<SymbolMap<SymbolId>> = null;

	var subtypes:Map<String, Array<IrObject>> = [];

	/**
	 * For each class name, the names whose class extends it directly, and where each name's classes are in `program.objects`;
	 * made on the first `subtypesOf`. A name's base is its first class's, as `isObjectSubtype` follows it.
	 */
	var subclassNames:Null<Map<String, Array<String>>> = null;

	var positionsByName:Null<Map<String, Array<Int>>> = null;

	/**
	 * For each interface, the classes implementing it, in declaration order; filled for every interface in one pass on the
	 * first `implementorsOf`. A class is listed under what its name's first class implements, as `implementsInterface` has it.
	 */
	var implementors:Null<Map<String, Array<IrObject>>> = null;

	final enums = new IrNameTable<IrEnum>(entry -> entry.name);
	final staticFields = new IrNameTable<IrStaticField>(field -> field.name);
	final natives = new IrNameTable<IrNative>(entry -> entry.name);
	final cNatives = new IrNameTable<IrCNative>(entry -> entry.name);

	/** Which function a method call reaches, over these objects (`IrMethodResolution.of`). */
	public var methodResolution:Null<compiler.ir.analysis.IrMethodResolution> = null;

	var functionIndex:Null<compiler.ir.pipeline.IrFunctionIndex> = null;
	var functionsOf:Null<Array<IrFunction>> = null;
	var functionCount = -1;

	/** The program this index is over, or null for an assembly or standalone tables. */
	public inline function irProgram():Null<IrProgram>
		return program;

	/** The index for `program`, kept on it. */
	public static function of(program:IrProgram):IrProgramIndex {
		var index = program.index;
		if (index == null) {
			index = new IrProgramIndex(program);
			program.index = index;
		}
		return index;
	}

	/** The index for the tables of `assembly`, kept on it. */
	public static function ofAssembly(assembly:compiler.ir.pipeline.IrAssembly):IrProgramIndex {
		var index = assembly.index;
		if (index == null) {
			index = new IrProgramIndex(null, assembly);
			assembly.index = index;
		}
		return index;
	}

	/** An index of `objects` and `interfaces` alone, for a pass run by itself on declarations that are no program's. */
	public static function ofTables(objects:Array<IrObject>, ?interfaces:Array<IrInterface>):IrProgramIndex {
		var tables = new IrProgram("");
		tables.objects = objects;
		if (interfaces != null)
			tables.interfaces = interfaces;
		return of(tables);
	}

	function new(program:Null<IrProgram>, ?assembly:compiler.ir.pipeline.IrAssembly) {
		this.program = program;
		this.assembly = assembly;
	}

	/** The objects as the program or assembly holds them now. */
	public function objects():Array<IrObject> {
		var source = program;
		if (source != null)
			return source.objects;
		var tables = assembly;
		return tables == null ? none.objects : tables.objects ?? none.objects;
	}

	/** The interfaces as the program or assembly holds them now. */
	public function interfaces():Array<IrInterface> {
		var source = program;
		if (source != null)
			return source.interfaces;
		var tables = assembly;
		return tables == null ? none.interfaces : tables.interfaces ?? none.interfaces;
	}

	function functionList():Array<IrFunction> {
		var source = program;
		if (source != null)
			return source.functions;
		var tables = assembly;
		return tables == null ? none.functions : tables.functions;
	}

	function enumList():Array<IrEnum> {
		var source = program;
		if (source != null)
			return source.enums;
		var tables = assembly;
		return tables == null ? none.enums : tables.enums ?? none.enums;
	}

	function staticFieldList():Array<IrStaticField> {
		var source = program;
		if (source != null)
			return source.staticFields;
		var tables = assembly;
		return tables == null ? none.staticFields : tables.staticFields ?? none.staticFields;
	}

	function nativeList():Array<IrNative> {
		var source = program;
		if (source != null)
			return source.natives;
		var tables = assembly;
		return tables == null ? none.natives : tables.natives ?? none.natives;
	}

	function cNativeList():Array<IrCNative> {
		var source = program;
		if (source != null)
			return source.cNatives;
		var tables = assembly;
		return tables == null ? none.cNatives : tables.cNatives ?? none.cNatives;
	}

	/**
	 * Shares the already-built object/interface maps and derived tables of `from` when this index's tables are the same arrays of
	 * the same length, avoiding repeated full-table rebuilds across pipeline handoffs (`IrAssembly` <-> `IrProgram`).
	 */
	public function adopt(from:Null<IrProgramIndex>):IrProgramIndex {
		if (from == null || from == this)
			return this;
		var objs = objects(), ifaces = interfaces();
		if (from.objectTable.matches(objs)
			&& (from.interfaceTable.matches(ifaces) || from.interfaceTable.sameElements(ifaces))) {
			objectTable.copyFrom(from.objectTable);
			interfaceTable.copyRebound(from.interfaceTable, ifaces);
			objectsSource = objs;
			objectsCount = objs.length;
			interfacesSource = ifaces;
			interfacesCount = ifaces.length;
			objectMap = from.objectMap;
			objectMapReady = from.objectMapReady;
			interfaceMap = from.interfaceMap;
			interfaceMapReady = from.interfaceMapReady;
			objectIdMap = from.objectIdMap;
			interfaceIdMap = from.interfaceIdMap;
			baseIds = from.baseIds;
			subtypes = [];
			subclassNames = from.subclassNames;
			positionsByName = from.positionsByName;
			implementors = from.implementors;
			methodResolution = from.methodResolution;
		}
		return this;
	}

	/** Invalidates derived class/interface lookups when either declaration list changed. */
	function syncClasses():Void {
		var objs = objects(), ifaces = interfaces();
		if (objs == objectsSource && objs.length == objectsCount && ifaces == interfacesSource
			&& ifaces.length == interfacesCount)
			return;
		objectsSource = objs;
		objectsCount = objs.length;
		interfacesSource = ifaces;
		interfacesCount = ifaces.length;
		objectMapReady = false;
		interfaceMapReady = false;
		objectIdMap = null;
		interfaceIdMap = null;
		baseIds = null;
		subtypes = [];
		subclassNames = null;
		positionsByName = null;
		implementors = null;
	}

	/** The objects indexed by name as the program holds them now; interfaces are built only if asked for. */
	inline function syncObjects():Void {
		syncClasses();
		if (!objectMapReady) {
			objectMap = objectTable.over(objects());
			objectMapReady = true;
		}
	}

	/** The interfaces indexed by name as the program holds them now; objects are built only if asked for. */
	inline function syncInterfaces():Void {
		syncClasses();
		if (!interfaceMapReady) {
			interfaceMap = interfaceTable.over(interfaces());
			interfaceMapReady = true;
		}
	}

	/** The function `name`, the program's last of that name. */
	public function func(name:String):Null<IrFunction> {
		var list = functionList(), index = functionIndex;
		// A view reads its list as it stands when first asked, so one the program grew since is made again.
		if (index == null || list != functionsOf || list.length != functionCount) {
			index = new compiler.ir.pipeline.IrFunctionIndex("program-index", list);
			functionIndex = index;
			functionsOf = list;
			functionCount = list.length;
		}
		return index.find(name);
	}

	/**
	 * The objects by name, the first of each name, for what reads them as a map (`IrObjectTable`); nothing may write it. A table the
	 * program is given later gets a map of its own, so this one stays the objects as they were when asked for.
	 */
	public function objectsByName():Map<String, IrObject> {
		syncObjects();
		return objectMap;
	}

	public function object(name:String):Null<IrObject> {
		syncObjects();
		return objectMap.get(name);
	}

	/** The objects by interned `SymbolId`, the first of each name; nothing may write it. */
	public function objectsById():SymbolMap<IrObject> {
		syncClasses();
		var map = objectIdMap;
		if (map == null) {
			map = objectTable.overById(objects());
			objectIdMap = map;
		}
		return map;
	}

	/** Fast `SymbolId` lookup of an object declaration (zero string hashing, zero lock). */
	public inline function objectById(id:SymbolId):Null<IrObject>
		return objectsById().get(id);

	public function interfaceOf(name:String):Null<IrInterface> {
		syncInterfaces();
		return interfaceMap.get(name);
	}

	/** The interfaces by name, as `objectsByName`. */
	public function interfacesByName():Map<String, IrInterface> {
		syncInterfaces();
		return interfaceMap;
	}

	/** The interfaces by interned `SymbolId`, the first of each name; nothing may write it. */
	public function interfacesById():SymbolMap<IrInterface> {
		syncClasses();
		var map = interfaceIdMap;
		if (map == null) {
			map = interfaceTable.overById(interfaces());
			interfaceIdMap = map;
		}
		return map;
	}

	/** Fast `SymbolId` lookup of an interface declaration (zero string hashing, zero lock). */
	public inline function interfaceById(id:SymbolId):Null<IrInterface>
		return interfacesById().get(id);

	/** The enums by name, the first of each name, as `objectsByName`. */
	public function enumsByName():Map<String, IrEnum>
		return enums.over(enumList());

	/** The enums by interned `SymbolId`, the first of each name; nothing may write it. */
	public function enumsById():SymbolMap<IrEnum>
		return enums.overById(enumList());

	/** Fast `SymbolId` lookup of an enum declaration (zero string hashing, zero lock). */
	public inline function enumById(id:SymbolId):Null<IrEnum>
		return enumsById().get(id);

	/** The static fields by name, as `enumsByName`. */
	public function staticFieldsByName():Map<String, IrStaticField>
		return staticFields.over(staticFieldList());

	public function staticField(name:String):Null<IrStaticField>
		return staticFieldsByName().get(name);

	/** The static fields by interned `SymbolId`, the first of each name; nothing may write it. */
	public function staticFieldsById():SymbolMap<IrStaticField>
		return staticFields.overById(staticFieldList());

	/** Fast `SymbolId` lookup of a static field declaration (zero string hashing, zero lock). */
	public inline function staticFieldById(id:SymbolId):Null<IrStaticField>
		return staticFieldsById().get(id);

	/** The runtime natives by name, as `enumsByName`. */
	public function nativesByName():Map<String, IrNative>
		return natives.over(nativeList());

	public function native(name:String):Null<IrNative>
		return nativesByName().get(name);

	/** The runtime natives by interned `SymbolId`, the first of each name; nothing may write it. */
	public function nativesById():SymbolMap<IrNative>
		return natives.overById(nativeList());

	/** Fast `SymbolId` lookup of a runtime native declaration (zero string hashing, zero lock). */
	public inline function nativeById(id:SymbolId):Null<IrNative>
		return nativesById().get(id);

	/** The C natives by name, as `enumsByName`. */
	public function cNativesByName():Map<String, IrCNative>
		return cNatives.over(cNativeList());

	public function cNative(name:String):Null<IrCNative>
		return cNativesByName().get(name);

	/** The C natives by interned `SymbolId`, the first of each name; nothing may write it. */
	public function cNativesById():SymbolMap<IrCNative>
		return cNatives.overById(cNativeList());

	/** Fast `SymbolId` lookup of a C native declaration (zero string hashing, zero lock). */
	public inline function cNativeById(id:SymbolId):Null<IrCNative>
		return cNativesById().get(id);

	/**
	 * Direct base class `SymbolId` for each subclass `SymbolId` (classes without a base are absent).
	 * Built lazily on first `SymbolId` hierarchy query; nothing may write it.
	 */
	public function objectBaseIds():SymbolMap<SymbolId> {
		syncClasses();
		var map = baseIds;
		if (map == null) {
			map = new SymbolMap<SymbolId>();
			var seen = new SymbolMap<Bool>();
			for (object in objects()) {
				var nameId = SymbolTable.intern(object.name);
				if (seen.exists(nameId))
					continue;
				seen.set(nameId, true);
				var base = object.base;
				if (base != null)
					map.set(nameId, SymbolTable.intern(base));
			}
			baseIds = map;
		}
		return map;
	}

	/** Eagerly materializes all `SymbolId` lookup maps so concurrent parallel workers can read without lazy writes. */
	public function materializeById():Void {
		objectsById();
		interfacesById();
		enumsById();
		staticFieldsById();
		nativesById();
		cNativesById();
		objectBaseIds();
	}

	/** `SymbolId` variant of `isObjectSubtype` using pure integer lookups. */
	public function isObjectSubtypeId(actual:SymbolId, expected:SymbolId):Bool {
		if (actual == expected)
			return true;
		var bases = objectBaseIds();
		var current = actual;
		while (!current.isNone()) {
			var next = bases.get(current);
			if (next == null)
				return false;
			if (next == expected)
				return true;
			current = next;
		}
		return false;
	}

	/** `SymbolId` variant of `inheritanceDepth` using pure integer lookups. */
	public function inheritanceDepthId(typeId:SymbolId):Int {
		var bases = objectBaseIds();
		var depth = 0, current = typeId;
		while (true) {
			var next = bases.get(current);
			if (next == null)
				break;
			depth++;
			current = next;
		}
		return depth;
	}

	/** `SymbolId` variant of `findMethod` walking the object hierarchy via `SymbolId`s. */
	public function findMethodById(objectId:SymbolId, methodName:String):Null<String> {
		var byId = objectsById(), bases = objectBaseIds();
		var current = objectId;
		while (!current.isNone()) {
			var object = byId.get(current);
			if (object == null)
				return null;
			for (method in object.methods)
				if (method.name == methodName)
					return method.functionName.name;
			IrEntryPrune.noteMethodLookup(object.name, methodName);
			var next = bases.get(current);
			if (next == null)
				break;
			current = next;
		}
		return null;
	}

	/** `SymbolId` variant of `isObjectSubtype` walking `objectBaseIds()` without `StringMap` hashing. */
	public function isObjectSubtypeById(actual:SymbolId, expected:SymbolId):Bool {
		if (actual == expected)
			return true;
		var bases = objectBaseIds();
		var current = actual;
		while (!current.isNone()) {
			if (current == expected)
				return true;
			var next = bases.get(current);
			if (next == null)
				break;
			current = next;
		}
		return false;
	}

	public function isObjectSubtype(actual:String, expected:String):Bool {
		syncObjects();
		var current:Null<String> = actual;
		while (current != null) {
			if (current == expected)
				return true;
			var object = objectMap.get(current);
			current = object == null ? null : object.base;
		}
		return false;
	}

	public function implementsInterface(objectName:String, interfaceName:String):Bool {
		syncObjects();
		syncInterfaces();
		var current:Null<String> = objectName;
		while (current != null) {
			var object = objectMap.get(current);
			if (object == null)
				return false;
			for (implemented in object.interfaces)
				if (interfaceExtends(implemented, interfaceName))
					return true;
			current = object.base;
		}
		return false;
	}

	public function interfaceExtends(actual:String, expected:String):Bool {
		if (actual == expected)
			return true;
		syncInterfaces();
		var interfaceDecl = interfaceMap.get(actual);
		if (interfaceDecl != null)
			for (base in interfaceDecl.bases)
				if (interfaceExtends(base, expected))
					return true;
		return false;
	}

	public function inheritanceDepth(typeName:String):Int {
		syncObjects();
		var depth = 0, object = objectMap.get(typeName);
		while (object != null && object.base != null) {
			depth++;
			object = objectMap.get(object.base);
		}
		return depth;
	}

	public function findMethod(objectName:String, methodName:String):Null<String> {
		var found = findMethodSymbol(objectName, methodName);
		return found == null ? null : found.name;
	}

	/** `findMethod` giving the function's symbol, for a caller that keys functions by `IrSymbol.id`. */
	public function findMethodSymbol(objectName:String, methodName:String):Null<IrSymbol> {
		syncObjects();
		var current:Null<String> = objectName;
		while (current != null) {
			var object = objectMap.get(current);
			if (object == null)
				return null;
			for (method in object.methods)
				if (method.name == methodName)
					return method.functionName;
			IrEntryPrune.noteMethodLookup(current, methodName);
			current = object.base;
		}
		return null;
	}

	/** For each class name, the names whose class extends it directly, in declaration order; nothing may write it. */
	public function subclasses():Map<String, Array<String>> {
		syncObjects();
		var children = subclassNames;
		if (children == null) {
			children = [];
			var list = objects();
			if (objectTable.unique) {
				for (object in list) {
					var base = object.base;
					if (base != null) {
						var names = children.get(base);
						if (names == null) {
							names = [];
							children.set(base, names);
						}
						names.push(object.name);
					}
				}
			} else {
				var seen:Map<String, Bool> = [];
				for (object in list) {
					var name = object.name;
					if (seen.exists(name))
						continue;
					seen.set(name, true);
					var base = object.base;
					if (base != null) {
						var names = children.get(base);
						if (names == null) {
							names = [];
							children.set(base, names);
						}
						names.push(name);
					}
				}
			}
			subclassNames = children;
		}
		return children;
	}

	function positions():Map<String, Array<Int>> {
		var map = positionsByName;
		if (map == null) {
			map = [];
			var list = objects();
			for (position in 0...list.length) {
				var name = list[position].name, entries = map.get(name);
				if (entries == null) {
					entries = [];
					map.set(name, entries);
				}
				entries.push(position);
			}
			positionsByName = map;
		}
		return map;
	}

	/** Classes that are `typeName` or extend it, in declaration order. */
	public function subtypesOf(typeName:String):Array<IrObject> {
		syncObjects();
		var result = subtypes.get(typeName);
		if (result == null) {
			var children = subclasses(), posMap = positions();
			// The names below `typeName` in the class tree, then their classes in declaration order.
			var found:Array<Int> = [], seen:Map<String, Bool> = [typeName => true], pending = [typeName];
			while (pending.length > 0) {
				var name = pending.pop();
				if (name == null)
					break;
				var positions = posMap.get(name), below = children.get(name);
				if (positions != null)
					for (position in positions)
						found.push(position);
				if (below != null)
					for (child in below)
						if (!seen.exists(child)) {
							seen.set(child, true);
							pending.push(child);
						}
			}
			found.sort((a, b) -> a - b);
			var list = objects();
			result = [for (position in found) list[position]];
			subtypes.set(typeName, result);
		}
		return result;
	}

	/** Classes implementing `interfaceName` directly or through a base, in declaration order. */
	public function implementorsOf(interfaceName:String):Array<IrObject> {
		syncObjects();
		syncInterfaces();
		var byInterface = implementors;
		if (byInterface == null) {
			byInterface = [];
			// Each class is added under every interface its name implements: through its bases, and the interfaces those extend.
			var closures:Map<String, Array<String>> = [],
				unique = objectTable.unique,
				implementedByName:Null<Map<String, haxe.ds.ReadOnlyArray<String>>> = unique ? null : [];
			for (object in objects()) {
				var implemented:Null<haxe.ds.ReadOnlyArray<String>> = implementedByName == null
					? null : implementedByName.get(object.name);
				if (implemented == null) {
					var found:Null<Array<String>> = null,
						seen:Null<Map<String, Bool>> = null,
						current:Null<String> = object.name;
					while (current != null) {
						var declared = objectMap.get(current);
						if (declared == null)
							break;
						if (declared.interfaces.length > 0) {
							if (found == null) {
								found = [];
								seen = [];
							}
							var seenMap = seen;
							if (seenMap != null)
								for (direct in declared.interfaces)
									for (name in interfaceClosure(direct, closures))
										if (!seenMap.exists(name)) {
											seenMap.set(name, true);
											found.push(name);
										}
						}
						current = declared.base;
					}
					implemented = found;
					if (implementedByName != null)
						implementedByName.set(object.name, found ?? EMPTY_NAMES);
				}
				if (implemented != null && implemented.length > 0)
					for (name in implemented) {
						var classes = byInterface.get(name);
						if (classes == null) {
							classes = [];
							byInterface.set(name, classes);
						}
						classes.push(object);
					}
			}
			implementors = byInterface;
		}
		var result = byInterface.get(interfaceName);
		if (result == null) {
			result = [];
			byInterface.set(interfaceName, result);
		}
		return result;
	}

	/** `name` and every interface it extends, directly or not, as `interfaceExtends` follows them. */
	function interfaceClosure(name:String, closures:Map<String, Array<String>>):Array<String> {
		var result = closures.get(name);
		if (result == null) {
			result = [];
			var seen:Map<String, Bool> = [name => true], pending = [name];
			while (pending.length > 0) {
				var next = pending.pop();
				if (next == null)
					break;
				var interfaceDecl = interfaceMap.get(next);
				result.push(next);
				if (interfaceDecl != null)
					for (base in interfaceDecl.bases)
						if (!seen.exists(base)) {
							seen.set(base, true);
							pending.push(base);
						}
			}
			closures.set(name, result);
		}
		return result;
	}
	static final EMPTY_NAMES:haxe.ds.ReadOnlyArray<String> = [];
}

/** One table of a program by name and/or interned `SymbolId`, the first entry of each name, made again when the program holds another array or it grew. */
private class IrNameTable<T> {
	final nameOf:T->String;
	var source:Null<Array<T>> = null;
	var count = -1;
	var byName:Null<Map<String, T>> = null;
	var byId:Null<SymbolMap<T>> = null;
	public var unique = true;

	public function new(@:escaping nameOf:T->String)
		this.nameOf = nameOf;

	public inline function matches(list:Array<T>):Bool
		return source != null && list == source && list.length == count;

	public function sameElements(list:Array<T>):Bool {
		var known = source;
		if (known == null || known.length != count || list.length != count)
			return false;
		if (known == list)
			return true;
		for (i in 0...count)
			if (known[i] != list[i])
				return false;
		return true;
	}

	public function copyFrom(other:IrNameTable<T>):Void {
		source = other.source;
		count = other.count;
		byName = other.byName;
		byId = other.byId;
		unique = other.unique;
	}

	public function copyRebound(other:IrNameTable<T>, list:Array<T>):Void {
		source = list;
		count = other.count;
		byName = other.byName;
		byId = other.byId;
		unique = other.unique;
	}

	inline function sync(list:Array<T>):Void {
		if (list != source || list.length != count) {
			source = list;
			count = list.length;
			byName = null;
			byId = null;
			unique = true;
		}
	}

	public function over(list:Array<T>):Map<String, T> {
		sync(list);
		var map = byName;
		if (map == null) {
			map = [];
			unique = true;
			for (entry in list) {
				var name = nameOf(entry);
				if (!map.exists(name))
					map.set(name, entry);
				else
					unique = false;
			}
			byName = map;
		}
		return map;
	}

	public function overById(list:Array<T>):SymbolMap<T> {
		sync(list);
		var map = byId;
		if (map == null) {
			map = new SymbolMap<T>();
			unique = true;
			for (entry in list) {
				var id = SymbolTable.intern(nameOf(entry));
				if (!map.exists(id))
					map.set(id, entry);
				else
					unique = false;
			}
			byId = map;
		}
		return map;
	}
}

/** The tables of an assembly that has none of a kind, kept by the index so they read as the same array each time. */
private class IrNoTables {
	public final objects:Array<IrObject> = [];
	public final interfaces:Array<IrInterface> = [];
	public final functions:Array<IrFunction> = [];
	public final enums:Array<IrEnum> = [];
	public final staticFields:Array<IrStaticField> = [];
	public final natives:Array<IrNative> = [];
	public final cNatives:Array<IrCNative> = [];

	public function new() {}
}
