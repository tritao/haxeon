import sys.FileSystem;
import sys.io.File;

/**
 * Every name in `StdlibNames` names a declaration of the standard library, so moving one without the table fails here; and
 * `BuiltinMethods` lists exactly the methods and the statics (`@:onType`) of each built-in type's module.
 */
class StdlibNamesMain {
	static inline final TABLE = "src/compiler/core/StdlibNames.hx";
	/** The standard library's roots: the legacy Haxe 4 modules resolve from `stdlib/compat` under their own names (ADR 0047). */
	static final ROOTS = ["stdlib", "stdlib/compat"];

	static function main():Void {
		var names = [], table = File.getContent(TABLE), pattern = ~/static inline final [A-Z0-9_]+ = "([^"]+)";/;
		while (pattern.match(table)) {
			names.push(pattern.matched(1));
			table = pattern.matchedRight();
		}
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
				compiler.types.typing.TypeReflection.CREATE_INSTANCE,
				compiler.types.typing.TypeReflection.CREATE_EMPTY_INSTANCE,
				compiler.types.typing.TypeReflection.CREATE_NATIVE,
				compiler.types.typing.TypeReflection.CREATE_EMPTY_NATIVE
			])
				if (!declared(name)) name
		];
		if (construction.length > 0)
			fail('TypeReflection names ${construction.join(", ")}, which the standard library does not declare');
		// A call of `Type`'s creation intrinsics on a class or enum held as a value is checked against the intrinsic and runs the
		// `runtime` function it names (`CallResolver.typeIntrinsicCallAs`), so the two are declared alike.
		var held:Map<String, Null<String>> = [
			compiler.core.StdlibNames.TYPE_CREATE_INSTANCE => compiler.types.typing.TypeReflection.CREATE_INSTANCE,
			compiler.core.StdlibNames.TYPE_CREATE_EMPTY_INSTANCE => compiler.types.typing.TypeReflection
				.CREATE_EMPTY_INSTANCE
		];
		for (name in [
			compiler.core.StdlibNames.TYPE_CREATE_ENUM,
			compiler.core.StdlibNames.TYPE_CREATE_ENUM_INDEX,
			compiler.core.StdlibNames.TYPE_ALL_ENUMS
		])
			held.set(name, compiler.types.typing.enums.EnumCreation.held(name));
		for (intrinsic => runs in held) {
			var declared = signature(intrinsic), running = runs == null ? null : signature(runs);
			if (declared == null || declared != running)
				fail('$intrinsic is declared ${declared ?? "nowhere"}, '
					+ 'but $runs, which a call on a held value runs, ${running ?? "nowhere"}');
		}
		var tools = publicFunctions(classSource(compiler.core.StdlibNames.ENUM_VALUE_TOOLS)),
			toolNames = compiler.core.StdlibNames.ENUM_VALUE_TOOL_NAMES.copy();
		tools.sort(Reflect.compare);
		toolNames.sort(Reflect.compare);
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
			functions.sort(Reflect.compare);
			listed.sort(Reflect.compare);
			if (functions.join(",") != listed.join(","))
				fail('BuiltinMethods lists ${listed.join(", ")} for ${entry.module}, which declares ${functions.join(", ")}');
			statics.sort(Reflect.compare);
			listedStatics.sort(Reflect.compare);
			if (statics.join(",") != listedStatics.join(","))
				fail('BuiltinMethods lists the statics ${listedStatics.join(", ")} for ${entry.module}, which marks ${statics.join(", ")} @:onType');
			// Its extern functions are exactly the methods the compiler implements (ADR 0020).
			var externs = [], externFunction = ~/public static extern function ([a-zA-Z0-9_]+)/, rest:String = source;
			while (externFunction.match(rest)) {
				externs.push(externFunction.matched(1));
				rest = externFunction.matchedRight();
			}
			var implemented = compiler.types.typing.calls.BuiltinMethodCalls.builtinIntrinsics(entry.module);
			externs = [for (name in externs) if (statics.indexOf(name) < 0) name];
			externs.sort(Reflect.compare);
			implemented.sort(Reflect.compare);
			if (externs.join(",") != implemented.join(","))
				fail('${entry.module} declares the extern functions ${externs.join(", ")}, but the compiler implements ${implemented.join(", ")}');
		}
	}

	/** The members `source` marks `@:onType`: its type's statics (ADR 0007 section 26). */
	static function onTypeMembers(source:String):Array<String> {
		var members = [], member = ~/@:onType public static (inline |extern )?(final|function) ([a-zA-Z0-9_]+)/;
		while (member.match(source)) {
			members.push(member.matched(3));
			source = member.matchedRight();
		}
		return members;
	}

	static function publicFunctions(source:String):Array<String> {
		var functions = [], publicFunction = ~/public static (inline |extern )?function ([a-zA-Z0-9_]+)/;
		while (publicFunction.match(source)) {
			functions.push(publicFunction.matched(2));
			source = publicFunction.matchedRight();
		}
		return functions;
	}

	/** The text of the class `path` alone, from its declaration to the next declaration of its module. */
	static function classSource(path:String):String {
		var source = typeSource(path), name = path.splitOnceLast(".")?.after ?? path;
		if (source == null) {
			fail('The standard library does not declare $path');
			return "";
		}
		var start = new EReg('\\bclass\\s+$name\\b', "");
		if (!start.match(source))
			fail('The standard library does not declare $path');
		var rest = start.matchedRight(), next = ~/\n(class|interface|enum|abstract|typedef)\s/;
		return next.match(rest) ? next.matchedLeft() : rest;
	}

	/** The type parameters, parameters and result the function `name` is declared with, as written; null where it is not. */
	static function signature(name:String):Null<String> {
		var split = name.splitOnceLast(".");
		if (split == null)
			return null;
		var source = typeSource(split.before);
		if (source == null)
			return null;
		var declaration = new EReg('function ${split.after}(<[^>(]*>|)\\(([^)]*)\\)\\s*:\\s*([^;{\n]+)', "");
		return declaration.match(source)
			? '${declaration.matched(1)}(${declaration.matched(2)}):${StringTools.trim(declaration.matched(3))}' : null;
	}

	static function declared(name:String):Bool {
		if (StringTools.endsWith(name, "."))
			return [
				for (root in ROOTS)
					if (FileSystem.isDirectory('$root/${name.removeSuffix(".").split(".").join("/")}')) root
			].length > 0;
		if (typeSource(name) != null)
			return true;
		var split = name.splitOnceLast(".");
		if (split == null)
			return false;
		var owner = typeSource(split.before);
		if (owner == null)
			return false;
		return new EReg('\\b(function|var|final)\\s+${split.after}\\b', "").match(owner);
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
		if (FileSystem.exists(file))
			return File.getContent(file);
		var type = parts.pop(), directory = parts.length == 0 ? root : '$root/${parts.join("/")}';
		if (!FileSystem.isDirectory(directory))
			return null;
		var declaration = new EReg('\\b(class|interface|enum|abstract|typedef)\\s+$type\\b', "");
		for (entry in FileSystem.readDirectory(directory))
			if (StringTools.endsWith(entry, ".hx")) {
				var source = File.getContent('$directory/$entry');
				if (declaration.match(source))
					return source;
			}
		return null;
	}

	static function fail(message:String):Void {
		Sys.println(message);
		Sys.exit(1);
	}
}
