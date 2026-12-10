package compiler.hl;

import portable.Lz4;
import compiler.core.InternalError;
import compiler.core.Parallel;
import compiler.hl.HlCode.HlTypeDef;
import compiler.hl.HlFunction.HlInstruction;
import compiler.hl.HlWriter.HlSectionIndices;
import compiler.hl.incremental.HlRelocations;
import compiler.hl.incremental.HlRequestKeys;
import compiler.hl.incremental.HlSymbolRequest.HlRemap;
import compiler.hl.incremental.HlSymbolTable;
import compiler.ir.pipeline.StaticInitializationOrder;
import compiler.semantic.DeclarationOwners;
import compiler.semantic.DeclarationOwners.DeclarationLineage;
import haxe.io.Bytes;
import portable.io.ByteSink;
import portable.io.SegmentedBytes;

/** An HLB 9 module (`HlSectionWriter.write`) and the function indices the loader gives it. */
typedef HlSectionOutput = {
	final bytes:SegmentedBytes;

	/**
	 * By function index in the dense module, the index the loader's link gives the function or native: functions in section and
	 * declaration order, then natives in order of first declaration. -1 for a native no section declares, as nothing calls it.
	 */
	final linkedIndices:Array<Int>;

	/** Whether `linkedIndices` may read otherwise than the last write's, which the cache passed was made with. */
	final relinked:Bool;

	/** What the next build keeps its sections from. */
	final cache:HlSectionCache;

	/** The sections in file order, each with its bytes and digest: what a live patch replaces when they changed. */
	final written:Array<HlWrittenSection>;

	/**
	 * The module's build id: the SHA-256, as lowercase hexadecimal, of what precedes the sections (the header, the directory
	 * and the program record). The rest of the file is the sections' bytes, which the directory names by length and digest,
	 * so the id follows the whole content while costing what the directory does, not what the sections do.
	 */
	final buildId:String;

	/**
	 * How many sections the module has, how many of them this build encoded (it kept the others), and how many of those came
	 * out other than they were.
	 */
	final sections:Int;

	final encoded:Int;
	final changed:Int;
}

/** A section as a build wrote it: its module path, its bytes and their digest (`HlSectionEntry`), as 16 hexadecimal digits. */
typedef HlWrittenSection = {
	final path:String;
	final bytes:Bytes;
	final digest:String;
}

/**
 * Writes a dense module (`HlCode`) as HLB 9: one section per module with module-local tables, which names what it uses from
 * other sections by key, and which the VM links when it loads the file (docs/design/MODULE_SECTIONS.md, section 1).
 *
 * Every entry has a home section, the module that declares what it is named after, or the shared section (`declaringModule`):
 * - A function goes with the declaration its name is qualified by: a method, a lambda, a specialization or a dispatcher with
 *   the type or module function it serves. A function named after no declaration (structure printers, runtime helpers, the boot
 *   functions) goes to the shared section.
 * - A class, enum or interface goes with its declaration, an enum tag with its enum. String, the runtime headers and the
 *   anonymous structures are shared definitions, which every section that uses them defines.
 * - A class value or enum constant global goes with its type, a static with its declaration. A literal constant is no one's:
 *   each section has the ones it uses.
 * - A source snapshot goes with the module of its file.
 * So homes depend on declarations alone, never on what code uses what, and an edit changes only the sections whose content it
 * changes.
 *
 * A section names its function by its name, its types and globals by their symbol names, so a section's bytes depend only on
 * what it owns and on the keys of what it uses. A section whose encoding would read the same as last build's is kept as it was
 * (`HlSectionCache`). When this module's tables extend the last write's, its lowering says which functions changed
 * (`HlRelocations.changed`), and the write takes every other section as it was without checking what it reads (`continueHomes`):
 * a body edit's write costs what the edit changed, not what the program has.
 *
 * The module is a sectioned build's (`HlCode.relocations`): each function is the object the build that lowered it made, with
 * that build's indices, and the writer finds what they name in this build's tables. Its section-local tables never depend on
 * how the dense tables are numbered: each is in order of first use, and an entry is its content.
 */
@:allow(compiler.hl)
class HlSectionWriter {
	public static inline final VERSION = 9;

	/** Default worker count for parallel per-section encoding when 2 or more sections need encoding. */
	static inline final DEFAULT_SECTION_THREADS = 4;

	/** The section that holds what no module owns. Not a module path, so no module's section can take it. */
	public static inline final SHARED_SECTION = "$shared";

	static inline final FILE_DEBUG = 1;
	static inline final SECTION_CODE = 1;
	/** Version 2 gives object types their class id, version 3 the interfaces they implement (the HLB 11 type layout). */
	static inline final SECTION_CODE_VERSION = 3;
	static inline final SECTION_LZ4 = 1;
	static inline final ROLE_STRUCTURAL = 0;
	static inline final ROLE_OWNED = 1;
	static inline final ROLE_SHARED = 2;

	/** `typeHomes` of a type no section owns: a structural type, or a shared definition. */
	static inline final STRUCTURAL = -1;

	static inline final SHARED_DEFINITION = -2;

	/** `globalHomes` of a literal constant. */
	static inline final CONSTANT = -1;

	/** `globalHomes` of a global `placeGlobals` has not placed yet. */
	static inline final UNPLACED = -2;

	/**
	 * The kinds of what a function's code names (`HlLoweredFunction.uses`): the tables of `HlRequestKeys`, then a debug name,
	 * a string only a development build writes.
	 */
	static inline final USE_INT = HlRequestKeys.INTS;

	static inline final USE_FLOAT = HlRequestKeys.FLOATS;
	static inline final USE_STRING = HlRequestKeys.STRINGS;
	static inline final USE_TYPE = HlRequestKeys.TYPES;
	static inline final USE_GLOBAL = HlRequestKeys.GLOBALS;
	static inline final USE_FUNCTION = HlRequestKeys.FUNCTIONS;
	static inline final USE_DEBUG_NAME = HlRequestKeys.FUNCTIONS + 1;

	/**
	 * Writes `code` as HLB 9. `modules` gives the content hash of each module's file by the module's path, and `declarations`
	 * the module that declares each type: together they decide every home. `compression` is the LZ4 level of the sections
	 * (Lz4), or null to store them as they are; without the HashLink natives they are stored as they are. A section of
	 * `previous` (the last build's) whose encoding would read the same is kept. `checkReuse` encodes the kept sections again to
	 * check they are the same, and links the result as the loader does (`HlStaticLink`). Without `memoize`, for a compile no
	 * later build follows, the sections' reads are not taken and the cache returned keeps none. `patchable`, for a module a live
	 * host patches: its shared section defines the String object and declares every native of the layout whether or not its
	 * code uses them, since the String constants a patch adds are made of it and the runtime makes them only of the types the
	 * running module has, and a patch can call a native only the running module declares.
	 */
	public static function write(code:HlCode, modules:Map<String, Int>, declarations:DeclarationOwners,
			?compression:Int, checkReuse:Bool = false, ?previous:HlSectionCache, memoize:Bool = true,
			patchable:Bool = false):HlSectionOutput {
		var writer = new HlSectionWriter(code, compression, patchable),
			cache = HlSectionCache.following(previous, writer.format(), modules, declarations);
		var output = writer.encode(cache, modules, declarations, checkReuse, memoize);
		if (checkReuse)
			HlStaticLink.link(output.bytes.flatten());
		return output;
	}

	/**
	 * The module that declares what `name` (a function's, type's or global's) is named after, or null for none. A generated
	 * name spells the declaration it serves among its parts: `$lambda:pkg.Type.method:...`, `$generic:pkg.Type.method[...]<...>`,
	 * `$dispatch:pkg.Type.method`, `pkg.Mod$fields.x`; the first part, up to its type arguments, that names a declared type or a
	 * module (its longest dotted prefix that does) decides. A structure printer serves no declaration: printers go together
	 * to the shared section (docs/design/MODULE_SECTIONS.md, section 9).
	 */
	public static function declaringModule(name:String, declarations:DeclarationOwners,
			modules:Map<String, Int>):Null<String> {
		if (StringTools.startsWith(name, STRUCTURE_PRINTER))
			return null;
		var end = 0;
		while (end < name.length && !endsDeclaration(name.charCodeAt(end)))
			end++;
		var start = 0;
		while (start < end) {
			var stop = name.indexOf(":", start);
			if (stop < 0 || stop > end)
				stop = end;
			var from = start;
			while (from < stop && name.charCodeAt(from) == "$".code)
				from++;
			var cut = name.indexOf("$", from);
			var to = cut < 0 || cut > stop ? stop : cut;
			while (to > from) {
				var candidate = name.substring(from, to), module = declarations.get(candidate);
				if (module != null)
					return module;
				if (modules.exists(candidate))
					return candidate;
				to = name.lastIndexOf(".", to - 1);
				if (to < from)
					break;
			}
			start = stop + 1;
		}
		return null;
	}

	static inline final STRUCTURE_PRINTER = "$anon:";

	/** The section `name` is keyed in: the module that declares what it is named after, or the shared section. */
	public static function homeOf(name:String, declarations:DeclarationOwners, modules:Map<String, Int>):String
		return declaringModule(name, declarations, modules) ?? SHARED_SECTION;

	/** Where the declaration part of a generated name ends: its type arguments, its layout, a lambda's place. */
	static inline function endsDeclaration(code:Int):Bool
		return code == "[".code || code == "<".code || code == "{".code || code == "(".code || code == "#".code
			|| code == "@".code;

	final code:HlCode;
	final relocations:HlRelocations;
	final compression:Null<Int>;

	/** The String object's type, which a patchable module's shared section defines (`write`), or -1. */
	final definedString:Int;

	/** A module a live host patches, whose shared section declares every native of the layout (`write`). */
	final patchable:Bool;
	final hasDebug:Bool;
	final spans:Bool;

	/** Section paths in file order; the shared section, when it holds anything, last. */
	var paths:Array<String> = [];

	/** By position in `code.functions`, its section. */
	var functionHomes:Array<Int> = [];

	/** By type index: its section, `STRUCTURAL` or `SHARED_DEFINITION`. */
	var typeHomes:Array<Int> = [];

	/** By global index: its section or `CONSTANT`. */
	var globalHomes:Array<Int> = [];

	/** By function index: the position in `code.functions`, or -1 for a native. */
	final functionPositions:Array<Int> = [];

	/** By function index: the position in `code.natives`, or -1 for a function. */
	final nativePositions:Array<Int> = [];

	/** By global index: its constant in `code.constants`, or -1. */
	final constantOfGlobal:Array<Int> = [];

	/** By global index: the type whose class value it holds, or -1. */
	final valueOfGlobal:Array<Int> = [];

	/** By source hash, the section that carries the snapshot. */
	var snapshotHomes:Map<Int, Int> = [];

	/** By path, the section's position in `paths`. */
	var sectionIds:Map<String, Int> = [];

	/** The files of every section of a module without lines, or of a write that lays out none (`filesOf`). */
	final noFiles:Array<Int> = [];

	/** By section: the positions in `code.functions`, and the types and globals, it owns, each in order. */
	var ownedFunctions:Array<Array<Int>> = [];

	var ownedTypes:Array<Array<Int>> = [];
	var ownedGlobals:Array<Array<Int>> = [];

