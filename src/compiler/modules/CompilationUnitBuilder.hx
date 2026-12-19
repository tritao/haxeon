package compiler.modules;

import compiler.compilation.SessionState;
import compiler.core.Paths;
import compiler.ir.codec.IrBodyCodec;
import compiler.modules.CompilationUnitArtifact.CompilationUnitImplementation;
import compiler.modules.CompilationUnitArtifact.CompilationUnitInterface;
import compiler.modules.CompilationUnitArtifact.CompilationUnitTables;
import compiler.modules.CompilationUnitArtifact.ExportedModuleInterface;
import compiler.modules.CompilationUnitArtifact.ExportedSignature;
import compiler.modules.CompilationUnitArtifact.NamedBlob;
import compiler.modules.CompilationUnitArtifact.NamedDigest;
import compiler.modules.CompilationUnitArtifact.ProviderEntry;
import compiler.modules.CompilationUnitArtifact.RequiredNativeEntry;
import compiler.modules.CompilationUnitArtifact.RootEntry;
import compiler.modules.CompilationUnitArtifact.RootKind;
import compiler.modules.CompilationUnitArtifact.UnitDependencyInterface;
import compiler.modules.CompilationUnitArtifact.UnitDigest;
import compiler.query.Digest;
import compiler.query.WideDigest;
import compiler.semantic.SemanticSignature;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedNative;
import compiler.types.TypedDeclarations.ModuleTypedDeclarations;
import haxe.io.Bytes;
import haxe.io.Path;
import portable.io.ByteSink;
import sys.FileSystem;
import sys.io.File;

/** Result of scanning one package unit's source root(s) for its digest, module names, and referenced dependency packages. */
typedef PackageUnitScan = {
	final sourceDigest:UnitDigest;
	final moduleNames:Array<String>;
	final dependencies:Array<String>;
}

/** Configuration describing which compilation unit to capture or look up (ADR 0005 §2–§3). */
typedef CompilationUnitSpec = {
	final unitName:String;
	final compilerVersion:String;
	final targetProfileKey:String;
	final optionsKey:String;
	final dependencyInterfaces:Array<UnitDependencyInterface>;

	/**
	 * Optional precomputed source digest (e.g. over an entire package/stdlib directory root).
	 * When omitted during `capture`, computed from the selected `ModuleState`s in `SessionState`.
	 */
	final ?sourceDigest:UnitDigest;

	/**
	 * Optional predicate selecting which modules in `SessionState.modules` belong to this unit.
	 * Defaults to `CompilationUnitBuilder.packageCodeFilter()`.
	 */
	final ?moduleFilter:ModuleState->Bool;
}

/**
 * Captures a compiled package or standard-library unit from a `SessionState` into a deterministic,
 * persistent `CompilationUnitArtifact` and stores it into `CompilationUnitCache` (ADR 0005 Migration Step 2).
 *
 * The exported interface section (`CompilationUnitInterface`) is derived purely from canonical outlines,
 * declaration headers, exported signatures, generic definitions, inline bodies, and pass summaries —
 * never from non-inline function bodies or source byte offsets — so implementation-only edits preserve
 * `interfaceDigest` and keep dependent units' cache keys valid.
 */
class CompilationUnitBuilder {
	/** Reserved implementation blob key carrying the unit's self-contained `QueryStore` segment. */
	public static inline final QUERY_SEGMENT_BLOB = "__hxcu_query_segment__";

	static inline final SOURCES_DOMAIN = "HXCU-SOURCES-V1";
	public static inline final STORE_IDENTITY_PREFIX = "HXCU-UNIT-STORE-V1:";

	/** Canonical `QueryStore` identity string for a compilation unit's persisted segment. */
	public static function storeIdentityFor(unitName:String, compilerVersion:String, targetProfileKey:String,
			optionsKey:String):String
		return STORE_IDENTITY_PREFIX + unitName + "\n" + compilerVersion + "\n" + targetProfileKey + "\n" + optionsKey;

	/** Filter selecting standard library modules (`SourceFile.isStandardLibrarySource`). */
	public static function stdlibFilter():ModuleState->Bool
		return module -> module.source.isStandardLibrarySource;

	/** Filter selecting all package-code modules (standard library and `--dependency-root` packages). */
	public static function packageCodeFilter():ModuleState->Bool
		return module -> module.packageCode;

	/** Filter selecting modules belonging to package `prefix` (exact match or `prefix.*`). */
	public static function packagePrefixFilter(prefix:String):ModuleState->Bool {
		var dotPrefix = prefix + ".";
		return module -> module.name == prefix || StringTools.startsWith(module.name, dotPrefix);
	}

	/** Filter selecting modules whose name is in `names`. */
	public static function moduleNamesFilter(names:Array<String>):ModuleState->Bool {
		var allowed:Map<String, Bool> = [for (name in names) name => true];
		return module -> allowed.exists(module.name);
	}

