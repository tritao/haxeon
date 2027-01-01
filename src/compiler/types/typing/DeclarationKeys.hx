package compiler.types.typing;

import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.semantic.SemanticProgram;
import compiler.semantic.WarmLineage;
import compiler.semantic.WarmLineage.FileDeclarations;
import compiler.semantic.WarmLineage.FunctionFiles;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstFunctions;
import runtime.ObjectMap;

/** A function's declaration key, and the same key when its signature is left, in part, to its body; else null. */
class DeclarationKey {
	public final key:Null<String>;
	public final inferred:Null<String>;

	public function new(key:Null<String>, inferred:Null<String>) {
		this.key = key;
		this.inferred = inferred;
	}
}

/**
 * The declaration keys of one module's canonical declarations (`ModuleState.canonicalClasses` and the rest): which of their
 * functions leave their signature, in part, to their bodies, by declaration order; a function's key is its owner's name and its
 * own, made when a build first looks it up (`find`). Made once per canonicalization of the module and kept in the session's
 * database (`SessionState.declarationKeys`): a module whose canonical declarations are the ones it was made from keeps it, so a
 * build pays only for the modules canonicalized again.
 */
class ModuleDeclarationKeys {
	/** The file the declarations' spans name: a function is looked up in the keys of its span's file (`DeclarationKeys`). */
	public final file:Null<SourceFile>;

	/** The functions of the declarations whose span names another file, with their keys. */
	public final elsewhere:Array<{fn:AstFunction, key:DeclarationKey}> = [];

	/** By declaration order (`walk`), whether the function leaves its signature, in part, to its body. */
	final inferred:Array<Bool> = [];

	/** By function, its first place in declaration order (`walk`), and by place its owner's name: what `find` looks a key up by. */
	final places = new ObjectMap<AstFunction, Int>();

	final owners:Array<Null<String>> = [];

	final classes:Array<AstClass>;
	final abstracts:Array<AstAbstract>;
	final enums:Array<AstEnum>;
	final interfaces:Array<AstInterface>;
	final functions:Array<AstFunction>;

	public function new(classes:Array<AstClass>, abstracts:Array<AstAbstract>, enums:Array<AstEnum>,
			interfaces:Array<AstInterface>, functions:Array<AstFunction>) {
		this.classes = classes;
		this.abstracts = abstracts;
		this.enums = enums;
		this.interfaces = interfaces;
		this.functions = functions;
		var file = mostNamedFile();
		this.file = file;
		walk((fn, owner, inferable, index) -> {
			var leaves = inferable && AstFunctions.leavesSignatureToInference(fn);
			inferred.push(leaves);
			owners.push(owner);
			if (!places.exists(fn))
				places.set(fn, index);
			if (fn.span.file.origin != file)
				elsewhere.push({fn: fn, key: keyOf(fn, owner, leaves)});
			return false;
		});
	}

	/** The key of `fn`, one of the functions of the module's declarations, or null for another function. */
	public function find(fn:AstFunction):Null<DeclarationKey> {
		var index = places.get(fn);
		return index == null ? null : keyOf(fn, owners[index], inferred[index]);
	}

	/**
	 * Calls `visit` with each function of the declarations, its owner's name (null for a module function), whether its body can
	 * give its signature (an interface's or enum's method cannot) and its place in that order, until `visit` returns true.
	 */
	function walk(visit:(fn:AstFunction, owner:Null<String>, inferable:Bool, index:Int) -> Bool):Void {
		var index = 0;
		for (decl in classes)
			for (method in decl.methods)
				if (visit(method, decl.name, true, index++))
					return;
		for (decl in abstracts)
			for (method in decl.methods)
				if (visit(method, decl.name, true, index++))
					return;
		for (decl in enums)
			if (decl.methods != null)
				for (method in decl.methods)
					if (visit(method, decl.name, false, index++))
						return;
		// An interface's method has no body to give its signature.
		for (decl in interfaces)
			for (method in decl.methods)
				if (visit(method, decl.name, false, index++))
					return;
		for (fn in functions)
			if (visit(fn, null, true, index++))
				return;
	}

	static function keyOf(fn:AstFunction, owner:Null<String>, inferred:Bool):DeclarationKey {
		var key = owner == null ? fn.name : owner + "." + fn.name;
		return new DeclarationKey(key, inferred ? key : null);
	}