	function new(code:HlCode, compression:Null<Int>, patchable:Bool) {
		this.code = code;
		var relocated = code.relocations;
		if (relocated == null)
			throw new InternalError("A module of sections is written from a sectioned build's lowering");
		relocations = relocated;
		this.compression = compression;
		this.patchable = patchable;
		var string = -1;
		if (patchable)
			for (index in 0...code.types.length)
				switch code.types[index] {
					case Object(name, _, _, _, _, _, _, _) if (code.strings[name] == "String"): string = index;
					default:
				}
		definedString = string;
		var debug = false;
		for (fn in code.functions)
			if (fn.debugLocations.length > 0) {
				debug = true;
				break;
			}
		hasDebug = debug;
		var withSpans = false;
		for (section in code.debugSections)
			if (section.kind == HlWriter.OPCODE_SOURCE_SPANS)
				withSpans = true;
		spans = withSpans;
		if (code.functionNames.length != code.functions.length)
			throw new InternalError("A module of sections needs the name of every function");
		var maxIndex = -1;
		for (position in 0...code.functions.length) {
			var idx = relocations.functionIndices[position];
			if (idx > maxIndex)
				maxIndex = idx;
		}
		for (position in 0...code.natives.length) {
			var idx = code.natives[position].functionIndex;
			if (idx > maxIndex)
				maxIndex = idx;
		}
		var slotCount = maxIndex + 1;
		fill(functionPositions, slotCount);
		fill(nativePositions, slotCount);
		for (position in 0...code.functions.length)
			functionPositions[relocations.functionIndices[position]] = position;
		for (position in 0...code.natives.length)
			nativePositions[code.natives[position].functionIndex] = position;
		fill(constantOfGlobal, code.globals.length);
		for (index in 0...code.constants.length)
			constantOfGlobal[code.constants[index].global] = index;
		fill(valueOfGlobal, code.globals.length);
		for (index in 0...code.types.length)
			switch code.types[index] {
				case Object(_, _, global, _, _, _, _, _) | Structure(_, global, _, _, _) if (global > 0):
					valueOfGlobal[global - 1] = index;
				default:
			}
	}

	static function sectionThreads():Int {
		var configured = Sys.getEnv("HAXEON_SECTION_THREADS");
		if (configured != null) {
			var parsed = Std.parseInt(configured);
			if (parsed != null && parsed >= 1)
				return parsed;
		}
		return DEFAULT_SECTION_THREADS;
	}

	/** What sections are encoded with besides their content: a section of another format is never kept. */
	function format():String
		return (hasDebug ? "debug" : "plain") + (spans ? "+spans" : "") + ":" + compression;

	static function fill(values:Array<Int>, length:Int):Void {
		values.resize(length);
		for (index in 0...length)
			values[index] = -1;
	}

	static function setAt(values:Array<Int>, index:Int, value:Int):Void {
		while (values.length <= index)
			values.push(-1);
		values[index] = value;
	}

	// ---- homes

	/**
	 * Gives every function, type, global and snapshot its section (`functionHomes`, `typeHomes`, `globalHomes`, `snapshotHomes`),
	 * puts the sections in file order (`paths`, `sectionIds`) and lists what each owns.
	 */
	function assignHomes(cache:HlSectionCache, modules:Map<String, Int>, declarations:DeclarationOwners):Void {
		var ids:Map<String, Int> = [], named:Array<String> = [];
		function section(module:String):Int {
			var id = ids.get(module);
			if (id == null) {
				id = named.length;
				ids.set(module, id);
				named.push(module);
			}
			return id;
		}
		functionHomes = [for (position in 0...code.functions.length)
			section(cache.homeOf(code.functionNames[position], declarations, modules))];
		typeHomes = [];
		globalHomes = [];
		placeTypes(0, section, cache, modules, declarations);
		placeGlobals(0, 0, section, cache, modules, declarations);
		snapshotHomes = [];
		if (spans) {
			var byHash = modulesByHash(modules);
			for (snapshot in code.sourceSnapshots)
				snapshotHomes.set(snapshot.sourceHash,
					snapshotSection(snapshot.sourceHash, byHash, section, cache, modules,
					declarations));
		}

		// The sections in file order: modules in path order, the shared section last.
		var order = cache.orderOf(named);
		var renumbered = [for (_ in named) -1];
		for (index in 0...order.length)
			renumbered[ids.get(order[index]) ?? throw new InternalError('Section ${order[index]} has no id')] = index;
		paths = order;
		sectionIds = [for (index in 0...order.length) order[index] => index];
		functionHomes = [for (home in functionHomes) renumbered[home]];
		typeHomes = [for (home in typeHomes) home >= 0 ? renumbered[home] : home];
		globalHomes = [for (home in globalHomes) home >= 0 ? renumbered[home] : home];
		for (hash => home in snapshotHomes)
			snapshotHomes.set(hash, renumbered[home]);
		ownedFunctions = [for (_ in paths)[]];
		ownedGlobals = [for (_ in paths)[]];
		ownedTypes = [for (_ in paths)[]];
		for (position in 0...functionHomes.length)
			ownedFunctions[functionHomes[position]].push(position);
		for (global in 0...globalHomes.length)
			if (globalHomes[global] >= 0)
				ownedGlobals[globalHomes[global]].push(global);
		for (type in 0...typeHomes.length)
			if (typeHomes[type] >= 0)
				ownedTypes[typeHomes[type]].push(type);
	}

	/** The homes of the types from `from` on, by `section` of the module each belongs to. */
	function placeTypes(from:Int, section:String->Int, cache:HlSectionCache, modules:Map<String, Int>,
			declarations:DeclarationOwners):Void {
		var types = code.types;
		typeHomes.resize(types.length);
		for (index in from...types.length)
			typeHomes[index] = switch types[index] {
				case Object(name, _, _, _, _, _, _, _) | Structure(name, _, _, _, _):
					HlSymbolTable.isSharedDefinition(code.strings[name])
						? SHARED_DEFINITION : section(cache.homeOf(typeKey(index), declarations, modules));
				case Enum(name, _, _) | Virtual(name, _):
					section(cache.homeOf(code.strings[name], declarations, modules));
				default: STRUCTURAL;
			};
		for (index in from...types.length)
			switch types[index] {
				case EnumTag(boxed, _):
					typeHomes[index] = typeHomes[boxed] >= 0 ? typeHomes[boxed] : section(SHARED_SECTION);
				default:
			}
	}

	/**
	 * The homes of the globals from `globals` on: a type's value or enum constants go with it, a static with its declaration; a
	 * literal constant is no one's. A type's globals are as old as it is, so only the types from `types` on can own them.
	 */
	function placeGlobals(types:Int, globals:Int, section:String->Int, cache:HlSectionCache, modules:Map<String, Int>,
			declarations:DeclarationOwners):Void {
		globalHomes.resize(code.globals.length);
		for (global in globals...code.globals.length)
			globalHomes[global] = constantOfGlobal[global] >= 0 ? CONSTANT : UNPLACED;
		function owner(global:Int, type:Int):Void {
			if (global >= 0 && globalHomes[global] == UNPLACED)
				globalHomes[global] = typeHomes[type] >= 0 ? typeHomes[type] : section(SHARED_SECTION);
		}
		for (index in types...code.types.length)
			switch code.types[index] {
				case Object(_, _, global, _, _, _, _, _) | Structure(_, global, _, _, _) | Enum(_, global, _):
					owner(global - 1, index);
				case EnumTag(_, cacheGlobals):
					for (global in cacheGlobals)
						owner(global, index);
				default:
			}
		for (global in globals...code.globals.length)
			if (globalHomes[global] == UNPLACED)
				globalHomes[global] = section(cache.homeOf(globalKey(global), declarations, modules));
	}

	/** By content hash, the module of that text first in path order: a snapshot is of a module's file. */
	static function modulesByHash(modules:Map<String, Int>):Map<Int, String> {
		var byHash:Map<Int, String> = [];
		for (module => hash in modules)
			if (!byHash.exists(hash) || StaticInitializationOrder.compareModules(module, byHash.get(hash)) < 0)
				byHash.set(hash, module);
		return byHash;
	}

	/** The section of the snapshot of the text with hash `hash` (`HashLinkBackendSession.attachSourceSnapshots`). */
	function snapshotSection(hash:Int, byHash:Map<Int, String>, section:String->Int, cache:HlSectionCache,
			modules:Map<String, Int>, declarations:DeclarationOwners):Int {
		var module = byHash.get(hash);
		return section(module == null ? SHARED_SECTION : cache.homeOf(module, declarations, modules));
	}

	/**
	 * Whether this module's homes are `last`'s, the last write's, with what it adds: its tables extend the ones `last` was
	 * written from (`HlRelocations.extended`), so every index names what it named there, its functions are in the same places,
	 * the homes are worked out from the same declarations and modules, and it only adds types and globals.
	 */
	function continues(last:HlSectionLayout, cache:HlSectionCache):Bool
		return relocations.changed != null && relocations.extended == last.serial && cache.sameHomes
			&& code.natives.length == last.natives && code.types.length >= last.types
			&& code.globals.length >= last.globals && sameInts(relocations.functionIndices, last.functionIndices);

	/**
	 * Takes the homes of `last`, which this module continues (`continues`), with homes for the types and globals it adds, and marks
	 * the sections whose encoding may read otherwise than when `last` was written: those owning a function `HlRelocations.changed`
	 * names, or a type or global this module adds, those whose functions' lines are in a file whose text changed (`HlSectionEntry.files`),
	 * those whose snapshots changed, and every one when a changed function may have another type (`HlRelocations.retyped`), which
	 * its importers read. Null when what it adds needs a section `last` did not have: the homes are then assigned afresh.
	 */
	function continueHomes(last:HlSectionLayout, cache:HlSectionCache, modules:Map<String, Int>,
			declarations:DeclarationOwners):Null<Array<Bool>> {
		paths = last.paths;
		sectionIds = last.ids;
		typeHomes = last.typeHomes;
		globalHomes = last.globalHomes;
		snapshotHomes = last.snapshotHomes;
		ownedFunctions = last.ownedFunctions;
		// The functions' homes from what each section owns, kept as the smaller of the two.
		functionHomes = [for (_ in 0...code.functions.length) 0];
		for (id in 0...paths.length)
			for (position in ownedFunctions[id])
				functionHomes[position] = id;
		ownedTypes = last.ownedTypes;
		ownedGlobals = last.ownedGlobals;
		var marks = [for (_ in paths) false], missing = false;
		function section(module:String):Int {
			var id = sectionIds.get(module);
			if (id == null) {
				missing = true;
				return 0;
			}
			return id;
		}
		// What is added, to copies: a build that fails leaves `last` as it was.
		function own(lists:Array<Array<Int>>, copied:Array<Bool>, home:Int, entry:Int):Void {
			if (!copied[home]) {
				lists[home] = lists[home].copy();
				copied[home] = true;
			}
			lists[home].push(entry);
			marks[home] = true;
		}
		if (code.types.length > last.types) {
			typeHomes = typeHomes.copy();
			placeTypes(last.types, section, cache, modules, declarations);
		}
		if (code.globals.length > last.globals) {
			globalHomes = globalHomes.copy();
			placeGlobals(last.types, last.globals, section, cache, modules, declarations);
		}
		if (missing)
			return null;
		if (code.types.length > last.types) {
			var copied = [for (_ in paths) false];
			ownedTypes = ownedTypes.copy();
			for (type in last.types...code.types.length)
				if (typeHomes[type] >= 0)
					own(ownedTypes, copied, typeHomes[type], type);
		}
		if (code.globals.length > last.globals) {
			var copied = [for (_ in paths) false];
			ownedGlobals = ownedGlobals.copy();
			for (global in last.globals...code.globals.length)
				if (globalHomes[global] >= 0)
					own(ownedGlobals, copied, globalHomes[global], global);
		}
		var changed = relocations.changed;
		if (changed != null)
			for (position in changed)
				marks[functionHomes[position]] = true;
		if (relocations.retyped)
			for (id in 0...marks.length)
				marks[id] = true;
		// A file whose text changed: its old hash, and its new one, which a snapshot may now be of.
		var changedFiles:Null<Map<Int, Bool>> = null, rehashed:Array<Int> = [];
		for (module => hash in last.modules) {
			var now = modules.get(module);
			if (now != hash) {
				if (changedFiles == null)
					changedFiles = [];
				changedFiles.set(hash, true);
				rehashed.push(hash);
				if (now != null) // Else the module is gone: there is no new hash.
					rehashed.push(now);
			}
		}
		if (changedFiles != null)
			for (id in 0...paths.length)
				if (!marks[id])
					for (file in last.sections[id].files)
						if (changedFiles.exists(file)) {
							marks[id] = true;
							break;
						}
		if (spans && (rehashed.length > 0 || !sameSnapshots(code.sourceSnapshots, last.snapshots))) {
			var byHash = modulesByHash(modules), bare:Array<Int> = [];
			snapshotHomes = snapshotHomes.copy();
			// A section that loses a snapshot and owns nothing may be there for no other.
			function lose(home:Int):Void {
				marks[home] = true;
				if (ownedFunctions[home].length == 0 && ownedTypes[home].length == 0 && ownedGlobals[home].length == 0)
					bare.push(home);
			}
			function place(hash:Int):Void {
				var home = snapshotSection(hash, byHash, section, cache, modules, declarations),
					was = snapshotHomes.get(hash);
				if (was != home) {
					if (was != null)
						lose(was);
					marks[home] = true;
					snapshotHomes.set(hash, home);
				}
			}
			// Both in order of hash: a snapshot one has and the other has not changes its section.
			var now = code.sourceSnapshots, before = last.snapshots, at = 0, was = 0;
			while (at < now.length || was < before.length) {
				var hash = at < now.length ? now[at].sourceHash : 0,
					old = was < before.length ? before[was].sourceHash : 0;
				if (at < now.length && was < before.length && hash == old) {
					at++;
					was++;
				} else if (was >= before.length || at < now.length && hash < old) {
					place(hash);
					at++;
				} else {
					var home = snapshotHomes.get(old);
					if (home != null)
						lose(home);
					snapshotHomes.remove(old);
					was++;
				}
			}
			// A text another module now has, or no longer has, may be the snapshot of another module, first in path order.
			for (hash in rehashed)
				if (snapshotHomes.exists(hash))
					place(hash);
			if (missing)
				return null;
			// A fresh write has no section that owns nothing and carries no snapshot.
			for (home in bare) {
				var carries = false;
				for (section in snapshotHomes)
					if (section == home)
						carries = true;
				if (!carries)
					return null;
			}
		}
		return marks;
	}