	/** Filter selecting modules matching any predicate in `filters`. */
	public static function combineFilters(filters:Array<ModuleState->Bool>):ModuleState->Bool {
		var copy = filters.copy();
		return module -> {
			for (filter in copy)
				if (filter(module))
					return true;
			return false;
		};
	}

	/** Computes a deterministic 128-bit source digest over `modules`, sorted by module name. */
	public static function computeSourceDigest(modules:Array<ModuleState>):UnitDigest {
		var sorted = modules.copy();
		sorted.sort((left, right) -> Reflect.compare(left.name, right.name));
		var digest = new WideDigest();
		digest.string(SOURCES_DOMAIN);
		digest.int(sorted.length);
		for (mod in sorted) {
			digest.string(mod.name);
			digest.int(mod.source.contentHash());
			digest.int(mod.source.secondContentHash());
			digest.int(mod.source.byteLength);
		}
		digest.finish();
		return UnitDigest.ofWideDigest(digest);
	}

	/**
	 * Computes the exact same 128-bit source digest as `computeSourceDigest`, directly from raw
	 * `(name, text)` pairs without needing a `Compiler` or `ModuleState`.
	 */
	public static function computeSourceDigestFromTexts(entries:Array<{name:String, text:String}>):UnitDigest {
		var hashed:Array<{name:String, first:Int, second:Int, length:Int}> = [];
		var h = new SourceHasher();
		for (entry in entries) {
			h.hashBytes(Bytes.ofString(entry.text));
			hashed.push({name: entry.name, first: h.first, second: h.second, length: h.length});
		}
		return finishHashedSources(hashed);
	}

	/**
	 * Computes the deterministic source digest of all `.hx` module files under `rootPath` (excluding
	 * `import.hx`), optionally scoped under `packagePrefix`. Returns a valid empty-set digest if
	 * `rootPath` does not exist.
	 */
	public static function computeSourceDigestFromDirectory(rootPath:String, ?packagePrefix:String):UnitDigest {
		var entries:Array<{name:String, first:Int, second:Int, length:Int}> = [];
		var seen:Map<String, Bool> = [];
		collectDirectorySources(rootPath, packagePrefix, entries, seen, null, null);
		return finishHashedSources(entries);
	}

	/**
	 * Computes the deterministic source digest across multiple `roots` belonging to one package unit,
	 * optionally scoped under `packagePrefix`.
	 */
	public static function computeSourceDigestFromDirectories(roots:Array<String>,
			?packagePrefix:String):UnitDigest {
		return scanPackageUnit(roots, packagePrefix, null).sourceDigest;
	}

	/**
	 * Scans all `.hx` files across `roots` in a single pass, returning the deterministic `sourceDigest`,
	 * sorted `moduleNames`, and sorted unique `dependencies` (names from `candidatePackages` referenced
	 * as `<pkg>.` at identifier boundaries in the scanned sources).
	 */
	public static function scanPackageUnit(roots:Array<String>, ?packagePrefix:String,
			?candidatePackages:Map<String, Bool>):PackageUnitScan {
		var entries:Array<{name:String, first:Int, second:Int, length:Int}> = [];
		var seen:Map<String, Bool> = [];
		var referenced:Map<String, Bool> = [];
		var sortedRoots = roots.copy();
		sortedRoots.sort(Reflect.compare);
		for (rootPath in sortedRoots)
			collectDirectorySources(rootPath, packagePrefix, entries, seen, candidatePackages, referenced);
		var moduleNames = [for (entry in entries) entry.name];
		moduleNames.sort(Reflect.compare);
		var dependencies = [for (dep in referenced.keys()) dep];
		dependencies.sort(Reflect.compare);
		return {
			sourceDigest: finishHashedSources(entries),
			moduleNames: moduleNames,
			dependencies: dependencies
		};
	}

	/**
	 * Computes the deterministic source digest for the standard library at `stdlibPath` (including
	 * its `compat/` compatibility root and sibling `lib/portable` root when present, matching
	 * `ModuleSourceLoader.addStandardLibraryRoot` and `addPortableLibraryRoot`).
	 */
	public static function computeStdlibSourceDigest(stdlibPath:String):UnitDigest
		return scanStdlib(stdlibPath, null, false).sourceDigest;

	/**
	 * The standard library's source digest (`computeStdlibSourceDigest`) and the names of its modules, sorted.
	 * When `loadedModules` is provided, already-loaded standard library modules reuse their cached `SourceFile`
	 * hashes instead of re-reading and re-hashing those files from disk.
	 */
	public static function scanStdlib(stdlibPath:String, ?loadedModules:Map<String, ModuleState>,
			includeModuleNames:Bool = true):{
				sourceDigest:UnitDigest,
				moduleNames:Array<String>
			} {
		var entries:Array<{name:String, first:Int, second:Int, length:Int}> = [];
		var seen:Map<String, Bool> = [];
		var trimmed = trimTrailingSlashes(stdlibPath);
		var compat = trimmed + "/compat";
		var hasCompat = FileSystem.exists(compat) && FileSystem.isDirectory(compat);
		var hasher = new SourceHasher();
		collectDirectorySources(trimmed, null, entries, seen, null, null, hasCompat ? compat : null, loadedModules,
			hasher);
		if (hasCompat)
			collectDirectorySources(compat, null, entries, seen, null, null, null, loadedModules, hasher);
		var portable = Path.join([Path.directory(trimmed), "lib", "portable"]);
		if (FileSystem.exists(portable) && FileSystem.isDirectory(portable))
			collectDirectorySources(trimTrailingSlashes(portable), null, entries, seen, null, null, null,
				loadedModules, hasher);
		entries.sort((left, right) -> Reflect.compare(left.name, right.name));
		var moduleNames = includeModuleNames ? [for (entry in entries) entry.name] : [];
		return {sourceDigest: finishSortedHashedSources(entries), moduleNames: moduleNames};
	}

