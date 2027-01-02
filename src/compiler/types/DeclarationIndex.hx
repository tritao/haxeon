package compiler.types;

import compiler.core.DiagnosticCode;
import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstTypeConstraint;
import compiler.core.InternalError;
import compiler.runtime.PlatformAbi;
import compiler.syntax.Ast;
import compiler.core.Diagnostic;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.core.Source.SourceFile;
import compiler.semantic.ModuleCanonicalizer;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.StructProperties;
import compiler.types.DeclarationTypes.DeclaredTypes;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationReads;
import compiler.semantic.DeclarationTable;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;

/** Stable category used to identify a source declaration semantically. */
enum abstract DeclarationKind(String) {
	var Alias = "alias";
	var Enum = "enum";
	var Abstract = "abstract";
	var Interface = "interface";
	var Class = "class";
	var Function = "function";
	var Member = "member";
	var EnumCase = "enum-case";
	var TypeParameter = "type-parameter";
}

/**
 * A declaration's qualified name, interned: one `DeclarationId` per name in the process, so ids compare by identity and a table
 * about declarations can be an array indexed by `index` (docs/design/INTEGER_IDENTITIES.md, "Declarations in the typer").
 * Indexes are dense and given in the order names are first seen, so they may index tables but never decide the order of anything
 * a compile writes. `name` is the text, read where text is the interface: codecs, digests, persisted keys and diagnostics.
 */
@:lifetime(permanent)
@:threadSafe
class DeclarationId {
	@:processWide("interned names: a name always denotes the same id, and the table only grows")
	static final byName:Map<String, DeclarationId> = [];

	@:processWide("guards interning, which the compile and census threads may both do")
	static final lock = new std.thread.Mutex();

	@:processWide("how many names are interned, written under the lock")
	static var count = 0;

	/** The library declarations the typer matches on, interned once. */
	public static final REFERENCE = of(StdlibNames.REFERENCE);
	public static final ENUM_VALUE = of(StdlibNames.ENUM_VALUE);

	public static final EQUATABLE = of(StdlibNames.EQUATABLE);
	public static final HASHABLE = of(StdlibNames.HASHABLE);
	public static final COMPARABLE = of(StdlibNames.COMPARABLE);
	public static final NUMERIC = of(StdlibNames.NUMERIC);
	public static final SIGNED = of(StdlibNames.SIGNED);
	public static final INTEGER = of(StdlibNames.INTEGER);
	public static final FLOATING = of(StdlibNames.FLOATING);
	public static final RESULT = of(StdlibNames.RESULT);
	public static final FLAT = of(StructProperties.FLAT_TYPE_NAME);
	public static final PORTABLE = of(StructProperties.PORTABLE_TYPE_NAME);
	public static final TYPE_DESCRIPTOR = of(StdlibNames.TYPE_DESCRIPTOR);

	public final name:String;
	public final index:Int;
	public final symbol:SymbolId;

	function new(name:String, index:Int, symbol:SymbolId) {
		this.name = name;
		this.index = index;
		this.symbol = symbol;
	}

	/** The id of `name`, made the first time the name is seen. */
	public static function of(name:String):DeclarationId {
		lock.acquire();
		var id = byName.get(name);
		if (id == null) {
			var sym = SymbolTable.intern(name);
			var canonical = sym.name();
			id = new DeclarationId(canonical, count++, sym);
			byName.set(canonical, id);
		}
		lock.release();
		return id;
	}

	public function toString():String
		return name;
}

/**
 * How a program's classes, enums and interfaces are checked when what each check reads is recorded: under the declaration's
 * unit (`UnitKind.Declaration`) in `reads`. `kept(name, path)` says that the declaration `name`, declared in the file `path`, has
 * a record of its checks that still holds, so they are not made again; with `verify` they are made all the same, to find a
 * record that held without reason.
 */
typedef RecordedChecks = {
	final reads:DeclarationReads;
	final kept:(name:String, path:String) -> Bool;
	final ?keptStdlib:(path:String) -> Bool;
	final verify:Bool;
}

/** Indexed declaration, its key (`kind:name`), category, source name, and location. */
typedef DeclarationSymbol = {
	final id:String;
	final kind:DeclarationKind;
	final name:String;
	final span:SourceSpan;
}

/**
 * A typedef of an anonymous structure whose fields are still being resolved. A reference to the typedef from inside
 * its own fields closes the loop on `fields` itself, which is filled in when resolution finishes.
 */
class OpenStructure {
	public final fields:Array<AnonymousField> = [];
	public final depth:Int;

	public function new(depth:Int)
		this.depth = depth;
}

/** Kind and declaration of a named type in `DeclarationIndex.typeEntries`, found in one lookup. */
private enum ResolvedTypeKind {
	AliasType(decl:AstTypeAlias);
	AbstractType(decl:compiler.syntax.Ast.AstAbstract);
	InterfaceType(decl:AstInterface);
	EnumType(decl:AstEnum);
	ClassType(decl:AstClass);
}

/**
 * One type declaration in `DeclarationIndex`: its kind, visibility, lazily interned `DeclarationId`, cached bare `CompilerType`
 * (for zero-arity nominals) and cached `FactAspect.Shape` fact id for the active `DeclarationFacts`.
 */
private class ResolvedTypeEntry {
	public final kind:ResolvedTypeKind;
	public final internalSpan:Null<SourceSpan>;
	var cachedId:Null<DeclarationId> = null;
	var cachedBareType:Null<CompilerType> = null;
	var shapeFacts:Null<DeclarationFacts> = null;
	var shapeFactId = -1;

	public function new(kind:ResolvedTypeKind, internalSpan:Null<SourceSpan>) {
		this.kind = kind;
		this.internalSpan = internalSpan;
	}

	public inline function id(name:String):DeclarationId {
		var known = cachedId;
		if (known == null)
			known = cachedId = DeclarationId.of(name);
		return known;
	}

	public inline function bareNominal(name:String, nominal:NominalKind):CompilerType {
		var known = cachedBareType;
		if (known == null)
			known = cachedBareType = CompilerTypes.bareInstance(nominal, id(name));
		return known;
	}

	public inline function bareAbstract(name:String, representation:CompilerType):CompilerType {
		var known = cachedBareType;
		if (known == null)
			known = cachedBareType = CompilerTypes.abstractType(id(name), CompilerTypes.EMPTY_TYPES, representation);
		return known;
	}

	public inline function prewarmShape(facts:DeclarationFacts, name:String):Void {
		if (shapeFacts != facts) {
			shapeFacts = facts;
			shapeFactId = facts.id(FactAspect.Shape, name);
		}
	}

	public inline function recordShape(recorder:Null<DeclarationReads>, name:String):Void {
		if (recorder != null && recorder.recording && !recorder.unitsOnly) {
			var facts = recorder.facts;
			if (shapeFacts == facts)
				recorder.record(shapeFactId);
			else if (recorder.isWorker)
				recorder.read(FactAspect.Shape, name);
			else {
				shapeFacts = facts;
				shapeFactId = facts.id(FactAspect.Shape, name);
				recorder.record(shapeFactId);
			}
		}
	}
}

/** Shared owner of source declarations and parsed-type resolution. */
class DeclarationIndex {
	/** All named types (aliases, abstracts, interfaces, enums, classes) in one map, so type resolution probes once. */
	final typeEntries:SymbolMap<ResolvedTypeEntry>;
	public final aliases:DeclarationTable<AstTypeAlias>;
	/** Every enum: `get` reads its constructors (`FactAspect.Members`), `exists` its shape; one constructor is read alone (`Case`). */
	public final enums:DeclarationTable<AstEnum>;

	/** Every abstract, enum abstracts included. */
	public final abstracts:DeclarationTable<compiler.syntax.Ast.AstAbstract>;

	/** Every user-declared base `dimension` (`dimension Length;`). */
	public final dimensions:DeclarationTable<compiler.syntax.Ast.AstDimension>;

	/** Cached resolved sparse dimension vector per dimensional `abstract(Float)` name. */
	final abstractDimensions:SymbolMap<std.collections.ReadonlyArray<compiler.types.Type.DimensionFactor>>;

	/** Cycle-detection guard while resolving `AstDimensionExpr` references across abstracts. */
	final abstractDimensionInProgress:Map<String, Bool>;

	/** The abstracts that are enum abstracts (they declare values), for the lookups of values. */
	public final enumAbstracts:DeclarationTable<compiler.syntax.Ast.AstAbstract>;

	/** The same enum abstracts in declaration order, for the lookups that go through all of them (a map is walked through an iterator whose calls are dynamic). */
	final enumAbstractList:Array<compiler.syntax.Ast.AstAbstract>;

	var aliasList:Array<AstTypeAlias>;
	var initialAliases:Null<Array<AstTypeAlias>> = null;
	var wireAliases:Null<Map<String, Array<AstTypeAlias>>> = null;

	/**
	 * Optional lazy materializer invoked on lookup misses for a type or declaration name (ADR 0025, F5.3b).
	 * Null in eager/warm builds, keeping hit paths zero-overhead and miss paths a single null check.
	 */
	var onMissingType:Null<(String) -> Void> = null;

	/** Optional lazy materializer invoked before whole-table scans or parallel pre-warming. */
	var onMaterializeAll:Null<() -> Void> = null;

	/** Whether `registerProgram` has added aliases after construction, so `isRecursiveAlias` checks lazily. */
	var hasLazyAliases = false;

	/** Cache for lazy recursive-alias checks (`isRecursiveAlias`), only allocated when lazy aliases are present. */
	var recursiveAliasesChecked:Null<SymbolMap<Bool>> = null;

	/** Where the lookups of the unit being typed are recorded (`DeclarationReads`); null where nothing records. */
	public var reads(default, null):Null<DeclarationReads> = null;

	/** Monotonic revision bumped whenever `patchClasses` updates class declarations in place. */
	public var revision(default, null) = 0;

	/**
	 * Binds demand-loading callbacks on this index and all of its `DeclarationTable`s (ADR 0025, F5.3b).
	 * `onMiss(name)` should materialize the module declaring `name` (if any) via `registerProgram(...)`;
	 * `onAll()` should materialize every remaining unmaterialized module.
	 */
	public function bindMaterializer(onMiss:Null<(String) -> Void>, onAll:Null<() -> Void>):Void {
		onMissingType = onMiss;
		onMaterializeAll = onAll;
		aliases.onMiss = onMiss;
		aliases.onReadAll = onAll;
		enums.onMiss = onMiss;
		enums.onReadAll = onAll;
		abstracts.onMiss = onMiss;
		abstracts.onReadAll = onAll;
		dimensions.onMiss = onMiss;
		dimensions.onReadAll = onAll;
		enumAbstracts.onMiss = onMiss;
		enumAbstracts.onReadAll = onAll;
		interfaces.onMiss = onMiss;
		interfaces.onReadAll = onAll;
		classes.onMiss = onMiss;
		classes.onReadAll = onAll;
	}

	/** Whether this index has lazy materialization callbacks bound (ADR 0025, F5.3c). */
	public inline function isLazy():Bool
		return onMissingType != null || onMaterializeAll != null;

	/** Propagates this index's lazy materializer callbacks onto an external `DeclarationTable` (such as `TypingSession.signatures`). */
	public function bindTableMaterializer<T>(table:DeclarationTable<T>):Void {
		table.onMiss = onMissingType;
		table.onReadAll = onMaterializeAll;
	}

	inline function typeEntry(name:String):Null<ResolvedTypeEntry> {
		var id = SymbolTable.known(name);
		var entry = id.isNone() ? null : typeEntries.get(id);
		if (entry == null) {
			var materialize = onMissingType;
			if (materialize != null) {
				materialize(name);
				id = SymbolTable.known(name);
				entry = id.isNone() ? null : typeEntries.get(id);
			}
		}
		return entry;
	}

	/** Records the lookups of the units typed from here on in `reads`. */
	public function bindReads(reads:Null<DeclarationReads>):Void {
		this.reads = reads;
		aliases.reads = reads;
		enums.reads = reads;
		abstracts.reads = reads;
		dimensions.reads = reads;
		enumAbstracts.reads = reads;
		interfaces.reads = reads;
		classes.reads = reads;
	}

	/** Records that the unit being typed read what a reference to the type `name` means. */
	inline function readShape(name:String):Void {
		var recorder = reads;
		if (recorder != null && recorder.recording)
			recorder.read(FactAspect.Shape, name);
	}

	/** The enum abstracts in declaration order: a read of every one of them. */
	public function enumAbstractsInOrder():Array<compiler.syntax.Ast.AstAbstract> {
		var recorder = reads;
		if (recorder != null && recorder.recording)
			recorder.read(FactAspect.Kind, DeclarationFacts.KIND_ENUM_ABSTRACTS);
		var materializeAll = onMaterializeAll;
		if (materializeAll != null)
			materializeAll();
		return enumAbstractList;
	}

	public function wireAliasCandidates(names:Array<String>):Array<AstTypeAlias> {
		var materializeAll = onMaterializeAll;
		if (materializeAll != null)
			materializeAll();
		var groups = wireAliases;
		if (groups == null)
			wireAliases = groups = indexWireAliases(aliasList);
		var key = wireFieldNames(names), recorder = reads, candidates = groups.get(key) ?? [];
		if (recorder != null && recorder.recording) {
			recorder.read(FactAspect.WireAliases, key);
			for (alias in candidates)
				recorder.read(FactAspect.WireShape, alias.name);
		}
		return candidates;
	}

	static function wireFieldNames(names:Array<String>):String {
		std.Comparison.sort(names);
		return names.join(",");
	}

	public static function indexWireAliases(aliases:Array<AstTypeAlias>):Map<String, Array<AstTypeAlias>> {
		var groups:Map<String, Array<AstTypeAlias>> = [];
		for (alias in aliases)
			switch alias.type {
				case AnonymousType(fields) if (alias.typeParameters.length == 0):
					var key = wireFieldNames([for (field in fields) field.name]), group = groups.get(key);
					if (group == null) {
						group = [];
						groups.set(key, group);
					}
					group.push(alias);
				default:
			}
		return groups;
	}

	// This index belongs to one semantic declaration snapshot; rebuilding the index drops the cache.
	final abstractEqualityOperators:SymbolMap<Bool>;

	/** Whether this abstract declares its own equality operator, keyed by pre-interned `DeclarationId`. */
	public function declaresEqualityOperatorById(id:DeclarationId):Bool {
		readShape(id.name);
		var cached = abstractEqualityOperators.get(id.symbol);
		if (cached != null)
			return cached;
		var declaration = abstractDeclarationById(id.symbol), found = false;
		if (declaration != null)
			for (method in declaration.methods)
				if (methodDeclaresOperator(method, "==")) {
					found = true;
					break;
				}
		// A worker's cache is its parent's, which the other workers read: `prewarmForParallel` filled it for every abstract.
		if (!isWorker)
			abstractEqualityOperators.set(id.symbol, found);
		return found;
	}

	/** Whether this abstract declares its own equality operator. */
	public function declaresEqualityOperator(name:String):Bool
		return declaresEqualityOperatorById(DeclarationId.of(name));

	/** Match operator metadata identically for conformance and overload selection. */
	public static function methodDeclaresOperator(method:AstFunction, symbol:String):Bool {
		if (!method.isStatic || method.metadata == null)
			return false;
		for (metadata in method.metadata)
			if (metadata.name == "op" && metadata.arguments.length == 1
				&& operatorSymbol(metadata.arguments[0]) == symbol)
				return true;
		return false;
	}

	static function operatorSymbol(expression:AstExpression):Null<String>
		return switch expression {
			case Add(_, _, _):
				"+";
			case Sub(_, _, _):
				"-";
			case Mul(_, _, _):
				"*";
			case Div(_, _, _):
				"/";
			case Mod(_, _, _):
				"%";
			case Less(_, _, _):
				"<";
			case LessEqual(_, _, _):
				"<=";
			case Greater(_, _, _):
				">";
			case GreaterEqual(_, _, _):
				">=";
			case Equal(_, _, _):
				"==";
			case NotEqual(_, _, _):
				"!=";
			case Negate(_, _):
				"u-";
			default:
				null;
		};