	static function sameSnapshots(left:Array<compiler.hl.HlCode.HlSourceSnapshot>,
			right:Array<compiler.hl.HlCode.HlSourceSnapshot>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].sourceHash != right[index].sourceHash)
				return false;
		return true;
	}

	// ---- keys

	function functionKey(position:Int):String
		return code.functionNames[position];

	/** The type of the function at `position`, in this build's tables. */
	inline function functionType(position:Int):Int
		return relocations.functionTypes[position];

	function typeKey(index:Int):String
		return switch code.types[index] {
			case Object(name, _, _, _, _, _, _, _) | Structure(name, _, _, _, _) | Enum(name, _, _) | Virtual(name, _):
				code.typeKeys.get(index) ?? code.strings[name];
			case EnumTag(boxed, _): "enum-tag:" + typeKey(boxed);
			default: throw new InternalError('HashLink type $index has no key');
		};

	function globalKey(global:Int):String {
		var name = global < code.globalNames.length ? code.globalNames[global] : null;
		if (name != null)
			return name;
		if (valueOfGlobal[global] < 0)
			throw new InternalError('HashLink global $global has no key');
		return HlSymbolTable.CLASS_VALUE + typeKey(valueOfGlobal[global]);
	}

	function hasGlobalKey(global:Int):Bool
		return global < code.globalNames.length && code.globalNames[global] != null || valueOfGlobal[global] >= 0;

	static function kindOf(type:HlTypeDef):Int
		return switch type {
			case Simple(kind) | Flavored(kind, _) | Parameterized(kind, _): kind;
			case Abstract(_): HlType.Abstract;
			case Function(_, _): HlType.Fun;
			case Method(_, _): HlType.Method;
			case Object(_, _, _, _, _, _, _, _): HlType.Obj;
			case Structure(_, _, _, _, _): HlType.Struct;
			case Virtual(_, _): HlType.Virtual;
			case Enum(_, _, _): HlType.Enum;
			case EnumTag(_, _): HlType.EnumTag;
		};

	// ---- encoding

	function encode(cache:HlSectionCache, modules:Map<String, Int>, declarations:DeclarationOwners,
			checkReuse:Bool, memoize:Bool):HlSectionOutput {
		var last = cache.layout;
		if (last != null && !continues(last, cache))
			last = null;
		HlValidator.validate(code, cache.validation, checkReuse, last == null ? null : {
			types: last.types,
			globals: last.globals,
			changed: relocations.changed
		});
		var marks = last == null ? null : continueHomes(last, cache, modules, declarations);
		if (marks == null)
			assignHomes(cache, modules, declarations);
		// Most sections carry no snapshot, and share one empty list.
		var none:Array<compiler.hl.HlCode.HlSourceSnapshot> = [],
			snapshots = [for (_ in paths) none];
		for (snapshot in code.sourceSnapshots) {
			var home = snapshotHomes.get(snapshot.sourceHash);
			if (home != null) {
				if (snapshots[home] == none)
					snapshots[home] = [];
				snapshots[home].push(snapshot);
			}
		}
		// Only a session's build of numbered tables is laid out for the next write to continue.
		var laidOut = memoize && relocations.serial != 0,
			entries:Map<String, HlSectionEntry> = [],
			written:Array<HlSectionEntry> = [],
			encoded = 0,
			changed = 0,
			relinked = marks == null,
			sameHomes = cache.sameHomes;
		var keptBySection:Array<Null<HlSectionEntry>> = [],
			heldBySection:Array<Bool> = [],
			results:Array<Null<EncodedSectionResult>> = [],
			pending:Array<Int> = [];
		keptBySection.resize(paths.length);
		heldBySection.resize(paths.length);
		results.resize(paths.length);
		for (id in 0...paths.length) {
			var kept = marks != null && last != null ? last.sections[id] : cache.kept(paths[id]),
				held = marks != null && !marks[id];
			keptBySection[id] = kept;
			heldBySection[id] = held;
			// A section no change marks is held as it is; one marked, or any when nothing says what changed, is checked.
			if (kept != null && held && !checkReuse) {
				results[id] = {
					entry: kept,
					encoded: false,
					changed: false,
					relinked: false
				};
			} else {
				results[id] = null;
				pending.push(id);
			}
		}
		if (pending.length == 1) {
			var id = pending[0], encoder = new SectionEncoder(this);
			results[id] = encoder.encodeSection(id, keptBySection[id], heldBySection[id], sameHomes, snapshots[id],
				checkReuse, memoize, laidOut);
		} else if (pending.length > 1) {
			var threads = sectionThreads();
			if (threads <= 1) {
				var encoder = new SectionEncoder(this);
				for (id in pending)
					results[id] = encoder.encodeSection(id, keptBySection[id], heldBySection[id], sameHomes,
						snapshots[id], checkReuse, memoize, laidOut);
			} else {
				// Pre-warm anchors so workers perform lock-free read-only lookups on `code.sources`.
				warmAnchors(pending);
				// Schedule larger sections first to reduce tail latency; results are written by section id
				// and merged in 0...paths.length order so output bytes are byte-for-byte deterministic.
				pending.sort((a, b) -> {
					var weightA = ownedFunctions[a].length + ownedTypes[a].length,
						weightB = ownedFunctions[b].length + ownedTypes[b].length;
					return weightA != weightB ? weightB - weightA : a - b;
				});
				var pendingResults:Array<Null<EncodedSectionResult>> = [];
				pendingResults.resize(pending.length);
				Parallel.forEachWith(pending.length, threads, () -> new SectionEncoder(this), (index, encoder) -> {
					var id = pending[index];
					pendingResults[index] = encoder.encodeSection(id, keptBySection[id], heldBySection[id], sameHomes,
						snapshots[id], checkReuse, memoize, laidOut);
				}, 1);
				for (index in 0...pending.length)
					results[pending[index]] = pendingResults[index];
			}
		}
		for (id in 0...paths.length) {
			var result = results[id];
			if (result == null)
				throw new InternalError('HashLink sections: missing encoded result for ${paths[id]}');
			if (result.encoded)
				encoded++;
			if (result.changed)
				changed++;
			if (result.relinked)
				relinked = true;
			if (memoize && !laidOut)
				entries.set(paths[id], result.entry);
			written.push(result.entry);
		}
		var linked = !relinked && last != null ? last.linked : link(written);
		var entry = functionPositions[code.entryPoint];
		if (entry < 0)
			throw new InternalError("The entry of a module of sections is a native");
		var head = new HlWriter();
		head.output.writeString("HLB");
		head.output.writeByte(VERSION);
		head.writeUnsignedIndex(hasDebug ? FILE_DEBUG : 0);
		head.writeUnsignedIndex(paths.length);
		var offset = 0;
		for (id in 0...paths.length) {
			var section = written[id];
			head.writeSizedString(paths[id]);
			head.output.writeInt32(offset);
			head.output.writeInt32(section.bytes.length);
			head.output.writeInt32(section.digestLow);
			head.output.writeInt32(section.digestHigh);
			offset += section.bytes.length;
		}
		head.writeSizedString(paths[functionHomes[entry]]);
		head.writeSizedString(functionKey(entry));
		var prefix = head.bytes(), module = new ByteSink();
		module.appendShared(prefix);
		for (section in written)
			module.appendShared(section.bytes);
		var layout = laidOut ? new HlSectionLayout(relocations.serial, relocations.functionIndices, paths, sectionIds,
			typeHomes, globalHomes, code.types.length, code.globals.length, code.natives.length,
			ownedFunctions, ownedTypes, ownedGlobals, snapshotHomes, code.sourceSnapshots, modules, written,
			linked) : null;
		return {
			bytes: module.finish(),
			buildId: portable.ContentDigest.makeHex(prefix),
			linkedIndices: linked,
			relinked: relinked,
			cache: cache.next(entries, layout),
			written: [for (id in 0...paths.length) {
				path: paths[id],
				bytes: written[id].bytes,
				digest: written[id].digest
			}],
			sections: paths.length,
			encoded: encoded,
			changed: changed
		};
	}

	/** Populates `code.sources` for every anchor referenced by `pending` before parallel workers read it. */
	function warmAnchors(pending:Array<Int>):Void {
		if (!hasDebug)
			return;
		var sources = code.sources;
		sources.offset(HlWriter.generatedLocation.anchor);
		for (id in pending)
			for (position in ownedFunctions[id])
				for (anchor in code.functions[position].anchors())
					sources.offset(anchor);
	}

	/**
	 * By function index, the index the loader's link gives it (`HlSectionOutput.linkedIndices`) when the sections are `written`:
	 * functions in section order, then the natives in order of first use.
	 */
	function link(written:Array<HlSectionEntry>):Array<Int> {
		var linked = [for (_ in 0...functionPositions.length) -1], natives:Map<String, Int> = [], count = 0, next = 0;
		for (id in 0...written.length) {
			for (position in ownedFunctions[id])
				linked[relocations.functionIndices[position]] = next++;
			for (key in written[id].collected.nativeOrder)
				if (!natives.exists(key))
					natives.set(key, count++);
		}
		for (native in code.natives) {
			var slot = natives.get(code.strings[native.library] + "\n" + code.strings[native.name]);
			if (slot != null)
				linked[native.functionIndex] = next + slot;
		}
		return linked;
	}

	/** The content hashes of the files the lines of the functions at `owned` are in (`HlSectionEntry.files`). */
	function filesOf(owned:Array<Int>):Array<Int> {
		if (!hasDebug)
			return noFiles;
		var files:Array<Int> = [], sources = code.sources;
		for (position in owned)
			for (anchor in code.functions[position].anchors()) {
				var hash = sources.fileHash(anchor);
				if (hash != 0 && files.indexOf(hash) < 0)
					files.push(hash);
			}
		return files;
	}

	static function sameInts(left:Array<Int>, right:Array<Int>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameStrings(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}
}

private typedef EncodedSectionResult = {
	final entry:HlSectionEntry;
	final encoded:Bool;
	final changed:Bool;
	final relinked:Bool;
}

/**
 * Per-worker encoder holding all mutable scratch state needed to check, collect, and encode one section at a time so
 * `HlSectionWriter.encode` can process disjoint section ids concurrently.
 */
private class SectionEncoder {
	/** In `local`, an entry the section names, whose index `settleIndices` gives. */
	static inline final NAMED = -2;

	@:processWide("shared empty reads for one-shot non-memoized section encoding, never mutated")
	static final EMPTY_READS = new HlSectionReads();