	/**
	 * Captures a complete, deterministic `CompilationUnitArtifact` from `state` for `spec`.
	 */
	public static function capture(state:SessionState, spec:CompilationUnitSpec):CompilationUnitArtifact {
		var filter = spec.moduleFilter ?? packageCodeFilter();
		var unitModules:Array<ModuleState> = [];
		for (name => mod in state.modules)
			if (name != SharedHelperModule.NAME && filter(mod))
				unitModules.push(mod);
		unitModules.sort((left, right) -> Reflect.compare(left.name, right.name));

		var sourceDigest = spec.sourceDigest ?? computeSourceDigest(unitModules);
		var moduleDecls = indexModuleDeclarations(unitModules, state.typedDeclarations);
		var unitInterface = buildInterface(state, unitModules, moduleDecls);
		var tables = buildTables(state, unitModules, moduleDecls);

		var storeIdentity = storeIdentityFor(spec.unitName, spec.compilerVersion, spec.targetProfileKey,
			spec.optionsKey);
		var segmentBytes = state.storedModules.saveUnitSegment(state, storeIdentity,
			mod -> mod.name == SharedHelperModule.NAME || filter(mod));
		var implementation = CompilationUnitImplementation.fromSegment(QUERY_SEGMENT_BLOB, segmentBytes);

		return CompilationUnitArtifact.create(spec.unitName, spec.compilerVersion, spec.targetProfileKey,
			spec.optionsKey, sourceDigest, spec.dependencyInterfaces, unitInterface, implementation, tables);
	}

	/** Captures the compilation unit artifact for `spec` and atomically stores it into `cache`. */
	public static function captureAndStore(cache:CompilationUnitCache, state:SessionState,
			spec:CompilationUnitSpec):CompilationUnitArtifact {
		var artifact = capture(state, spec);
		cache.store(artifact);
		return artifact;
	}