	/** Whether `fn` is one of the functions of the module's declarations: `find` gives it a key. */
	public function holds(fn:AstFunction):Bool
		return places.exists(fn);

	/** Whether this was made from these canonical declarations: a module canonicalized again holds new ones. */
	public function madeFrom(classes:Array<AstClass>, abstracts:Array<AstAbstract>, enums:Array<AstEnum>,
			interfaces:Array<AstInterface>, functions:Array<AstFunction>):Bool
		return this.classes == classes && this.abstracts == abstracts && this.enums == enums
			&& this.interfaces == interfaces && this.functions == functions;

	/**
	 * Whether these are the methods of one of the module's classes as it was canonicalized, whose keys this holds: a class the
	 * semantic program refreshed or gave an implicit constructor is another object, which keeps the methods it did not change in the
	 * same array.
	 */
	public function holdsClassMethods(methods:Array<AstFunction>):Bool {
		for (decl in classes)
			if (decl.methods == methods)
				return true;
		return false;
	}

	public function holdsAbstractMethods(methods:Array<AstFunction>):Bool {
		for (decl in abstracts)
			if (decl.methods == methods)
				return true;
		return false;
	}

	public function holdsEnumMethods(methods:Array<AstFunction>):Bool {
		for (decl in enums)
			if (decl.methods == methods)
				return true;
		return false;
	}

	public function holdsInterfaceMethods(methods:Array<AstFunction>):Bool {
		for (decl in interfaces)
			if (decl.methods == methods)
				return true;
		return false;
	}

	/**
	 * The file most of the module's functions' spans name: the module's source, whatever a generated declaration among them names
	 * (the class of a module's variables, `ModuleFields`).
	 */
	function mostNamedFile():Null<SourceFile> {
		var files:Array<SourceFile> = [], counts:Array<Int> = [];
		walk((fn, _, _, _) -> {
			var at = files.indexOf(fn.span.file.origin);
			if (at < 0) {
				files.push(fn.span.file.origin);
				counts.push(1);
			} else
				counts[at]++;
			return false;
		});
		var best = -1;
		for (index in 0...files.length)
			if (best < 0 || counts[index] > counts[best])
				best = index;
		return best < 0 ? null : files[best];
	}
}

/**
 * The key of each function of a program, for `DeclarationTypeTable`: the keys of the modules' canonical declarations
 * (`ModuleDeclarationKeys`), each found through the file the function's span names, and the keys of the functions the semantic
 * program made itself (an abstract's methods with its type parameters, an implicit constructor, an interface variable's accessors,
 * a function given its new body), found by a walk of the program's declarations that skips every one a module holds.
 */
class DeclarationKeys {
	final modules:ObjectMap<SourceFile, ModuleDeclarationKeys>;
	final parentOwn:Null<ObjectMap<AstFunction, DeclarationKey>>;
	final parentLookedUp:Null<ObjectMap<AstFunction, DeclarationKey>>;

	/**
	 * The keys of the functions no module's keys hold: those the semantic program made or kept from an earlier canonicalization, and
	 * the copies the typer aliases (`alias`). A lookup that finds no key without them walks the program for those of the
	 * function's file (`walked`): a build typing a body or two asks of few files, and naming every declaration's costs more than
	 * typing them. `makeOwn` names all of them at once, for workers to share.
	 */
	var own = new ObjectMap<AstFunction, DeclarationKey>();

	var ownMade = false;

	/** The files whose functions' keys `own` holds, while it does not hold every file's (`ownMade`). */
	var walked = new ObjectMap<SourceFile, Bool>();

	/** How many files are walked for one by one, each walk passing over the whole program, before `makeOwn` does the rest at once. */
	static inline final MAX_FILE_WALKS = 8;

	/** The same files, to walk the modules the program loads later for them too. */
	var walkedFiles:Array<SourceFile> = [];

	/** How many of the modules the program loaded since it was made (`SemanticProgram.registered`) have their functions' keys here. */
	var registeredHeld = 0;

	final semantic:SemanticProgram;

	/** The keys of the functions of the modules looked up so far, `none` for one without (`forgetLookups`). */
	var lookedUp = new ObjectMap<AstFunction, DeclarationKey>();

	final none = new DeclarationKey(null, null);