	final writer:HlSectionWriter;
	final code:HlCode;
	final relocations:HlRelocations;
	final bodyWriter = new HlWriter();
	final headsWriter = new HlWriter();
	final sectionWriter = new HlWriter();

	/** Where this build's tables hold what the function being collected names. */
	final remap = new HlRemap();

	/** By index of a function's code, the section's index of what it names: the indices the function is written with. */
	final functionLocal = new HlSectionIndices();

	/** The section being written. */
	var section = 0;

	/** By function index of a native: its position in the section's natives. */
	final nativeSlots:Array<Int> = [];

	/**
	 * By anchor id, the index of its file in the section being written (`placeAnchor`): `collect` sets it for every anchor the
	 * section's functions name, so what another section left is never read.
	 */
	final anchorFiles:Array<Int> = [];

	final local = new HlSectionIndices();
	final tables = new HlSectionTables();

	/** By index in the dense string table, its bytes once this worker wrote it (`encodedString`). */
	final encodedStrings:Array<Null<Bytes>> = [];

	public function new(writer:HlSectionWriter) {
		this.writer = writer;
		code = writer.code;
		relocations = writer.relocations;
		HlSectionWriter.fill(local.ints, code.ints.length);
		HlSectionWriter.fill(local.floats, code.floats.length);
		HlSectionWriter.fill(local.strings, code.strings.length);
		HlSectionWriter.fill(local.types, code.types.length);
		HlSectionWriter.fill(local.globals, code.globals.length);
		HlSectionWriter.fill(local.functions, writer.functionPositions.length);
	}

	public function encodeSection(id:Int, kept:Null<HlSectionEntry>, held:Bool, sameHomes:Bool,
			snapshots:Array<compiler.hl.HlCode.HlSourceSnapshot>, checkReuse:Bool, memoize:Bool,
			laidOut:Bool):EncodedSectionResult {
		var owned = writer.ownedFunctions[id],
			ownedTypes = writer.ownedTypes[id],
			ownedGlobals = writer.ownedGlobals[id];
		if (kept != null && (held || unchanged(kept, sameHomes, owned, ownedTypes, ownedGlobals, snapshots))) {
			var known:HlSectionEntry = kept;
			var entry = held || !laidOut ? known : known.placed(writer.filesOf(owned));
			if (checkReuse) {
				if (held && !unchanged(kept, sameHomes, owned, ownedTypes, ownedGlobals, snapshots, true))
					throw new InternalError('--check-reuse: section ${writer.paths[id]} was held, but what its encoding reads changed');
				collect(id, owned, ownedGlobals, ownedTypes);
				settleIndices();
				if (sectionBytes(snapshots).compare(kept.bytes) != 0)
					throw new InternalError('--check-reuse: section ${writer.paths[id]} kept from the last build differs from one encoded afresh');
			}
			return {
				entry: entry,
				encoded: false,
				changed: false,
				relinked: false
			};
		}
		collect(id, owned, ownedGlobals, ownedTypes);
		settleIndices();
		var own:HlSectionReads, named:HlSectionReads, bytes:Null<Bytes>;
		var matchedKept = false;
		if (memoize && kept != null) {
			kept.own.check();
			if (readOwn(kept.own, owned, snapshots) && kept.own.complete()) {
				kept.named.check();
				if (readNamed(kept.named) && kept.named.complete())
					matchedKept = true;
			}
		}
		var wasEncoded = false;
		if (matchedKept) {
			var known:HlSectionEntry = kept;
			if (known.own.exactObjects)
				own = known.own;
			else {
				own = new HlSectionReads();
				readOwn(own, owned, snapshots);
			}
			named = known.named;
			bytes = known.bytes;
			if (checkReuse && sectionBytes(snapshots).compare(bytes) != 0)
				throw new InternalError('--check-reuse: section ${writer.paths[id]} kept from the last build differs from one encoded afresh');
		} else {
			if (memoize) {
				own = new HlSectionReads();
				named = new HlSectionReads();
				readOwn(own, owned, snapshots);
				readNamed(named);
			} else {
				own = EMPTY_READS;
				named = EMPTY_READS;
			}
			bytes = sectionBytes(snapshots);
			wasEncoded = true;
		}
		var same = kept != null && (bytes == kept.bytes || bytes.compare(kept.bytes) == 0);
		var sameNativeOrder = kept != null
			&& HlSectionWriter.sameStrings(tables.nativeOrder, kept.collected.nativeOrder),
			imports = kept != null && HlSectionWriter.sameInts(tables.functionImports, kept.collected.imports)
				? kept.collected.imports : tables.functionImports.copy(),
			nativeOrder = sameNativeOrder && kept != null ? kept.collected.nativeOrder
				: tables.nativeOrder.copy();
		var entry = HlSectionEntry.of(own, named, {
			chain: relocations.chain,
			ownedTypes: ownedTypes,
			// A live build can redefine a type it published (`unchanged`); otherwise a run of tables never does.
			ownedDefinitions: laidOut && !writer.patchable ? null : [for (type in ownedTypes) code.types[type]],
			ownedGlobals: ownedGlobals,
			imports: imports,
			importTypes: [for (functionIndex in tables.functionImports)
				writer.functionType(writer.functionPositions[functionIndex])],
			nativeOrder: nativeOrder
		}, laidOut ? writer.filesOf(owned) : writer.noFiles, bytes, same ? kept : null);
		return {
			entry: entry,
			encoded: wasEncoded,
			changed: !same,
			relinked: !sameNativeOrder
		};
	}

	// ---- what a section names

	// What the section being written names has its index in `local` once named: an int, float or string at once, a type, global
	// or function `NAMED` until `settleIndices` gives it one. Every other entry is -1 (`forget`).

	function useInt(index:Int):Void
		if (local.ints[index] < 0) {
			local.ints[index] = tables.ints.length;
			tables.ints.push(index);
		}

	function useFloat(index:Int):Void
		if (local.floats[index] < 0) {
			local.floats[index] = tables.floats.length;
			tables.floats.push(index);
		}

	function useString(index:Int):Void
		if (local.strings[index] < 0) {
			local.strings[index] = tables.strings.length;
			tables.strings.push(index);
		}

	/** A structural type comes after the structural types it is made of; a nominal one is defined here, shared or imported. */
	function useType(index:Int):Void {
		if (local.types[index] != -1)
			return;
		var home = writer.typeHomes[index];
		if (home == HlSectionWriter.STRUCTURAL) {
			switch code.types[index] {
				case Parameterized(_, parameter):
					useType(parameter);
				case Abstract(name):
					useString(name);
				case Function(arguments, result) | Method(arguments, result):
					for (argument in arguments)
						useType(argument);
					useType(result);
				default:
			}
			local.types[index] = NAMED;
			tables.types.push(index);
			return;
		}
		local.types[index] = NAMED;
		if (home == section || home == HlSectionWriter.SHARED_DEFINITION) {
			tables.types.push(index);
			tables.definitions.push(index);
		} else
			tables.typeImports.push(index);
	}

	function useGlobal(index:Int):Void {
		if (local.globals[index] != -1)
			return;
		var constant = writer.constantOfGlobal[index];
		if (constant >= 0) {
			useConstant(constant);
			local.globals[index] = NAMED;
			tables.constants.push(constant);
			return;
		}
		local.globals[index] = NAMED;
		useType(code.globals[index]);
		if (writer.globalHomes[index] == section)
			tables.globals.push(index);
		else
			tables.globalImports.push(index);
	}

	/** What a constant's fields name, by the kind of each field: it refers only to the constants before it. */
	function useConstant(constant:Int):Void {
		var entry = code.constants[constant], fields = constantFields(code.globals[entry.global]);
		useType(code.globals[entry.global]);
		for (index in 0...entry.fields.length) {
			var value = entry.fields[index];
			switch fieldKind(fields[index].type) {
				case HlType.I32: useInt(value);
				case HlType.Bool:
				case HlType.F64: useFloat(value);
				case HlType.Bytes: useString(value);
				case HlType.Type: useType(value);
				default: useGlobal(value);
			}
		}
	}

	function constantFields(type:Int):Array<compiler.hl.HlCode.HlObjectField>
		return switch code.types[type] {
			case Object(_, _, _, fields, _, _, _, _) | Structure(_, _, fields, _, _): fields;
			default: throw new InternalError('A HashLink constant of type $type is not an object');
		};

	function fieldKind(type:Int):Int
		return HlSectionWriter.kindOf(code.types[type]);

	function useFunction(functionIndex:Int):Void {
		if (local.functions[functionIndex] != -1)
			return;
		local.functions[functionIndex] = NAMED;
		var position = writer.functionPositions[functionIndex];
		if (position < 0) {
			var native = code.natives[writer.nativePositions[functionIndex]],
				key = code.strings[native.library] + "\n" + code.strings[native.name],
				known = tables.nativeKeys.get(key);
			if (known == null) {
				known = tables.natives.length;
				tables.nativeKeys.set(key, known);
				tables.natives.push(writer.nativePositions[functionIndex]);
				tables.nativeOrder.push(key);
				useType(native.type);
			}
			tables.nativeFunctions.push(functionIndex);
			HlSectionWriter.setAt(nativeSlots, functionIndex, known);
			return;
		}
		useType(writer.functionType(position));
		tables.functionImports.push(functionIndex);
	}

	/** What `fn`'s code names, in the order the encoding meets it: its type, its registers', its instructions', its debug names. */
	static function usesOf(fn:HlFunction):Array<Int> {
		var uses = [HlSectionWriter.USE_TYPE, fn.type];
		for (register in fn.registers) {
			uses.push(HlSectionWriter.USE_TYPE);
			uses.push(register);
		}
		var body = fn.body;
		for (index in 0...body.length)
			switch body.opcode(index) {
				case HlOp.LoadInt:
					uses.push(HlSectionWriter.USE_INT);
					uses.push(body.argB(index));
				case HlOp.LoadFloat:
					uses.push(HlSectionWriter.USE_FLOAT);
					uses.push(body.argB(index));
				case HlOp.LoadString:
					uses.push(HlSectionWriter.USE_STRING);
					uses.push(body.argB(index));
				case HlOp.LoadType:
					uses.push(HlSectionWriter.USE_TYPE);
					uses.push(body.argB(index));
				case HlOp.GlobalGet:
					uses.push(HlSectionWriter.USE_GLOBAL);
					uses.push(body.argB(index));
				case HlOp.GlobalSet:
					uses.push(HlSectionWriter.USE_GLOBAL);
					uses.push(body.argA(index));
				case HlOp.Call0 | HlOp.Call1 | HlOp.Call2 | HlOp.CallN | HlOp.StaticClosure | HlOp.InstanceClosure:
					uses.push(HlSectionWriter.USE_FUNCTION);
					uses.push(body.argB(index));
				case HlOp.New:
					uses.push(HlSectionWriter.USE_TYPE);
					uses.push(body.argB(index));
				default:
			}
		for (assignment in fn.debugAssignments) {
			uses.push(HlSectionWriter.USE_DEBUG_NAME);
			uses.push(assignment.name);
		}
		return uses;
	}

	/** `usesOf` the function at `position`, made once for the function object. */
	function usesAt(position:Int):Array<Int> {
		var entry = relocations.lowered[position], known = entry.uses;
		if (known == null) {
			known = usesOf(entry.fn);
			entry.uses = known;
		}
		return known;
	}

	/** What a type this section defines names. */
	function useDefinition(index:Int):Void
		switch code.types[index] {
			case Object(name, base, global, fields, methods, bindings, _, interfaces):
				if (base >= 0)
					useType(base);
				useObject(name, global, fields, methods, bindings);
				for (type in interfaces)
					useType(type);
			case Structure(name, global, fields, methods, bindings):
				useObject(name, global, fields, methods, bindings);
			case Virtual(name, fields):
				useString(name);
				for (field in fields) {
					useString(field.name);
					useType(field.type);
				}
			case Enum(name, global, constructors):
				useString(name);
				if (global > 0)
					useGlobal(global - 1);
				for (constructor in constructors) {
					useString(constructor.name);
					for (param in constructor.params)
						useType(param);
				}
			case EnumTag(boxed, cacheGlobals):
				useType(boxed);
				for (global in cacheGlobals)
					useGlobal(global);
			default:
		}

