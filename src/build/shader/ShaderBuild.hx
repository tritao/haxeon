package build.shader;

import build.execution.AtomicFile;
import compiler.core.DiagnosticCode;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.Console;
import platform.HostFiles;
import platform.ProcessRunner;
import project.ManifestSchema.ManifestObject;
import runtime.NumberText;
import std.crypto.Sha256;
import std.fs.Files;
import std.regex.Regex;
import std.time.Clock;

/** What a module's last generation produced, which `ShaderBuild.generate` keeps beside its cache. */
private typedef GenerationRecord = {
	final dependencies:Array<String>;
	final signature:String;
	final output:String;
	final schema:Null<String>;
}

class ShaderBuild {
	public static function run(args:Array<String>, home:String):Int {
		if (args.length != 6)
			throw new UsageError("Invalid shader build request");
		var project = args[0],
			output = args[1],
			target = args[2],
			style = args[3],
			variants = ManifestObject.parseJson(args[4], "shader variants"),
			roots = JsonValues.stringItems(JsonValues.parse(args[5]));
		var sources:Map<String, String> = [];
		for (root in roots)
			discover(root, root, sources);
		for (name in variants.keys())
			if (!sources.exists(name))
				throw new UsageError("shaderVariants names an unknown module: " + name);
		var names = [for (name in sources.keys()) name], paths = [], dependencies:Map<String, Bool> = [];
		std.Comparison.sort(names);
		if (names.length > 0) {
			var driver = shaderDriver(home);
			var compiler = resolveCompiler(driver);
			var identity = [digest(driver), digest(compiler), digest(HashLinkPath.executable(home, "haxeon"))];
			var bytecode = Paths.join([HashLinkPath.directory(home), "haxeon-cli.hl"]);
			if (HostFiles.exists(bytecode))
				identity.push(digest(bytecode));
			for (name in names) {
				var source = sources.get(name);
				if (source == null)
					continue;
				var path = Paths.join([output, name.split(".").join("/") + ".hx"]);
				var emitted = generate(driver, compiler, source, name, path, targetFor(source, target),
					variantSettings(variants, name),
					identity, project, style, Paths.join([output, ".shader-cache"]));
				if (emitted == null)
					return 1;
				for (dependency in emitted)
					dependencies.set(dependency, true);
				paths.push(path);
			}
		}
		var manifest = Paths.join([output, "shaders.sources"]), prefix = Paths.join([output, "shaders"]) + "/";
		if (HostFiles.exists(manifest))
			for (stale in HostFiles.readText(manifest).split("\n"))
				if (stale.startsWith(prefix) && Paths.normalize(stale) == stale
					&& Paths.extension(stale) == "hx"
					&& paths.indexOf(stale) < 0) {
					if (HostFiles.exists(stale))
						HostFiles.deleteFile(stale);
					var staleSchema = schemaPathFor(stale);
					if (HostFiles.exists(staleSchema))
						HostFiles.deleteFile(staleSchema);
				}
		publish(manifest, lines(paths));
		publish(Paths.join([output, "shaders.dependencies"]), lines([for (path in dependencies.keys()) path]));
		return 0;
	}

	/** Compute needs GLSL 4.3 or GLSL ES 3.1, so a file with a compute stage compiles for those on GL. */
	static function targetFor(source:String, target:String):String {
		var content = Regex.compile("/\\*[\\s\\S]*?\\*/").unwrap().replace(HostFiles.readText(source), "");
		if (!Regex.compile("(?m)^\\s*@cs(?:\\s|$)").unwrap().isMatch(content))
			return target;
		return switch target {
			case "glsl410": "glsl430";
			case "glsl300es": "glsl310es";
			case other: other;
		};
	}

