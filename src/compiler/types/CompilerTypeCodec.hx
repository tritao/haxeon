package compiler.types;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.syntax.Ast.AstFieldAccess;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;

/**
 * Writes `CompilerType`s to a query store by their structure (ADR 0025, F3), so that a type written by one process means the same
 * in another. A declaration is written by its name; an anonymous type by its fields, once per segment, then by its number in the
 * segment, as a typedef's fields can name the typedef itself; a bound monomorph as what it is bound to. An unbound monomorph has
 * no meaning outside the typing that made it, and writing one is an error. One writer serves one segment.
 */
class CompilerTypeWriter {
	final output:QueryStoreWriter;

	/** By the field list of each anonymous type written, its number in the segment. */
	final anonymous = new runtime.ObjectMap<Array<AnonymousField>, Int>();

	var anonymousCount = 0;

	public function new(output:QueryStoreWriter)
		this.output = output;

	public function type(value:CompilerType):Void
		switch value {
			case TInt:
				output.scalar(CompilerTypeTag.INT);
			case TInt64:
				output.scalar(CompilerTypeTag.INT64);
			case TBool:
				output.scalar(CompilerTypeTag.BOOL);
			case TFloat:
				output.scalar(CompilerTypeTag.FLOAT);
			case TString:
				output.scalar(CompilerTypeTag.STRING);
			case TBytes:
				output.scalar(CompilerTypeTag.BYTES);
			case THlBytes:
				output.scalar(CompilerTypeTag.HL_BYTES);
			case TDynamic:
				output.scalar(CompilerTypeTag.DYNAMIC);
			case TNativeAbstract(name):
				output.scalar(CompilerTypeTag.NATIVE_ABSTRACT);
				output.text(name);
			case TNativeScalar(abiName):
				output.scalar(CompilerTypeTag.NATIVE_SCALAR);
				output.text(abiName);
			case TNever:
				output.scalar(CompilerTypeTag.NEVER);
			case TRange:
				output.scalar(CompilerTypeTag.RANGE);
			case TVoid:
				output.scalar(CompilerTypeTag.VOID);
			case TTypeParameter(owner, name):
				output.scalar(CompilerTypeTag.TYPE_PARAMETER);
				declaration(owner);
				output.text(name);
			case TAbstract(decl, arguments, representation):
				output.scalar(CompilerTypeTag.ABSTRACT);
				declaration(decl);
				types(arguments);
				type(representation);
			case TQuantity(dimensions):
				output.scalar(CompilerTypeTag.QUANTITY);
				output.count(dimensions.length);
				for (factor in dimensions) {
					declaration(factor.dimension);
					output.scalar(factor.exponent);
				}
			case TInstance(kind, decl, arguments):
				output.scalar(CompilerTypeTag.INSTANCE);
				output.text(cast kind);
				declaration(decl);
				types(arguments);
			case TNull:
				output.scalar(CompilerTypeTag.NULL);
			case TNullable(element):
				output.scalar(CompilerTypeTag.NULLABLE);
				type(element);
			case TArray(element):
				output.scalar(CompilerTypeTag.ARRAY);
				type(element);
			case TIterator(element):
				output.scalar(CompilerTypeTag.ITERATOR);
				type(element);
			case TMap(key, value):
				output.scalar(CompilerTypeTag.MAP);
				type(key);
				type(value);
			case TKeyPath(root, value, writable):
				output.scalar(CompilerTypeTag.KEY_PATH);
				type(root);
				type(value);
				output.flag(writable);
			case TFunction(arguments, result, flags):
				output.scalar(CompilerTypeTag.FUNCTION);
				types(arguments);
				type(result);
				output.count(flags.length);
				for (flag in flags)
					output.scalar(flag);
			case TAnonymous(name, fields):
				var number = anonymous.get(fields);
				if (number != null) {
					output.scalar(CompilerTypeTag.ANONYMOUS_AGAIN);
					output.count(number);
					output.text(name);
					return;
				}
				anonymous.set(fields, anonymousCount++);
				output.scalar(CompilerTypeTag.ANONYMOUS);
				output.text(name);
				output.count(fields.length);
				for (field in fields)
					anonymousField(field);
			case TMonomorph(cell):
				var bound = cell.bound;
				if (bound == null)
					throw new InternalError("an unbound type of " + cell.origin + " written to a query store");
				type(bound);
		}

	public function types(values:Array<CompilerType>):Void {
		output.count(values.length);
		for (value in values)
			type(value);
	}

	public function anonymousField(field:AnonymousField):Void {
		output.text(field.name);
		type(field.type);
		output.flag(field.optional);
		output.flag(field.isFinal);
		output.flag(field.readOnly == true);
		output.scalar(encodeAccess(field.readAccess));
		output.scalar(encodeAccess(field.writeAccess));
	}

	static function encodeAccess(access:Null<AstFieldAccess>):Int
		return access == null ? 0 : switch access {
			case DefaultAccess: 1;
			case NullAccess: 2;
			case NeverAccess: 3;
			case GetAccess: 4;
			case SetAccess: 5;
			case DynamicAccess: 6;
		};

	inline function declaration(id:DeclarationId):Void
		output.text(id.name);
}

/** Reads the types a `CompilerTypeWriter` wrote, in the order it wrote them. One reader serves one segment. */
class CompilerTypeReader {
	final input:QueryStoreReader;

	/** The field lists of the anonymous types read, by their numbers in the segment. */
	final anonymous:Array<Array<AnonymousField>> = [];

	public function new(input:QueryStoreReader)
		this.input = input;