	function useObject(name:Int, global:Int, fields:Array<compiler.hl.HlCode.HlObjectField>,
			methods:Array<compiler.hl.HlCode.HlObjectMethod>, bindings:Array<Int>):Void {
		useString(name);
		if (global > 0)
			useGlobal(global - 1);
		for (field in fields) {
			useString(field.name);
			useType(field.type);
		}
		for (method in methods) {
			useString(method.name);
			useFunction(method.functionIndex);
		}
		var at = 1;
		while (at < bindings.length) {
			useFunction(bindings[at]);
			at += 2;
		}
	}

	/**
	 * Everything section `id` names, in order of first use: its functions in declaration order, its globals, then its types. The
	 * section's tables are complete after it, their section indices after `settleIndices`.
	 */
	function collect(id:Int, owned:Array<Int>, ownedGlobals:Array<Int>, ownedTypes:Array<Int>):Void {
		forget();
		section = id;
		tables.reset();
		for (position in owned) {
			local.functions[relocations.functionIndices[position]] = NAMED;
			tables.functions.push(position);
		}
		for (global in ownedGlobals) {
			local.globals[global] = NAMED;
			tables.globals.push(global);
		}
		for (type in ownedTypes)
			useType(type);
		if (writer.patchable && writer.paths[id] == HlSectionWriter.SHARED_SECTION) {
			if (writer.definedString >= 0)
				useType(writer.definedString);
			for (native in code.natives)
				useFunction(native.functionIndex);
		}
		for (global in ownedGlobals)
			useType(code.globals[global]);
		// The section's uses sized at once: a section of many functions names many thousands.
		var found = tables.uses, count = 0;
		for (position in owned)
			count += usesAt(position).length >> 1;
		found.resize(count);
		count = 0;
		for (position in owned) {
			// A function whose requests have the answers its code names needs no remap.
			var moves = relocations.moves[position];
			if (moves)
				relocations.fill(position, remap);
			var uses = usesAt(position), at = 0;
			tables.useStarts.push(count);
			while (at < uses.length) {
				var kind = uses[at],
					index = moves
						? remap.get(kind == HlSectionWriter.USE_DEBUG_NAME ? HlSectionWriter.USE_STRING : kind,
						uses[at + 1]) : uses[at + 1];
				at += 2;
				if (index < 0)
					throw new InternalError('HashLink sections: ${code.functionNames[position]} names an entry its requests did not ask for');
				found[count++] = index;
				switch kind {
					case HlSectionWriter.USE_INT: useInt(index);
					case HlSectionWriter.USE_FLOAT: useFloat(index);
					case HlSectionWriter.USE_STRING: useString(index);
					case HlSectionWriter.USE_TYPE: useType(index);
					case HlSectionWriter.USE_GLOBAL: useGlobal(index);
					case HlSectionWriter.USE_FUNCTION: useFunction(index);
					default:
				}
			}
			if (writer.hasDebug) {
				var fn = code.functions[position];
				if (fn.debugLocations.length == 0)
					placeAnchor(HlWriter.generatedLocation.anchor);
				// Its files in order of first use, as its lines name them.
				for (anchor in fn.anchors())
					placeAnchor(anchor);
				// The debug names last, as the encoding writes them.
				at = 0;
				var start = tables.useStarts[tables.useStarts.length - 1];
				while (at < uses.length) {
					if (uses[at] == HlSectionWriter.USE_DEBUG_NAME)
						useString(found[start + (at >> 1)]);
					at += 2;
				}
			}
		}
		var next = 0;
		while (next < tables.definitions.length)
			useDefinition(tables.definitions[next++]);
	}

	/** Gives `anchor` the section's index of its file, which is added to the section's files when new. */
	function placeAnchor(anchor:Int):Void
		HlSectionWriter.setAt(anchorFiles, anchor, tables.file(code.sources.path(anchor)));

	/** Takes back the indices in `local` of what the last section collected named: every entry is -1 again. */
	function forget():Void {
		var t = tables;
		for (index in t.ints)
			local.ints[index] = -1;
		for (index in t.floats)
			local.floats[index] = -1;
		for (index in t.strings)
			local.strings[index] = -1;
		for (index in t.types)
			local.types[index] = -1;
		for (index in t.typeImports)
			local.types[index] = -1;
		for (global in t.globals)
			local.globals[global] = -1;
		for (global in t.globalImports)
			local.globals[global] = -1;
		for (constant in t.constants)
			local.globals[code.constants[constant].global] = -1;
		for (functionIndex in t.functionImports)
			local.functions[functionIndex] = -1;
		for (position in t.functions)
			local.functions[relocations.functionIndices[position]] = -1;
		for (functionIndex in t.nativeFunctions)
			local.functions[functionIndex] = -1;
	}

	/** The section's index of entry `index` of the dense table `kind` names, once `settleIndices` gave them. */
	inline function localIndex(kind:Int, index:Int):Int
		return switch kind {
			case HlSectionWriter.USE_INT: local.ints[index];
			case HlSectionWriter.USE_FLOAT: local.floats[index];
			case HlSectionWriter.USE_TYPE: local.types[index];
			case HlSectionWriter.USE_GLOBAL: local.globals[index];
			case HlSectionWriter.USE_FUNCTION: local.functions[index];
			default: local.strings[index];
		};

	/** Gives `functionLocal` the section's index of everything the function at `functions[index]` of the section names. */
	function localizeFunction(index:Int):Void {
		var t = tables, uses = usesAt(t.functions[index]), start = t.useStarts[index], at = 0, target = functionLocal;
		while (at < uses.length) {
			var kind = uses[at], from = uses[at + 1], to = localIndex(kind, t.uses[start + (at >> 1)]);
			at += 2;
			HlSectionWriter.setAt(switch kind {
				case HlSectionWriter.USE_INT: target.ints;
				case HlSectionWriter.USE_FLOAT: target.floats;
				case HlSectionWriter.USE_TYPE: target.types;
				case HlSectionWriter.USE_GLOBAL: target.globals;
				case HlSectionWriter.USE_FUNCTION: target.functions;
				default: target.strings;
			}, from, to);
		}
	}

	// ---- what a section's encoding reads

	/**
	 * Records into `reads`, or checks against them, what the encoding of the section owning the functions at `owned` reads of
	 * them and of the sources: the functions, their names and the places of the anchors their lines count from, and the
	 * snapshots it carries. Returns whether they still read the same (always, when recording).
	 */
	function readOwn(reads:HlSectionReads, owned:Array<Int>,
			snapshots:Array<compiler.hl.HlCode.HlSourceSnapshot>):Bool {
		var sources = code.sources;
		reads.int(owned.length);
		for (position in owned) {
			var fn = code.functions[position];
			reads.object(fn, writer.spans);
			reads.string(code.functionNames[position]);
			// Lines count from their anchor's line in its file; opcode spans add its offset and its file's hash.
			if (writer.hasDebug)
				for (anchor in fn.anchors()) {
					reads.int(sources.line(anchor));
					reads.string(sources.path(anchor));
					if (writer.spans) {
						reads.int(sources.offset(anchor));
						reads.int(sources.hash(anchor));
					}
				}
			if (!reads.same)
				return false;
		}
		reads.int(snapshots.length);
		for (snapshot in snapshots)
			reads.int(snapshot.sourceHash);
		return reads.same;
	}

	/**
	 * Records into `reads`, or checks against them, everything else the encoding of the section `collect` and `settleIndices`
	 * just made tables for reads: the section's index of everything each of its functions names, then each entry of its tables
	 * with what it is, its key and its home where the encoding writes them, in the section's indices. None of these depends on
	 * how the dense tables are numbered; with `readOwn`, whatever reads the same encodes the same. Returns whether they still
	 * read the same (always, when recording).
	 */
	function readNamed(reads:HlSectionReads):Bool {
		var t = tables, types = code.types, strings = code.strings, globals = code.globals;
		for (index in 0...t.functions.length) {
			var uses = usesAt(t.functions[index]), start = t.useStarts[index], at = 0;
			while (at < uses.length) {
				reads.int(localIndex(uses[at], t.uses[start + (at >> 1)]));
				at += 2;
			}
			if (!reads.same)
				return false;
		}
		reads.int(t.ints.length);
		reads.int(t.floats.length);
		reads.int(t.strings.length);
		reads.int(t.files.length);
		reads.int(t.types.length);
		reads.int(t.typeImports.length);
		reads.int(t.globals.length);
		reads.int(t.globalImports.length);
		reads.int(t.constants.length);
		reads.int(t.functionImports.length);
		reads.int(t.natives.length);
		if (!reads.same)
			return false;
		for (index in t.ints)
			reads.int(code.ints[index]);
		if (!reads.same)
			return false;
		for (index in t.floats)
			reads.float(code.floats[index]);
		if (!reads.same)
			return false;
		for (index in t.strings)
			reads.string(strings[index]);
		if (!reads.same)
			return false;
		for (file in t.files)
			reads.string(file);
		if (!reads.same)
			return false;
		var defined = reads.isChecking() ? null : sectionTypes();
		for (position in 0...t.types.length) {
			var index = t.types[position], home = writer.typeHomes[index];
			reads.int(home == HlSectionWriter.STRUCTURAL ? HlSectionWriter.ROLE_STRUCTURAL
				: home == HlSectionWriter.SHARED_DEFINITION ? HlSectionWriter.ROLE_SHARED : HlSectionWriter.ROLE_OWNED);
			if (home != HlSectionWriter.STRUCTURAL)
				reads.string(writer.typeKey(index));
			if (defined != null)
				reads.type(defined[position]);
			else
				reads.localType(types[index], local);
			if (!reads.same)
				return false;
		}
		for (index in t.typeImports) {
			reads.int(HlSectionWriter.kindOf(types[index]));
			reads.string(writer.typeKey(index));
			reads.string(writer.paths[writer.typeHomes[index]]);
			if (!reads.same)
				return false;
		}
		for (global in t.globals) {
			reads.int(local.types[globals[global]]);
			reads.string(writer.globalKey(global));
			if (!reads.same)
				return false;
		}
		for (global in t.globalImports) {
			reads.int(local.types[globals[global]]);
			reads.string(writer.globalKey(global));
			reads.string(writer.paths[writer.globalHomes[global]]);
			if (!reads.same)
				return false;
		}
		for (constant in t.constants) {
			var entry = code.constants[constant], fields = constantFields(globals[entry.global]);
			reads.int(local.types[globals[entry.global]]);
			reads.int(entry.fields.length);
			for (index in 0...entry.fields.length)
				reads.int(localField(fieldKind(fields[index].type), entry.fields[index]));
			if (!reads.same)
				return false;
		}
		for (functionIndex in t.functionImports) {
			var position = writer.functionPositions[functionIndex];
			reads.int(local.types[writer.functionType(position)]);
			reads.string(code.functionNames[position]);
			reads.string(writer.paths[writer.functionHomes[position]]);
			if (!reads.same)
				return false;
		}
		for (position in t.natives) {
			var native = code.natives[position];
			reads.string(strings[native.library]);
			reads.string(strings[native.name]);
			reads.int(local.types[native.type]);
			if (!reads.same)
				return false;
		}
		return reads.same;
	}

	/** A constant's field value in the section's indices, by the kind of the field. */
	function localField(kind:Int, value:Int):Int
		return switch kind {
			case HlType.I32: local.ints[value];
			case HlType.Bool: value;
			case HlType.F64: local.floats[value];
			case HlType.Bytes: local.strings[value];
			case HlType.Type: local.types[value];
			default: local.globals[value];
		};

