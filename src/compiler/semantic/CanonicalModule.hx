package compiler.semantic;

import compiler.query.QueryDatabase;
import compiler.semantic.DeclarationPrints.CanonicalContribution;
import compiler.syntax.Ast;
import compiler.syntax.AstFunctions;

/**
 * Shared indirection letting `SessionState.canonicalModules` delegate on-demand computation to the active assembly.
 */
class CanonicalModuleProvider {
	public var compute:Null<(QueryDatabase, Int) -> CanonicalModule> = null;

	public function new() {}
}

/**
 * The immutable canonical declarations of one module, stored as a query value in `SessionState.canonicalModules`.
 * Produced by `SemanticAssembly` (in parallel for batches, or on demand via `canonicalModules.get` for lazy modules).
 */
class CanonicalModule {
	public static final EMPTY = new CanonicalModule("", [], [], [], [], [], [], [], [], [], [], 0, -1);

	public final scope:String;
	public final aliases:Array<AstTypeAlias>;
	public final enums:Array<AstEnum>;
	public final abstracts:Array<AstAbstract>;
	public final dimensions:Array<AstDimension>;
	public final interfaces:Array<AstInterface>;
	public final classes:Array<AstClass>;

	/** Every function of the module by its canonical name: module functions, and class and abstract methods. */
	public final functions:Array<AstFunction>;

	public final programFunctions:Array<AstFunction>;

	/** The module-namespace uses of the module's canonical code (`AliasTable.ModuleNamespaceUse`). */
	public final namespaceUses:Array<AliasTable.ModuleNamespaceUse>;

	/** The constructor functions of the module's classes (`Class.new`) that have one or initialize instance fields. */
	public final constructors:Array<String>;

	/** Generated lambda/helper function names collected during canonicalization. */
	public final generated:Array<String>;

	/** The `ModuleState.revision` this canonical form was built from. */
	public final moduleRevision:Int;

	/** The `LastBuild.aliasUniverseRevision` this canonical form was built against. */
	public final aliasRevision:Int;

	public function new(scope:String, aliases:Array<AstTypeAlias>, enums:Array<AstEnum>,
			abstracts:Array<AstAbstract>, interfaces:Array<AstInterface>, classes:Array<AstClass>,
			functions:Array<AstFunction>, programFunctions:Array<AstFunction>,
			namespaceUses:Array<AliasTable.ModuleNamespaceUse>, constructors:Array<String>,
			generated:Array<String>, moduleRevision:Int, aliasRevision:Int,
			?dimensions:Array<AstDimension>) {
		this.scope = scope;
		this.aliases = aliases;
		this.enums = enums;
		this.abstracts = abstracts;
		this.dimensions = dimensions == null ? [] : dimensions;
		this.interfaces = interfaces;
		this.classes = classes;
		this.functions = functions;
		this.programFunctions = programFunctions;
		this.namespaceUses = namespaceUses;
		this.constructors = constructors;
		this.generated = generated;
		this.moduleRevision = moduleRevision;
		this.aliasRevision = aliasRevision;
	}

	/** Whether this canonical form is still current for `moduleRevision` and `aliasRevision`. */
	public inline function validFor(moduleRevision:Int, aliasRevision:Int):Bool
		return this.moduleRevision == moduleRevision && this.aliasRevision == aliasRevision;

	/** The declarations view consumed by `DeclarationPrints`. */
	public inline function contribution():CanonicalContribution
		return {
			aliases: aliases,
			enums: enums,
			abstracts: abstracts,
			interfaces: interfaces,
			classes: classes,
			functions: functions
		};

	/** Releases the function bodies of this module's canonical declarations for one-shot builds (docs/adr/0038). */
	public function releaseBodies():Void {
		for (fn in functions)
			fn.body.release();
		for (fn in programFunctions)
			fn.body.release();
		AstFunctions.releaseDeclared([], classes, interfaces, enums, abstracts);
	}

	/**
	 * Holds packed the bodies of this module's canonical declarations (`AstBody.pack`), those `releaseBodies` would release: for
	 * the session between builds, when no thread reads them. Returns the bytes that freed.
	 */
	public function packBodies(scratch:compiler.core.Lz4Scratch,
			names:compiler.core.SharedNames):Int {
		var freed = 0;
		for (fn in functions)
			freed += fn.body.pack(scratch, names);
		for (fn in programFunctions)
			freed += fn.body.pack(scratch, names);
		return freed + AstFunctions.packDeclared([], classes, interfaces, enums, abstracts, scratch, names);
	}

	/** Releases declaration-level expressions once typing no longer needs them. */
	public function releaseExpressions():Void {
		for (fn in functions)
			AstFunctions.releaseFunctionExpressions(fn);
		for (fn in programFunctions)
			AstFunctions.releaseFunctionExpressions(fn);
		AstFunctions.releaseDeclaredExpressions([], classes, interfaces, enums, abstracts, aliases);
	}
}
