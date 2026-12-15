package compiler.ir;

import compiler.ir.Ir.IrType;
import compiler.ir.codec.IrTypeCodec;
import compiler.ir.passes.enums.IrEnumDynamicDispatch;
import compiler.ir.passes.enums.IrEnumTagStorage;
import compiler.ir.passes.enums.IrInlineEnumEscapes;
import compiler.ir.passes.nullability.IrOptionalFieldStorage;
import compiler.ir.passes.objects.IrTypedDispatch;
import compiler.semantic.GeneratedNames;

/**
 * Logical operation on an optional value field's place (`IrOptionalFieldPlaces`), decoded once per `IrSymbol`
 * instead of re-parsed from JSON in every pass.
 */
enum IrOptionalPlaceOp {
	Present(field:String, path:Array<String>);
	Value(field:String, path:Array<String>);
	Get(field:String, path:Array<String>);
	Set(field:String, path:Array<String>);
	Call(field:String, method:String, path:Array<String>);
	Copy(targetOwner:String, targetField:String, sourceOwner:String, sourceField:String);
}

/**
 * Structured request carried by a synthetic IR call or field symbol (`IrSymbol.request`), decoded once when the
 * symbol is interned so IR passes switch on typed variants instead of splitting names or decoding Base64/JSON.
 */
enum IrCallRequest {
	/** Ordinary function, native, intrinsic, or non-request symbol. */
	None;

	/** Typed interface dispatcher (`$typed-dispatch:<len>:<contract>:<method>:<digest>`). */
	TypedDispatch(contract:String, method:String);

	/** Erased generic owner member operation (`$generic-erased:<owner>:<op>:<member>`). */
	GenericErased(owner:String, operation:String, member:String);

	/** Erased generic owner type test (`$generic-type-test:exact|instance:<owner>`). */
	GenericTypeTest(owner:String, exact:Bool);

	/** Enum Dynamic box (`view == false`) or array view (`view == true`) helper. */
	EnumDynamic(type:IrType, view:Bool);

	/**
	 * Tag adapter of the tag-stored enum `enumName` (`IrEnumTagStorage.boxName`, `unboxName`): boxes a tag as the nominal enum
	 * when `box`, else unboxes a `Dyn` to a tag.
	 */
	TagAdapter(enumName:String, box:Bool);

	/**
	 * Boundary provider of the inline-stored enum `enumName` (`IrInlineEnumEscapes.boxName`, `unboxName`): boxes its inline
	 * storage as the nominal enum when `box`, else unboxes a `Dyn` to it.
	 */
	InlineEnumBoundary(enumName:String, box:Bool);

	/**
	 * The Dynamic enum equality dispatcher (`IrEnumDynamicDispatch.EQUAL`), or with `reflective` the reflective one typed code
	 * calls for `Type.enumEq` on Dynamic values (`IrEnumDynamicDispatch.REFLECT`).
	 */
	EnumDynamicDispatcher(reflective:Bool);

	/** Optional value helper: `kind` matches `IrOptionalHelpers.COPY` (0), `BOX` (1), or `UNBOX` (2). */
	OptionalValue(value:String, kind:Int);

	/** Logical optional field place operation (`IrOptionalFieldPlaces`). */
	OptionalPlace(op:IrOptionalPlaceOp);

	/**
	 * The value method `method` run on the optional field `field` of `owner` at `path` as its receiver, which the optional field
	 * storage specializes (`IrOptionalFieldStorage.placeMethodName`).
	 */
	OptionalFieldMethod(owner:String, field:String, method:String, path:Array<String>);
}

/** Decodes a synthetic `$`-prefixed IR symbol name into its structured `IrCallRequest` once on interning. */
@:nullSafety(Strict)
class IrCallRequests {
	static inline final GENERIC_TYPE_TEST_PREFIX = "$generic-type-test:";
	static inline final OPTIONAL_VALUE_COPY_PREFIX = "$optional-value:copy:";
	static inline final OPTIONAL_VALUE_BOX_PREFIX = "$optional-value:box:";
	static inline final OPTIONAL_VALUE_UNBOX_PREFIX = "$optional-value:unbox:";
	static inline final OPTIONAL_PLACE_PREFIX = "$optional-place:";
	static inline final OPTIONAL_PLACE_PRESENT = "$optional-place:present:";
	static inline final OPTIONAL_PLACE_VALUE = "$optional-place:value:";
	static inline final OPTIONAL_PLACE_GET = "$optional-place:get:";
	static inline final OPTIONAL_PLACE_SET = "$optional-place:set:";
	static inline final OPTIONAL_PLACE_CALL = "$optional-place:call:";
	static inline final OPTIONAL_PLACE_COPY = "$optional-place:copy:";