	public function type():CompilerType {
		var tag = input.scalar();
		return switch tag {
			case CompilerTypeTag.INT: TInt;
			case CompilerTypeTag.INT64: TInt64;
			case CompilerTypeTag.BOOL: TBool;
			case CompilerTypeTag.FLOAT: TFloat;
			case CompilerTypeTag.STRING: TString;
			case CompilerTypeTag.BYTES: TBytes;
			case CompilerTypeTag.HL_BYTES: THlBytes;
			case CompilerTypeTag.DYNAMIC: TDynamic;
			case CompilerTypeTag.NATIVE_ABSTRACT: TNativeAbstract(SymbolTable.intern(input.text()).name());
			case CompilerTypeTag.NATIVE_SCALAR: CompilerTypes.nativeScalar(input.text());
			case CompilerTypeTag.NEVER: TNever;
			case CompilerTypeTag.RANGE: TRange;
			case CompilerTypeTag.VOID: TVoid;
			case CompilerTypeTag.TYPE_PARAMETER:
				var owner = declaration();
				CompilerTypes.typeParameter(owner, SymbolTable.intern(input.text()).name());
			case CompilerTypeTag.ABSTRACT:
				var decl = declaration(), arguments = types();
				CompilerTypes.abstractType(decl, arguments, type());
			case CompilerTypeTag.QUANTITY:
				var count = input.count();
				var dims:Array<compiler.types.Type.DimensionFactor> = [
					for (_ in 0...count)
						{dimension: declaration(), exponent: input.scalar()}
				];
				TQuantity(dims);
			case CompilerTypeTag.INSTANCE:
				var kind:NominalKind = cast input.text(), decl = declaration();
				CompilerTypes.instance(kind, decl, types());
			case CompilerTypeTag.NULL: TNull;
			case CompilerTypeTag.NULLABLE: CompilerTypes.nullable(type());
			case CompilerTypeTag.ARRAY: CompilerTypes.array(type());
			case CompilerTypeTag.ITERATOR: CompilerTypes.iterator(type());
			case CompilerTypeTag.MAP:
				var key = type();
				CompilerTypes.map(key, type());
			case CompilerTypeTag.KEY_PATH:
				var root = type(), value = type();
				TKeyPath(root, value, input.flag());
			case CompilerTypeTag.FUNCTION:
				var arguments = types(), result = type();
				var flagCount = input.count();
				var flags = flagCount == 0 ? CompilerTypes.EMPTY_FLAGS : [for (_ in 0...flagCount) input.scalar()];
				CompilerTypes.fn(arguments, result, flags);
			case CompilerTypeTag.ANONYMOUS:
				var name = SymbolTable.intern(input.text()).name(), fields:Array<AnonymousField> = [];
				// Numbered before its fields are read: a field's type can be this one.
				anonymous.push(fields);
				for (_ in 0...input.count())
					fields.push(anonymousField());
				TAnonymous(name, fields);
			case CompilerTypeTag.ANONYMOUS_AGAIN:
				var number = input.count();
				if (number >= anonymous.length)
					throw new InternalError("an anonymous type the query store had not read yet");
				TAnonymous(SymbolTable.intern(input.text()).name(), anonymous[number]);
			case _:
				throw new InternalError("invalid type tag " + tag + " in query store");
		};
	}

	public function types():Array<CompilerType> {
		var count = input.count();
		return count == 0 ? CompilerTypes.EMPTY_TYPES : [for (_ in 0...count) type()];
	}

	public function anonymousField():AnonymousField {
		var fieldName = SymbolTable.intern(input.text()).name(),
			fieldType = type(),
			optional = input.flag(),
			isFinal = input.flag(),
			readOnly = input.flag() ? true : null,
			readAccess = decodeAccess(input.scalar()),
			writeAccess = decodeAccess(input.scalar());
		return {
			name: fieldName,
			type: fieldType,
			optional: optional,
			isFinal: isFinal,
			readOnly: readOnly,
			readAccess: readAccess,
			writeAccess: writeAccess
		};
	}

	static function decodeAccess(code:Int):Null<AstFieldAccess>
		return switch code {
			case 0: null;
			case 1: DefaultAccess;
			case 2: NullAccess;
			case 3: NeverAccess;
			case 4: GetAccess;
			case 5: SetAccess;
			case 6: DynamicAccess;
			default: throw new InternalError("invalid field access tag " + code + " in query store");
		};

	inline function declaration():DeclarationId
		return DeclarationId.of(input.text());
}

/** The tags a `CompilerTypeWriter` writes before each type: one per kind of type, stable across processes. */
private class CompilerTypeTag {
	public static inline final INT = 0;
	public static inline final INT64 = 1;
	public static inline final BOOL = 2;
	public static inline final FLOAT = 3;
	public static inline final STRING = 4;
	public static inline final BYTES = 5;
	public static inline final HL_BYTES = 6;
	public static inline final DYNAMIC = 7;
	public static inline final NATIVE_ABSTRACT = 8;
	public static inline final NATIVE_SCALAR = 9;
	public static inline final NEVER = 10;
	public static inline final RANGE = 11;
	public static inline final VOID = 12;
	public static inline final TYPE_PARAMETER = 13;
	public static inline final ABSTRACT = 14;
	public static inline final INSTANCE = 15;
	public static inline final NULL = 16;
	public static inline final NULLABLE = 17;
	public static inline final ARRAY = 18;
	public static inline final ITERATOR = 19;
	public static inline final MAP = 20;
	public static inline final KEY_PATH = 21;
	public static inline final FUNCTION = 22;
	public static inline final ANONYMOUS = 23;
	public static inline final ANONYMOUS_AGAIN = 24;
	public static inline final QUANTITY = 25;
}
