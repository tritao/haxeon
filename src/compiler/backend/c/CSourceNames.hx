package compiler.backend.c;

import compiler.ir.gen.DebugNames;

/**
 * The C names a debugger shows (ADR 0026): struct fields named after Haxe fields, and the locals a development build
 * mirrors Haxe locals into. A Haxe name that C, the preprocessor or the generated code would read as something else gets a
 * numeric suffix. The names depend on the declarations alone, so they are the same in every build of the same source.
 */
class CSourceNames {
	/**
	 * Keywords of C (and of the C++ a debugger's expression parser may read), and the object-like macros of the headers the
	 * generated C includes that a Haxe name could spell. Macros in capitals are refused as a class (`isReserved`).
	 */
	static final RESERVED:Map<String, Bool> = [
		for (name in [
			"alignas", "alignof", "asm", "auto", "bool", "break", "case", "char", "const", "constexpr", "continue",
			"default", "do", "double", "else", "enum", "extern", "false", "float", "for", "goto", "if", "inline", "int",
			"long", "nullptr", "register", "restrict", "return", "short", "signed", "sizeof", "static", "static_assert",
			"struct", "switch", "thread_local", "true", "typedef", "typeof", "typeof_unqual", "union", "unsigned",
			"void", "volatile", "while",
			// Macros, some of them of one platform's headers.
			"complex", "imaginary", "noreturn", "errno", "h_errno", "stdin", "stdout", "stderr", "environ", "offsetof",
			"math_errhandling", "unix", "linux", "i386", "near", "far", "huge", "interface", "small", "hyper", "pascal",
			"cdecl", "st_atime", "st_mtime", "st_ctime", "si_pid", "si_uid", "si_status", "si_value", "si_addr",
			"si_signo", "sa_handler", "sa_sigaction", "s_addr", "sigev_notify_function", "sigev_notify_attributes",
			"d_fileno", "sched_priority", "pstrchr", "pstrlen", "L_ctermid", "L_tmpnam", "P_tmpdir",
			"hl_invalid_comparison"
		])
			name => true
	];

	/** What the body of a generated function names, which a local of the same name would hide. */
	static final BODY_NAMES:Map<String, Bool> = [
		for (name in [
			"abort", "abs", "ceil", "exit", "fabs", "fabsf", "floor", "floorf", "fma", "fmod", "fmodf", "free",
			"isfinite", "isinf", "isnan", "longjmp", "malloc", "memcmp", "memcpy", "memmove", "memset", "pow", "printf",
			"round", "setjmp", "sigsetjmp", "siglongjmp", "sqrt", "strlen", "trunc",
			"int64", "uint64", "uchar", "vbyte", "vdynamic", "varray", "vclosure", "vvirtual", "vdynobj", "venum",
			"wchar_t", "size_t"
		])
			name => true
	];

	/** Whether `name` cannot be a C identifier of the generated code, as a member or anywhere else. */
	public static function isReserved(name:String):Bool
		return RESERVED.exists(name) || isImplementationName(name) || isCapitals(name);

	/** `__name` and `_Name`, which are the C implementation's. */
	static function isImplementationName(name:String):Bool {
		if (!name.startsWith("_"))
			return false;
		var rest = name.removePrefix("_");
		for (code in rest.utf16Units())
			return code == "_".code || (code >= "A".code && code <= "Z".code);
		return false;
	}

	/** `NULL`, `EOF`, `INT_MAX` and their like are macros; a name numbered here (`ID_1`) is none. */
	static function isCapitals(name:String):Bool {
		var capitals = 0;
		for (code in name.utf16Units())
			if (code >= "a".code && code <= "z".code)
				return false;
			else if (code >= "A".code && code <= "Z".code)
				capitals++;
		var parts = name.split("_");
		return capitals > 1 && !(parts.length > 1 && isNumber(parts[parts.length - 1]));
	}

	/** Whether a local cannot be named `name`: also a name the generated code of a function uses. */
	public static function isReservedLocal(name:String):Bool {
		return isReserved(name) || BODY_NAMES.exists(name) || name.startsWith("hl_") || name.startsWith("hlc_")
			|| name.startsWith("hx_") || name.startsWith("_hl_") || isTemporary(name) || isIntegerType(name);
	}

	/** Whether `name` is one the lowering numbers: a value `v1`, a scalar `s1`, an area `ra1`, a view `va1`, `vs1`, `trap1`. */
	static function isTemporary(name:String):Bool {
		for (prefix in ["v", "s", "ra", "va", "vs", "trap"])
			if (name.startsWith(prefix) && isNumber(name.removePrefix(prefix)))
				return true;
		return false;
	}

	/** `int32`, `uint8_t` and their like. */
	static function isIntegerType(name:String):Bool {
		var rest = name.removePrefix("u");
		if (!rest.startsWith("int"))
			return false;
		var digits = rest.removePrefix("int");
		return isNumber(digits.endsWith("_t") ? digits.removeSuffix("_t") : digits);
	}

	static function isNumber(text:String):Bool {
		if (text.isEmpty())
			return false;
		for (code in text.utf16Units())
			if (code < "0".code || code > "9".code)
				return false;
		return true;
	}

	/** `name` as a C identifier, before anything is done about what else is named so. */
	public static function identifier(name:String):String {
		var result = CModule.identifier(DebugNames.stripLocalPrefix(name));
		if (result.isEmpty())
			return "unnamed";
		for (code in result.utf16Units())
			if (code >= "0".code && code <= "9".code)
				return "n" + result;
			else
				break;
		return isImplementationName(result) ? "hx" + result : result;
	}

	/**
	 * `base`, or `base_1`, `base_2`, ... where it is taken or reserved (`local` asks `isReservedLocal`), recording the name
	 * given in `taken`. A base that no number frees (`_`, and for a local the generated code's prefixes, `hl` among their
	 * stems) is prefixed `my_`, without which the search would not end.
	 */
	public static function unique(base:String, taken:Map<String, Bool>, local:Bool):String {
		var reserved = local ? isReservedLocal : isReserved;
		if (reserved(base + "_1") || (local && (base.startsWith("hl_") || base.startsWith("hlc_")
			|| base.startsWith("hx_") || base.startsWith("_hl_"))))
			base = "my_" + base;
		var name = base, suffix = 0;
		while (taken.exists(name) || reserved(name))
			name = base + "_" + (++suffix);
		taken.set(name, true);
		return name;
	}
}
