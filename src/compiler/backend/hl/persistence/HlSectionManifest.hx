package compiler.backend.hl.persistence;

import compiler.backend.hl.HlSectionWriter.HlSectionFingerprint;
import compiler.ir.Ir;
import compiler.ir.IrFunction;
import compiler.ir.codec.IrFunctionTable;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.WideDigest;
import compiler.semantic.DeclarationOwners;

/**
 * Per-section metadata persisted alongside `StoredHlSections`, sufficient to decide whether a section is unchanged on a
 * restarted plain build without decoding its `hl-lowered` entries, relocating them, or collecting/fingerprinting the section.
 */
typedef HlManifestSection = {
	final path:String;

	/** Positions in `program.functions` owned by this section, in declaration order. */
	final ownedFunctions:Array<Int>;

	/** Natives used by this section in order of first use (`library + "\n" + name`), for `HlSectionWriter.link`. */
	final nativeOrder:Array<String>;

	/** Distinct non-zero content hashes of source files referenced by this section's debug locations. */
	final files:Array<Int>;

	/** Distinct source file paths placed by this section's debug locations (`HashLinkBackendSession.placedFiles`). */
	final filePaths:Array<String>;

	/** Source hashes of snapshots carried by this section (empty unless `spans` is enabled). */
	final snapshotHashes:Array<Int>;

	/** Globals demanded by this section, including local uses. Ownership alone does not imply demand. */
	final lazyGlobals:Array<String>;
}

/** Structural digests and function sources computed during plain lowering, used to build or update `HlSectionManifest`. */
typedef HlManifestDigests = {
	final declarationsDigest:HlSectionFingerprint;
	final homesDigest:HlSectionFingerprint;
	final functionLayoutDigest:HlSectionFingerprint;
	final sources:Array<IrFunction>;
}

/** Inputs passed from `HashLinkBackendSession` to `HlModuleAssembler`/`HlLower` to enable O(changed) manifest skipping. */
typedef HlManifestInputs = {
	final manifest:Null<HlSectionManifest>;
	final previousSections:Null<compiler.backend.hl.HlSectionWriter.HlSectionCache>;
	final modules:Map<String, Int>;
	final declarations:DeclarationOwners;
	final lifetimeGroupOf:String->Null<String>;
	final compression:Null<Int>;
}

/** Active dirty-section plan produced by `HlLower` when the stored `HlSectionManifest` matches the current build's structure. */
typedef HlManifestPlan = {
	final manifest:HlSectionManifest;
	final dirtySections:Array<Bool>;
	final dirtyCount:Int;
	final dirtyPositions:Array<Int>;
	final digests:HlManifestDigests;
}

/**
 * Persisted build-level manifest for `StoredHlSections`: structural digests of declarations, home mappings, and the function
 * layout, plus each function's `IrFunction` identity and per-section metadata. When all three digests match on a restarted or
 * subsequent plain build, only sections whose functions, lowering facts, or referenced source files changed need decoding,
 * lowering, validation, and encoding (`O(changed)`).
 */
class HlSectionManifest {
	public final format:String;
	public final hasDebug:Bool;
	public final spans:Bool;
	public final declarationsDigest:HlSectionFingerprint;
	public final homesDigest:HlSectionFingerprint;
	public final functionLayoutDigest:HlSectionFingerprint;
	public final entrySection:Int;
	public final entryFunction:String;

	/** By position in `program.functions`, the `IrFunction` that the stored build lowered/reused. */
	public final sources:Array<IrFunction>;

	/** By position in `program.functions`, its section id (`0...sections.length - 1`). */
	public final functionHomes:Array<Int>;

	public final sections:Array<HlManifestSection>;

	/** Module path -> source content hash of the stored build. */
	public final moduleHashes:Map<String, Int>;

	/** All source hashes that had a source snapshot carried by some section of the stored build. */
	public final allSnapshotHashes:Map<Int, Bool>;