	/** Decodes `name` into its structured `IrCallRequest`, or `None` when `name` is not a recognized request. */
	public static function of(name:String):IrCallRequest {
		if (name.length < 10 || StringTools.fastCodeAt(name, 0) != 36)
			return None;
		if (StringTools.startsWith(name, IrTypedDispatch.PREFIX))
			return decodeTypedDispatch(name);
		if (GeneratedNames.isErasedOperation(name))
			return decodeGenericErased(name);
		if (StringTools.startsWith(name, GENERIC_TYPE_TEST_PREFIX))
			return decodeGenericTypeTest(name);
		if (StringTools.startsWith(name, IrEnumDynamicDispatch.BOX_PREFIX))
			return decodeEnumDynamic(name, IrEnumDynamicDispatch.BOX_PREFIX, false);
		if (StringTools.startsWith(name, IrEnumDynamicDispatch.VIEW_PREFIX))
			return decodeEnumDynamic(name, IrEnumDynamicDispatch.VIEW_PREFIX, true);
		if (StringTools.startsWith(name, IrEnumTagStorage.BOX_PREFIX))
			return TagAdapter(name.substr(IrEnumTagStorage.BOX_PREFIX.length), true);
		if (StringTools.startsWith(name, IrEnumTagStorage.UNBOX_PREFIX))
			return TagAdapter(name.substr(IrEnumTagStorage.UNBOX_PREFIX.length), false);
		if (StringTools.startsWith(name, IrInlineEnumEscapes.BOX_PREFIX))
			return InlineEnumBoundary(name.substr(IrInlineEnumEscapes.BOX_PREFIX.length), true);
		if (StringTools.startsWith(name, IrInlineEnumEscapes.UNBOX_PREFIX))
			return InlineEnumBoundary(name.substr(IrInlineEnumEscapes.UNBOX_PREFIX.length), false);
		if (name == IrEnumDynamicDispatch.EQUAL)
			return EnumDynamicDispatcher(false);
		if (name == IrEnumDynamicDispatch.REFLECT)
			return EnumDynamicDispatcher(true);
		if (StringTools.startsWith(name, OPTIONAL_VALUE_COPY_PREFIX))
			return OptionalValue(name.substr(OPTIONAL_VALUE_COPY_PREFIX.length), 0);
		if (StringTools.startsWith(name, OPTIONAL_VALUE_BOX_PREFIX))
			return OptionalValue(name.substr(OPTIONAL_VALUE_BOX_PREFIX.length), 1);
		if (StringTools.startsWith(name, OPTIONAL_VALUE_UNBOX_PREFIX))
			return OptionalValue(name.substr(OPTIONAL_VALUE_UNBOX_PREFIX.length), 2);
		if (StringTools.startsWith(name, OPTIONAL_PLACE_PREFIX))
			return decodeOptionalPlace(name);
		if (StringTools.startsWith(name, IrOptionalFieldStorage.METHOD_PREFIX))
			return decodeOptionalFieldMethod(name);
		return None;
	}

	static function decodeOptionalFieldMethod(name:String):IrCallRequest {
		return try {
			var parts = parseStringArray(name.substr(IrOptionalFieldStorage.METHOD_PREFIX.length));
			parts != null
				&& parts.length >= 3 ? OptionalFieldMethod(parts[0], parts[1], parts[2], parts.slice(3)) : None;
		} catch (_:haxe.Exception) {
			None;
		};
	}

	static function decodeTypedDispatch(name:String):IrCallRequest {
		var rest = name.substr(IrTypedDispatch.PREFIX.length),
			colon = rest.indexOf(":"),
			length = colon < 0 ? null : Std.parseInt(rest.substr(0, colon));
		if (length == null || length <= 0 || colon + 1 + length >= rest.length
			|| rest.charAt(colon + 1 + length) != ":")
			return None;
		var contract = rest.substr(colon + 1, length),
			tail = rest.substr(colon + 2 + length).split(":");
		return tail.length == 2 && tail[0] != "" ? TypedDispatch(contract, tail[0]) : None;
	}

	static function decodeGenericErased(name:String):IrCallRequest {
		var parts = GeneratedNames.erasedOperationPath(name).split(":");
		return parts.length == 3 ? GenericErased(parts[0], parts[1], parts[2]) : None;
	}

	static function decodeGenericTypeTest(name:String):IrCallRequest {
		var parts = name.substr(GENERIC_TYPE_TEST_PREFIX.length).split(":");
		if (parts.length != 2)
			return None;
		if (parts[0] == "exact")
			return GenericTypeTest(parts[1], true);
		if (parts[0] == "instance")
			return GenericTypeTest(parts[1], false);
		return None;
	}

