package compiler.types;

import compiler.core.StdlibNames;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import std.thread.Mutex;

/**
 * Canonical constructors and lock-free interning for immutable ground `CompilerType` values.
 *
 * Hot ground types (`Null<Int>`, `Array<String>`, bare `TInstance`, `TTypeParameter`, etc.) are
 * constructed millions of times during type resolution, substitution, and call checking. Sharing
 * canonical instances cuts transient allocations and lets long-lived tables (`TypedBody.types`,
 * `DeclaredTypes`, `DeclarationIndex`) retain a single copy per type.
 *
 * Read hits are lock-free: the outer chunk tables have fixed length and chunks are never moved
 * once installed (the same publication scheme as `compiler.ir.IrSymbol`). The mutex is only
 * taken on the first miss for a `(DeclarationId, NominalKind)` or `(owner, name)` pair.
 */
@:threadSafe
class CompilerTypes {
	@:processWide("shared immutable empty type-argument list")
	public static final EMPTY_TYPES:Array<CompilerType> = [];

	@:processWide("shared immutable empty function-flag list")
	public static final EMPTY_FLAGS:Array<Int> = [];

	// Zero-lock singletons for the hottest nullable ground types.
	public static final NULLABLE_INT:CompilerType = TNullable(TInt);
	public static final NULLABLE_INT64:CompilerType = TNullable(TInt64);
	public static final NULLABLE_BOOL:CompilerType = TNullable(TBool);
	public static final NULLABLE_FLOAT:CompilerType = TNullable(TFloat);
	public static final NULLABLE_STRING:CompilerType = TNullable(TString);
	public static final NULLABLE_BYTES:CompilerType = TNullable(TBytes);
	public static final NULLABLE_HL_BYTES:CompilerType = TNullable(THlBytes);
	public static final NULLABLE_DYNAMIC:CompilerType = TNullable(TDynamic);

	// Zero-lock singletons for the hottest array ground types.
	public static final ARRAY_INT:CompilerType = TArray(TInt);
	public static final ARRAY_INT64:CompilerType = TArray(TInt64);
	public static final ARRAY_BOOL:CompilerType = TArray(TBool);
	public static final ARRAY_FLOAT:CompilerType = TArray(TFloat);
	public static final ARRAY_STRING:CompilerType = TArray(TString);
	public static final ARRAY_BYTES:CompilerType = TArray(TBytes);
	public static final ARRAY_HL_BYTES:CompilerType = TArray(THlBytes);
	public static final ARRAY_DYNAMIC:CompilerType = TArray(TDynamic);

	// Zero-lock singletons for the hottest nested array/nullable ground types.
	public static final NULLABLE_ARRAY_INT:CompilerType = TNullable(ARRAY_INT);
	public static final NULLABLE_ARRAY_STRING:CompilerType = TNullable(ARRAY_STRING);
	public static final NULLABLE_ARRAY_DYNAMIC:CompilerType = TNullable(ARRAY_DYNAMIC);
	public static final ARRAY_NULLABLE_INT:CompilerType = TArray(NULLABLE_INT);
	public static final ARRAY_NULLABLE_STRING:CompilerType = TArray(NULLABLE_STRING);
	public static final ARRAY_NULLABLE_DYNAMIC:CompilerType = TArray(NULLABLE_DYNAMIC);

	// Zero-lock singletons for the hottest iterator ground types.
	public static final ITERATOR_INT:CompilerType = TIterator(TInt);
	public static final ITERATOR_STRING:CompilerType = TIterator(TString);
	public static final ITERATOR_DYNAMIC:CompilerType = TIterator(TDynamic);

