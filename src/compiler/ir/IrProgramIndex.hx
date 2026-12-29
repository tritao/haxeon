package compiler.ir;

import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrStaticField;
import compiler.ir.analysis.IrEntryPrune;

/**
 * Name lookups over one IR program, which the passes and the backends share instead of each making maps of its tables: the objects
 * and interfaces with what is derived from them (virtual dispatch and reachability ask, for each call site, which classes extend or
 * implement a type), the enums, the static fields, the natives, and the functions by the number of their names (`IrFunctionIndex`).
 *
 * Each table is indexed when first asked about, and again when the program holds another array for it or the array grew: a pass
 * that adds declarations or gives the program new tables needs no index of its own, and none can read a table the program no longer
 * holds. A pass that edits an entry of a table in place gives the program the edited table instead.
 *
 * The lookups over the objects and interfaces (`IrClassTables`) and over the enums (`IrEnumTables`) depend on nothing but their
 * elements, so an index takes them from another index over the same elements (`adopt`) and, in a session, from the tables its last
 * build made (`IrIndexTablesKept`): a warm build hands on last build's declaration for everything nothing changed, and its stages
 * find their tables made.
 */
class IrProgramIndex {
	/** The program whose tables are indexed, or the assembly's (`IrAssembly`) before there is one: one of the two. */
	final program:Null<IrProgram>;

	final assembly:Null<compiler.ir.pipeline.IrAssembly>;

	/** What an assembly without a table reads as it, the same array each time. */
	final none = new IrNoTables();

	/** The session's kept tables, which this index looks in before it makes its own; null outside a session. */
	var kept:Null<IrIndexTablesKept> = null;

	/** The class tables over the objects and interfaces as `syncClasses` last read them, and the arrays and lengths it read. */
	var classes:Null<IrClassTables> = null;

	var objectsSource:Null<Array<IrObject>> = null;
	var objectsCount = -1;
	var interfacesSource:Null<Array<IrInterface>> = null;
	var interfacesCount = -1;

	/** `subtypesOf`'s answers over the objects as this index holds them. */
	var subtypes = new SymbolMap<Array<IrObject>>();

	/** The enum tables over the enums as `syncEnums` last read them, and the array and length it read. */
	var enumTables:Null<IrEnumTables> = null;

	var enumsSource:Null<Array<IrEnum>> = null;
	var enumsCount = -1;

	final staticFields = new IrNameTable<IrStaticField>(field -> field.name);
	final natives = new IrNameTable<IrNative>(entry -> entry.name);
	final cNatives = new IrNameTable<IrCNative>(entry -> entry.name);

	/** Which function a method call reaches, over these objects (`IrMethodResolution.of`): their class tables'. */
	public var methodResolution(get, set):Null<compiler.ir.analysis.IrMethodResolution>;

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

	/** The enums as the program or assembly holds them now. */
	public function enums():Array<IrEnum>
		return enumList();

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
	 * Takes `from`'s session tables (`keptIn`) and, when this index's objects and interfaces, or enums, have the elements of
	 * `from`'s, its tables over them: a stage that hands on the program's tables in another program or assembly finds what was made
	 * over them.
	 */
	public function adopt(from:Null<IrProgramIndex>):IrProgramIndex {
		if (from == null || from == this)
			return this;
		if (kept == null)
			kept = from.kept;
		var tables = from.classes;
		if (tables != null && classes != tables) {
			var objs = objects(), ifaces = interfaces();
			if (tables.holds(objs, ifaces))
				bindClasses(tables, objs, ifaces);
		}
		var enumsOf = from.enumTables;
		if (enumsOf != null && enumTables != enumsOf) {
			var list = enumList();
			if (enumsOf.holds(list))
				bindEnums(enumsOf, list);
		}
		return this;
	}

	/** Looks in `tables`, the session's kept tables, before making tables of its own; null keeps none. */
	public function keptIn(tables:Null<IrIndexTablesKept>):IrProgramIndex {
		kept = tables;
		return this;
	}

