package compiler.semantic;

import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorField;
import compiler.types.typing.TypedClassHeaders;
import runtime.ObjectMap;

/**
 * What `SemanticAssembly` changed of the last assembled program's declarations: `classes` is `baseClasses` but at
 * `changedClasses`, and `functions` is `baseFunctions` but at `changedFunctions`; same lengths, same names in the same order.
 */
typedef CanonicalDelta = {
	final baseClasses:Array<AstClass>;
	final classes:Array<AstClass>;
	final changedClasses:Array<Int>;
	final baseFunctions:Array<AstFunction>;
	final functions:Array<AstFunction>;
	final changedFunctions:Array<Int>;
}

/** By source file, the positions of the program's declarations with a function there (`DeclarationKeys.walkFile`). */
class FileDeclarations {
	/** What the empty lists of a finished index share (`seal`). */
	@:processWide("an empty list, only ever read")
	static final NONE:Array<Int> = [];

	public var classes(default, null):Array<Int> = [];
	public var abstracts(default, null):Array<Int> = [];
	public var enums(default, null):Array<Int> = [];
	public var interfaces(default, null):Array<Int> = [];
	public var functions(default, null):Array<Int> = [];

	public function new() {}

	/**
	 * Trims the lists once nothing more is added: an index has them for every file, most of which declare one kind of thing.
	 */
	public function seal():Void {
		classes = sealed(classes);
		abstracts = sealed(abstracts);
		enums = sealed(enums);
		interfaces = sealed(interfaces);
		functions = sealed(functions);
	}

	static inline function sealed(positions:Array<Int>):Array<Int>
		return positions.length == 0 ? NONE : positions;
}

/**
 * Where the functions of a program are, by file: `files` as the program it was made from had them, and the positions
 * `SemanticProgram.replaceBodies` has given other functions since, which every file's walk takes too.
 */
class FunctionFiles {
	/** Past this many replaced declarations the index is made again. */
	public static inline final MAX_REPLACED = 128;

	public final files:ObjectMap<SourceFile, FileDeclarations>;
	public final replaced:FileDeclarations;

	public function new(files:ObjectMap<SourceFile, FileDeclarations>, ?replaced:FileDeclarations) {
		this.files = files;
		this.replaced = replaced ?? new FileDeclarations();
	}

	/** This index after the declarations at `changed` were given other functions; null once that is too many. */
	public function after(changed:FileDeclarations):Null<FunctionFiles> {
		var next = new FileDeclarations();
		WarmLineage.union(next.classes, replaced.classes, changed.classes);
		WarmLineage.union(next.abstracts, replaced.abstracts, changed.abstracts);
		WarmLineage.union(next.enums, replaced.enums, changed.enums);
		WarmLineage.union(next.functions, replaced.functions, changed.functions);
		return next.classes.length + next.abstracts.length + next.enums.length + next.functions.length > MAX_REPLACED
			? null : new FunctionFiles(files, next);
	}
}

/** The positions of the declarations with an `@:hlNative` extern function (`ProgramBodyTyping.checkNativeBoundBodies`). */
typedef NativeBoundPositions = {
	final functions:Array<Int>;
	final classes:Array<Int>;
	final abstracts:Array<Int>;
}

typedef KeptDescriptors = {
	final emitted:Bool;
	final descriptors:Array<NativeTypeDescriptorData>;
}

/**
 * What a `SemanticProgram` knows of the whole program that replacing bodies keeps, so that a warm edit does not find it again
 * in every declaration. A program made by `analyze` or a declaration patch starts with none of it, and each part is made by the
 * first build that asks. A program's own lineage is never changed by the programs made from it, so a failed build leaves it.
 */
class WarmLineage {
	/**
	 * The canonical arrays the program is current with position by position: its declaration at an index is named as theirs,
	 * and was refreshed from theirs or needs nothing of it. Null when that does not hold.
	 */
	public var canonicalClasses:Null<Array<AstClass>> = null;

	public var canonicalFunctions:Null<Array<AstFunction>> = null;

	/** The header facts of the classes the last typing published (`ProgramTyper`), and the classes replaced since. */
	public var typedHeaders:Null<TypedClassHeaders> = null;

	public var staleClasses:Array<Int> = [];

	public var functionFiles:Null<FunctionFiles> = null;
	public var nativeBound:Null<NativeBoundPositions> = null;
	public var descriptors:Null<KeptDescriptors> = null;

	public function new() {}

	/** Whether a type of `kept`'s descriptors is one of `names`, or names one (`Array<pkg.Name>`). */
	public static function describes(kept:KeptDescriptors, names:Array<String>):Bool {
		if (names.length == 0)
			return false;
		function named(type:String):Bool {
			for (name in names)
				if (type.contains(name))
					return true;
			return false;
		}
		function among(nodes:Array<NativeTypeDescriptorField>):Bool {
			for (node in nodes)
				if (named(node.type) || among(node.fields) || among(node.arguments))
					return true;
			return false;
		}
		for (descriptor in kept.descriptors)
			if (named(descriptor.type) || named(descriptor.name) || among(descriptor.fields)
				|| among(descriptor.arguments))
				return true;
		return false;
	}

	/** Fills `into` with the positions of both lists, ascending and once each. */
	public static function union(into:Array<Int>, left:Array<Int>, right:Array<Int>):Void {
		for (position in left)
			into.push(position);
		for (position in right)
			into.push(position);
		if (into.length < 2)
			return;
		into.sort((a, b) -> a - b);
		var kept = 1;
		for (index in 1...into.length)
			if (into[index] != into[kept - 1])
				into[kept++] = into[index];
		into.truncate(kept);
	}
}