	/**
	 * Whether the section owning the functions at `owned` is `kept` without collecting it: this build's tables extend the ones it
	 * was collected from (`HlRelocations.chain`), so every index it named names the same entry, its functions are the same
	 * objects naming their entries by those indices, it owns the same types and globals (a build of the run can add an enum
	 * tag or a global that a home puts here), the functions it imports have the types they had, the homes are the same, and its
	 * functions and snapshots read the same (`readOwn`). A function whose indices move is relocated afresh, so it keeps the section
	 * only with `relocatedAlike`: when its lowering says it relocates as it did (`HlRelocations.changed`).
	 */
	function unchanged(kept:HlSectionEntry, sameHomes:Bool, owned:Array<Int>, ownedTypes:Array<Int>,
			ownedGlobals:Array<Int>, snapshots:Array<compiler.hl.HlCode.HlSourceSnapshot>,
			relocatedAlike = false):Bool {
		var collected = kept.collected, own = kept.own;
		if (collected.chain != relocations.chain || !sameHomes || own.functions() != owned.length
			|| !HlSectionWriter.sameInts(collected.ownedTypes, ownedTypes)
			|| !HlSectionWriter.sameInts(collected.ownedGlobals, ownedGlobals))
			return false;
		for (index in 0...owned.length) {
			var position = owned[index];
			if (code.functions[position] != own.functionAt(index) || relocations.moves[position] && !relocatedAlike)
				return false;
		}
		// A live build can redefine a type in its slot (a reserved slot named, a reserved type defined).
		var definitions = collected.ownedDefinitions;
		if (definitions != null)
			for (index in 0...ownedTypes.length)
				if (!HlSymbolTable.sameType(code.types[ownedTypes[index]], definitions[index]))
					return false;
		for (index in 0...collected.imports.length) {
			var position = writer.functionPositions[collected.imports[index]];
			if (position < 0 || writer.functionType(position) != collected.importTypes[index])
				return false;
		}
		own.check();
		return readOwn(own, owned, snapshots) && own.complete();
	}

	/** The section's index of each entry it names: in every index space the imports come first. */
	function settleIndices():Void {
		var typeImports = tables.typeImports.length;
		for (position in 0...tables.typeImports.length)
			local.types[tables.typeImports[position]] = position;
		for (position in 0...tables.types.length)
			local.types[tables.types[position]] = typeImports + position;
		var globalImports = tables.globalImports.length, owned = tables.globals.length;
		for (position in 0...tables.globalImports.length)
			local.globals[tables.globalImports[position]] = position;
		for (position in 0...tables.globals.length)
			local.globals[tables.globals[position]] = globalImports + position;
		for (position in 0...tables.constants.length)
			local.globals[code.constants[tables.constants[position]].global] = globalImports + owned + position;
		var functionImports = tables.functionImports.length, natives = tables.natives.length;
		for (position in 0...tables.functionImports.length)
			local.functions[tables.functionImports[position]] = position;
		for (position in 0...tables.functions.length)
			local.functions[relocations.functionIndices[tables.functions[position]]] = functionImports + natives
				+ position;
		for (functionIndex in tables.nativeFunctions)
			local.functions[functionIndex] = functionImports + nativeSlots[functionIndex];
	}

	function sectionBytes(snapshots:Array<compiler.hl.HlCode.HlSourceSnapshot>):Bytes {
		var t = tables, w = bodyWriter, out = w.output, path = writer.paths[section];
		w.hasDebug = writer.hasDebug;
		w.sources = code.sources;
		w.debugFileIndices = t.fileIndices;
		w.anchorFiles = anchorFiles;
		w.local = local;
		if (writer.compression == null) {
			w.writeUnsignedIndex(HlSectionWriter.SECTION_CODE);
			w.writeUnsignedIndex(HlSectionWriter.SECTION_CODE_VERSION);
			w.writeUnsignedIndex(0);
		}
		// The names are known once the heads are: the heads are written aside first, then the counts and the pool before them.
		var heads = headsWriter;
		for (functionIndex in t.functionImports) {
			var position = writer.functionPositions[functionIndex];
			heads.writeUnsignedIndex(t.name(writer.paths[writer.functionHomes[position]]));
			heads.writeUnsignedIndex(t.name(writer.functionKey(position)));
			heads.writeUnsignedIndex(local.types[writer.functionType(position)]);
		}
		for (global in t.globalImports) {
			heads.writeUnsignedIndex(t.name(writer.paths[writer.globalHomes[global]]));
			heads.writeUnsignedIndex(t.name(writer.globalKey(global)));
			heads.writeUnsignedIndex(local.types[code.globals[global]]);
		}
		for (type in t.typeImports) {
			heads.writeUnsignedIndex(t.name(writer.paths[writer.typeHomes[type]]));
			heads.writeUnsignedIndex(t.name(writer.typeKey(type)));
			heads.output.writeByte(HlSectionWriter.kindOf(code.types[type]));
		}
		for (position in t.natives) {
			var native = code.natives[position];
			heads.writeUnsignedIndex(t.name(code.strings[native.library]));
			heads.writeUnsignedIndex(t.name(code.strings[native.name]));
			heads.writeUnsignedIndex(local.types[native.type]);
		}
		for (type in t.types) {
			var home = writer.typeHomes[type];
			heads.output.writeByte(home == HlSectionWriter.STRUCTURAL ? HlSectionWriter.ROLE_STRUCTURAL
				: home == HlSectionWriter.SHARED_DEFINITION ? HlSectionWriter.ROLE_SHARED : HlSectionWriter.ROLE_OWNED);
			heads.output.writeByte(HlSectionWriter.kindOf(code.types[type]));
			if (home != HlSectionWriter.STRUCTURAL)
				heads.writeUnsignedIndex(t.name(writer.typeKey(type)));
		}
		for (global in t.globals) {
			heads.writeUnsignedIndex(t.name(writer.globalKey(global)));
			heads.writeUnsignedIndex(local.types[code.globals[global]]);
		}
		for (position in t.functions) {
			heads.writeUnsignedIndex(t.name(writer.functionKey(position)));
			heads.writeUnsignedIndex(local.types[writer.functionType(position)]);
		}
		for (count in [
			t.names.length, t.functionImports.length, t.globalImports.length, t.typeImports.length, t.natives.length,
			t.types.length, t.globals.length, t.functions.length, t.ints.length, t.floats.length, t.strings.length, 0,
			t.constants.length, t.files.length
		])
			w.writeUnsignedIndex(count);
		w.writeStrings(t.names);
		heads.output.flushTo(out);
		for (index in t.ints)
			out.writeInt32(code.ints[index]);
		for (index in t.floats)
			out.writeDouble(code.floats[index]);
		w.writeEncodedStrings([for (index in t.strings) encodedString(index)]);
		w.writeStrings(t.files);
		for (type in sectionTypes())
			w.writeType(type);
		for (constant in t.constants) {
			var entry = code.constants[constant], fields = constantFields(code.globals[entry.global]);
			w.writeIndex(local.types[code.globals[entry.global]]);
			w.writeUnsignedIndex(entry.fields.length);
			for (index in 0...entry.fields.length)
				w.writeUnsignedIndex(localField(fieldKind(fields[index].type), entry.fields[index]));
		}
		// Each function with its own indices, as the build that lowered it numbered what it names.
		w.local = functionLocal;
		for (index in 0...t.functions.length) {
			localizeFunction(index);
			w.writeFunction(code.functions[t.functions[index]]);
		}
		w.local = local;
		writeDebugSections(w, snapshots);
		if (path == "")
			throw new InternalError("A module section without a path");
		var payload = out.flattenAndReset();
		if (writer.compression == null)
			return payload;
		var block = Lz4.compress(payload, writer.compression);
		var sec = sectionWriter;
		sec.writeUnsignedIndex(HlSectionWriter.SECTION_CODE);
		sec.writeUnsignedIndex(HlSectionWriter.SECTION_CODE_VERSION);
		if (block == null) {
			sec.writeUnsignedIndex(0);
			sec.writeShared(payload);
		} else {
			sec.writeUnsignedIndex(HlSectionWriter.SECTION_LZ4);
			sec.writeUnsignedIndex(payload.length);
			sec.writeShared(block);
		}
		return sec.output.flattenAndReset();
	}

	/** The section's opcode source spans, by its function index, and the snapshots it carries. */
	function writeDebugSections(w:HlWriter, snapshots:Array<compiler.hl.HlCode.HlSourceSnapshot>):Void {
		var sections:Array<{kind:Int, version:Int, payload:Bytes}> = [];
		if (writer.spans) {
			var groups:Array<compiler.hl.HlWriter.HlOpcodeSourceSpanGroup> = [];
			for (position in 0...tables.functions.length) {
				var fn = code.functions[tables.functions[position]];
				if (fn.debugLocations.length > 0)
					groups.push({index: position, locations: fn.debugLocations, body: fn.body});
			}
			if (groups.length > 0)
				sections.push({
					kind: HlWriter.OPCODE_SOURCE_SPANS,
					version: 2,
					payload: HlWriter.encodeOpcodeSourceSpanGroups(groups, code.sources).flatten()
				});
		}
		// The groups of the types the section defines, by their local indices.
		if (code.typeLifetimes.length > 0) {
			var typeImports = tables.typeImports.length,
				groups:Array<compiler.hl.HlCode.HlTypeLifetimes> = [];
			for (entry in code.typeLifetimes) {
				var types:Null<Array<Int>> = null;
				for (type in entry.types)
					if (local.types[type] >= typeImports) {
						if (types == null)
							types = [];
						types.push(type);
					}
				if (types != null)
					groups.push({group: entry.group, types: types});
			}
			if (groups.length > 0)
				sections.push({
					kind: HlWriter.LIFETIME_GROUPS,
					version: 1,
					payload: HlWriter.encodeLifetimes(groups, type -> local.types[type]).flatten()
				});
		}
		if (snapshots.length > 0)
			sections.push({
				kind: HlWriter.SOURCE_SNAPSHOTS,
				version: 1,
				payload: HlWriter.encodeSourceSnapshots(snapshots).flatten()
			});
		w.writeUnsignedIndex(sections.length);
		for (section in sections) {
			w.writeUnsignedIndex(section.kind);
			w.writeUnsignedIndex(section.version);
			w.writeUnsignedIndex(0);
			w.writeUnsignedIndex(section.payload.length);
			w.writeShared(section.payload);
		}
	}

	/** The bytes of string `index` of the dense table, encoded once per worker for every section that names it. */
	function encodedString(index:Int):Bytes {
		var known = index < encodedStrings.length ? encodedStrings[index] : null;
		if (known == null) {
			known = HlWriter.encodeString(code.strings[index]);
			while (encodedStrings.length <= index)
				encodedStrings.push(null);
			encodedStrings[index] = known;
		}
		return known;
	}

	/** The types of the section (`HlSectionTables.types`) with its indices, made once for its reads and its encoding. */
	function sectionTypes():Array<HlTypeDef> {
		var t = tables, known = t.localTypes;
		if (known == null) {
			known = [for (type in t.types) localType(code.types[type])];
			t.localTypes = known;
		}
		return known;
	}

	/** `type` with the section's indices. */
	function localType(type:HlTypeDef):HlTypeDef {
		var types = local.types, strings = local.strings;
		inline function global(value:Int):Int
			return value > 0 ? local.globals[value - 1] + 1 : 0;
		inline function fields(list:Array<compiler.hl.HlCode.HlObjectField>):Array<compiler.hl.HlCode.HlObjectField>
			return [for (field in list) {name: strings[field.name], type: types[field.type]}];
		inline function methods(list:Array<compiler.hl.HlCode.HlObjectMethod>):Array<compiler.hl.HlCode.HlObjectMethod>
			return [for (method in list) {
				name: strings[method.name],
				functionIndex: local.functions[method.functionIndex],
				prototype: method.prototype
			}];
		inline function bindings(list:Array<Int>):Array<Int>
			return [for (index in 0...list.length) index % 2 == 1 ? local.functions[list[index]] : list[index]];
		return switch type {
			case Simple(_) | Flavored(_, _): type;
			case EnumTag(boxed, cacheGlobals): EnumTag(types[boxed],
				[for (value in cacheGlobals) local.globals[value]]);
			case Parameterized(kind, parameter): Parameterized(kind, types[parameter]);
			case Abstract(name): Abstract(strings[name]);
			case Function(arguments, result): Function([for (argument in arguments) types[argument]], types[result]);
			case Method(arguments, result): Method([for (argument in arguments) types[argument]], types[result]);
			case Object(name, base, value, list, methodList, bindingList, classId, interfaces):
				Object(strings[name], base < 0 ? -1 : types[base], global(value), fields(list), methods(methodList),
					bindings(bindingList), classId, [for (type in interfaces) types[type]]);
			case Structure(name, value, list, methodList, bindingList):
				Structure(strings[name], global(value), fields(list), methods(methodList), bindings(bindingList));
			case Virtual(name, list): Virtual(strings[name], fields(list));
			case Enum(name, value, constructors): Enum(strings[name], global(value),
				[for (constructor in constructors) {
					name: strings[constructor.name],
					params: [for (param in constructor.params) types[param]]
				}]);
		};
	}
}

