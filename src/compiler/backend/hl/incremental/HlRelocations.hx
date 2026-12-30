package compiler.backend.hl.incremental;

import compiler.backend.hl.HlCode.HlNative;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRemap;
import compiler.backend.hl.incremental.HlSymbolTable.HlTableLengths;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import runtime.ValueText;

/**
 * The functions of a sectioned build (`HlCode.relocations`), each kept as the build that lowered it made it: its code names
 * entries by the indices that build's tables gave its requests (`HlLoweredFunction.requests`), and this says where this build's
 * tables hold them. So a function whose IR and outside facts are the same stays the same object from build to build, however the
 * tables number now, and a section whose functions and entries read the same is kept (`HlSectionWriter`).
 */
class HlRelocations {
	/** Per-function requests and answers for reuse or relocation. A one-shot identity layout needs none. */
	public final lowered:Null<Array<HlLoweredFunction>>;

	/** The same array as HlCode.functions. A dense reader materializes each function from its original indices. */
	final functions:Array<HlFunction>;

	/** By position, the function's index in this build's layout. */
	public final functionIndices:Array<Int>;

	/** By position, the index of the function's type in this build's tables. */
	public final functionTypes:Array<Int>;

	/** By position, whether some index the function's code uses is another in this build's tables (`fill`). */
	public final moves:Array<Bool>;

	/** The answers the build's requests got, which say where moved indices are; null for identity relocations (`identity`). */
	final answers:Null<HlRequestAnswers>;

	/**
	 * The run of builds whose tables this build's extend (`HlLoweredTables.chain`): an index of a table names the same entry in
	 * every build of one run, so what a section named in one it names in the others. Only an object's type can be defined otherwise
	 * from one to the next (`redefined`).
	 */
	public final chain:Int;

	/** The number of the tables the functions were relocated into (`HlLoweredTables.serial`), 0 when they have none. */
	public final serial:Int;

	/**
	 * What changed since the build that made the tables these extend (`extended`, their serial): the positions whose function is
	 * another object, or relocates otherwise, than there. Null when no such build is known: the tables are new.
	 */
	public final changed:Null<Array<Int>>;

	public final extended:Int;

	/** The types that are defined otherwise than there, by index: a section that defines one reads otherwise. */
	public final redefined:Array<Int>;

	/** The globals there that nothing names any more, by index (`HlSymbolTable.dropped`): no section owns them. */
	public final dropped:Array<Int>;

	public function new(functions:Array<HlFunction>, lowered:Null<Array<HlLoweredFunction>>,
			functionIndices:Array<Int>, functionTypes:Array<Int>,
			moves:Array<Bool>, answers:Null<HlRequestAnswers>, chain:Int, serial:Int = 0, extended:Int = 0,
			?changed:Array<Int>, ?redefined:Array<Int>, ?dropped:Array<Int>) {
		this.functions = functions;
		this.chain = chain;
		this.lowered = lowered;
		this.functionIndices = functionIndices;
		this.functionTypes = functionTypes;
		this.moves = moves;
		this.answers = answers;
		this.serial = serial;
		this.extended = extended;
		this.changed = changed;
		this.redefined = redefined ?? [];
		this.dropped = dropped ?? [];
	}

	/**
	 * The relocations of a live or one-shot build. Live tables only grow within a module identity and never renumber, so each
	 * function keeps its slot and every index its code uses, and one run of builds (`chain`) lasts while the layout does. Tables
	 * numbered `serial` that extend the published ones (`extended`) say which functions were lowered again (`changed`).
	 */
	public static function identity(functions:Array<HlFunction>, lowered:Null<Array<HlLoweredFunction>>,
			chain:Int, serial:Int = 0, extended:Int = 0,
			?changed:Array<Int>):HlRelocations {
		var indices:Array<Int> = [], types:Array<Int> = [], moves:Array<Bool> = [];
		for (fn in functions) {
			indices.push(fn.functionIndex);
			types.push(fn.type);
			moves.push(false);
		}
		return new HlRelocations(functions, lowered, indices, types, moves, null, chain, serial, extended, changed);
	}