	public function new(format:String, hasDebug:Bool, spans:Bool, declarationsDigest:HlSectionFingerprint,
			homesDigest:HlSectionFingerprint, functionLayoutDigest:HlSectionFingerprint, entrySection:Int,
			entryFunction:String, sources:Array<IrFunction>, functionHomes:Array<Int>,
			sections:Array<HlManifestSection>, moduleHashes:Map<String, Int>) {
		this.format = format;
		this.hasDebug = hasDebug;
		this.spans = spans;
		this.declarationsDigest = declarationsDigest;
		this.homesDigest = homesDigest;
		this.functionLayoutDigest = functionLayoutDigest;
		this.entrySection = entrySection;
		this.entryFunction = entryFunction;
		this.sources = sources;
		this.functionHomes = functionHomes;
		this.sections = sections;
		this.moduleHashes = moduleHashes;
		var snaps:Map<Int, Bool> = [];
		for (section in sections)
			for (hash in section.snapshotHashes)
				snaps.set(hash, true);
		allSnapshotHashes = snaps;
	}

	public static inline function sameFingerprint(left:HlSectionFingerprint, right:HlSectionFingerprint):Bool
		return left.first == right.first && left.second == right.second && left.third == right.third
			&& left.fourth == right.fourth;

	static inline function finishFingerprint(d:WideDigest):HlSectionFingerprint {
		d.finish();
		return {
			first: d.first,
			second: d.second,
			third: d.third,
			fourth: d.fourth
		};
	}