	/**
	 * Builds the deterministic `CompilationUnitInterface` for `unitModules`.
	 * Only canonical outlines, declaration headers, exported signatures, generic definitions,
	 * inline bodies, and pass summaries are included — never non-inline function bodies or spans.
	 */
	public static function buildInterface(state:SessionState,
			unitModules:Array<ModuleState>,
			?indexedDeclarations:Array<Null<ModuleTypedDeclarations>>):CompilationUnitInterface {
		var exportedModules:Array<ExportedModuleInterface> = [];
		var genericDefinitions:Array<NamedBlob> = [];
		var inlineBodies:Array<NamedBlob> = [];
		var unitUnitNames:Map<String, Bool> = [];
		var resolvedDecls = indexedDeclarations ?? indexModuleDeclarations(unitModules, state.typedDeclarations);

		var outlineSink = new ByteSink();
		var digest = new WideDigest();
		for (modIndex in 0...unitModules.length) {
			var mod = unitModules[modIndex];
			var outline = mod.outline;
			var outlineBytes = encodeOutline(outline, outlineSink);
			digest.reset();
			digest.bytes(outlineBytes);
			digest.finish();
			var outlineDigest = UnitDigest.ofWideDigest(digest);

			var declarationDigests:Array<NamedDigest> = [];
			var signatures:Array<ExportedSignature> = [];
			var seenSignatures:Map<String, Bool> = [];

			var moduleDecls = resolvedDecls[modIndex];
			if (moduleDecls == null)
				moduleDecls = mod.typedDeclarations;

			if (moduleDecls != null) {
				for (cls in moduleDecls.classes) {
					var clsDesc = describeClass(cls, signatures, seenSignatures);
					declarationDigests.push({name: cls.name, digest: digestString(digest, clsDesc)});
					var params = cls.genericParameters;
					if (params != null && params.length > 0)
						genericDefinitions.push({name: cls.name, bytes: Bytes.ofString(clsDesc)});
				}
				for (en in moduleDecls.enums) {
					var enDesc = describeEnum(en);
					declarationDigests.push({name: en.name, digest: digestString(digest, enDesc)});
					for (caseDecl in en.cases) {
						var caseKey = en.name + "." + caseDecl.name;
						if (!seenSignatures.exists(caseKey)) {
							seenSignatures.set(caseKey, true);
							signatures.push({name: caseKey, signature: describeTypeTuple(caseDecl.params, ", ")});
						}
					}
				}
				for (iface in moduleDecls.interfaces) {
					var ifaceDesc = describeInterface(iface);
					declarationDigests.push({name: iface.name, digest: digestString(digest, ifaceDesc)});
					for (method in iface.methods) {
						var methodKey = iface.name + "." + method.name;
						if (!seenSignatures.exists(methodKey)) {
							seenSignatures.set(methodKey, true);
							signatures.push({
								name: methodKey,
								signature: describeTypeTuple(method.arguments, ", ") + " -> "
									+ SemanticSignature.type(method.result)
							});
						}
					}
				}
				for (nat in moduleDecls.natives) {
					var natDesc = describeNative(nat);
					declarationDigests.push({name: nat.name, digest: digestString(digest, natDesc)});
					if (!seenSignatures.exists(nat.name)) {
						seenSignatures.set(nat.name, true);
						signatures.push({name: nat.name, signature: natDesc});
					}
				}
			}

			// Include module-level functions and inline bodies from the module's typed units.
			var unitNames = [for (uName in mod.units.all.keys()) uName];
			unitNames.sort(Reflect.compare);
			for (uName in unitNames) {
				unitUnitNames.set(uName, true);
				var unit = mod.units.get(uName);
				if (unit == null)
					continue;
				var typed = unit.typed;
				if (typed == null)
					continue;
				// Skip compiler-generated internal helpers from the exported signature list unless they are inline.
				if (typed.span.generatedReason == null && !seenSignatures.exists(typed.name)) {
					seenSignatures.set(typed.name, true);
					var sig = describeFunctionSignature(typed);
					signatures.push({name: typed.name, signature: sig});
					declarationDigests.push({name: typed.name, digest: digestString(digest, sig)});
				}
				if (typed.isInline == true) {
					var ir = unit.ir;
					var bodyKey = ir != null ? IrBodyCodec.codeFingerprint(ir) : describeFunctionSignature(typed);
					inlineBodies.push({name: typed.name, bytes: Bytes.ofString(bodyKey)});
				}
			}

			// Include any recorded inferred declaration-type digests for this module.
			var record = mod.sessionRecord;
			if (record != null) {
				var declKeys = [for (k in record.declarationTypeDigests.keys()) k];
				declKeys.sort(Reflect.compare);
				for (k in declKeys) {
					var val = record.declarationTypeDigests.get(k);
					if (val != null && !seenSignatures.exists(k)) {
						var nonNullVal:String = val;
						seenSignatures.set(k, true);
						signatures.push({name: k, signature: nonNullVal});
					}
				}
			}

			exportedModules.push({
				moduleName: mod.name,
				outlineDigest: outlineDigest,
				declarationDigests: declarationDigests,
				signatures: signatures,
				outlineBytes: outlineBytes
			});
		}

		// Export pass summaries (purity and no-return facts) scoped to this unit's functions.
		var passSummaries:Array<NamedBlob> = [];
		var pureList = [for (fn in state.purity.sortedPureKeys()) if (unitUnitNames.exists(fn)) fn];
		if (pureList.length > 0)
			passSummaries.push({name: "purity", bytes: Bytes.ofString(pureList.join("\n"))});
		var noReturnList = [for (fn in state.purity.sortedNoReturnKeys()) if (unitUnitNames.exists(fn)) fn];
		if (noReturnList.length > 0)
			passSummaries.push({name: "no-return", bytes: Bytes.ofString(noReturnList.join("\n"))});

		return new CompilationUnitInterface(exportedModules, genericDefinitions, inlineBodies, passSummaries);
	}

	/** Builds the deterministic `CompilationUnitTables` (providers, roots, required natives, runtime modules). */
	public static function buildTables(state:SessionState, unitModules:Array<ModuleState>,
			?indexedDeclarations:Array<Null<ModuleTypedDeclarations>>):CompilationUnitTables {
		var providers:Array<ProviderEntry> = [];
		var roots:Array<RootEntry> = [];
		var requiredNatives:Array<RequiredNativeEntry> = [];
		var runtimeSet:Map<String, Bool> = [];
		var unitModuleSet:Map<String, Bool> = [for (m in unitModules) m.name => true];
		var resolvedDecls = indexedDeclarations ?? indexModuleDeclarations(unitModules, state.typedDeclarations);

		for (modIndex in 0...unitModules.length) {
			var mod = unitModules[modIndex];
			var outline = mod.outline;
			var moduleDecls = resolvedDecls[modIndex];
			if (moduleDecls == null)
				moduleDecls = mod.typedDeclarations;
			if (moduleDecls != null) {
				for (nat in moduleDecls.natives)
					requiredNatives.push({name: nat.name, library: nat.library, symbol: nat.symbol});
			}
			if (outline != null) {
				for (dep in outline.dependencies)
					if (!unitModuleSet.exists(dep))
						runtimeSet.set(dep, true);
			}
			for (uName => unit in mod.units.all) {
				var typed = unit.typed;
				if (typed == null)
					continue;
				if (typed.isKept == true)
					roots.push({kind: RootKind.Keep, symbol: uName});
				if (typed.isExposed == true)
					roots.push({kind: RootKind.Expose, symbol: uName});
				if (StringTools.endsWith(uName, ".__init__") || uName == "__init__")
					roots.push({kind: RootKind.StaticInitializer, symbol: uName});
				var provider = parseProvider(uName);
				if (provider != null)
					providers.push(provider);
			}
		}

		var runtimeModules = [for (name in runtimeSet.keys()) name];
		return new CompilationUnitTables(providers, roots, requiredNatives, runtimeModules);
	}