	/** Fills `remap` with where this build's tables hold each index the function at `position` uses. */
	public function fill(position:Int, remap:HlRemap):Void {
		var known = answers;
		if (known == null || lowered == null)
			throw new InternalError('HashLink sections: function at $position has identity relocations');
		var conflict = HlLink.fill(lowered[position], known, remap);
		if (conflict != null)
			throw new InternalError('HashLink sections: ${lowered[position].name} was kept although $conflict');
	}

	/** The function at `position` with this build's indices, for a reader of the dense module: itself when none moved. */
	public function materialize(position:Int, remap:HlRemap):HlFunction {
		var fn = functions[position];
		if (!moves[position] && functionIndices[position] == fn.functionIndex)
			return fn;
		fill(position, remap);
		return HlLink.rewritten(fn, functionIndices[position], remap);
	}
}

/**
 * The tables a build lowered and relocated its functions into, with the answers its requests got and its String
 * constants. A sectioned build names entries by key, so their order is no one's concern: the next build with the same settings
 * extends these tables instead of making its own, defining again the objects whose declarations changed
 * (`HlLoweredDeclarations.changes`), and every request answered here keeps its answer unless it is about one of those
 * (`HlRequestAnswers.refresh`), so a function kept from here asks nothing. Entries no function names any more stay, but for the
 * globals a section would still own (`HlDeclarationLower.dropUnnamedGlobals`), until a build starts afresh, as it does once most of them may
 * be such (`outgrown`).
 */
class HlLoweredTables {
	/** How long the tables of the first build of the run were. */
	public final begun:HlTableLengths;

	/** What lowering made of the declarations, or null for tables of a compile that keeps no session, which no build extends. */
	public final declarations:Null<HlLoweredDeclarations>;

	/** The function layout, which a build that extends these tables goes on from. */
	public final slots:HlFunctionSlots;

	/** The settings the functions were lowered with (`HlLower.settings`). */
	final settings:String;

	public final tables:HlSymbolTable;
	public final answers:HlRequestAnswers;
	public final constants:Array<compiler.backend.hl.HlCode.HlConstant>;

	/**
	 * Which run of builds extending one another's tables these are: within one, an index names the same entry in every build
	 * (`HlRelocations.chain`).
	 */
	public final chain:Int;

	/**
	 * The number the session gave these tables (`HlFunctionQueries.numberTables`), which no other tables have; 0 for tables of a
	 * compile that keeps no session.
	 */
	public final serial:Int;

	/** The ordered function names (`code.functionNames`) of the build that made these tables. */
	public final functionNames:Array<String>;

	/** The ordered function indices (`relocations.functionIndices`) of the build that made these tables. */
	public final functionIndices:Null<Array<Int>>;

	/** The `IrFunction` list of the build that made these tables, for O(1)-per-function identity change detection. */
	public final programFunctions:Array<compiler.ir.IrFunction>;

	/** By position, the functions as that build lowered or kept them. */
	public final lowered:Array<HlLoweredFunction>;

	/** By position, the `HlFunction` values of `code.functions` from that build. */
	public final codeFunctions:Array<HlFunction>;

	/** By position, the relocated function type indices from that build. */
	public final relocatedTypes:Array<Int>;

	/** By position, whether each function moved indices in that build. */
	public final relocatedMoves:Array<Bool>;

	/** Count of moved functions in `relocatedMoves`. */
	public final movedCount:Int;

	/**
	 * Epoch shared across consecutive builds whose tables, declarations, and slot layout are unchanged, so unchanged slots
	 * stay validly relocated without updating `relocatedIn` for every function.
	 */
	public final relocationEpoch:Int;

