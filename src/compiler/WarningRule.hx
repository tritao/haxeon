package compiler;

import compiler.core.DiagnosticCode;
import std.regex.Regex;

/** What a warning rule does to the warnings it reaches. */
enum abstract WarningLevel(String) to String {
	/** Not reported. */
	var Off = "off";

	/** Reported; the compile still succeeds. The default. */
	var Warn = "warn";

	/** Reported as an error, which fails the compile. */
	var Error = "error";

	/** The level spelled `text` on a command line or in a manifest, or null. */
	public static function parse(text:String):Null<WarningLevel>
		return switch text {
			case "off": Off;
			case "warn": Warn;
			case "error": Error;
			default: null;
		};

	public static final NAMES = ["off", "warn", "error"];
}

/**
 * Sets the level of one warning, or of every warning (`all`), for the modules at `path`: a package or a module (dot paths,
 * reaching every module below), or every module when empty. The rules are compile options (`CompileOptions.warnings`); the last
 * rule that reaches a warning decides its level, so a later, narrower rule refines an earlier one. A project's `warnings`
 * setting becomes rules on its package's own paths, made by the build (`project.CompilerInputs`), and `--warning=` adds more.
 *
 * Levels apply when warnings are reported (`Compiler.warnings`), not when they are found: a compile finds the same warnings
 * whatever the rules say, so changing them rebuilds nothing.
 */
class WarningRule {
	/** Every warning's name, and the code it reports with. */
	static final CODES:Array<{name:String, code:DiagnosticCode}> = [
		{name: "null-default", code: DiagnosticCode.NULL_DEFAULT},
		{name: "static-init-cycle", code: DiagnosticCode.STATIC_INIT_CYCLE},
		{name: "lost-struct-change", code: DiagnosticCode.LOST_STRUCT_CHANGE},
		{name: "unused-local", code: DiagnosticCode.UNUSED_LOCAL},
		{name: "unused-private", code: DiagnosticCode.UNUSED_PRIVATE},
		{name: "unreachable-code", code: DiagnosticCode.UNREACHABLE_AFTER_TRY},
		{name: "hidden-builtin-type", code: DiagnosticCode.HIDDEN_BUILTIN_TYPE},
		{name: "dynamic-non-null", code: DiagnosticCode.DYNAMIC_NON_NULL},
		{name: "throw-non-exception", code: DiagnosticCode.THROW_NON_EXCEPTION},
		{name: "catch-dynamic", code: DiagnosticCode.CATCH_DYNAMIC},
		{name: "live-no-gc-box", code: DiagnosticCode.LIVE_NO_GC_BOX},
		{name: "shader", code: DiagnosticCode.SHADER_WARNING}
	];

	/** The name that reaches every warning. */
	public static inline final ALL = "all";

	/** The names a rule takes: each warning's, then `all`. */
	public static final NAMES = [for (entry in CODES) entry.name].concat([ALL]);

	/** A warning's name (`unused-local`) or `all`. */
	public final name:String;

	public final level:WarningLevel;

	/** A package or module dot path, or "" for every module. */
	public final path:String;

	public function new(name:String, level:WarningLevel, path:String = "") {
		this.name = name;
		this.level = level;
		this.path = path;
	}

	/** The `--warning=` value: `NAME=LEVEL`, then `:PATH` for a rule on some modules. */
	public function argument():String
		return name + "=" + level + (path == "" ? "" : ":" + path);

	/** The rule a `--warning=` value states, or null when it is malformed. */
	public static function parse(value:String):Null<WarningRule> {
		var stated = value.splitOnce("=");
		if (stated == null || stated.before.isEmpty())
			return null;
		var name = stated.before,
			scoped = stated.after.splitOnce(":"),
			level = WarningLevel.parse(scoped == null ? stated.after : scoped.before),
			path = scoped == null ? "" : scoped.after;
		if (!NAMES.contains(name) || level == null)
			return null;
		if (path != "" && !Regex.compile("^[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z_][A-Za-z0-9_]*)*$").unwrap().isMatch(path))
			return null;
		return new WarningRule(name, level, path);
	}

