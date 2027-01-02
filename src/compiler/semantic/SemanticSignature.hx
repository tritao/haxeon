package compiler.semantic;

import compiler.core.InternalError;
import compiler.core.StdlibNames;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.AstTypeAlias;
import compiler.syntax.Ast.AstVisibility;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;

/** Deterministic spelling for resolved semantic types and callable signatures. */
class SemanticSignature {
	/**
	 * A structure's name: a digest of its fields' spelling (`TextDigest.compact`), so that a name stays the same length however
	 * deep the structure nests, and the names the process keeps (`IrSymbol`) stop holding whole type spellings. Its 95 bits
	 * make a collision between two structures out of reach (one in 10^16 for a program of a million), where checking for one
	 * would keep every spelling for the process. A module writes the name many times over (a printer, accessors, debug names), so
	 * it is as short as that allows; diagnostics show the fields (`display`). Final controls field writes; it does not change the anonymous object layout.
	 */
	public static function anonymousTypeName(fields:Array<compiler.types.Type.AnonymousField>):String
		return anonymousName(fields, false);

	static function accessSpell(access:Null<compiler.syntax.Ast.AstFieldAccess>):String
		return access == null ? "default" : switch access {
			case DefaultAccess: "default";
			case NullAccess: "null";
			case NeverAccess: "never";
			case GetAccess: "get";
			case SetAccess: "set";
			case DynamicAccess: "dynamic";
		};

	static function hasFieldAccessor(field:compiler.types.Type.AnonymousField):Bool {
		var read = field.readAccess, write = field.writeAccess;
		return read == GetAccess || read == DynamicAccess || write == SetAccess || write == DynamicAccess;
	}

	static function anonymousName(fields:Array<compiler.types.Type.AnonymousField>, provisional:Bool):String
		return '$' + 'anon:' + compiler.core.TextDigest.compact(anonymousFields([for (field in fields) {
			var keepAccess = hasFieldAccessor(field);
			{
				name: field.name,
				type: field.type,
				optional: field.optional,
				isFinal: false,
				readAccess: keepAccess ? field.readAccess : null,
				writeAccess: keepAccess ? field.writeAccess : null
			};
		}], provisional));

	/**
	 * A structure that contains itself cannot be spelled out from its fields, since the spelling would never end.
	 * It is named after the typedef that declares it instead.
	 */
	public static function recursiveAnonymousName(declaration:String):String
		return RECURSIVE_ANONYMOUS_PREFIX + declaration;

	public static function isRecursiveAnonymousName(name:String):Bool
		return name.startsWith(RECURSIVE_ANONYMOUS_PREFIX);

	/** The typedef declaration spelling carried by a recursive anonymous name (`$anon:rec:Tree` -> `Tree`). */
	public static function recursiveAnonymousDeclaration(name:String):String
		return isRecursiveAnonymousName(name) ? name.removePrefix(RECURSIVE_ANONYMOUS_PREFIX) : name;

	static inline final RECURSIVE_ANONYMOUS_PREFIX = '$' + 'anon:rec:';

	public static function isAnonymousName(name:String):Bool
		return name.startsWith('$' + 'anon:');

	/**
	 * How many anonymous shapes have been spelled out. Spelling costs time proportional to the shape's size,
	 * so tests use this to check that a shape is spelled once per declaration, not once per mention.
	 */
	@:threadSafe
	@:processWide("a diagnostic count that tests read as a difference; never part of an output")
	public static var anonymousSpellings = 0;

