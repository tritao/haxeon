package compiler.types;

import compiler.syntax.Ast.AstClass;

/**
 * What the runtime descriptor of a declaration holds (`runtime.TypeDescriptor`, docs/design/TYPE_VALUES.md), read from the
 * declaration alone, so a warm build makes the descriptor a fresh build makes. The lists are HashLink's and declared, whatever
 * the build keeps: a class's own instance fields are its methods, then its variables, each in declaration order, an override
 * listed with the base that declares it and a property without storage not listed; its class fields are its statics in
 * declaration order; an enum's are its cases.
 */
class TypeDescriptorContents {
	/** Runtime representations are private. Standard library declarations opt in with @:keep. */
	public static function resolvable(name:String, span:compiler.core.Source.SourceSpan,
			metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>):Bool {
		if (StringTools.startsWith(name, "runtime."))
			return false;
		if (!span.file.isStandardLibrarySource)
			return true;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == ":keep" || entry.name == "keep")
					return true;
		return false;
	}

	public final name:String;

	/** The declaration's base class, whose descriptor the descriptor names; null for none. */
	public final base:Null<String>;

	public final ownInstanceFields:Array<String>;
	public final classFields:Array<String>;
	public final cases:Array<String>;

	function new(name:String, base:Null<String>, ownInstanceFields:Array<String>, classFields:Array<String>,
			cases:Array<String>) {
		this.name = name;
		this.base = base;
		this.ownInstanceFields = ownInstanceFields;
		this.classFields = classFields;
		this.cases = cases;
	}

	/** The contents of `name`'s descriptor; a declaration without members to list (an interface, `String`) has its name alone. */
	public static function of(declarations:DeclarationIndex, name:String):TypeDescriptorContents {
		if (declarations.classes.exists(name)) {
			var declaration = declarations.classes.get(name);
			return new TypeDescriptorContents(name,
				declaration.base == null ? null : compiler.types.typing.BodyTyper.inheritanceName(declaration.base),
				ownInstanceFieldsOf(declaration), classFieldsOf(declaration), []);
		}
		if (declarations.enums.exists(name))
			return new TypeDescriptorContents(name, null, [], [],
				[for (enumCase in declarations.enums.get(name).cases) enumCase.name]);
		return new TypeDescriptorContents(name, null, [], [], []);
	}

	/** Restores a descriptor from its persisted `StoredTypeDescriptor` record. */
	public static function ofStored(entry:StoredTypeDescriptor):TypeDescriptorContents
		return new TypeDescriptorContents(entry.name, entry.base, entry.ownInstanceFields, entry.classFields,
			entry.cases);

	/** A descriptor with no listed members (an interface or builtin). */
	public static function empty(name:String):TypeDescriptorContents
		return new TypeDescriptorContents(name, null, [], [], []);

	/**
	 * Whether `validated` lists the members of `written`, the same class, in the order `written` does, statics of both kinds
	 * together. `validated` may have members of its own between them: the accessors and defaults its interfaces gave it.
	 */
	public static function keepsMemberOrder(validated:AstClass, written:AstClass):Bool
		return inOrder(written.methods, validated.methods, method -> method.name)
			&& inOrder(written.fields, validated.fields, field -> field.name)
			&& inOrder(classFieldsOf(written), classFieldsOf(validated), name -> name);

	/** Whether the names of `part` are among those of `all`, in that order. */
	static function inOrder<T>(part:Array<T>, all:Array<T>, nameOf:(T) -> String):Bool {
		var next = 0;
		for (item in all)
			if (next < part.length && nameOf(item) == nameOf(part[next]))
				next++;
		return next == part.length;
	}

	/** `declaration`'s instance fields, without its bases'. */
	static function ownInstanceFieldsOf(declaration:AstClass):Array<String> {
		var fields:Array<String> = [];
		for (method in declaration.methods)
			if (!method.isStatic && method.name != "new" && method.isOverride != true)
				fields.push(method.name);
		for (field in declaration.fields)
			if (!field.isStatic && StructProperties.hasStorage(field))
				fields.push(field.name);
		return fields;
	}

	static function classFieldsOf(declaration:AstClass):Array<String> {
		var members:Array<{name:String, start:Int}> = [];
		for (method in declaration.methods)
			if (method.isStatic)
				members.push({name: method.name, start: method.span.start});
		for (field in declaration.fields)
			if (field.isStatic && (field.isInline || StructProperties.hasStorage(field)))
				members.push({name: field.name, start: field.span.start});
		members.sort((left, right) -> left.start - right.start);
		return [for (member in members) member.name];
	}
}

/**
 * Persisted runtime type descriptor and `Std.isOfType` nominal arity for one described type (ADR 0025, F5.2): lets a settled
 * restarted build assemble runtime type descriptors without rebuilding `DeclarationIndex` from parsed ASTs.
 * `runtimeKind`: 0 = none/builtin, 1 = Class, 2 = Interface, 3 = Enum.
 */
typedef StoredTypeDescriptor = {
	final name:String;
	final base:Null<String>;
	final ownInstanceFields:Array<String>;
	final classFields:Array<String>;
	final cases:Array<String>;
	final runtimeKind:Int;
	final runtimeArity:Int;
}