	static function discover(root:String, directory:String, sources:Map<String, String>):Void {
		for (entry in HostFiles.readDirectory(directory)) {
			var path = Paths.join([directory, entry]);
			if (HostFiles.isDirectory(path)) {
				discover(root, path, sources);
				continue;
			}
			if (Paths.extension(path) != "glsl")
				continue;
			var content = Regex.compile("/\\*[\\s\\S]*?\\*/").unwrap().replace(HostFiles.readText(path), "");
			if (!Regex.compile("(?m)^\\s*@program(?:\\s|$)").unwrap().isMatch(content))
				continue;
			var parts =
				Paths.withoutExtension(path.slice(path.utf8Bytes().textIndex(root.byteLength() + 1))).split("/");
			if (!Regex.compile("^[A-Z]").unwrap().isMatch(parts[parts.length - 1])
				|| parts.any(part -> !Regex.compile("^[A-Za-z_][A-Za-z0-9_]*$").unwrap().isMatch(part)))
				throw new UsageError(path + ": shader paths must use Haxe identifiers with an uppercase filename");
			var name = "shaders." + parts.join("."), canonical = Paths.normalize(HostFiles.fullPath(path));
			if (sources.exists(name) && sources.get(name) != canonical)
				throw new UsageError('$path: duplicate shader module $name (${sources.get(name)})');
			sources.set(name, canonical);
		}
	}

	static function generate(driver:String, compiler:String, source:String, name:String, output:String, target:String,
			settings:String, identity:Array<String>, project:String, style:String,
			cacheRoot:String):Null<Array<String>> {
		var key = JsonText.writer()
			.beginArray()
			.strings(identity)
			.string(source)
			.string(target)
			.string(settings)
			.endArray()
			.toString();
		var schemaOutput = schemaPathFor(output);
		var record = Paths.join([cacheRoot, name + ".json"]);
		var old = readRecord(record), previous = old == null ? [] : old.dependencies;
		if (old != null && old.schema != null && previous.indexOf(source) >= 0 && HostFiles.exists(output)
			&& HostFiles.exists(schemaOutput) && old.signature == fingerprint(key, previous)
			&& old.output == digest(output) && old.schema == digest(schemaOutput))
			return previous;
		var directory = unique(Paths.join([cacheRoot, "work"]));
		var started = Clock.unixTime() * 1000.0, before:Map<String, String> = [source => digest(source)];
		for (path in previous)
			if (!before.exists(path) && HostFiles.exists(path))
				before.set(path, digest(path));
		Files.createDirectory(directory).unwrap();
		try {
			var result = ProcessRunner.capture(driver, [
				"--source",
				source,
				"--output",
				directory,
				"--target",
				target,
				"--variants",
				settings,
				"--shdc",
				compiler
			]);
			diagnostics(result.output, project, style);
			if (result.status != 0) {
				removeWork(directory);
				return null;
			}
			var files = [for (path in HostFiles.readText(Paths.join([directory, "dependencies"])).split("\n")) if (path
				!= "") path];
			std.Comparison.sort(files);
			var programs = ShaderSchema.read(Paths.join([directory, "reflection.json"]), target);
			var text = ShaderModule.generate(name, target, programs);
			var schemaText = ShaderHxonSchema.generate(name, programs);
			var signature = fingerprint(key, files);
			for (path in files) {
				var original = before.get(path);
				if ((original != null && original != digest(path))
					|| (original == null && HostFiles.status(path).modifiedMilliseconds > started))
					throw new UsageError("Shader inputs changed during generation. Run the build again.");
			}
			publish(output, text);
			publish(schemaOutput, schemaText);
			var published = JsonText.writer().beginObject();
			published.name("dependencies").strings(files).name("signature").string(signature);
			published.name("output").string(Sha256.digest(std.bytes.Bytes.ofString(text)).toHex());
			published.name("schema").string(Sha256.digest(std.bytes.Bytes.ofString(schemaText)).toHex());
			publish(record, published.endObject().toString());
			removeWork(directory);
			return files;
		} catch (error:Exception) {
			removeWork(directory);
			throw new UsageError(source + ": " + error.message);
		}
	}

	/** The variants of `module` as the shader tool takes them: each variant's defines, in the order declared. */
	static function variantSettings(variants:ManifestObject, module:String):String {
		var rows = variants.optionalObject(module);
		if (rows == null)
			return '{"default":[]}';
		var out = JsonText.writer().beginObject();
		for (name in rows.keys())
			out.name(name).strings(rows.stringArray(name, []));
		return out.endObject().toString();
	}

	static function schemaPathFor(moduleOutput:String):String
		return Paths.withoutExtension(moduleOutput) + ".schema.hxon";