	/** The name of the warning `code` reports, or null for a code that is no warning's. */
	public static function nameOf(code:DiagnosticCode):Null<String> {
		for (entry in CODES)
			if (entry.code == code)
				return entry.name;
		return null;
	}

	/** Whether the rule reaches the warning `code` in module `modulePath`. */
	public function matches(modulePath:String, code:DiagnosticCode):Bool
		return (name == ALL || nameOf(code) == name)
			&& (path == "" || modulePath == path || modulePath.startsWith(path + "."));

	/** The level `rules` give the warning `code` in module `modulePath`: the last matching rule's, or `Warn`. */
	public static function levelOf(rules:Array<WarningRule>, modulePath:String, code:DiagnosticCode):WarningLevel {
		var index = rules.length;
		while (index > 0) {
			index--;
			if (rules[index].matches(modulePath, code))
				return rules[index].level;
		}
		return Warn;
	}
}

/**
 * The parts of a module whose declarations say `@:noWarning`: a type, field or function with `@:noWarning("unused-local", ...)`
 * reports none of the named warnings inside it, and with no argument none at all. Read from the module's syntax when it is
 * parsed (`ModuleState.warningSuppressions`).
 */
@:allow(compiler.modules.StoredParse)
class WarningSuppressions {
	public static inline final METADATA = "noWarning";

	final starts:Array<Int> = [];
	final ends:Array<Int> = [];

	/** The names each range turns off, null for every warning. */
	final names:Array<Null<Array<String>>> = [];

	function new() {}

	/** Whether the warning `code` at byte `offset` is inside a declaration that turns it off. */
	public function suppresses(code:DiagnosticCode, offset:Int):Bool {
		var name = WarningRule.nameOf(code);
		for (index in 0...starts.length)
			if (offset >= starts[index] && offset < ends[index]) {
				var listed = names[index];
				if (listed == null || (name != null && listed.indexOf(name) >= 0))
					return true;
			}
		return false;
	}

	/** The ranges `program`'s declarations turn warnings off in, or null for none; a name no warning has is an error. */
	public static function of(program:compiler.syntax.Ast.AstProgram):Null<WarningSuppressions> {
		var found:Null<WarningSuppressions> = null;
		function add(metadata:Null<Array<compiler.syntax.Ast.AstMetadata>>, span:compiler.core.Source.SourceSpan):Void {
			if (metadata == null)
				return;
			for (entry in metadata)
				if (entry.name == METADATA) {
					var listed:Null<Array<String>> = entry.arguments.length == 0 ? null : [];
					for (argument in entry.arguments)
						switch argument {
							case StringLiteral(value, _) if (WarningRule.NAMES.indexOf(value) >= 0 && listed != null):
								if (value == WarningRule.ALL)
									listed = null;
								else
									listed.push(value);
							default:
								throw new compiler.core.Diagnostic.CompileError(new compiler.core.Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
									'@:noWarning takes warning names as strings, each one of ${WarningRule.NAMES.join(", ")}',
									compiler.syntax.Parser.expressionSpan(argument)));
						}
					var suppressions = found;
					if (suppressions == null)
						found = suppressions = new WarningSuppressions();
					suppressions.starts.push(span.start);
					suppressions.ends.push(span.end);
					suppressions.names.push(listed);
				}
		}
		function functions(list:Null<Array<compiler.syntax.Ast.AstFunction>>):Void
			if (list != null)
				for (fn in list)
					add(fn.metadata, fn.span);
		function fields(list:Null<Array<compiler.syntax.Ast.AstField>>):Void
			if (list != null)
				for (field in list)
					add(field.metadata, field.span);
		for (decl in program.classes) {
			add(decl.metadata, decl.span);
			fields(decl.fields);
			functions(decl.methods);
		}
		for (decl in program.interfaces)
			functions(decl.methods);
		for (decl in program.enums) {
			add(decl.metadata, decl.span);
			fields(decl.fields);
			functions(decl.methods);
		}
		for (decl in program.abstracts) {
			add(decl.metadata, decl.span);
			fields(decl.fields);
			functions(decl.methods);
		}
		functions(program.functions);
		fields(program.fields);
		return found;
	}
}