	/** The class tables over the objects and interfaces as the program or assembly holds them now. */
	function syncClasses():IrClassTables {
		var objs = objects(), ifaces = interfaces(), current = classes;
		if (current != null && objs == objectsSource && objs.length == objectsCount && ifaces == interfacesSource
			&& ifaces.length == interfacesCount)
			return current;
		var found = current != null && current.holds(objs, ifaces) ? current : null;
		if (found == null) {
			var session = kept;
			found = session == null ? null : session.findClasses(objs, ifaces);
			if (found == null) {
				found = new IrClassTables(objs, ifaces);
				if (session != null)
					session.addClasses(found);
			}
		}
		bindClasses(found, objs, ifaces);
		return found;
	}

	/** The enum tables over the enums as the program or assembly holds them now. */
	function syncEnums():IrEnumTables {
		var list = enumList(), current = enumTables;
		if (current != null && list == enumsSource && list.length == enumsCount)
			return current;
		var found = current != null && current.holds(list) ? current : null;
		if (found == null) {
			var session = kept;
			found = session == null ? null : session.findEnums(list);
			if (found == null) {
				found = new IrEnumTables(list);
				if (session != null)
					session.addEnums(found);
			}
		}
		bindEnums(found, list);
		return found;
	}

	function bindEnums(tables:IrEnumTables, list:Array<IrEnum>):Void {
		enumTables = tables;
		enumsSource = list;
		enumsCount = list.length;
	}

	function bindClasses(tables:IrClassTables, objs:Array<IrObject>, ifaces:Array<IrInterface>):Void {
		if (tables != classes)
			subtypes = new SymbolMap<Array<IrObject>>();
		classes = tables;
		objectsSource = objs;
		objectsCount = objs.length;
		interfacesSource = ifaces;
		interfacesCount = ifaces.length;
	}

	function get_methodResolution():Null<compiler.ir.analysis.IrMethodResolution>
		return syncClasses().methodResolution;

	function set_methodResolution(table:Null<compiler.ir.analysis.IrMethodResolution>):Null<compiler.ir.analysis.IrMethodResolution>
		return syncClasses().methodResolution = table;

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
	public function objectsByName():Map<String, IrObject>
		return syncClasses().objectsByName();

	public function object(name:String):Null<IrObject>
		return syncClasses().objectsByName().get(name);

	/** The objects by interned `SymbolId`, the first of each name; nothing may write it. */
	public function objectsById():SymbolMap<IrObject>
		return syncClasses().objectsById();

	/** Fast `SymbolId` lookup of an object declaration (zero string hashing, zero lock). */
	public inline function objectById(id:SymbolId):Null<IrObject>
		return objectsById().get(id);

	public function interfaceOf(name:String):Null<IrInterface>
		return syncClasses().interfacesByName().get(name);

	/** The interfaces by name, as `objectsByName`. */
	public function interfacesByName():Map<String, IrInterface>
		return syncClasses().interfacesByName();

	/** The interfaces by interned `SymbolId`, the first of each name; nothing may write it. */
	public function interfacesById():SymbolMap<IrInterface>
		return syncClasses().interfacesById();

	/** Fast `SymbolId` lookup of an interface declaration (zero string hashing, zero lock). */
	public inline function interfaceById(id:SymbolId):Null<IrInterface>
		return interfacesById().get(id);

	/** The enums by name, the first of each name, as `objectsByName`. */
	public function enumsByName():Map<String, IrEnum>
		return syncEnums().byName();

