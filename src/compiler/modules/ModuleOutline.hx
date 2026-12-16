package compiler.modules;

import compiler.query.Digest;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.ProgramNames.ModuleNameParts;
import compiler.semantic.StaticExtensionTable;
import compiler.semantic.StaticExtensionTable.StaticExtensionOutline;
import compiler.types.TypeDescriptorContents;

/**
 * The syntactic outline of one parsed module (ADR 0025, F4.1): its resolved dependencies, what resolving them read of the module
 * set (`ModuleState.resolutionReads`), its declared classes in initialization order, its executable entry point, its `ProgramNames`
 * parts, names available for runtime type resolution, and what a `using` reads of it (`StaticExtensionTable.offeredKey`). Persisted alongside the module's record in
 * `StoredModules` so a restarted session resolves the module graph without parsing unchanged files.
 */
@:nullSafety(Strict)
class ModuleOutline {
	public final dependencies:Array<String>;
	public final resolutionReads:Array<Int>;
	public final classes:Array<String>;
	/** Canonical names exposed by Type.resolveClass (including interfaces) and Type.resolveEnum. */
	public final resolvableClasses:Array<String>;
	public final resolvableEnums:Array<String>;
	public final entryPoint:String;
	public final nameParts:ModuleNameParts;
	public final staticExtensions:StaticExtensionOutline;
	public final offeredKey:String;

	public function new(dependencies:Array<String>, resolutionReads:Array<Int>, classes:Array<String>,
			entryPoint:String, nameParts:ModuleNameParts, staticExtensions:StaticExtensionOutline,
			offeredKey:String, resolvableClasses:Array<String>, resolvableEnums:Array<String>) {
		this.dependencies = dependencies;
		this.resolutionReads = resolutionReads;
		this.classes = classes;
		this.resolvableClasses = resolvableClasses;
		this.resolvableEnums = resolvableEnums;
		this.entryPoint = entryPoint;
		this.nameParts = nameParts;
		this.staticExtensions = staticExtensions;
		this.offeredKey = offeredKey;
	}

	/** Extracts the outline of a parsed module whose dependencies have been resolved. */
	public static function of(state:ModuleState):ModuleOutline {
		var ast = state.parsedAst();
		var dependencies = state.dependencies.copy();
		dependencies.sort(Reflect.compare);
		var resolutionReads = state.resolutionReads().copy();
		resolutionReads.sort(compareInt);
		var classes = [
			for (classDecl in ast.classes)
				ModuleCanonicalizer.typePath(state.name, ast.packageName, classDecl.name, classDecl.visibility)
		];
		var resolvableClasses = [], resolvableEnums = [];
		for (index in 0...classes.length) {
			var decl = ast.classes[index];
			if (TypeDescriptorContents.resolvable(classes[index], decl.span, decl.metadata))
				resolvableClasses.push(classes[index]);
		}
		for (decl in ast.interfaces) {
			var name = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
			if (TypeDescriptorContents.resolvable(name, decl.span, decl.documentationMetadata))
				resolvableClasses.push(name);
		}
		for (decl in ast.enums) {
			var name = ModuleCanonicalizer.typePath(state.name, ast.packageName, decl.name, decl.visibility);
			if (TypeDescriptorContents.resolvable(name, decl.span, decl.metadata))
				resolvableEnums.push(name);
		}
		var entryPoint = entryPointOf(state.name, ast);
		var nameParts = new ModuleNameParts(state.name, ast);
		var staticExtensions = StaticExtensionTable.outlineOf(state.name, ast);
		var offeredKey = staticExtensions.offeredKey();
		return new ModuleOutline(dependencies, resolutionReads, classes, entryPoint, nameParts,
			staticExtensions, offeredKey, resolvableClasses, resolvableEnums);
	}

	/**
	 * The function a program whose entry is module `moduleName` starts at: its module-level `main`, named as every module-level
	 * function is (`Module.main`), else the first class's static `main`; `main`, which no function is named, when it has neither.
	 */
	public static function entryPointOf(moduleName:String, ast:compiler.syntax.Ast.AstProgram):String {
		for (fn in ast.functions)
			if (fn.name == "main")
				return ModuleCanonicalizer.canonicalName(moduleName, fn.name);
		for (classDecl in ast.classes)
			for (method in classDecl.methods)
				if (method.name == "main" && method.isStatic)
					return ModuleCanonicalizer.typePath(moduleName, ast.packageName, classDecl.name,
						classDecl.visibility) + ".main";
		return "main";
	}

	/** `--check-reuse`: whether this outline matches `other` in every field it persists. */
	public function same(other:ModuleOutline):Bool {
		if (other == this)
			return true;
		if (entryPoint != other.entryPoint || offeredKey != other.offeredKey
			|| !staticExtensions.same(other.staticExtensions))
			return false;
		if (!sameStrings(dependencies, other.dependencies) || !sameStrings(classes, other.classes)
			|| !sameStrings(resolvableClasses, other.resolvableClasses)
			|| !sameStrings(resolvableEnums, other.resolvableEnums))
			return false;
		if (resolutionReads.length != other.resolutionReads.length)
			return false;
		for (index in 0...resolutionReads.length)
			if (resolutionReads[index] != other.resolutionReads[index])
				return false;
		var left = new Digest(), right = new Digest();
		nameParts.feed(left);
		other.nameParts.feed(right);
		return left.first == right.first && left.second == right.second;
	}

	public static function write(output:QueryStoreWriter, outline:Null<ModuleOutline>):Void {
		output.flag(outline != null);
		if (outline == null)
			return;
		writeTexts(output, outline.dependencies);
		output.count(outline.resolutionReads.length);
		output.ints(outline.resolutionReads, 0, outline.resolutionReads.length);
		writeTexts(output, outline.classes);
		writeTexts(output, outline.resolvableClasses);
		writeTexts(output, outline.resolvableEnums);
		output.text(outline.entryPoint);
		outline.nameParts.write(output);
		outline.staticExtensions.write(output);
	}

	public static function read(input:QueryStoreReader):Null<ModuleOutline> {
		if (!input.flag())
			return null;
		var dependencies = readTexts(input);
		var resolutionReads = [for (_ in 0...input.count()) input.scalar()];
		var classes = readTexts(input);
		var resolvableClasses = readTexts(input), resolvableEnums = readTexts(input);
		var entryPoint = input.text();
		var nameParts = ModuleNameParts.read(input);
		var staticExtensions = StaticExtensionOutline.read(input);
		var offeredKey = staticExtensions.offeredKey();
		return new ModuleOutline(dependencies, resolutionReads, classes, entryPoint, nameParts,
			staticExtensions, offeredKey, resolvableClasses, resolvableEnums);
	}

	static function writeTexts(output:QueryStoreWriter, values:Array<String>):Void {
		output.count(values.length);
		for (value in values)
			output.text(value);
	}

	static function readTexts(input:QueryStoreReader):Array<String>
		return [for (_ in 0...input.count()) input.text()];

	static function sameStrings(left:Array<String>, right:Array<String>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function compareInt(left:Int, right:Int):Int
		return left < right ? -1 : left > right ? 1 : 0;
}
