package compiler.ffi.cxx;

import compiler.ffi.cxx.CxxModel.CxxType;

/** Queries for C++ source types which need a generated adapter at the ABI boundary. */
@:nullSafety(Strict)
class CxxTypeTools {
	public static function isStringView(type:CxxType):Bool
		return switch type {
			case CxxStringView: true;
			case CxxConst(element): isStringView(element);
			case _: false;
		};

	public static function hasStringView(types:Array<CxxType>):Bool {
		for (type in types)
			if (isStringView(type))
				return true;
		return false;
	}

	public static function isByteSpan(type:CxxType):Bool
		return switch type {
			case CxxByteSpan(_): true;
			case CxxConst(element): isByteSpan(element);
			case _: false;
		};

	public static function hasByteSpan(types:Array<CxxType>):Bool {
		for (type in types)
			if (isByteSpan(type))
				return true;
		return false;
	}
}
