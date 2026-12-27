package compiler.types;

import compiler.syntax.ArgumentFlags;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.syntax.Ast.AstVisibility;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;

/** Why a value's field does not stand for a structure's field (`StructureRelations.fieldVerdict`). */
enum abstract StructureFieldVerdict(Int) {
	var Converts;

	/** The structure wants a required field the value does not have. */
	var Missing;

	/** A writable structure field from a field that cannot be written, or an accessor property: Haxe's "Inconsistent access". */
	var InconsistentAccess;

	/** A final field from one that is not final, or the reverse: Haxe's "Cannot unify final and non-final fields". */
	var FinalInvariance;

	/** A writable structure field from a method: Haxe's "Field f is method but should be var". */
	var MethodForVar;

	/** A class's field that is not public. */
	var NotPublic;

	/** The field types do not convert: the same for a writable field, covariant for a read-only or final one. */
	var FieldType;
}

/** A member of a class or interface as a structure's field, or why it cannot be one (`StructureRelations.memberOf`). */
typedef StructureMember = {
	final field:Null<AnonymousField>;
	final problem:StructureFieldVerdict;
}

/** The first field of a structure a value does not stand for: its own field, if any, and why. */
typedef StructureMismatch = {
	final field:AnonymousField;
	final own:Null<AnonymousField>;
	final verdict:StructureFieldVerdict;
}

/** A structure's comparison in progress, to stop at a structure that contains itself. */
class StructureConversion {
	public final actual:CompilerType;
	public final expected:Array<AnonymousField>;

	public function new(actual:CompilerType, expected:Array<AnonymousField>) {
		this.actual = actual;
		this.expected = expected;
	}
}

/**
 * Whether a value stands for a structure (STRUCTURE_VALUES.md, "Relations"): a structure with the fields it wants, or a class or
 * interface instance through its public members, inherited ones included. The value is not converted: it is viewed, so identity
 * and writes are the object's.
 *
 * Per field, as Haxe 4.3.7 unifies them: a final field stands only for a final one, any other only for one that is not final;
 * a writable (`var`) field wants a writable one of the same type (`Null<T>` and `T` alike, `Dynamic` and any) or, as in an `Array` parameter, a
 * structure that stands for its structure (`TypeRelations.withVariance`); a read-only one (`(default, null)`, `(default, never)`,
 * `function`) and a final one take any type that converts to theirs. A method stands for a read-only field, never for a writable
 * one; a `dynamic` method is a writable field of its function type. Optional and required stand for each other, but only an
 * object literal's open structure may lack an optional field (it gains it): a declared structure or a class may not.
 */
class StructureRelations {
	final declarations:DeclarationIndex;
	final relations:TypeRelations;

	/** The comparisons in progress (one relation per typing thread, so no other thread sees it). */
	final converting:Array<StructureConversion> = [];

	public function new(declarations:DeclarationIndex, relations:TypeRelations) {
		this.declarations = declarations;
		this.relations = relations;
	}

	/** Whether `actual` (a structure, or a class or interface instance) stands for the structure `expected`. */
	public function converts(actual:CompilerType, expected:CompilerType):Bool {
		var expectedFields = switch expected {
			case TAnonymous(_, fields): fields;
			default: return false;
		};
		if (!viewable(actual))
			return false;
		for (entry in converting)
			if (entry.expected == expectedFields && sameSource(entry.actual, actual))
				return true;
		converting.push(new StructureConversion(actual, expectedFields));
		var result = try {
			firstMismatch(actual, expectedFields) == null;
		} catch (error:haxe.Exception) {
			converting.pop();
			throw error;
		}
		converting.pop();
		return result;
	}

	/**
	 * Whether the structure `actual` is the structure `expected` where a type parameter or a writable field's type wants the same
	 * type, as Haxe's `type_eq` makes them: the same fields, optional alike, of the same types, where a writable field may stand for
	 * one that is not (its `unify_kind`, which `type_eq` checks instead of the final flag). So an `Array<{var a:Int}>` is an
	 * `Array<{final a:Int}>`, as a literal pushed into an array returned as an array of a typedef with final fields needs; the two
	 * structures share their record, whose name does not depend on which fields are final.
	 */
	public static function sameFields(actual:CompilerType, expected:CompilerType):Bool
		return switch [actual, expected] {
			case [TAnonymous(_, actualFields), TAnonymous(_, expectedFields)]:
				if (actualFields.length != expectedFields.length)
					return false;
				for (field in expectedFields) {
					var own = fieldNamed(actualFields, field.name);
					if (own == null || own.optional != field.optional || (own.isFinal && !field.isFinal)
						|| !unifiesAccess(readAccessOf(own), readAccessOf(field), true)
						|| (!isFinalField(field) && !unifiesAccess(writeAccessOf(own), writeAccessOf(field), false))
						|| !TypeRelations.equals(own.type, field.type))
						return false;
				}
				true;
			default: false;
		};