	static function parseProvider(unitName:String):Null<ProviderEntry> {
		if (StringTools.startsWith(unitName, "$eq:"))
			return {typeName: unitName.substr(4), operation: "eq"};
		if (StringTools.startsWith(unitName, "$hash:"))
			return {typeName: unitName.substr(6), operation: "hash"};
		if (StringTools.startsWith(unitName, "$toString:"))
			return {typeName: unitName.substr(10), operation: "toString"};
		if (StringTools.startsWith(unitName, "$compare:"))
			return {typeName: unitName.substr(9), operation: "compare"};
		if (StringTools.startsWith(unitName, "$enum-")) {
			var sep = unitName.indexOf(":");
			if (sep > 6)
				return {typeName: unitName.substr(sep + 1), operation: unitName.substr(1, sep - 1)};
		}
		return null;
	}

	static function encodeOutline(outline:Null<ModuleOutline>, sink:ByteSink):Bytes {
		if (outline == null)
			return Bytes.alloc(0);
		writeStringList(sink, outline.dependencies);
		sink.writeInt32(outline.resolutionReads.length);
		for (read in outline.resolutionReads)
			sink.writeInt32(read);
		writeStringList(sink, outline.classes);
		writeStringList(sink, outline.resolvableClasses);
		writeStringList(sink, outline.resolvableEnums);
		sink.writeLengthPrefixedString(outline.entryPoint);
		sink.writeLengthPrefixedString(outline.offeredKey);
		var nameDigest = new Digest();
		outline.nameParts.feed(nameDigest);
		sink.writeInt32(nameDigest.first);
		sink.writeInt32(nameDigest.second);
		return sink.flattenAndReset();
	}

	static function writeStringList(sink:ByteSink, values:Array<String>):Void {
		sink.writeInt32(values.length);
		for (value in values)
			sink.writeLengthPrefixedString(value);
	}

	/** Build the class digest text and exported signatures from the same member descriptions. */
	static function describeClass(entry:TypedClass, signatures:Array<ExportedSignature>,
			seen:Map<String, Bool>):String {
		var buf = new StringBuf();
		buf.add("class ");
		buf.add(entry.name);
		var params = entry.genericParameters;
		if (params != null && params.length > 0) {
			buf.add("<");
			buf.add(params.join(","));
			buf.add(">");
		}
		if (entry.isValue)
			buf.add(" value");
		if (entry.isFlat)
			buf.add(" flat");
		if (entry.isPortable)
			buf.add(" portable");
		if (entry.isNativeValue)
			buf.add(" nativeValue");
		if (entry.isNullSafe == true)
			buf.add(" nullSafe");
		if (entry.base != null) {
			buf.add(" extends ");
			buf.add(entry.base);
		}
		if (entry.interfaces.length > 0) {
			var ifaces = entry.interfaces.copy();
			ifaces.sort(Reflect.compare);
			buf.add(" implements ");
			buf.add(ifaces.join(","));
		}
		var fieldDescs:Array<String> = [];
		for (field in entry.fields) {
			var key = entry.name + "." + field.name, signature = describeField(field);
			fieldDescs.push(field.name + ":" + signature);
			if (!seen.exists(key)) {
				seen.set(key, true);
				signatures.push({name: key, signature: signature});
			}
		}
		buf.add(" {");
		appendMembers(buf, fieldDescs);
		var methodDescs:Array<String> = [];
		for (method in entry.methods) {
			var signature = describeFunctionSignature(method);
			methodDescs.push(method.name + ":" + signature);
			if (!seen.exists(method.name)) {
				seen.set(method.name, true);
				signatures.push({name: method.name, signature: signature});
			}
		}
		buf.add("|");
		appendMembers(buf, methodDescs);
		buf.add("}");
		return buf.toString();
	}

	// Append in canonical order without materializing another copy of the whole member list.
	static function appendMembers(buf:StringBuf, members:Array<String>):Void {
		members.sort(Reflect.compare);
		for (i in 0...members.length) {
			if (i != 0)
				buf.add(";");
			buf.add(members[i]);
		}
	}

	static function describeField(field:TypedField):String {
		var buf = new StringBuf();
		if (field.isStatic) buf.add("S");
		if (field.isInline) buf.add("I");
		if (field.isFinal) buf.add("F");
		if (field.isDynamicMethod == true) buf.add("D");
		if (field.nullSafetyOff) buf.add("O");
		buf.add("(");
		buf.add(field.readAccess);
		buf.add(",");
		buf.add(field.writeAccess);
		buf.add("):");
		buf.add(SemanticSignature.type(field.type));
		return buf.toString();
	}

