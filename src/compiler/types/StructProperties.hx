package compiler.types;

import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstType;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;

/** Inferred representation facts and the first field path that violates each one. */
typedef StructPropertyFacts = {
	final flat:Bool;
	final portable:Bool;

	/** Whether it is flat and has the layout native code is given (`ProgramNativeLayouts`): no generic struct is in it. */
	final native:Bool;
	final flatPath:Null<String>;
	final portablePath:Null<String>;
}

/** Compiler-owned representation constraints shared by typing and generic checks. */
class StructProperties {
	public static inline final FLAT_TYPE_NAME = "$haxeon.Flat";
	public static inline final PORTABLE_TYPE_NAME = "$haxeon.Portable";

	public static function sourceConstraintName(name:String):Null<String>
		return switch name {
			case "Flat": FLAT_TYPE_NAME;
			case "Portable": PORTABLE_TYPE_NAME;
			default: null;
		};

	public static function isConstraintName(name:String):Bool
		return name == FLAT_TYPE_NAME || name == PORTABLE_TYPE_NAME;

	public static function isConstraintSyntax(type:AstType):Bool
		return switch type {
			case NamedType(name) | AppliedType(name, _): sourceConstraintName(name) != null;
			case _: false;
		};

	public static function isConstraintType(type:CompilerType):Bool
		return switch type {
			case TInstance(NominalKind.Interface, name, _): isConstraintName(name.name);
			default: false;
		};

	public static function evaluate(declarations:DeclarationIndex, type:CompilerType):StructPropertyFacts
		return evaluateAt(declarations, type, "", []);

	public static function satisfies(declarations:DeclarationIndex, type:CompilerType, constraintName:String):Bool {
		var facts = evaluate(declarations, type);
		return constraintName == FLAT_TYPE_NAME ? facts.flat : constraintName == PORTABLE_TYPE_NAME && facts.portable;
	}

	public static function failurePath(declarations:DeclarationIndex, type:CompilerType,
			constraintName:String):Null<String> {
		var facts = evaluate(declarations, type);
		return constraintName == FLAT_TYPE_NAME ? facts.flatPath : facts.portablePath;
	}

	/** Reference-free enum tags have a fixed portable four-byte native representation. */
	public static function isTagEnum(declarations:DeclarationIndex, type:CompilerType):Bool {
		return switch type {
			case TInstance(NominalKind.Enum, name, _):
				var declaration = declarations.enums.getById(name.symbol);
				declaration != null && !declaration.cases.any(constructor -> constructor.params.length != 0);
			case TNullable(inner): isTagEnum(declarations, inner);
			default: false;
		};
	}

	static function evaluateAt(declarations:DeclarationIndex, type:CompilerType, path:String,
			visiting:Array<String>):StructPropertyFacts
		return switch type {
			case TInstance(NominalKind.Enum, _, _) | TNullable(_) if (isTagEnum(declarations, type)):
				{flat: true, portable: true, native: true, flatPath: null, portablePath: null};
			case TNullable(inner):
				var facts = evaluateAt(declarations, inner, path, visiting);
				if (!facts.flat)
					{
						flat: false,
						portable: false,
						native: false,
						flatPath: facts.flatPath == null ? path : facts.flatPath,
						portablePath: facts.portablePath == null ? path : facts.portablePath
					}
				else {
					flat: true,
					portable: facts.portable,
					native: false,
					flatPath: null,
					portablePath: facts.portable ? null : (facts.portablePath == null ? path : facts.portablePath)
				};
			case TInt | TInt64 | TBool | TFloat | TQuantity(_):
				{
					flat: true,
					portable: true,
					native: true,
					flatPath: null,
					portablePath: null
				};
			case TAbstract(name, _, _) if (isRawPointer(name.name)):
				{
					flat: true,
					portable: false,
					native: true,
					flatPath: null,
					portablePath: path
				};
			case TAbstract(_, _, representation):
				evaluateAt(declarations, representation, path, visiting);
			case TInstance(NominalKind.Class, name, arguments):
				var declaration = declarations.classes.getById(name.symbol);
				if (declaration == null || !isValueDeclaration(declaration)) invalid(path)
				else evaluateDeclaration(declarations, declaration, arguments, path, visiting);
			case TNativeScalar(name):
				var portable = !isTargetDependentScalarName(name);
				{
					flat: true,
					portable: portable,
					native: true,
					flatPath: null,
					portablePath: portable ? null : path
				};
			// A type parameter is what its bound says of every argument it takes.
			case TTypeParameter(_, _):
				var portable = declarations.typeParameterSatisfies(type, constraint(PORTABLE_TYPE_NAME)),
					flat = portable || declarations.typeParameterSatisfies(type, constraint(FLAT_TYPE_NAME));
				{
					flat: flat,
					portable: portable,
					native: false,
					flatPath: flat ? null : path,
					portablePath: portable ? null : path
				};
			case _:
				invalid(path);
		};