	public function new(semantic:SemanticProgram, moduleKeys:Array<ModuleDeclarationKeys>, ?parent:DeclarationKeys) {
		this.semantic = semantic;
		if (parent != null) {
			parentOwn = parent.own;
			parentLookedUp = parent.lookedUp;
			ownMade = true;
			registeredHeld = parent.registeredHeld;
		} else {
			parentOwn = null;
			parentLookedUp = null;
		}
		modules = parent != null ? parent.modules : new ObjectMap<SourceFile, ModuleDeclarationKeys>();
		if (parent == null) {
			for (module in moduleKeys) {
				var file = module.file;
				if (file != null)
					modules.set(file, module);
			}
			addElsewhere();
		}
	}

	/** A worker-local view sharing the immutable module keys and reading parent caches read-only. */
	public function workerClone():DeclarationKeys {
		if (!ownMade)
			makeOwn();
		return new DeclarationKeys(semantic, [], this);
	}

	/** The keys a module's keys hold that are not found through its file (`ModuleDeclarationKeys.elsewhere`). */
	function addElsewhere():Void
		for (module in modules)
			for (entry in module.elsewhere)
				own.set(entry.fn, entry.key);

	/** Makes all the keys no module's keys hold (`own`). */
	function makeOwn():Void {
		ownMade = true;
		addProgram(semantic.program, null);
		registeredHeld = 0;
		addRegistered();
	}

	/**
	 * Makes the keys no module's keys hold of the functions whose span names `file`: of the declarations that have one there
	 * (`FunctionFiles`), which a program whose bodies are replaced keeps, rather than by going over every declaration.
	 */
	function walkFile(file:SourceFile):Void {
		walked.set(file, true);
		walkedFiles.push(file);
		var program = semantic.program;
		if (semantic.isLazy)
			addProgram(program, file);
		else {
			var index = semantic.warm.functionFiles;
			if (index == null) {
				index = new FunctionFiles(functionFiles(program));
				semantic.warm.functionFiles = index;
			}
			var held = index.files.get(file), replaced = index.replaced;
			function positions(indexed:Null<Array<Int>>, replacedThere:Array<Int>):Array<Int> {
				var all:Array<Int> = [];
				WarmLineage.union(all, indexed ?? [], replacedThere);
				return all;
			}
			for (at in positions(held == null ? null : held.classes, replaced.classes))
				addClass(program.classes[at], file);
			for (at in positions(held == null ? null : held.abstracts, replaced.abstracts))
				addAbstract(program.abstracts[at], file);
			for (at in positions(held == null ? null : held.enums, replaced.enums))
				addEnum(program.enums[at], file);
			for (at in positions(held == null ? null : held.interfaces, replaced.interfaces))
				addInterface(program.interfaces[at], file);
			for (at in positions(held == null ? null : held.functions, replaced.functions))
				addFunction(program.functions[at], file);
		}
		for (index in 0...registeredHeld)
			addProgram(semantic.registered[index], file);
	}

	static function functionFiles(program:AstProgram):ObjectMap<SourceFile, FileDeclarations> {
		var files = new ObjectMap<SourceFile, FileDeclarations>();
		function of(fn:AstFunction):FileDeclarations {
			var file = fn.span.file.origin, found = files.get(file);
			if (found == null) {
				found = new FileDeclarations();
				files.set(file, found);
			}
			return found;
		}
		inline function note(into:Array<Int>, position:Int):Void
			if (into.length == 0 || into[into.length - 1] != position)
				into.push(position);
		for (position in 0...program.classes.length)
			for (method in program.classes[position].methods)
				note(of(method).classes, position);
		for (position in 0...program.abstracts.length)
			for (method in program.abstracts[position].methods)
				note(of(method).abstracts, position);
		for (position in 0...program.enums.length) {
			var methods = program.enums[position].methods;
			if (methods != null)
				for (method in methods)
					note(of(method).enums, position);
		}
		for (position in 0...program.interfaces.length)
			for (method in program.interfaces[position].methods)
				note(of(method).interfaces, position);
		for (position in 0...program.functions.length)
			note(of(program.functions[position]).functions, position);
		for (declarations in files)
			declarations.seal();
		return files;
	}

	/** Makes the keys of the modules the program loaded since the last call, for what the program was walked for. */
	function addRegistered():Void
		while (registeredHeld < semantic.registered.length) {
			var program = semantic.registered[registeredHeld++];
			if (ownMade)
				addProgram(program, null);
			else
				for (file in walkedFiles)
					addProgram(program, file);
		}

