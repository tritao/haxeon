/**
 * Every name in `StdlibNames` names a declaration of the standard library, so moving one without the table fails here; and
 * `BuiltinMethods` lists exactly the methods and the statics (`@:onType`) of each built-in type's module.
 */
import platform.HostFiles;
import std.process.Environment;
import std.regex.Regex;

class StdlibNamesMain {
	static inline final TABLE = "src/compiler/core/StdlibNames.hx";
	/** The standard library's roots. */
	static final ROOTS = ["stdlib"];

	static function main():Void {
		var names = captures(HostFiles.readText(TABLE), "static inline final [A-Z0-9_]+ = \"([^\"]+)\";", 1);
		if (names.length == 0)
			fail('$TABLE declares no names');
		var listed:Map<String, Bool> = [for (name in compiler.core.StdlibNames.ALL) name => true],
			unlisted = [for (name in names) if (!listed.exists(name)) name];
		if (unlisted.length > 0 || compiler.core.StdlibNames.ALL.length != names.length)
			fail('StdlibNames.ALL must list every name of $TABLE once; it leaves out: ${unlisted.join(", ")}');
		var missing = [for (name in names) if (!declared(name)) name];
		if (missing.length > 0)
			fail('Names in $TABLE that the standard library does not declare: ${missing.join(", ")}');
		// The functions on an enum value the typer writes out are declared, and the tools every enum value takes are exactly
		// `EnumValueTools`' functions.
		var routed =
			[for (name in compiler.types.typing.calls.EnumCalls.ENUM_VALUE_FUNCTIONS.keys()) if (!declared(name)) name];
		if (routed.length > 0)
			fail('CallResolver routes ${routed.join(", ")}, which the standard library does not declare');
		// So are the enum creation functions it writes out, and the native whose callers ask for the enum creators.
		var creation = [
			for (name in compiler.types.typing.enums.EnumCreation.FUNCTIONS.keys())
				if (!declared(name)) name
		];
		if (!declared(compiler.types.typing.enums.EnumCreation.CREATE_NATIVE))
			creation.push(compiler.types.typing.enums.EnumCreation.CREATE_NATIVE);
		if (creation.length > 0)
			fail('EnumCreation names ${creation.join(", ")}, which the standard library does not declare');
		// So are the functions a call making an object of a held class is written out to, and the natives whose callers ask for
		// the class creators.
		var construction = [
			for (name in [
				compiler.types.typing.TypeReflection.CREATE_EMPTY_INSTANCE,
				compiler.types.typing.TypeReflection.CREATE_NATIVE,
				compiler.types.typing.TypeReflection.CREATE_EMPTY_NATIVE
			])
				if (!declared(name)) name
		];
		if (construction.length > 0)
			fail('TypeReflection names ${construction.join(", ")}, which the standard library does not declare');
		var tools = publicFunctions(classSource(compiler.core.StdlibNames.ENUM_VALUE_TOOLS)),
			toolNames = compiler.core.StdlibNames.ENUM_VALUE_TOOL_NAMES.copy();
		std.Comparison.sort(tools);
		std.Comparison.sort(toolNames);
		if (tools.join(",") != toolNames.join(","))
			fail('StdlibNames.ENUM_VALUE_TOOL_NAMES lists ${toolNames.join(", ")}, but EnumValueTools declares ${tools.join(", ")}');
		// The methods the compiler hands to a built-in type's module are exactly that module's public functions.
		for (entry in compiler.runtime.BuiltinMethods.MODULES) {
			var source = typeSource(entry.module);
			if (source == null) {
				fail('BuiltinMethods names ${entry.module}, which the standard library does not declare');
				continue;
			}
			var statics = onTypeMembers(source),
				functions = [for (name in publicFunctions(source)) if (statics.indexOf(name) < 0) name],
				listed = entry.methods.copy(),
				listedStatics = entry.statics.copy();
			std.Comparison.sort(functions);
			std.Comparison.sort(listed);
			if (functions.join(",") != listed.join(","))
				fail('BuiltinMethods lists ${listed.join(", ")} for ${entry.module}, which declares ${functions.join(", ")}');
			std.Comparison.sort(statics);
			std.Comparison.sort(listedStatics);
			if (statics.join(",") != listedStatics.join(","))
				fail('BuiltinMethods lists the statics ${listedStatics.join(", ")} for ${entry.module}, which marks ${statics.join(", ")} @:onType');
			// Its extern functions are exactly the methods the compiler implements (ADR 0020).
			var externs = captures(source, "public static extern function ([a-zA-Z0-9_]+)", 1);
			var implemented = compiler.types.typing.calls.BuiltinMethodCalls.builtinIntrinsics(entry.module);
			externs = [for (name in externs) if (statics.indexOf(name) < 0) name];
			std.Comparison.sort(externs);
			std.Comparison.sort(implemented);
			if (externs.join(",") != implemented.join(","))
				fail('${entry.module} declares the extern functions ${externs.join(", ")}, but the compiler implements ${implemented.join(", ")}');
		}
	}