	/** The `ProgramChange.producer` run that produced `programFunctions`, or 0 when untracked. */
	public final inputProducer:Int;

	public function new(begun:HlTableLengths, declarations:Null<HlLoweredDeclarations>, slots:HlFunctionSlots,
			settings:String, tables:HlSymbolTable, answers:HlRequestAnswers,
			constants:Array<compiler.backend.hl.HlCode.HlConstant>,
			chain:Int, serial:Int, functionNames:Array<String>, functionIndices:Null<Array<Int>>,
			programFunctions:Array<compiler.ir.IrFunction>, lowered:Array<HlLoweredFunction>,
			codeFunctions:Array<HlFunction>, relocatedTypes:Array<Int>, relocatedMoves:Array<Bool>,
			movedCount:Int, relocationEpoch:Int, inputProducer:Int) {
		this.chain = chain;
		this.serial = serial;
		this.settings = settings;
		this.begun = begun;
		this.declarations = declarations;
		this.slots = slots;
		this.tables = tables;
		this.answers = answers;
		this.constants = constants;
		this.functionNames = functionNames;
		this.functionIndices = functionIndices;
		this.programFunctions = programFunctions;
		this.lowered = lowered;
		this.codeFunctions = codeFunctions;
		this.relocatedTypes = relocatedTypes;
		this.relocatedMoves = relocatedMoves;
		this.movedCount = movedCount;
		this.relocationEpoch = relocationEpoch;
		this.inputProducer = inputProducer;
	}

	/**
	 * What a build with the layout `slots` and `settings` lowers of its declarations to extend these tables, or null when it makes
	 * its own.
	 */
	public function changes(program:IrProgram, runtimeEnums:Array<IrEnum>, natives:Array<IrNative>,
			dispatchNatives:Array<IrNative>, typedEntries:Map<String, Array<IrObjectMethod>>, slots:HlFunctionSlots,
			settings:String):Null<HlDeclarationChanges> {
		var kept = declarations;
		return (kept == null || settings != this.settings || !slots.continues(this.slots)
			|| outgrown()) ? null : kept.changes(program, runtimeEnums, natives, dispatchNatives, typedEntries);
	}

	/** Whether the run added as much to the tables as it began with, which is mostly what no function names any more. */
	function outgrown():Bool {
		var now = tables.lengths();
		return now.types > 2 * begun.types || now.strings > 2 * begun.strings || now.globals > 2 * begun.globals
			|| now.ints > 2 * begun.ints + 1024 || now.floats > 2 * begun.floats + 1024;
	}
}

/** What a build lowers of its declarations to extend another's tables (`HlLoweredDeclarations.changes`). */
typedef HlDeclarationChanges = {
	/** The objects to define: those that are new, read otherwise, or inherit from one that does. */
	final objects:Array<IrObject>;

	/** The names of the objects the program has no more. */
	final retired:Array<String>;

	/** The static fields the other build did not have, or had with another type. */
	final staticFields:Array<IrStaticField>;

	/** The names of the static fields the program has no more, or has with another type. */
	final retiredFields:Array<String>;

	/** Whether the module's natives are others. */
	final natives:Bool;

	/** Whether the two list the same declarations in the same order, with nothing to lower. */
	final none:Bool;
}

/**
 * What lowering made of a program's declarations (enums, interfaces, objects, globals and natives) besides the entries of the
 * tables: the index of each object and enum type, the bases of each interface, the objects by name and the natives as the module
 * lists them. It depends on nothing but the declarations it was made from, the function layout and the settings, so a build keeps
 * what it holds of every declaration that reads the same (`IrDeclarationEquality`), with the tables it filled, and lowers only
 * the others (`changes`). Nothing changes any of it once made.
 */