	static function describeFunctionSignature(fn:TypedFunction):String {
		var buf = new StringBuf();
		if (fn.isStatic) buf.add("S");
		if (fn.isConstructor) buf.add("C");
		if (fn.isInline == true) buf.add("I");
		if (fn.isNullSafe == true) buf.add("N");
		buf.add("(");
		for (i in 0...fn.arguments.length) {
			var arg = fn.arguments[i];
			if (i != 0) buf.add(",");
			if (arg.filledByCallee == true) buf.add("?");
			buf.add(SemanticSignature.type(arg.type));
		}
		buf.add(")->");
		buf.add(SemanticSignature.type(fn.result));
		return buf.toString();
	}

	static function describeEnum(entry:TypedEnum):String {
		var cases = [
			for (c in entry.cases)
				c.name + "(" + [for (p in c.params) SemanticSignature.type(p)].join(",") + ")"
		];
		return "enum " + entry.name + (entry.isRecursive == true ? " rec" : "")
			+ (entry.equatable == true ? " eq" : "") + (entry.hashable == true ? " hash" : "") + " {"
			+ cases.join(";") + "}";
	}

	static function describeInterface(entry:TypedInterface):String {
		var bases = entry.bases.copy();
		bases.sort(Reflect.compare);
		var methods = [
			for (m in entry.methods)
				m.name + "(" + [for (a in m.arguments) SemanticSignature.type(a)].join(",") + ")->"
				+ SemanticSignature.type(m.result)
		];
		methods.sort(Reflect.compare);
		return "interface " + entry.name + " extends " + bases.join(",") + " {" + methods.join(";") + "}";
	}

	static function describeNative(entry:TypedNative):String {
		var conv = switch entry.convention {
			case HashLinkNative: "hl";
			case CNative(sig, blocking): "c:" + sig + (blocking ? ":blocking" : "");
		};
		return "native " + entry.name + "@" + entry.library + ":" + entry.symbol + "[" + conv + "]("
			+ [for (a in entry.arguments) SemanticSignature.type(a)].join(",") + ")->"
			+ SemanticSignature.type(entry.result);
	}

	static function indexModuleDeclarations(unitModules:Array<ModuleState>,
			declarations:Null<compiler.types.TypedDeclarations>):Array<Null<ModuleTypedDeclarations>> {
		var count = unitModules.length;
		var result:Array<Null<ModuleTypedDeclarations>> = [for (_ in 0...count) null];
		if (declarations == null || count == 0)
			return result;
		var owners:Map<String, Array<Int>> = [];
		var perModuleClasses:Array<Null<Array<TypedClass>>> = [for (_ in 0...count) null];
		var perModuleEnums:Array<Null<Array<TypedEnum>>> = [for (_ in 0...count) null];
		var perModuleInterfaces:Array<Null<Array<TypedInterface>>> = [for (_ in 0...count) null];
		var perModuleNatives:Array<Null<Array<TypedNative>>> = [for (_ in 0...count) null];
		function registerOwner(declName:String, index:Int):Void {
			var list = owners.get(declName);
			if (list == null) {
				list = [index];
				owners.set(declName, list);
			} else if (list[list.length - 1] != index)
				list.push(index);
		}
		for (index in 0...count) {
			var mod = unitModules[index];
			var outline = mod.outline;
			if (outline == null)
				continue;
			perModuleClasses[index] = [];
			perModuleEnums[index] = [];
			perModuleInterfaces[index] = [];
			var declared:Map<String, Bool> = [];
			for (name in outline.classes) {
				declared.set(name, true);
				registerOwner(name, index);
			}
			for (alias in outline.nameParts.aliases) {
				declared.set(alias.declarationName, true);
				registerOwner(alias.declarationName, index);
			}
			for (name in outline.nameParts.privateTypes) {
				declared.set(name, true);
				registerOwner(name, index);
			}
			declared.set(mod.name, true);
			perModuleNatives[index] = declarations.nativesOf(declared);
		}
		for (entry in declarations.classes) {
			if (entry.specializationOrigin != null
				|| compiler.compilation.ModuleFunctionEdges.generatedTypeName(entry.name))
				continue;
			var indices = owners.get(entry.name);
			if (indices != null)
				for (index in indices) {
					var bucket = perModuleClasses[index];
					if (bucket != null)
						bucket.push(entry);
				}
		}
		for (entry in declarations.enums) {
			if (entry.specializationOrigin != null)
				continue;
			var indices = owners.get(entry.name);
			if (indices != null)
				for (index in indices) {
					var bucket = perModuleEnums[index];
					if (bucket != null)
						bucket.push(entry);
				}
		}
		for (entry in declarations.interfaces) {
			var indices = owners.get(entry.name);
			if (indices != null)
				for (index in indices) {
					var bucket = perModuleInterfaces[index];
					if (bucket != null)
						bucket.push(entry);
				}
		}
		for (index in 0...count) {
			var classes = perModuleClasses[index];
			var enums = perModuleEnums[index];
			var interfaces = perModuleInterfaces[index];
			var natives = perModuleNatives[index];
			if (classes != null && enums != null && interfaces != null && natives != null)
				result[index] = new ModuleTypedDeclarations(classes, enums, interfaces, natives);
		}
		return result;
	}