	/**
	 * Makes the keys of the functions of `program`'s declarations that no module's keys hold: of those in the file `only`, when
	 * it is given.
	 */
	function addProgram(program:AstProgram, only:Null<SourceFile>):Void {
		for (decl in program.classes)
			addClass(decl, only);
		for (decl in program.abstracts)
			addAbstract(decl, only);
		for (decl in program.enums)
			addEnum(decl, only);
		for (decl in program.interfaces)
			addInterface(decl, only);
		for (fn in program.functions)
			addFunction(fn, only);
	}

	static inline function wanted(fn:AstFunction, only:Null<SourceFile>):Bool
		return only == null || fn.span.file.origin == only;

	function addClass(decl:AstClass, only:Null<SourceFile>):Void {
		if (only != null && !anyIn(decl.methods, only))
			return;
		var module = modules.get(decl.span.file.origin);
		if (module == null || !module.holdsClassMethods(decl.methods))
			for (method in decl.methods)
				if (wanted(method, only))
					addMissing(method, decl.name + "." + method.name, true);
	}

	function addAbstract(decl:AstAbstract, only:Null<SourceFile>):Void {
		if (only != null && !anyIn(decl.methods, only))
			return;
		var module = modules.get(decl.span.file.origin),
			heldHere = module != null && module.holdsAbstractMethods(decl.methods);
		for (method in decl.methods) {
			if (!wanted(method, only))
				continue;
			var name = decl.name + "." + method.name;
			if (!heldHere)
				addMissing(method, name, true);
			// The signature table holds an abstract's methods with the owner's type parameters added.
			var signature = semantic.signatures.get(name);
			if (signature != null && signature != method)
				addMissing(signature, name, true);
		}
	}

	function addEnum(decl:AstEnum, only:Null<SourceFile>):Void {
		var methods = decl.methods;
		if (methods == null || (only != null && !anyIn(methods, only)))
			return;
		var module = modules.get(decl.span.file.origin);
		if (module == null || !module.holdsEnumMethods(methods))
			for (method in methods)
				if (wanted(method, only))
					addMissing(method, decl.name + "." + method.name, false);
	}

	function addInterface(decl:AstInterface, only:Null<SourceFile>):Void {
		if (only != null && !anyIn(decl.methods, only))
			return;
		var module = modules.get(decl.span.file.origin);
		if (module == null || !module.holdsInterfaceMethods(decl.methods))
			for (method in decl.methods)
				if (wanted(method, only))
					addMissing(method, decl.name + "." + method.name, false);
	}

	function addFunction(fn:AstFunction, only:Null<SourceFile>):Void
		if (wanted(fn, only))
			addMissing(fn, fn.name, true);

	static function anyIn(methods:Array<AstFunction>, file:SourceFile):Bool {
		for (method in methods)
			if (method.span.file.origin == file)
				return true;
		return false;
	}

	/** The key of the declaration `fn` is, or null for a function no declaration holds (a closure, a specialization). */
	public inline function key(fn:AstFunction):Null<String>
		return resolve(fn).key;

	/** The key of `fn` when its signature is left, in part, to its body; null otherwise. */
	public inline function inferredKey(fn:AstFunction):Null<String>
		return resolve(fn).inferred;

	/** Gives `copy`, a function rewritten from `original` with the same arguments and result, the original's keys. */
	public function alias(copy:AstFunction, original:AstFunction):Void {
		var found = resolve(original);
		if (found.key != null)
			own.set(copy, found);
	}

	final transientFns:Array<AstFunction> = [];

	/** Directly registers a freshly canonicalized function's key so fast-path body typing never triggers a whole-program file walk. */
	public function registerKnown(fn:AstFunction, key:String, inferred:Bool):Void {
		lookedUp.remove(fn);
		own.set(fn, new DeclarationKey(key, inferred ? key : null));
		transientFns.push(fn);
	}

	/** Removes only transient keys registered via `registerKnown`, preserving permanent program-wide lookups across warm edits. */
	public function clearTransient():Void {
		for (fn in transientFns) {
			lookedUp.remove(fn);
			own.remove(fn);
		}
		transientFns.truncate(0);
	}