/** The tables of the section being written, each by index in this build's dense table, in the section's order. */
private class HlSectionTables {
	public final names:Array<String> = [];
	/** Function indices. */
	public final functionImports:Array<Int> = [];
	public final globalImports:Array<Int> = [];
	public final typeImports:Array<Int> = [];

	/** Positions in `HlCode.natives`, one per library and name. */
	public final natives:Array<Int> = [];

	public final nativeKeys:Map<String, Int> = [];

	/** The keys of `natives`, in order. */
	public final nativeOrder:Array<String> = [];

	/** The function index of each native the section calls, in order of first use: several can share one of `natives`. */
	public final nativeFunctions:Array<Int> = [];
	public final types:Array<Int> = [];

	/** `types` with the section's indices (`HlSectionWriter.sectionTypes`), once made. */
	public var localTypes:Null<Array<HlTypeDef>> = null;

	/** The types the section defines, owned or shared, whose definitions are still to be walked. */
	public final definitions:Array<Int> = [];

	public final globals:Array<Int> = [];

	/** Positions in `HlCode.functions`. */
	public final functions:Array<Int> = [];

	/** Positions in `HlCode.constants`. */
	public final constants:Array<Int> = [];

	public final ints:Array<Int> = [];
	public final floats:Array<Int> = [];
	public final strings:Array<Int> = [];
	public final files:Array<String> = [];
	public final fileIndices:Map<String, Int> = [];

	/** For each of `functions`, where its entries in `uses` start. */
	public final useStarts:Array<Int> = [];

	/** By function then by `HlLoweredFunction.uses` entry, the index in the dense table of what the function names there. */
	public final uses:Array<Int> = [];

	final nameIndices:Map<String, Int> = [];

	public function new() {}

	/** Clears every scratch table for the next section, keeping their backing buffers. */
	public function reset():Void {
		names.truncate(0);
		functionImports.truncate(0);
		globalImports.truncate(0);
		typeImports.truncate(0);
		natives.truncate(0);
		nativeKeys.clear();
		nativeOrder.truncate(0);
		nativeFunctions.truncate(0);
		types.truncate(0);
		localTypes = null;
		definitions.truncate(0);
		globals.truncate(0);
		functions.truncate(0);
		constants.truncate(0);
		ints.truncate(0);
		floats.truncate(0);
		strings.truncate(0);
		files.truncate(0);
		fileIndices.clear();
		useStarts.truncate(0);
		uses.truncate(0);
		nameIndices.clear();
	}

	public function name(text:String):Int {
		var known = nameIndices.get(text);
		if (known == null) {
			known = names.length;
			names.push(text);
			nameIndices.set(text, known);
		}
		return known;
	}

	/** The section's index of the file at `path`, added when new. */
	public function file(path:String):Int {
		var known = fileIndices.get(path);
		if (known == null) {
			known = files.length;
			fileIndices.set(path, known);
			files.push(path);
		}
		return known;
	}
}

/**
 * What the sections of the last build were made from, for the next build to keep each section whose encoding would read the
 * same (`HlSectionWriter`). A section is one result, its bytes, kept while its reads (`HlSectionReads`) read the same and made
 * again otherwise, and kept as the same bytes when they come out equal: the query engine's `ModuleSection` query
 * (docs/design/QUERY_ENGINE.md, slice 7), whose reads are these. A build reads one and makes the next (`next`), so a failed
 * build leaves it as it was.
 */
@:allow(compiler.hl.HlSectionWriter)
class HlSectionCache {
	/** The sections, by path, of a write that laid out none (`layout`), as a live build's. */
	final entries:Map<String, HlSectionEntry>;

	/** The marks of the snapshots validated (`HlValidator`), which hold while they are the same objects. */
	final validation:HlValidationMarks;

	/** What the sections were encoded with besides their content (`HlSectionWriter.format`). */
	final format:String;

	/**
	 * The home module of each name (`HlSectionWriter.declaringModule`), while the declarations are the ones of `declared` at its
	 * revision `declaredRevision` and the modules those of `declaredModules`. A home is a function of the name and those alone,
	 * so the memo is shared by the builds that have them.
	 */
	final homes:Map<String, String>;

	final declared:DeclarationLineage;
	final declaredRevision:Int;
	final declaredModules:Map<String, Bool>;
	final moduleCount:Int;

	/** Whether the homes are the last build's: its declarations and modules were the same. */
	var sameHomes = false;

	/** The last file order of the sections (`orderOf`), with the set of them. */
	var order:Array<String> = [];

	var ordered:Map<String, Bool> = [];

	/**
	 * Where the last write put everything, with its sections: a write of a module that extends its tables continues it
	 * (`HlSectionWriter.continues`). Null for none, or for a write whose module says nothing of what changed, which keeps `entries`.
	 */
	var layout:Null<HlSectionLayout> = null;

	function new(entries, validation, format, homes, declared, declaredRevision, declaredModules, moduleCount) {
		this.entries = entries;
		this.validation = validation;
		this.format = format;
		this.homes = homes;
		this.declared = declared;
		this.declaredRevision = declaredRevision;
		this.declaredModules = declaredModules;
		this.moduleCount = moduleCount;
	}

	/**
	 * The cache a build writes with after `previous`: its sections when they were encoded alike, its homes when the declarations
	 * are the same.
	 */
	static function following(previous:Null<HlSectionCache>, format:String, modules:Map<String, Int>,
			declarations:DeclarationOwners):HlSectionCache {
		var alike = previous != null && previous.format == format,
			entries:Map<String, HlSectionEntry> = previous != null && alike ? previous.entries : [],
			layout = previous != null && alike ? previous.layout : null,
			validation = previous == null ? new HlValidationMarks() : previous.validation;
		if (previous != null && previous.declares(modules, declarations)) {
			var result = new HlSectionCache(entries, validation, format, previous.homes, previous.declared,
				previous.declaredRevision, previous.declaredModules, previous.moduleCount);
			result.order = previous.order;
			result.ordered = previous.ordered;
			result.sameHomes = true;
			result.layout = layout;
			return result;
		}
		var declaredModules:Map<String, Bool> = [], moduleCount = 0;
		for (module in modules.keys()) {
			declaredModules.set(module, true);
			moduleCount++;
		}
		var result = new HlSectionCache(entries, validation, format, [], declarations.lineage, declarations.revision(),
			declaredModules, moduleCount);
		result.layout = layout;
		return result;
	}

	/** The section at `path` the last write wrote, if it was encoded alike. */
	function kept(path:String):Null<HlSectionEntry> {
		var last = layout;
		if (last == null)
			return entries.get(path);
		var id = last.ids.get(path);
		return id == null ? null : last.sections[id];
	}

	/** Whether the declarations and modules are the ones the homes were worked out for. */
	function declares(modules:Map<String, Int>, declarations:DeclarationOwners):Bool {
		if (declarations.lineage != declared || declarations.revision() != declaredRevision)
			return false;
		var count = 0;
		for (module in modules.keys()) {
			if (!declaredModules.exists(module))
				return false;
			count++;
		}
		return count == moduleCount;
	}

	/** The section `name` belongs to: the module that declares what it is named after, or the shared section. */
	function homeOf(name:String, declarations:DeclarationOwners, modules:Map<String, Int>):String {
		var known = homes.get(name);
		if (known == null) {
			known = HlSectionWriter.declaringModule(name, declarations, modules) ?? HlSectionWriter.SHARED_SECTION;
			homes.set(name, known);
		}
		return known;
	}

	/** The sections `named` in file order: modules in path order (`StaticInitializationOrder.compareModules`), shared last. */
	function orderOf(named:Array<String>):Array<String> {
		var same = named.length == order.length;
		if (same)
			for (name in named)
				if (!ordered.exists(name)) {
					same = false;
					break;
				}
		if (same)
			return order;
		var modules = [for (name in named) if (name != HlSectionWriter.SHARED_SECTION) name];
		modules.sort(StaticInitializationOrder.compareModules);
		if (modules.length < named.length)
			modules.push(HlSectionWriter.SHARED_SECTION);
		order = modules;
		ordered = [for (name in modules) name => true];
		return order;
	}

	/** The cache after this one, with the sections of the build just written and where it put everything. */
	function next(written:Map<String, HlSectionEntry>, layout:Null<HlSectionLayout>):HlSectionCache {
		var result = new HlSectionCache(written, validation, format, homes, declared, declaredRevision, declaredModules,
			moduleCount);
		result.order = order;
		result.ordered = ordered;
		result.layout = layout;
		return result;
	}
}

/**
 * Where a write put everything (`HlSectionWriter.assignHomes`) and what of its module the next write compares with its own to
 * tell which sections may read otherwise (`HlSectionWriter.continueHomes`): the number of the tables it was relocated into and
 * their lengths, the places of its functions, the hashes of the modules' texts, its snapshots, and the sections written, by
 * position. Nothing changes any of it once made: a write that adds to it adds to copies.
 */
private class HlSectionLayout {
	public final serial:Int;
	public final functionIndices:Array<Int>;
	public final paths:Array<String>;
	public final ids:Map<String, Int>;
	public final typeHomes:Array<Int>;
	public final globalHomes:Array<Int>;
	public final types:Int;
	public final globals:Int;
	public final natives:Int;
	public final ownedFunctions:Array<Array<Int>>;
	public final ownedTypes:Array<Array<Int>>;
	public final ownedGlobals:Array<Array<Int>>;
	public final snapshotHomes:Map<Int, Int>;
	public final snapshots:Array<compiler.hl.HlCode.HlSourceSnapshot>;
	public final modules:Map<String, Int>;
	public final sections:Array<HlSectionEntry>;

	/** The loader's index of each function (`HlSectionOutput.linkedIndices`). */
	public final linked:Array<Int>;

	public function new(serial, functionIndices, paths, ids, typeHomes, globalHomes, types, globals,
			natives,
			ownedFunctions, ownedTypes, ownedGlobals, snapshotHomes, snapshots, modules, sections, linked) {
		this.linked = linked;
		this.serial = serial;
		this.functionIndices = functionIndices;
		this.paths = paths;
		this.ids = ids;
		this.typeHomes = typeHomes;
		this.globalHomes = globalHomes;
		this.types = types;
		this.globals = globals;
		this.natives = natives;
		this.ownedFunctions = ownedFunctions;
		this.ownedTypes = ownedTypes;
		this.ownedGlobals = ownedGlobals;
		this.snapshotHomes = snapshotHomes;
		this.snapshots = snapshots;
		this.modules = modules;
		this.sections = sections;
	}
}

/**
 * One section as written: its bytes and digest, with what its encoding read (`HlSectionWriter.readOwn`, `readNamed`) and the
 * hashes of the files its functions' lines are in.
 */
private class HlSectionEntry {
	public final own:HlSectionReads;
	public final named:HlSectionReads;
	public final collected:HlCollected;

	/** The content hashes of the files the lines of the section's functions are in: a change to one may move them. */
	public final files:Array<Int>;

	public final bytes:Bytes;

	/** The section's reuse key: two 32-bit FNV-1a hashes of its bytes, with different bases. */
	public final digestLow:Int;

	public final digestHigh:Int;

	/** The digest as 16 hexadecimal digits. */
	public final digest:String;

	function new(own:HlSectionReads, named:HlSectionReads, collected:HlCollected, files:Array<Int>, bytes:Bytes,
			digestLow:Int, digestHigh:Int, digest:String) {
		this.own = own;
		this.named = named;
		this.collected = collected;
		this.files = files;
		this.bytes = bytes;
		this.digestLow = digestLow;
		this.digestHigh = digestHigh;
		this.digest = digest;
	}

