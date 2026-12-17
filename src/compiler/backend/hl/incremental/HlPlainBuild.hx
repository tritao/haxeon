package compiler.backend.hl.incremental;

import compiler.ir.Ir.IrObjectTools;
import compiler.ir.Ir.IrProgram;
import compiler.ir.analysis.IrEdges;
import compiler.ir.analysis.IrReachability;
import compiler.ir.analysis.IrReachability.IrReachabilitySession;
import compiler.ir.analysis.IrReachability.IrReachabilityWalk;

/**
 * A plain HashLink build, which no running module addresses by slot or stable id: it writes only what the entry reaches, from a
 * fresh assembler. `HashLinkBackendSession` assembles every build without live patching this way, and `HlBackend` is the same
 * assembly without a session.
 */
@:nullSafety(Strict)
class HlPlainBuild {
	/**
	 * What a plain module is made of: a copy of `program` without the functions the entry does not reach, and without the methods of
	 * a class no reachable function mentions, with the reachable names. `program` keeps everything (other backends and tools read it).
	 * With `queries`, the walk and its trim are the session's step (`HlFunctionQueries.plainReach`), whose names a build takes while
	 * what the walk read of the program is the same; with `checkReuse`, kept names are walked again and compared. The reachable names
	 * are the step's: the caller reads them, never changes them.
	 */
	public static function reachable(program:IrProgram, checkReuse:Bool = false, ?queries:HlFunctionQueries):{
		program:IrProgram,
		reachable:compiler.core.Symbol.SymbolMap<Bool>
	} {
		if (queries == null)
			return pruned(program, walk(program));
		var step = queries.plainReach,
			database = queries.database,
			kept = step.kept(database, program, program.functions, [program.entryPoint], [], queries.edgesOf);
		if (kept != null) {
			var plain = apply(program, kept);
			if (checkReuse) {
				var difference = difference(plain.program, pruned(program, walk(program)).program);
				if (difference != null)
					throw new compiler.core
						.InternalError('--check-reuse: the plain build reused a reachability walk that differs from walking the program now ($difference)');
				IrReachability.checkTables(plain.program);
			}
			return plain;
		}
		step.begin(database);
		var walk = walk(program, {
			edges: step.summary,
			find: step.functionOf,
			signature: step.signature,
			followed: step.followEdges(edges -> edges)
		}),
			plain = pruned(program, walk);
		if (checkReuse)
			IrReachability.checkTables(plain.program);
		step.end(database, names(program, plain),
			(grown, growth) -> walk.goOn(grown, growth) ? names(grown, pruned(grown, walk)) : null);
		return plain;
	}

	/** What the step keeps of `plain`, made of `program`. */
	static function names(program:IrProgram, plain:{
		program:IrProgram,
		reachable:compiler.core.Symbol.SymbolMap<Bool>
	}):HlPlainNames
		return {
			reachable: plain.reachable,
			natives: [for (native in plain.program.natives) native.name => true],
			globals: [for (field in plain.program.staticFields) field.name => true],
			classes: [for (object in plain.program.objects) object.name => true],
			cache: buildCache(program, plain.program)
		};

	/** Builds the in-memory index/table cache from a walk's `program` and its pruned `plain` result (zero hash lookups). */
	static function buildCache(program:IrProgram, plain:IrProgram):Null<HlPlainCache> {
		var src = program.functions, kept = plain.functions;
		if (src.length == kept.length) {
			var allSame = true;
			for (i in 0...src.length)
				if (src[i].name != kept[i].name) {
					allSame = false;
					break;
				}
			if (allSame)
				return {
					allFunctions: true,
					keptFunctionIndices: [],
					natives: plain.natives,
					staticFields: plain.staticFields,
					objects: plain.objects
				};
		}
		var indices:Array<Int> = [], j = 0;
		for (i in 0...src.length)
			if (j < kept.length && src[i].name == kept[j].name) {
				indices.push(i);
				j++;
			}
		if (j != kept.length)
			return null;
		return {
			allFunctions: false,
			keptFunctionIndices: indices,
			natives: plain.natives,
			staticFields: plain.staticFields,
			objects: plain.objects
		};
	}

	/** The walk of `program` from its entry; `session` gives a session's the functions and their edges. */
	static function walk(program:IrProgram,
			?session:IrReachabilitySession):IrReachabilityWalk
		return IrReachability.walkWithGeneratedRuntimeRoots(program, program.entryPoint, null, true, session);

	/** What `walk`, of `program`, leaves of it: the functions it reached and the tables they need. */
	static function pruned(program:IrProgram, walk:IrReachabilityWalk):{
		program:IrProgram,
		reachable:compiler.core.Symbol.SymbolMap<Bool>
	} {
		var pruned = program.copy();
		IrReachability.prune(pruned, walk.reachable);
		IrReachability.trimTables(pruned, walk);
		return {program: pruned, reachable: walk.reachable};
	}