	public inline function abstractDeclaration(name:String):Null<compiler.syntax.Ast.AstAbstract>
		return abstracts.get(name);

	public inline function abstractDeclarationById(id:SymbolId):Null<compiler.syntax.Ast.AstAbstract>
		return abstracts.getById(id);

	/**
	 * Resolves and caches the canonical sparse `(dimension, exponent)` vector for `abstractName`, returning null if
	 * `abstractName` does not declare a `dimension` clause.
	 */
	public function dimensionOfAbstract(name:String):Null<std.collections.ReadonlyArray<compiler.types.Type.DimensionFactor>> {
		var sym = SymbolTable.intern(name);
		var cached = abstractDimensions.get(sym);
		if (cached != null)
			return cached;
		var decl = abstractDeclaration(name);
		if (decl == null)
			return null;
		var dimExpr = decl.dimension;
		if (dimExpr == null)
			return null;
		if (abstractDimensionInProgress.exists(name))
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Cyclic dimension declaration in "$name"', decl.span));
		if (decl.values != null)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Dimension clauses are only allowed on plain abstract(Float) declarations', decl.span));
		if (decl.typeParameters.length > 0)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Generic abstract "$name" cannot declare a dimension', decl.span));
		var underlying = resolve(decl.underlying, decl.span);
		if (!underlying.match(TFloat))
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Abstract "$name" declares a dimension, which requires underlying type Float', decl.span));
		abstractDimensionInProgress.set(name, true);
		var dims:std.collections.ReadonlyArray<compiler.types.Type.DimensionFactor>;
		try {
			dims = evaluateDimensionExpr(dimExpr);
			abstractDimensionInProgress.remove(name);
		} catch (error:Exception) {
			abstractDimensionInProgress.remove(name);
			throw error;
		}
		if (dims.length == 0)
			throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
				'Abstract "$name" dimension expression reduces to dimensionless (use Float instead)', decl.span));
		if (!isWorker)
			abstractDimensions.set(sym, dims);
		return dims;
	}

	/** Canonical sparse dimension vector of `type` (`TQuantity` or dimensional `TAbstract(Float)`), or null if non-dimensional. */
	public function dimensionOfType(type:CompilerType):Null<std.collections.ReadonlyArray<compiler.types.Type.DimensionFactor>>
		return switch Monomorphs.follow(type) {
			case TQuantity(dims): dims;
			case TAbstract(id, args, TFloat) if (args.length == 0): dimensionOfAbstract(id.name);
			default: null;
		};

	function evaluateDimensionExpr(expr:compiler.syntax.Ast.AstDimensionExpr):std.collections.ReadonlyArray<compiler.types.Type.DimensionFactor>
		return switch expr {
			case DimOne(_): DimensionAlgebra.EMPTY;
			case DimRef(refName, span):
				var baseDim = dimensions.get(refName);
				if (baseDim != null) {
					readShape(refName);
					return [{dimension: DeclarationId.of(refName), exponent: 1}];
				}
				var absDecl = abstractDeclaration(refName);
				if (absDecl != null) {
					var absDims = dimensionOfAbstract(refName);
					if (absDims == null)
						throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
							'Abstract "$refName" does not declare a dimension', span));
					return absDims;
				}
				throw new CompileError(new Diagnostic(DiagnosticCode.LOOKUP_OR_DECLARATION,
					'Unknown dimension "$refName"', span));
			case DimMul(left, right, _):
				DimensionAlgebra.multiply(evaluateDimensionExpr(left), evaluateDimensionExpr(right));
			case DimDiv(left, right, _):
				DimensionAlgebra.divide(evaluateDimensionExpr(left), evaluateDimensionExpr(right));
			case DimPow(base, exponent, _):
				DimensionAlgebra.power(evaluateDimensionExpr(base), exponent);
		};

	public function abstractNames():Array<String> {
		var names = [for (name in abstracts.withoutReads().keys()) name];
		std.Comparison.sort(names);
		return names;
	}

	public final interfaces:DeclarationTable<AstInterface>;

	/** Every class: `get` reads its members, `exists` its shape. */
	public final classes:DeclarationTable<AstClass>;

	/** Module-level functions by qualified name (for duplicate checks and lazy `symbols` construction). */
	final moduleFunctions:Map<String, SourceSpan>;

	var symbolsCache:Null<Map<String, DeclarationSymbol>> = null;

	public var symbols(get, never):Map<String, DeclarationSymbol>;

	function get_symbols():Map<String, DeclarationSymbol> {
		var cached = symbolsCache;
		if (cached != null)
			return cached;
		var built:Map<String, DeclarationSymbol> = [];
		inline function put(kind:DeclarationKind, name:String, span:SourceSpan):Void {
			var key = '$kind:$name';
			built.set(key, {
				id: key,
				kind: kind,
				name: name,
				span: span
			});
		}
		for (alias in aliases.withoutReads())
			put(DeclarationKind.Alias, alias.name, alias.span);
		for (decl in enums.withoutReads()) {
			put(DeclarationKind.Enum, decl.name, decl.span);
			for (enumCase in decl.cases)
				put(DeclarationKind.EnumCase, decl.name + "." + enumCase.name, enumCase.span);
		}
		for (decl in abstracts.withoutReads()) {
			put(DeclarationKind.Abstract, decl.name, decl.span);
			final values = decl.values;
			if (values != null)
				for (value in values)
					put(DeclarationKind.Member, decl.name + "." + value.name, value.span);
			for (method in decl.methods)
				put(DeclarationKind.Member, decl.name + "." + method.name, method.span);
		}
		for (decl in interfaces.withoutReads()) {
			put(DeclarationKind.Interface, decl.name, decl.span);
			for (field in decl.fields)
				put(DeclarationKind.Member, decl.name + "." + field.name, field.span);
			for (method in decl.methods)
				put(DeclarationKind.Member, decl.name + "." + method.name, method.span);
		}
		for (decl in classes.withoutReads()) {
			put(DeclarationKind.Class, decl.name, decl.span);
			for (field in decl.fields)
				put(DeclarationKind.Member, decl.name + "." + field.name, field.span);
			for (method in decl.methods)
				put(DeclarationKind.Member, decl.name + "." + method.name, method.span);
		}
		for (name => span in moduleFunctions)
			put(DeclarationKind.Function, name, span);
		symbolsCache = built;
		return built;
	}

	/** Checks whether a `kind:name` declaration identity exists without materializing `symbols` or triggering lazy full load. */
	public function hasSymbolId(id:String):Bool {
		var cached = symbolsCache;
		if (cached != null)
			return cached.exists(id);
		var parts = id.splitOnce(":");
		if (parts == null)
			return false;
		var kind = parts.before, name = parts.after;
		return switch (cast kind:DeclarationKind) {
			case Alias: aliases.loadedEntries().exists(name);
			case Enum: enums.loadedEntries().exists(name);
			case Abstract: abstracts.loadedEntries().exists(name);
			case Interface: interfaces.loadedEntries().exists(name);
			case Class: classes.loadedEntries().exists(name);
			case Function: moduleFunctions.exists(name);
			case Member: hasMember(name);
			case EnumCase:
				var named = name.splitOnceLast(".");
				if (named == null) false;
				else {
					var decl = enums.loadedEntries().get(named.before);
					if (decl == null) false;
					else {
						var cname = named.after, found = false;
						for (c in decl.cases)
							if (c.name == cname) {
								found = true;
								break;
							}
						found;
					}
				}
			case TypeParameter: false;
		};
	}

	function hasMember(qualifiedName:String):Bool {
		var parts = qualifiedName.splitOnceLast(".");
		if (parts == null)
			return false;
		var owner = parts.before, member = parts.after;
		var cls = classes.loadedEntries().get(owner);
		if (cls != null) {
			for (f in cls.fields)
				if (f.name == member)
					return true;
			for (m in cls.methods)
				if (m.name == member)
					return true;
			return false;
		}
		var iface = interfaces.loadedEntries().get(owner);
		if (iface != null) {
			for (f in iface.fields)
				if (f.name == member)
					return true;
			for (m in iface.methods)
				if (m.name == member)
					return true;
			return false;
		}
		var abs = abstracts.loadedEntries().get(owner);
		if (abs != null) {
			var vals = abs.values;
			if (vals != null)
				for (v in vals)
					if (v.name == member)
						return true;
			for (m in abs.methods)
				if (m.name == member)
					return true;
			return false;
		}
		return false;
	}

	/** The constraints of each owner's type parameters, by owner: a worker clone's are its parent's until it indexes its own. */
	var typeConstraints:SymbolMap<SymbolMap<Array<AstTypeConstraint>>>;

	var typeParametersByOwner:SymbolMap<Map<String, CompilerType>>;

	/** Whether this is a parallel worker's clone (`workerClone`), which reads the tables it shares with its parent and never writes them. */
	final isWorker:Bool;

	/** The local generic functions a worker clone indexed (`indexLocalTypeParameters`), for its parent to take after the wave. */
	var localOwners:Null<Array<SymbolId>> = null;

	var inheritanceCache:Null<NominalInheritance> = null;
	var conversionsCache:Null<AbstractConversionGraph> = null;

	public var inheritance(get, never):NominalInheritance;
	public var conversions(get, never):AbstractConversionGraph;

	function get_inheritance():NominalInheritance {
		var current = inheritanceCache;
		if (current == null) {
			current = new NominalInheritance(this);
			inheritanceCache = current;
		}
		return current;
	}

	function get_conversions():AbstractConversionGraph {
		var current = conversionsCache;
		if (current == null) {
			current = new AbstractConversionGraph(this, false);
			conversionsCache = current;
		}
		return current;
	}

	final aliasSpans:SymbolMap<SourceSpan>;

	/**
	 * Typedefs of an anonymous structure that lie on a cycle of typedef references, found from the declarations alone so
	 * that a structure's name never depends on which typedef happened to be resolved first.
	 */
	var recursiveAliases:SymbolMap<Bool>;

	/** Where a diagnostic about the program as a whole is reported: its first declaration. */
	public final fallbackSpan:SourceSpan;

	/** The types written `internal`, with where each is declared: a reference to one is checked (`requireVisible`). */
	final internalTypes:Map<String, SourceSpan>;

	/** The classes, enums and interfaces whose checks this index made (`checkClass`, `checkEnum`, `checkInterface`). */
	final checked:SymbolMap<Bool>;

	var exposure:Null<InternalExposure> = null;

	/** The packages the sources belong to, which decide where an `internal` declaration may be named; bound per compile. */
	public var sourcePackages(default, null):compiler.SourcePackages = new compiler.SourcePackages([]);

	public function bindSourcePackages(packages:compiler.SourcePackages):Void
		sourcePackages = packages;

	/** What `@:only` left out of the build's modules for its target, by type and by `Type.member` (`TargetOnly`). */
	var leftOut:Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration> = [];

	/**
		While an editor's analysis (`AnalysisRequest.tolerateUnresolved`) resolves types, the types it named that there are not:
		each is `Dynamic` instead of failing the analysis, so the rest of the module is typed, and each is reported here once.
		Null in a build, where an unknown type fails it.
	 **/
	public var tolerated(default, null):Null<Array<Diagnostic>>;

	/**
		For each of `tolerated`, the unit whose body it was found in (`BodyTyper.typeFunction` or `UnitKind.Initializer`, which is
		how a later analysis selects the bodies it types again), or null for one in a declaration.
	 **/
	public var toleratedIn(default, null):Null<Array<Null<String>>>;

	/** The function or initializer unit `BodyTyper` is typing the body of, while it types one. */
	public var typingFunction:Null<String> = null;

	/**
		Whether read-only queries (`ApiModelBuilder`, hover, signature help) on a committed tolerant program may resolve unknown
		types as `Dynamic` without recording diagnostics after the typing pass unbinds its pass-1 `tolerated` arrays.
	 **/
	public var tolerateUnresolvedReadOnly:Bool = false;

	/** Binds the arrays `tolerate` records unknown names into for the active candidate typing pass. */
	public function bindTolerated(tolerated:Null<Array<Diagnostic>>, toleratedIn:Null<Array<Null<String>>>):Void {
		this.tolerated = tolerated;
		this.toleratedIn = toleratedIn;
	}

	/** Whether `name` is an alias synthesized by a missing-module placeholder (`ModuleReachability.placeholderSource`). */
	public function isPlaceholderAlias(name:String):Bool {
		var alias = aliases.get(name);
		return alias != null && isPlaceholderAliasDecl(alias);
	}

	/** Whether `alias` was synthesized by a missing-module placeholder (`ModuleReachability.placeholderSource`). */
	public static inline function isPlaceholderAliasDecl(alias:AstTypeAlias):Bool
		return compiler.modules.ModuleReachability.isPlaceholderPath(alias.span.file.path);

	/**
	 * Whether `resolved`, resolved from a class or interface supertype `type`, is `Dynamic` because tolerant analysis
	 * stood in for a missing module placeholder or unknown type (never explicit `Dynamic`/`Any` or a user typedef of it).
	 */
	public function isToleratedSupertype(type:AstType, resolved:CompilerType):Bool {
		if ((tolerated == null && !tolerateUnresolvedReadOnly) || !resolved.match(TDynamic))
			return false;
		var name = switch type {
			case NamedType(value) | AppliedType(value, _): value;
			case ErrorType(_): return true;
			default: return false;
		};
		if (name == "Dynamic" || name == "Any" || name == StdlibNames.ANY)
			return false;
		if (aliases.exists(name))
			return isPlaceholderAlias(name);
		return true;
	}

	/** The type `type`, or its member `member`, when `@:only` left it out of this build: for the error that names its targets. */
	public function leftOutDeclaration(type:String,
			?member:String):Null<compiler.semantic.TargetOnly.LeftOutDeclaration>
		return leftOut.get(member == null ? type : type + "." + member);

	/** Fails with the targets of the type `name` when `@:only` left it out of this build, written with or without arguments. */
	function rejectLeftOut(name:String, span:SourceSpan):Void {
		var leftOut = leftOutDeclaration(name);
		if (leftOut != null)
			throw new CompileError(new Diagnostic(DiagnosticCode.LOOKUP_OR_DECLARATION,
				compiler.semantic.TargetOnly.unavailable(leftOut), span));
	}

	public static function validated(program:AstProgram):DeclarationIndex
		return registered(program).validate(program);

	/** The declarations of `program`; `leftOut` is what `@:only` left out of the build, for the errors that name it. */
	public static function registered(program:AstProgram,
			?leftOut:Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration>,
			tolerateUnknownTypes = false, ?emptySpan:SourceSpan):DeclarationIndex {
		var index = new DeclarationIndex(program, false, emptySpan);
		if (tolerateUnknownTypes) {
			index.tolerated = [];
			index.toleratedIn = [];
		}
		if (leftOut != null)
			index.leftOut = leftOut;
		return index;
	}

	public static function forModule(program:AstProgram, source:SourceFile):DeclarationIndex
		return new DeclarationIndex(program, false, source.span(0, 0));

	/**
	 * Pre-warms every lazy read-only cache on this index so parallel workers can share the underlying tables without races.
	 */
	public function prewarmForParallel():Void {
		var materializeAll = onMaterializeAll;
		if (materializeAll != null) {
			materializeAll();
			bindMaterializer(null, null);
		}
		if (hasLazyAliases) {
			for (alias in aliasList)
				isRecursiveAlias(alias, SymbolTable.intern(alias.name));
			hasLazyAliases = false;
			recursiveAliasesChecked = null;
		}
		if (wireAliases == null)
			wireAliases = indexWireAliases(aliasList);
		var warmFacts = reads != null && !reads.unitsOnly ? reads.facts : null;
		for (sym => entry in typeEntries) {
			var name = sym.name();
			entry.id(name);
			if (warmFacts != null)
				entry.prewarmShape(warmFacts, name);
			switch entry.kind {
				case InterfaceType(decl) if (decl.typeParameters.length == 0):
					entry.bareNominal(name, NominalKind.Interface);
				case EnumType(decl) if (decl.typeParameters.length == 0):
					entry.bareNominal(name, NominalKind.Enum);
				// The kind resolution gives the class (`resolveNamedType`): the cached type is the one every later read of it returns.
				case ClassType(decl) if (decl.typeParameters.length == 0):
					entry.bareNominal(name, isNativeValueClass(decl) ? NominalKind.NativeValue : NominalKind.Class);
				case AbstractType(decl) if (decl.typeParameters.length == 0):
					var primitive = primitiveAbstractRepresentation(decl);
					if (primitive != null)
						entry.bareAbstract(name, primitive);
				default:
			}
		}
		for (name in abstracts.withoutReads().keys()) {
			declaresEqualityOperator(name);
			dimensionOfAbstract(name);
		}
	}

	/**
	 * A lightweight worker-local clone sharing all immutable declaration tables and pre-warmed caches, with fresh per-worker
	 * read recording, alias recursion state, and `DeclaredTypes` cache overlay. It reads what it shares and never writes it
	 * (`isWorker`): the workers of a wave read the same tables at once.
	 */
	public function workerClone(workerReads:Null<DeclarationReads>):DeclarationIndex
		return new DeclarationIndex(null, false, null, this, workerReads);

	function new(program:Null<AstProgram>, validate:Bool, emptySpan:Null<SourceSpan>, ?source:DeclarationIndex,
			?workerReads:DeclarationReads) {
		isWorker = source != null;
		if (source != null) {
			typeEntries = source.typeEntries;
			aliases = source.aliases.withReads(workerReads);
			enums = source.enums.withReads(workerReads);
			abstracts = source.abstracts.withReads(workerReads);
			dimensions = source.dimensions.withReads(workerReads);
			abstractDimensions = source.abstractDimensions;
			abstractDimensionInProgress = [];
			enumAbstracts = source.enumAbstracts.withReads(workerReads);
			enumAbstractList = source.enumAbstractList;
			aliasList = source.aliasList;
			initialAliases = source.initialAliases;
			wireAliases = source.wireAliases;
			onMissingType = source.onMissingType;
			onMaterializeAll = source.onMaterializeAll;
			hasLazyAliases = source.hasLazyAliases;
			recursiveAliasesChecked = source.recursiveAliasesChecked;
			reads = workerReads;
			abstractEqualityOperators = source.abstractEqualityOperators;
			interfaces = source.interfaces.withReads(workerReads);
			classes = source.classes.withReads(workerReads);
			moduleFunctions = source.moduleFunctions;
			symbolsCache = source.symbolsCache;
			typeConstraints = source.typeConstraints;
			typeParametersByOwner = source.typeParametersByOwner;
			aliasSpans = source.aliasSpans;
			recursiveAliases = source.recursiveAliases;
			fallbackSpan = source.fallbackSpan;
			internalTypes = source.internalTypes;
			checked = source.checked;
			sourcePackages = source.sourcePackages;
			leftOut = source.leftOut;
			resolvedAliases = source.resolvedAliases;
			sharedAliases = true;
			var declared = source.declaredTypes.workerClone(this);
			declaredTypesCache = declared;
			boundTypes = declared;
			inheritanceCache = new NominalInheritance(this);
			conversionsCache = new AbstractConversionGraph(this, false);
		} else {
			if (program == null)
				throw new InternalError("Missing AST program");
			typeEntries = new SymbolMap();
			aliases = new DeclarationTable<AstTypeAlias>(FactAspect.Shape, FactAspect.Shape,
				DeclarationFacts.KIND_ALIASES, null, true);
			enums = new DeclarationTable<AstEnum>(FactAspect.Members, FactAspect.Shape, DeclarationFacts.KIND_ENUMS,
				null, true);
			abstracts = new DeclarationTable<compiler.syntax.Ast.AstAbstract>(FactAspect.Shape, FactAspect.Shape,
				DeclarationFacts.KIND_ABSTRACTS, null, true);
			dimensions = new DeclarationTable<compiler.syntax.Ast.AstDimension>(FactAspect.Shape, FactAspect.Shape,
				DeclarationFacts.KIND_ABSTRACTS, null, true);
			abstractDimensions = new SymbolMap();
			abstractDimensionInProgress = [];
			enumAbstracts = new DeclarationTable<compiler.syntax.Ast.AstAbstract>(FactAspect.Shape, FactAspect.Shape,
				DeclarationFacts.KIND_ENUM_ABSTRACTS, null, true);
			enumAbstractList = [];
			abstractEqualityOperators = new SymbolMap();
			interfaces = new DeclarationTable<AstInterface>(FactAspect.Shape, FactAspect.Shape,
				DeclarationFacts.KIND_INTERFACES, null, true);
			classes = new DeclarationTable<AstClass>(FactAspect.Members, FactAspect.Shape,
				DeclarationFacts.KIND_CLASSES, null, true);
			moduleFunctions = [];
			typeConstraints = new SymbolMap();
			typeParametersByOwner = new SymbolMap();
			aliasSpans = new SymbolMap();
			internalTypes = [];
			checked = new SymbolMap();
			resolvedAliases = new SymbolMap();
			fallbackSpan = firstSpan(program, emptySpan);
			aliasList = program.aliases;
			initialAliases = program.aliases;
			recursiveAliases = new SymbolMap();
			var declared = new DeclaredTypes(this);
			declaredTypesCache = declared;
			boundTypes = declared;
			registerDeclarations(program);
			recursiveAliases = findRecursiveAliases();
			inheritanceCache = new NominalInheritance(this);
			conversionsCache = new AbstractConversionGraph(this, false);
			if (validate) {
				connectShapes();
				validateProgramSignatures(program);
			}
		}
	}

	/** Whether `other` names the exact same `@:only` left-out declarations as this index. */
	public function sameLeftOut(other:Null<Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration>>):Bool {
		var current = leftOut;
		if (other == null)
			return compiler.core.Maps.isEmpty(current);
		var count = 0;
		for (key => entry in other) {
			var existing = current.get(key);
			if (existing == null || existing.type != entry.type || existing.member != entry.member
				|| existing.targets.length != entry.targets.length)
				return false;
			for (i in 0...existing.targets.length)
				if (existing.targets[i] != entry.targets[i])
					return false;
			count++;
		}
		for (_ in current.keys())
			count--;
		return count == 0;
	}

	/**
	 * Incrementally patches a small set of classes whose headers (name, visibility, bases, interfaces, type parameters,
	 * modifiers, and metadata) did not change, updating member symbols, type constraints, and declared-type caches and
	 * running recorded signature checks only for unkept declarations. Restores prior index state on any error.
	 */
	public function patchClasses(patches:Array<{prev:AstClass, next:AstClass}>, allClasses:Array<AstClass>,
			recorded:Null<RecordedChecks>, ?onlyCheck:Array<AstClass>):{
				rollback:() -> Void,
				commit:() -> Void
			} {
		var prevRevision = revision, prevTypes = types;
		// Pre-check that no patched class introduces a duplicate member or collides with a module-level function.
		for (patch in patches) {
			var decl = patch.next, seen = new SymbolMap<Bool>();
			for (field in decl.fields) {
				var qn = decl.name + "." + field.name, sym = SymbolTable.intern(field.name);
				if (seen.exists(sym))
					fail('Duplicate declaration "$qn"', field.span);
				if (moduleFunctions.exists(qn))
					fail('Module-level function "${field.name}" has the name of a field of its module\'s class ${decl.name}; rename one of them',
						field.span);
				seen.set(sym, true);
			}
			for (method in decl.methods) {
				var qn = decl.name + "." + method.name, sym = SymbolTable.intern(method.name);
				if (seen.exists(sym))
					fail('Duplicate declaration "$qn"', method.span);
				if (moduleFunctions.exists(qn))
					fail('Module-level function "${method.name}" has the name of a field of its module\'s class ${decl.name}; rename one of them',
						method.span);
				seen.set(sym, true);
			}
		}
		// Snapshot overwritten entries so any validation CompileError leaves the committed index intact.
		var backups:Array<{
			prev:AstClass,
			next:AstClass,
			prevEntry:Null<ResolvedTypeEntry>,
			wasChecked:Bool,
			oldConstraints:Array<{
				owner:SymbolId,
				params:Null<Map<String, CompilerType>>,
				constraints:Null<SymbolMap<Array<AstTypeConstraint>>>
			}>
		}> = [];
		var invalidatedChecked:Array<SymbolId> = [];
		for (patch in patches) {
			var prev = patch.prev,
				next = patch.next,
				nameSym = SymbolTable.intern(prev.name),
				oldConstraints:Array<{
					owner:SymbolId,
					params:Null<Map<String, CompilerType>>,
					constraints:Null<SymbolMap<Array<AstTypeConstraint>>>
				}> = [];
			for (method in prev.methods) {
				var mSym = SymbolTable.known(prev.name + "." + method.name);
				if (!mSym.isNone() && (typeParametersByOwner.exists(mSym) || typeConstraints.exists(mSym)))
					oldConstraints.push({
						owner: mSym,
						params: typeParametersByOwner.get(mSym),
						constraints: typeConstraints.get(mSym)
					});
			}
			backups.push({
				prev: prev,
				next: next,
				prevEntry: typeEntries.get(nameSym),
				wasChecked: checked.exists(nameSym),
				oldConstraints: oldConstraints
			});
		}
		function restore():Void {
			symbolsCache = null;
			for (b in backups) {
				var nameSym = SymbolTable.intern(b.prev.name);
				for (field in b.next.fields)
					declaredTypes.forgetField(field);
				for (method in b.next.methods) {
					declaredTypes.forgetFunction(method);
					var mSym = SymbolTable.known(b.next.name + "." + method.name);
					if (!mSym.isNone()) {
						typeParametersByOwner.remove(mSym);
						typeConstraints.remove(mSym);
					}
				}
				for (c in b.oldConstraints) {
					if (c.params != null)
						typeParametersByOwner.set(c.owner, c.params);
					if (c.constraints != null)
						typeConstraints.set(c.owner, c.constraints);
				}
				classes.set(b.prev.name, b.prev);
				var prevInternal = b.prev.visibility.isInternal() ? b.prev.span : null;
				if (prevInternal != null)
					internalTypes.set(b.prev.name, prevInternal);
				else
					internalTypes.remove(b.prev.name);
				if (b.prevEntry != null)
					typeEntries.set(nameSym, b.prevEntry);
				if (b.wasChecked)
					checked.set(nameSym, true);
				else
					checked.remove(nameSym);
			}
			for (sym in invalidatedChecked)
				checked.set(sym, true);
			bindTypes(prevTypes);
			revision = prevRevision;
		}
		function commit():Void {
			for (b in backups) {
				for (field in b.prev.fields)
					declaredTypes.forgetField(field);
				for (method in b.prev.methods)
					declaredTypes.forgetFunction(method);
			}
		}
		try {
			symbolsCache = null;
			for (b in backups) {
				var next = b.next, nameSym = SymbolTable.intern(next.name);
				for (c in b.oldConstraints) {
					typeParametersByOwner.remove(c.owner);
					typeConstraints.remove(c.owner);
				}
				classes.set(next.name, next);
				var internalSpan = next.visibility.isInternal() ? next.span : null;
				if (internalSpan != null)
					internalTypes.set(next.name, internalSpan);
				else
					internalTypes.remove(next.name);
				typeEntries.set(nameSym, new ResolvedTypeEntry(ClassType(next), internalSpan));
				for (method in next.methods)
					indexMethodTypeParameters(next.name, method);
				checked.remove(nameSym);
			}
			if (recorded != null) {
				var reads = recorded.reads, depth = reads.depth, kept = recorded.kept;
				var classesToCheck = onlyCheck != null ? onlyCheck : allClasses;
				bindReads(reads);
				try {
					for (decl in classesToCheck) {
						var path = decl.span.file.origin.path;
						if (kept(decl.name, path))
							continue;
						var sym = SymbolTable.intern(decl.name);
						if (checked.exists(sym)) {
							checked.remove(sym);
							invalidatedChecked.push(sym);
						}
						reads.beginDeclaration(decl.name, path, decl.methods);
						checkClass(decl);
						reads.endTo(depth);
					}
				} catch (error:Exception) {
					reads.endTo(depth);
					bindReads(null);
					throw error;
				}
				bindReads(null);
				if (recorded.verify) {
					var name = "";
					try {
						for (decl in allClasses)
							if (kept(name = decl.name, decl.span.file.origin.path))
								classChecks(decl);
					} catch (error:CompileError) {
						throw new InternalError('The record of the declaration of "$name" holds, but its checks now fail: ${error.message}');
					}
				}
			} else {
				for (patch in patches)
					checkClass(patch.next);
			}
		} catch (error:Exception) {
			restore();
			throw error;
		}
		revision++;
		return {rollback: restore, commit: commit};
	}

	/**
	 * Registers all declarations from `program` (typically one lazily parsed and canonicalized module) into this index
	 * (ADR 0025, F5.3b).
	 */
	public function registerProgram(program:AstProgram):Void {
		if (program.aliases.length > 0) {
			if (aliasList == initialAliases)
				aliasList = aliasList.copy();
			for (alias in program.aliases)
				aliasList.push(alias);
			wireAliases = null;
			hasLazyAliases = true;
			recursiveAliasesChecked = null;
		}
		registerDeclarations(program);
	}

	function registerDeclarations(program:AstProgram):Void {
		if (symbolsCache != null)
			symbolsCache = null;
		for (alias in program.aliases) {
			declareType(alias.name, DeclarationKind.Alias, alias.span);
			aliases.set(alias.name, alias);
			var aliasSym = SymbolTable.intern(alias.name);
			aliasSpans.set(aliasSym, alias.span);
			var internalSpan = alias.visibility.isInternal() ? alias.span : null;
			if (internalSpan != null)
				internalTypes.set(alias.name, internalSpan);
			typeEntries.set(aliasSym, new ResolvedTypeEntry(AliasType(alias), internalSpan));
		}
		for (decl in program.enums) {
			declareType(decl.name, DeclarationKind.Enum, decl.span);
			enums.set(decl.name, decl);
			var internalSpan = decl.visibility.isInternal() ? decl.span : null;
			if (internalSpan != null)
				internalTypes.set(decl.name, internalSpan);
			typeEntries.set(SymbolTable.intern(decl.name), new ResolvedTypeEntry(EnumType(decl), internalSpan));
			checkUniqueNames(decl.name, [for (c in decl.cases) c.name], [for (c in decl.cases) c.span]);
		}
		var astDimensions = program.dimensions;
		if (astDimensions != null)
			for (decl in astDimensions) {
				if (dimensions.withoutReads().exists(decl.name))
					throw new CompileError(new Diagnostic(DiagnosticCode.LOOKUP_OR_DECLARATION,
						'Duplicate dimension declaration "${decl.name}"', decl.span));
				dimensions.set(decl.name, decl);
			}
		for (decl in program.abstracts) {
			declareType(decl.name, DeclarationKind.Abstract, decl.span);
			abstracts.set(decl.name, decl);
			var internalSpan = decl.visibility.isInternal() ? decl.span : null;
			if (internalSpan != null)
				internalTypes.set(decl.name, internalSpan);
			typeEntries.set(SymbolTable.intern(decl.name), new ResolvedTypeEntry(AbstractType(decl), internalSpan));
			final values = decl.values;
			if (values != null) {
				enumAbstracts.set(decl.name, decl);
				enumAbstractList.push(decl);
				checkUniqueMembers(decl.name, values.length, i -> values[i].name, i -> values[i].span,
					decl.methods.length, i -> decl.methods[i].name, i -> decl.methods[i].span);
			} else
				checkUniqueMembers(decl.name, 0, _ -> "", _ -> decl.span, decl.methods.length,
					i -> decl.methods[i].name, i -> decl.methods[i].span);
		}
		for (decl in program.interfaces) {
			declareType(decl.name, DeclarationKind.Interface, decl.span);
			interfaces.set(decl.name, decl);
			var internalSpan = decl.visibility.isInternal() ? decl.span : null;
			if (internalSpan != null)
				internalTypes.set(decl.name, internalSpan);
			typeEntries.set(SymbolTable.intern(decl.name), new ResolvedTypeEntry(InterfaceType(decl), internalSpan));
			checkUniqueMembers(decl.name, decl.fields.length, i -> decl.fields[i].name, i -> decl.fields[i].span,
				decl.methods.length, i -> decl.methods[i].name, i -> decl.methods[i].span);
		}
		for (decl in program.classes) {
			declareType(decl.name, DeclarationKind.Class, decl.span);
			classes.set(decl.name, decl);
			var internalSpan = decl.visibility.isInternal() ? decl.span : null;
			if (internalSpan != null)
				internalTypes.set(decl.name, internalSpan);
			typeEntries.set(SymbolTable.intern(decl.name), new ResolvedTypeEntry(ClassType(decl), internalSpan));
			checkUniqueMembers(decl.name, decl.fields.length, i -> decl.fields[i].name, i -> decl.fields[i].span,
				decl.methods.length, i -> decl.methods[i].name, i -> decl.methods[i].span);
		}
		for (fn in program.functions) {
			// A module-level function and a field of the module's class of the same name have one path, `Mod.f`: Haxe resolves
			// it to the function, silently. Here the two declarations are an error, so `Mod.f` always means one of them.
			if (hasMember(fn.name))
				fail('Module-level function "${compiler.core.QualifiedName.last(fn.name)}" has the name of a field of its module\'s class ${compiler.core.QualifiedName.parentOrEmpty(fn.name)}; rename one of them',
					fn.span);
			if (moduleFunctions.exists(fn.name))
				fail('Duplicate declaration "${fn.name}"', fn.span);
			moduleFunctions.set(fn.name, fn.span);
		}
		indexProgramTypeConstraints(program);
	}

	function checkUniqueNames(owner:String, names:Array<String>, spans:Array<SourceSpan>):Void {
		var count = names.length;
		if (count <= 1)
			return;
		if (count <= 16) {
			for (i in 1...count) {
				var name = names[i];
				for (j in 0...i)
					if (names[j] == name)
						fail('Duplicate declaration "$owner.$name"', spans[i]);
			}
			return;
		}
		var seen:Map<String, Bool> = [];
		for (i in 0...count) {
			var name = names[i];
			if (seen.exists(name))
				fail('Duplicate declaration "$owner.$name"', spans[i]);
			seen.set(name, true);
		}
	}

	function checkUniqueMembers(owner:String, firstCount:Int, firstName:(Int) -> String, firstSpan:(Int) -> SourceSpan,
			secondCount:Int, secondName:(Int) -> String, secondSpan:(Int) -> SourceSpan):Void {
		var total = firstCount + secondCount;
		if (total <= 1)
			return;
		if (total <= 16) {
			for (i in 0...firstCount) {
				var name = firstName(i);
				for (j in 0...i)
					if (firstName(j) == name)
						fail('Duplicate declaration "$owner.$name"', firstSpan(i));
			}
			for (i in 0...secondCount) {
				var name = secondName(i);
				for (j in 0...firstCount)
					if (firstName(j) == name)
						fail('Duplicate declaration "$owner.$name"', secondSpan(i));
				for (j in 0...i)
					if (secondName(j) == name)
						fail('Duplicate declaration "$owner.$name"', secondSpan(i));
			}
			return;
		}
		var seen:Map<String, Bool> = [];
		for (i in 0...firstCount) {
			var name = firstName(i);
			if (seen.exists(name))
				fail('Duplicate declaration "$owner.$name"', firstSpan(i));
			seen.set(name, true);
		}
		for (i in 0...secondCount) {
			var name = secondName(i);
			if (seen.exists(name))
				fail('Duplicate declaration "$owner.$name"', secondSpan(i));
			seen.set(name, true);
		}
	}

	public function connectShapes():Void
		validateCycles();

	/**
	 * Checks the signatures of `program`'s declarations. A class's, an enum's and an interface's checks are its declaration's:
	 * with `recorded` what they read is recorded under its unit, and a declaration whose record holds is not checked again.
	 */
	public function validateProgramSignatures(program:AstProgram, ?recorded:RecordedChecks):Void {
		validateSignatures(program, recorded);
		conversions.validate();
	}

	/** `validateProgramSignatures` without the check of the abstracts' conversions together, which are every abstract's. */
	public function validateSignatures(program:AstProgram, recorded:Null<RecordedChecks>):Void {
		var keptStdlib = recorded == null ? null : recorded.keptStdlib;
		for (decl in program.abstracts) {
			var substitutions = declarationSubstitutions(decl.name, decl.typeParameters);
			resolve(decl.underlying, decl.span, substitutions);
			var fromKeys = new SymbolMap<Bool>(), toKeys = new SymbolMap<Bool>();
			for (type in decl.fromTypes)
				validateAbstractConversion(decl.name, "from", resolve(type, decl.span, substitutions), fromKeys,
					decl.span);
			for (type in decl.toTypes)
				validateAbstractConversion(decl.name, "to", resolve(type, decl.span, substitutions), toKeys, decl.span);
			if (keptStdlib != null && decl.span.file.isStandardLibrarySource
				&& keptStdlib(decl.span.file.origin.path))
				continue;
			for (method in decl.methods)
				resolveFunction(method, decl.name, substitutions);
			validateIndexMethods(decl);
			if (decl.dimension != null)
				dimensionOfAbstract(decl.name);
		}
		if (recorded == null) {
			for (decl in program.enums)
				checkEnum(decl);
			for (decl in program.interfaces)
				checkInterface(decl);
			for (decl in program.classes)
				checkClass(decl);
		} else
			checkRecorded(program, recorded);
		for (fn in program.functions) {
			if (keptStdlib != null && fn.span.file.isStandardLibrarySource && keptStdlib(fn.span.file.origin.path))
				continue;
			resolveFunction(fn, fn.name);
		}
		var exposure = internalExposure();
		if (exposure != null)
			exposure.others(program);
	}

	function checkRecorded(program:AstProgram, recorded:RecordedChecks):Void {
		var reads = recorded.reads, depth = reads.depth, kept = recorded.kept;
		bindReads(reads);
		try {
			for (decl in program.enums) {
				var path = decl.span.file.origin.path;
				if (kept(decl.name, path))
					continue;
				reads.beginDeclaration(decl.name, path, NO_METHODS);
				checkEnum(decl);
				reads.endTo(depth);
			}
			for (decl in program.interfaces) {
				var path = decl.span.file.origin.path;
				if (kept(decl.name, path))
					continue;
				reads.beginDeclaration(decl.name, path, decl.methods);
				checkInterface(decl);
				reads.endTo(depth);
			}
			for (decl in program.classes) {
				var path = decl.span.file.origin.path;
				if (kept(decl.name, path))
					continue;
				reads.beginDeclaration(decl.name, path, decl.methods);
				checkClass(decl);
				reads.endTo(depth);
			}
		} catch (error:Exception) {
			reads.endTo(depth);
			throw error;
		}
		if (recorded.verify)
			verifyKept(program, kept);
	}

	/** Makes the checks of the declarations whose records held: one that fails now read something its record does not have. */
	function verifyKept(program:AstProgram, kept:(name:String, path:String) -> Bool):Void {
		var name = "";
		try {
			for (decl in program.enums)
				if (kept(name = decl.name, decl.span.file.origin.path))
					enumChecks(decl);
			for (decl in program.interfaces)
				if (kept(name = decl.name, decl.span.file.origin.path))
					interfaceChecks(decl);
			for (decl in program.classes)
				if (kept(name = decl.name, decl.span.file.origin.path))
					classChecks(decl);
		} catch (error:CompileError) {
			throw new InternalError('The record of the declaration of "$name" holds, but its checks now fail: ${error.message}');
		}
	}

	@:processWide("empty method list, never mutated")
	static final NO_METHODS:Array<AstFunction> = [];

	inline function unchecked(name:String):Bool {
		var symbol = SymbolTable.intern(name);
		if (checked.exists(symbol))
			return false;
		checked.set(symbol, true);
		return true;
	}

	/**
	 * Makes the checks of an enum's declaration, once for this index: whoever records the declaration's unit makes them while
	 * it records, so that a record of a declaration always has what its checks read (`checkInterface` and `checkClass` alike).
	 */
	public function checkEnum(decl:AstEnum):Void
		if (unchecked(decl.name))
			enumChecks(decl);

	public function checkInterface(decl:AstInterface):Void
		if (unchecked(decl.name))
			interfaceChecks(decl);

	public function checkClass(decl:AstClass):Void
		if (unchecked(decl.name))
			classChecks(decl);

	function enumChecks(decl:AstEnum):Void {
		var substitutions = declarationSubstitutions(decl.name, decl.typeParameters);
		for (caseDecl in decl.cases)
			for (parameter in caseDecl.params)
				resolve(parameter.type, parameter.span, substitutions);
		var exposure = internalExposure();
		if (exposure != null)
			exposure.enumDeclaration(decl);
	}

	function interfaceChecks(decl:AstInterface):Void {
		var substitutions = declarationSubstitutions(decl.name, decl.typeParameters);
		for (method in decl.methods)
			resolveFunction(method, decl.name, substitutions, true);
		var exposure = internalExposure();
		if (exposure != null)
			exposure.interfaceDeclaration(decl);
	}

	function classChecks(decl:AstClass):Void {
		var substitutions = declarationSubstitutions(decl.name, decl.typeParameters);
		// An unannotated field's type is checked when its initializer is typed; without one, nothing in it can give the type.
		for (field in decl.fields)
			if (field.type != null)
				types.fieldType(decl.name, field, substitutions);
			else if (field.initializer == null)
				throw new CompileError(new Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Cannot infer type of field "${field.name}" without an initializer', field.span));
		for (method in decl.methods)
			resolveFunction(method, decl.name, substitutions, true);
		var exposure = internalExposure();
		if (exposure != null)
			exposure.classDeclaration(decl);
		validateAbstractMethods(decl);
		validateInheritedMethods(decl);
	}

	/** The check that no public declaration names an internal type, when the program has one. */
	function internalExposure():Null<InternalExposure> {
		var known = exposure;
		if (known == null && !compiler.core.Maps.isEmpty(internalTypes))
			exposure = known = new InternalExposure(internalTypes, this);
		return known;
	}

	/** Records that the unit being typed read what `name` means, when it names a type: whether it is internal is part of that. */
	public function readNamedType(name:String):Void {
		var recorder = reads;
		if (recorder != null && recorder.recording) {
			var known = SymbolTable.known(name);
			if (!known.isNone() && typeEntries.exists(known))
				recorder.read(FactAspect.Shape, name);
		}
	}

	function validate(program:AstProgram):DeclarationIndex {
		connectShapes();
		validateProgramSignatures(program);
		return this;
	}

	/** Shared empty substitution map; never mutated. */
	@:processWide("the substitutions of every type without parameters: a resolution that binds more copies them first")
	public static final NO_SUBSTITUTIONS:Map<String, CompilerType> = new Map();

	/** No substitutions: resolution only reads them. */
	static final noSubstitutions:compiler.core.ReadOnlyMap<String, CompilerType> = NO_SUBSTITUTIONS;

	/**
	 * `resolving` (the aliases and abstracts being resolved, to report cycles) is made when the first one is entered, and is
	 * passed down from there: most types name neither.
	 */
	public function resolve(type:AstType, ?span:SourceSpan,
			?substitutions:compiler.core.ReadOnlyMap<String, CompilerType>):CompilerType
		return resolveInner(type, span == null ? fallbackSpan : span, null,
			substitutions == null ? noSubstitutions : substitutions, span == null);

	/**
	 * Resolve a constructor qualifier through typedefs, preserving bound enum arguments. A generic typedef
	 * (`typedef Choice<T> = Option<T>`) is followed to the enum it names instead: its constructors take their arguments as the
	 * enum's own do.
	 */
	public function enumQualifierType(name:String):Null<CompilerType> {
		var current = name, followed:Null<Map<String, Bool>> = null;
		while (true) {
			var entry = typeEntry(current);
			if (entry == null) {
				readShape(current);
				return null;
			}
			entry.recordShape(reads, current);
			switch entry.kind {
				case EnumType(_):
					return entry.bareNominal(current, NominalKind.Enum);
				case AliasType(alias) if (alias.typeParameters.length != 0):
					var target = aliasTarget(alias);
					if (target == null)
						return null;
					followed = follow(followed, current, target);
					if (followed == null)
						return null;
					current = target;
				case AliasType(alias):
					var resolved = resolve(NamedType(current), alias.span);
					return switch resolved {
						case TInstance(Enum, _, _): resolved;
						case _: null;
					};
				default:
					return null;
			}
		}
	}

	/**
	 * The enum abstract `name` declares or, through typedefs, names; values are reached through either, as in Haxe. A typedef is
	 * followed to the declaration it names, not resolved: a generic one (`typedef Rest<T> = std.Rest<T>`) names its statics
	 * without type arguments.
	 */
	public function enumAbstractQualifier(name:String):Null<String> {
		var current = name, followed:Null<Map<String, Bool>> = null;
		while (true) {
			var entry = typeEntry(current);
			if (entry == null) {
				readShape(current);
				return null;
			}
			entry.recordShape(reads, current);
			switch entry.kind {
				case AbstractType(decl) if (decl.values != null):
					return current;
				case AliasType(alias):
					var target = aliasTarget(alias);
					if (target == null)
						return null;
					followed = follow(followed, current, target);
					if (followed == null)
						return null;
					current = target;
				default:
					return null;
			}
		}
	}

	/** The declaration typedef `alias` names (`std.Rest` for `typedef Rest<T> = std.Rest<T>`); null for any other type, or a parameter of its own. */
	static function aliasTarget(alias:AstTypeAlias):Null<String>
		return switch alias.type {
			case NamedType(target) | AppliedType(target, _) if (alias.typeParameters.indexOf(target) < 0): target;
			default: null;
		};

	/**
	 * `followed`, made when null, with the typedef `from` it follows to `target`; null when `target` was followed already: a cycle of
	 * typedefs names nothing.
	 */
	static function follow(followed:Null<Map<String, Bool>>, from:String, target:String):Null<Map<String, Bool>> {
		var made = followed ?? [];
		made.set(from, true);
		return made.exists(target) ? null : made;
	}

	var boundTypes:Null<DeclarationTypes> = null;
	var declaredTypesCache:Null<DeclaredTypes> = null;

	/**
	 * The resolved types of declarations: the declared ones (DeclaredTypes) until the typer binds its table
	 * (TypingSession.bindSemantic). Every reader of a field's type or a function's signature asks here.
	 */
	public var types(get, never):DeclarationTypes;

	function get_types():DeclarationTypes {
		var current = boundTypes;
		return current != null ? current : declaredTypes;
	}

	/** Gives the typer's table, which answers for declarations whose type their initializer or body gives. */
	public function bindTypes(table:DeclarationTypes):Void
		boundTypes = table;

	/** The declared types, as the syntax gives them, which the typer's table falls back on. */
	public var declaredTypes(get, never):DeclaredTypes;

	function get_declaredTypes():DeclaredTypes {
		var current = declaredTypesCache;
		if (current == null) {
			current = new DeclaredTypes(this);
			declaredTypesCache = current;
		}
		return current;
	}

	/**
	 * A field's annotation. An unannotated field has none: its type is its initializer's, which only the typer's table gives
	 * (`DeclarationTypeTable`), so reading it before typing is a compiler bug.
	 */
	public function declaredFieldType(owner:String, field:AstField):AstType {
		var type = field.type;
		if (type == null)
			throw new InternalError('The type of unannotated field "$owner.${field.name}" is read before the typer gives it');
		return type;
	}

	public function symbol(kind:DeclarationKind, name:String):Null<DeclarationSymbol> {
		var key = '$kind:$name';
		var found = symbols.get(key);
		if (found == null) {
			var materialize = onMissingType;
			if (materialize != null) {
				materialize(symbolLookupTarget(kind, name));
				found = symbols.get(key);
			}
		}
		return found;
	}

	static function symbolLookupTarget(kind:DeclarationKind, name:String):String
		return switch kind {
			case Member | EnumCase:
				var owner = compiler.core.QualifiedName.parentOrEmpty(name);
				owner == "" ? name : owner;
			default: name;
		};

	public function typeParameterSatisfies(actual:CompilerType, expected:CompilerType):Bool
		return typeParameterSatisfiesWithin(actual, expected, []);

	function typeParameterSatisfiesWithin(actual:CompilerType, expected:CompilerType, visiting:Array<String>):Bool
		return switch actual {
			case TTypeParameter(owner, parameter):
				var ownerSym = owner.symbol,
					ownerConstraints = typeConstraints.get(ownerSym);
				if (ownerConstraints == null) {
					var materialize = onMissingType;
					if (materialize != null && !typeParametersByOwner.exists(ownerSym)) {
						materialize(owner.name);
						ownerConstraints = typeConstraints.get(ownerSym);
					}
				}
				var paramSym = SymbolTable.known(parameter),
					constraints = ownerConstraints == null || paramSym.isNone() ? null : ownerConstraints.get(paramSym);
				if (constraints == null)
					false;
				else {
					var key = '${owner.name}:$parameter';
					if (visiting.indexOf(key) >= 0) false;
					else {
						var substitutions = typeParametersByOwner.get(ownerSym) ?? noSubstitutions;
						var found = false;
						for (constraint in constraints) {
							var bound = resolve(constraint.type, constraint.span, substitutions);
							if (TypeRelations.equals(bound, expected)
								|| inheritance.reaches(bound, expected)
								|| (isReferenceBound(expected) && isClassType(bound))
								|| (representationName(bound) == StructProperties.PORTABLE_TYPE_NAME
								&& representationName(expected) == StructProperties.FLAT_TYPE_NAME)
								|| typeParameterSatisfiesWithin(bound, expected, visiting.concat([key])))
								found = true;
						}
						found;
					}
				}
			case _: false;
		};

	/**
	 * The bounds of the type parameter `type`, its constraints resolved in declaration order (`Measured` for `T:Measured`,
	 * `Readable` then `Writable` for `T:(Readable, Writable)`), a bound that is a type parameter replaced by its own; empty for
	 * another type or a parameter without constraints.
	 */
	public function typeParameterBounds(type:CompilerType):Array<CompilerType> {
		var bounds:Array<CompilerType> = [];
		switch type {
			case TTypeParameter(owner, _):
				if (onMissingType == null && typeConstraints.get(owner.symbol) == null)
					return bounds;
			default:
				return bounds;
		}
		collectBounds(type, bounds, []);
		return bounds;
	}

	function collectBounds(type:CompilerType, bounds:Array<CompilerType>, visiting:Array<String>):Void
		switch type {
			case TTypeParameter(owner, parameter):
				var ownerSym = owner.symbol,
					ownerConstraints = typeConstraints.get(ownerSym);
				if (ownerConstraints == null) {
					var materialize = onMissingType;
					if (materialize != null && !typeParametersByOwner.exists(ownerSym)) {
						materialize(owner.name);
						ownerConstraints = typeConstraints.get(ownerSym);
					}
				}
				var paramSym = SymbolTable.known(parameter),
					constraints = ownerConstraints == null || paramSym.isNone() ? null : ownerConstraints.get(paramSym);
				if (constraints == null)
					return;
				var key = '${owner.name}:$parameter';
				if (visiting.indexOf(key) >= 0)
					return;
				visiting.push(key);
				var substitutions = typeParametersByOwner.get(ownerSym) ?? noSubstitutions;
				for (constraint in constraints) {
					var bound = resolve(constraint.type, constraint.span, substitutions);
					switch bound {
						case TTypeParameter(_, _): collectBounds(bound, bounds, visiting);
						default: bounds.push(bound);
					}
				}
			default:
		}

	static function isReferenceBound(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Interface, nominal, _) if (nominal == DeclarationId.REFERENCE): true;
			case _: false;
		};

	/** A class, not a struct: every class conforms to `Reference` without declaring it (ADR 0013). */
	function isClassType(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Class, name, _):
				var header = classes.headerById(name.symbol);
				header != null && header.isStruct != true;
			case _: false;
		};

	static function representationName(type:CompilerType):Null<String>
		return switch type {
			case TInstance(NominalKind.Interface, name, _) if (StructProperties.isConstraintName(name.name)): name.name;
			case _: null;
		};

	function indexProgramTypeConstraints(program:AstProgram):Void {
		for (alias in program.aliases)
			indexTypeParameters(alias.name, alias.typeParameters, alias.typeConstraints);
		for (enumDecl in program.enums) {
			indexTypeParameters(enumDecl.name, enumDecl.typeParameters, enumDecl.typeConstraints);
			if (enumDecl.methods != null)
				for (method in enumDecl.methods)
					indexMethodTypeParameters(enumDecl.name, method);
		}
		for (abstractDecl in program.abstracts) {
			indexTypeParameters(abstractDecl.name, abstractDecl.typeParameters, abstractDecl.typeConstraints);
			for (method in abstractDecl.methods)
				indexMethodTypeParameters(abstractDecl.name, method);
		}
		for (interfaceDecl in program.interfaces) {
			indexTypeParameters(interfaceDecl.name, interfaceDecl.typeParameters, interfaceDecl.typeConstraints);
			for (method in interfaceDecl.methods)
				indexMethodTypeParameters(interfaceDecl.name, method);
		}
		for (classDecl in program.classes) {
			indexTypeParameters(classDecl.name, classDecl.typeParameters, classDecl.typeConstraints);
			for (method in classDecl.methods)
				indexMethodTypeParameters(classDecl.name, method);
		}
		for (fn in program.functions)
			indexTypeParameters(fn.name, fn.typeParameters == null ? [] : fn.typeParameters, fn.typeConstraints);
	}

	/** A method's type parameters, under its qualified name: made only for a method that constrains one. */
	inline function indexMethodTypeParameters(owner:String, method:AstFunction):Void {
		var constraints = method.typeConstraints;
		if (constraints != null && constraints.length > 0)
			indexTypeParameters(owner + "." + method.name, method.typeParameters == null ? [] : method.typeParameters,
				constraints);
	}

	public function indexLocalTypeParameters(owner:String, substitutions:Map<String, CompilerType>,
			constraints:Array<AstTypeConstraint>):Void {
		if (constraints.length == 0)
			return;
		var ownerSym = SymbolTable.intern(owner);
		if (typeParametersByOwner.exists(ownerSym))
			return;
		if (isWorker) {
			var owners = localOwners;
			if (owners == null) {
				// The tables are the parent's, which the other workers read: this clone indexes into copies of its own.
				typeParametersByOwner = typeParametersByOwner.copy();
				typeConstraints = typeConstraints.copy();
				localOwners = owners = [];
			}
			owners.push(ownerSym);
		}
		typeParametersByOwner.set(ownerSym, substitutions);
		indexConstraints(ownerSym, constraints);
	}

	/** Takes the local generic functions `worker` indexed in a parallel wave, as typing their bodies here would have. */
	public function mergeLocalTypeParameters(worker:DeclarationIndex):Void {
		var owners = worker.localOwners;
		if (owners != null)
			for (owner in owners) {
				var parameters = worker.typeParametersByOwner.get(owner),
					constraints = worker.typeConstraints.get(owner);
				if (!typeParametersByOwner.exists(owner) && parameters != null && constraints != null) {
					typeParametersByOwner.set(owner, parameters);
					typeConstraints.set(owner, constraints);
				}
			}
	}

	function indexTypeParameters(owner:String, parameters:Array<String>,
			constraints:Null<Array<AstTypeConstraint>>):Void {
		if (constraints != null && constraints.length > 0) {
			var ownerId = DeclarationId.of(owner);
			typeParametersByOwner.set(ownerId.symbol,
				[for (name in parameters) name => TTypeParameter(ownerId, name)]);
			indexConstraints(ownerId.symbol, constraints);
		}
	}

	function indexConstraints(ownerSym:SymbolId, constraints:Array<AstTypeConstraint>):Void {
		var ownerMap = typeConstraints.get(ownerSym);
		if (ownerMap == null)
			typeConstraints.set(ownerSym, ownerMap = new SymbolMap());
		for (constraint in constraints) {
			var paramSym = SymbolTable.intern(constraint.parameter),
				entries = ownerMap.get(paramSym);
			if (entries == null)
				ownerMap.set(paramSym, entries = []);
			entries.push(constraint);
		}
	}

	function resolveInner(type:AstType, span:SourceSpan, resolving:Null<SymbolMap<Bool>>,
			substitutions:compiler.core.ReadOnlyMap<String, CompilerType>, syntheticSpan:Bool = false):CompilerType
		return switch type {
			case ErrorType(_): TDynamic;
			case IntType: TInt;
			case BoolType: TBool;
			case FloatType: TFloat;
			case StringType: TString;
			case VoidType: TVoid;
			case InferredType:
				fail("Unresolved inferred type", span);
				TDynamic;
			case NativeAbstractType(declaration, tag):
				if (!PlatformAbi.acceptsNativeTag(declaration)
					&& (!abstracts.exists(declaration)
					|| abstractRepresentation(abstracts.get(declaration)) != "nativeAbstract"))
					fail('Type "$declaration" does not accept a native ABI tag', span);
				TNativeAbstract(tag);
			case NamedType(name):
				switch name {
					case "Dynamic": TDynamic;
					case StdlibNames.INT64, "Int64": TInt64;
					case StdlibNames.BYTES: TBytes;
					case StdlibNames.RAW_BYTES: THlBytes;
					case "Flat": CompilerTypes.FLAT_INTERFACE;
					case "Portable": CompilerTypes.PORTABLE_INTERFACE;
					default:
						var scalar = compiler.ffi.NativeLayout.scalarTag(name);
						scalar != null ? CompilerTypes.nativeScalar(scalar) : resolveNamedType(name, span, resolving,
							substitutions, syntheticSpan);
				}
			case AppliedType(name, arguments):
				if (name == "KeyPath" || name == "WritableKeyPath") {
					requireVisible(name, span);
					if (arguments.length != 2)
						fail('Type "$name" expects 2 type arguments, got ${arguments.length}', span);
					TKeyPath(resolveInner(arguments[0], span, resolving, substitutions, syntheticSpan),
						resolveInner(arguments[1], span, resolving, substitutions, syntheticSpan),
						name == "WritableKeyPath");
				} else if (name == "Iterator" || name == "Iterable") {
					requireVisible(name, span);
					if (arguments.length != 1)
						fail('Type "$name" expects 1 type argument, got ${arguments.length}', span);
					IterationProtocol.contract(name,
						resolveInner(arguments[0], span, resolving, substitutions, syntheticSpan));
				} else if (name == "KeyValueIterator" || name == "KeyValueIterable") {
					requireVisible(name, span);
					if (arguments.length != 2)
						fail('Type "$name" expects 2 type arguments, got ${arguments.length}', span);
					IterationProtocol.keyValueContract(name,
						resolveInner(arguments[0], span, resolving, substitutions, syntheticSpan),
						resolveInner(arguments[1], span, resolving, substitutions, syntheticSpan));
				} else {
					var entry = typeEntry(name);
					if (entry != null) {
						if (entry.internalSpan != null && span != fallbackSpan)
							InternalAccess.require(sourcePackages, name, entry.internalSpan, span);
						entry.recordShape(reads, name);
						switch entry.kind {
							case AliasType(alias):
								if (isPlaceholderAliasDecl(alias)) {
									for (argument in arguments)
										resolveInner(argument, span, resolving, substitutions, syntheticSpan);
									TDynamic;
								} else {
									if (arguments.length != alias.typeParameters.length)
										fail('Type "$name" expects ${alias.typeParameters.length} type arguments, got ${arguments.length}',
											span);
									var resolvedArguments = [
										for (argument in arguments)
											resolveInner(argument, span, resolving, substitutions, syntheticSpan)
									];
									var aliasSubstitutions = substitutions.copy();
									for (i in 0...alias.typeParameters.length)
										aliasSubstitutions.set(alias.typeParameters[i], resolvedArguments[i]);
									if (alias.typeConstraints != null && alias.typeConstraints.length > 0)
										validateTypeArguments(name, alias.typeConstraints, aliasSubstitutions, span);
									resolveAlias(alias, entry.id(name).symbol, resolving, aliasSubstitutions);
								}
							case AbstractType(decl):
								if (arguments.length != decl.typeParameters.length)
									fail('Type "$name" expects ${decl.typeParameters.length} type arguments, got ${arguments.length}',
										span);
								var resolvedArguments = [
									for (argument in arguments)
										resolveInner(argument, span, resolving, substitutions, syntheticSpan)
								];
								var abstractSubstitutions = substitutions.copy();
								for (index in 0...arguments.length)
									abstractSubstitutions.set(decl.typeParameters[index], resolvedArguments[index]);
								if (decl.typeConstraints != null && decl.typeConstraints.length > 0)
									validateTypeArguments(name, decl.typeConstraints, abstractSubstitutions, span);
								CompilerTypes.abstractType(entry.id(name), resolvedArguments,
									resolveAbstract(decl, span, resolving, abstractSubstitutions));
							case ClassType(_) | InterfaceType(_) | EnumType(_):
								var parameters:Array<String>,
									constraints:Null<Array<AstTypeConstraint>>,
									kind:NominalKind;
								switch entry.kind {
									case ClassType(found):
										parameters = found.typeParameters;
										constraints = found.typeConstraints;
										kind = isNativeValueClass(found) ? NominalKind.NativeValue : NominalKind.Class;
									case InterfaceType(found):
										parameters = found.typeParameters;
										constraints = found.typeConstraints;
										kind = NominalKind.Interface;
									case EnumType(found):
										parameters = found.typeParameters;
										constraints = found.typeConstraints;
										kind = NominalKind.Enum;
									default:
										throw new InternalError('Missing nominal declaration "$name"');
								}
								if (arguments.length != parameters.length)
									fail('Type "$name" expects ${parameters.length} type arguments, got ${arguments.length}',
										span);
								var resolvedArguments = [
									for (argument in arguments)
										resolveInner(argument, span, resolving, substitutions, syntheticSpan)
								];
								if (constraints != null && constraints.length > 0) {
									var applied:Map<String, CompilerType> = [];
									for (index in 0...parameters.length)
										applied.set(parameters[index], resolvedArguments[index]);
									validateTypeArguments(name, constraints, applied, span);
								}
								CompilerTypes.instance(kind, entry.id(name), resolvedArguments);
						}
					} else {
						readShape(name);
						rejectLeftOut(name, span);
						if (isKnownNonGenericType(name, substitutions)) {
							fail('Type "$name" does not accept type arguments', span);
							TDynamic;
						} else {
							var tolerant = tolerated != null || tolerateUnresolvedReadOnly;
							if (tolerant)
								for (argument in arguments)
									resolveInner(argument, span, resolving, substitutions, syntheticSpan);
							var unknown = Diagnostic.unresolved(DiagnosticCode.LOOKUP_OR_DECLARATION,
								UnresolvedNameKind.WantedType, name, span);
							if (!tolerant || syntheticSpan || !tolerate(unknown))
								throw new CompileError(unknown);
							TDynamic;
						}
					}
				}
			case ArrayType(element):
				CompilerTypes.array(resolveInner(element, span, resolving, substitutions, syntheticSpan));
			case MapType(key, value):
				CompilerTypes.map(resolveInner(key, span, resolving, substitutions, syntheticSpan),
					resolveInner(value, span, resolving, substitutions, syntheticSpan));
			case NullableType(element):
				CompilerTypes.nullable(resolveInner(element, span, resolving, substitutions, syntheticSpan));
			case FunctionType(arguments, result, flags):
				CompilerTypes.fn([
					for (argument in arguments)
						resolveInner(argument, span, resolving, substitutions, syntheticSpan)
				], resolveInner(result, span, resolving, substitutions, syntheticSpan), ArgumentFlags.canonical(flags));
			case AnonymousType(parsedFields):
				var fields:Array<AnonymousField> = [];
				fillAnonymousFields(parsedFields, span, resolving, substitutions, fields);
				TAnonymous(compiler.semantic.SemanticSignature.anonymousTypeName(fields), fields);
		};

	static function isKnownNonGenericType(name:String,
			substitutions:compiler.core.ReadOnlyMap<String, CompilerType>):Bool
		return substitutions.exists(name)
			|| name == "Dynamic"
			|| name == "Any"
			|| name == StdlibNames.ANY
			|| name == StdlibNames.INT64
			|| name == "Int64"
			|| name == StdlibNames.BYTES
			|| name == StdlibNames.RAW_BYTES
			|| name == "Flat"
			|| name == "Portable"
			|| PlatformAbi.isType(name)
			|| compiler.ffi.NativeLayout.scalarTag(name) != null;

	/**
	 * Resolves declared fields into `target`, sorted by name. The fields are built aside and copied in at the end, so
	 * a structure that refers to itself sees an empty `target` until it is complete, never a partial one.
	 */
	function fillAnonymousFields(parsedFields:Array<compiler.syntax.Ast.AstAnonymousField>, span:SourceSpan,
			resolving:Null<SymbolMap<Bool>>,
			substitutions:compiler.core.ReadOnlyMap<String, CompilerType>, target:Array<AnonymousField>):Void {
		var fields:Array<AnonymousField> = [for (field in parsedFields)
			{
				name: field.name,
				type: field.optional ? optionalFieldType(resolveInner(field.type, field.span, resolving,
					substitutions)) : resolveInner(field.type, field.span, resolving, substitutions),
				optional: field.optional,
				isFinal: field.isFinal,
				readOnly: field.readOnly,
				readAccess: field.readAccess,
				writeAccess: field.writeAccess
			}];
		fields.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		for (i in 1...fields.length)
			if (fields[i - 1].name == fields[i].name)
				fail('Duplicate anonymous field "${fields[i].name}"', span);
		for (field in fields)
			target.push(field);
	}

	function validateTypeArguments(name:String, constraints:Null<Array<AstTypeConstraint>>,
			substitutions:compiler.core.ReadOnlyMap<String, CompilerType>,
			span:SourceSpan):Void {
		if (constraints == null)
			return;
		var relations = new TypeRelations(this);
		for (constraint in constraints) {
			var actual = substitutions.get(constraint.parameter),
				expected = resolve(constraint.type, constraint.span, substitutions);
			if (actual == null || !relations.satisfiesConstraint(actual, expected)) {
				var detail = actual == null ? null : relations.constraintFailure(actual, expected);
				if (actual != null && relations.structureCapabilityFailure(actual, expected))
					throw new CompileError(new Diagnostic(DiagnosticCode.CONFORMANCE,
						'Type argument for "${constraint.parameter}" does not satisfy constraint: $detail', span));
				fail('Type argument for "${constraint.parameter}" on "$name" does not satisfy constraint "${compiler.semantic.SemanticSignature.type(expected)}"'
					+ (detail == null ? "" : ': $detail'),
					span);
			}
		}
	}

	function resolveNamedType(name:String, span:SourceSpan, resolving:Null<SymbolMap<Bool>>,
			substitutions:compiler.core.ReadOnlyMap<String, CompilerType>, syntheticSpan:Bool = false):CompilerType {
		if (substitutions != noSubstitutions && !isEmpty(substitutions)) {
			var substituted = substitutions.get(name);
			if (substituted != null)
				return substituted;
		}
		var entry = typeEntry(name);
		if (entry != null) {
			if (entry.internalSpan != null && span != fallbackSpan)
				InternalAccess.require(sourcePackages, name, entry.internalSpan, span);
			entry.recordShape(reads, name);
			return switch entry.kind {
				case AliasType(alias):
					if (alias.typeParameters.length != 0)
						fail('Type "$name" expects ${alias.typeParameters.length} type arguments, got 0', span);
					resolveAlias(alias, entry.id(name).symbol, resolving, substitutions);
				case AbstractType(decl):
					if (decl.typeParameters.length != 0)
						fail('Type "$name" expects ${decl.typeParameters.length} type arguments, got 0', span);
					var primitive = primitiveAbstractRepresentation(decl);
					primitive != null ? entry.bareAbstract(name, primitive) : CompilerTypes.abstractType(entry.id(name),
						CompilerTypes.EMPTY_TYPES, resolveAbstract(decl, span, resolving, substitutions));
				case InterfaceType(interfaceDecl):
					if (interfaceDecl.typeParameters.length != 0)
						fail('Type "$name" expects ${interfaceDecl.typeParameters.length} type arguments, got 0', span);
					entry.bareNominal(name, NominalKind.Interface);
				case EnumType(enumDecl):
					if (enumDecl.typeParameters.length != 0)
						fail('Type "$name" expects ${enumDecl.typeParameters.length} type arguments, got 0', span);
					entry.bareNominal(name, NominalKind.Enum);
				case ClassType(classDecl):
					if (classDecl.typeParameters.length != 0)
						fail('Type "$name" expects ${classDecl.typeParameters.length} type arguments, got 0', span);
					entry.bareNominal(name,
						isNativeValueClass(classDecl) ? NominalKind.NativeValue : NominalKind.Class);
			};
		}
		readShape(name);
		if (PlatformAbi.isType(name))
			return PlatformAbi.valueType(name);
		rejectLeftOut(name, span);
		var unknown = Diagnostic.unresolved(DiagnosticCode.LOOKUP_OR_DECLARATION, UnresolvedNameKind.WantedType, name,
			span);
		if (syntheticSpan || !tolerate(unknown))
			throw new CompileError(unknown);
		return TDynamic;
	}

	/**
		Whether an editor's analysis goes on past `unknown`, a name there is not (`tolerated`): then it is recorded, once, and
		the caller types the name as `Dynamic`. False in a build, where the caller fails with it.
	 **/
	public function tolerate(unknown:Diagnostic):Bool {
		var tolerated = this.tolerated, toleratedIn = this.toleratedIn;
		if (tolerated == null || toleratedIn == null)
			return tolerateUnresolvedReadOnly;
		for (known in tolerated)
			if (known.message == unknown.message && known.span.file.path == unknown.span.file.path
				&& known.span.start == unknown.span.start)
				return true;
		tolerated.push(unknown);
		toleratedIn.push(typingFunction);
		return true;
	}

	/** Whether any type in this index (or a lazy materializer) may be `internal`. */
	public inline function hasInternalTypes():Bool
		return onMissingType != null || !compiler.core.Maps.isEmpty(internalTypes);

	/**
	 * Requires that the source at `span`, where the type `name` is written, may name it: a type written `internal` is named
	 * only in its own package (`InternalAccess`). A type the compiler resolves for the program as a whole is not checked.
	 */
	public function requireVisible(name:String, span:SourceSpan):Void {
		if (!hasInternalTypes())
			return;
		var declared = internalTypes.get(name);
		if (declared == null) {
			var materialize = onMissingType;
			var sym = SymbolTable.known(name);
			if (materialize != null && (sym.isNone() || !typeEntries.exists(sym))) {
				materialize(name);
				declared = internalTypes.get(name);
			}
		}
		if (declared != null && span != fallbackSpan)
			InternalAccess.require(sourcePackages, name, declared, span);
	}

	/** Whether the type `name` is written `internal`. */
	public function isInternalType(name:String):Bool {
		if (!hasInternalTypes())
			return false;
		if (internalTypes.exists(name))
			return true;
		var materialize = onMissingType;
		var sym = SymbolTable.known(name);
		if (materialize != null && (sym.isNone() || !typeEntries.exists(sym))) {
			materialize(name);
			return internalTypes.exists(name);
		}
		return false;
	}

	/**
	 * Non-generic aliases resolved with no type-parameter substitutions. Resolving an alias rebuilds its whole
	 * type tree, including the spelled-out name of every anonymous type in it, and large projects mention the
	 * same aliases thousands of times.
	 *
	 * Validity rests on two facts. The alias table is filled once, in the constructor, and never changed, so an
	 * entry cannot go stale; an index that learned to add or replace aliases in place would have to clear this
	 * cache. And resolution failures throw before anything is stored, so a cached value is always a complete,
	 * error-free result. Results are shared between mentions, which is safe because the types are immutable.
	 */
	var resolvedAliases:SymbolMap<CompilerType>;

	/** A worker reads its parent's prewarmed cache until it resolves an uncached alias of its own. */
	var sharedAliases = false;

	/** Typedefs of anonymous structures whose fields are being resolved, by alias name and type arguments. */
	final openStructures:SymbolMap<OpenStructure> = new SymbolMap();

	/** For each typedef instantiation being resolved, how many structures were open when it began. */
	final entered:SymbolMap<Int> = new SymbolMap();

	/** How many structures are open now; the next one opened gets this as its depth. */
	var openDepth = 0;

	static inline final NO_STRUCTURE:Int = 0x3fffffff;

	/**
	 * The shallowest open structure referred to since the current alias began, or NO_STRUCTURE. A result that refers to
	 * a structure still being resolved is incomplete until that structure finishes, so it must not be cached; a result
	 * that refers to none is complete however deeply it is nested.
	 */
	var shallowestReferenced:Int = NO_STRUCTURE;

	/**
	 * A typedef may refer to itself through the fields of the anonymous structure it declares, as Haxe allows:
	 * `typedef Tree = {children:Array<Tree>}`. A cycle is expandable exactly when it passes through such a structure,
	 * whichever typedef in it is resolved first: `A = Array<B>, B = {a:A}` is fine. A cycle that never enters a structure
	 * (`A = B, B = A`, `A = Array<A>`) could never be expanded and is an error.
	 */
	function resolveAlias(alias:AstTypeAlias, aliasSymbol:SymbolId, resolving:Null<SymbolMap<Bool>>,
			substitutions:compiler.core.ReadOnlyMap<String, CompilerType>):CompilerType {
		var cacheable = alias.typeParameters.length == 0
			&& (substitutions == noSubstitutions || isEmpty(substitutions));
		if (cacheable) {
			var cached = resolvedAliases.get(aliasSymbol);
			if (cached != null)
				return cached;
		}
		var key = structureKey(alias, substitutions),
			keySym = SymbolTable.intern(key),
			reentering = false;
		if (resolving != null && resolving.exists(aliasSymbol)) {
			var open = openStructures.get(keySym);
			if (open != null) {
				if (open.depth < shallowestReferenced)
					shallowestReferenced = open.depth;
				return TAnonymous(compiler.semantic.SemanticSignature.recursiveAnonymousName(key), open.fields);
			}
			// Another round of the same instantiation is only worth expanding if a structure was entered since the last one.
			var entryDepth = entered.get(keySym);
			if (entryDepth == null || openDepth <= entryDepth)
				fail('Cyclic type alias involving "${alias.name}"', alias.span);
			reentering = true;
		}
		if (!reentering) {
			if (resolving == null)
				resolving = new SymbolMap();
			resolving.set(aliasSymbol, true);
		}
		var outerReferenced = shallowestReferenced,
			outerEntry = entered.get(keySym),
			opened = false,
			enclosing:Null<OpenStructure> = null,
			resolved:CompilerType;
		shallowestReferenced = NO_STRUCTURE;
		entered.set(keySym, openDepth);
		try {
			switch alias.type {
				case AnonymousType(parsedFields):
					var open = new OpenStructure(openDepth);
					enclosing = openStructures.get(keySym);
					openStructures.set(keySym, open);
					openDepth++;
					opened = true;
					fillAnonymousFields(parsedFields, alias.span, resolving, substitutions, open.fields);
					openDepth--;
					restoreOpenStructure(keySym, enclosing);
					opened = false;
					resolved = TAnonymous(isRecursiveAlias(alias, aliasSymbol)
						? compiler.semantic.SemanticSignature.recursiveAnonymousName(key)
						: compiler.semantic.SemanticSignature.anonymousTypeName(open.fields),
						open.fields);
				default:
					resolved = resolveInner(alias.type, alias.span, resolving, substitutions);
			}
		} catch (error:Exception) {
			// A failed resolution must leave the index as it found it: the next one starts from these counters.
			if (opened) {
				openDepth--;
				restoreOpenStructure(keySym, enclosing);
			}
			restoreEntry(keySym, outerEntry);
			shallowestReferenced = outerReferenced;
			throw error;
		}
		restoreEntry(keySym, outerEntry);
		if (!reentering)
			if (resolving != null)
				resolving.remove(aliasSymbol);
		// Structures at depth < openDepth are the ones still open around this alias.
		var dependsOnOpen = shallowestReferenced < openDepth;
		if (outerReferenced < shallowestReferenced)
			shallowestReferenced = outerReferenced;
		if (cacheable && !dependsOnOpen) {
			if (sharedAliases) {
				resolvedAliases = resolvedAliases.copy();
				sharedAliases = false;
			}
			resolvedAliases.set(aliasSymbol, resolved);
		}
		return resolved;
	}

	function restoreEntry(key:SymbolId, outer:Null<Int>):Void {
		if (outer == null)
			entered.remove(key);
		else
			entered.set(key, outer);
	}

	function isRecursiveAlias(alias:AstTypeAlias, aliasSymbol:SymbolId):Bool {
		if (onMissingType == null && !hasLazyAliases)
			return recursiveAliases.exists(aliasSymbol);
		var checked = recursiveAliasesChecked;
		if (checked == null)
			recursiveAliasesChecked = checked = new SymbolMap();
		var cached = checked.get(aliasSymbol);
		if (cached != null)
			return cached;
		var result = reachesAliasSelf(alias);
		checked.set(aliasSymbol, result);
		if (result)
			recursiveAliases.set(aliasSymbol, true);
		return result;
	}

	function reachesAliasSelf(root:AstTypeAlias):Bool {
		var seen = new SymbolMap<Bool>(), pending:Array<String> = [];
		collectLazyAliasReferences(root.type, root.typeParameters, pending);
		while (pending.length > 0) {
			var next = pending.pop();
			if (next == null)
				break;
			if (next == root.name)
				return true;
			var nextSym = SymbolTable.intern(next);
			if (seen.exists(nextSym))
				continue;
			seen.set(nextSym, true);
			var target = aliases.entry(next);
			if (target != null)
				collectLazyAliasReferences(target.type, target.typeParameters, pending);
		}
		return false;
	}

	function collectLazyAliasReferences(type:AstType, parameters:Array<String>, into:Array<String>):Void
		switch type {
			case NamedType(name):
				if (parameters.indexOf(name) < 0 && aliases.has(name))
					into.push(name);
			case AppliedType(name, arguments):
				if (parameters.indexOf(name) < 0 && aliases.has(name))
					into.push(name);
				for (argument in arguments)
					collectLazyAliasReferences(argument, parameters, into);
			case ArrayType(element), NullableType(element):
				collectLazyAliasReferences(element, parameters, into);
			case MapType(key, value):
				collectLazyAliasReferences(key, parameters, into);
				collectLazyAliasReferences(value, parameters, into);
			case FunctionType(arguments, result, _):
				for (argument in arguments)
					collectLazyAliasReferences(argument, parameters, into);
				collectLazyAliasReferences(result, parameters, into);
			case AnonymousType(fields):
				for (field in fields)
					collectLazyAliasReferences(field.type, parameters, into);
			default:
		}

	/** The typedefs of anonymous structures that can reach themselves through typedef references. */
	function findRecursiveAliases():SymbolMap<Bool> {
		var edges = new SymbolMap<Array<SymbolId>>(),
			result = new SymbolMap<Bool>();
		for (name => alias in aliases.withoutReads()) {
			var referenced:Array<SymbolId> = [];
			collectAliasReferences(alias.type, alias.typeParameters, referenced);
			edges.set(SymbolTable.intern(name), referenced);
		}
		for (name => alias in aliases.withoutReads()) {
			var anonymous = switch alias.type {
				case AnonymousType(_): true;
				default: false;
			};
			if (!anonymous)
				continue;
			var nameSym = SymbolTable.intern(name),
				start = edges.get(nameSym);
			if (start == null)
				continue;
			var seen = new SymbolMap<Bool>(), pending = start.copy();
			while (pending.length > 0) {
				var next = pending.pop();
				if (next == null)
					break;
				if (next == nameSym) {
					result.set(nameSym, true);
					break;
				}
				if (seen.exists(next))
					continue;
				seen.set(next, true);
				var targets = edges.get(next);
				if (targets != null)
					for (target in targets)
						pending.push(target);
			}
		}
		return result;
	}

	function collectAliasReferences(type:AstType, parameters:Array<String>, into:Array<SymbolId>):Void
		switch type {
			case NamedType(name):
				if (aliases.exists(name) && parameters.indexOf(name) < 0)
					into.push(SymbolTable.intern(name));
			case AppliedType(name, arguments):
				if (aliases.exists(name) && parameters.indexOf(name) < 0)
					into.push(SymbolTable.intern(name));
				for (argument in arguments)
					collectAliasReferences(argument, parameters, into);
			case ArrayType(element), NullableType(element):
				collectAliasReferences(element, parameters, into);
			case MapType(key, value):
				collectAliasReferences(key, parameters, into);
				collectAliasReferences(value, parameters, into);
			case FunctionType(arguments, result, _):
				for (argument in arguments)
					collectAliasReferences(argument, parameters, into);
				collectAliasReferences(result, parameters, into);
			case AnonymousType(fields):
				for (field in fields)
					collectAliasReferences(field.type, parameters, into);
			default:
		}

	/** Identifies one instantiation of a typedef, so a reference can only close the loop on the instantiation it sits in. */
	static function structureKey(alias:AstTypeAlias,
			substitutions:compiler.core.ReadOnlyMap<String, CompilerType>):String {
		if (alias.typeParameters.length == 0)
			return alias.name;
		var arguments = [
			for (parameter in alias.typeParameters)
				substitutions.exists(parameter)
				? compiler.semantic.SemanticSignature.type(substitutions.get(parameter)) : "?"
		];
		return alias.name + "<" + arguments.join(",") + ">";
	}

	function restoreOpenStructure(key:SymbolId, enclosing:Null<OpenStructure>):Void {
		if (enclosing == null)
			openStructures.remove(key);
		else
			openStructures.set(key, enclosing);
	}

	/**
	 * Whether a type resolved now, with no substitutions, is complete and can be kept: not while a typedef's structure is open,
	 * since a type resolved meanwhile may refer to it before its fields are all in.
	 */
	public inline function resolvesShareable(substitutions:Null<compiler.core.ReadOnlyMap<String, CompilerType>>):Bool
		return openDepth == 0 && (substitutions == null || substitutions == noSubstitutions || isEmpty(substitutions));

	/** A map counts its entries; iterating it would copy the keys out first. */
	public static inline function isEmpty(substitutions:compiler.core.ReadOnlyMap<String, CompilerType>):Bool
		return substitutions.size() == 0;

	static function primitiveAbstractRepresentation(decl:compiler.syntax.Ast.AstAbstract):Null<CompilerType> {
		var metadata = decl.metadata;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "hlType")
					return null;
		return switch decl.underlying {
			case IntType: TInt;
			case BoolType: TBool;
			case FloatType: TFloat;
			case StringType: TString;
			default: null;
		};
	}

	function resolveAbstract(decl:compiler.syntax.Ast.AstAbstract, span:SourceSpan, resolving:Null<SymbolMap<Bool>>,
			substitutions:compiler.core.ReadOnlyMap<String, CompilerType>):CompilerType {
		var metadata = decl.metadata;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "hlType") {
					if (entry.arguments.length != 1)
						fail('@:hlType requires one representation string', entry.span);
					return switch entry.arguments[0] {
						case StringLiteral("bytes", _): THlBytes;
						case StringLiteral("dynamic", _): TDynamic;
						case StringLiteral(value, _):
							fail('Unknown HashLink representation "$value"', entry.span);
							TDynamic;
						default:
							fail('@:hlType argument must be a string literal', entry.span);
							TDynamic;
					};
				}
		var declSym = SymbolTable.intern(decl.name);
		if (resolving != null && resolving.exists(declSym))
			fail('Cyclic abstract representation involving "${decl.name}"', span);
		var cycle:SymbolMap<Bool> = resolving == null ? new SymbolMap() : resolving;
		cycle.set(declSym, true);
		var resolved = resolveInner(decl.underlying, span, cycle, substitutions);
		cycle.remove(declSym);
		return resolved;
	}

	static function abstractRepresentation(decl:compiler.syntax.Ast.AstAbstract):Null<String> {
		var metadata = decl.metadata;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "hlType" && entry.arguments.length == 1)
					return switch entry.arguments[0] {
						case StringLiteral(value, _): value;
						default: null;
					};
		return null;
	}

	/**
	 * The type of an optional structure field declared `type`: `Null<type>`, as in Haxe, so a literal or a write may leave it null
	 * whatever it holds (an abstract such as `ReadOnlyArray<Int>`, a type parameter). A native value is never null.
	 */
	static function optionalFieldType(type:CompilerType):CompilerType
		return switch type {
			case TInstance(NominalKind.NativeValue, _, _): type;
			default: CompilerTypes.nullable(type);
		};

	/** A stable spelling of `type`; a recursive structure is spelled by its name. */
	public static function typeKey(type:CompilerType):String
		return switch type {
			case TInt: "Int";
			case TInt64: StdlibNames.INT64;
			case TBool: "Bool";
			case TFloat: "Float";
			case TString: "String";
			case TBytes: "Bytes";
			case THlBytes: StdlibNames.RAW_BYTES;
			case TDynamic: "Dynamic";
			case TNativeAbstract(name): '${StdlibNames.NATIVE_HANDLE}<$name>';
			case TNativeScalar(abiName): 'native-scalar:$abiName';
			case TNever: "Never";
			case TRange: "Range";
			case TVoid: "Void";
			case TTypeParameter(owner, name): 'type-parameter:${owner.name}:$name';
			case TAbstract(name, arguments, _): arguments.length == 0
				? name.name : '${name.name}<${[for (argument in arguments) typeKey(argument)].join(",")}>';
			case TQuantity(dims): 'quantity:[${DimensionAlgebra.key(dims)}]';
			case TInstance(_, name, arguments): arguments.length == 0
				? name.name : '${name.name}<${[for (argument in arguments) typeKey(argument)].join(",")}>';
			case TNull: "null";
			case TNullable(element): 'Null<${typeKey(element)}>';
			case TArray(element): 'Array<${typeKey(element)}>';
			case TIterator(element): 'Iterator<${typeKey(element)}>';
			case TMap(key, value): 'Map<${typeKey(key)},${typeKey(value)}>';
			case TKeyPath(root, value,
				writable): (writable ? "WritableKeyPath<" : "KeyPath<") + typeKey(root) + "," + typeKey(value) + ">";
			case TFunction(arguments,
				result, _): '(${[for (argument in arguments) typeKey(argument)].join(",")})->${typeKey(result)}';
			// An object literal's open structure, while its unit is typed: by the fields it has now (a lambda's capture identity).
			case TAnonymous(name,
				_) if (Monomorphs.isOpenStructureName(name)): compiler.semantic.SemanticSignature.provisionalType(type);
			case TAnonymous(name, _): name;
			case TMonomorph(cell): cell.bound == null ? 'unknown:${cell.origin}' : typeKey(cell.bound);
		};

	function validateCycles():Void {
		for (name in aliases.withoutReads().keys()) {
			if (!aliases.exists(name))
				throw new InternalError('Alias "$name" disappeared during cycle validation');
			var alias = aliases.get(name),
				aliasId = DeclarationId.of(alias.name),
				substitutions:Map<String, CompilerType> = [];
			for (parameter in alias.typeParameters)
				substitutions.set(parameter, TTypeParameter(aliasId, parameter));
			resolveAlias(alias, aliasId.symbol, new SymbolMap(), substitutions);
		}
		for (name in classes.withoutReads().keys()) {
			visitClass(name, new SymbolMap());
			if (!classes.exists(name))
				throw new InternalError('Class "$name" disappeared during cycle validation');
			var decl = classes.get(name);
			if (decl.interfaces.length == 0)
				continue;
			var substitutions = declarationSubstitutions(decl.name, decl.typeParameters);
			for (interfaceType in decl.interfaces) {
				var resolvedInterface = resolve(interfaceType, decl.span, substitutions),
					interfaceName = nominalName(resolvedInterface);
				if (interfaceName == null
					|| (!interfaces.exists(interfaceName) && !StructProperties.isConstraintName(interfaceName))) {
					if (isToleratedSupertype(interfaceType, resolvedInterface))
						continue;
					throw new CompileError(Diagnostic.unresolved(DiagnosticCode.LOOKUP_OR_DECLARATION,
						UnresolvedNameKind.WantedInterface,
						ModuleCanonicalizer.astTypeName(interfaceType), decl.span));
				}
			}
		}
		for (name in interfaces.withoutReads().keys())
			visitInterface(name, new SymbolMap());
		validateInterfaceInstantiations();
	}

	function validateInterfaceInstantiations():Void {
		for (name in interfaces.withoutReads().keys()) {
			if (!interfaces.exists(name))
				throw new InternalError('Interface "$name" disappeared during inheritance validation');
			var decl = interfaces.get(name);
			validateInterfaceSet(inheritance.inheritedInterfaces(TInstance(NominalKind.Interface,
				DeclarationId.of(decl.name), [
					for (parameter in decl.typeParameters)
						TTypeParameter(DeclarationId.of(decl.name), parameter)
				])), decl.span);
		}
		for (name in classes.withoutReads().keys()) {
			if (!classes.exists(name))
				throw new InternalError('Class "$name" disappeared during inheritance validation');
			var decl = classes.get(name);
			validateInterfaceSet(inheritance.inheritedInterfaces(TInstance(NominalKind.Class,
				DeclarationId.of(decl.name), [
					for (parameter in decl.typeParameters)
						TTypeParameter(DeclarationId.of(decl.name), parameter)
				])), decl.span);
		}
	}

	function validateInterfaceSet(instances:Array<CompilerType>, span:SourceSpan):Void {
		if (instances.length < 2)
			return;
		var inherited = new SymbolMap<CompilerType>();
		for (instance in instances) {
			var name = requiredNominalName(instance),
				sym = SymbolTable.intern(name),
				previous = inherited.get(sym);
			if (previous != null) {
				if (!TypeRelations.equals(previous, instance))
					fail('Conflicting inherited interface instantiations for "$name": ${typeKey(previous)} and ${typeKey(instance)}',
						span);
			}
			inherited.set(sym, instance);
		}
	}

	/**
	 * Checks a class's methods against the ones it inherits: a method occupies the inherited virtual slot by name, and an
	 * incompatible redeclaration cannot hide it safely. A pair whose signature, on either side, is left in part to the body
	 * is checked once the typer can give that signature (`validateInferredOverrides`), as Haxe checks an override on the typed body.
	 */
	function validateInheritedMethods(decl:AstClass):Void {
		var own = declarationSubstitutions(decl.name, decl.typeParameters);
		var overrides = new SymbolMap<String>(),
			dynamicOverrides = new SymbolMap<Bool>(),
			nearestAbstract = new SymbolMap<Bool>();
		var base = decl.base == null ? null : resolve(decl.base, decl.span, own),
			hasToleratedBase = decl.base != null && base != null && isToleratedSupertype(decl.base, base);
		while (base != null) {
			var baseName = NominalInheritance.name(base);
			if (baseName == null || !classes.exists(baseName))
				break;
			var parent = classes.get(baseName),
				inherited = inheritance.substitutions(base);
			for (method in decl.methods) {
				if (method.name == "new")
					continue;
				for (original in parent.methods) {
					if (method.name != original.name || (method.isStatic && original.isStatic))
						continue;
					// The inherited method's signature is a fact of its own, which this comparison reads.
					var recorder = reads;
					if (recorder != null && recorder.recording)
						recorder.readMember(FactAspect.Signature, baseName, original.name);
					var methodSym = SymbolTable.intern(method.name);
					if (!overrides.exists(methodSym)) {
						overrides.set(methodSym, baseName);
						if (original.isAbstract == true)
							nearestAbstract.set(methodSym, true);
					}
					if (original.isDynamic == true)
						dynamicOverrides.set(methodSym, true);
					var member = decl.name + "." + method.name,
						ancestor = baseName + "." + original.name;
					if (method.isStatic != original.isStatic)
						fail('Method "$member" conflicts with inherited "$ancestor": static and instance methods cannot share a slot',
							method.span);
					if (decl.isExtern != true && method.isAbstract != true && original.isFinal == true)
						fail('Cannot override final method ${method.name}', method.span);
					if (IntrinsicMembers.isMember(ancestor, original))
						fail('Method "$member" cannot replace "$ancestor", which the compiler expands at each call',
							method.span);
					if (!inferredPair(method, original)
						&& !compatibleInheritedSignature(method, original, own, inherited, member))
						fail('Method "$member" has an incompatible signature with inherited "$ancestor"',
							method.span);
					var kept = keptBeyond(method, original);
					if (kept != null)
						fail('Method "$member" may keep its argument "$kept" (@:escaping), which inherited "$ancestor" does not let it keep',
							method.span);
					var unscoped = unscopedBeyond(method, original);
					if (unscoped != null)
						fail('Method "$member" may keep its argument "$unscoped", which inherited "$ancestor" borrows only for the call (@:scoped)',
							method.span);
					if (method.visibility == AstVisibility.Private && original.visibility.reachable(false))
						fail('Method "$member" cannot reduce the public visibility of inherited "$ancestor"',
							method.span);
				}
			}
			base = parent.base == null ? null : resolve(parent.base, parent.span, inherited);
			if (parent.base != null && base != null && isToleratedSupertype(parent.base, base))
				hasToleratedBase = true;
		}
		for (method in decl.methods) {
			var methodSym = SymbolTable.known(method.name),
				overridden = methodSym.isNone() ? null : overrides.get(methodSym),
				dynamicBase = !methodSym.isNone() && dynamicOverrides.exists(methodSym),
				concreteBase = overridden != null && !nearestAbstract.exists(methodSym);
			if (method.isOverride == true && overridden == null && !hasToleratedBase)
				fail('Method "${decl.name}.${method.name}" is declared override but has no inherited instance method',
					method.span);
			if (decl.isExtern != true && concreteBase && method.isAbstract != true && method.isOverride != true)
				fail('Field ${method.name} should be declared with \'override\' since it is inherited from superclass $overridden',
					method.span);
			if ((dynamicBase && method.isInline == true)
				|| (overridden != null && !dynamicBase && method.isDynamic == true))
				fail('Field ${method.name} has different property access than in superclass', method.span);
		}
	}

	/**
	 * A concrete class writes every abstract method it inherits, itself or through a class between it and the abstract one:
	 * walking up from it, an abstract method not yet written below is missing.
	 */
	/**
	 * The methods `decl` declares `@:arrayAccess` index it (`AbstractForwarding.accessMethod`): instance methods, one with the
	 * index for a read and one with the index and the value for a store, at most one of each.
	 */
	function validateIndexMethods(decl:compiler.syntax.Ast.AstAbstract):Void {
		var read:Null<String> = null, store:Null<String> = null;
		for (method in decl.methods)
			if (compiler.syntax.AstFunctions.hasMetadata(method, "arrayAccess")) {
				var member = decl.name + "." + method.name;
				if (method.isStatic)
					fail('@:arrayAccess method "$member" must be an instance method: it indexes `this`', method.span);
				switch method.arguments.length {
					case 1:
						if (read != null)
							fail('${decl.name} declares two @:arrayAccess methods for a read ($read and ${method.name})',
								method.span);
						read = method.name;
					case 2:
						if (store != null)
							fail('${decl.name} declares two @:arrayAccess methods for a store ($store and ${method.name})',
								method.span);
						store = method.name;
					default:
						fail('@:arrayAccess method "$member" takes the index, and for a store the value: 1 or 2 arguments',
							method.span);
				}
			}
	}

	function validateAbstractMethods(decl:compiler.syntax.Ast.AstClass):Void {
		if (decl.isAbstract == true || decl.isExtern == true)
			return;
		var written = new SymbolMap<Bool>(), current:Null<compiler.syntax.Ast.AstClass> = decl;
		var substitutions = declarationSubstitutions(decl.name, decl.typeParameters);
		while (current != null) {
			for (method in current.methods)
				if (!method.isStatic && method.name != "new") {
					var methodSym = SymbolTable.intern(method.name);
					if (method.isAbstract != true)
						written.set(methodSym, true);
					else if (!written.exists(methodSym))
						fail('Class "${decl.name}" must write abstract method "${current.name}.${method.name}"',
							decl.span);
				}
			var base = current.base == null ? null : resolve(current.base, current.span, substitutions),
				baseName = base == null ? null : NominalInheritance.name(base);
			current = baseName == null ? null : classes.get(baseName);
			if (base != null)
				substitutions = inheritance.substitutions(base);
		}
	}

	/**
	 * The first argument `method` is declared to keep past the call (`@:escaping`, ADR 0015) where `contract`, the method it
	 * overrides or implements, is not; null when there is none. A caller of `contract` may pass a closure that only lives as long
	 * as the call, so whatever runs for it must not keep it. An override may drop the mark, as it then keeps less. An argument
	 * that escapes only by its package's default is no such declaration: its body is checked against the contract instead
	 * (`contractBorrowed`).
	 */
	public static function keptBeyond(method:AstFunction, contract:AstFunction):Null<String> {
		for (index in 0...Math.trunc(Math.min(method.arguments.length, contract.arguments.length)))
			if (compiler.syntax.AstPredicates.isMarkedEscaping(method.arguments[index])
				&& !compiler.syntax.AstPredicates.isEscapingArgument(contract.arguments[index]))
				return method.arguments[index].name;
		return null;
	}

	/**
	 * The first argument `contract`, the method `method` overrides or implements, borrows only for the call (`@:scoped`, ADR
	 * 0029) where `method` does not; null when there is none. A caller of `contract` may lend a span that lives only as long as
	 * the call, so whatever runs for it must not keep it. An override may add the mark, as it then keeps less.
	 */
	public static function unscopedBeyond(method:AstFunction, contract:AstFunction):Null<String> {
		for (index in 0...Math.trunc(Math.min(method.arguments.length, contract.arguments.length)))
			if (compiler.syntax.AstPredicates.isScopedArgument(contract.arguments[index])
				&& !compiler.syntax.AstPredicates.isScopedArgument(method.arguments[index]))
				return method.arguments[index].name;
		return null;
	}

	/**
	 * The method that a method of `owner` named `name` overrides or implements and that does not let it keep its argument
	 * `index`, which it may keep only by its package's default (`AstArgument.escapesByDefault`); null when there is none. Its
	 * callers may pass a closure that lives only as long as the call, so the body must not keep that argument whatever its own
	 * package allows: the body is checked as if the argument were not escaping (`BodyTyper`). Found by walking every class and
	 * interface `owner` inherits from, so it does not depend on what was validated first.
	 */
	public function contractBorrowed(owner:String, name:String, index:Int):Null<String> {
		var visited = new SymbolMap<Bool>(), pending = inheritance.parents(declaredInstance(owner)).copy();
		while (pending.length > 0) {
			var parent = pending.shift();
			if (parent == null)
				continue;
			switch parent {
				case TInstance(_, parentName, _):
					if (visited.exists(parentName.symbol))
						continue;
					visited.set(parentName.symbol, true);
					var methods = classes.existsById(parentName.symbol)
						? classes.getById(parentName.symbol).methods : interfaces.existsById(parentName.symbol)
						? interfaces.getById(parentName.symbol).methods : null;
					if (methods != null)
						for (method in methods)
							if (method.name == name && !method.isStatic && index < method.arguments.length
								&& !compiler.syntax.AstPredicates.isEscapingArgument(method.arguments[index]))
								return parentName + "." + name;
					for (next in inheritance.parents(parent))
						pending.push(next);
				default:
			}
		}
		return null;
	}

	/** `name`'s instance type over its own type parameters. */
	function declaredInstance(name:String):CompilerType {
		var decl = classes.get(name);
		var declId = DeclarationId.of(name);
		return decl == null || decl.typeParameters.length == 0 ? CompilerTypes.bareInstance(NominalKind.Class,
			declId) : TInstance(NominalKind.Class, declId, [
				for (parameter in decl.typeParameters)
					CompilerTypes.typeParameter(declId, parameter)
			]);
	}

	static function inferredPair(method:AstFunction, original:AstFunction):Bool
		return compiler.syntax.AstFunctions.leavesSignatureToInference(method)
			|| compiler.syntax.AstFunctions.leavesSignatureToInference(original);

	/**
	 * Checks the methods of `decl` that override an inherited one where either signature is left in part to its body, through the
	 * declaration types, which type those bodies: an unannotated override does not take its parent's type, and its own must match.
	 */
	public function validateInferredOverrides(decl:compiler.syntax.Ast.AstClass):Void {
		var own = declarationSubstitutions(decl.name, decl.typeParameters);
		var base = decl.base == null ? null : resolve(decl.base, decl.span, own);
		while (base != null) {
			var baseName = NominalInheritance.name(base);
			if (baseName == null || !classes.exists(baseName))
				break;
			var parent = classes.get(baseName),
				inherited = inheritance.substitutions(base);
			for (method in decl.methods)
				if (method.name != "new" && !method.isStatic)
					for (original in parent.methods)
						if (method.name == original.name && !original.isStatic && inferredPair(method, original)
							&& !compatibleInheritedSignature(method, original, own, inherited,
							decl.name + "." + method.name))
							fail('Method "${decl.name}.${method.name}" has an incompatible signature with inherited "$baseName.${original.name}"',
								method.span);
			base = parent.base == null ? null : resolve(parent.base, parent.span, inherited);
		}
	}

	function compatibleInheritedSignature(method:AstFunction, original:AstFunction, own:Map<String, CompilerType>,
			inherited:Map<String, CompilerType>,
			methodOwner:String):Bool {
		var parameters = method.typeParameters == null ? [] : method.typeParameters;
		var baseParameters = original.typeParameters == null ? [] : original.typeParameters;
		if (method.arguments.length != original.arguments.length || parameters.length != baseParameters.length)
			return false;
		var left = [for (name => type in own) name => type],
			right = [for (name => type in inherited) name => type];
		for (index in 0...parameters.length) {
			var parameter = TTypeParameter(DeclarationId.of(methodOwner), parameters[index]);
			left.set(parameters[index], parameter);
			right.set(baseParameters[index], parameter);
		}
		for (index in 0...parameters.length)
			if (inheritedMethodConstraints(method, parameters[index], left) != inheritedMethodConstraints(original,
				baseParameters[index], right))
				return false;
		var arguments = types.argumentTypes(method, left), baseArguments = types.argumentTypes(original, right);
		for (index in 0...method.arguments.length) {
			var argument = method.arguments[index],
				baseArgument = original.arguments[index];
			// The inherited argument stands for the override's: a function type there may differ only in its escape marks.
			if (!TypeRelations.standsInSignature(inheritedArgumentType(baseArguments[index]),
				inheritedArgumentType(arguments[index])))
				return false;
			// Haxe requires the same optional flags (`Not_matching_optional`): the method's dispatch ABI depends on them.
			if (compiler.syntax.AstPredicates.isOptionalArgument(baseArgument)
				!= compiler.syntax.AstPredicates.isOptionalArgument(argument))
				return false;
		}
		var result = types.resultType(method, left),
			expected = types.resultType(original, right);
		if (TypeRelations.standsInSignature(result, expected))
			return true;
		if (original.isDynamic == true)
			return false;
		// Covariant class results have the same pointer ABI; arbitrary function-type coercions require adapters.
		return switch [result, expected] {
			case [TInstance(Class, _, _), TInstance(Class, _, _)]: var relations = new TypeRelations(this);
				!relations.isValueClass(result) && !relations.isValueClass(expected) && inheritance.reaches(result,
					expected);
			default: false;
		};
	}

	/** An argument's type as callers see it (`types.argumentTypes`), compared for an override: `Null<String>` is `String`, as in Haxe. */
	function inheritedArgumentType(type:CompilerType):CompilerType
		return comparedArgumentType(type, new TypeRelations(this));

	/**
	 * An argument type as callers see it (`DeclarationTypes.argumentTypes`), as signatures compare it: a nullable reference is the
	 * reference, since the type holds null already (`Null<String>` is `String`, as in Haxe).
	 */
	public static function comparedArgumentType(type:CompilerType, relations:TypeRelations):CompilerType
		return switch type {
			case TNullable(inner) if (TypeRelations.isReference(inner) && !relations.isValueClass(inner)): inner;
			default: type;
		};

	function inheritedMethodConstraints(method:AstFunction, parameter:String,
			substitutions:Map<String, CompilerType>):String {
		var bounds:Array<String> = [], constraints = method.typeConstraints;
		if (constraints != null)
			for (constraint in constraints)
				if (constraint.parameter == parameter)
					bounds.push(typeKey(resolve(constraint.type, constraint.span, substitutions)));
		std.Comparison.sort(bounds);
		return bounds.join("&");
	}

	function validateAbstractConversion(name:String, direction:String, type:CompilerType, seen:SymbolMap<Bool>,
			span:SourceSpan):Void {
		var key = typeKey(type), keySym = SymbolTable.intern(key);
		if (seen.exists(keySym))
			fail('Duplicate $direction conversion "$key" on abstract "$name"', span);
		seen.set(keySym, true);
	}

	function resolveFunction(fn:AstFunction, owner:String, ?ownerSubstitutions:Map<String, CompilerType>,
			qualifyMethod = false):Void {
		if (fn.isDynamic == true && fn.isInline == true)
			fail("Invalid modifier combination: dynamic + inline", fn.span);
		var typeParameters = fn.typeParameters;
		// Only a method's own type parameters add to its owner's, which the other methods read too.
		var substitutions:Map<String, CompilerType> = ownerSubstitutions == null
			? (typeParameters == null || typeParameters.length == 0 ? NO_SUBSTITUTIONS : [])
			: (typeParameters == null || typeParameters.length == 0 ? ownerSubstitutions : ownerSubstitutions.copy());
		if (typeParameters != null && typeParameters.length > 0) {
			var id = DeclarationId.of(qualifyMethod ? owner + "." + fn.name : owner);
			for (parameter in typeParameters)
				substitutions.set(parameter, CompilerTypes.typeParameter(id, parameter));
		}
		var constraints = fn.typeConstraints;
		if (constraints != null)
			for (constraint in constraints)
				resolve(constraint.type, constraint.span, substitutions);
		// An unannotated argument or result is the body's to give, once it is typed.
		for (argument in fn.arguments)
			if (!compiler.syntax.AstFunctions.isInferred(argument.type))
				resolve(argument.type, argument.span, substitutions);
		if (!compiler.syntax.AstFunctions.isInferred(fn.result))
			types.resultType(fn, substitutions);
	}

	function visitClass(name:String, visiting:SymbolMap<Bool>):Void {
		if (!classes.exists(name)) {
			if (PlatformAbi.isType(name))
				return;
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.LOOKUP_OR_DECLARATION,
				UnresolvedNameKind.WantedBaseClass, name,
				fallbackSpan));
		}
		var decl = classes.get(name), nameSym = SymbolTable.intern(name);
		if (visiting.exists(nameSym))
			fail('Cyclic class inheritance involving "$name"', decl.span);
		visiting.set(nameSym, true);
		var base = decl.base;
		if (base != null) {
			var substitutions = declarationSubstitutions(decl.name, decl.typeParameters),
				resolvedBase = resolve(base, decl.span, substitutions);
			if (!isToleratedSupertype(base, resolvedBase)) {
				var baseName = requiredNominalName(resolvedBase),
					baseDecl = classes.get(baseName);
				if (baseDecl == null && !PlatformAbi.isType(baseName))
					throw new CompileError(Diagnostic.unresolved(DiagnosticCode.LOOKUP_OR_DECLARATION,
						UnresolvedNameKind.WantedBaseClass, baseName, decl.span));
				if (baseDecl != null && baseDecl.isFinal == true)
					throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'Class "${decl.name}" cannot extend "$baseName", which is a final class', decl.span));
				visitClass(baseName, visiting);
			}
		}
		visiting.remove(nameSym);
	}

	function visitInterface(name:String, visiting:SymbolMap<Bool>):Void {
		if (StructProperties.isConstraintName(name))
			return;
		if (!interfaces.exists(name))
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.LOOKUP_OR_DECLARATION,
				UnresolvedNameKind.WantedInterface, name,
				fallbackSpan));
		var decl = interfaces.get(name), nameSym = SymbolTable.intern(name);
		if (visiting.exists(nameSym))
			fail('Cyclic interface inheritance involving "$name"', decl.span);
		visiting.set(nameSym, true);
		var substitutions = declarationSubstitutions(decl.name, decl.typeParameters);
		for (base in decl.bases) {
			var resolvedBase = resolve(base, decl.span, substitutions);
			if (!isToleratedSupertype(base, resolvedBase))
				visitInterface(requiredNominalName(resolvedBase), visiting);
		}
		visiting.remove(nameSym);
	}

	static function declarationSubstitutions(owner:String, parameters:Array<String>):Map<String, CompilerType> {
		if (parameters.length == 0)
			return NO_SUBSTITUTIONS;
		var result:Map<String, CompilerType> = [], id = DeclarationId.of(owner);
		for (parameter in parameters)
			result.set(parameter, CompilerTypes.typeParameter(id, parameter));
		return result;
	}

	static function nominalName(type:CompilerType):Null<String>
		return switch type {
			case TInstance(_, name, _): name.name;
			default: null;
		};

	static function isNativeValueClass(declaration:AstClass):Bool {
		for (entry in declaration.metadata)
			if (entry.name == "repr" && entry.arguments.length == 1)
				switch entry.arguments[0] {
					case StringLiteral("C", _):
						return true;
					case _:
				}
		return false;
	}

	static function requiredNominalName(type:CompilerType):String {
		var name = nominalName(type);
		if (name == null)
			throw new InternalError("Expected nominal inheritance type");
		return name;
	}

	/** Declares a type, whose entry the caller sets next: a name that has one already is declared twice. */
	function declareType(name:String, kind:DeclarationKind, span:SourceSpan):Void {
		if (name == "Flat" || name == "Portable")
			fail('Type name "$name" is reserved for a compiler representation constraint', span);
		var known = SymbolTable.known(name);
		if (!known.isNone() && typeEntries.exists(known))
			fail('Duplicate type name "$name"', span);
	}

	static function firstSpan(program:AstProgram, emptySpan:Null<SourceSpan>):SourceSpan {
		if (program.aliases.length > 0)
			return program.aliases[0].span;
		if (program.enums.length > 0)
			return program.enums[0].span;
		if (program.abstracts.length > 0)
			return program.abstracts[0].span;
		if (program.interfaces.length > 0)
			return program.interfaces[0].span;
		if (program.classes.length > 0)
			return program.classes[0].span;
		if (program.functions.length > 0)
			return program.functions[0].span;
		if (emptySpan == null)
			throw new InternalError("Cannot index an empty program");
		return emptySpan;
	}

	@:noReturn
	static function fail(message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(DiagnosticCode.LOOKUP_OR_DECLARATION, message, span));
}