	static function anonymousFields(fields:Array<compiler.types.Type.AnonymousField>, provisional:Bool = false):String {
		anonymousSpellings++;
		var ordered = fields.copy();
		ordered.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		return '{${[for (field in ordered) {
			var access = (field.readAccess != null || field.writeAccess != null)
				? '(${accessSpell(field.readAccess)},${accessSpell(field.writeAccess)})' : "";
			(field.optional ? "?" : "") + (field.isFinal ? "final " : "") + field.name + access + ":"
				+ spell(field.type, provisional);
		}].join(",")}}';
	}

	public static function type(semanticType:CompilerType):String
		return spell(semanticType, false);

	/**
	 * `type`, except that an object literal's open structure is spelled by the fields it has now, as its name would be if it gained no
	 * more: for an identity made while its unit is typed and kept with what the unit makes (a lambda's captures), never for a key
	 * another unit shares, which `type` refuses to spell from an open structure.
	 */
	public static function provisionalType(semanticType:CompilerType):String
		return spell(semanticType, true);

	static function spellArguments(types:Array<CompilerType>, provisional:Bool):String {
		if (types.length == 0)
			return "";
		if (types.length == 1)
			return spell(types[0], provisional);
		return [for (part in types) spell(part, provisional)].join(",");
	}

	static function spell(semanticType:CompilerType, provisional:Bool):String {
		return switch semanticType {
			case TInt: "Int";
			case TInt64: StdlibNames.INT64;
			case TBool: "Bool";
			case TFloat: "Float";
			case TString: "String";
			case TBytes: "Bytes";
			case THlBytes: StdlibNames.RAW_BYTES;
			case TDynamic: "Dynamic";
			case TNativeAbstract(name): '${StdlibNames.NATIVE_HANDLE}<"$name">';
			case TNativeScalar(name): 'native-scalar:$name';
			case TNever: "Never";
			case TRange: "Range";
			case TVoid: "Void";
			case TTypeParameter(owner, name): 'type-parameter:${owner.name}:$name';
			case TAbstract(name, arguments, _): 'abstract:${name.name}<${spellArguments(arguments, provisional)}>';
			case TQuantity(dimensions): 'quantity:[${compiler.types.DimensionAlgebra.key(dimensions)}]';
			case TInstance(kind, name, arguments):
				var prefix = switch kind {
					case NominalKind.Class: "class";
					case NominalKind.Interface: "interface";
					case NominalKind.Enum: "enum";
					case NominalKind.NativeValue: "native-value";
					default: throw new InternalError('Unknown nominal kind $kind');
				};
				'$prefix:${name.name}<${spellArguments(arguments, provisional)}>';
			case TNull: "null";
			case TNullable(element): 'Null<${spell(element, provisional)}>';
			case TArray(element): 'Array<${spell(element, provisional)}>';
			case TIterator(element): 'Iterator<${spell(element, provisional)}>';
			case TMap(key, value): 'Map<${spell(key, provisional)},${spell(value, provisional)}>';
			case TKeyPath(root, value,
				writable): (writable ? "WritableKeyPath<" : "KeyPath<") + spell(root, provisional) + "," + spell(value,
				provisional) + ">";
			// An escaping mark on an argument that is no function means nothing, as the types compare (`TypeRelations`).
			case TFunction(arguments, result, flags):
				var marks = compiler.types.FunctionTypes.escapingOnFunctions(arguments, flags);
				'(${[for (index in 0...arguments.length) flagMark(marks, index) + spell(arguments[index], provisional)].join(",")})->${spell(result, provisional)}';
			// An open literal structure has no name yet: nothing spelled from one may outlive its unit (MonomorphFrames).
			case TAnonymous(name, fields) if (compiler.types.Monomorphs.isOpenStructureName(name)):
				if (!provisional)
					throw new InternalError('An open literal structure ($name) was spelled before its unit closed it');
				anonymousName(fields, true);
			case TAnonymous(name, _): name;
			// A filled type variable is spelled as its type, so keys made while it is in a type match the ones made after.
			case TMonomorph(cell): cell.bound == null ? 'unknown:${cell.origin}' : spell(cell.bound, provisional);
		};
	}

	/** A source-level spelling for diagnostics; unlike `type`, this omits compiler-only nominal prefixes. */
	public static function display(semanticType:CompilerType):String
		return displayWithin(semanticType, null);

	static function displayWithin(semanticType:CompilerType,
			visiting:Null<Array<Array<compiler.types.Type.AnonymousField>>>):String
		return switch semanticType {
			case TInt: "Int";
			case TInt64: "Int64";
			case TBool: "Bool";
			case TFloat: "Float";
			case TString: "String";
			case TBytes: "Bytes";
			case THlBytes: StdlibNames.RAW_BYTES;
			case TDynamic: "Dynamic";
			case TNativeAbstract(name): '${StdlibNames.NATIVE_HANDLE}<"$name">';
			case TNativeScalar(name): compiler.ffi.NativeLayout.scalarName(name);
			case TNever: "Never";
			case TRange: "Range";
			case TVoid: "Void";
			case TTypeParameter(_, name): name;
			case TAbstract(name, arguments, _), TInstance(_, name, arguments):
				displayApplied(name.name, arguments, visiting);
			case TQuantity(dimensions):
				compiler.types.DimensionAlgebra.display(dimensions);
			case TNull: "null";
			case TNullable(element): 'Null<${displayWithin(element, visiting)}>';
			case TArray(element): 'Array<${displayWithin(element, visiting)}>';
			case TIterator(element): 'Iterator<${displayWithin(element, visiting)}>';
			case TMap(key, value): 'Map<${displayWithin(key, visiting)},${displayWithin(value, visiting)}>';
			case TKeyPath(root, value,
				writable): (writable ? "WritableKeyPath<" : "KeyPath<") + displayWithin(root, visiting) + ","
				+ displayWithin(value, visiting) + ">";
			case TFunction(arguments, result,
				flags): '(${[for (index in 0...arguments.length) flagMark(compiler.types.FunctionTypes.escapingOnFunctions(arguments, flags), index) + displayWithin(arguments[index], visiting)].join(",")})->${displayWithin(result, visiting)}';
			// A structure's name is a digest; a recursive one is shown by the typedef that declares it, since its fields contain it.
			case TAnonymous(name, _) if (isRecursiveAnonymousName(name)): recursiveAnonymousDeclaration(name);
			case TAnonymous(_, fields):
				if (visiting != null && visiting.indexOf(fields) >= 0) "{...}";
				else {
					var active = visiting == null ? [] : visiting;
					active.push(fields);
					var shown = "{"
						+ [for (field in fields)(field.optional ? "?" : "") + field.name + ":"
						+ displayWithin(field.type, active)].join(",")
						+ "}";
					active.pop();
					shown;
				}
			case TMonomorph(cell): cell.bound == null ? "Unknown" : displayWithin(cell.bound, visiting);
		};

	/** An argument's flags as they are written: `@:escaping` and `@:scoped` before `?`. */
	static function flagMark(flags:Array<Int>, index:Int):String
		return (compiler.syntax.ArgumentFlags.isEscaping(flags, index) ? "@:escaping " : "")
			+ (compiler.syntax.ArgumentFlags.isScoped(flags, index) ? "@:scoped " : "")
			+ (compiler.syntax.ArgumentFlags.isOptional(flags, index) ? "?" : "");

	static function displayApplied(name:String, arguments:Array<CompilerType>,
			visiting:Null<Array<Array<compiler.types.Type.AnonymousField>>>):String {
		var shown = StdlibNames.displayName(name);
		return arguments.length == 0
			? shown : '$shown<${[for (argument in arguments) displayWithin(argument, visiting)].join(",")}>';
	}

	public static function parsedFunction(fn:AstFunction, aliases:Array<AstTypeAlias>):String
		return parsedFunctionWithDefinitions(fn, [for (alias in aliases) alias.name => alias.type]);

	public static function parsedFunctionWithDefinitions(fn:AstFunction,
			definitions:Map<String, AstType>):String {
		var typeParameters = fn.typeParameters;
		// The argument names and `inline` are part of it too: a body is typed against its signature's arguments, and a build that
		// keeps the validated signature (`SemanticProgram.replaceBodies`) keeps their names and the flag.
		return fn.name
			+ (fn.isDynamic == true ? " dynamic" : "")
			+ (fn.isOverride == true ? " override" : "")
			+ (fn.isFinal == true ? " final" : "")
			+ (fn.isAbstract == true ? " abstract" : "")
			+ (fn.isInline == true ? " inline" : "")
			+ (isNoInline(fn) ? " noInline" : "")
			+ (fn.visibility == AstVisibility.Unwritten ? "" : " " + fn.visibility.modifier())
			+ ((typeParameters == null
			|| typeParameters.length == 0) ? ""
			: '<${[for (parameter in typeParameters) parameter + parsedConstraint(fn, parameter, definitions)].join(",")}>')
			+ "(" // Whether an argument may be omitted is part of the signature: callers are checked against the arity range.
			+ [for (argument in fn.arguments) parsedArgument(argument, definitions)].join(",") + ")->"
			+ parsedType(fn.result, definitions, null);
	}

	static function isNoInline(fn:AstFunction):Bool {
		var metadata = fn.metadata;
		if (metadata != null)
			for (entry in metadata)
				if (entry.name == "noInline")
					return true;
		return false;
	}

	/**
	 * An argument as callers see it: its type, whether it may be omitted, what it defaults to, and whether the function may
	 * keep it (`@:escaping`) or only borrows it (`@:scoped`). A caller that omits an argument is lowered with the default at the call site, so a changed default
	 * changes every such call although each still type-checks; the default's source text stands for its value.
	 */
	static function parsedArgument(argument:AstArgument, definitions:Map<String, AstType>):String {
		var type = (compiler.syntax.AstPredicates.isEscapingArgument(argument) ? "@:escaping " : "")
			+ (compiler.syntax.AstPredicates.isScopedArgument(argument) ? "@:scoped " : "") + argument.name
			+ ":"
			+ parsedType(argument.type, definitions, null);
		if (argument.defaultValue == null)
			return (argument.optional ? "?" : "") + type;
		var span = argument.span;
		return "?" + type + "=" + span.file.slice(span.start, span.end);
	}

	static function parsedConstraint(fn:AstFunction, parameter:String, definitions:Map<String, AstType>):String {
		var constraints = fn.typeConstraints;
		if (constraints != null)
			for (constraint in constraints)
				if (constraint.parameter == parameter)
					return ":" + parsedType(constraint.type, definitions, null);
		return "";
	}

	public static function parsed(type:AstType, aliases:Array<AstTypeAlias>):String
		return parsedType(type, [for (alias in aliases) alias.name => alias.type], null);

	public static function parsedWithDefinitions(type:AstType, definitions:Map<String, AstType>):String
		return parsedType(type, definitions, null);

	public static function parsedParameters(parameters:Array<String>,
			constraints:Null<Array<compiler.syntax.Ast.AstTypeConstraint>>,
			aliases:Array<AstTypeAlias>):String {
		var definitions:Map<String, AstType> = [for (alias in aliases) alias.name => alias.type];
		return [
			for (parameter in parameters)
				parameter + parsedParameterConstraint(parameter, constraints, definitions)
		].join(",");
	}

	static function parsedParameterConstraint(parameter:String,
			constraints:Null<Array<compiler.syntax.Ast.AstTypeConstraint>>,
			definitions:Map<String, AstType>):String {
		if (constraints == null)
			return "";
		var bounds = [
			for (constraint in constraints)
				if (constraint.parameter == parameter) parsedType(constraint.type, definitions, null)
		];
		return bounds.length == 0 ? "" : bounds.length == 1 ? ":" + bounds[0] : ":(" + bounds.join(",") + ")";
	}

	static function parsedType(type:AstType, aliases:Map<String, AstType>, resolving:Null<Map<String, Bool>>):String
		return switch type {
			case ErrorType(_): "_";
			case IntType: "Int";
			case BoolType: "Bool";
			case FloatType: "Float";
			case StringType: "String";
			case VoidType: "Void";
			case InferredType: "_";
			case NativeAbstractType(declaration, tag): '$declaration<"$tag">';
			case NamedType(name):
				var alias = aliases.get(name);
				if (alias == null || (resolving != null && resolving.exists(name))) name;
				else {
					// Made for the first alias followed: most types name none.
					var active:Map<String, Bool> = resolving ?? new Map<String, Bool>();
					active.set(name, true);
					var result = parsedType(alias, aliases, active);
					active.remove(name);
					result;
				}
			case AppliedType(name,
				arguments): '$name<${[for (argument in arguments) parsedType(argument, aliases, resolving)].join(",")}>';
			case ArrayType(element): 'Array<${parsedType(element, aliases, resolving)}>';
			case MapType(key,
				value): 'Map<${parsedType(key, aliases, resolving)},${parsedType(value, aliases, resolving)}>';
			case NullableType(element): 'Null<${parsedType(element, aliases, resolving)}>';
			case FunctionType(arguments, result, flags):
				'(${[for (index in 0...arguments.length) flagMark(flags, index) + parsedType(arguments[index], aliases, resolving)].join(",")})->${parsedType(result, aliases, resolving)}';
			case AnonymousType(fields):
				var ordered = fields.copy();
				ordered.sort((left, right) -> std.Comparison.compare(left.name, right.name));
				'{${[for (field in ordered) (field.optional ? "?" : "") + field.name + ":" + parsedType(field.type, aliases, resolving)].join(",")}}';
		};
}
