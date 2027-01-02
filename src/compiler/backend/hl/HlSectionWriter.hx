package compiler.backend.hl;

import std.text.StringBuilder;
import std.compression.Lz4Block;
import compiler.core.InternalError;
import compiler.core.Parallel;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.backend.hl.HlCode.HlNative;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.incremental.HlRelocations;
import compiler.backend.hl.incremental.HlRequestKeys;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.ir.pipeline.StaticInitializationOrder;
import compiler.semantic.DeclarationOwners;
import compiler.semantic.DeclarationOwners.DeclarationLineage;
import std.bytes.Bytes;
import std.bytes.SegmentedBytes;
import std.text.Format;
import compiler.backend.hl.HlSectionEncoder.EncodedSectionResult;
import compiler.backend.hl.HlSectionEncoder.HlSectionEncoderScratch;
import compiler.backend.hl.HlSectionReads.HlCollected;
import compiler.backend.hl.HlSectionReads.HlOwnedLists;
import compiler.backend.hl.HlSectionReads.HlSectionLayout;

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

	/** Updated build-level section manifest for `StoredHlSections`, or null when not memoized / not a plain build. */
	@:optional final manifest:Null<compiler.backend.hl.persistence.HlSectionManifest>;
}

/** A section as a build wrote it: its module path, its bytes and their digest (`HlSectionEntry`), as 16 hexadecimal digits. */
typedef HlWrittenSection = {
	final path:String;
	final bytes:Bytes;
	final digest:String;
}

/** A 128-bit process-independent fingerprint of everything a section's encoding read (`readOwn` and `readNamed`). */
typedef HlSectionFingerprint = {
	final first:Int;
	final second:Int;
	final third:Int;
	final fourth:Int;
}