class HlLoweredDeclarations {
	public final objectTypes:Map<String, Int>;
	public final enumTypes:Map<String, Int>;
	public final interfaceBases:Map<String, Array<String>>;
	public final objectsByName:SymbolMap<IrObject>;
	public final nativeVisible:SymbolMap<Bool>;
	public final natives:Array<HlNative>;
	public final runtimeNatives:Array<IrNative>;
	public final runtimeNativesByName:Map<String, IrNative>;
	public final dispatchNatives:Array<IrNative>;

	final enums:Array<IrEnum>;
	final runtimeEnums:Array<IrEnum>;
	final interfaces:Array<IrInterface>;
	final objects:Array<IrObject>;
	final staticFields:Array<IrStaticField>;
	final programNatives:Array<IrNative>;
	final typedEntries:Map<String, Array<IrObjectMethod>>;

	/**
	 * The class ids the program had (`IrProgram.classIds`), which each class's object type carries. A build that keeps no running
	 * objects numbers its classes afresh when the class tree changes (`IrClassIds.numberClasses`), so a class whose declaration reads
	 * the same can have another id.
	 */
	final classIds:Map<String, Int>;

	/** Copies of the lists it was made from: a later stage may add to a program's list. */
	public function new(program:IrProgram, runtimeEnums:Array<IrEnum>,
			runtimeNatives:Array<IrNative>, dispatchNatives:Array<IrNative>,
			typedEntries:Map<String, Array<IrObjectMethod>>,
			objectTypes:Map<String, Int>,
			enumTypes:Map<String, Int>, interfaceBases:Map<String, Array<String>>,
			objectsByName:SymbolMap<IrObject>, nativeVisible:SymbolMap<Bool>,
			natives:Array<HlNative>) {
		enums = program.enums.copy();
		this.runtimeEnums = runtimeEnums.copy();
		interfaces = program.interfaces.copy();
		objects = program.objects.copy();
		staticFields = program.staticFields.copy();
		programNatives = program.natives.copy();
		this.runtimeNatives = runtimeNatives.copy();
		this.runtimeNativesByName = [for (native in this.runtimeNatives) native.name => native];
		this.dispatchNatives = dispatchNatives.copy();
		this.typedEntries = typedEntries;
		classIds = program.classIds.ids;
		this.objectTypes = objectTypes;
		this.enumTypes = enumTypes;
		this.interfaceBases = interfaceBases;
		this.objectsByName = objectsByName;
		this.nativeVisible = nativeVisible;
		this.natives = natives.copy();
	}

	/** Whether `now` matches the program's declared natives these declarations were made from. */
	public function sameProgramNatives(now:Array<IrNative>):Bool
		return same(programNatives, now, Equality.sameNative);

	/** Whether lowering these declarations would make what this holds. */
	public function holds(program:IrProgram, runtimeEnums:Array<IrEnum>,
			natives:Array<IrNative>, dispatchNatives:Array<IrNative>,
			typedEntries:Map<String, Array<IrObjectMethod>>):Bool {
		var found = changes(program, runtimeEnums, natives, dispatchNatives, typedEntries);
		return found != null && found.none;
	}