	/**
	 * 128-bit digest of every declaration, native, class id, typed-interface entry, non-null field and argument, lifetime group, and
	 * setting.
	 */
	public static function computeDeclarationsDigest(program:IrProgram, runtimeEnums:Array<IrEnum>,
			runtimeNatives:Array<IrNative>, cCallNatives:Array<IrNative>,
			typedEntries:Map<String, Array<IrObjectMethod>>, settings:String,
			lifetimeGroupOf:String->Null<String>,
			?nonNullFields:compiler.ir.analysis.IrNonNullFields):HlSectionFingerprint {
		var d = new WideDigest();
		d.string("lazy-global-uses-v2"); // Older manifests omitted returnsNonNull/isNonNullGlobal.
		d.string(settings);
		d.int(program.enums.length);
		for (e in program.enums) {
			d.string(e.name);
			d.bool(e.isRecursive == true);
			d.bool(e.inlineStorage != null);
			d.string(e.inlineStorage == null ? "" : Std.string(e.inlineStorage));
			var group = lifetimeGroupOf(e.name);
			d.string(group == null ? "" : group);
			d.int(e.cases.length);
			for (c in e.cases) {
				d.string(c.name);
				digestTypes(d, c.params);
			}
		}
		d.int(runtimeEnums.length);
		for (e in runtimeEnums)
			d.string(e.name);
		d.int(program.interfaces.length);
		for (iface in program.interfaces) {
			d.string(iface.name);
			digestNames(d, iface.bases);
			d.int(iface.methods.length);
			for (m in iface.methods) {
				d.string(m.name);
				digestTypes(d, m.arguments);
				digestType(d, m.result);
			}
		}
		var classIds = program.classIds.ids;
		d.int(program.objects.length);
		for (obj in program.objects) {
			d.string(obj.name);
			d.bool(obj.isValue);
			d.string(obj.base == null ? "" : Std.string(obj.base));
			d.bool(obj.base != null);
			var cid = classIds.get(obj.name);
			d.int(cid == null ? -1 : cid);
			var group = lifetimeGroupOf(obj.name);
			d.string(group == null ? "" : group);
			var nl = obj.nativeLayout;
			if (nl == null)
				d.int(0);
			else {
				d.int(1);
				d.string(nl.target);
				d.int(nl.size);
				d.int(nl.alignment);
			}
			digestNames(d, obj.interfaces);
			d.int(obj.fields.length);
			for (f in obj.fields) {
				d.string(f.name);
				digestType(d, f.type);
				var fl = f.nativeLayout;
				if (fl == null)
					d.int(0);
				else {
					d.int(1);
					d.int(fl.offset);
					d.int(fl.size);
					d.int(fl.alignment);
					d.bool(fl.signed);
					d.bool(fl.inlineRecord);
				}
			}
			d.int(obj.methods.length);
			for (m in obj.methods) {
				d.string(m.name);
				d.string(m.functionName.name);
			}
			if (nonNullFields != null)
				digestNames(d, nonNullFields.namesOf(obj.name));
			else
				d.int(-1);
		}
		// The arguments and return values known non-null, by function, in program order.
		if (nonNullFields != null)
			for (fn in program.functions) {
				var symId = fn.symbol.symbolId();
				var proven = nonNullFields.argumentsOfId(symId);
				var nonNullReturn = nonNullFields.returnsNonNullId(symId);
				if (proven.length > 0 || nonNullReturn) {
					d.string(fn.name);
					d.bool(nonNullReturn);
					d.int(proven.length);
					for (index in proven)
						d.int(index);
				}
			}
		d.int(-1);
		d.int(program.staticFields.length);
		for (sf in program.staticFields) {
			d.string(sf.name);
			digestType(d, sf.type);
			d.bool(nonNullFields != null
				&& nonNullFields.isNonNullGlobalId(compiler.core.Symbol.SymbolTable.intern(sf.name)));
		}
		digestNatives(d, runtimeNatives);
		digestNatives(d, cCallNatives);
		d.int(program.cNatives.length);
		for (cn in program.cNatives) {
			d.string(cn.name);
			d.string(cn.library);
			d.string(cn.symbol);
			d.string(cn.signature);
			d.string(cn.pointerOwnership);
			d.string(cn.pointerRelease == null ? "" : cn.pointerRelease);
			d.string(cn.pointerLength == null ? "" : cn.pointerLength);
			d.bool(cn.pointerNullable);
			d.bool(cn.blocking);
			d.int(cn.pointerSize == null ? 0 : cn.pointerSize);
			var fr = cn.fixedResult;
			if (fr == null)
				d.int(0);
			else {
				d.int(1);
				d.int(fr.size);
				d.int(fr.alignment);
				d.bool(fr.pointerFree);
			}
			digestTypes(d, cn.arguments);
			digestType(d, cn.result);
			d.int(cn.argumentModes.length);
			for (mode in cn.argumentModes)
				digestArgumentMode(d, mode);
		}
		var entryKeys = [for (key in typedEntries.keys()) key];
		entryKeys.sort(Reflect.compare);
		d.int(entryKeys.length);
		for (key in entryKeys) {
			d.string(key);
			var methods = typedEntries.get(key);
			if (methods == null)
				d.int(0);
			else {
				d.int(methods.length);
				for (m in methods) {
					d.string(m.name);
					d.string(m.functionName.name);
				}
			}
		}
		return finishFingerprint(d);
	}

	/** 128-bit digest of declaration ownership and module path set (everything `HlSectionWriter.declaringModule` reads). */
	public static function computeHomesDigest(declarations:DeclarationOwners,
			modules:Map<String, Int>):HlSectionFingerprint {
		var d = new WideDigest();
		var declNames = [for (name => _ in declarations) name];
		declNames.sort(Reflect.compare);
		d.int(declNames.length);
		for (name in declNames) {
			d.string(name);
			var owner = declarations.get(name);
			d.string(owner == null ? "" : owner);
		}
		var modNames = [for (name in modules.keys()) name];
		modNames.sort(Reflect.compare);
		d.int(modNames.length);
		for (name in modNames)
			d.string(name);
		return finishFingerprint(d);
	}

	/** 128-bit digest of the entry point and the exact ordered list of function names and HL-visible signatures. */
	public static function computeFunctionLayoutDigest(program:IrProgram):HlSectionFingerprint {
		var d = new WideDigest();
		d.string(program.entryPoint);
		d.int(program.functions.length);
		for (fn in program.functions) {
			d.string(fn.name);
			d.int(fn.arguments.length);
			for (arg in fn.arguments)
				digestType(d, arg.type);
			digestType(d, fn.result);
		}
		return finishFingerprint(d);
	}