/** A persisted section entry kept in the query store (`StoredHlSections`), free of process-local ids. */
typedef HlStoredSection = {
	final path:String;
	final fingerprint:HlSectionFingerprint;
	final bytes:Bytes;
	final digestLow:Int;
	final digestHigh:Int;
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
 * - A source text, with the places of its declarations and the snapshot of it, goes with the module of its file.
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
@:allow(compiler.backend.hl)
class HlSectionWriter {
	public static inline final VERSION = 9;

	/** The section that holds what no module owns. Not a module path, so no module's section can take it. */
	public static inline final SHARED_SECTION = "$shared";

	static inline final FILE_DEBUG = 1;
	static inline final SECTION_CODE = 1;
	/** Version 2 gives object types their class id, version 3 the interfaces they implement (the HLB 11 type layout). */
	static inline final SECTION_CODE_VERSION = 4;
	static inline final SECTION_LZ4 = 1;

	/** An anchor the section of its file places, by its name in it. */
	static inline final ANCHOR_NAMED = 0;

	/** An anchor in an older text, whose declaration an edit removed, or in none, placed where it is named. */
	static inline final ANCHOR_PLACED = 1;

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

	/** `globalHomes` of a global nothing names any more: it lost its name (`HlSymbolTable.retireGlobals`), or its object is gone. */
	static inline final GONE = -3;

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
	 * (Lz4Block), or null to store them as they are; without the HashLink natives they are stored as they are. A section of
	 * `previous` (the last build's) whose encoding would read the same is kept. `checkReuse` encodes the kept sections again to
	 * check they are the same, and links the result as the loader does (`HlStaticLink`). Without `memoize`, for a compile no
	 * later build follows, the sections' reads are not taken and the cache returned keeps none. `patchable`, for a module a live
	 * host patches: its shared section defines the String object and declares every native of the layout whether or not its
	 * code uses them, since the String constants a patch adds are made of it and the runtime makes them only of the types the
	 * running module has, and a patch can call a native only the running module declares.
	 */
	public static function write(code:HlCode, modules:Map<String, Int>, declarations:DeclarationOwners,
			?compression:Int, checkReuse:Bool = false, ?previous:HlSectionCache, memoize:Bool = true,
			patchable:Bool = false,
			?manifestPlan:compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan,
			?manifestDigests:compiler.backend.hl.persistence.HlSectionManifest.HlManifestDigests):HlSectionOutput {
		var writer = new HlSectionWriter(code, compression, patchable, manifestPlan,
			previous == null ? null : previous.layout),
			cache = HlSectionCache.following(previous, writer.format(), modules, declarations);
		var output = writer.encode(cache, modules, declarations, checkReuse, memoize, manifestPlan, manifestDigests);
		if (checkReuse)
			HlStaticLink.link(output.bytes.toBytes());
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
		if (name.startsWith(STRUCTURE_PRINTER)
			|| compiler.backend.hl.lower.HlLoweringDecisions.lazySharedGlobalType(name) != null)
			return null;
		var bytes = name.utf8Bytes(), end = 0;
		while (end < bytes.length && !endsDeclaration(bytes.get(end)))
			end++;
		var start = 0;
		while (start < end) {
			var stop = start;
			while (stop < end && bytes.get(stop) != ":".code)
				stop++;
			var from = start;
			while (from < stop && bytes.get(from) == "$".code)
				from++;
			var to = from;
			while (to < stop && bytes.get(to) != "$".code)
				to++;
			while (to > from) {
				var candidate = name.slice(bytes.textIndex(from), bytes.textIndex(to)),
					module = declarations.get(candidate);
				if (module != null)
					return module;
				if (modules.exists(candidate))
					return candidate;
				to--;
				while (to >= 0 && bytes.get(to) != ".".code)
					to--;
				if (to < from)
					break;
			}
			start = stop + 1;
		}
		return null;
	}

	static inline final STRUCTURE_PRINTER = "$anon:";

	/** The section `name` is keyed in: the module that declares what it is named after, the descriptor init chunk's own section, or the shared section. */
	public static function homeOf(name:String, declarations:DeclarationOwners, modules:Map<String, Int>):String
		return declaringModule(name, declarations, modules)
			?? (name.startsWith(compiler.ir.passes.objects.IrTypeDescriptors.INITIALIZER)
			? name : SHARED_SECTION);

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

	/** By global index: its section, `CONSTANT` or `GONE`. */
	var globalHomes:Array<Int> = [];

	/** Whether a shared definition is another than in the last write (`HlRelocations.redefined`), which any section may define. */
	var sharedRedefined = false;

	/** By function index: the position in `code.functions`, or -1 for a native. */
	final functionPositions:Array<Int>;

	/** By function index: the position in `code.natives`, or -1 for a function. */
	final nativePositions:Array<Int>;

	/** By global index: its constant in `code.constants`, or -1. */
	final constantOfGlobal:Array<Int>;

	/** By global index: the type whose class value it holds, or -1. */
	final valueOfGlobal:Array<Int>;

	/** By source hash, the section that places the text's declarations and carries the snapshot of it. */
	var snapshotHomes:Map<Int, Int> = [];

	/** Whether `anchor` is in a current text that a section of this build places (so it can be encoded as `ANCHOR_NAMED`). */
	public inline function anchorNamed(anchor:Int):Bool
		return code.sources.inCurrentText(anchor) && snapshotHomes.exists(code.sources.fileHash(anchor));

	/** By path symbol id, the section's position in `paths`. */
	var sectionIds = new SymbolMap<Int>();

	/** The files of every section of a module without lines, or of a write that lays out none (`filesOf`). */
	final noFiles:Array<Int> = [];

	final noFilePaths:Array<String> = [];

	/** By section: the positions in `code.functions`, and the types and globals, it owns, each in order. */
	var ownedFunctions:Array<Array<Int>> = [];

	var ownedTypes:Array<Array<Int>> = [];
	var ownedGlobals:Array<Array<Int>> = [];

	/** By type index: its lifetime group (`HlCode.typeLifetimes`), or null; empty when no type names one. */
	final typeGroups:Array<Null<String>> = [];

	/**
	 * The lifetime groups of the shared definitions, which every section defining one writes with its own (`sharedGroupsOf`):
	 * empty when none names one.
	 */
	var sharedGroups = "";

	function new(code:HlCode, compression:Null<Int>, patchable:Bool,
			?manifestPlan:compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan,
			?previousLayout:HlSectionLayout) {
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
		if (code.typeLifetimes.length > 0) {
			for (_ in 0...code.types.length)
				typeGroups.push(null);
			for (entry in code.typeLifetimes)
				for (type in entry.types)
					typeGroups[type] = entry.group;
		}
		if (manifestPlan != null) {
			hasDebug = manifestPlan.manifest.hasDebug;
			spans = manifestPlan.manifest.spans;
		} else {
			var debug = false;
			if (previousLayout != null && !previousLayout.hasDebug && relocations.extended == previousLayout.serial
				&& relocations.changed != null) {
				for (position in relocations.changed)
					if (code.functions[position].hasDebugLocations()) {
						debug = true;
						break;
					}
			} else {
				for (fn in code.functions)
					if (fn.hasDebugLocations()) {
						debug = true;
						break;
					}
			}
			hasDebug = debug;
			var withSpans = false;
			for (section in code.debugSections)
				if (section.kind == HlWriter.OPCODE_SOURCE_SPANS)
					withSpans = true;
			spans = withSpans;
		}
		if (code.functionNames.length != code.functions.length)
			throw new InternalError("A module of sections needs the name of every function");
		var canReuseSlots = previousLayout != null && manifestPlan == null
			&& relocations.extended == previousLayout.serial && sameNatives(code.natives, previousLayout.natives)
			&& sameInts(relocations.functionIndices, previousLayout.functionIndices);
		if (canReuseSlots && previousLayout != null) {
			functionPositions = previousLayout.functionPositions;
			nativePositions = previousLayout.nativePositions;
		} else {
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
			var fnPos:Array<Int> = [], natPos:Array<Int> = [];
			fill(fnPos, slotCount);
			fill(natPos, slotCount);
			for (position in 0...code.functions.length)
				fnPos[relocations.functionIndices[position]] = position;
			for (position in 0...code.natives.length)
				natPos[code.natives[position].functionIndex] = position;
			functionPositions = fnPos;
			nativePositions = natPos;
		}
		var canReuseGlobals = previousLayout != null && manifestPlan == null
			&& relocations.extended == previousLayout.serial && code.globals.length == previousLayout.globals;
		if (canReuseGlobals && previousLayout != null && code.constants.length == previousLayout.constants)
			constantOfGlobal = previousLayout.constantOfGlobal;
		else {
			var constOf:Array<Int> = [];
			fill(constOf, code.globals.length);
			for (index in 0...code.constants.length)
				constOf[code.constants[index].global] = index;
			constantOfGlobal = constOf;
		}
		if (canReuseGlobals && previousLayout != null && code.types.length == previousLayout.types
			&& relocations.redefined.length == 0)
			valueOfGlobal = previousLayout.valueOfGlobal;
		else {
			var valOf:Array<Int> = [];
			fill(valOf, code.globals.length);
			for (index in 0...code.types.length)
				switch code.types[index] {
					case Object(_, _, global, _, _, _, _, _) | Structure(_, global, _, _, _, _) if (global > 0):
						valOf[global - 1] = index;
					default:
				}
			valueOfGlobal = valOf;
		}
	}

	static function sectionThreads():Int
		return Parallel.configuredThreads("HAXEON_SECTION_THREADS");

	/** What sections are encoded with besides their content: a section of another format is never kept. */
	function format():String
		return (hasDebug ? "debug" : "plain") + (spans ? "+spans" : "") + ":" + compression;

	static function fill(values:Array<Int>, length:Int):Void {
		values.resize(length);
		for (index in 0...length)
			values[index] = -1;
	}

	static function setAt(values:Array<Int>, index:Int, value:Int):Void {
		if (index >= values.length) {
			var start = values.length;
			values.resize(index + 1);
			for (i in start...index)
				values[i] = -1;
		}
		values[index] = value;
	}

	// ---- homes

	/**
	 * Gives every function, type, global and snapshot its section (`functionHomes`, `typeHomes`, `globalHomes`, `snapshotHomes`),
	 * puts the sections in file order (`paths`, `sectionIds`) and lists what each owns.
	 */
	function assignHomes(cache:HlSectionCache, modules:Map<String, Int>, declarations:DeclarationOwners):Void {
		var ids = new SymbolMap<Int>(), named:Array<String> = [];
		function section(module:String):Int {
			var moduleId = SymbolTable.intern(module);
			var id = ids.get(moduleId);
			if (id == null) {
				id = named.length;
				ids.set(moduleId, id);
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
		if (hasDebug) {
			var byHash = modulesByHash(modules);
			for (snapshot in code.sourceTexts)
				snapshotHomes.set(snapshot.sourceHash,
					snapshotSection(byHash.get(snapshot.sourceHash), section, cache, modules,
					declarations));
		}

		// The sections in file order: modules in path order, the shared section last.
		var order = cache.orderOf(named);
		var renumbered = [for (_ in named) -1];
		var nextSectionIds = new SymbolMap<Int>();
		for (index in 0...order.length) {
			var orderId = SymbolTable.intern(order[index]);
			renumbered[ids.get(orderId) ?? throw new InternalError('Section ${order[index]} has no id')] = index;
			nextSectionIds.set(orderId, index);
		}
		paths = order;
		sectionIds = nextSectionIds;
		functionHomes = [for (home in functionHomes) renumbered[home]];
		typeHomes = [for (home in typeHomes) home >= 0 ? renumbered[home] : home];
		globalHomes = [for (home in globalHomes) home >= 0 ? renumbered[home] : home];
		for (hash => home in snapshotHomes)
			snapshotHomes.set(hash, renumbered[home]);
		ownedFunctions = [for (_ in paths) []];
		for (position in 0...functionHomes.length)
			ownedFunctions[functionHomes[position]].push(position);
		listOwned();
	}

	/** Lists the types and globals each section owns from their homes, each list in key order (`orderByKey`). */
	function listOwned():Void {
		ownedGlobals = [for (_ in paths) []];
		ownedTypes = [for (_ in paths) []];
		for (global in 0...globalHomes.length)
			if (globalHomes[global] >= 0)
				ownedGlobals[globalHomes[global]].push(global);
		for (type in 0...typeHomes.length)
			if (typeHomes[type] >= 0)
				ownedTypes[typeHomes[type]].push(type);
		for (owned in ownedTypes)
			orderByKey(owned, typeKey);
		for (owned in ownedGlobals)
			orderByKey(owned, globalKey);
	}

	/**
	 * Puts a section's types or globals in the order of their keys. Their indices are the order this module's tables asked for
	 * them in, which a build that keeps the last one's tables extends at the end where a fresh one starts over: in index order, a
	 * section would be written otherwise by a warm build than by a fresh one.
	 */
	static function orderByKey(owned:Array<Int>, key:(Int) -> String):Void {
		if (owned.length < 2)
			return;
		var keys = [for (entry in owned) key(entry)], order = [for (index in 0...owned.length) index];
		order.sort((a, b) -> {
			var left = keys[a], right = keys[b];
			left < right ? -1 : left > right ? 1 : 0;
		});
		var entries = owned.copy();
		for (index in 0...order.length)
			owned[index] = entries[order[index]];
	}

	/** The home of the type at `index`, by `section` of the module it belongs to; an enum tag's is the one of its enum. */
	function homeOfType(index:Int, section:(String) -> Int, cache:HlSectionCache, modules:Map<String, Int>,
			declarations:DeclarationOwners):Int
		return switch code.types[index] {
			case Object(name, _, _, _, _, _, _, _) | Structure(name, _, _, _, _, _):
				HlSymbolTable.isSharedDefinition(code.strings[name])
					? SHARED_DEFINITION : section(cache.homeOf(typeKey(index), declarations, modules));
			case Enum(name, _, _) | Virtual(name, _):
				section(cache.homeOf(code.strings[name], declarations, modules));
			default: STRUCTURAL;
		};

	/** The homes of the types from `from` on (`homeOfType`). */
	function placeTypes(from:Int, section:(String) -> Int, cache:HlSectionCache, modules:Map<String, Int>,
			declarations:DeclarationOwners):Void {
		var types = code.types;
		typeHomes.resize(types.length);
		for (index in from...types.length)
			typeHomes[index] = homeOfType(index, section, cache, modules, declarations);
		for (index in from...types.length)
			switch types[index] {
				case EnumTag(boxed, _):
					typeHomes[index] = typeHomes[boxed] >= 0 ? typeHomes[boxed] : section(SHARED_SECTION);
				default:
			}
	}

	/**
	 * The homes of the globals from `globals` on: a type's value or enum constants go with it, a static with its declaration; a
	 * literal constant is no one's. A type's globals are as old as it is or its definition, so only the types from `types` on and
	 * those defined otherwise can own them.
	 */
	function placeGlobals(types:Int, globals:Int, section:(String) -> Int, cache:HlSectionCache,
			modules:Map<String, Int>,
			declarations:DeclarationOwners):Void {
		globalHomes.resize(code.globals.length);
		for (global in globals...code.globals.length)
			globalHomes[global] = constantOfGlobal[global] >= 0 ? CONSTANT : UNPLACED;
		function owner(global:Int, type:Int):Void {
			if (global >= 0 && globalHomes[global] == UNPLACED)
				globalHomes[global] = typeHomes[type] >= 0 ? typeHomes[type] : section(SHARED_SECTION);
		}
		function ownedBy(index:Int):Void
			switch code.types[index] {
				case Object(_, _, global, _, _, _, _, _) | Structure(_, global, _, _, _, _) | Enum(_, global, _):
					owner(global - 1, index);
				case EnumTag(_, cacheGlobals):
					for (global in cacheGlobals)
						owner(global, index);
				default:
			}
		for (index in types...code.types.length)
			ownedBy(index);
		for (index in relocations.redefined)
			ownedBy(index);
		for (global in globals...code.globals.length)
			if (globalHomes[global] == UNPLACED)
				globalHomes[global] = hasGlobalKey(global)
					? section(cache.homeOf(globalKey(global), declarations, modules)) : GONE;
	}

	/** By content hash, the module of that text first in path order: a snapshot is of a module's file. */
	static function modulesByHash(modules:Map<String, Int>):Map<Int, String> {
		var byHash:Map<Int, String> = [];
		for (module => hash in modules) {
			var existing = byHash.get(hash);
			if (existing == null || StaticInitializationOrder.compareModules(module, existing) < 0)
				byHash.set(hash, module);
		}
		return byHash;
	}

	/** What `modulesByHash` maps `hash` to. */
	static function moduleWithHash(modules:Map<String, Int>, hash:Int):Null<String> {
		var first:Null<String> = null;
		for (module => own in modules)
			if (own == hash && (first == null || StaticInitializationOrder.compareModules(module, first) < 0))
				first = module;
		return first;
	}

	/** The section of the snapshot of `module`'s text (`HashLinkBackendSession.attachSourceSnapshots`). */
	function snapshotSection(module:Null<String>, section:(String) -> Int, cache:HlSectionCache,
			modules:Map<String, Int>, declarations:DeclarationOwners):Int {
		return section(module == null ? SHARED_SECTION : cache.homeOf(module, declarations, modules));
	}

	/**
	 * Whether this module's homes follow from `last`'s, the last write's (`continueHomes`): its tables extend the ones `last` was
	 * written from (`HlRelocations.extended`), so every index names what it named there, what both have is at home where it was, and a
	 * native both have is the same.
	 */
	function continues(last:HlSectionLayout, sameHomes:Bool):Bool
		return sameHomes && relocations.changed != null && relocations.extended == last.serial
			&& code.types.length >= last.types && code.globals.length >= last.globals && keepsNatives(last);

	/** Whether every index that is a native's in this module and in `last` is the same native's, and none is a function's in one. */
	function keepsNatives(last:HlSectionLayout):Bool {
		if (sameNatives(code.natives, last.natives))
			return true;
		if (patchable)
			return false;
		for (native in last.natives) {
			var index = native.functionIndex;
			if (index >= functionPositions.length)
				continue;
			var position = nativePositions[index];
			if (functionPositions[index] >= 0 || (position >= 0 && !sameNative(code.natives[position], native)))
				return false;
		}
		for (native in code.natives)
			if (native.functionIndex < last.functionPositions.length
				&& last.functionPositions[native.functionIndex] >= 0)
				return false;
		return true;
	}

	/** Whether nothing this module has is at another home than in the last build, as far as the homes known then say. */
	function keepsHomes(cache:HlSectionCache, modules:Map<String, Int>):Bool {
		var moved = cache.moved;
		if (moved == null)
			return false;
		if (compiler.core.Maps.isEmpty(moved))
			return true;
		for (name in code.functionNames)
			if (moved.exists(name))
				return false;
		for (index in 0...code.types.length)
			switch code.types[index] {
				case Object(_, _, _, _, _, _, _, _) | Structure(_, _, _, _, _, _) | Enum(_, _, _) | Virtual(_, _):
					if (moved.exists(typeKey(index)))
						return false;
				default:
			}
		for (global in 0...code.globals.length)
			if (hasGlobalKey(global) && moved.exists(globalKey(global)))
				return false;
		for (module in modules.keys())
			if (moved.exists(module))
				return false;
		return true;
	}

	static inline function sameNative(a:HlNative, b:HlNative):Bool
		return a == b || (a.functionIndex == b.functionIndex && a.library == b.library && a.name == b.name
			&& a.type == b.type);

	static function sameNatives(left:Array<HlNative>, right:Array<HlNative>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (!sameNative(left[index], right[index]))
				return false;
		return true;
	}

	/**
	 * Takes the homes of `last`, which this module continues (`continues`), with homes for what it adds and without what it has no
	 * more, and marks the sections whose encoding may read otherwise than when `last` was written: those owning other functions, types
	 * or globals than there, a function `HlRelocations.changed` names or a type `HlRelocations.redefined` does, those that import a
	 * function whose type is another, those whose functions' lines are in a file whose text changed (`HlSectionEntry.files`), those
	 * whose snapshots changed and those defining a type whose lifetime group changed. Null when a section is added or has nothing
	 * left: the homes are then assigned afresh.
	 */
	function continueHomes(last:HlSectionLayout, cache:HlSectionCache, modules:Map<String, Int>,
			declarations:DeclarationOwners):Null<Array<Bool>> {
		paths = last.paths;
		sectionIds = last.ids;
		typeHomes = last.typeHomes;
		globalHomes = last.globalHomes;
		snapshotHomes = last.snapshotHomes;
		ownedFunctions = last.ownedFunctions;
		functionHomes = last.functionHomes;
		ownedTypes = last.ownedTypes;
		ownedGlobals = last.ownedGlobals;
		var marks = [for (_ in paths) false], missing = false;
		function section(module:String):Int {
			var id = sectionIds.get(SymbolTable.intern(module));
			if (id == null) {
				missing = true;
				return 0;
			}
			return id;
		}
		if (!sameInts(relocations.functionIndices, last.functionIndices))
			continueFunctions(last, marks,
				position -> section(cache.homeOf(functionKey(position), declarations, modules)));
		var redefined = relocations.redefined;
		if (code.types.length > last.types || redefined.length > 0) {
			typeHomes = typeHomes.copy();
			placeTypes(last.types, section, cache, modules, declarations);
			var lists = new HlOwnedLists(ownedTypes, marks);
			for (type in redefined) {
				typeHomes[type] = homeOfType(type, section, cache, modules, declarations);
				lists.move(type, last.typeHomes[type], typeHomes[type]);
				if (typeHomes[type] == SHARED_DEFINITION)
					for (id in 0...marks.length)
						marks[id] = true;
			}
			for (type in last.types...code.types.length)
				lists.move(type, STRUCTURAL, typeHomes[type]);
			ownedTypes = lists.ordered(typeKey);
		}
		var dropped = relocations.dropped;
		if (code.globals.length > last.globals || dropped.length > 0) {
			globalHomes = globalHomes.copy();
			placeGlobals(last.types, last.globals, section, cache, modules, declarations);
			var lists = new HlOwnedLists(ownedGlobals, marks);
			for (global in dropped) {
				globalHomes[global] = GONE;
				lists.move(global, last.globalHomes[global], GONE);
			}
			for (global in last.globals...code.globals.length)
				lists.move(global, GONE, globalHomes[global]);
			ownedGlobals = lists.ordered(globalKey);
		}
		if (missing)
			return null;
		// What imports a function whose type is another reads that type.
		var changed = relocations.changed, retyped:Map<Int, Bool> = [], anyRetyped = false;
		if (changed != null)
			for (position in changed) {
				marks[functionHomes[position]] = true;
				var index = relocations.functionIndices[position],
					was = index < last.functionPositions.length ? last.functionPositions[index] : -1;
				if (was >= 0 && last.functionTypes[was] != functionType(position)) {
					retyped.set(index, true);
					anyRetyped = true;
				}
			}
		if (anyRetyped)
			for (id in 0...marks.length)
				if (!marks[id] && last.sections[id].importsAny(retyped))
					marks[id] = true;
		// A section writes the lifetime group of each type it defines: of a shared definition, every section defining it.
		if (typeGroups.length > 0 || last.typeGroups.length > 0)
			for (type in 0...last.types)
				if (groupOf(type) != last.groupOf(type)) {
					var home = typeHomes[type];
					if (home >= 0)
						marks[home] = true;
					else if (home == SHARED_DEFINITION)
						for (id in 0...marks.length)
							marks[id] = true;
				}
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
		if (hasDebug && (rehashed.length > 0 || !sameSnapshots(code.sourceTexts, last.snapshots))) {
			// A few texts changed: their modules are found by looking through all, and only many build the map of every hash.
			var byHash:Null<Map<Int, String>> = null, looked = 0;
			function moduleOf(hash:Int):Null<String> {
				if (byHash == null && ++looked <= 8)
					return moduleWithHash(modules, hash);
				var map = byHash;
				if (map == null)
					byHash = map = modulesByHash(modules);
				return map.get(hash);
			}
			snapshotHomes = snapshotHomes.copy();
			function place(hash:Int):Void {
				var home = snapshotSection(moduleOf(hash), section, cache, modules, declarations),
					was = snapshotHomes.get(hash);
				if (was != home) {
					if (was != null)
						marks[was] = true;
					marks[home] = true;
					snapshotHomes.set(hash, home);
				}
			}
			// Both in order of hash: a snapshot one has and the other has not changes its section.
			var now = code.sourceTexts, before = last.snapshots, at = 0, was = 0;
			while (at < now.length || was < before.length) {
				var hash = at < now.length ? now[at].sourceHash : 0,
					old = was < before.length ? before[was].sourceHash : 0;
				if (at < now.length && was < before.length && hash == old) {
					// The same text, in other files than before: its snapshot names them.
					if (!sameStrings(now[at].paths, before[was].paths)) {
						place(hash);
						var home = snapshotHomes.get(hash);
						if (home != null)
							marks[home] = true;
					}
					at++;
					was++;
				} else if (was >= before.length || (at < now.length && hash < old)) {
					place(hash);
					at++;
				} else {
					var home = snapshotHomes.get(old);
					if (home != null)
						marks[home] = true;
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
		}
		// A fresh write has no section that owns nothing and carries no snapshot.
		for (id in 0...marks.length)
			if (marks[id] && ownedFunctions[id].length == 0 && ownedTypes[id].length == 0
				&& ownedGlobals[id].length == 0) {
				var carries = false;
				for (home in snapshotHomes)
					if (home == id)
						carries = true;
				if (!carries)
					return null;
			}
		return marks;
	}

	/**
	 * The homes of this module's functions, those of `last` with `homeOf` the position of each it did not have, marking the sections
	 * that own other functions than there, or the same in another order.
	 */
	function continueFunctions(last:HlSectionLayout, marks:Array<Bool>, homeOf:(Int) -> Int):Void {
		var indices = relocations.functionIndices,
			homes:Array<Int> = [],
			owned:Array<Array<Int>> = [for (_ in paths) []];
		for (position in 0...indices.length) {
			var index = indices[position],
				was = index < last.functionPositions.length ? last.functionPositions[index] : -1,
				home = was >= 0 ? last.functionHomes[was] : homeOf(position);
			homes.push(home);
			owned[home].push(position);
		}
		for (id in 0...owned.length) {
			var now = owned[id], before = last.ownedFunctions[id], same = now.length == before.length, at = 0;
			while (same && at < now.length) {
				same = indices[now[at]] == last.functionIndices[before[at]];
				at++;
			}
			if (!same)
				marks[id] = true;
		}
		functionHomes = homes;
		ownedFunctions = owned;
	}

	static function sameSnapshots(left:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>,
			right:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Bool {
		if (left == right)
			return true;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].sourceHash != right[index].sourceHash
				|| !sameStrings(left[index].paths, right[index].paths))
				return false;
		return true;
	}

	// ---- keys

	function functionKey(position:Int):String
		return code.functionNames[position];

	/** The type of the function at `position`, in this build's tables. */
	inline function functionType(position:Int):Int
		return relocations.functionTypes[position];

	/** The lifetime group of the type at `index`, or null. */
	function groupOf(index:Int):Null<String>
		return index < typeGroups.length ? typeGroups[index] : null;

	/** Each shared definition naming a lifetime group, by its index and group: empty when none does. */
	function sharedGroupsOf():String {
		var buffer:Null<StringBuilder> = null;
		for (index in 0...typeGroups.length) {
			var group = typeGroups[index];
			if (group != null && typeHomes[index] == SHARED_DEFINITION) {
				if (buffer == null)
					buffer = new StringBuilder();
				buffer.append('$index:$group;');
			}
		}
		return buffer == null ? "" : buffer.toString();
	}

	function typeKey(index:Int):String
		return switch code.types[index] {
			case Object(name, _, _, _, _, _, _, _) | Structure(name, _, _, _, _, _) | Enum(name, _, _) | Virtual(name,
				_):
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
		return (global < code.globalNames.length && code.globalNames[global] != null) || valueOfGlobal[global] >= 0;

	static function kindOf(type:HlTypeDef):Int
		return switch type {
			case Simple(kind) | Flavored(kind, _) | Parameterized(kind, _): kind;
			case Abstract(_): HlType.Abstract;
			case Function(_, _): HlType.Fun;
			case Method(_, _): HlType.Method;
			case Object(_, _, _, _, _, _, _, _): HlType.Obj;
			case Structure(_, _, _, _, _, _): HlType.Struct;
			case Virtual(_, _): HlType.Virtual;
			case Enum(_, _, _): HlType.Enum;
			case EnumTag(_, _): HlType.EnumTag;
		};

	// ---- encoding

	function encode(cache:HlSectionCache, modules:Map<String, Int>, declarations:DeclarationOwners,
			checkReuse:Bool, memoize:Bool,
			?manifestPlan:compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan,
			?manifestDigests:compiler.backend.hl.persistence.HlSectionManifest.HlManifestDigests):HlSectionOutput {
		if (manifestPlan != null && manifestPlan.dirtyCount == 0)
			return encodeZeroDirtyManifest(cache, manifestPlan.manifest, memoize);
		var last = manifestPlan != null ? null : cache.layout,
			sameHomes = manifestPlan != null ? cache.moved != null : keepsHomes(cache, modules);
		if (last != null && !continues(last, sameHomes))
			last = null;
		if (manifestPlan != null)
			HlValidator.validate(code, cache.validation, checkReuse, {
				types: 0,
				globals: 0,
				changed: manifestPlan.dirtyPositions,
				redefined: []
			}, manifestPlan.manifest.allTextHashes, true);
		else
			HlValidator.validate(code, cache.validation, checkReuse, last == null ? null : {
				types: last.types,
				globals: last.globals,
				changed: relocations.changed,
				redefined: relocations.redefined
			});
		var marks = manifestPlan != null ? null : (last == null ? null : continueHomes(last, cache, modules,
			declarations));
		if (manifestPlan != null)
			assignHomesFromManifest(manifestPlan.manifest, cache, modules, declarations);
		else if (marks == null)
			assignHomes(cache, modules, declarations);
		for (type in relocations.redefined)
			if (typeHomes[type] == SHARED_DEFINITION)
				sharedRedefined = true;
		sharedGroups = sharedGroupsOf();
		// Most sections carry no snapshot, and share one empty list.
		var none:Array<compiler.backend.hl.HlCode.HlSourceSnapshot> = [],
			snapshots = [for (_ in paths) none];
		for (snapshot in code.sourceTexts) {
			var home = snapshotHomes.get(snapshot.sourceHash);
			if (home != null) {
				if (snapshots[home] == none)
					snapshots[home] = [];
				snapshots[home].push(snapshot);
			}
		}
		// Only a session's build of numbered tables is laid out for the next write to continue.
		var laidOut = manifestPlan == null && memoize && relocations.serial != 0,
			entries = new SymbolMap<HlSectionEntry>(),
			written:Array<HlSectionEntry> = [],
			encoded = 0,
			changed = 0,
			relinked = true;
		if (marks != null && last != null) {
			var indices = last.functionIndices, natives = last.natives;
			relinked = !sameInts(relocations.functionIndices, indices) || !sameNatives(code.natives, natives);
		}
		var keptBySection:Array<Null<HlSectionEntry>> = [],
			heldBySection:Array<Bool> = [],
			results:Array<Null<EncodedSectionResult>> = [],
			pending:Array<Int> = [];
		keptBySection.resize(paths.length);
		heldBySection.resize(paths.length);
		results.resize(paths.length);
		for (id in 0...paths.length) {
			var kept = marks != null && last != null ? last.sections[id] : cache.kept(paths[id]),
				held = manifestPlan != null ? !manifestPlan.dirtySections[id] : (marks != null && !marks[id]);
			keptBySection[id] = kept;
			heldBySection[id] = held;
			// A section no change marks is held as it is; one marked, or any when nothing says what changed, is checked.
			if (kept == null || !held || (manifestPlan == null && checkReuse))
				pending.push(id);
		}
		// The encoders' scratch is dropped once every section is written: a parked worker's stack may still name its encoder.
		var encoders:Array<HlSectionEncoder> = [], encodersLock = new std.thread.Mutex();
		function newEncoder():HlSectionEncoder {
			var made = new HlSectionEncoder(this, pending.length > 1);
			encodersLock.acquire();
			encoders.push(made);
			encodersLock.release();
			return made;
		}
		var pendingWeight = 0;
		if (pending.length > 1 && pending.length <= 4)
			for (id in pending)
				pendingWeight += ownedFunctions[id].length + ownedTypes[id].length;
		if (pending.length == 1 || (pending.length > 1 && pending.length <= 4 && pendingWeight <= 512)) {
			var sharedScratch = memoize ? cache.takeEncoderScratch(code.ints.length, code.floats.length,
				code.strings.length, code.types.length, code.globals.length, functionPositions.length) : null;
			var encoder = new HlSectionEncoder(this, pending.length > 1, sharedScratch);
			encoders.push(encoder);
			for (id in pending)
				results[id] = encoder.encodeSection(id, keptBySection[id], heldBySection[id], sameHomes,
					snapshots[id], checkReuse, memoize, laidOut);
		} else if (pending.length > 1) {
			var threads = sectionThreads();
			if (threads <= 1) {
				var encoder = newEncoder();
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
				Parallel.forEachWith(pending.length, threads, newEncoder, (index, encoder) -> {
					var id = pending[index];
					pendingResults[index] = encoder.encodeSection(id, keptBySection[id], heldBySection[id], sameHomes,
						snapshots[id], checkReuse, memoize, laidOut);
				}, 1);
				for (index in 0...pending.length)
					results[pending[index]] = pendingResults[index];
			}
		}
		for (made in encoders)
			made.releaseScratch();
		// A held section already has its entry. Merge only the pending results
		// into the indexed table, without allocating a result per unchanged section.
		for (id in pending) {
			var result = results[id];
			if (result == null)
				throw new InternalError('HashLink sections: missing encoded result for ${paths[id]}');
			if (result.encoded)
				encoded++;
			if (result.changed)
				changed++;
			if (result.relinked)
				relinked = true;
			keptBySection[id] = result.entry;
		}
		for (id in 0...paths.length) {
			var section = keptBySection[id];
			if (section == null)
				throw new InternalError('Missing HashLink section at $id');
			if (memoize && !laidOut)
				entries.set(SymbolTable.intern(paths[id]), section);
			written.push(section);
		}
		var linked = manifestPlan != null ? linkManifest(manifestPlan.manifest, manifestPlan.dirtySections,
			written) : (!relinked && last != null ? last.linked : link(written));
		var entry = functionPositions[code.entryPoint];
		if (entry < 0)
			throw new InternalError("The entry of a module of sections is a native");
		var head = new HlWriter();
		head.output.writeUtf8("HLB");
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
		var prefix = head.bytes(), module = new SegmentedBytes();
		module.addShared(prefix);
		for (section in written)
			module.addShared(section.bytes);
		var layout = laidOut ? new HlSectionLayout(relocations.serial, relocations.functionIndices,
			relocations.functionTypes, paths, sectionIds,
			functionHomes, typeHomes, globalHomes, code.types.length, code.globals.length, code.natives,
			code.constants.length, functionPositions, nativePositions, constantOfGlobal, valueOfGlobal,
			ownedFunctions, ownedTypes, ownedGlobals, snapshotHomes, code.sourceTexts, modules, written,
			linked, typeGroups, hasDebug) : null;
		var nextManifest:Null<compiler.backend.hl.persistence.HlSectionManifest> = null;
		if (memoize) {
			if (manifestPlan != null) {
				var prev = manifestPlan.manifest,
					nextSections = prev.sections.copy();
				for (id in 0...paths.length)
					if (manifestPlan.dirtySections[id]) {
						var collected = written[id].collected;
						nextSections[id] = {
							path: paths[id],
							ownedFunctions: ownedFunctions[id],
							nativeOrder: collected == null ? noFilePaths : collected.nativeOrder,
							filePaths: filePathsOf(ownedFunctions[id]),
							textHashes: snapshots[id].length == 0
								? noFiles : [for (s in snapshots[id]) s.sourceHash],
							lazyGlobals: collected == null ? noFilePaths : collected.lazyGlobals
						};
					}
				nextManifest = new compiler.backend.hl.persistence.HlSectionManifest(format(), hasDebug, spans,
					manifestPlan.digests.declarationsDigest, manifestPlan.digests.homesDigest,
					manifestPlan.digests.functionLayoutDigest, functionHomes[entry], functionKey(entry),
					manifestPlan.digests.sources, prev.functionHomes, nextSections, modules);
			} else if (manifestDigests != null) {
				var manifestSections:Array<compiler.backend.hl.persistence.HlSectionManifest.HlManifestSection> =
					[for (id in 0...paths.length) {
						var collected = written[id].collected;
						{
							path: paths[id],
							ownedFunctions: ownedFunctions[id],
							nativeOrder: collected == null ? noFilePaths : collected.nativeOrder,
							filePaths: filePathsOf(ownedFunctions[id]),
							textHashes: snapshots[id].length == 0
								? noFiles : [for (s in snapshots[id]) s.sourceHash],
							lazyGlobals: collected == null ? noFilePaths : collected.lazyGlobals
						};
					}];
				nextManifest = new compiler.backend.hl.persistence.HlSectionManifest(format(), hasDebug, spans,
					manifestDigests.declarationsDigest, manifestDigests.homesDigest,
					manifestDigests.functionLayoutDigest, functionHomes[entry], functionKey(entry),
					manifestDigests.sources, functionHomes, manifestSections, modules);
			}
		}
		return {
			bytes: module,
			buildId: std.crypto.Sha256.digest(prefix).toHex(),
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
			changed: changed,
			manifest: nextManifest
		};
	}

	/** Zero-dirty-section fast path: reuses all stored section bytes and manifest metadata without validation or encoding. */
	function encodeZeroDirtyManifest(cache:HlSectionCache, manifest:compiler.backend.hl.persistence.HlSectionManifest,
			memoize:Bool):HlSectionOutput {
		paths = [for (sec in manifest.sections) sec.path];
		ownedFunctions = [for (sec in manifest.sections) sec.ownedFunctions];
		var written:Array<HlSectionEntry> = [], entries = new SymbolMap<HlSectionEntry>();
		for (id in 0...paths.length) {
			var kept = cache.kept(paths[id]);
			if (kept == null)
				throw new InternalError('HashLink sections: missing stored section ${paths[id]}');
			written.push(kept);
			if (memoize)
				entries.set(SymbolTable.intern(paths[id]), kept);
		}
		var linked = linkManifest(manifest, null, null);
		var head = new HlWriter();
		head.output.writeUtf8("HLB");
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
		head.writeSizedString(paths[manifest.entrySection]);
		head.writeSizedString(manifest.entryFunction);
		var prefix = head.bytes(), module = new SegmentedBytes();
		module.addShared(prefix);
		for (section in written)
			module.addShared(section.bytes);
		return {
			bytes: module,
			buildId: std.crypto.Sha256.digest(prefix).toHex(),
			linkedIndices: linked,
			relinked: true,
			cache: cache.next(entries, null),
			written: [for (id in 0...paths.length) {
				path: paths[id],
				bytes: written[id].bytes,
				digest: written[id].digest
			}],
			sections: paths.length,
			encoded: 0,
			changed: 0,
			manifest: manifest
		};
	}

	/** Populates section homes from a matched `HlSectionManifest`, placing only types, globals, and snapshots. */
	function assignHomesFromManifest(manifest:compiler.backend.hl.persistence.HlSectionManifest, cache:HlSectionCache,
			modules:Map<String, Int>, declarations:DeclarationOwners):Void {
		paths = [for (sec in manifest.sections) sec.path];
		sectionIds = new SymbolMap<Int>();
		for (id in 0...paths.length)
			sectionIds.set(SymbolTable.intern(paths[id]), id);
		ownedFunctions = [for (sec in manifest.sections) sec.ownedFunctions];
		functionHomes = manifest.functionHomes;
		function section(module:String):Int {
			var id = sectionIds.get(SymbolTable.intern(module));
			if (id == null)
				throw new InternalError('HashLink sections: manifest missing section $module');
			return id;
		}
		typeHomes = [];
		globalHomes = [];
		placeTypes(0, section, cache, modules, declarations);
		placeGlobals(0, 0, section, cache, modules, declarations);
		snapshotHomes = [];
		if (hasDebug) {
			var byHash = modulesByHash(modules);
			for (snapshot in code.sourceTexts)
				snapshotHomes.set(snapshot.sourceHash,
					snapshotSection(byHash.get(snapshot.sourceHash), section, cache, modules, declarations));
		}
		listOwned();
	}

	/** Links function and native indices using manifest `nativeOrder` for clean sections and `written` for dirty ones. */
	function linkManifest(manifest:compiler.backend.hl.persistence.HlSectionManifest, dirtySections:Null<Array<Bool>>,
			written:Null<Array<HlSectionEntry>>):Array<Int> {
		var linked = [for (_ in 0...functionPositions.length) -1], natives = new SymbolMap<Int>(), count = 0, next = 0;
		for (id in 0...manifest.sections.length) {
			for (position in ownedFunctions[id])
				linked[relocations.functionIndices[position]] = next++;
			var nativeOrder:Null<Array<String>> = if (dirtySections != null && dirtySections[id] && written != null) {
				var collected = written[id].collected;
				collected == null ? null : collected.nativeOrder;
			} else {
				manifest.sections[id].nativeOrder;
			};
			if (nativeOrder != null)
				for (key in nativeOrder) {
					var keyId = SymbolTable.intern(key);
					if (!natives.exists(keyId))
						natives.set(keyId, count++);
				}
		}
		for (native in code.natives) {
			var slot = natives.get(SymbolTable.intern(code.strings[native.library] + "\n" + code.strings[native.name]));
			if (slot != null)
				linked[native.functionIndex] = next + slot;
		}
		return linked;
	}

	/** The distinct source file paths placed by the functions at `owned` (`HashLinkBackendSession.placedFiles`). */
	function filePathsOf(owned:Array<Int>):Array<String> {
		if (!hasDebug)
			return noFilePaths;
		var result:Array<String> = [],
			seen:Null<SymbolMap<Bool>> = null,
			last:Null<String> = null,
			sources = code.sources;
		for (position in owned)
			for (anchor in code.functions[position].anchors()) {
				var path = sources.path(anchor);
				if (path == last)
					continue;
				last = path;
				if (seen != null) {
					var pathId = SymbolTable.intern(path);
					if (!seen.exists(pathId)) {
						seen.set(pathId, true);
						result.push(path);
					}
				} else if (result.indexOf(path) < 0) {
					result.push(path);
					if (result.length >= 8) {
						var set = new SymbolMap<Bool>();
						for (p in result)
							set.set(SymbolTable.intern(p), true);
						seen = set;
					}
				}
			}
		return result;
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
		var linked = [for (_ in 0...functionPositions.length) -1], natives = new SymbolMap<Int>(), count = 0, next = 0;
		for (id in 0...written.length) {
			for (position in ownedFunctions[id])
				linked[relocations.functionIndices[position]] = next++;
			var collected = written[id].collected;
			if (collected != null)
				for (key in collected.nativeOrder) {
					var keyId = SymbolTable.intern(key);
					if (!natives.exists(keyId))
						natives.set(keyId, count++);
				}
		}
		for (native in code.natives) {
			var slot = natives.get(SymbolTable.intern(code.strings[native.library] + "\n" + code.strings[native.name]));
			if (slot != null)
				linked[native.functionIndex] = next + slot;
		}
		return linked;
	}

	/** The content hashes of the files the lines of the functions at `owned` are in (`HlSectionEntry.files`). */
	function filesOf(owned:Array<Int>):Array<Int> {
		if (!hasDebug)
			return noFiles;
		var files:Array<Int> = [], seen:Null<Map<Int, Bool>> = null, last = 0, sources = code.sources;
		for (position in owned)
			for (anchor in code.functions[position].anchors()) {
				var hash = sources.fileHash(anchor);
				if (hash == 0 || hash == last)
					continue;
				last = hash;
				if (seen != null) {
					if (!seen.exists(hash)) {
						seen.set(hash, true);
						files.push(hash);
					}
				} else if (files.indexOf(hash) < 0) {
					files.push(hash);
					if (files.length >= 8) {
						var set:Map<Int, Bool> = [];
						for (h in files)
							set.set(h, true);
						seen = set;
					}
				}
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

/**
 * What the sections of the last build were made from, for the next build to keep each section whose encoding would read the
 * same (`HlSectionWriter`). A section is one result, its bytes, kept while its reads (`HlSectionReads`) read the same and made
 * again otherwise, and kept as the same bytes when they come out equal: the query engine's `ModuleSection` query
 * (docs/design/QUERY_ENGINE.md, slice 7), whose reads are these. A build reads one and makes the next (`next`), so a failed
 * build leaves it as it was.
 */
@:allow(compiler.backend.hl)
class HlSectionCache {
	/** The sections, by path symbol id, of a write that laid out none (`layout`), as a live build's. */
	final entries:SymbolMap<HlSectionEntry>;

	/** The marks of the snapshots validated (`HlValidator`), which hold while they are the same objects. */
	final validation:HlValidationMarks;

	/** What the sections were encoded with besides their content (`HlSectionWriter.format`). */
	final format:String;

	/**
	 * The home module of each name (`HlSectionWriter.declaringModule`), while the declarations are the ones of `declared` at its
	 * revision `declaredRevision` and the modules those of `declaredModules`. A home is a function of the name and those alone,
	 * so the memo is shared by the builds that have them.
	 */
	final homes:SymbolMap<String>;

	final declared:DeclarationLineage;
	final declaredRevision:Int;
	final declaredModules:SymbolMap<Bool>;
	final moduleCount:Int;

	/**
	 * The names whose home is another than in the last build, of those it asked: its declarations or modules were others. Null when
	 * this follows no build, or one with declarations too different to tell.
	 */
	var moved:Null<Map<String, Bool>> = null;

	/** The last file order of the sections (`orderOf`), with the set of them. */
	var order:Array<String> = [];

	var ordered = new SymbolMap<Bool>();

	/**
	 * Where the last write put everything, with its sections: a write of a module that extends its tables continues it
	 * (`HlSectionWriter.continues`). Null for none, or for a write whose module says nothing of what changed, which keeps `entries`.
	 */
	var layout:Null<HlSectionLayout> = null;

	/** Reusable dense scratch arrays for single-section warm encodes (`pending.length == 1`). */
	var encoderScratch:Null<HlSectionEncoderScratch> = null;

	function takeEncoderScratch(ints:Int, floats:Int, strings:Int, types:Int, globals:Int,
			functions:Int):HlSectionEncoderScratch {
		var s = encoderScratch;
		if (s == null) {
			s = new HlSectionEncoderScratch();
			encoderScratch = s;
		}
		s.ensure(ints, floats, strings, types, globals, functions);
		return s;
	}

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
			entries:SymbolMap<HlSectionEntry> = (previous != null
				&& alike) ? previous.entries : new SymbolMap<HlSectionEntry>(),
			layout = previous != null && alike ? previous.layout : null,
			validation = previous == null ? new HlValidationMarks() : previous.validation;
		var changed = previous == null ? null : previous.changedNames(modules, declarations);
		if (previous != null && changed != null && changed.length == 0) {
			var result = new HlSectionCache(entries, validation, format, previous.homes, previous.declared,
				previous.declaredRevision, previous.declaredModules, previous.moduleCount);
			result.order = previous.order;
			result.ordered = previous.ordered;
			result.moved = [];
			result.layout = layout;
			result.encoderScratch = previous.encoderScratch;
			return result;
		}
		var declaredModules = new SymbolMap<Bool>(), moduleCount = 0;
		for (module in modules.keys()) {
			declaredModules.set(SymbolTable.intern(module), true);
			moduleCount++;
		}
		var result = new HlSectionCache(entries, validation, format, new SymbolMap<String>(), declarations.lineage,
			declarations.revision(), declaredModules, moduleCount);
		if (previous != null && changed != null && changed.length <= FEW_CHANGES)
			result.keepHomes(previous, changed, declarations, modules);
		result.layout = layout;
		result.encoderScratch = previous == null ? null : previous.encoderScratch;
		return result;
	}

	/** Past this many changed names, working the homes out again is as quick as looking for the names that mention one. */
	static inline final FEW_CHANGES = 8;

	/** Takes the homes `previous` knew but for those another declaration or module of `changed` decides, which are `moved`. */
	function keepHomes(previous:HlSectionCache, changed:Array<String>, declarations:DeclarationOwners,
			modules:Map<String, Int>):Void {
		var others:Map<String, Bool> = [];
		for (id => home in previous.homes) {
			var name = id.name(), mentions = false;
			for (declared in changed)
				if (name.contains(declared))
					mentions = true;
			if (mentions && HlSectionWriter.homeOf(name, declarations, modules) != home)
				others.set(name, true);
			else
				homes.set(id, home);
		}
		order = previous.order;
		ordered = previous.ordered;
		moved = others;
	}

	/** Whether this cache holds a stored or in-memory section entry for `path`. */
	public function hasKept(path:String):Bool
		return kept(path) != null;

	/** The section at `path` the last write wrote, if it was encoded alike. */
	function kept(path:String):Null<HlSectionEntry> {
		var pathId = SymbolTable.intern(path);
		var last = layout;
		if (last == null)
			return entries.get(pathId);
		var id = last.ids.get(pathId);
		return id == null ? null : last.sections[id];
	}

	/** The declarations and modules that are not as when the homes were worked out, or null when that is not known. */
	function changedNames(modules:Map<String, Int>, declarations:DeclarationOwners):Null<Array<String>> {
		var names = declarations.lineage == declared ? declarations.changedSince(declaredRevision) : null;
		if (names == null)
			return null;
		var count = 0;
		for (module in modules.keys())
			if (declaredModules.exists(SymbolTable.intern(module)))
				count++;
			else
				names.push(module);
		if (count < moduleCount)
			for (id in declaredModules.keys())
				if (!modules.exists(id.name()))
					names.push(id.name());
		return names;
	}

	/** The section `name` belongs to: the module that declares what it is named after, or the shared section. */
	function homeOf(name:String, declarations:DeclarationOwners, modules:Map<String, Int>):String {
		var nameId = SymbolTable.intern(name);
		var known = homes.get(nameId);
		if (known != null)
			return known;
		var resolved = HlSectionWriter.homeOf(name, declarations, modules);
		homes.set(nameId, resolved);
		return resolved;
	}

	/** The sections `named` in file order: modules in path order (`StaticInitializationOrder.compareModules`), shared last. */
	function orderOf(named:Array<String>):Array<String> {
		var same = named.length == order.length;
		if (same)
			for (name in named)
				if (!ordered.exists(SymbolTable.intern(name))) {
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
		var nextOrdered = new SymbolMap<Bool>();
		for (name in modules)
			nextOrdered.set(SymbolTable.intern(name), true);
		ordered = nextOrdered;
		return order;
	}

	/** The cache after this one, with the sections of the build just written and where it put everything. */
	function next(written:SymbolMap<HlSectionEntry>, layout:Null<HlSectionLayout>):HlSectionCache {
		var result = new HlSectionCache(written, validation, format, homes, declared, declaredRevision, declaredModules,
			moduleCount);
		result.order = order;
		result.ordered = ordered;
		result.layout = layout;
		result.encoderScratch = encoderScratch;
		return result;
	}

	/** Creates a section cache from persisted query-store sections for a restarted plain build. */
	public static function fromStored(format:String, stored:Map<String, HlStoredSection>):HlSectionCache {
		var entries = new SymbolMap<HlSectionEntry>();
		for (path => section in stored)
			entries.set(SymbolTable.intern(path), HlSectionEntry.fromStored(section));
		return new HlSectionCache(entries, new HlValidationMarks(), format, new SymbolMap<String>(),
			new DeclarationLineage(), -1, new SymbolMap<Bool>(), 0);
	}

	/** The paths of the sections of the write this cache laid out, in file order, or null for one that laid out none. */
	public function writtenPaths():Null<Array<String>> {
		var last = layout;
		return last == null ? null : last.paths;
	}

	/** The sections at `writtenPaths`, to read. */
	public function writtenSections():Array<HlSectionEntry> {
		var last = layout;
		return last == null ? [] : last.sections;
	}

	/** What the sections were encoded with besides their content. */
	public function writtenFormat():String
		return format;

	/** Exports the sections of this cache in process-independent form for persistence in the query store. */
	public function exportStored():{format:String, sections:Map<String, HlStoredSection>} {
		var result:Map<String, HlStoredSection> = [];
		var last = layout;
		if (last != null) {
			for (id in 0...last.paths.length) {
				var entry = last.sections[id], fp = entry.fingerprint;
				if (fp != null) {
					var nonNullFp:HlSectionFingerprint = fp;
					var path = last.paths[id];
					result.set(path, {
						path: path,
						fingerprint: nonNullFp,
						bytes: entry.bytes,
						digestLow: entry.digestLow,
						digestHigh: entry.digestHigh,
						digest: entry.digest
					});
				}
			}
		} else {
			for (pathId => entry in entries) {
				var fp = entry.fingerprint;
				if (fp != null) {
					var nonNullFp:HlSectionFingerprint = fp;
					var path = pathId.name();
					result.set(path, {
						path: path,
						fingerprint: nonNullFp,
						bytes: entry.bytes,
						digestLow: entry.digestLow,
						digestHigh: entry.digestHigh,
						digest: entry.digest
					});
				}
			}
		}
		return {format: format, sections: result};
	}
}

/**
 * One section as written: its bytes and digest, with what its encoding read (`HlSectionWriter.readOwn`, `readNamed`) and the
 * hashes of the files its functions' lines are in.
 */
@:allow(compiler.backend.hl)
class HlSectionEntry {
	public final ownedFunctions:Null<Array<HlFunction>>;
	public final ownFingerprint:Null<HlSectionFingerprint>;
	public final fingerprint:Null<HlSectionFingerprint>;
	public final collected:Null<HlCollected>;

	/** Whether the section imports a function of `indices`; one that does not know what it imports may. */
	public function importsAny(indices:Map<Int, Bool>):Bool {
		var known = collected;
		if (known == null)
			return true;
		for (index in known.imports)
			if (indices.exists(index))
				return true;
		return false;
	}

	/** The content hashes of the files the lines of the section's functions are in: a change to one may move them. */
	public final files:Array<Int>;

	public final bytes:Bytes;

	/** The section's reuse key: two 32-bit FNV-1a hashes of its bytes, with different bases. */
	public final digestLow:Int;

	public final digestHigh:Int;

	/** The digest as 16 hexadecimal digits. */
	public final digest:String;

	function new(ownedFunctions:Null<Array<HlFunction>>, ownFingerprint:Null<HlSectionFingerprint>,
			fingerprint:Null<HlSectionFingerprint>, collected:Null<HlCollected>, files:Array<Int>, bytes:Bytes,
			digestLow:Int, digestHigh:Int, digest:String) {
		this.ownedFunctions = ownedFunctions;
		this.ownFingerprint = ownFingerprint;
		this.fingerprint = fingerprint;
		this.collected = collected;
		this.files = files;
		this.bytes = bytes;
		this.digestLow = digestLow;
		this.digestHigh = digestHigh;
		this.digest = digest;
	}

	/** A persisted entry loaded from the query store: matched by `fingerprint`, no in-memory reads or dense-table indices. */
	public static function fromStored(stored:HlStoredSection):HlSectionEntry
		return new HlSectionEntry(null, null, stored.fingerprint, null, [], stored.bytes, stored.digestLow,
			stored.digestHigh, stored.digest);

	/** The entry of `bytes`, with the digest of `same` when it holds the same bytes. */
	public static function of(ownedFunctions:Null<Array<HlFunction>>, ownFingerprint:Null<HlSectionFingerprint>,
			fingerprint:Null<HlSectionFingerprint>, collected:HlCollected, files:Array<Int>, bytes:Bytes,
			same:Null<HlSectionEntry>):HlSectionEntry {
		if (same != null)
			return new HlSectionEntry(ownedFunctions, ownFingerprint, fingerprint, collected, files, same.bytes,
				same.digestLow, same.digestHigh, same.digest);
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
		return new HlSectionEntry(ownedFunctions, ownFingerprint, fingerprint, collected, files, bytes, low, high,
			Format.hex(high, 8).toUpperCase() + Format.hex(low, 8).toUpperCase());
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
		return new HlSectionEntry(ownedFunctions, ownFingerprint, fingerprint, collected, files, bytes, digestLow,
			digestHigh, digest);
	}
}
