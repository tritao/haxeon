package compiler.service;

import compiler.Compiler.CompileResult;
import compiler.core.Source.SourceSpan;
import compiler.ir.analysis.IrReachability;
import compiler.ir.model.Ir.IrProgram;
import compiler.semantic.ModuleCanonicalizer;
import compiler.syntax.Ast.AstFunction;

/** A source function the program's entry never reaches. */
typedef UnreachableFunction = {
	/** Its canonical name, as the program's functions are named (`Box.get`, `app.Tools.used`). */
	final name:String;

	/** The module that declares it. */
	final module:String;

	/** Its name in the source, at its declaration. */
	final span:SourceSpan;
}

/**
 * The functions declared in some modules that their program never runs: neither the entry nor a `@:keep` or `@:expose`
 * function reaches them (`IrReachability`: calls, closures, dispatch to classes the program constructs, reflection by name).
 * Read from a compile's program (`CompileResult.ir`), which must be whole: compiled without inlining and without dropping
 * what nothing reaches, as a compiler session compiles (docs/design/DEAD_CODE_WARNINGS.md, level 3).
 *
 * A source function is reached when a function made from it is: itself, or a specialization of it (`GenericSpecialization`).
 * A method a reached override replaces counts as reached: dispatch runs the override, but the method is the contract it
 * fulfils. A function the frontend never typed, which nothing named, is not in the program and so is unreached. Interface
 * methods, extern functions and enum methods are not reported.
 */
class UnreachableFunctions {
	/**
	 * The functions of `modules` (module names) that `result`, a compile of entry module `entryModule`, never reaches. A function
	 * a host calls by name (the live host's `start`, `tick`, ...) is reached when the compile exports it
	 * (`Compiler.setExportedFunctions`), as a live build does.
	 */
	public static function find(compiler:Compiler, result:CompileResult, entryModule:String,
			modules:Array<String>):Array<UnreachableFunction> {
		var reached = reachedSources(result.ir), found:Array<UnreachableFunction> = [];
		for (moduleName in modules) {
			var state = compiler.modules.get(moduleName);
			if (state == null || state.ast == null || state.source.isStandardLibrarySource)
				continue;
			var ast = state.parsedAst(), declared = state.signatureFingerprints;
			function check(owner:Null<String>, fn:AstFunction):Void {
				if (fn.isExtern == true)
					return;
				var key = keyOf(declared, owner, fn.name);
				if (key == null)
					return;
				var name = ModuleCanonicalizer.canonicalName(moduleName, entryModule, key);
				if (!reached.exists(name))
					found.push({name: name, module: moduleName, span: fn.nameSpan ?? fn.span});
			}
			for (fn in ast.functions)
				check(null, fn);
			for (decl in ast.classes)
				if (decl.isExtern != true)
					for (method in decl.methods)
						check(decl.name, method);
			for (decl in ast.abstracts)
				for (method in decl.methods)
					check(decl.name, method);
		}
		found.sort((left, right) -> left.span.file.path == right.span.file.path ? left.span.start
			- right.span.start : Reflect.compare(left.span.file.path, right.span.file.path));
		return found;
	}

	/**
	 * The key a module's declared functions (`ModuleState.signatureFingerprints`) give the function `name` of type `owner`, or
	 * of the module when `owner` is null: the owner's name is qualified by its package when the type is named like its module.
	 */
	static function keyOf(declared:Map<String, String>, owner:Null<String>, name:String):Null<String> {
		if (owner == null)
			return declared.exists(name) ? name : null;
		var local = owner + "." + name;
		if (declared.exists(local))
			return local;
		for (key in declared.keys())
			if (StringTools.endsWith(key, "." + local))
				return key;
		return null;
	}

	/**
	 * The canonical names of the source functions `program` runs, counting what a reached override replaces. Besides its entry,
	 * it starts at the functions it keeps whether reached or not: `@:keep`, `@:expose` and exports.
	 */
	static function reachedSources(program:IrProgram):Map<String, Bool> {
		var roots = [for (fn in program.functions) if (fn.retention != Reachable) fn.name];
		var reachable = IrReachability.functions(program, program.entryPoint, roots),
			sources:Map<String, Bool> = [],
			sourceOf:Map<String, String> = [];
		for (fn in program.functions)
			switch fn.kind {
				case Ordinary:
					sourceOf.set(fn.name, fn.name);
				case GenericSpecialization(generic):
					sourceOf.set(fn.name, generic);
				default:
			}
		for (name => source in sourceOf)
			if (reachable.exists(name))
				sources.set(source, true);
		// A reached method makes the methods it overrides reached: walk each class's base chain.
		var objects:Map<String, compiler.ir.model.Ir.IrObject> =
			[for (object in program.objects) object.name => object];
		for (object in program.objects)
			for (method in object.methods)
				if (reachable.exists(method.functionName.name)) {
					var base = object.base;
					while (base != null) {
						var ancestor = objects.get(base);
						if (ancestor == null)
							break;
						for (inherited in ancestor.methods) {
							var source = sourceOf.get(inherited.functionName.name);
							if (inherited.name == method.name && source != null)
								sources.set(source, true);
						}
						base = ancestor.base;
					}
				}
		return sources;
	}
}