	static function digestNatives(d:WideDigest, natives:Array<IrNative>):Void {
		d.int(natives.length);
		for (n in natives) {
			d.string(n.name);
			d.string(n.library);
			d.string(n.symbol);
			digestTypes(d, n.arguments);
			digestType(d, n.result);
			var deps = n.generatedFunctionDependencies;
			if (deps == null)
				d.int(0);
			else
				digestNames(d, deps);
		}
	}

	static function digestArgumentMode(d:WideDigest, mode:IrCNativeArgumentMode):Void
		switch mode {
			case Value: d.int(0);
			case BytesSize: d.int(1);
			case Output: d.int(2);
			case InputOutput: d.int(3);
			case BytesInput(n):
				d.int(4);
				d.int(n);
			case BytesOutput(n):
				d.int(5);
				d.int(n);
			case BytesInputOutput(n):
				d.int(6);
				d.int(n);
			case FixedInput(size, alignment, free):
				d.int(7);
				d.int(size);
				d.int(alignment);
				d.bool(free);
			case FixedValue(size, alignment, free):
				d.int(8);
				d.int(size);
				d.int(alignment);
				d.bool(free);
			case FixedOutput(size, alignment, free):
				d.int(9);
				d.int(size);
				d.int(alignment);
				d.bool(free);
			case FixedInputOutput(size, alignment, free):
				d.int(10);
				d.int(size);
				d.int(alignment);
				d.bool(free);
		}

	static function digestNames(d:WideDigest, names:Array<String>):Void {
		d.int(names.length);
		for (name in names)
			d.string(name);
	}

	static function digestTypes(d:WideDigest, types:Array<IrType>):Void {
		d.int(types.length);
		for (t in types)
			digestType(d, t);
	}

	static function digestType(d:WideDigest, type:IrType):Void
		switch type {
			case Void: d.int(0);
			case I32: d.int(1);
			case I64: d.int(2);
			case Bool: d.int(3);
			case F32: d.int(4);
			case F64: d.int(5);
			case Bytes: d.int(6);
			case I8: d.int(7);
			case U8: d.int(8);
			case I16: d.int(9);
			case U16: d.int(10);
			case U32: d.int(11);
			case U64: d.int(12);
			case RawPtr: d.int(13);
			case ManagedBytes: d.int(14);
			case Dyn: d.int(15);
			case SharedRef: d.int(27);
			case Nullable(element):
				d.int(16);
				digestType(d, element);
			case TypeRef: d.int(17);
			case Array(element):
				d.int(18);
				digestType(d, element);
			case Enum(nameSym): var name = nameSym.name();
				d.int(19);
				d.string(name);
			case EnumTag(nameSym): var name = nameSym.name();
				d.int(20);
				d.string(name);
			case Obj(nameSym): var name = nameSym.name();
				d.int(21);
				d.string(name);
			case Abstract(nameSym): var name = nameSym.name();
				d.int(22);
				d.string(name);
			case Virtual(nameSym): var name = nameSym.name();
				d.int(23);
				d.string(name);
			case Iterator(element):
				d.int(24);
				digestType(d, element);
			case Function(arguments, result):
				d.int(25);
				digestTypes(d, arguments);
				digestType(d, result);
			case Structure(nameSym): var name = nameSym.name();
				d.int(26);
				d.string(name);
		}

