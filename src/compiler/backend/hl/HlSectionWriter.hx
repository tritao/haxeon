package compiler.backend.hl;

import std.text.StringBuilder;
import std.compression.Lz4Block;
import compiler.core.InternalError;
import compiler.core.Parallel;
import compiler.core.SourceAnchor;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.backend.hl.HlCode.HlNative;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlWriter.HlSectionIndices;
import compiler.backend.hl.incremental.HlRelocations;
import compiler.backend.hl.incremental.HlRequestKeys;
import compiler.backend.hl.incremental.HlSymbolRequest.HlRemap;
import compiler.backend.hl.incremental.HlSymbolTable;
import compiler.ir.pipeline.StaticInitializationOrder;
import compiler.core.WideDigest;
import compiler.semantic.DeclarationOwners;
import compiler.semantic.DeclarationOwners.DeclarationLineage;
import std.bytes.Bytes;
import std.bytes.SegmentedBytes;
import std.text.Format;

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
		var encoders:Array<SectionEncoder> = [], encodersLock = new std.thread.Mutex();
		function newEncoder():SectionEncoder {
			var made = new SectionEncoder(this, pending.length > 1);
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
			var encoder = new SectionEncoder(this, pending.length > 1, sharedScratch);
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

	/** The scratch of an encoder that has encoded nothing compressed, or has released it: empty, so never written. */
	static final NO_SCRATCH = Bytes.alloc(0);

	final writer:HlSectionWriter;
	final code:HlCode;
	final relocations:HlRelocations;

	/**
	 * What a section is written in, each grown to the largest section this encoder writes and then used again: its payload, the
	 * heads that go into it once they are complete, and the header before a compressed one.
	 */
	final bodyWriter = new HlWriter();

	final headsWriter = new HlWriter();
	final sectionWriter = new HlWriter();

	/**
	 * The writer of a section's debug payloads (`writeDebugSections`), each written here first because its length goes before it,
	 * and the lists a section's payloads are written from: kept for every section, so that their buffers are grown once.
	 */
	final debugWriter = new HlWriter();

	final spanGroups:Array<compiler.backend.hl.HlWriter.HlOpcodeSourceSpanGroup> = [];
	final lifetimeGroups:Array<compiler.backend.hl.HlCode.HlTypeLifetimes> = [];

	/**
	 * A compressed section's LZ4 block while it is encoded (`sectionBytes`), grown to the largest section this encoder writes;
	 * the encoder, and with it this, lasts one `HlSectionWriter.encode`.
	 */
	var blockScratch:Bytes = NO_SCRATCH;

	/** Where this build's tables hold what the function being collected names. */
	final remap = new HlRemap();

	/** By index of a function's code, the section's index of what it names: the indices the function is written with. */
	final functionLocal = new HlSectionIndices();

	/** The section being written. */
	var section = 0;
	var globalUseStamp = 0;
	var lazyUses:Array<String> = [];
	final lastGlobalUse:Array<Int>;

	/** By function index of a native: its position in the section's natives. */
	final nativeSlots:Array<Int> = [];

	/**
	 * By anchor id, its index in the section being written (`placeAnchor`), -1 for one it does not name: `forget` takes back the
	 * last section's.
	 */
	final anchorIndices:Array<Int> = [];

	final local:HlSectionIndices;
	final sharedScratch:Null<HlSectionEncoderScratch>;
	final tables = new HlSectionTables();

	/** By index of a string, whether it was checked for a string table: an encoder of several sections checks each once. */
	final checkedStrings:Null<Array<Bool>>;

	/** Reusable 128-bit digester and zero-allocation reader for section fingerprints (`StoredHlSections`). */
	final sectionDigest = new WideDigest();
	final ownDigest = new WideDigest();

	final digestReads = new HlSectionReads();

	public function new(writer:HlSectionWriter, severalSections:Bool, ?reused:HlSectionEncoderScratch) {
		checkedStrings = severalSections ? [] : null;
		this.writer = writer;
		code = writer.code;
		relocations = writer.relocations;
		sharedScratch = reused;
		if (reused != null) {
			local = reused.local;
			lastGlobalUse = reused.lastGlobalUse;
		} else {
			local = new HlSectionIndices();
			lastGlobalUse = [for (_ in 0...code.globals.length) -1];
			HlSectionWriter.fill(local.ints, code.ints.length);
			HlSectionWriter.fill(local.floats, code.floats.length);
			HlSectionWriter.fill(local.strings, code.strings.length);
			HlSectionWriter.fill(local.types, code.types.length);
			HlSectionWriter.fill(local.globals, code.globals.length);
			HlSectionWriter.fill(local.functions, writer.functionPositions.length);
		}
	}

	public function encodeSection(id:Int, kept:Null<HlSectionEntry>, held:Bool, sameHomes:Bool,
			snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>, checkReuse:Bool, memoize:Bool,
			laidOut:Bool):EncodedSectionResult {
		var owned = writer.ownedFunctions[id],
			ownedTypes = writer.ownedTypes[id],
			ownedGlobals = writer.ownedGlobals[id];
		if (kept != null && (held || unchanged(kept, sameHomes, owned, ownedTypes, ownedGlobals, snapshots))) {
			var known:HlSectionEntry = kept;
			var entry = held || !laidOut ? known : known.placed(writer.filesOf(owned));
			if (checkReuse) {
				if (held && kept.ownFingerprint != null
					&& !unchanged(kept, sameHomes, owned, ownedTypes, ownedGlobals, snapshots, true))
					throw new InternalError('--check-reuse: section ${writer.paths[id]} was held, but what its encoding reads changed');
				collect(id, owned, ownedGlobals, ownedTypes);
				settleIndices();
				var keptFp = kept.fingerprint;
				if (held && kept.ownFingerprint == null
					&& (keptFp == null || !sameFingerprint(computeFingerprints(owned, snapshots).full, keptFp)))
					throw new InternalError('--check-reuse: section ${writer.paths[id]} was held, but what its encoding reads changed');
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
		// Collecting, digesting and encoding each read every function of the section, so a packed one (`HlFunction.pack`) is decoded
		// once. They are this section's alone: no other encoder touches them.
		for (position in owned)
			code.functions[position].unpack();
		collect(id, owned, ownedGlobals, ownedTypes);
		settleIndices();
		var ownedFns:Null<Array<HlFunction>> = null,
			ownFingerprint:Null<HlSectionFingerprint> = null,
			fingerprint:Null<HlSectionFingerprint> = null,
			bytes:Null<Bytes> = null;
		var matchedKept = false;
		if (memoize && kept != null && kept.fingerprint != null) {
			var computed = computeFingerprints(owned, snapshots);
			ownFingerprint = computed.own;
			fingerprint = computed.full;
			if (sameFingerprint(computed.full, kept.fingerprint))
				matchedKept = true;
		}
		var wasEncoded = false;
		if (matchedKept && kept != null) {
			var known:HlSectionEntry = kept;
			ownedFns = reuseOwnedFunctions(known.ownedFunctions, owned);
			bytes = known.bytes;
			if (checkReuse && sectionBytes(snapshots).compare(bytes) != 0)
				throw new InternalError('--check-reuse: section ${writer.paths[id]} kept from the last build differs from one encoded afresh');
		} else {
			if (memoize) {
				if (fingerprint == null) {
					var computed = computeFingerprints(owned, snapshots);
					ownFingerprint = computed.own;
					fingerprint = computed.full;
				}
				ownedFns = reuseOwnedFunctions(kept == null ? null : kept.ownedFunctions, owned);
			}
			bytes = sectionBytes(snapshots);
			wasEncoded = true;
		}
		var same = kept != null && (bytes == kept.bytes || bytes.compare(kept.bytes) == 0);
		var keptCollected = kept == null ? null : kept.collected;
		var sameNativeOrder = keptCollected != null
			&& HlSectionWriter.sameStrings(tables.nativeOrder, keptCollected.nativeOrder),
			imports = keptCollected != null && HlSectionWriter.sameInts(tables.functionImports, keptCollected.imports)
				? keptCollected.imports : tables.functionImports.copy(),
			nativeOrder = sameNativeOrder && keptCollected != null ? keptCollected.nativeOrder
				: tables.nativeOrder.copy();
		if (lazyUses.length > 1)
			std.Comparison.sort(lazyUses);
		var lazyGlobals = keptCollected != null && HlSectionWriter.sameStrings(lazyUses, keptCollected.lazyGlobals)
			? keptCollected.lazyGlobals : (lazyUses.length == 0 ? writer.noFilePaths : lazyUses);
		var entry = HlSectionEntry.of(ownedFns, ownFingerprint, fingerprint, {
			chain: relocations.chain,
			ownedTypes: ownedTypes,
			ownedDefinitions: [for (type in ownedTypes) code.types[type]],
			ownedGroups: ownedGroupsOf(ownedTypes),
			sharedGroups: writer.sharedGroups,
			ownedGlobals: ownedGlobals,
			imports: imports,
			importTypes: [for (functionIndex in tables.functionImports)
				writer.functionType(writer.functionPositions[functionIndex])],
			nativeOrder: nativeOrder,
			lazyGlobals: lazyGlobals
		}, laidOut ? writer.filesOf(owned) : writer.noFiles, bytes, same ? kept : null);
		return {
			entry: entry,
			encoded: wasEncoded,
			changed: !same,
			relinked: !sameNativeOrder
		};
	}

	function reuseOwnedFunctions(previous:Null<Array<HlFunction>>, owned:Array<Int>):Array<HlFunction> {
		if (previous != null && previous.length == owned.length) {
			var same = true;
			for (i in 0...owned.length)
				if (previous[i] != code.functions[owned[i]]) {
					same = false;
					break;
				}
			if (same)
				return previous;
		}
		return [for (position in owned) code.functions[position]];
	}

	function computeOwnFingerprint(owned:Array<Int>,
			snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):HlSectionFingerprint {
		ownDigest.reset();
		digestReads.digestOnlyWith(ownDigest);
		readOwn(digestReads, owned, snapshots);
		digestReads.recordWith(null);
		ownDigest.finish();
		return {
			first: ownDigest.first,
			second: ownDigest.second,
			third: ownDigest.third,
			fourth: ownDigest.fourth
		};
	}

	function computeFingerprints(owned:Array<Int>,
			snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):{
				own:HlSectionFingerprint,
				full:HlSectionFingerprint
			} {
		sectionDigest.reset();
		digestReads.digestOnlyWith(sectionDigest);
		readOwn(digestReads, owned, snapshots);
		sectionDigest.copyInto(ownDigest);
		ownDigest.finish();
		readNamed(digestReads);
		digestReads.recordWith(null);
		sectionDigest.finish();
		return {
			own: {
				first: ownDigest.first,
				second: ownDigest.second,
				third: ownDigest.third,
				fourth: ownDigest.fourth
			},
			full: {
				first: sectionDigest.first,
				second: sectionDigest.second,
				third: sectionDigest.third,
				fourth: sectionDigest.fourth
			}
		};
	}

	static inline function sameFingerprint(left:HlSectionFingerprint, right:HlSectionFingerprint):Bool
		return left.first == right.first && left.second == right.second && left.third == right.third
			&& left.fourth == right.fourth;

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
		// Local definitions are already named before collection. Record demand before that early return.
		if (lastGlobalUse[index] != globalUseStamp) {
			lastGlobalUse[index] = globalUseStamp;
			var name = index < code.globalNames.length ? code.globalNames[index] : null;
			if (name != null && compiler.backend.hl.lower.HlLoweringDecisions.lazyGlobalType(name) != null)
				lazyUses.push(name);
		}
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

	function constantFields(type:Int):Array<compiler.backend.hl.HlCode.HlObjectField>
		return switch code.types[type] {
			case Object(_, _, _, fields, _, _, _, _) | Structure(_, _, fields, _, _, _): fields;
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
				keyId = SymbolTable.intern(key),
				known = tables.nativeKeys.get(keyId);
			if (known == null) {
				known = tables.natives.length;
				tables.nativeKeys.set(keyId, known);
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

	/**
	 * Adds to `uses` what `fn`'s code names, in the order the encoding meets it: its type, its registers', its instructions', its
	 * debug names.
	 */
	static function usesOf(fn:HlFunction, uses:Array<Int>):Void {
		uses.push(HlSectionWriter.USE_TYPE);
		uses.push(fn.type);
		for (register in fn.registers) {
			uses.push(HlSectionWriter.USE_TYPE);
			uses.push(register);
		}
		HlBody.forEachTableRef(fn.body, (kind, value) -> {
			uses.push(switch kind {
				case HlBody.REF_INT: HlSectionWriter.USE_INT;
				case HlBody.REF_FLOAT: HlSectionWriter.USE_FLOAT;
				case HlBody.REF_STRING: HlSectionWriter.USE_STRING;
				case HlBody.REF_TYPE: HlSectionWriter.USE_TYPE;
				case HlBody.REF_GLOBAL: HlSectionWriter.USE_GLOBAL;
				default: HlSectionWriter.USE_FUNCTION;
			});
			uses.push(value);
		});
		var packed = fn.packedDebugAssignments, at = 0;
		while (at < packed.length) {
			uses.push(HlSectionWriter.USE_DEBUG_NAME);
			uses.push(packed[at]);
			at += 3;
		}
	}

	/** Computes what the function at `position` names directly; only dirty sections are collected on warm rebuilds. */
	function usesAt(position:Int):Array<Int> {
		var lowered = relocations.lowered, uses = tables.nextFunctionUses();
		usesOf(lowered == null ? code.functions[position] : lowered[position].fn, uses);
		return uses;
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
			case Structure(name, global, fields, methods, bindings, interfaces):
				useObject(name, global, fields, methods, bindings);
				for (type in interfaces)
					useType(type);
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

	function useObject(name:Int, global:Int, fields:Array<compiler.backend.hl.HlCode.HlObjectField>,
			methods:Array<compiler.backend.hl.HlCode.HlObjectMethod>, bindings:Array<Int>):Void {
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
		var reused = sharedScratch;
		if (reused != null)
			globalUseStamp = ++reused.globalUseEpoch;
		else
			globalUseStamp = id;
		lazyUses = [];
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
		// Only a relocated function needs a second set of indices. Otherwise its uses
		// already name the dense tables and the writer can use the section map directly.
		var found = tables.uses;
		for (position in owned) {
			var uses = usesAt(position), at = 0;
			// A function whose requests have the answers its code names needs no remap.
			var moves = relocations.moves[position];
			if (moves)
				relocations.fill(position, remap);
			var start = moves ? found.length : -1;
			tables.useStarts.push(start);
			while (at < uses.length) {
				var kind = uses[at],
					index = moves
						? remap.get(kind == HlSectionWriter.USE_DEBUG_NAME ? HlSectionWriter.USE_STRING : kind,
						uses[at + 1]) : uses[at + 1];
				at += 2;
				if (index < 0)
					throw new InternalError('HashLink sections: ${code.functionNames[position]} names an entry its requests did not ask for');
				if (moves)
					found.push(index);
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
				if (!fn.hasDebugLocations())
					placeAnchor(HlWriter.generatedLocation.anchor);
				// Its anchors in order of first use, as its lines name them.
				for (anchor in fn.anchors())
					placeAnchor(anchor);
				// The debug names last, as the encoding writes them.
				at = 0;
				while (at < uses.length) {
					if (uses[at] == HlSectionWriter.USE_DEBUG_NAME)
						useString(moves ? found[start + (at >> 1)] : uses[at + 1]);
					at += 2;
				}
			}
		}
		var next = 0;
		while (next < tables.definitions.length)
			useDefinition(tables.definitions[next++]);
	}

	/** Adds `anchor` to the section's anchors when new. */
	function placeAnchor(anchor:Int):Void
		if (anchor >= anchorIndices.length || anchorIndices[anchor] < 0) {
			HlSectionWriter.setAt(anchorIndices, anchor, tables.anchors.length);
			tables.anchors.push(anchor);
		}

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
		for (anchor in t.anchors)
			anchorIndices[anchor] = -1;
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
		var t = tables, uses = t.functionUses[index], start = t.useStarts[index], at = 0, target = functionLocal;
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
	 * them and of the sources: the functions, their names, the anchors their lines count from with the places of those the
	 * build's texts do not place, and the texts whose declarations it places. Returns whether they still read the same (always, when recording).
	 */
	function readOwn(reads:HlSectionReads, owned:Array<Int>,
			snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Bool {
		var sources = code.sources;
		reads.int(owned.length);
		for (position in owned) {
			var fn = code.functions[position];
			reads.object(fn, writer.spans);
			reads.string(code.functionNames[position]);
			// Positions count from their anchor, which the section of its file places, or this one for an anchor no text has any more.
			if (writer.hasDebug)
				for (anchor in fn.anchors()) {
					var place = SourceAnchor.at(anchor), current = writer.anchorNamed(anchor);
					reads.string(place.path);
					reads.int(current ? 1 : 0);
					if (current)
						reads.string(place.key);
					else {
						reads.int(sources.line(anchor));
						if (writer.spans) {
							reads.int(sources.offset(anchor));
							reads.int(sources.hash(anchor));
						}
					}
				}
			if (!reads.same)
				return false;
		}
		reads.int(snapshots.length);
		for (snapshot in snapshots) {
			reads.int(snapshot.sourceHash);
			reads.int(snapshot.paths.length);
			for (path in snapshot.paths)
				reads.string(path);
		}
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
			var uses = t.functionUses[index], start = t.useStarts[index], at = 0;
			while (at < uses.length) {
				reads.int(localIndex(uses[at], start < 0 ? uses[at + 1] : t.uses[start + (at >> 1)]));
				at += 2;
			}
			if (!reads.same)
				return false;
		}
		reads.int(t.ints.length);
		reads.int(t.floats.length);
		reads.int(t.strings.length);
		reads.int(t.anchors.length);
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
		if (code.typeLifetimes.length > 0) {
			var typeImports = t.typeImports.length;
			for (entry in code.typeLifetimes) {
				var count = 0;
				for (type in entry.types)
					if (local.types[type] >= typeImports)
						count++;
				if (count > 0) {
					reads.string(entry.group);
					reads.int(count);
					for (type in entry.types) {
						var loc = local.types[type];
						if (loc >= typeImports)
							reads.int(loc);
					}
					if (!reads.same)
						return false;
				}
			}
			reads.int(-1);
		} else
			reads.int(0);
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
	 * functions and snapshots read the same (`readOwn`), and the types it defines name the lifetime groups they named. A function whose indices move is relocated afresh, so it keeps the section
	 * only with `relocatedAlike`: when its lowering says it relocates as it did (`HlRelocations.changed`).
	 */
	function unchanged(kept:HlSectionEntry, sameHomes:Bool, owned:Array<Int>, ownedTypes:Array<Int>,
			ownedGlobals:Array<Int>, snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>,
			relocatedAlike = false):Bool {
		var collected = kept.collected, ownedFns = kept.ownedFunctions, ownFp = kept.ownFingerprint;
		if (collected == null || ownedFns == null || ownFp == null)
			return false;
		if (collected.chain != relocations.chain || writer.sharedRedefined || !sameHomes
			|| ownedFns.length != owned.length
			|| !HlSectionWriter.sameInts(collected.ownedTypes, ownedTypes)
			|| !HlSectionWriter.sameInts(collected.ownedGlobals, ownedGlobals)
			|| collected.sharedGroups != writer.sharedGroups)
			return false;
		var groups = collected.ownedGroups;
		for (index in 0...ownedTypes.length)
			if (writer.groupOf(ownedTypes[index]) != (groups == null ? null : groups[index]))
				return false;
		for (index in 0...owned.length) {
			var position = owned[index];
			if (code.functions[position] != ownedFns[index] || (relocations.moves[position] && !relocatedAlike))
				return false;
		}
		// A build can define a type of its own otherwise (`HlRelocations.redefined`).
		var definitions = collected.ownedDefinitions;
		for (index in 0...ownedTypes.length)
			if (!HlSymbolTable.sameType(code.types[ownedTypes[index]], definitions[index]))
				return false;
		for (index in 0...collected.imports.length) {
			var position = writer.functionPositions[collected.imports[index]];
			if (position < 0 || writer.functionType(position) != collected.importTypes[index])
				return false;
		}
		return sameFingerprint(computeOwnFingerprint(owned, snapshots), ownFp);
	}

	/** The lifetime groups of `ownedTypes`, by position: null when none names one. */
	function ownedGroupsOf(ownedTypes:Array<Int>):Null<Array<Null<String>>> {
		for (type in ownedTypes)
			if (writer.groupOf(type) != null)
				return [for (owned in ownedTypes) writer.groupOf(owned)];
		return null;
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

	function sectionBytes(snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Bytes {
		var t = tables, w = bodyWriter, out = w.output, path = writer.paths[section];
		w.hasDebug = writer.hasDebug;
		w.sources = code.sources;
		w.anchorFiles = anchorIndices;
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
		var places = writeAnchors(heads, snapshots);
		for (count in [
			t.names.length, t.functionImports.length, t.globalImports.length, t.typeImports.length, t.natives.length,
			t.types.length, t.globals.length, t.functions.length, t.ints.length, t.floats.length, t.strings.length, 0,
			t.constants.length, t.anchors.length, places
		])
			w.writeUnsignedIndex(count);
		w.writeStrings(t.names);
		heads.moveInto(w);
		for (index in t.ints)
			out.writeInt32(code.ints[index]);
		for (index in t.floats)
			out.writeDouble(code.floats[index]);
		w.writeStringsAt(code.strings, t.strings, checkedStrings);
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
		for (index in 0...t.functions.length) {
			if (t.useStarts[index] < 0)
				w.local = local;
			else {
				localizeFunction(index);
				w.local = functionLocal;
			}
			w.writeFunction(code.functions[t.functions[index]]);
		}
		w.local = local;
		writeDebugSections(w, snapshots);
		if (path == "")
			throw new InternalError("A module section without a path");
		var compression = writer.compression;
		if (compression == null)
			return out.takeBytes();
		// The payload and its block are this worker's scratch; the section is the one buffer that outlives the encoding.
		var size = out.length, payload = out.rawBytes();
		blockScratch = grownScratch(blockScratch, Lz4Block.maxCompressedSize(size));
		var packed = Lz4Block.compressInto(payload, size, blockScratch, compression), header = sectionWriter;
		header.writeUnsignedIndex(HlSectionWriter.SECTION_CODE);
		header.writeUnsignedIndex(HlSectionWriter.SECTION_CODE_VERSION);
		if (packed > 0) {
			header.writeUnsignedIndex(HlSectionWriter.SECTION_LZ4);
			header.writeUnsignedIndex(size);
		} else
			header.writeUnsignedIndex(0);
		var headerLength = header.output.length,
			body = packed > 0 ? blockScratch : payload,
			bodyLength = packed > 0 ? packed : size,
			encoded = Bytes.alloc(headerLength + bodyLength);
		encoded.blit(0, header.output.rawBytes(), 0, headerLength);
		header.output.reset();
		encoded.blit(headerLength, body, 0, bodyLength);
		out.reset();
		return encoded;
	}

	/**
	 * The anchors the section's positions count from: each by its file and its name in it, which the section of the file places, or
	 * placed here when the build's texts do not. Then the declarations of the `texts` the section places, each counted from the one
	 * before it. Offsets, and the hashes of texts, serve opcode spans alone: without them each hash is 0 and no offset is written.
	 * Returns how many files it places.
	 */
	function writeAnchors(heads:HlWriter, texts:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Int {
		var t = tables, sources = code.sources, spans = writer.spans, files = 0;
		for (anchor in t.anchors) {
			var place = SourceAnchor.at(anchor), current = writer.anchorNamed(anchor);
			heads.writeUnsignedIndex(current ? HlSectionWriter.ANCHOR_NAMED : HlSectionWriter.ANCHOR_PLACED);
			heads.writeUnsignedIndex(t.name(place.path));
			if (current)
				heads.writeUnsignedIndex(t.name(place.key));
			else {
				var hash = spans ? sources.hash(anchor) : 0;
				heads.output.writeInt32(hash);
				heads.writeUnsignedIndex(sources.line(anchor));
				if (hash != 0)
					heads.writeUnsignedIndex(sources.offset(anchor));
			}
		}
		for (text in texts)
			for (path in text.paths) {
				var declarations = sources.declarations(path), line = 1, offset = 0;
				files++;
				heads.writeUnsignedIndex(t.name(path));
				heads.output.writeInt32(spans ? text.sourceHash : 0);
				heads.writeUnsignedIndex(declarations.length);
				for (declaration in declarations) {
					heads.writeUnsignedIndex(t.name(declaration.key));
					heads.writeUnsignedIndex(declaration.line - line);
					if (spans)
						heads.writeUnsignedIndex(declaration.offset - offset);
					line = declaration.line;
					offset = declaration.offset;
				}
			}
		return files;
	}

	/** Drops the scratch `sectionBytes` grew. */
	public function releaseScratch():Void {
		if (sharedScratch != null) {
			forget();
			tables.reset();
		}
		for (written in [bodyWriter, headsWriter, sectionWriter, debugWriter]) {
			written.output.reset();
			written.output.trim(0);
		}
		blockScratch = NO_SCRATCH;
	}

	/** `scratch`, or a buffer a quarter larger than `length` when it is shorter: a run of growing sections reallocates rarely. */
	static function grownScratch(scratch:Bytes, length:Int):Bytes
		return scratch.length >= length ? scratch : Bytes.alloc(length + (length >> 2));

	/** The section's opcode source spans, by its function index, the lifetime groups of its types, and the snapshots it carries. */
	function writeDebugSections(w:HlWriter, snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Void {
		var spans = spanGroups, lifetimes = lifetimeGroups;
		spans.truncate(0);
		if (writer.spans)
			for (position in 0...tables.functions.length) {
				var fn = code.functions[tables.functions[position]];
				if (fn.hasDebugLocations())
					spans.push({
						index: position,
						locations: fn.debugLocations,
						body: fn.body,
						inlineVariables: fn.inlineVariables
					});
			}
		// The groups of the types the section defines, by their local indices.
		lifetimes.truncate(0);
		var typeImports = tables.typeImports.length;
		for (entry in code.typeLifetimes) {
			var types:Null<Array<Int>> = null;
			for (type in entry.types)
				if (local.types[type] >= typeImports) {
					if (types == null)
						types = [];
					types.push(type);
				}
			if (types != null) {
				var nonNullTypes:Array<Int> = types;
				lifetimes.push({group: entry.group, types: nonNullTypes});
			}
		}
		var carried = writer.spans && snapshots.length > 0;
		var payload = debugWriter;
		// The frames first, into a buffer of their own: only whether there is any says how many sub-sections follow.
		var frames:Null<Bytes> = null;
		if (spans.length > 0) {
			payload.anchorFiles = anchorIndices;
			if (payload.writeAnchoredInlineFrames(spans))
				frames = payload.output.takeBytes();
		}
		w.writeUnsignedIndex((spans.length > 0 ? 1 : 0) + (frames != null ? 1 : 0) + (lifetimes.length > 0 ? 1 : 0)
			+ (carried ? 1 : 0));
		if (spans.length > 0) {
			payload.writeAnchoredSpanGroups(spans);
			writeDebugSection(w, HlWriter.OPCODE_SOURCE_SPANS, 4);
		}
		if (frames != null) {
			payload.output.add(frames);
			writeDebugSection(w, HlWriter.INLINE_FRAMES, 2);
		}
		if (lifetimes.length > 0) {
			payload.writeLifetimes(lifetimes, type -> local.types[type]);
			writeDebugSection(w, HlWriter.LIFETIME_GROUPS, 1);
		}
		if (carried) {
			payload.writeSourceSnapshots(snapshots);
			writeDebugSection(w, HlWriter.SOURCE_SNAPSHOTS, 1);
		}
		// The functions' locations and bodies are the module's: the lists name them only while the section is written.
		spans.truncate(0);
		lifetimes.truncate(0);
	}

	/** One debug section of `w`: its kind and version, then the payload `debugWriter` holds, which is left empty for the next. */
	function writeDebugSection(w:HlWriter, kind:Int, version:Int):Void {
		var payload = debugWriter.output;
		w.writeUnsignedIndex(kind);
		w.writeUnsignedIndex(version);
		w.writeUnsignedIndex(0);
		w.writeUnsignedIndex(payload.length);
		debugWriter.moveInto(w);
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
		inline function fields(list:Array<compiler.backend.hl.HlCode.HlObjectField>):Array<compiler.backend.hl.HlCode.HlObjectField>
			return [for (field in list) {name: strings[field.name], type: types[field.type]}];
		inline function methods(list:Array<compiler.backend.hl.HlCode.HlObjectMethod>):Array<compiler.backend.hl.HlCode.HlObjectMethod>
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
			case Structure(name, value, list, methodList, bindingList, interfaces):
				Structure(strings[name], global(value), fields(list), methods(methodList), bindings(bindingList),
					[for (type in interfaces) types[type]]);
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

	public final nativeKeys = new SymbolMap<Int>();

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

	/** The anchors its functions' positions count from, by id, in order of first use. */
	public final anchors:Array<Int> = [];

	/** The use pairs of each of `functions`, in lists the next section fills again (`nextFunctionUses`); more than it has may follow. */
	public final functionUses:Array<Array<Int>> = [];

	var functionUseCount = 0;

	/** For each of `functions`, where its relocated indices in `uses` start, or -1 for identity. */
	public final useStarts:Array<Int> = [];

	/** Dense indices in use order for functions whose references moved. */
	public final uses:Array<Int> = [];

	final nameIndices = new SymbolMap<Int>();

	public function new() {}

	/** The empty list of the next function's use pairs. */
	public function nextFunctionUses():Array<Int> {
		var index = functionUseCount++;
		if (index < functionUses.length) {
			var uses = functionUses[index];
			uses.truncate(0);
			return uses;
		}
		var made:Array<Int> = [];
		functionUses.push(made);
		return made;
	}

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
		anchors.truncate(0);
		functionUseCount = 0;
		useStarts.truncate(0);
		uses.truncate(0);
		nameIndices.clear();
	}

	public function name(text:String):Int {
		var textId = SymbolTable.intern(text);
		var known = nameIndices.get(textId);
		if (known == null) {
			known = names.length;
			names.push(text);
			nameIndices.set(textId, known);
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
@:allow(compiler.backend.hl.HlSectionWriter)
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
 * What each section owns, while a write that goes on from another's lists moves entries between sections: it copies the lists it
 * changes, as a write that fails leaves the others as they were, and marks their sections.
 */
private class HlOwnedLists {
	final lists:Array<Array<Int>>;
	final marks:Array<Bool>;
	final copied:Map<Int, Bool> = [];

	public function new(lists:Array<Array<Int>>, marks:Array<Bool>) {
		this.lists = lists.copy();
		this.marks = marks;
	}

	/** Moves `entry` from the section `from` to `to`; one below 0 is no section. An entry that stays marks its section. */
	public function move(entry:Int, from:Int, to:Int):Void {
		if (to >= 0)
			marks[to] = true;
		if (from == to)
			return;
		if (from >= 0) {
			marks[from] = true;
			own(from).remove(entry);
		}
		if (to >= 0)
			own(to).push(entry);
	}

	function own(id:Int):Array<Int> {
		if (!copied.exists(id)) {
			copied.set(id, true);
			lists[id] = lists[id].copy();
		}
		return lists[id];
	}

	/** The lists, each in the order of its entries' keys. */
	public function ordered(key:(Int) -> String):Array<Array<Int>> {
		for (id in copied.keys())
			HlSectionWriter.orderByKey(lists[id], key);
		return lists;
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
	public final functionTypes:Array<Int>;
	public final paths:Array<String>;
	public final ids:SymbolMap<Int>;
	public final functionHomes:Array<Int>;
	public final typeHomes:Array<Int>;
	public final globalHomes:Array<Int>;
	public final types:Int;
	public final globals:Int;
	public final natives:Array<HlNative>;
	public final constants:Int;
	public final functionPositions:Array<Int>;
	public final nativePositions:Array<Int>;
	public final constantOfGlobal:Array<Int>;
	public final valueOfGlobal:Array<Int>;
	public final ownedFunctions:Array<Array<Int>>;
	public final ownedTypes:Array<Array<Int>>;
	public final ownedGlobals:Array<Array<Int>>;
	public final snapshotHomes:Map<Int, Int>;
	public final snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>;
	public final modules:Map<String, Int>;
	public final sections:Array<HlSectionEntry>;

	/** The loader's index of each function (`HlSectionOutput.linkedIndices`). */
	public final linked:Array<Int>;

	/** By type index, its lifetime group (`HlSectionWriter.typeGroups`). */
	public final typeGroups:Array<Null<String>>;

	/** Whether any function in this layout carried debug locations. */
	public final hasDebug:Bool;

	public function new(serial, functionIndices, functionTypes, paths, ids, functionHomes, typeHomes, globalHomes,
			types, globals,
			natives, constants, functionPositions, nativePositions, constantOfGlobal, valueOfGlobal,
			ownedFunctions, ownedTypes, ownedGlobals, snapshotHomes, snapshots, modules, sections, linked, typeGroups,
			hasDebug) {
		this.linked = linked;
		this.typeGroups = typeGroups;
		this.hasDebug = hasDebug;
		this.serial = serial;
		this.functionIndices = functionIndices;
		this.functionTypes = functionTypes;
		this.paths = paths;
		this.ids = ids;
		this.functionHomes = functionHomes;
		this.typeHomes = typeHomes;
		this.globalHomes = globalHomes;
		this.types = types;
		this.globals = globals;
		this.natives = natives;
		this.constants = constants;
		this.functionPositions = functionPositions;
		this.nativePositions = nativePositions;
		this.constantOfGlobal = constantOfGlobal;
		this.valueOfGlobal = valueOfGlobal;
		this.ownedFunctions = ownedFunctions;
		this.ownedTypes = ownedTypes;
		this.ownedGlobals = ownedGlobals;
		this.snapshotHomes = snapshotHomes;
		this.snapshots = snapshots;
		this.modules = modules;
		this.sections = sections;
	}

	/** The lifetime group of the type at `index` when this was written, or null. */
	public function groupOf(index:Int):Null<String>
		return index < typeGroups.length ? typeGroups[index] : null;
}

/**
 * One section as written: its bytes and digest, with what its encoding read (`HlSectionWriter.readOwn`, `readNamed`) and the
 * hashes of the files its functions' lines are in.
 */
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

/**
 * What a section was collected from, in the indices of the run of builds whose tables it was collected from
 * (`HlRelocations.chain`): the types and globals it owns, the functions it imports with the type each had, and the natives it
 * names in order of first use; its functions are what its encoding read of them (`HlSectionReads.functionAt`). A build of the
 * same run checks these to keep the section without collecting it (`HlSectionWriter.unchanged`).
 */
private typedef HlCollected = {
	final chain:Int;
	final ownedTypes:Array<Int>;

	/** The definitions of `ownedTypes`, which a later build can define otherwise in their slots. */
	final ownedDefinitions:Array<HlTypeDef>;

	/** The lifetime groups of `ownedTypes`, by position; null when none names one. */
	final ownedGroups:Null<Array<Null<String>>>;

	/** What `HlSectionWriter.sharedGroups` was: the groups of the shared definitions it may define. */
	final sharedGroups:String;

	final ownedGlobals:Array<Int>;
	final imports:Array<Int>;
	final importTypes:Array<Int>;
	final nativeOrder:Array<String>;
	final lazyGlobals:Array<String>;
}

/**
 * The values a section's encoding read (`HlSectionWriter.readOwn`, `readNamed`), recorded in order; then checked against what a later
 * build reads in the same order, which reads the same while `same` holds and `complete` says every value was read again.
 */
private class HlSectionReads {
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_INTS:Array<Int> = [];
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_FLOATS:Array<Float> = [];
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_STRINGS:Array<String> = [];
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_TYPES:Array<HlTypeDef> = [];
	@:processWide("shared empty arrays for section reads with no entries of a kind")
	static final EMPTY_OBJECTS:Array<HlFunction> = [];

	var ints:Array<Int> = EMPTY_INTS;
	var floats:Array<Float> = EMPTY_FLOATS;
	var strings:Array<String> = EMPTY_STRINGS;
	var types:Array<HlTypeDef> = EMPTY_TYPES;
	var objects:Array<HlFunction> = EMPTY_OBJECTS;
	var checking = false;
	var digest:Null<WideDigest> = null;
	var digestOnly = false;
	var labelMap:Null<Map<Int, Int>> = null;
	var anchorMap:Null<Map<Int, Int>> = null;
	var intAt = 0;
	var floatAt = 0;
	var stringAt = 0;
	var typeAt = 0;
	var objectAt = 0;

	public var same(default, null) = true;
	public var exactObjects(default, null) = true;

	public function new() {}

	/** Reads to record into, with room for as many as `last` holds: a section encoded again reads about as much as it did. */
	public static function withRoomOf(last:Null<HlSectionReads>):HlSectionReads {
		var made = new HlSectionReads();
		if (last != null) {
			if (last.ints.length > 0) {
				made.ints = [];
				made.ints.reserve(last.ints.length);
			}
			if (last.floats.length > 0) {
				made.floats = [];
				made.floats.reserve(last.floats.length);
			}
			if (last.strings.length > 0) {
				made.strings = [];
				made.strings.reserve(last.strings.length);
			}
			if (last.types.length > 0) {
				made.types = [];
				made.types.reserve(last.types.length);
			}
			if (last.objects.length > 0) {
				made.objects = [];
				made.objects.reserve(last.objects.length);
			}
		}
		return made;
	}

	public inline function isChecking():Bool
		return checking;

	/** Records into arrays while also feeding `d` (when non-null) to build a process-independent fingerprint. */
	public function recordWith(d:Null<WideDigest>):Void {
		checking = false;
		digest = d;
		digestOnly = false;
		same = true;
		if (d == null) {
			labelMap = null;
			anchorMap = null;
		}
	}

	/** Feeds `d` directly without recording into arrays or allocating local type tables (`isChecking() == true`). */
	public function digestOnlyWith(d:WideDigest):Void {
		checking = true;
		digest = d;
		digestOnly = true;
		same = true;
	}

	/** Starts checking the recorded values, from the first. */
	public function check():Void {
		checking = true;
		digest = null;
		digestOnly = false;
		same = true;
		exactObjects = true;
		intAt = 0;
		floatAt = 0;
		stringAt = 0;
		typeAt = 0;
		objectAt = 0;
	}

	/** How many functions were read (`object`), and the one read at `index`: the section's functions, in order. */
	public inline function functions():Int
		return objects.length;

	public inline function functionAt(index:Int):HlFunction
		return objects[index];

	public function complete():Bool
		return same && intAt == ints.length && floatAt == floats.length && stringAt == strings.length
			&& typeAt == types.length && objectAt == objects.length;

	public function int(value:Int):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				d.int(value);
			return;
		}
		if (!checking) {
			if (ints == EMPTY_INTS)
				ints = [];
			ints.push(value);
			if (d != null)
				d.int(value);
		} else {
			if (intAt >= ints.length || ints[intAt] != value)
				same = false;
			intAt++;
		}
	}

	/** Floats by their bits, as the module pools them. */
	public function float(value:Float):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				digestFloat(value, d);
			return;
		}
		if (!checking) {
			if (floats == EMPTY_FLOATS)
				floats = [];
			floats.push(value);
			if (d != null)
				digestFloat(value, d);
		} else {
			if (floatAt >= floats.length || !sameBits(floats[floatAt], value))
				same = false;
			floatAt++;
		}
	}

	static inline function digestFloat(value:Float, d:WideDigest):Void {
		var bits = runtime.FloatBits.toInt64(value);
		d.int(bits.low);
		d.int(bits.high);
	}

	static function sameBits(left:Float, right:Float):Bool
		return HlSymbolTable.sameFloat(left, right)
			|| (Math.isNaN(left) && Math.isNaN(right)
			&& runtime.FloatBits.toInt64(left) == runtime.FloatBits.toInt64(right));

	public function string(value:String):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				d.string(value);
			return;
		}
		if (!checking) {
			if (strings == EMPTY_STRINGS)
				strings = [];
			strings.push(value);
			if (d != null)
				d.string(value);
		} else {
			if (stringAt >= strings.length || strings[stringAt] != value)
				same = false;
			stringAt++;
		}
	}

	public function type(value:HlTypeDef):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				digestType(value, d);
			return;
		}
		if (!checking) {
			if (types == EMPTY_TYPES)
				types = [];
			types.push(value);
			if (d != null)
				digestType(value, d);
		} else {
			if (typeAt >= types.length || !HlSymbolTable.sameType(types[typeAt], value))
				same = false;
			typeAt++;
		}
	}

	/** Checks dense `value`, mapped through `local`, against the next recorded section-local type without allocating. */
	public function localType(value:HlTypeDef, local:HlSectionIndices):Void {
		if (digestOnly) {
			var d = digest;
			if (d != null)
				digestLocalType(value, local, d);
			return;
		}
		if (typeAt >= types.length || !sameLocalType(types[typeAt], value, local))
			same = false;
		typeAt++;
	}

	static function digestType(value:HlTypeDef, d:WideDigest):Void
		switch value {
			case Simple(kind):
				d.int(0);
				d.int(kind);
			case Flavored(kind, flavor):
				d.int(1);
				d.int(kind);
				d.int(flavor);
			case EnumTag(boxed, cacheGlobals):
				d.int(2);
				d.int(boxed);
				d.int(cacheGlobals.length);
				for (global in cacheGlobals)
					d.int(global);
			case Parameterized(kind, parameter):
				d.int(3);
				d.int(kind);
				d.int(parameter);
			case Abstract(name):
				d.int(4);
				d.int(name);
			case Function(arguments, result):
				d.int(5);
				d.int(arguments.length);
				for (argument in arguments)
					d.int(argument);
				d.int(result);
			case Method(arguments, result):
				d.int(6);
				d.int(arguments.length);
				for (argument in arguments)
					d.int(argument);
				d.int(result);
			case Object(name, base, global, fields, methods, bindings, classId, interfaces):
				d.int(7);
				d.int(name);
				d.int(base);
				d.int(global);
				d.int(fields.length);
				for (field in fields) {
					d.int(field.name);
					d.int(field.type);
				}
				d.int(methods.length);
				for (method in methods) {
					d.int(method.name);
					d.int(method.functionIndex);
					d.int(method.prototype);
				}
				d.int(bindings.length);
				for (entry in bindings)
					d.int(entry);
				d.int(classId);
				d.int(interfaces.length);
				for (iface in interfaces)
					d.int(iface);
			case Structure(name, global, fields, methods, bindings, interfaces):
				d.int(8);
				d.int(name);
				d.int(global);
				d.int(fields.length);
				for (field in fields) {
					d.int(field.name);
					d.int(field.type);
				}
				d.int(methods.length);
				for (method in methods) {
					d.int(method.name);
					d.int(method.functionIndex);
					d.int(method.prototype);
				}
				d.int(bindings.length);
				for (entry in bindings)
					d.int(entry);
				d.int(interfaces.length);
				for (iface in interfaces)
					d.int(iface);
			case Virtual(name, fields):
				d.int(9);
				d.int(name);
				d.int(fields.length);
				for (field in fields) {
					d.int(field.name);
					d.int(field.type);
				}
			case Enum(name, global, constructors):
				d.int(10);
				d.int(name);
				d.int(global);
				d.int(constructors.length);
				for (constructor in constructors) {
					d.int(constructor.name);
					d.int(constructor.params.length);
					for (param in constructor.params)
						d.int(param);
				}
		}

	static function digestLocalType(dense:HlTypeDef, local:HlSectionIndices, d:WideDigest):Void {
		var localTypes = local.types,
			localStrings = local.strings,
			localGlobals = local.globals,
			localFunctions = local.functions;
		switch dense {
			case Simple(kind):
				d.int(0);
				d.int(kind);
			case Flavored(kind, flavor):
				d.int(1);
				d.int(kind);
				d.int(flavor);
			case EnumTag(boxed, cacheGlobals):
				d.int(2);
				d.int(localTypes[boxed]);
				d.int(cacheGlobals.length);
				for (global in cacheGlobals)
					d.int(localGlobals[global]);
			case Parameterized(kind, parameter):
				d.int(3);
				d.int(kind);
				d.int(localTypes[parameter]);
			case Abstract(name):
				d.int(4);
				d.int(localStrings[name]);
			case Function(arguments, result):
				d.int(5);
				d.int(arguments.length);
				for (argument in arguments)
					d.int(localTypes[argument]);
				d.int(localTypes[result]);
			case Method(arguments, result):
				d.int(6);
				d.int(arguments.length);
				for (argument in arguments)
					d.int(localTypes[argument]);
				d.int(localTypes[result]);
			case Object(name, base, global, fields, methods, bindings, classId, interfaces):
				d.int(7);
				d.int(localStrings[name]);
				d.int(base < 0 ? -1 : localTypes[base]);
				d.int(global > 0 ? localGlobals[global - 1] + 1 : 0);
				d.int(fields.length);
				for (field in fields) {
					d.int(localStrings[field.name]);
					d.int(localTypes[field.type]);
				}
				d.int(methods.length);
				for (method in methods) {
					d.int(localStrings[method.name]);
					d.int(localFunctions[method.functionIndex]);
					d.int(method.prototype);
				}
				d.int(bindings.length);
				for (index in 0...bindings.length)
					d.int(index % 2 == 1 ? localFunctions[bindings[index]] : bindings[index]);
				d.int(classId);
				d.int(interfaces.length);
				for (iface in interfaces)
					d.int(localTypes[iface]);
			case Structure(name, global, fields, methods, bindings, interfaces):
				d.int(8);
				d.int(localStrings[name]);
				d.int(global > 0 ? localGlobals[global - 1] + 1 : 0);
				d.int(fields.length);
				for (field in fields) {
					d.int(localStrings[field.name]);
					d.int(localTypes[field.type]);
				}
				d.int(methods.length);
				for (method in methods) {
					d.int(localStrings[method.name]);
					d.int(localFunctions[method.functionIndex]);
					d.int(method.prototype);
				}
				d.int(bindings.length);
				for (index in 0...bindings.length)
					d.int(index % 2 == 1 ? localFunctions[bindings[index]] : bindings[index]);
				d.int(interfaces.length);
				for (iface in interfaces)
					d.int(localTypes[iface]);
			case Virtual(name, fields):
				d.int(9);
				d.int(localStrings[name]);
				d.int(fields.length);
				for (field in fields) {
					d.int(localStrings[field.name]);
					d.int(localTypes[field.type]);
				}
			case Enum(name, global, constructors):
				d.int(10);
				d.int(localStrings[name]);
				d.int(global > 0 ? localGlobals[global - 1] + 1 : 0);
				d.int(constructors.length);
				for (constructor in constructors) {
					d.int(localStrings[constructor.name]);
					d.int(constructor.params.length);
					for (param in constructor.params)
						d.int(localTypes[param]);
				}
		}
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
				Structure(aName, aGlobal, aFields, aMethods, aBindings, aInterfaces),
				Structure(bName, bGlobal, bFields, bMethods, bBindings, bInterfaces)
			]:
				aName == localStrings[bName] && aGlobal == (bGlobal > 0 ? localGlobals[bGlobal - 1] + 1 : 0)
					&& sameMappedFields(aFields, bFields, localStrings, localTypes)
					&& sameMappedMethods(aMethods, bMethods, localStrings, localFunctions)
					&& sameMappedBindings(aBindings, bBindings, localFunctions)
					&& sameMappedInts(aInterfaces, bInterfaces, localTypes);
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

	static function sameMappedFields(recorded:Array<compiler.backend.hl.HlCode.HlObjectField>,
			dense:Array<compiler.backend.hl.HlCode.HlObjectField>, strings:Array<Int>, types:Array<Int>):Bool {
		if (recorded.length != dense.length)
			return false;
		for (index in 0...recorded.length)
			if (recorded[index].name != strings[dense[index].name]
				|| recorded[index].type != types[dense[index].type])
				return false;
		return true;
	}

	static function sameMappedMethods(recorded:Array<compiler.backend.hl.HlCode.HlObjectMethod>,
			dense:Array<compiler.backend.hl.HlCode.HlObjectMethod>, strings:Array<Int>, functions:Array<Int>):Bool {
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
	public function object(value:HlFunction, spans:Bool):Void {
		var d = digest;
		if (digestOnly) {
			if (d != null)
				digestObject(value, spans, d);
			return;
		}
		if (!checking) {
			if (objects == EMPTY_OBJECTS)
				objects = [];
			objects.push(value);
			if (d != null)
				digestObject(value, spans, d);
		} else {
			if (objectAt >= objects.length)
				same = false;
			else if (objects[objectAt] != value) {
				exactObjects = false;
				if (!sameCode(objects[objectAt], value, spans))
					same = false;
			}
			objectAt++;
		}
	}

	/**
	 * Feeds `fn`'s structure into `d` with canonicalized label and anchor numbers and without dense table indices (which
	 * `readNamed` digests in section-local indices), matching `sameCode(a, b, spans)` without process-local ids.
	 */
	function digestObject(fn:HlFunction, spans:Bool, d:WideDigest):Void {
		d.int(fn.registers.length);
		var body = fn.body;
		d.int(body.length);
		var nextLabel = 0;
		var labels = labelMap;
		if (labels == null) {
			labels = [];
			labelMap = labels;
		}
		inline function canonicalLabel(label:Int):Int {
			var mapped = labels.get(label);
			var result:Int;
			if (mapped == null) {
				result = nextLabel++;
				labels.set(label, result);
			} else {
				result = mapped;
			}
			return result;
		}
		for (index in 0...body.length) {
			var op = body.opcode(index);
			d.int(op);
			var a = body.argA(index),
				b = body.argB(index),
				c = body.argC(index),
				dd = body.argD(index);
			switch op {
				case HlOp.LoadInt | HlOp.LoadFloat | HlOp.LoadString | HlOp.LoadType | HlOp.GlobalGet | HlOp.Call0
					| HlOp.StaticClosure:
					d.int(a);
				case HlOp.GlobalSet:
					d.int(b);
				case HlOp.Call1 | HlOp.InstanceClosure | HlOp.New | HlOp.AllocArray:
					d.int(a);
					d.int(c);
				case HlOp.DynGet:
					d.int(a);
					d.int(b);
				case HlOp.Call2:
					d.int(a);
					d.int(c);
					d.int(dd);
				case HlOp.CallN:
					d.int(a);
					d.int(dd);
					for (offset in 0...dd)
						d.int(body.pool[c + offset]);
				case HlOp.CallClosure | HlOp.CallMethod | HlOp.MakeEnum:
					d.int(a);
					d.int(b);
					d.int(dd);
					for (offset in 0...dd)
						d.int(body.pool[c + offset]);
				case HlOp.Trap:
					d.int(a);
					d.int(canonicalLabel(b));
					d.int(c);
				case HlOp.JumpNull | HlOp.JumpTrue | HlOp.JumpFalse | HlOp.JumpNotNull:
					d.int(a);
					d.int(canonicalLabel(b));
				case HlOp.JumpSignedLessOrEqual | HlOp.JumpSignedLess | HlOp.JumpUnsignedLess | HlOp.JumpEqual
					| HlOp.JumpSignedGreaterOrEqual | HlOp.JumpUnsignedGreaterOrEqual | HlOp.JumpSignedGreater
					| HlOp.JumpNotEqual | HlOp.JumpNotLess | HlOp.JumpNotGreaterOrEqual:
					d.int(a);
					d.int(b);
					d.int(canonicalLabel(c));
				case HlOp.Jump | HlOp.Label:
					d.int(canonicalLabel(a));
				case HlOp.Switch:
					d.int(a);
					d.int(dd);
					for (offset in 0...dd)
						d.int(canonicalLabel(body.pool[c + offset]));
				default:
					d.int(a);
					d.int(b);
					d.int(c);
					d.int(dd);
			}
		}
		if (nextLabel > 0)
			labels.clear();
		var anchors = anchorMap;
		if (anchors == null) {
			anchors = [];
			anchorMap = anchors;
		}
		fn.digestDebugLocations(d, anchors, spans);
		var assignments = fn.packedDebugAssignments;
		d.int(Math.trunc(assignments.length / 3));
		var at = 0;
		while (at < assignments.length) {
			d.int(assignments[at + 1]);
			d.int(assignments[at + 2]);
			at += 3;
		}
	}

	static function sameCode(a:HlFunction, b:HlFunction, spans:Bool):Bool {
		if (HlFunctionEquality.difference(a, b, false) != null)
			return false;
		var x = a.debugLocations, y = b.debugLocations;
		if (x.length != y.length)
			return false;
		var forward:Map<Int, Int> = [], backward:Map<Int, Int> = [];
		for (index in 0...x.length) {
			var p = x[index], q = y[index];
			if (!sameAnchor(p, q, forward, backward) || p.line != q.line
				|| (spans
				&& (p.column != q.column || p.endLine != q.endLine || p.endColumn != q.endColumn || p.start != q.start
				|| p.end != q.end || p.flags != q.flags || p.generatedText != q.generatedText
				|| !sameFrames(p, q, forward, backward))))
				return false;
		}
		if (!spans)
			return true;
		var a1 = a.inlineVariables, b1 = b.inlineVariables;
		if (a1.length != b1.length)
			return false;
		var at = 0;
		while (at < a1.length) {
			if (a1[at + 1] != b1[at + 1] || a1[at + 2] != b1[at + 2] || a1[at + 3] != b1[at + 3]
				|| !sameFrames(compiler.backend.hl.HlFunction.HlDebugLocation.fromInt(a1[at]),
				compiler.backend.hl.HlFunction.HlDebugLocation.fromInt(b1[at]), forward, backward))
				return false;
			at += HlFunction.INLINE_VARIABLE_STRIDE;
		}
		return true;
	}

	/** Whether the anchors of `p` and `q` correspond as every other pair's have. */
	static function sameAnchor(p:compiler.backend.hl.HlFunction.HlDebugLocation,
			q:compiler.backend.hl.HlFunction.HlDebugLocation, forward:Map<Int, Int>, backward:Map<Int, Int>):Bool {
		var mapped = forward.get(p.anchor), origin = backward.get(q.anchor);
		if (mapped == null && origin == null) {
			forward.set(p.anchor, q.anchor);
			backward.set(q.anchor, p.anchor);
			return true;
		}
		return mapped == q.anchor && origin == p.anchor;
	}

	/** `HlDebugLocation.sameFrames` across builds: the calls' anchors correspond, not match. */
	static function sameFrames(p:compiler.backend.hl.HlFunction.HlDebugLocation,
			q:compiler.backend.hl.HlFunction.HlDebugLocation, forward:Map<Int, Int>, backward:Map<Int, Int>):Bool {
		while (p.isInlined()) {
			if (!q.isInlined() || p.inlinedFunction() != q.inlinedFunction())
				return false;
			p = p.inlinedAt();
			q = q.inlinedAt();
			if (p.located != q.located)
				return false;
			if (p.located
				&& (!sameAnchor(p, q, forward, backward) || p.line != q.line || p.column != q.column
				|| p.endLine != q.endLine || p.endColumn != q.endColumn || p.start != q.start || p.end != q.end
				|| p.generatedText != q.generatedText))
				return false;
		}
		return !q.isInlined();
	}
}

/** Reusable dense scratch arrays for single-section warm encodes, avoiding per-edit 200k-int allocations. */
private class HlSectionEncoderScratch {
	public final local = new HlSectionIndices();
	public final lastGlobalUse:Array<Int> = [];
	public var globalUseEpoch = 0;

	public function new() {}

	static function grow(values:Array<Int>, length:Int):Void {
		if (values.length >= length)
			return;
		var start = values.length;
		values.resize(length);
		for (i in start...length)
			values[i] = -1;
	}

	public function ensure(ints:Int, floats:Int, strings:Int, types:Int, globals:Int, functions:Int):Void {
		grow(local.ints, ints);
		grow(local.floats, floats);
		grow(local.strings, strings);
		grow(local.types, types);
		grow(local.globals, globals);
		grow(local.functions, functions);
		if (globalUseEpoch >= 0x3fffffff) {
			globalUseEpoch = 0;
			for (i in 0...lastGlobalUse.length)
				lastGlobalUse[i] = -1;
		}
		grow(lastGlobalUse, globals);
	}
}