	/** The members `source` marks `@:onType`: its type's statics (ADR 0007 section 26). */
	static function onTypeMembers(source:String):Array<String> {
		return captures(source, "@:onType public static (inline |extern )?(final|function) ([a-zA-Z0-9_]+)", 3);
	}

	static function publicFunctions(source:String):Array<String> {
		return captures(source, "public static (inline |extern )?function ([a-zA-Z0-9_]+)", 2);
	}

	/** The text of the class `path` alone, from its declaration to the next declaration of its module. */
	static function classSource(path:String):String {
		var source = typeSource(path), name = path.splitOnceLast(".")?.after ?? path;
		if (source == null) {
			fail('The standard library does not declare $path');
			return "";
		}
		var start = Regex.compile('\\bclass\\s+$name\\b').unwrap().find(source);
		if (start == null) {
			fail('The standard library does not declare $path');
			return "";
		}
		var rest = source.slice(start.groupEnd(0) ?? source.endIndex()),
			next = Regex.compile("\n(class|interface|enum|abstract|typedef)\\s").unwrap().find(rest);
		if (next == null)
			return rest;
		return rest.slice(rest.startIndex(), next.groupStart(0) ?? rest.endIndex());
	}

	/** The type parameters, parameters and result the function `name` is declared with, as written; null where it is not. */
	static function signature(name:String):Null<String> {
		var split = name.splitOnceLast(".");
		if (split == null)
			return null;
		var source = typeSource(split.before);
		if (source == null)
			return null;
		var found =
			Regex.compile('function ${split.after}(<[^>(]*>|)\\(([^)]*)\\)\\s*:\\s*([^;{\n]+)').unwrap().find(source);
		return found == null
			? null : '${found.group(1) ?? ""}(${found.group(2) ?? ""}):${(found.group(3) ?? "").trim()}';
	}

	static function declared(name:String):Bool {
		if (name.endsWith("."))
			return [
				for (root in ROOTS)
					if (HostFiles.isDirectory('$root/${name.removeSuffix(".").split(".").join("/")}')) root
			].length > 0;
		if (typeSource(name) != null)
			return true;
		var split = name.splitOnceLast(".");
		if (split == null)
			return false;
		var owner = typeSource(split.before);
		if (owner == null)
			return false;
		return Regex.compile('\\b(function|var|final)\\s+${split.after}\\b').unwrap().isMatch(owner);
	}

	/** The source of the module declaring the type `path`: its own module, or one of its package's modules. */
	static function typeSource(path:String):Null<String> {
		for (root in ROOTS) {
			var source = typeSourceIn(root, path);
			if (source != null)
				return source;
		}
		return null;
	}

	static function typeSourceIn(root:String, path:String):Null<String> {
		var parts = path.split("."), file = '$root/${parts.join("/")}.hx';
		if (HostFiles.exists(file))
			return HostFiles.readText(file);
		var type = parts.pop(), directory = parts.length == 0 ? root : '$root/${parts.join("/")}';
		if (!HostFiles.isDirectory(directory))
			return null;
		var declaration = Regex.compile('\\b(class|interface|enum|abstract|typedef)\\s+$type\\b').unwrap();
		for (entry in HostFiles.readDirectory(directory))
			if (entry.endsWith(".hx")) {
				var source = HostFiles.readText('$directory/$entry');
				if (declaration.isMatch(source))
					return source;
			}
		return null;
	}

	/** The group `group` of each match of `pattern` in `text`. */
	static function captures(text:String, pattern:String, group:Int):Array<String>
		return [for (found in Regex.compile(pattern).unwrap().findAll(text)) found.group(group) ?? ""];

	static function fail(message:String):Void {
		println(message);
		Environment.exit(1);
	}
}