	/** Why `actual` does not stand for the structure `expected`, in Haxe's words, or null where it does or is no such pair. */
	public function explain(actual:CompilerType, expected:CompilerType):Null<String> {
		var expectedFields = switch expected {
			case TAnonymous(_, fields): fields;
			default: return null;
		};
		if (!viewable(actual))
			return null;
		var mismatch = firstMismatch(actual, expectedFields);
		if (mismatch == null)
			return null;
		var name = mismatch.field.name, shown = compiler.semantic.SemanticSignature.display(actual);
		return switch mismatch.verdict {
			case Missing: '$shown has no field $name';
			case InconsistentAccess: 'inconsistent access for field $name';
			case FinalInvariance: 'field $name: cannot unify final and non-final fields';
			case MethodForVar: 'field $name is a method but should be var';
			case NotPublic: 'field $name of $shown is not public';
			case FieldType:
				var own = mismatch.own;
				'field $name: ${own == null ? "?" : compiler.semantic.SemanticSignature.display(own.type)} should be ${compiler.semantic.SemanticSignature.display(mismatch.field.type)}';
			case Converts: null;
		};
	}

	/** The field `name` of `type` (a structure, or a class or interface instance) as a structure's field, or null. */
	public function fieldOf(type:CompilerType, name:String):Null<AnonymousField>
		return switch type {
			case TAnonymous(_, fields): fieldNamed(fields, name);
			case TInstance(_, _, _) if (viewable(type)): memberOf(type, name).field;
			default: null;
		};

	function firstMismatch(actual:CompilerType, expectedFields:Array<AnonymousField>):Null<StructureMismatch> {
		for (field in expectedFields) {
			var own:Null<AnonymousField> = null, verdict = Converts;
			switch actual {
				case TAnonymous(name, actualFields):
					own = fieldNamed(actualFields, field.name);
					// Only an object literal's structure, still open, lacks an optional field it meets: it gains it (`MonomorphFrames.gain`).
					if (own != null || !field.optional || !Monomorphs.isOpenStructureName(name))
						verdict = fieldVerdict(own, field);
				default:
					var member = memberOf(actual, field.name);
					own = member.field;
					verdict = member.problem != Converts ? member.problem : fieldVerdict(own, field);
			}
			if (verdict != Converts)
				return {field: field, own: own, verdict: verdict};
		}
		return null;
	}

	/** Whether `own`, the value's field (null where it has none), stands for the structure's field `field`. */
	function fieldVerdict(own:Null<AnonymousField>, field:AnonymousField):StructureFieldVerdict {
		if (own == null)
			return Missing;
		if (isFinalField(own) != isFinalField(field))
			return FinalInvariance;
		var ownMethod = isMethodField(own), fieldMethod = isMethodField(field);
		if (ownMethod) {
			if (fieldMethod || (readAccessOf(field) == DefaultAccess && !canWrite(field)))
				return relations.convertsInFunction(own.type, field.type) ? Converts : FieldType;
			return MethodForVar;
		}
		if (fieldMethod) {
			if (readAccessOf(own) != DefaultAccess)
				return InconsistentAccess;
			return relations.convertsInFunction(own.type, field.type) ? Converts : FieldType;
		}
		if (!isFinalField(field)) {
			if (!unifiesAccess(readAccessOf(own), readAccessOf(field), true)
				|| !unifiesAccess(writeAccessOf(own), writeAccessOf(field), false))
				return InconsistentAccess;
		}
		var readable = canRead(field), writable = canWrite(field);
		if (readable && writable) {
			// `Dynamic` is the same as any type there, as Haxe's `EqBothDynamic` makes it.
			var ownType = nonNullable(own.type), fieldType = nonNullable(field.type);
			return (ownType.match(TDynamic) || fieldType.match(TDynamic)
				|| relations.withVariance(ownType, fieldType)) ? Converts : FieldType;
		}
		if (readable)
			return relations.convertsInFunction(own.type, field.type) ? Converts : FieldType;
		return relations.convertsInFunction(field.type, own.type) ? Converts : FieldType;
	}