	/**
	 * What a build with these declarations lowers on top of what this holds. Null when one changed that the types of others are
	 * made from (an enum, an interface, what is a value object): such a build lowers all of them.
	 */
	public function changes(program:IrProgram, runtimeEnums:Array<IrEnum>,
			natives:Array<IrNative>, dispatchNatives:Array<IrNative>,
			typedEntries:Map<String, Array<IrObjectMethod>>):Null<HlDeclarationChanges> {
		if (!same(enums, program.enums, Equality.sameEnum) || !same(this.runtimeEnums, runtimeEnums, Equality.sameEnum)
			|| !same(interfaces, program.interfaces, Equality.sameInterface))
			return null;
		var classIds = program.classIds.ids,
			sameIds = classIds == this.classIds,
			sameEntries = sameEntries(typedEntries);
		var changed = new SymbolMap<Bool>(),
			changes = 0,
			known = 0,
			sameOrder = objects.length == program.objects.length;
		for (index in 0...program.objects.length) {
			var object = program.objects[index],
				was = index < objects.length && objects[index].name == object.name ? objects[index] : null;
			if (was == null) {
				sameOrder = false;
				was = objectsByName.get(SymbolTable.intern(object.name));
			}
			if (was != null) {
				known++;
				if ((was == object || Equality.sameObject(was, object))
					&& (sameIds || classIds.get(object.name) == this.classIds.get(object.name))
					&& (sameEntries || sameMethods(typedEntries.get(object.name), this.typedEntries.get(object.name))))
					continue;
				if (was.isValue != object.isValue)
					return null;
			}
			changed.set(SymbolTable.intern(object.name), true);
			changes++;
		}
		var retired:Array<String> = [];
		if (known < objects.length) {
			var present = new SymbolMap<Bool>();
			for (object in program.objects)
				present.set(SymbolTable.intern(object.name), true);
			for (object in objects)
				if (!present.exists(SymbolTable.intern(object.name)))
					retired.push(object.name);
		}
		var addedFields = fieldsWithout(program.staticFields, staticFields),
			retiredFields = fieldsWithout(staticFields, program.staticFields);
		var sameNatives = same(runtimeNatives, natives, Equality.sameNative)
			&& same(this.dispatchNatives, dispatchNatives, Equality.sameNative);
		return {
			objects: changes == 0 ? [] : withDescendants(program.objects, changed),
			retired: retired,
			staticFields: addedFields,
			retiredFields: [for (field in retiredFields) field.name],
			natives: !sameNatives,
			none: sameOrder && sameIds && changes == 0 && addedFields.length == 0 && retiredFields.length == 0
				&& sameNatives
		};
	}

	/** The objects of `changed`, with those that inherit from one: a type lists its fields and methods after its base's. */
	static function withDescendants(objects:Array<IrObject>, changed:SymbolMap<Bool>):Array<IrObject> {
		var bases = new SymbolMap<SymbolId>();
		for (object in objects)
			if (object.base != null)
				bases.set(SymbolTable.intern(object.name), SymbolTable.intern(ValueText.of(object.base)));
		return [for (object in objects) if ({var at: Null<SymbolId> = SymbolTable.intern(object.name);
		while (at != null && !changed.exists(at))
			at = bases.get(at);
		at != null;
		}) object];
	}

	/** The fields of `fields` that `others` does not have, or has with another type. */
	static function fieldsWithout(fields:Array<IrStaticField>, others:Array<IrStaticField>):Array<IrStaticField> {
		if (same(fields, others, Equality.sameStaticField))
			return [];
		var byName:Map<String, IrStaticField> = [for (field in others) field.name => field];
		return [for (field in fields) if ({var other = byName.get(field.name);
		other == null || !Equality.sameStaticField(other, field);
		}) field];
	}

	static function same<T>(kept:Array<T>, now:Array<T>, equal:(T, T) -> Bool):Bool {
		if (kept == now)
			return true;
		if (kept.length != now.length)
			return false;
		for (index in 0...kept.length)
			if (kept[index] != now[index] && !equal(kept[index], now[index]))
				return false;
		return true;
	}

	function sameEntries(now:Map<String, Array<IrObjectMethod>>):Bool {
		var count = 0;
		for (name => methods in now) {
			if (!sameMethods(typedEntries.get(name), methods))
				return false;
			count++;
		}
		for (_ in typedEntries)
			count--;
		return count == 0;
	}

	static function sameMethods(kept:Null<Array<IrObjectMethod>>, now:Null<Array<IrObjectMethod>>):Bool {
		if (kept == null || now == null)
			return kept == now;
		if (kept.length != now.length)
			return false;
		for (index in 0...kept.length)
			if (kept[index].name != now[index].name || kept[index].functionName != now[index].functionName)
				return false;
		return true;
	}
}

private typedef Equality = compiler.ir.IrDeclarationEquality;