	/** The entry of `bytes`, with the digest of `same` when it holds the same bytes. */
	public static function of(own:HlSectionReads, named:HlSectionReads, collected:HlCollected, files:Array<Int>,
			bytes:Bytes, same:Null<HlSectionEntry>):HlSectionEntry {
		if (same != null)
			return new HlSectionEntry(own, named, collected, files, same.bytes, same.digestLow, same.digestHigh,
				same.digest);
		var low = 0x811C9DC5, high = 0x01000193 ^ bytes.length, index = 0, words = bytes.length & ~3;
		// A word read at a time, its bytes taken in order (little endian): one read per four bytes.
		while (index < words) {
			var word = bytes.getInt32(index), byte = word & 0xFF;
			low = (low ^ byte) * 0x01000193;
			high = (high ^ byte) * 0x01000197;
			byte = (word >>> 8) & 0xFF;
			low = (low ^ byte) * 0x01000193;
			high = (high ^ byte) * 0x01000197;
			byte = (word >>> 16) & 0xFF;
			low = (low ^ byte) * 0x01000193;
			high = (high ^ byte) * 0x01000197;
			byte = word >>> 24;
			low = (low ^ byte) * 0x01000193;
			high = (high ^ byte) * 0x01000197;
			index += 4;
		}
		while (index < bytes.length) {
			var byte = bytes.get(index++);
			low = (low ^ byte) * 0x01000193;
			high = (high ^ byte) * 0x01000197;
		}
		return new HlSectionEntry(own, named, collected, files, bytes, low, high,
			StringTools.hex(high, 8) + StringTools.hex(low, 8));
	}

	/** This entry, with its functions' lines in the files `files` names. */
	public function placed(files:Array<Int>):HlSectionEntry {
		if (files.length == this.files.length) {
			var same = true;
			for (index in 0...files.length)
				if (files[index] != this.files[index])
					same = false;
			if (same)
				return this;
		}
		return new HlSectionEntry(own, named, collected, files, bytes, digestLow, digestHigh, digest);
	}
}

/**
 * What a section was collected from, in the indices of the run of builds whose tables it was collected from
 * (`HlRelocations.chain`): the types and globals it owns, the functions it imports with the type each had, and the natives it
 * names in order of first use; its functions are what its encoding read of them (`HlSectionReads.functionAt`). A build of the
 * same run checks these to keep the section without collecting it (`HlSectionWriter.unchanged`).
 */
private typedef HlCollected = {
	final chain:Int;
	final ownedTypes:Array<Int>;

	/**
	 * The definitions of `ownedTypes`, as the objects they were, which a live build can redefine in their slots; null for a
	 * write that lays its sections out (`HlSectionLayout`), whose tables never change an entry once made.
	 */
	final ownedDefinitions:Null<Array<HlTypeDef>>;

	final ownedGlobals:Array<Int>;
	final imports:Array<Int>;
	final importTypes:Array<Int>;
	final nativeOrder:Array<String>;
}

/**
 * The values a section's encoding read (`HlSectionWriter.readOwn`, `readNamed`), recorded in order; then checked against what a later
 * build reads in the same order, which reads the same while `same` holds and `complete` says every value was read again.
 */
private class HlSectionReads {
	final ints:Array<Int> = [];
	final floats:Array<Float> = [];
	final strings:Array<String> = [];
	final types:Array<HlTypeDef> = [];
	final objects:Array<HlFunction> = [];
	var checking = false;
	var intAt = 0;
	var floatAt = 0;
	var stringAt = 0;
	var typeAt = 0;
	var objectAt = 0;

	public var same(default, null) = true;
	public var exactObjects(default, null) = true;

	public function new() {}

	public inline function isChecking():Bool
		return checking;

	/** Starts checking the recorded values, from the first. */
	public function check():Void {
		checking = true;
		same = true;
		exactObjects = true;
		intAt = floatAt = stringAt = typeAt = objectAt = 0;
	}

	/** How many functions were read (`object`), and the one read at `index`: the section's functions, in order. */
	public inline function functions():Int
		return objects.length;

	public inline function functionAt(index:Int):HlFunction
		return objects[index];

	public function complete():Bool
		return same && intAt == ints.length && floatAt == floats.length && stringAt == strings.length
			&& typeAt == types.length && objectAt == objects.length;

	public function int(value:Int):Void
		if (!checking)
			ints.push(value);
		else {
			if (intAt >= ints.length || ints[intAt] != value)
				same = false;
			intAt++;
		}

	/** Floats by their bits, as the module pools them. */
	public function float(value:Float):Void
		if (!checking)
			floats.push(value);
		else {
			if (floatAt >= floats.length || !sameBits(floats[floatAt], value))
				same = false;
			floatAt++;
		}

	static function sameBits(left:Float, right:Float):Bool
		return HlSymbolTable.sameFloat(left, right)
			|| Math.isNaN(left) && Math.isNaN(right)
			&& haxe.io.FPHelper.doubleToI64(left) == haxe.io.FPHelper.doubleToI64(right);

	public function string(value:String):Void
		if (!checking)
			strings.push(value);
		else {
			if (stringAt >= strings.length || strings[stringAt] != value)
				same = false;
			stringAt++;
		}

	public function type(value:HlTypeDef):Void
		if (!checking)
			types.push(value);
		else {
			if (typeAt >= types.length || !HlSymbolTable.sameType(types[typeAt], value))
				same = false;
			typeAt++;
		}

	/** Checks dense `value`, mapped through `local`, against the next recorded section-local type without allocating. */
	public function localType(value:HlTypeDef, local:HlSectionIndices):Void {
		if (typeAt >= types.length || !sameLocalType(types[typeAt], value, local))
			same = false;
		typeAt++;
	}

	static function sameLocalType(recorded:HlTypeDef, dense:HlTypeDef, local:HlSectionIndices):Bool {
		var localTypes = local.types,
			localStrings = local.strings,
			localGlobals = local.globals,
			localFunctions = local.functions;
		return switch [recorded, dense] {
			case [Simple(a), Simple(b)]: a == b;
			case [Flavored(a, aValue), Flavored(b, bValue)]: a == b && aValue == bValue;
			case [EnumTag(a, aGlobals), EnumTag(b, bGlobals)]:
				a == localTypes[b] && sameMappedInts(aGlobals, bGlobals, localGlobals);
			case [Parameterized(a, aParameter), Parameterized(b, bParameter)]:
				a == b && aParameter == localTypes[bParameter];
			case [Abstract(a), Abstract(b)]: a == localStrings[b];
			case [Function(aArguments, a), Function(bArguments, b)] | [Method(aArguments, a), Method(bArguments, b)]:
				a == localTypes[b] && sameMappedInts(aArguments, bArguments, localTypes);
			case [
				Object(aName, aBase, aGlobal, aFields, aMethods, aBindings, aClass, aInterfaces),
				Object(bName, bBase, bGlobal, bFields, bMethods, bBindings, bClass, bInterfaces)
			]:
				aName == localStrings[bName] && aBase == (bBase < 0 ? -1 : localTypes[bBase])
					&& aGlobal == (bGlobal > 0 ? localGlobals[bGlobal - 1] + 1 : 0) && aClass == bClass
					&& sameMappedFields(aFields, bFields, localStrings, localTypes)
					&& sameMappedMethods(aMethods, bMethods, localStrings, localFunctions)
					&& sameMappedBindings(aBindings, bBindings, localFunctions)
					&& sameMappedInts(aInterfaces, bInterfaces, localTypes);
			case [
				Structure(aName, aGlobal, aFields, aMethods, aBindings),
				Structure(bName, bGlobal, bFields, bMethods, bBindings)
			]:
				aName == localStrings[bName] && aGlobal == (bGlobal > 0 ? localGlobals[bGlobal - 1] + 1 : 0)
					&& sameMappedFields(aFields, bFields, localStrings, localTypes)
					&& sameMappedMethods(aMethods, bMethods, localStrings, localFunctions)
					&& sameMappedBindings(aBindings, bBindings, localFunctions);
			case [Virtual(aName, aFields), Virtual(bName, bFields)]:
				aName == localStrings[bName] && sameMappedFields(aFields, bFields, localStrings, localTypes);
			case [Enum(aName, aGlobal, aConstructors), Enum(bName, bGlobal, bConstructors)]:
				if (aName != localStrings[bName] || aGlobal != (bGlobal > 0 ? localGlobals[bGlobal - 1] + 1 : 0)
					|| aConstructors.length != bConstructors.length)
					false;
				else {
					var ok = true;
					for (index in 0...aConstructors.length)
						if (aConstructors[index].name != localStrings[bConstructors[index].name]
							|| !sameMappedInts(aConstructors[index].params, bConstructors[index].params, localTypes)) {
							ok = false;
							break;
						}
					ok;
				}
			default: false;
		};
	}

	static function sameMappedInts(recorded:Array<Int>, dense:Array<Int>, map:Array<Int>):Bool {
		if (recorded.length != dense.length)
			return false;
		for (index in 0...recorded.length)
			if (recorded[index] != map[dense[index]])
				return false;
		return true;
	}

	static function sameMappedFields(recorded:Array<compiler.hl.HlCode.HlObjectField>,
			dense:Array<compiler.hl.HlCode.HlObjectField>, strings:Array<Int>, types:Array<Int>):Bool {
		if (recorded.length != dense.length)
			return false;
		for (index in 0...recorded.length)
			if (recorded[index].name != strings[dense[index].name]
				|| recorded[index].type != types[dense[index].type])
				return false;
		return true;
	}

	static function sameMappedMethods(recorded:Array<compiler.hl.HlCode.HlObjectMethod>,
			dense:Array<compiler.hl.HlCode.HlObjectMethod>, strings:Array<Int>, functions:Array<Int>):Bool {
		if (recorded.length != dense.length)
			return false;
		for (index in 0...recorded.length)
			if (recorded[index].name != strings[dense[index].name]
				|| recorded[index].functionIndex != functions[dense[index].functionIndex]
				|| recorded[index].prototype != dense[index].prototype)
				return false;
		return true;
	}

	static function sameMappedBindings(recorded:Array<Int>, dense:Array<Int>, functions:Array<Int>):Bool {
		if (recorded.length != dense.length)
			return false;
		for (index in 0...recorded.length)
			if (recorded[index] != (index % 2 == 1 ? functions[dense[index]] : dense[index]))
				return false;
		return true;
	}

	/**
	 * A function: the same object is the same code, and so is one lowered again to the same code up to the indices of what it
	 * names and the anchors its locations count from, which the reads after it compare (`HlSectionWriter.readNamed`). With
	 * `spans` the locations' columns and ranges are encoded too.
	 */
	public function object(value:HlFunction, spans:Bool):Void
		if (!checking)
			objects.push(value);
		else {
			if (objectAt >= objects.length)
				same = false;
			else if (objects[objectAt] != value) {
				exactObjects = false;
				if (!sameCode(objects[objectAt], value, spans))
					same = false;
			}
			objectAt++;
		}

	static function sameCode(a:HlFunction, b:HlFunction, spans:Bool):Bool {
		if (HlFunctionEquality.difference(a, b, false) != null)
			return false;
		var x = a.debugLocations, y = b.debugLocations;
		if (x.length != y.length)
			return false;
		var forward:Map<Int, Int> = [], backward:Map<Int, Int> = [];
		for (index in 0...x.length) {
			var p = x[index], q = y[index], mapped = forward.get(p.anchor), origin = backward.get(q.anchor);
			if (mapped == null && origin == null) {
				forward.set(p.anchor, q.anchor);
				backward.set(q.anchor, p.anchor);
			} else if (mapped != q.anchor || origin != p.anchor)
				return false;
			if (p.line != q.line
				|| spans
				&& (p.column != q.column || p.endLine != q.endLine || p.endColumn != q.endColumn || p.start != q.start
				|| p.end != q.end || p.flags != q.flags || p.generatedText != q.generatedText))
				return false;
		}
		return true;
	}
}