	public static function write(manifest:HlSectionManifest, table:IrFunctionTable, output:QueryStoreWriter):Void {
		output.text(manifest.format);
		output.flag(manifest.hasDebug);
		output.flag(manifest.spans);
		writeFingerprint(manifest.declarationsDigest, output);
		writeFingerprint(manifest.homesDigest, output);
		writeFingerprint(manifest.functionLayoutDigest, output);
		output.int(manifest.entrySection);
		output.text(manifest.entryFunction);
		output.count(manifest.sources.length);
		for (fn in manifest.sources)
			output.int(table.numberOf(fn));
		output.count(manifest.sections.length);
		for (section in manifest.sections) {
			output.text(section.path);
			output.count(section.ownedFunctions.length);
			for (pos in section.ownedFunctions)
				output.int(pos);
			output.count(section.nativeOrder.length);
			for (nativeKey in section.nativeOrder)
				output.text(nativeKey);
			output.count(section.files.length);
			for (hash in section.files)
				output.scalar(hash);
			output.count(section.filePaths.length);
			for (path in section.filePaths)
				output.text(path);
			output.count(section.snapshotHashes.length);
			for (hash in section.snapshotHashes)
				output.scalar(hash);
			output.count(section.lazyGlobals.length);
			for (globalName in section.lazyGlobals)
				output.text(globalName);
		}
		var modNames = [for (name in manifest.moduleHashes.keys()) name];
		modNames.sort(Reflect.compare);
		output.count(modNames.length);
		for (name in modNames) {
			output.text(name);
			output.scalar(manifest.moduleHashes.get(name) ?? 0);
		}
	}

	public static function read(table:IrFunctionTable, input:QueryStoreReader):Null<HlSectionManifest> {
		var format = input.text();
		if (format.length == 0)
			return null;
		var hasDebug = input.flag(),
			spans = input.flag(),
			declarationsDigest = readFingerprint(input),
			homesDigest = readFingerprint(input),
			functionLayoutDigest = readFingerprint(input),
			entrySection = input.int(),
			entryFunction = input.text(),
			sourceCount = input.count();
		var sources:Array<IrFunction> = [for (_ in 0...sourceCount) table.loadedAt(input.int())];
		var sectionCount = input.count();
		var sections:Array<HlManifestSection> = [];
		var functionHomes:Array<Int> = [for (_ in 0...sourceCount) 0];
		for (id in 0...sectionCount) {
			var path = input.text(),
				ownedCount = input.count(),
				ownedFunctions:Array<Int> = [for (_ in 0...ownedCount) {
					var pos = input.int();
					functionHomes[pos] = id;
					pos;
				}],
					nativeCount = input.count(),
					nativeOrder:Array<String> = [for (_ in 0...nativeCount) input.text()],
					fileCount = input.count(),
					files:Array<Int> = [for (_ in 0...fileCount) input.scalar()],
					pathCount = input.count(),
					filePaths:Array<String> = [for (_ in 0...pathCount) input.text()],
					snapCount = input.count(),
					snapshotHashes:Array<Int> = [for (_ in 0...snapCount) input.scalar()],
					lazyGlobalCount = input.count(),
					lazyGlobals:Array<String> = [for (_ in 0...lazyGlobalCount) input.text()];
			sections.push({
				path: path,
				ownedFunctions: ownedFunctions,
				nativeOrder: nativeOrder,
				files: files,
				filePaths: filePaths,
				snapshotHashes: snapshotHashes,
				lazyGlobals: lazyGlobals
			});
		}
		var modCount = input.count(), moduleHashes:Map<String, Int> = [];
		for (_ in 0...modCount) {
			var name = input.text();
			moduleHashes.set(name, input.scalar());
		}
		return new HlSectionManifest(format, hasDebug, spans, declarationsDigest, homesDigest, functionLayoutDigest,
			entrySection, entryFunction, sources, functionHomes, sections, moduleHashes);
	}

	static inline function writeFingerprint(fp:HlSectionFingerprint, output:QueryStoreWriter):Void {
		output.scalar(fp.first);
		output.scalar(fp.second);
		output.scalar(fp.third);
		output.scalar(fp.fourth);
	}

	static inline function readFingerprint(input:QueryStoreReader):HlSectionFingerprint
		return {
			first: input.scalar(),
			second: input.scalar(),
			third: input.scalar(),
			fourth: input.scalar()
		};
}