	/** A class's or interface's member named `name`, as a structure's field, or why it is none. */
	function memberOf(type:CompilerType, name:String):StructureMember {
		var visited = 0;
		var current:Null<CompilerType> = type;
		while (current != null && visited++ < 64) {
			var type:CompilerType = current;
			switch type {
				case TInstance(NominalKind.Class, id, _):
					var declaration = declarations.classes.getById(id.symbol);
					if (declaration == null)
						break;
					var substitutions = declarations.inheritance.substitutions(type);
					for (field in declaration.fields)
						if (field.name == name && !field.isStatic)
							return classField(declaration, field, substitutions);
					for (method in declaration.methods)
						if (method.name == name && !method.isStatic)
							return classMethod(declaration, method, substitutions);
					var base = declaration.base;
					current = base == null ? null : declarations.resolve(base, declaration.span, substitutions);
				case TInstance(NominalKind.Interface, id, _):
					var declaration = declarations.interfaces.getById(id.symbol);
					if (declaration == null)
						break;
					var substitutions = declarations.inheritance.substitutions(type);
					for (field in declaration.fields)
						if (field.name == name && !field.isStatic)
							return interfaceField(declaration, field, substitutions);
					for (method in declaration.methods)
						if (method.name == name && !method.isStatic)
							return viewed(methodField(method, substitutions, method.isDynamic == true));
					for (base in declaration.bases) {
						var found = memberOf(declarations.resolve(base, declaration.span, substitutions), name);
						if (found.problem != Missing)
							return found;
					}
					current = null;
				default:
					current = null;
			}
		}
		return {field: null, problem: Missing};
	}

	function classField(declaration:AstClass, field:AstField,
			substitutions:Map<String, CompilerType>):StructureMember {
		if (!isPublic(declaration, field.visibility))
			return {field: null, problem: NotPublic};
		return variableField(declaration.name, field, substitutions);
	}

	function interfaceField(declaration:AstInterface, field:AstField,
			substitutions:Map<String, CompilerType>):StructureMember
		return variableField(declaration.name, field, substitutions);

	/** A variable or property as a structure field, preserving its read and write access modes. */
	function variableField(owner:String, field:AstField,
			substitutions:Map<String, CompilerType>):StructureMember {
		var read = field.readAccess ?? DefaultAccess,
			write = field.isFinal ? NeverAccess : (field.writeAccess ?? DefaultAccess),
			notWritable = field.isFinal || write == NullAccess || write == NeverAccess;
		var type = declarations.types.fieldType(owner, field, substitutions);
		return {
			field: {
				name: field.name,
				type: type,
				optional: false,
				isFinal: notWritable,
				readOnly: notWritable && !field.isFinal ? true : null,
				readAccess: read == DefaultAccess ? null : read,
				writeAccess: field.isFinal || write == DefaultAccess ? null : write
			},
			problem: Converts
		};
	}

	function classMethod(declaration:AstClass, method:AstFunction,
			substitutions:Map<String, CompilerType>):StructureMember {
		if (!isPublic(declaration, methodVisibility(declaration, method)))
			return {field: null, problem: NotPublic};
		if (method.typeParameters != null && method.typeParameters.length > 0)
			return {field: null, problem: InconsistentAccess};
		return viewed(methodField(method, substitutions, method.isDynamic == true));
	}

	static function viewed(field:AnonymousField):StructureMember
		return {field: field, problem: Converts};

	/** A method as a structure field: read-only, of its function type; a `dynamic` one is a writable field of it. */
	function methodField(method:AstFunction, substitutions:Map<String, CompilerType>, rebindable:Bool):AnonymousField
		return {
			name: method.name,
			type: TFunction(declarations.types.argumentTypes(method, substitutions),
				declarations.types.resultType(method, substitutions), ArgumentFlags.ofArguments(method.arguments)),
			optional: false,
			isFinal: !rebindable,
			readOnly: rebindable ? null : true
		};