	// Zero-lock singletons for the hottest map ground types.
	public static final MAP_STRING_INT:CompilerType = TMap(TString, TInt);
	public static final MAP_STRING_STRING:CompilerType = TMap(TString, TString);
	public static final MAP_STRING_BOOL:CompilerType = TMap(TString, TBool);
	public static final MAP_STRING_DYNAMIC:CompilerType = TMap(TString, TDynamic);
	public static final MAP_INT_INT:CompilerType = TMap(TInt, TInt);
	public static final MAP_INT_STRING:CompilerType = TMap(TInt, TString);
	public static final MAP_INT_BOOL:CompilerType = TMap(TInt, TBool);
	public static final MAP_INT_DYNAMIC:CompilerType = TMap(TInt, TDynamic);

	// Zero-lock singletons for native scalar ABI types.
	public static final NATIVE_SCALAR_I8:CompilerType = TNativeScalar("i8");
	public static final NATIVE_SCALAR_U8:CompilerType = TNativeScalar("u8");
	public static final NATIVE_SCALAR_I16:CompilerType = TNativeScalar("i16");
	public static final NATIVE_SCALAR_U16:CompilerType = TNativeScalar("u16");
	public static final NATIVE_SCALAR_I32:CompilerType = TNativeScalar("i32");
	public static final NATIVE_SCALAR_U32:CompilerType = TNativeScalar("u32");
	public static final NATIVE_SCALAR_I64:CompilerType = TNativeScalar("i64");
	public static final NATIVE_SCALAR_U64:CompilerType = TNativeScalar("u64");
	public static final NATIVE_SCALAR_F32:CompilerType = TNativeScalar("f32");
	public static final NATIVE_SCALAR_F64:CompilerType = TNativeScalar("f64");