	/** The plain program a walk that kept `names` makes of `program`, which gives it what it read. */
	static function apply(program:IrProgram, names:HlPlainNames):{
		program:IrProgram,
		reachable:compiler.core.Symbol.SymbolMap<Bool>
	} {
		var pruned = new IrProgram(program.entryPoint);
		pruned.cNatives = program.cNatives;
		pruned.interfaces = program.interfaces;
		pruned.enums = program.enums;
		pruned.keepFacts(program);
		var cached = names.cache;
		if (cached != null) {
			if (cached.allFunctions)
				pruned.functions = program.functions;
			else {
				var indices = cached.keptFunctionIndices, src = program.functions;
				pruned.functions = [for (i in indices) src[i]];
			}
			pruned.natives = cached.natives;
			pruned.staticFields = cached.staticFields;
			pruned.objects = cached.objects;
			return {program: pruned, reachable: names.reachable};
		}
		var keptIndices:Array<Int> = [],
			fns:Array<compiler.ir.IrFunction> = [];
		for (i in 0...program.functions.length) {
			var fn = program.functions[i];
			if (names.reachable.exists(fn.symbol.symbolId())) {
				keptIndices.push(i);
				fns.push(fn);
			}
		}
		pruned.functions = fns;
		pruned.natives = [for (native in program.natives) if (names.natives.exists(native.name)) native];
		pruned.staticFields = [for (field in program.staticFields) if (names.globals.exists(field.name)) field];
		pruned.objects = [for (object in program.objects) if (names.classes.exists(object.name)) {
			var methods = [
				for (method in object.methods) if (names.reachable.exists(method.functionName.symbolId())) method
			];
			methods.length == object.methods.length ? object : IrObjectTools.withMethods(object, methods);
		}];
		names.cache = {
			allFunctions: keptIndices.length == program.functions.length,
			keptFunctionIndices: keptIndices.length == program.functions.length ? [] : keptIndices,
			natives: pruned.natives,
			staticFields: pruned.staticFields,
			objects: pruned.objects
		};
		return {program: pruned, reachable: names.reachable};
	}

	/** Where two plain programs keep different functions or tables, for `--check-reuse`; null when they keep the same. */
	static function difference(left:IrProgram, right:IrProgram):Null<String> {
		function names(label:String, a:Array<String>, b:Array<String>):Null<String>
			return IrObjectTools.sameNames(a, b) ? null : label;
		return names("functions", [for (fn in left.functions) fn.name], [for (fn in right.functions) fn.name])
			?? names("natives", [for (native in left.natives) native.name], [for (native in right.natives) native.name])
			?? names("globals", [for (field in left.staticFields) field.name],
			[for (field in right.staticFields) field.name])
			?? names("classes", [for (object in left.objects) object.name], [for (object in right.objects) object.name])
			?? names("methods", [for (object in left.objects) for (method in object.methods) method.functionName.name],
			[for (object in right.objects) for (method in object.methods) method.functionName.name]);
	}

	/** Assembles `program` as a plain build with no session: reachable from the entry, a fresh assembler that keeps nothing. */
	public static function assemble(program:IrProgram, developmentMetadata:Bool,
			?sources:compiler.core.SourceAnchor.SourceAnchors):HlModuleAssembler.HlAssemblyResult {
		var plain = reachable(program).program, assembler = assembler(developmentMetadata);
		assembler.sources = sources;
		return assembler.assemble(plain, [for (fn in plain.functions) fn.name], Patch);
	}

	/** The fresh assembler of a plain build, which keeps nothing for a next one. */
	public static function assembler(developmentMetadata:Bool):HlModuleAssembler {
		var assembler = new HlModuleAssembler();
		assembler.fieldReserve = 0;
		assembler.developmentMetadata = developmentMetadata;
		assembler.irVerified = true;
		assembler.livePatching = false;
		return assembler;
	}
}

/** What a plain build's walk and trim kept (`HlPlainBuild.reachable`): the reachable functions, and the natives, globals and classes. */
typedef HlPlainNames = {
	final reachable:compiler.core.Symbol.SymbolMap<Bool>;
	final natives:Map<String, Bool>;
	final globals:Map<String, Bool>;
	final classes:Map<String, Bool>;
	@:optional var cache:Null<HlPlainCache>;
}

/** In-memory cache of the filtered tables and reachable function positions for a held `HlPlainNames` (not persisted). */
typedef HlPlainCache = {
	final allFunctions:Bool;
	final keptFunctionIndices:Array<Int>;
	final natives:Array<compiler.ir.Ir.IrNative>;
	final staticFields:Array<compiler.ir.Ir.IrStaticField>;
	final objects:Array<compiler.ir.Ir.IrObject>;
}