	static function decodeEnumDynamic(name:String, prefix:String, view:Bool):IrCallRequest {
		return try {
			EnumDynamic(IrTypeCodec.decode(haxe.crypto.Base64.decode(name.substr(prefix.length))), view);
		} catch (_:haxe.Exception) {
			None;
		};
	}

	static function decodeOptionalPlace(name:String):IrCallRequest {
		return try {
			if (StringTools.startsWith(name, OPTIONAL_PLACE_PRESENT)) {
				var parts = parseStringArray(name.substr(OPTIONAL_PLACE_PRESENT.length));
				parts != null && parts.length >= 1 ? OptionalPlace(Present(parts[0], parts.slice(1))) : None;
			} else if (StringTools.startsWith(name, OPTIONAL_PLACE_VALUE)) {
				var parts = parseStringArray(name.substr(OPTIONAL_PLACE_VALUE.length));
				parts != null && parts.length >= 1 ? OptionalPlace(Value(parts[0], parts.slice(1))) : None;
			} else if (StringTools.startsWith(name, OPTIONAL_PLACE_GET)) {
				var parts = parseStringArray(name.substr(OPTIONAL_PLACE_GET.length));
				parts != null && parts.length >= 1 ? OptionalPlace(Get(parts[0], parts.slice(1))) : None;
			} else if (StringTools.startsWith(name, OPTIONAL_PLACE_SET)) {
				var parts = parseStringArray(name.substr(OPTIONAL_PLACE_SET.length));
				parts != null && parts.length >= 1 ? OptionalPlace(Set(parts[0], parts.slice(1))) : None;
			} else if (StringTools.startsWith(name, OPTIONAL_PLACE_CALL)) {
				var parts = parseStringArray(name.substr(OPTIONAL_PLACE_CALL.length));
				parts != null && parts.length >= 2 ? OptionalPlace(Call(parts[0], parts[1], parts.slice(2))) : None;
			} else if (StringTools.startsWith(name, OPTIONAL_PLACE_COPY)) {
				var parts = parseStringArray(name.substr(OPTIONAL_PLACE_COPY.length));
				parts != null && parts.length == 4 ? OptionalPlace(Copy(parts[0], parts[1], parts[2], parts[3])) : None;
			} else {
				None;
			}
		} catch (_:haxe.Exception) {
			None;
		};
	}

	static function parseStringArray(json:String):Null<Array<String>> {
		var len = json.length;
		if (len < 2 || StringTools.fastCodeAt(json, 0) != "[".code || StringTools.fastCodeAt(json, len - 1) != "]".code)
			return null;
		var result:Array<String> = [], pos = 1;
		while (pos < len - 1) {
			while (pos < len - 1 && StringTools.fastCodeAt(json, pos) <= 32)
				pos++;
			if (pos >= len - 1)
				break;
			if (StringTools.fastCodeAt(json, pos) != "\"".code)
				return null;
			pos++;
			var start = pos, buf:Null<StringBuf> = null;
			while (pos < len - 1) {
				var c = StringTools.fastCodeAt(json, pos);
				if (c == "\"".code)
					break;
				if (c == "\\".code) {
					if (buf == null) {
						buf = new StringBuf();
						buf.addSub(json, start, pos - start);
					}
					pos++;
					if (pos >= len - 1)
						return null;
					var esc = StringTools.fastCodeAt(json, pos);
					switch esc {
						case "\"".code, "\\".code, "/".code: buf.addChar(esc);
						case "n".code: buf.addChar("\n".code);
						case "r".code: buf.addChar("\r".code);
						case "t".code: buf.addChar("\t".code);
						case "b".code: buf.addChar(8);
						case "f".code: buf.addChar(12);
						case "u".code:
							if (pos + 4 >= len - 1)
								return null;
							var code = Std.parseInt("0x" + json.substr(pos + 1, 4));
							if (code == null)
								return null;
							buf.addChar(code);
							pos += 4;
						default:
							return null;
					}
				} else if (buf != null) {
					buf.addChar(c);
				}
				pos++;
			}
			if (pos >= len - 1 || StringTools.fastCodeAt(json, pos) != "\"".code)
				return null;
			result.push(buf != null ? buf.toString() : json.substr(start, pos - start));
			pos++;
			while (pos < len - 1 && StringTools.fastCodeAt(json, pos) <= 32)
				pos++;
			if (pos < len - 1) {
				if (StringTools.fastCodeAt(json, pos) != ",".code)
					return null;
				pos++;
			}
		}
		return result;
	}
}