	/** The enums by interned `SymbolId`, the first of each name; nothing may write it. */
	public function enumsById():SymbolMap<IrEnum>
		return syncEnums().byId();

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
	public function objectBaseIds():SymbolMap<SymbolId>
		return syncClasses().baseIds();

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
		var objectMap = objectsByName();
		var current:Null<String> = actual;
		while (current != null) {
			if (current == expected)
				return true;
			var object = objectMap.get(current);
			current = object == null ? null : object.base;
		}
		return false;
	}

	/** `SymbolId` variant of `implementsInterface` walking `objectsById()` and `interfacesById()`. */
	public function implementsInterfaceById(objectId:SymbolId, interfaceId:SymbolId):Bool {
		var objectMap = objectsById(), bases = objectBaseIds();
		var current = objectId;
		while (!current.isNone()) {
			var object = objectMap.get(current);
			if (object == null)
				return false;
			for (implemented in object.interfaces)
				if (interfaceExtendsById(SymbolTable.intern(implemented), interfaceId))
					return true;
			var next = bases.get(current);
			if (next == null)
				break;
			current = next;
		}
		return false;
	}

	/** `SymbolId` variant of `interfaceExtends` walking `interfacesById()`. */
	public function interfaceExtendsById(actual:SymbolId, expected:SymbolId):Bool {
		if (actual == expected)
			return true;
		var interfaceDecl = interfacesById().get(actual);
		if (interfaceDecl != null)
			for (base in interfaceDecl.bases)
				if (interfaceExtendsById(SymbolTable.intern(base), expected))
					return true;
		return false;
	}

	public function implementsInterface(objectName:String, interfaceName:String):Bool
		return implementsInterfaceById(SymbolTable.intern(objectName), SymbolTable.intern(interfaceName));

	public function interfaceExtends(actual:String, expected:String):Bool {
		if (actual == expected)
			return true;
		return interfaceExtendsById(SymbolTable.intern(actual), SymbolTable.intern(expected));
	}

	public function inheritanceDepth(typeName:String):Int {
		var objectMap = objectsByName();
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
		var objectMap = objectsByName();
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
	public function subclasses():Map<String, Array<String>>
		return syncClasses().subclasses();

	/** For each class `SymbolId`, the `SymbolId`s whose class extends it directly, in declaration order; nothing may write it. */
	public function subclassesById():SymbolMap<Array<SymbolId>>
		return syncClasses().subclassesById();

	/** Classes that are `typeName` or extend it, in declaration order. */
	public function subtypesOf(typeName:String):Array<IrObject>
		return subtypesOfById(SymbolTable.intern(typeName));

	/** `SymbolId` variant of `subtypesOf`: classes that are `typeId` or extend it, in declaration order. */
	public function subtypesOfById(typeId:SymbolId):Array<IrObject> {
		var tables = syncClasses(), result = subtypes.get(typeId);
		if (result == null) {
			var children = tables.subclassesById(), posMap = tables.positionsById();
			// The ids below `typeId` in the class tree, then their classes in declaration order.
			var found:Array<Int> = [], seen = new SymbolMap<Bool>(), pending:Array<SymbolId> = [typeId];
			seen.set(typeId, true);
			while (pending.length > 0) {
				var id = pending.pop();
				if (id == null)
					break;
				var positions = posMap.get(id), below = children.get(id);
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
			subtypes.set(typeId, result);
		}
		return result;
	}

	/** Classes implementing `interfaceName` directly or through a base, in declaration order. */
	public function implementorsOf(interfaceName:String):std.collections.ReadonlyArray<IrObject>
		return implementors().get(interfaceName);

	/** `SymbolId` variant of `implementorsOf`: classes implementing `interfaceId` directly or through a base, in declaration order. */
	public function implementorsOfById(interfaceId:SymbolId):std.collections.ReadonlyArray<IrObject>
		return implementors().getById(interfaceId);

	/** Prepare the complete lookup before handing it to parallel workers. */
	public function implementors():IrImplementors
		return syncClasses().implementors();
}

/** Published after construction. A miss must never resize a map other workers are reading. */
class IrImplementors {
	static final EMPTY:std.collections.ReadonlyArray<IrObject> = [];
	final byInterface:SymbolMap<Array<IrObject>>;

	@:allow(compiler.ir.IrClassTables)
	function new(byInterface:SymbolMap<Array<IrObject>>)
		this.byInterface = byInterface;

	public function get(interfaceName:String):std.collections.ReadonlyArray<IrObject> {
		var id = SymbolTable.known(interfaceName);
		if (id.isNone() && !interfaceName.isEmpty())
			return EMPTY;
		return getById(id);
	}

	public inline function getById(interfaceId:SymbolId):std.collections.ReadonlyArray<IrObject> {
		var found = byInterface.get(interfaceId);
		return found == null ? EMPTY : found;
	}
}

/**
 * The lookups over one list of objects and one of interfaces, each made when first asked, from a copy of the lists, so they answer
 * for those elements whatever later happens to the arrays: every index whose tables hold the same elements shares them (`holds`).
 * Nothing may write what they give.
 */
class IrClassTables {
	final objects:Array<IrObject>;
	final interfaces:Array<IrInterface>;
	final objectTable = new IrNameTable<IrObject>(object -> object.name);
	final interfaceTable = new IrNameTable<IrInterface>(entry -> entry.name);

	var bases:Null<SymbolMap<SymbolId>> = null;

	/** For each class name, the names whose class extends it directly. A name's base is its first class's, as `isObjectSubtype` follows it. */
	var subclassNames:Null<Map<String, Array<String>>> = null;

	/** For each class `SymbolId`, the `SymbolId`s whose class extends it directly. */
	var subclassIds:Null<SymbolMap<Array<SymbolId>>> = null;

	/** Where each class `SymbolId`'s entries are in the objects. */
	var positionsByIdMap:Null<SymbolMap<Array<Int>>> = null;

	/**
	 * For each interface, the classes implementing it, in declaration order; filled for every interface in one pass on the
	 * first `implementors`. A class is listed under what its name's first class implements, as `implementsInterface` has it.
	 */
	var implementorTable:Null<IrImplementors> = null;

	/** Which function a method call reaches over these objects (`IrMethodResolution.of`). */
	public var methodResolution:Null<compiler.ir.analysis.IrMethodResolution> = null;

	/** The session build that last used these tables (`IrIndexTablesKept`). */
	public var lastBuild = 0;

	public function new(objects:Array<IrObject>, interfaces:Array<IrInterface>) {
		this.objects = objects.copy();
		this.interfaces = interfaces.copy();
	}

	/** Whether these tables are over the elements of `objects` and `interfaces`, in order. */
	public function holds(objects:Array<IrObject>, interfaces:Array<IrInterface>):Bool
		return sameElements(this.objects, objects) && sameElements(this.interfaces, interfaces);

	public static function sameElements<T>(known:Array<T>, list:Array<T>):Bool {
		if (known.length != list.length)
			return false;
		for (index in 0...known.length)
			if (known[index] != list[index])
				return false;
		return true;
	}

	public function objectsByName():Map<String, IrObject>
		return objectTable.over(objects);

	public function objectsById():SymbolMap<IrObject>
		return objectTable.overById(objects);

	public function interfacesByName():Map<String, IrInterface>
		return interfaceTable.over(interfaces);

	public function interfacesById():SymbolMap<IrInterface>
		return interfaceTable.overById(interfaces);

	/** Whether no two objects have the same name. */
	function uniqueObjects():Bool {
		objectsById();
		return objectTable.unique;
	}

	public function baseIds():SymbolMap<SymbolId> {
		var map = bases;
		if (map == null) {
			map = new SymbolMap<SymbolId>();
			var seen = new SymbolMap<Bool>();
			for (object in objects) {
				var nameId = SymbolTable.intern(object.name);
				if (seen.exists(nameId))
					continue;
				seen.set(nameId, true);
				var base = object.base;
				if (base != null)
					map.set(nameId, SymbolTable.intern(base));
			}
			bases = map;
		}
		return map;
	}

	public function subclasses():Map<String, Array<String>> {
		var children = subclassNames;
		if (children == null) {
			children = [];
			if (uniqueObjects()) {
				for (object in objects) {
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
				var seen = new SymbolMap<Bool>();
				for (object in objects) {
					var name = object.name, nameId = SymbolTable.intern(name);
					if (seen.exists(nameId))
						continue;
					seen.set(nameId, true);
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

	public function subclassesById():SymbolMap<Array<SymbolId>> {
		var children = subclassIds;
		if (children == null) {
			children = new SymbolMap<Array<SymbolId>>();
			if (uniqueObjects()) {
				for (object in objects) {
					var base = object.base;
					if (base != null) {
						var baseId = SymbolTable.intern(base), ids = children.get(baseId);
						if (ids == null) {
							ids = [];
							children.set(baseId, ids);
						}
						ids.push(SymbolTable.intern(object.name));
					}
				}
			} else {
				var seen = new SymbolMap<Bool>();
				for (object in objects) {
					var nameId = SymbolTable.intern(object.name);
					if (seen.exists(nameId))
						continue;
					seen.set(nameId, true);
					var base = object.base;
					if (base != null) {
						var baseId = SymbolTable.intern(base), ids = children.get(baseId);
						if (ids == null) {
							ids = [];
							children.set(baseId, ids);
						}
						ids.push(nameId);
					}
				}
			}
			subclassIds = children;
		}
		return children;
	}

	public function positionsById():SymbolMap<Array<Int>> {
		var map = positionsByIdMap;
		if (map == null) {
			map = new SymbolMap<Array<Int>>();
			for (position in 0...objects.length) {
				var id = SymbolTable.intern(objects[position].name), entries = map.get(id);
				if (entries == null) {
					entries = [];
					map.set(id, entries);
				}
				entries.push(position);
			}
			positionsByIdMap = map;
		}
		return map;
	}

	public function implementors():IrImplementors {
		var table = implementorTable;
		if (table == null) {
			var byInterface = new SymbolMap<Array<IrObject>>();
			// Each class is added under every interface its name implements: through its bases, and the interfaces those extend.
			var objectMap = objectsById(),
				interfaceMap = interfacesById(),
				closures = new SymbolMap<Array<SymbolId>>(),
				implementedById:Null<SymbolMap<std.collections.ReadonlyArray<SymbolId>>> = objectTable.unique
					? null : new SymbolMap<std.collections.ReadonlyArray<SymbolId>>();
			for (object in objects) {
				var objectId = SymbolTable.intern(object.name);
				var implemented:Null<std.collections.ReadonlyArray<SymbolId>> = implementedById == null
					? null : implementedById.get(objectId);
				if (implemented == null) {
					var found:Null<Array<SymbolId>> = null,
						seen:Null<SymbolMap<Bool>> = null,
						current = objectId,
						hasCurrent = true;
					while (hasCurrent) {
						var declared = objectMap.get(current);
						if (declared == null)
							break;
						if (declared.interfaces.length > 0) {
							if (found == null) {
								found = [];
								seen = new SymbolMap<Bool>();
							}
							var seenMap = seen;
							if (seenMap != null)
								for (direct in declared.interfaces)
									for (id in interfaceClosure(SymbolTable.intern(direct), closures, interfaceMap))
										if (!seenMap.exists(id)) {
											seenMap.set(id, true);
											found.push(id);
										}
						}
						var base = declared.base;
						if (base == null)
							hasCurrent = false;
						else
							current = SymbolTable.intern(base);
					}
					implemented = found;
					if (implementedById != null)
						implementedById.set(objectId, found ?? EMPTY_IDS);
				}
				if (implemented != null && implemented.length > 0)
					for (id in implemented) {
						var classes = byInterface.get(id);
						if (classes == null) {
							classes = [];
							byInterface.set(id, classes);
						}
						classes.push(object);
					}
			}
			implementorTable = table = new IrImplementors(byInterface);
		}
		return table;
	}

	/** `id` and every interface it extends, directly or not, as `IrProgramIndex.interfaceExtends` follows them. */
	static function interfaceClosure(id:SymbolId, closures:SymbolMap<Array<SymbolId>>,
			interfaceMap:SymbolMap<IrInterface>):Array<SymbolId> {
		var result = closures.get(id);
		if (result == null) {
			result = [];
			var seen = new SymbolMap<Bool>(), pending:Array<SymbolId> = [id];
			seen.set(id, true);
			while (pending.length > 0) {
				var next = pending.pop();
				if (next == null)
					break;
				var interfaceDecl = interfaceMap.get(next);
				result.push(next);
				if (interfaceDecl != null)
					for (base in interfaceDecl.bases) {
						var baseId = SymbolTable.intern(base);
						if (!seen.exists(baseId)) {
							seen.set(baseId, true);
							pending.push(baseId);
						}
					}
			}
			closures.set(id, result);
		}
		return result;
	}

	static final EMPTY_IDS:std.collections.ReadonlyArray<SymbolId> = [];
}

/** The enums by name and by `SymbolId` over a copy of one list of them, shared as `IrClassTables` are. */
class IrEnumTables {
	final enums:Array<IrEnum>;
	final table = new IrNameTable<IrEnum>(entry -> entry.name);

	/** The session build that last used these tables (`IrIndexTablesKept`). */
	public var lastBuild = 0;

	public function new(enums:Array<IrEnum>)
		this.enums = enums.copy();

	/** Whether these tables are over the elements of `enums`, in order. */
	public function holds(enums:Array<IrEnum>):Bool
		return IrClassTables.sameElements(this.enums, enums);

	public function byName():Map<String, IrEnum>
		return table.over(enums);

	public function byId():SymbolMap<IrEnum>
		return table.overById(enums);
}

/**
 * The class and enum tables a session's builds made (`IrStageMemos.indexTables`), for the indexes of the next build: a warm build
 * gives its stages last build's declaration for everything nothing changed, so an index over the same elements finds its tables
 * made (`IrProgramIndex.keptIn`). Tables no index of the last build used are let go when a build starts. A build that checks its
 * reuse makes its own.
 */
class IrIndexTablesKept {
	final lock = new sys.thread.Mutex();
	var classes:Array<IrClassTables> = [];
	var enums:Array<IrEnumTables> = [];
	var build = 0;
	var checks = false;

	public function new() {}

	/** Starts a build of the session: what neither the last build nor this one uses is let go. */
	public function startBuild(checks:Bool):Void {
		lock.acquire();
		build++;
		this.checks = checks;
		classes = [for (kept in classes) if (kept.lastBuild >= build - 1) kept];
		enums = [for (kept in enums) if (kept.lastBuild >= build - 1) kept];
		lock.release();
	}

	/** The kept class tables over the elements of `objects` and `interfaces`, or null. */
	public function findClasses(objects:Array<IrObject>, interfaces:Array<IrInterface>):Null<IrClassTables> {
		lock.acquire();
		var found:Null<IrClassTables> = null;
		if (!checks)
			for (kept in classes)
				if (kept.holds(objects, interfaces)) {
					kept.lastBuild = build;
					found = kept;
					break;
				}
		lock.release();
		return found;
	}

	public function addClasses(made:IrClassTables):Void {
		lock.acquire();
		made.lastBuild = build;
		classes.push(made);
		lock.release();
	}

	/** The kept enum tables over the elements of `list`, or null. */
	public function findEnums(list:Array<IrEnum>):Null<IrEnumTables> {
		lock.acquire();
		var found:Null<IrEnumTables> = null;
		if (!checks)
			for (kept in enums)
				if (kept.holds(list)) {
					kept.lastBuild = build;
					found = kept;
					break;
				}
		lock.release();
		return found;
	}

	public function addEnums(made:IrEnumTables):Void {
		lock.acquire();
		made.lastBuild = build;
		enums.push(made);
		lock.release();
	}

	public function clear():Void {
		lock.acquire();
		classes = [];
		enums = [];
		lock.release();
	}
}

/** One table of a program by name and/or interned `SymbolId`, the first entry of each name, made again when the program holds another array or it grew. */
private class IrNameTable<T> {
	final nameOf:(T) -> String;
	var source:Null<Array<T>> = null;
	var count = -1;
	var byName:Null<Map<String, T>> = null;
	var byId:Null<SymbolMap<T>> = null;
	public var unique = true;

	public function new(@:escaping nameOf:(T) -> String)
		this.nameOf = nameOf;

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