	// Zero-lock singletons for stdlib constraint interfaces and common function shapes.
	public static final REFERENCE_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.REFERENCE,
		EMPTY_TYPES);
	public static final FLAT_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.FLAT, EMPTY_TYPES);
	public static final PORTABLE_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.PORTABLE,
		EMPTY_TYPES);
	public static final EQUATABLE_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.EQUATABLE,
		EMPTY_TYPES);
	public static final HASHABLE_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.HASHABLE,
		EMPTY_TYPES);
	public static final COMPARABLE_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.COMPARABLE,
		EMPTY_TYPES);
	public static final NUMERIC_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.NUMERIC,
		EMPTY_TYPES);
	public static final SIGNED_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.SIGNED,
		EMPTY_TYPES);
	public static final INTEGER_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.INTEGER,
		EMPTY_TYPES);
	public static final FLOATING_INTERFACE:CompilerType = TInstance(NominalKind.Interface, DeclarationId.FLOATING,
		EMPTY_TYPES);
	public static final VOID_VOID_FUNCTION:CompilerType = TFunction(EMPTY_TYPES, TVoid, EMPTY_FLAGS);

	static inline final CHUNK_BITS = 8;
	static inline final CHUNK_SIZE = 1 << CHUNK_BITS;
	static inline final CHUNK_MASK = CHUNK_SIZE - 1;
	static inline final OUTER_CHUNKS = 1 << 8;

	@:processWide("guards cold misses when interning canonical ground types")
	static final lock = new Mutex();

	@:processWide("canonical bare TInstance(kind, decl, []) indexed by decl.index")
	static final bareChunks:Array<Null<Array<Null<CompilerType>>>> =
		{var slots: Array<Null<Array<Null<CompilerType>>>> = [];
	slots.resize(OUTER_CHUNKS);
	slots;
	};

	@:processWide("canonical TNullable(TInstance(kind, decl, [])) indexed by decl.index")
	static final nullableBareChunks:Array<Null<Array<Null<CompilerType>>>> =
		{var slots: Array<Null<Array<Null<CompilerType>>>> = [];
	slots.resize(OUTER_CHUNKS);
	slots;
	};

	@:processWide("canonical TArray(TInstance(kind, decl, [])) indexed by decl.index")
	static final arrayBareChunks:Array<Null<Array<Null<CompilerType>>>> =
		{var slots: Array<Null<Array<Null<CompilerType>>>> = [];
	slots.resize(OUTER_CHUNKS);
	slots;
	};

	@:processWide("canonical TTypeParameter(owner, name) lists indexed by owner.index")
	static final typeParamChunks:Array<Null<Array<Null<Array<CompilerType>>>>> =
		{var slots: Array<Null<Array<Null<Array<CompilerType>>>>> = [];
	slots.resize(OUTER_CHUNKS);
	slots;
	};

	@:processWide("canonical Class<bareInstance(Class, decl)> indexed by decl.index")
	static final classValueChunks:Array<Null<Array<Null<CompilerType>>>> =
		{var slots: Array<Null<Array<Null<CompilerType>>>> = [];
	slots.resize(OUTER_CHUNKS);
	slots;
	};

	@:processWide("canonical Enum<bareInstance(Enum, decl)> indexed by decl.index")
	static final enumValueChunks:Array<Null<Array<Null<CompilerType>>>> =
		{var slots: Array<Null<Array<Null<CompilerType>>>> = [];
	slots.resize(OUTER_CHUNKS);
	slots;
	};

	/** Dense 0..3 ordinal for `kind`. */
	public static inline function nominalOrdinal(kind:NominalKind):Int
		return switch kind {
			case NominalKind.Class: 0;
			case NominalKind.Interface: 1;
			case NominalKind.Enum: 2;
			case NominalKind.NativeValue: 3;
		};

	/** Canonical `TInstance(kind, declaration, EMPTY_TYPES)` for a zero-argument nominal type. */
	public static function bareInstance(kind:NominalKind, declaration:DeclarationId):CompilerType {
		var key = declaration.index;
		var chunkIndex = key >> CHUNK_BITS;
		if (chunkIndex >= bareChunks.length)
			return TInstance(kind, declaration, EMPTY_TYPES);
		var chunk = bareChunks[chunkIndex];
		var slot = key & CHUNK_MASK;
		if (chunk != null) {
			var existing = chunk[slot];
			if (existing != null)
				switch existing {
					case TInstance(existingKind, _, _) if (existingKind == kind):
						return existing;
					default:
						return TInstance(kind, declaration, EMPTY_TYPES);
				}
		}
		return internBareInstance(kind, declaration, chunkIndex, slot);
	}

	static function internBareInstance(kind:NominalKind, declaration:DeclarationId, chunkIndex:Int,
			slot:Int):CompilerType {
		lock.acquire();
		var chunk = bareChunks[chunkIndex];
		if (chunk == null) {
			var fresh:Array<Null<CompilerType>> = [];
			fresh.resize(CHUNK_SIZE);
			var created = TInstance(kind, declaration, EMPTY_TYPES);
			fresh[slot] = created;
			bareChunks[chunkIndex] = fresh;
			lock.release();
			return created;
		}
		var existing = chunk[slot];
		var result:CompilerType;
		if (existing == null) {
			result = TInstance(kind, declaration, EMPTY_TYPES);
			chunk[slot] = result;
		} else {
			result = switch existing {
				case TInstance(existingKind, _, _) if (existingKind == kind): existing;
				default: TInstance(kind, declaration, EMPTY_TYPES);
			};
		}
		lock.release();
		return result;
	}

	/** Canonical `TNullable(bareInstance(kind, declaration))`. */
	public static function nullableBareInstance(kind:NominalKind, declaration:DeclarationId):CompilerType {
		var key = declaration.index;
		var chunkIndex = key >> CHUNK_BITS;
		if (chunkIndex >= nullableBareChunks.length)
			return TNullable(bareInstance(kind, declaration));
		var chunk = nullableBareChunks[chunkIndex];
		var slot = key & CHUNK_MASK;
		if (chunk != null) {
			var existing = chunk[slot];
			if (existing != null)
				switch existing {
					case TNullable(TInstance(existingKind, _, _)) if (existingKind == kind):
						return existing;
					default:
						return TNullable(bareInstance(kind, declaration));
				}
		}
		return internNullableBareInstance(kind, declaration, chunkIndex, slot);
	}

	static function internNullableBareInstance(kind:NominalKind, declaration:DeclarationId, chunkIndex:Int,
			slot:Int):CompilerType {
		var inner = bareInstance(kind, declaration);
		lock.acquire();
		var chunk = nullableBareChunks[chunkIndex];
		if (chunk == null) {
			var fresh:Array<Null<CompilerType>> = [];
			fresh.resize(CHUNK_SIZE);
			var created = TNullable(inner);
			fresh[slot] = created;
			nullableBareChunks[chunkIndex] = fresh;
			lock.release();
			return created;
		}
		var existing = chunk[slot];
		var result:CompilerType;
		if (existing == null) {
			result = TNullable(inner);
			chunk[slot] = result;
		} else {
			result = switch existing {
				case TNullable(TInstance(existingKind, _, _)) if (existingKind == kind): existing;
				default: TNullable(inner);
			};
		}
		lock.release();
		return result;
	}

	/** Canonical `TArray(bareInstance(kind, declaration))`. */
	public static function arrayBareInstance(kind:NominalKind, declaration:DeclarationId):CompilerType {
		var key = declaration.index;
		var chunkIndex = key >> CHUNK_BITS;
		if (chunkIndex >= arrayBareChunks.length)
			return TArray(bareInstance(kind, declaration));
		var chunk = arrayBareChunks[chunkIndex];
		var slot = key & CHUNK_MASK;
		if (chunk != null) {
			var existing = chunk[slot];
			if (existing != null)
				switch existing {
					case TArray(TInstance(existingKind, _, _)) if (existingKind == kind):
						return existing;
					default:
						return TArray(bareInstance(kind, declaration));
				}
		}
		return internArrayBareInstance(kind, declaration, chunkIndex, slot);
	}

	static function internArrayBareInstance(kind:NominalKind, declaration:DeclarationId, chunkIndex:Int,
			slot:Int):CompilerType {
		var inner = bareInstance(kind, declaration);
		lock.acquire();
		var chunk = arrayBareChunks[chunkIndex];
		if (chunk == null) {
			var fresh:Array<Null<CompilerType>> = [];
			fresh.resize(CHUNK_SIZE);
			var created = TArray(inner);
			fresh[slot] = created;
			arrayBareChunks[chunkIndex] = fresh;
			lock.release();
			return created;
		}
		var existing = chunk[slot];
		var result:CompilerType;
		if (existing == null) {
			result = TArray(inner);
			chunk[slot] = result;
		} else {
			result = switch existing {
				case TArray(TInstance(existingKind, _, _)) if (existingKind == kind): existing;
				default: TArray(inner);
			};
		}
		lock.release();
		return result;
	}

	/** Canonical `TInstance`: interns zero-argument nominals and passes generic ones through. */
	public static inline function instance(kind:NominalKind, declaration:DeclarationId,
			arguments:Array<CompilerType>):CompilerType
		return arguments.length == 0 ? bareInstance(kind, declaration) : TInstance(kind, declaration, arguments);

	/** Canonical `TNullable`: idempotent (`Null<Null<T>> == Null<T>`) and shares ground singletons. */
	public static function nullable(element:CompilerType):CompilerType
		return switch element {
			case TNullable(_): element;
			case TInt: NULLABLE_INT;
			case TInt64: NULLABLE_INT64;
			case TBool: NULLABLE_BOOL;
			case TFloat: NULLABLE_FLOAT;
			case TString: NULLABLE_STRING;
			case TBytes: NULLABLE_BYTES;
			case THlBytes: NULLABLE_HL_BYTES;
			case TDynamic: NULLABLE_DYNAMIC;
			case TInstance(kind, decl, args) if (args.length == 0): nullableBareInstance(kind, decl);
			case TArray(TInt): NULLABLE_ARRAY_INT;
			case TArray(TString): NULLABLE_ARRAY_STRING;
			case TArray(TDynamic): NULLABLE_ARRAY_DYNAMIC;
			default: TNullable(element);
		};

	/** Canonical `TArray`: shares ground singletons and bare-nominal array instances. */
	public static function array(element:CompilerType):CompilerType
		return switch element {
			case TInt: ARRAY_INT;
			case TInt64: ARRAY_INT64;
			case TBool: ARRAY_BOOL;
			case TFloat: ARRAY_FLOAT;
			case TString: ARRAY_STRING;
			case TBytes: ARRAY_BYTES;
			case THlBytes: ARRAY_HL_BYTES;
			case TDynamic: ARRAY_DYNAMIC;
			case TNullable(TInt): ARRAY_NULLABLE_INT;
			case TNullable(TString): ARRAY_NULLABLE_STRING;
			case TNullable(TDynamic): ARRAY_NULLABLE_DYNAMIC;
			case TInstance(kind, decl, args) if (args.length == 0): arrayBareInstance(kind, decl);
			default: TArray(element);
		};

	/** Canonical `TIterator`: shares common primitive iterators. */
	public static function iterator(element:CompilerType):CompilerType
		return switch element {
			case TInt: ITERATOR_INT;
			case TString: ITERATOR_STRING;
			case TDynamic: ITERATOR_DYNAMIC;
			default: TIterator(element);
		};

	/** Canonical `TMap`: shares common `String->*` and `Int->*` map singletons. */
	public static function map(key:CompilerType, value:CompilerType):CompilerType
		return switch key {
			case TString:
				switch value {
					case TInt: MAP_STRING_INT;
					case TString: MAP_STRING_STRING;
					case TBool: MAP_STRING_BOOL;
					case TDynamic: MAP_STRING_DYNAMIC;
					default: TMap(key, value);
				}
			case TInt:
				switch value {
					case TInt: MAP_INT_INT;
					case TString: MAP_INT_STRING;
					case TBool: MAP_INT_BOOL;
					case TDynamic: MAP_INT_DYNAMIC;
					default: TMap(key, value);
				}
			default: TMap(key, value);
		};

	/** Canonical `TNativeScalar`: shares fixed-width ABI scalar singletons. */
	public static function nativeScalar(abiName:String):CompilerType
		return switch abiName {
			case "i8": NATIVE_SCALAR_I8;
			case "u8": NATIVE_SCALAR_U8;
			case "i16": NATIVE_SCALAR_I16;
			case "u16": NATIVE_SCALAR_U16;
			case "i32": NATIVE_SCALAR_I32;
			case "u32": NATIVE_SCALAR_U32;
			case "i64": NATIVE_SCALAR_I64;
			case "u64": NATIVE_SCALAR_U64;
			case "f32": NATIVE_SCALAR_F32;
			case "f64": NATIVE_SCALAR_F64;
			default: TNativeScalar(abiName);
		};

	/** Canonical `TTypeParameter(owner, name)` interned per `(owner.index, name)`. */
	public static function typeParameter(owner:DeclarationId, name:String):CompilerType {
		var key = owner.index;
		var chunkIndex = key >> CHUNK_BITS;
		if (chunkIndex >= typeParamChunks.length)
			return TTypeParameter(owner, name);
		var chunk = typeParamChunks[chunkIndex];
		var slot = key & CHUNK_MASK;
		if (chunk != null) {
			var list = chunk[slot];
			if (list != null)
				for (tp in list)
					switch tp {
						case TTypeParameter(_, existingName) if (existingName == name):
							return tp;
						default:
					}
		}
		return internTypeParameter(owner, name, chunkIndex, slot);
	}

	static function internTypeParameter(owner:DeclarationId, name:String, chunkIndex:Int, slot:Int):CompilerType {
		lock.acquire();
		var chunk = typeParamChunks[chunkIndex];
		if (chunk == null) {
			var fresh:Array<Null<Array<CompilerType>>> = [];
			fresh.resize(CHUNK_SIZE);
			var created = TTypeParameter(owner, name);
			fresh[slot] = [created];
			typeParamChunks[chunkIndex] = fresh;
			lock.release();
			return created;
		}
		var list = chunk[slot];
		if (list != null)
			for (tp in list)
				switch tp {
					case TTypeParameter(_, existingName) if (existingName == name):
						lock.release();
						return tp;
					default:
				}
		var created = TTypeParameter(owner, name);
		// Publish a fresh immutable copy so lock-free readers never observe a mutated array.
		var next = list == null ? [created] : list.concat([created]);
		chunk[slot] = next;
		lock.release();
		return created;
	}

	/** Canonical `Class<bareInstance(Class, declaration)>` type value. */
	public static function classValue(declaration:DeclarationId):CompilerType {
		var key = declaration.index;
		var chunkIndex = key >> CHUNK_BITS;
		if (chunkIndex >= classValueChunks.length)
			return TAbstract(DeclarationId.of(StdlibNames.CLASS), [bareInstance(NominalKind.Class, declaration)],
				bareInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR)));
		var chunk = classValueChunks[chunkIndex];
		var slot = key & CHUNK_MASK;
		if (chunk != null) {
			var existing = chunk[slot];
			if (existing != null)
				return existing;
		}
		return internClassValue(declaration, chunkIndex, slot);
	}

	static function internClassValue(declaration:DeclarationId, chunkIndex:Int, slot:Int):CompilerType {
		var inner = bareInstance(NominalKind.Class, declaration);
		var descr = bareInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR));
		var classDecl = DeclarationId.of(StdlibNames.CLASS);
		lock.acquire();
		var chunk = classValueChunks[chunkIndex];
		if (chunk == null) {
			var fresh:Array<Null<CompilerType>> = [];
			fresh.resize(CHUNK_SIZE);
			var created = TAbstract(classDecl, [inner], descr);
			fresh[slot] = created;
			classValueChunks[chunkIndex] = fresh;
			lock.release();
			return created;
		}
		var existing = chunk[slot];
		var result:CompilerType;
		if (existing == null) {
			result = TAbstract(classDecl, [inner], descr);
			chunk[slot] = result;
		} else {
			result = existing;
		}
		lock.release();
		return result;
	}

	/** Canonical `Enum<bareInstance(Enum, declaration)>` type value. */
	public static function enumValue(declaration:DeclarationId):CompilerType {
		var key = declaration.index;
		var chunkIndex = key >> CHUNK_BITS;
		if (chunkIndex >= enumValueChunks.length)
			return TAbstract(DeclarationId.of(StdlibNames.ENUM), [bareInstance(NominalKind.Enum, declaration)],
				bareInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR)));
		var chunk = enumValueChunks[chunkIndex];
		var slot = key & CHUNK_MASK;
		if (chunk != null) {
			var existing = chunk[slot];
			if (existing != null)
				return existing;
		}
		return internEnumValue(declaration, chunkIndex, slot);
	}

	static function internEnumValue(declaration:DeclarationId, chunkIndex:Int, slot:Int):CompilerType {
		var inner = bareInstance(NominalKind.Enum, declaration);
		var descr = bareInstance(NominalKind.Class, DeclarationId.of(StdlibNames.TYPE_DESCRIPTOR));
		var enumDecl = DeclarationId.of(StdlibNames.ENUM);
		lock.acquire();
		var chunk = enumValueChunks[chunkIndex];
		if (chunk == null) {
			var fresh:Array<Null<CompilerType>> = [];
			fresh.resize(CHUNK_SIZE);
			var created = TAbstract(enumDecl, [inner], descr);
			fresh[slot] = created;
			enumValueChunks[chunkIndex] = fresh;
			lock.release();
			return created;
		}
		var existing = chunk[slot];
		var result:CompilerType;
		if (existing == null) {
			result = TAbstract(enumDecl, [inner], descr);
			chunk[slot] = result;
		} else {
			result = existing;
		}
		lock.release();
		return result;
	}

	/** Canonical `TFunction`: shares `EMPTY_TYPES`, `EMPTY_FLAGS`, and `() -> Void`. */
	public static function fn(arguments:Array<CompilerType>, result:CompilerType, flags:Array<Int>):CompilerType {
		var args = arguments.length == 0 ? EMPTY_TYPES : arguments;
		var fl = flags.length == 0 ? EMPTY_FLAGS : flags;
		if (args.length == 0 && fl.length == 0)
			switch result {
				case TVoid: return VOID_VOID_FUNCTION;
				default:
			}
		return TFunction(args, result, fl);
	}

	/** Canonical `TAbstract`: shares `EMPTY_TYPES` when there are no type arguments. */
	public static inline function abstractType(declaration:DeclarationId, arguments:Array<CompilerType>,
			representation:CompilerType):CompilerType
		return TAbstract(declaration, arguments.length == 0 ? EMPTY_TYPES : arguments, representation);

	/**
	 * Returns the canonical singleton for `type` if it is a ground/interned shape, otherwise `type` itself.
	 * Useful at retention boundaries (`TypedBody.types`) to drop duplicate instances constructed by callers.
	 */
	public static function canonical(type:CompilerType):CompilerType
		return switch type {
			case TNullable(element):
				switch element {
					case TNullable(_): canonical(element);
					case TInt: NULLABLE_INT;
					case TInt64: NULLABLE_INT64;
					case TBool: NULLABLE_BOOL;
					case TFloat: NULLABLE_FLOAT;
					case TString: NULLABLE_STRING;
					case TBytes: NULLABLE_BYTES;
					case THlBytes: NULLABLE_HL_BYTES;
					case TDynamic: NULLABLE_DYNAMIC;
					case TInstance(kind, decl, args) if (args.length == 0): nullableBareInstance(kind, decl);
					default: type;
				}
			case TArray(element):
				switch element {
					case TInt: ARRAY_INT;
					case TInt64: ARRAY_INT64;
					case TBool: ARRAY_BOOL;
					case TFloat: ARRAY_FLOAT;
					case TString: ARRAY_STRING;
					case TBytes: ARRAY_BYTES;
					case THlBytes: ARRAY_HL_BYTES;
					case TDynamic: ARRAY_DYNAMIC;
					case TInstance(kind, decl, args) if (args.length == 0): arrayBareInstance(kind, decl);
					default: type;
				}
			case TInstance(kind, decl, args) if (args.length == 0): bareInstance(kind, decl);
			case TIterator(element):
				switch element {
					case TInt: ITERATOR_INT;
					case TString: ITERATOR_STRING;
					case TDynamic: ITERATOR_DYNAMIC;
					default: type;
				}
			case TMap(key, value):
				switch key {
					case TString:
						switch value {
							case TInt: MAP_STRING_INT;
							case TString: MAP_STRING_STRING;
							case TBool: MAP_STRING_BOOL;
							case TDynamic: MAP_STRING_DYNAMIC;
							default: type;
						}
					case TInt:
						switch value {
							case TInt: MAP_INT_INT;
							case TString: MAP_INT_STRING;
							case TBool: MAP_INT_BOOL;
							case TDynamic: MAP_INT_DYNAMIC;
							default: type;
						}
					default: type;
				}
			case TNativeScalar(abiName): nativeScalar(abiName);
			case TTypeParameter(owner, name): typeParameter(owner, name);
			case TFunction(args, TVoid, flags) if (args.length == 0 && flags.length == 0): VOID_VOID_FUNCTION;
			default: type;
		};
}