	static inline function digestString(digest:WideDigest, text:String):UnitDigest {
		digest.reset();
		digest.string(text);
		digest.finish();
		return UnitDigest.ofWideDigest(digest);
	}

	static function describeTypeTuple(types:Array<compiler.types.Type.CompilerType>, separator:String):String {
		var buf = new StringBuf();
		buf.add("(");
		for (i in 0...types.length) {
			if (i != 0)
				buf.add(separator);
			buf.add(SemanticSignature.type(types[i]));
		}
		buf.add(")");
		return buf.toString();
	}

	static function trimTrailingSlashes(path:String):String {
		var trimmed = path;
		while (trimmed.length > 1 && (StringTools.endsWith(trimmed, "/") || StringTools.endsWith(trimmed, "\\")))
			trimmed = trimmed.substr(0, trimmed.length - 1);
		return trimmed;
	}

	static function finishHashedSources(entries:Array<{name:String, first:Int, second:Int, length:Int}>):UnitDigest {
		var sorted = entries.copy();
		sorted.sort((left, right) -> Reflect.compare(left.name, right.name));
		return finishSortedHashedSources(sorted);
	}

	static function finishSortedHashedSources(sorted:Array<{name:String, first:Int, second:Int,
		length:Int}>):UnitDigest {
		var digest = new WideDigest();
		digest.string(SOURCES_DOMAIN);
		digest.int(sorted.length);
		for (entry in sorted) {
			digest.string(entry.name);
			digest.int(entry.first);
			digest.int(entry.second);
			digest.int(entry.length);
		}
		digest.finish();
		return UnitDigest.ofWideDigest(digest);
	}

	static function collectDirectorySources(rootPath:String, packagePrefix:Null<String>,
			out:Array<{name:String, first:Int, second:Int, length:Int}>, seen:Map<String, Bool>,
			candidatePackages:Null<Map<String, Bool>>, referenced:Null<Map<String, Bool>>,
			?skipDirectory:String, ?loadedModules:Map<String, ModuleState>, ?hasher:SourceHasher):Void {
		if (rootPath == "" || !FileSystem.exists(rootPath) || !FileSystem.isDirectory(rootPath))
			return;
		var visitedDirs:Map<String, Bool> = [];
		if (skipDirectory != null && FileSystem.exists(skipDirectory))
			visitedDirs.set(Paths.key(FileSystem.fullPath(skipDirectory)), true);
		walkDirectory(trimTrailingSlashes(rootPath), "", packagePrefix, out, seen, visitedDirs, candidatePackages,
			referenced, hasher ?? new SourceHasher(), loadedModules);
	}

	static function walkDirectory(directory:String, packageName:String, packagePrefix:Null<String>,
			out:Array<{name:String, first:Int, second:Int, length:Int}>, seen:Map<String, Bool>,
			visitedDirs:Map<String, Bool>, candidatePackages:Null<Map<String, Bool>>,
			referenced:Null<Map<String, Bool>>, hasher:SourceHasher,
			loadedModules:Null<Map<String, ModuleState>>):Void {
		var real = Paths.key(FileSystem.fullPath(directory));
		if (visitedDirs.exists(real))
			return;
		visitedDirs.set(real, true);
		var entries = FileSystem.readDirectory(directory);
		entries.sort(Reflect.compare);
		var prefix = packageName.length == 0 ? "" : packageName + ".";
		for (entry in entries) {
			if (entry != "import.hx" && StringTools.endsWith(entry, ".hx")) {
				var full = directory + "/" + entry;
				if (FileSystem.isDirectory(full))
					continue;
				var stem = entry.substr(0, entry.length - 3);
				if (!isModuleIdentifier(stem))
					continue;
				var relative = prefix + stem;
				// Under a package-scoped root a file is the module its package declaration names (`ModulePath.inPackageRoot`).
				var scope = packagePrefix != null && packagePrefix != "" && relative != packagePrefix
					&& !StringTools.startsWith(relative, packagePrefix + ".") ? packagePrefix : null;
				if (scope == null && candidatePackages == null && loadedModules != null) {
					var loaded = loadedModules.get(relative);
					if (loaded != null && loaded.source.isStandardLibrarySource) {
						if (seen.exists(relative))
							continue;
						seen.set(relative, true);
						out.push({
							name: relative,
							first: loaded.source.contentHash(),
							second: loaded.source.secondContentHash(),
							length: loaded.source.byteLength
						});
						continue;
					}
				}
				var bytes = scope != null
					|| (candidatePackages != null && referenced != null) ? File.getBytes(full) : null;
				var moduleName = scope != null && bytes != null ? ModulePath.inPackageRoot(relative, scope,
					ModulePath.declaredPackage(bytes.toString())) : relative;
				if (seen.exists(moduleName))
					continue;
				seen.set(moduleName, true);
				if (bytes != null) {
					hasher.hashBytes(bytes);
					if (candidatePackages != null && referenced != null)
						scanReferencedPackages(bytes, candidatePackages, referenced);
				} else
					hasher.hashFile(full);
				out.push({name: moduleName, first: hasher.first, second: hasher.second, length: hasher.length});
			} else if (isPackageSegment(entry)) {
				var full = directory + "/" + entry;
				if (FileSystem.isDirectory(full))
					walkDirectory(full, prefix + entry, packagePrefix, out, seen, visitedDirs, candidatePackages,
						referenced, hasher, loadedModules);
			}
		}
	}