	/**
	 * A method's visibility: as written, or, for an override written without a modifier, the visibility of the method it overrides,
	 * as in Haxe (`MemberAccess.overriddenVisibility`).
	 */
	function methodVisibility(declaration:AstClass, method:AstFunction):AstVisibility {
		if (method.visibility != AstVisibility.Unwritten || method.isOverride != true)
			return method.visibility;
		var current = declaration, steps = 0;
		while (steps++ < 64) {
			var baseType = current.base;
			if (baseType == null)
				break;
			var base = switch declarations.resolve(baseType, current.span) {
				case TInstance(NominalKind.Class, id, _): declarations.classes.getById(id.symbol);
				default: null;
			};
			if (base == null)
				break;
			for (inherited in base.methods)
				if (inherited.name == method.name && !inherited.isStatic
					&& (inherited.visibility != AstVisibility.Unwritten || inherited.isOverride != true))
					return inherited.visibility;
			current = base;
		}
		return AstVisibility.Unwritten;
	}

	/** Haxe's rule: as written, or with no modifier, public in an extern class or one with `@:publicFields`. */
	static function isPublic(declaration:AstClass, visibility:AstVisibility):Bool {
		if (visibility != AstVisibility.Unwritten)
			return visibility == AstVisibility.Public;
		if (declaration.isExtern == true)
			return true;
		for (entry in declaration.metadata)
			if (entry.name == "publicFields")
				return true;
		return false;
	}

	/** Whether a value of `type` may be viewed as a structure: a structure, or an instance of a class (not a struct) or interface. */
	function viewable(type:CompilerType):Bool
		return switch type {
			case TAnonymous(_, _): true;
			case TInstance(NominalKind.Interface, _, _): true;
			case TInstance(NominalKind.Class, id, _):
				var declaration = declarations.classes.headerById(id.symbol);
				declaration != null && declaration.isStruct != true && declaration.isExtern != true;
			default: false;
		};

	static function sameSource(left:CompilerType, right:CompilerType):Bool
		return switch [left, right] {
			case [TAnonymous(_, leftFields), TAnonymous(_, rightFields)]: leftFields == rightFields;
			case [TAnonymous(_, _), _] | [_, TAnonymous(_, _)]: false;
			default: TypeRelations.equals(left, right);
		};

	/** Haxe's final flag: `final`, not a read-only property or method. */
	static inline function isFinalField(field:AnonymousField):Bool
		return field.isFinal && field.readOnly != true;

	/** A `function` field or a class/interface method (as opposed to a property with explicit accessors). */
	static function isMethodField(field:AnonymousField):Bool
		return field.isFinal && field.readOnly == true && field.readAccess == null && field.writeAccess == null
			&& field.type.match(TFunction(_, _, _));

	static inline function readAccessOf(field:AnonymousField):AstFieldAccess
		return field.readAccess ?? DefaultAccess;

	static inline function writeAccessOf(field:AnonymousField):AstFieldAccess {
		if (field.writeAccess != null)
			return field.writeAccess;
		return field.isFinal ? NeverAccess : DefaultAccess;
	}

	static inline function canRead(field:AnonymousField):Bool
		return switch readAccessOf(field) {
			case NullAccess, NeverAccess: false;
			default: true;
		};

	static inline function canWrite(field:AnonymousField):Bool
		return !field.isFinal && switch writeAccessOf(field) {
			case NullAccess, NeverAccess: false;
			default: true;
		};

	/** Haxe's `unify_access`: `null` or `never` on the target accepts anything; otherwise the access modes must match (`dynamic` matches `get`/`set`). */
	static function unifiesAccess(have:AstFieldAccess, want:AstFieldAccess, read:Bool):Bool {
		if (want == NullAccess || want == NeverAccess)
			return true;
		if (have == want)
			return true;
		return read
			? ((have == GetAccess || have == DynamicAccess) && (want == GetAccess || want == DynamicAccess))
			: ((have == SetAccess || have == DynamicAccess) && (want == SetAccess || want == DynamicAccess));
	}

	static function nonNullable(type:CompilerType):CompilerType
		return switch type {
			case TNullable(element): element;
			default: type;
		};

	static function fieldNamed(fields:Array<AnonymousField>, name:String):Null<AnonymousField> {
		for (field in fields)
			if (field.name == name)
				return field;
		return null;
	}
}
