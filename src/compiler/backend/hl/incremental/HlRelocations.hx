package compiler.backend.hl.incremental;

import compiler.backend.hl.HlCode.HlNative;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRemap;
import compiler.backend.hl.incremental.HlSymbolTable.HlTableLengths;
import compiler.core.InternalError;
import compiler.ir.Ir;

/**
 * The functions of a sectioned build (`HlCode.relocations`), each kept as the build that lowered it made it: its code names
 * entries by the indices that build's tables gave its requests (`HlLoweredFunction.answers`), and this says where this build's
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
	 * every build of one run, so what a section named in one it names in the others.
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

	/** Whether a function of `changed` may have another type than there: what imports it then reads another type. */
	public final retyped:Bool;

	public function new(functions:Array<HlFunction>, lowered:Null<Array<HlLoweredFunction>>,
			functionIndices:Array<Int>, functionTypes:Array<Int>,
			moves:Array<Bool>, answers:Null<HlRequestAnswers>, chain:Int, serial:Int = 0, extended:Int = 0,
			?changed:Array<Int>, retyped:Bool = true) {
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
		this.retyped = retyped;
	}

	/**
	 * The relocations of a live or one-shot build. Live tables only grow within a module identity and never renumber, so each
	 * function keeps its slot and every index its code uses, and one run of builds (`chain`) lasts while the layout does. Tables
	 * numbered `serial` that extend the published ones (`extended`) say which functions were lowered again (`changed`).
	 */
	public static function identity(functions:Array<HlFunction>, lowered:Null<Array<HlLoweredFunction>>,
			chain:Int, serial:Int = 0, extended:Int = 0,
			?changed:Array<Int>, retyped:Bool = true):HlRelocations {
		var indices:Array<Int> = [], types:Array<Int> = [], moves:Array<Bool> = [];
		for (fn in functions) {
			indices.push(fn.functionIndex);
			types.push(fn.type);
			moves.push(false);
		}
		return new HlRelocations(functions, lowered, indices, types, moves, null, chain, serial, extended, changed, retyped);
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
 * constants. A sectioned build names entries by key, so their order is no one's concern: the next build with the same settings,
 * metadata and function layout extends these tables instead of making its own, and every request answered here keeps its answer, so a
 * function kept from here asks nothing. Entries no function names any more stay until a build starts afresh.
 */
class HlLoweredTables {
	/** How long the tables were as the declarations left them, before any function's requests. */
	public final metadata:HlTableLengths;

	/** What lowering made of the declarations, or null for tables of a compile that keeps no session, which no build extends. */
	public final declarations:Null<HlLoweredDeclarations>;

	/** The function layout: the name in each slot. */
	public final slots:Array<String>;

	/** The settings the functions were lowered with (`HlLower.settings`). */
	final settings:String;

	public final tables:HlSymbolTable;
	public final answers:HlRequestAnswers;
	public final constants:Array<compiler.backend.hl.HlCode.HlConstant>;

	/**
	 * Which run of builds extending one another's tables these are: within one, an index names the same entry in every build,
	 * as nothing an entry is changes once made (`HlRelocations.chain`).
	 */
	public final chain:Int;

	/**
	 * The number the session gave these tables (`HlFunctionQueries.numberTables`), which no other tables have; 0 for tables of a
	 * compile that keeps no session.
	 */
	public final serial:Int;

	/** The slot layout map (`name => slotIndex`) from the build that made these tables, reused when layout matches. */
	public final slotLayout:Null<Map<String, Int>>;

	/** The ordered function names (`code.functionNames`) of the build that made these tables. */
	public final functionNames:Null<Array<String>>;

	/** The ordered function indices (`relocations.functionIndices`) of the build that made these tables. */
	public final functionIndices:Null<Array<Int>>;

	/** The `IrFunction` list of the build that made these tables, for O(1)-per-function identity change detection. */
	public final programFunctions:Null<Array<compiler.ir.IrFunction>>;

	public function new(metadata:HlTableLengths, declarations:Null<HlLoweredDeclarations>, slots:Array<String>,
			settings:String, tables:HlSymbolTable, answers:HlRequestAnswers,
			constants:Array<compiler.backend.hl.HlCode.HlConstant>,
			chain:Int, serial:Int, ?slotLayout:Map<String, Int>, ?functionNames:Array<String>,
			?functionIndices:Array<Int>, ?programFunctions:Array<compiler.ir.IrFunction>) {
		this.chain = chain;
		this.serial = serial;
		this.settings = settings;
		this.metadata = metadata;
		this.declarations = declarations;
		this.slots = slots;
		this.tables = tables;
		this.answers = answers;
		this.constants = constants;
		this.slotLayout = slotLayout;
		this.functionNames = functionNames;
		this.functionIndices = functionIndices;
		this.programFunctions = programFunctions;
	}

	/**
	 * Whether `symbols`, the tables as this build's metadata left them, the layout `slots` and `settings` are the ones these
	 * extend.
	 */
	public function fits(symbols:HlSymbolTable, slots:Array<String>, settings:String):Bool
		return symbols != tables && sameLayout(slots, settings)
			&& HlSymbolTable.sameLengths(symbols.lengths(), metadata) && tables.startsWith(symbols);

	/**
	 * What lowering made of the declarations these tables start with, when a build with the layout `slots` and `settings` lowers
	 * declarations that read the same (`HlLoweredDeclarations.holds`): it would make the same, so it extends these tables as they
	 * are. Null otherwise.
	 */
	public function keptDeclarations(program:IrProgram,
			runtimeEnums:Array<IrEnum>,
			natives:Array<IrNative>, dispatchNatives:Array<IrNative>,
			typedEntries:Map<String, Array<IrObjectMethod>>, slots:Array<String>,
			settings:String):Null<HlLoweredDeclarations> {
		var kept = declarations;
		return kept != null && sameLayout(slots, settings)
			&& kept.holds(program, runtimeEnums, natives, dispatchNatives, typedEntries) ? kept : null;
	}

	function sameLayout(slots:Array<String>, settings:String):Bool
		return settings == this.settings && (slots == this.slots || IrObjectTools.sameNames(slots, this.slots));
}

/**
 * What lowering made of a program's declarations (enums, interfaces, objects, globals and natives) besides the entries of the
 * tables: the index of each object and enum type, the bases of each interface, the objects by name and the natives as the module
 * lists them. It depends on nothing but the declarations it was made from, the function layout and the settings, so a build whose
 * declarations read the same part by part (`IrDeclarationEquality`) keeps it, with the tables it filled, and lowers none of them.
 * Nothing changes any of it once made.
 */
@:nullSafety(Strict)
class HlLoweredDeclarations {
	public final objectTypes:Map<String, Int>;
	public final enumTypes:Map<String, Int>;
	public final interfaceBases:Map<String, Array<String>>;
	public final objectsByName:compiler.core.Symbol.SymbolMap<IrObject>;
	public final nativeVisible:compiler.core.Symbol.SymbolMap<Bool>;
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
			objectsByName:compiler.core.Symbol.SymbolMap<IrObject>, nativeVisible:compiler.core.Symbol.SymbolMap<Bool>,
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
		return same(enums, program.enums, Equality.sameEnum) && same(this.runtimeEnums, runtimeEnums, Equality.sameEnum)
			&& same(interfaces, program.interfaces, Equality.sameInterface)
			&& same(objects, program.objects, Equality.sameObject)
			&& same(staticFields, program.staticFields, Equality.sameStaticField)
			&& same(runtimeNatives, natives, Equality.sameNative)
			&& same(this.dispatchNatives, dispatchNatives, Equality.sameNative) && sameEntries(typedEntries)
			&& sameClassIds(program.classIds.ids);
	}

	/** Whether `now` gives every class the id it had. A class id map is never written once made, so most builds share it. */
	function sameClassIds(now:Map<String, Int>):Bool {
		if (now == classIds)
			return true;
		var count = 0;
		for (name => id in now) {
			if (classIds.get(name) != id)
				return false;
			count++;
		}
		for (_ in classIds)
			count--;
		return count == 0;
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
			var kept = typedEntries.get(name);
			if (kept == null || kept.length != methods.length)
				return false;
			for (index in 0...kept.length)
				if (kept[index].name != methods[index].name || kept[index].functionName != methods[index].functionName)
					return false;
			count++;
		}
		for (_ in typedEntries)
			count--;
		return count == 0;
	}
}

private typedef Equality = compiler.ir.IrDeclarationEquality;