	static inline function constraint(name:String):CompilerType
		return TInstance(NominalKind.Interface, DeclarationId.of(name), []);

	/** How many structs may hold each other: a generic one that holds ever larger instances of others has no layout. */
	static inline final MAX_DEPTH = 64;

	static function evaluateDeclaration(declarations:DeclarationIndex, declaration:AstClass,
			arguments:Array<CompilerType>, path:String, visiting:Array<String>):StructPropertyFacts {
		// A generic struct may hold another instance of itself (`Pair<Pair<Int, Int>, Int>`), which is no cycle.
		var key = arguments.length == 0 ? declaration.name
			: compiler.semantic.SemanticSignature.type(TInstance(NominalKind.Class, DeclarationId.of(declaration.name),
			arguments));
		if (visiting.indexOf(key) >= 0 || visiting.length >= MAX_DEPTH)
			return invalid(path.isEmpty() ? declaration.name : path);
		var nextPath = path.isEmpty() ? declaration.name : path,
			flat = true,
			portable = true,
			native = declaration.typeParameters.length == 0,
			flatPath:Null<String> = null,
			portablePath:Null<String> = null,
			nextVisiting = visiting.concat([key]),
			// The declaration itself is told of its own type parameters, by their bounds.
			own:Map<String, CompilerType> = [
				for (index => parameter in declaration.typeParameters)
					parameter => arguments.length == declaration.typeParameters.length
					? arguments[index] : TTypeParameter(DeclarationId.of(declaration.name), parameter)
			];
		for (field in declaration.fields)
			if (!field.isStatic && hasStorage(field)) {
				var fieldPath = nextPath.isEmpty() ? field.name : nextPath + "." + field.name,
					fieldType = declarations.types.fieldType(declaration.name, field, own),
					facts = evaluateAt(declarations, fieldType, fieldPath, nextVisiting);
				if (!facts.native)
					native = false;
				if (!facts.flat) {
					flat = false;
					if (flatPath == null)
						flatPath = facts.flatPath == null ? fieldPath : facts.flatPath;
				}
				if (!facts.portable) {
					portable = false;
					if (portablePath == null)
						portablePath = facts.portablePath == null ? fieldPath : facts.portablePath;
				}
			}
		return {
			flat: flat,
			portable: portable && flat,
			native: native && flat,
			flatPath: flatPath,
			portablePath: portable ? null : portablePath == null ? flatPath : portablePath
		};
	}

	static function invalid(path:String):StructPropertyFacts
		return {
			flat: false,
			portable: false,
			native: false,
			flatPath: path,
			portablePath: path
		};

	static inline function isValueDeclaration(declaration:AstClass):Bool
		return declaration.isStruct == true;

	/** Whether `field` holds a value: a property that only calls its accessors does not, unless it is `@:isVar`. */
	public static function hasStorage(field:AstField):Bool
		return storesValue(field.readAccess, field.writeAccess, field.metadata);

	/** Whether a field of these accesses and `metadata` holds a value (`hasStorage`). */
	public static function storesValue(readAccess:Null<AstFieldAccess>, writeAccess:Null<AstFieldAccess>,
			metadata:Array<AstMetadata>):Bool {
		if (hasDirectAccess(readAccess) || hasDirectAccess(writeAccess))
			return true;
		for (entry in metadata)
			if (entry.name == "isVar")
				return true;
		return false;
	}

	static function hasDirectAccess(access:Null<AstFieldAccess>):Bool
		return switch access {
			case GetAccess, SetAccess, NeverAccess: false;
			default: true;
		};

	/** Whether `type` is a `RawPtr`, which is flat as the address it is, whatever it points to. */
	public static function isRawPointerType(type:CompilerType):Bool
		return switch type {
			case TAbstract(name, _, _): isRawPointer(name.name);
			default: false;
		};

	static function isRawPointer(name:String):Bool
		return name == "RawPtr" || name.endsWith(".RawPtr");

	static function isTargetDependentScalarName(name:String):Bool
		return switch name {
			case "c_long" | "c_ulong" | "c_size" | "c_wchar": true;
			case _: false;
		};
}