	/** The record `generate` published at `path`, or null when there is none or it cannot be read. */
	static function readRecord(path:String):Null<GenerationRecord> {
		if (!HostFiles.exists(path))
			return null;
		try {
			var record = ManifestObject.parseJson(HostFiles.readText(path), path);
			return {
				dependencies: record.stringArray("dependencies", []),
				signature: record.requiredString("signature"),
				output: record.requiredString("output"),
				schema: record.optionalNullableString("schema")
			};
		} catch (_:Exception) {
			return null;
		}
	}

	static function diagnostics(text:String, project:String, style:String):Void {
		var pattern = Regex.compile("^(.+):(\\d+):(\\d+): (error|warning): (.*)$").unwrap();
		var seen:Map<String, Bool> = [];
		for (row in text.split("\n")) {
			var line = row.trim();
			var found = pattern.find(line);
			if (found == null) {
				if (line != "")
					Console.writeError(line + "\n");
				continue;
			}
			var path = Paths.normalize(HostFiles.fullPath(found.group(1) ?? "")),
				number = NumberText.parseIntPrefix(found.group(2)) ?? 0;
			var column = NumberText.parseIntPrefix(found.group(3)) ?? 0,
				warning = found.group(4) == "warning",
				message = found.group(5) ?? "";
			var base = Paths.addTrailingSlash(Paths.normalize(project)),
				name = path.startsWith(base) ? path.removePrefix(base) : path;
			var code = warning ? DiagnosticCode.SHADER_WARNING : DiagnosticCode.SHADER_ERROR,
				label = style == "short" ? code : (warning ? "warning" : "error") + '[$code]';
			if (message.contains("non-opaque uniforms outside a block"))
				message = "Declare numeric uniforms inside a layout(std140, binding=N) uniform block";
			if (message.contains("'#version'"))
				message = "Remove #version. The shader tool sets the version for each target.";
			var rendered = '$name:${number < 1 ? 1 : number}:${column < 1 ? 1 : column}: $label: $message';
			if (seen.exists(rendered))
				continue;
			seen.set(rendered, true);
			Console.writeError(rendered + "\n");
			if (style == "full" && number > 0 && HostFiles.exists(path)) {
				var source = HostFiles.readText(path).split("\n");
				if (number <= source.length) {
					Console.writeError(' $number | ${source[number - 1]}\n');
					Console.writeError(' ${(" ").repeat('$number'.byteLength())} | ${"^".padStart(column < 1 ? 1 : column, " ")}\n');
				}
			}
		}
	}

	static function shaderDriver(home:String):String {
		var driver = HashLinkPath.executable(home, "nkgpu-shaders");
		if (!HostFiles.exists(driver) || HostFiles.isDirectory(driver))
			throw new UsageError("Missing nkgpu-shaders. Use a host SDK or build nkgpu-shaders for the host.");
		return driver;
	}

	public static function pinnedCompiler(home:String):String
		return resolveCompiler(shaderDriver(home));

	static function resolveCompiler(driver:String):String {
		var result = ProcessRunner.capture(driver, ["--print-compiler"]);
		if (result.status != 0)
			throw new UsageError(result.output.trim());
		return Paths.normalize(result.output.trim());
	}

	static function fingerprint(key:String, files:Array<String>):Null<String> {
		var parts = [key];
		for (path in files) {
			if (!HostFiles.exists(path))
				return null;
			parts.push(path);
			parts.push(digest(path));
		}
		return Sha256.digest(std.bytes.Bytes.ofString(JsonText.strings(parts))).toHex();
	}

	static function digest(path:String):String
		return Sha256.digest(HostFiles.readBytes(path)).toHex();

	static function unique(path:String):String
		return AtomicFile.uniqueTemp(path, "work");

	static function publish(path:String, text:String):Void {
		if (HostFiles.exists(path) && HostFiles.readText(path) == text)
			return;
		AtomicFile.writeText(path, text);
	}

	static function lines(values:Array<String>):String {
		std.Comparison.sort(values);
		return [for (value in values) value + "\n"].join("");
	}

	static function removeWork(directory:String):Void {
		for (entry in HostFiles.readDirectory(directory))
			HostFiles.deleteFile(Paths.join([directory, entry]));
		HostFiles.deleteDirectory(directory);
	}
}