	/** Replaces one module's `ModuleDeclarationKeys` in place after a single-file declaration patch. */
	public function updateModule(oldFile:Null<SourceFile>, module:ModuleDeclarationKeys):Void {
		if (oldFile != null) {
			modules.remove(oldFile);
			walked.remove(oldFile);
			walkedFiles.remove(oldFile);
		}
		var file = module.file;
		if (file != null) {
			modules.set(file, module);
			walked.remove(file);
		}
		clearTransient();
	}

	/**
	 * Forgets the keys looked up and those made here, once the program is typed: the semantic program keeps the table. A later lookup
	 * finds them again; the typer's aliases are typing's own.
	 */
	public function forgetLookups():Void {
		lookedUp = new ObjectMap();
		own = new ObjectMap();
		if (parentOwn == null)
			addElsewhere();
		ownMade = false;
		walked = new ObjectMap();
		walkedFiles = [];
		registeredHeld = 0;
	}

	/** The keys of `fn`, found in the module its span's file is the first time it is looked up. */
	function resolve(fn:AstFunction):DeclarationKey {
		var known = lookedUp.get(fn);
		if (known != null)
			return known;
		addRegistered();
		known = own.get(fn);
		if (known != null)
			return known;
		if (parentLookedUp != null) {
			known = parentLookedUp.get(fn);
			if (known != null)
				return known;
		}
		if (parentOwn != null) {
			known = parentOwn.get(fn);
			if (known != null)
				return known;
		}
		var module = modules.get(fn.span.file.origin), found = module == null ? null : module.find(fn);
		if (found == null && !ownMade && !walked.exists(fn.span.file.origin)) {
			if (walkedFiles.length < MAX_FILE_WALKS)
				walkFile(fn.span.file.origin);
			else
				makeOwn();
			return resolve(fn);
		}
		var resolved = found == null ? none : found;
		lookedUp.set(fn, resolved);
		return resolved;
	}

	/**
	 * `--check-reuse`: fails unless every function of `semantic` has the keys that keys made afresh from the whole program give it,
	 * walking every declaration and signature.
	 */
	public function check(semantic:SemanticProgram):Void {
		var fresh = new ObjectMap<AstFunction, String>(),
			freshInferred = new ObjectMap<AstFunction, String>(),
			functions:Array<AstFunction> = [];
		function mark(fn:AstFunction, name:String):Void
			if (AstFunctions.leavesSignatureToInference(fn))
				freshInferred.set(fn, name);
		for (name => fn in semantic.signatures) {
			fresh.set(fn, name);
			functions.push(fn);
		}
		for (decl in semantic.program.abstracts)
			for (method in decl.methods) {
				fresh.set(method, decl.name + "." + method.name);
				functions.push(method);
			}
		for (decl in semantic.program.enums)
			if (decl.methods != null)
				for (method in decl.methods) {
					fresh.set(method, decl.name + "." + method.name);
					functions.push(method);
				}
		for (decl in semantic.program.classes)
			for (method in decl.methods) {
				if (!fresh.exists(method))
					fresh.set(method, decl.name + "." + method.name);
				functions.push(method);
			}
		var interfaces = [for (decl in semantic.program.interfaces) decl.name => true];
		for (name => fn in semantic.signatures) {
			var info = semantic.methodInfo.get(name);
			if (info == null || !interfaces.exists(info.owner))
				mark(fn, name);
		}
		for (fn in semantic.program.functions)
			mark(fn, fn.name);
		for (decl in semantic.program.classes)
			for (method in decl.methods)
				mark(method, decl.name + "." + method.name);
		for (decl in semantic.program.abstracts)
			for (method in decl.methods)
				mark(method, decl.name + "." + method.name);
		for (fn in functions)
			if (key(fn) != fresh.get(fn) || inferredKey(fn) != freshInferred.get(fn))
				throw new InternalError('--check-reuse: the kept declaration keys of "${fresh.get(fn)}" are "${key(fn)}" and "${inferredKey(fn)}", made from the whole program "${fresh.get(fn)}" and "${freshInferred.get(fn)}"');
	}

	function addMissing(fn:AstFunction, name:String, inferable:Bool):Void {
		// A module's function has its key there: looking it up would make it, for much of the program at each build.
		var module = modules.get(fn.span.file.origin);
		if (module != null && module.holds(fn))
			return;
		if (key(fn) == null) {
			lookedUp.remove(fn);
			own.set(fn,
				new DeclarationKey(name, inferable && AstFunctions.leavesSignatureToInference(fn) ? name : null));
		}
	}
}
