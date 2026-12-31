package build.native;

import compiler.core.InternalError;
import compiler.core.Paths;
import platform.HostFiles;
import std.json.Json;
import std.json.JsonValue;

/** A static library that stands in for the `library` that bindings name, and the symbols it keeps besides those called. */
typedef StaticLinkLibrary = {
	final library:String;
	final archive:String;
	final pattern:Null<String>;
}

/**
 * How a program links the static libraries of its `native.cmake` packages, read from the tree of `cmake/static-link`
 * once it is built. `flags` and `libraries` are arguments of the link's command line as CMake would give them to a shell, in
 * its order; `inputs` are the files among them.
 */
class StaticLinkManifest {
	/** The target of `cmake/static-link` whose build builds every library, and whose link line the program takes. */
	public static inline final PROBE = "haxeon_static_link_probe";

	public final entries:Array<StaticLinkLibrary> = [];
	public final flags:Array<String> = [];
	public final libraries:Array<String> = [];
	public final inputs:Array<String> = [];
	/** Sources a program linking the libraries compiles and links with its own. */
	public final sources:Array<String> = [];
	public var cc:String = "";
	public var cxx:String = "";
	public var usesCxx:Bool = false;

	function new() {}

	/** The file API query `cmake/static-link` must find in its build directory when CMake generates it. */
	public static function request(tree:String):Void {
		var directory = Paths.join([tree, ".cmake", "api", "v1", "query"]),
			query = Paths.join([directory, "codemodel-v2"]);
		HostFiles.createDirectory(directory);
		if (!HostFiles.exists(query))
			HostFiles.writeText(query, "");
	}

	public static function read(tree:String):StaticLinkManifest {
		var manifest = new StaticLinkManifest(),
			path = Paths.join([tree, "static-link-Release.tsv"]);
		if (!HostFiles.exists(path))
			throw new InternalError('CMake wrote no link manifest at $path');
		for (line in HostFiles.readText(path).split("\n")) {
			var fields = line.split("\t");
			switch fields[0] {
				case "compiler" if (fields.length == 3):
					if (fields[1] == "c")
						manifest.cc = fields[2];
					else
						manifest.cxx = fields[2];
				case "library" if (fields.length == 4):
					manifest.entries.push({
						library: fields[1],
						archive: fields[2],
						pattern: fields[3] == "" ? null : fields[3]
					});
					manifest.inputs.push(fields[2]);
				case "source" if (fields.length == 2):
					manifest.sources.push(fields[1]);
				case "":
				case _:
					throw new InternalError('$path has a line it should not: $line');
			}
		}
		manifest.readLinkLine(tree);
		return manifest;
	}

	/** Takes the probe's link line from the file API's reply. */
	function readLinkLine(tree:String):Void {
		var reply = Paths.join([tree, ".cmake", "api", "v1", "reply"]);
		if (!HostFiles.exists(reply))
			throw new InternalError('CMake wrote no file API reply in $reply');
		// The newest index is the last by name.
		var index = "";
		for (name in HostFiles.readDirectory(reply))
			if (name.startsWith("index-") && name > index)
				index = name;
		var codemodel = text(member(member(load(reply, index), "reply"), "codemodel-v2"), "jsonFile"),
			configurations = list(load(reply, codemodel), "configurations"),
			configuration = configurations[0];
		for (candidate in configurations)
			if (text(candidate, "name") == "Release")
				configuration = candidate;
		var target:Null<String> = null;
		for (candidate in list(configuration, "targets"))
			if (text(candidate, "name") == PROBE)
				target = text(candidate, "jsonFile");
		if (target == null)
			throw new InternalError('CMake\'s file API reply in $reply has no target $PROBE');
		var link = member(load(reply, target), "link");
		usesCxx = text(link, "language") == "CXX";
		for (fragment in list(link, "commandFragments")) {
			var argument = text(fragment, "fragment").trim();
			if (argument == "")
				continue;
			if (text(fragment, "role") == "flags")
				flags.push(argument);
			else
				libraries.push(fromTree(tree, argument));
		}
	}

	/** A library's argument, its path made whole when it is a file that the link finds from the tree's directory. */
	function fromTree(tree:String, argument:String):String {
		if (argument.startsWith("-"))
			return argument;
		var quote = argument.startsWith("\"") ? "\"" : "'",
			path = argument.startsWith(quote) && argument.endsWith(quote)
				? argument.removePrefix(quote).removeSuffix(quote) : argument,
			whole = Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([tree, path]));
		if (!HostFiles.exists(whole))
			return argument;
		inputs.push(whole);
		return whole.contains(" ") ? '"' + whole + '"' : whole;
	}

	static function load(directory:String, name:String):JsonValue {
		var path = Paths.join([directory, name]);
		return switch Json.parse(HostFiles.readText(path)) {
			case Ok(value): value;
			case Err(error): throw new InternalError('$path is not JSON: $error');
		};
	}

	static function member(value:JsonValue, name:String):JsonValue {
		var found = value.field(name);
		if (found == null)
			throw new InternalError('CMake\'s file API reply has no "$name"');
		return found;
	}

	static function text(value:JsonValue, name:String):String {
		var found = member(value, name).asText();
		if (found == null)
			throw new InternalError('CMake\'s file API reply has no string "$name"');
		return found;
	}

	static function list(value:JsonValue, name:String):Array<JsonValue> {
		var found = member(value, name).asList();
		if (found == null)
			throw new InternalError('CMake\'s file API reply has no list "$name"');
		return found;
	}
}