	/** Scans source bytes for `<pkg>.` identifier prefixes (including dotted prefixes) matching any entry in `candidatePackages`. */
	static function scanReferencedPackages(bytes:Bytes, candidatePackages:Map<String, Bool>,
			referenced:Map<String, Bool>):Void {
		var len = bytes.length;
		var i = 0;
		while (i < len) {
			var c = bytes.get(i);
			if ((c >= 97 && c <= 122) || c == 95) {
				var precededByIdentOrDot = i > 0 && isIdentOrDotByte(bytes.get(i - 1));
				var start = i;
				i++;
				while (i < len && isIdentByte(bytes.get(i)))
					i++;
				if (!precededByIdentOrDot && i < len && bytes.get(i) == 46) {
					var token = bytes.getString(start, i - start);
					if (candidatePackages.exists(token))
						referenced.set(token, true);
					while (i + 1 < len && bytes.get(i) == 46) {
						var next = bytes.get(i + 1);
						if (!((next >= 97 && next <= 122) || next == 95))
							break;
						i += 2;
						while (i < len && isIdentByte(bytes.get(i)))
							i++;
						if (i < len && bytes.get(i) == 46) {
							var dotted = bytes.getString(start, i - start);
							if (candidatePackages.exists(dotted))
								referenced.set(dotted, true);
						}
					}
				}
			} else {
				i++;
			}
		}
	}

	static inline function isIdentByte(c:Int):Bool
		return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 95;

	static inline function isIdentOrDotByte(c:Int):Bool
		return isIdentByte(c) || c == 46;

	static function isPackageSegment(name:String):Bool {
		if (name.length == 0)
			return false;
		var first = StringTools.fastCodeAt(name, 0);
		if (!((first >= 97 && first <= 122) || first == 95))
			return false;
		for (i in 1...name.length) {
			var c = StringTools.fastCodeAt(name, i);
			if (!((c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 95))
				return false;
		}
		return true;
	}

	static function isModuleIdentifier(name:String):Bool {
		if (name.length == 0)
			return false;
		var first = StringTools.fastCodeAt(name, 0);
		if (!((first >= 97 && first <= 122) || (first >= 65 && first <= 90) || first == 95))
			return false;
		for (i in 1...name.length) {
			var c = StringTools.fastCodeAt(name, i);
			if (!((c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 95))
				return false;
		}
		return true;
	}
}

/** The two source hashes and byte length, accumulated in file order across arbitrary read boundaries. */
private class SourceHasher {
	public var first(default, null):Int = 0;
	public var second(default, null):Int = 0;
	public var length(default, null):Int = 0;
	#if haxeon
	var scratch:Null<Bytes>;
	#end

	public function new() {}

	function reset():Void {
		first = cast 0x811C9DC5;
		second = cast 0x2545F491;
		length = 0;
	}

	function add(bytes:Bytes, count:Int):Void {
		var a = first, b = second;
		for (index in 0...count) {
			var code = bytes.get(index);
			a = (a ^ code) * 16777619;
			b = (((b << 5) | (b >>> 27)) ^ code) * (cast 0x85EBCA6B:Int);
		}
		first = a;
		second = b;
		length += count;
	}

	public function hashBytes(bytes:Bytes):Void {
		reset();
		add(bytes, bytes.length);
	}

	public function hashFile(path:String):Void {
		#if haxeon
		// Input recording needs the complete bytes and the read-failure notifications from File.getBytes.
		if (!std.fs.FileObservation.isRecording()) {
			var buffer = scratch;
			if (buffer == null)
				scratch = buffer = Bytes.alloc(16384);
			hashStream(path, buffer);
			return;
		}
		#end
		hashBytes(File.getBytes(path));
	}

	#if haxeon
	function hashStream(path:String, buffer:Bytes):Void {
		scoped var file = switch std.fs.FileHandle.open(path, Read) {
			case Ok(handle): handle;
			case Err(error): throw new haxe.Exception('Cannot open $path ($error)');
		};
		reset();
		while (true) {
			var count = switch file.read(buffer) {
				case Ok(n): n;
				case Err(error): throw new haxe.Exception('Cannot read $path ($error)');
			};
			if (count == 0)
				break;
			add(buffer, count);
		}
	}
	#end
}
