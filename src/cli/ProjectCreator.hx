package cli;

import std.text.StringBuilder;
import compiler.core.Paths;
import compiler.core.UsageError;
import haxe.io.Bytes;
import platform.ProcessRunner;
import platform.ProcessStatus;
import project.PackageManifest;
import project.PackageManifest.AppManifest;
import project.ResolvedProject;
import project.Sdk;
import std.crypto.Sha256;
import std.fs.TempDir;
import sys.FileSystem;
import sys.io.File;

private typedef CreateOptions = {
	final directory:String;
	final template:String;
	final platforms:Null<Array<String>>;
	final org:String;
	final eject:Bool;
	final updateRunner:Bool;
}

private typedef RenderedFile = {
	final relative:String;
	final bytes:Bytes;
	final binary:Bool;
	final executable:Bool;
}

/**
 * `haxeon create DIRECTORY [--template app|console|package|native-package] [--platforms LIST] [--org PREFIX]`
 * `haxeon create DIRECTORY --eject [PLATFORM[,...]]`
 * `haxeon create DIRECTORY --update-runner [--platforms LIST]`
 *
 * Makes a project from a template in the SDK's templates (`Sdk.templates`, templates/README.md), or, in a directory
 * that has some of it, adds the files it lacks and leaves every file there as it is. Apps use SDK-managed runners by
 * default (materialized under `build/generated/<platform>/runner/` on build); `--eject` copies runner projects into
 * `<platform>/` for customization, and `--update-runner` updates ejected runners in place while preserving user edits
 * (docs/design/PROJECT_BUILDS.md).
 */
class ProjectCreator {
	public static final TEMPLATES = ["app", "console", "package", "native-package"];

	public static function run(arguments:Array<String>, home:String):Int {
		var options = parse(arguments),
			templateDirectory = Paths.join([Sdk.templates(home), options.template]);
		if (!FileSystem.exists(templateDirectory))
			throw new UsageError('This Haxeon has no "${options.template}" template ($templateDirectory)');
		var target = FileSystem.absolutePath(options.directory),
			packageName = Paths.withoutDirectory(Paths.removeTrailingSlashes(Paths.normalize(target)));
		if (!isPackageName(packageName))
			throw new UsageError('"$packageName" cannot name a package: use letters, digits, "-" and "_", starting with a letter');
		var existing = FileSystem.exists(target) ? PackageManifest.find(target) : null;
		if (options.eject)
			return ejectRunners(options, target, existing, templateDirectory);
		if (options.updateRunner)
			return updateRunners(options, target, existing, templateDirectory);
		if (existing != null && options.platforms != null)
			throw new UsageError('Adding platforms to an existing project is not supported yet; edit [app].platforms in $existing');
		// An existing app keeps its platforms; a new one takes --platforms, or every platform the template has a runner for, so
		// a project made on one machine builds on the others as it is.
		var existingApp = existing == null ? null : PackageManifest.parse(existing, File.getContent(existing)).app,
			platforms = existingApp != null ? existingApp.platforms : options.platforms == null
				? runnerPlatforms(templateDirectory) : options.platforms,
			values = templateValues(packageName, options.org, platforms);
		// The template's runners are its platforms (docs/design/PROJECT_BUILDS.md): an app for one it has none for could not build.
		if (existingApp == null && options.template == "app")
			for (platform in platforms)
				if (!FileSystem.exists(Paths.join([templateDirectory, platform])))
					throw new UsageError('The app template has no $platform runner yet, so an app cannot build for $platform; it has: '
						+ runnerPlatforms(templateDirectory).join(", "));
		var created:Array<String> = [], kept:Array<String> = [];
		// Apps use SDK-managed runners by default, so platform runner directories are skipped unless --eject is requested.
		copy(templateDirectory, target, "", values, created, kept, options.template == "app");
		var shown = options.directory == "." ? "this directory" : options.directory;
		if (created.length == 0) {
			Sys.println('Nothing to add: $shown already has every file of the ${options.template} template');
			return 0;
		}
		var kind = switch options.template {
			case "app": "an app";
			case "console": "a console program";
			case "package": "a package";
			case "native-package": "a native package";
			case _: options.template;
		};
		Sys.println('Created $kind in $shown: ${created.join(", ")}');
		if (kept.length > 0)
			Sys.println('Kept as they are: ${kept.join(", ")}');
		Sys.println("Next:");
		if (options.directory != ".")
			Sys.println('  cd ${options.directory}');
		if (options.template == "package" || options.template == "native-package") {
			Sys.println("  haxeon test --project tests");
		} else if (options.template == "console" || platforms.contains(AppRunner.hostPlatform())) {
			Sys.println("  haxeon run");
			if (options.template == "app") {
				Sys.println("  haxeon run --watch             (edit src/Main.hx while it runs)");
				Sys.println("  haxeon create . --eject        (optional: copy platform runners to customize)");
			}
		} else if (platforms.contains("android")) {
			Sys.println("  haxeon build --target android");
			Sys.println("  haxeon run --target android --watch");
		} else if (platforms.contains("web")) {
			Sys.println("  haxeon build --target wasm32");
		}
		return 0;
	}

	/**
	 * Materializes the SDK-managed runner for `platform` into `destination`, writing only files whose contents changed so
	 * CMake and Gradle timestamps stay stable across incremental builds.
	 */
	public static function materializeRunner(project:ResolvedProject, app:AppManifest, home:String, platform:String,
			destination:String):Void {
		var templateDirectory = Paths.join([Sdk.templates(home), "app"]),
			platformSource = Paths.join([templateDirectory, platform]);
		if (!FileSystem.exists(platformSource))
			throw new UsageError('The app template has no $platform runner; it has: '
				+ runnerPlatforms(templateDirectory).join(", "));
		var values = appTemplateValues(project.rootPackage.name, app),
			rendered = renderRunnerFiles(platformSource, platform, values);
		for (file in rendered) {
			var to = Paths.join([destination, file.relative]);
			if (!FileSystem.exists(to) || File.getBytes(to).compare(file.bytes) != 0) {
				FileSystem.createDirectory(Paths.directory(to));
				File.saveBytes(to, file.bytes);
				if (file.executable && Sys.systemName() != "Windows")
					if (ProcessStatus.run("chmod", ["+x", to]) != 0)
						throw new UsageError('Could not make $to executable');
			}
		}
	}

	static function templateValues(packageName:String, org:String, platforms:Array<String>):Map<String, String>
		return [
			"package" => packageName,
			"c_name" => identifierPart(packageName),
			"name" => displayName(packageName),
			"id" => org + "." + identifierPart(packageName),
			"platforms" => "[" + [for (platform in platforms) '"$platform"'].join(", ") + "]",
			// The major and minor version the runner finds the SDK at (find_package(Haxeon 0.3)).
			"haxeon_version" => project.PackageCompatibility.CURRENT_HAXEON.split(".").slice(0, 2).join("."),
			"runner_version" => Std.string(AppRunner.RUNNER_VERSION)
		];

	static function appTemplateValues(packageName:String, app:AppManifest):Map<String, String> {
		var values = templateValues(packageName, "com.example", app.platforms);
		values.set("name", app.name);
		values.set("id", app.id);
		return values;
	}

	/** Ejects one or more platform runners into `<project>/<platform>/` with `.haxeon-runner-manifest`. */
	static function ejectRunners(options:CreateOptions, target:String, existing:Null<String>,
			templateDirectory:String):Int {
		var resolved = requireAppManifest(options, existing, "--eject"),
			app = resolved.app,
			platforms = options.platforms != null ? options.platforms : app.platforms;
		for (platform in platforms)
			if (!FileSystem.exists(Paths.join([templateDirectory, platform])))
				throw new UsageError('The app template has no $platform runner; it has: '
					+ runnerPlatforms(templateDirectory).join(", "));
		var values = appTemplateValues(resolved.packageName, app),
			created:Array<String> = [],
			kept:Array<String> = [];
		for (platform in platforms) {
			var platformSource = Paths.join([templateDirectory, platform]),
				destination = Paths.join([target, platform]),
				rendered = renderRunnerFiles(platformSource, platform, values);
			for (file in rendered) {
				var to = Paths.join([destination, file.relative]),
					shown = platform + "/" + file.relative;
				if (FileSystem.exists(to)) {
					kept.push(shown);
					continue;
				}
				FileSystem.createDirectory(Paths.directory(to));
				File.saveBytes(to, file.bytes);
				if (file.executable && Sys.systemName() != "Windows")
					if (ProcessStatus.run("chmod", ["+x", to]) != 0)
						throw new UsageError('Could not make $shown executable');
				created.push(shown);
			}
			writeRunnerManifest(destination, rendered);
		}
		if (created.length > 0)
			Sys.println('Ejected runner files: ${created.join(", ")}');
		else
			Sys.println('All requested runner files already exist in ${options.directory}');
		if (kept.length > 0)
			Sys.println('Kept existing files: ${kept.join(", ")}');
		Sys.println("Customize them as needed. Update later with `haxeon create . --update-runner`, "
			+ "or delete a platform directory to revert to the SDK-managed runner.");
		return 0;
	}

	/**
	 * Updates ejected runner directories in place: missing template files are created, files unmodified since ejection
	 * (matching `.haxeon-runner-manifest`) are updated silently, and user-modified files are preserved with a diff printed
	 * against the new template.
	 */
	static function updateRunners(options:CreateOptions, target:String, existing:Null<String>,
			templateDirectory:String):Int {
		var resolved = requireAppManifest(options, existing, "--update-runner"),
			app = resolved.app;
		var platforms:Array<String>;
		if (options.platforms != null) {
			platforms = options.platforms;
			for (platform in platforms) {
				if (!FileSystem.exists(Paths.join([templateDirectory, platform])))
					throw new UsageError('The app template has no $platform runner; it has: '
						+ runnerPlatforms(templateDirectory).join(", "));
				if (!FileSystem.exists(Paths.join([target, platform])))
					throw new UsageError('No ejected $platform runner in ${options.directory}; '
						+ 'SDK-managed runners update automatically (or run `haxeon create . --eject $platform`)');
			}
		} else {
			platforms = [
				for (platform in app.platforms)
					if (FileSystem.exists(Paths.join([target, platform]))) platform
			];
			if (platforms.length == 0) {
				Sys.println('No ejected runners in ${options.directory}; SDK-managed runners update automatically.');
				return 0;
			}
		}
		var values = appTemplateValues(resolved.packageName, app),
			added:Array<String> = [],
			updated:Array<String> = [],
			conflicts:Array<{shown:String, dest:String, bytes:Bytes, binary:Bool}> = [];
		for (platform in platforms) {
			var platformSource = Paths.join([templateDirectory, platform]),
				destination = Paths.join([target, platform]),
				recorded = readRunnerManifest(destination),
				rendered = renderRunnerFiles(platformSource, platform, values);
			for (file in rendered) {
				var to = Paths.join([destination, file.relative]),
					shown = platform + "/" + file.relative;
				if (file.relative == AppRunner.RUNNER_VERSION_FILE) {
					FileSystem.createDirectory(Paths.directory(to));
					File.saveBytes(to, file.bytes);
					continue;
				}
				if (!FileSystem.exists(to)) {
					FileSystem.createDirectory(Paths.directory(to));
					File.saveBytes(to, file.bytes);
					if (file.executable && Sys.systemName() != "Windows")
						if (ProcessStatus.run("chmod", ["+x", to]) != 0)
							throw new UsageError('Could not make $shown executable');
					added.push(shown);
					continue;
				}
				var newSha = Sha256.digest(file.bytes).toHex(),
					currentSha = Sha256.digest(File.getBytes(to)).toHex();
				if (currentSha == newSha)
					continue;
				var recordedSha = recorded.get(file.relative);
				if (recordedSha != null && currentSha == recordedSha) {
					File.saveBytes(to, file.bytes);
					if (file.executable && Sys.systemName() != "Windows")
						if (ProcessStatus.run("chmod", ["+x", to]) != 0)
							throw new UsageError('Could not make $shown executable');
					updated.push(shown);
				} else {
					conflicts.push({
						shown: shown,
						dest: to,
						bytes: file.bytes,
						binary: file.binary
					});
				}
			}
			writeRunnerManifest(destination, rendered);
		}
		if (added.length > 0)
			Sys.println('Added runner files: ${added.join(", ")}');
		if (updated.length > 0)
			Sys.println('Updated runner files in place: ${updated.join(", ")}');
		if (conflicts.length > 0) {
			Sys.println('Preserved modified runner files (review changes from the SDK template):');
			for (conflict in conflicts)
				showTemplateDiff(target, conflict.shown, conflict.dest, conflict.bytes, conflict.binary);
		}
		if (added.length == 0 && updated.length == 0 && conflicts.length == 0)
			Sys.println('Runners are already up to date (${platforms.join(", ")}).');
		return 0;
	}

	static function requireAppManifest(options:CreateOptions, existing:Null<String>,
			flag:String):{
				packageName:String,
				app:AppManifest
			} {
		if (options.template != "app")
			throw new UsageError('Option "$flag" is for apps');
		if (existing == null)
			throw new UsageError('Option "$flag" requires an existing app project in ${options.directory}');
		var manifest = PackageManifest.parse(existing, File.getContent(existing)),
			app = manifest.app;
		if (app == null)
			throw new UsageError('Project in ${options.directory} is not an app: it has no [app] section');
		return {packageName: manifest.packageName, app: app};
	}

	static function showTemplateDiff(projectRoot:String, shown:String, currentPath:String, templateBytes:Bytes,
			binary:Bool):Void {
		Sys.println('  $shown');
		if (binary) {
			Sys.println('    (binary file differs from the current SDK template)');
			return;
		}
		var scratch = switch TempDir.create("haxeon-runner-diff-") {
			case Ok(dir): dir;
			case Err(error):
				Sys.println('    (differs from the current SDK template; no scratch directory for a diff: ${error.describe()})');
				return;
		}
		defer scratch.dispose();
		var templatePath = scratch.path.join(Paths.withoutDirectory(currentPath)).toString();
		try {
			File.saveBytes(templatePath, templateBytes);
			ProcessRunner.run("git", ["diff", "--no-index", "--", currentPath, templatePath], projectRoot, new Map(),
				true);
		} catch (_:Exception) {
			Sys.println('    (differs from the current SDK template; install git to display a unified diff)');
		}
	}

	static function renderRunnerFiles(platformSource:String, platform:String,
			values:Map<String, String>):Array<RenderedFile> {
		var result:Array<RenderedFile> = [];
		function collect(source:String, relative:String):Void {
			var names = FileSystem.readDirectory(source);
			names.sort(Reflect.compare);
			for (name in names) {
				var from = Paths.join([source, name]),
					targetName = StringTools.endsWith(name, ".template") ? name.removeSuffix(".template") : name,
					rel = relative == "" ? targetName : relative + "/" + targetName;
				if (FileSystem.isDirectory(from)) {
					collect(from, rel);
					continue;
				}
				var binary = Paths.extension(name) == "jar",
					bytes = binary ? File.getBytes(from) : Bytes.ofString(fill(File.getContent(from), values,
						platform + "/" + rel));
				result.push({
					relative: rel,
					bytes: bytes,
					binary: binary,
					executable: platform == "android" && rel == "gradlew"
				});
			}
		}
		collect(platformSource, "");
		return result;
	}

	static function writeRunnerManifest(directory:String, rendered:Array<RenderedFile>):Void {
		var lines:Array<String> = [];
		for (file in rendered) {
			if (file.relative == AppRunner.RUNNER_VERSION_FILE || file.relative == AppRunner.RUNNER_MANIFEST_FILE)
				continue;
			lines.push(Sha256.digest(file.bytes).toHex() + "  " + file.relative);
		}
		FileSystem.createDirectory(directory);
		File.saveContent(Paths.join([directory, AppRunner.RUNNER_MANIFEST_FILE]), lines.join("\n") + "\n");
	}

	static function readRunnerManifest(directory:String):Map<String, String> {
		var result = new Map<String, String>(),
			path = Paths.join([directory, AppRunner.RUNNER_MANIFEST_FILE]);
		if (!FileSystem.exists(path))
			return result;
		for (line in File.getContent(path).split("\n")) {
			var trimmed = StringTools.trim(line);
			if (trimmed == "")
				continue;
			var parts = trimmed.splitOnce("  ");
			if (parts != null && !parts.before.isEmpty())
				result.set(parts.after, parts.before);
		}
		return result;
	}

	static function parse(arguments:Array<String>):CreateOptions {
		var directory:Null<String> = null,
			template = "app",
			platforms:Null<Array<String>> = null,
			org = "com.example",
			eject = false,
			updateRunner = false;
		var index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++], name = argument, value:Null<String> = null;
			var parts = argument.splitOnce("=");
			if (StringTools.startsWith(argument, "--") && parts != null) {
				name = parts.before;
				value = parts.after;
			}
			// -t is --template's short spelling, as dart create -t spells it.
			if (name == "-t")
				name = "--template";
			switch name {
				case "--eject":
					eject = true;
					if (value != null) {
						platforms = parsePlatformList(value);
					} else if (index < arguments.length && isPlatformList(arguments[index])) {
						platforms = parsePlatformList(arguments[index++]);
					}
				case "--update-runner":
					if (value != null)
						throw new UsageError('Option "--update-runner" takes no value');
					updateRunner = true;
				case "--template" | "--platforms" | "--org":
					if (value == null) {
						if (index >= arguments.length)
							throw new UsageError('Option "$name" requires a value');
						value = arguments[index++];
					}
					switch name {
						case "--template":
							if (TEMPLATES.indexOf(value) < 0)
								throw new UsageError('Unknown template "$value". Valid: ${TEMPLATES.join(", ")}');
							template = value;
						case "--platforms":
							platforms = parsePlatformList(value);
						case _:
							if (!isOrg(value))
								throw new UsageError('Option "--org" takes a reverse-domain prefix, such as "com.example"');
							org = value;
					}
				case _ if (StringTools.startsWith(argument, "-")):
					throw new UsageError('Unknown create option "$argument"');
				case _ if (directory == null):
					directory = argument;
				case _:
					throw new UsageError('Unexpected create argument "$argument"');
			}
		}
		if (directory == null)
			throw new UsageError("haxeon create needs a directory: haxeon create my_app, or haxeon create . for this one");
		if (eject && updateRunner)
			throw new UsageError('Options "--eject" and "--update-runner" cannot be combined');
		if (template != "app" && platforms != null)
			throw new UsageError('Option "--platforms" is for apps; template "$template" has no platforms');
		return {
			directory: directory,
			template: template,
			platforms: platforms,
			org: org,
			eject: eject,
			updateRunner: updateRunner
		};
	}

	static function isPlatformList(value:String):Bool {
		if (value == "" || StringTools.startsWith(value, "-"))
			return false;
		for (part in value.split(","))
			if (AppManifest.PLATFORMS.indexOf(StringTools.trim(part)) < 0)
				return false;
		return true;
	}

	static function parsePlatformList(value:String):Array<String> {
		var result = [for (platform in value.split(",")) StringTools.trim(platform)];
		for (platform in result)
			if (AppManifest.PLATFORMS.indexOf(platform) < 0)
				throw new UsageError('Unknown platform "$platform". Valid: ${AppManifest.PLATFORMS.join(", ")}');
		return result;
	}

	/** Copies the template's files that `target` lacks, replacing placeholders; a file `target` has is kept as it is. */
	static function copy(source:String, target:String, relative:String, values:Map<String, String>,
			created:Array<String>, kept:Array<String>, skipRunners:Bool):Void {
		var names = FileSystem.readDirectory(source);
		names.sort(Reflect.compare);
		for (name in names) {
			var from = Paths.join([source, name]),
				targetName = StringTools.endsWith(name, ".template") ? name.removeSuffix(".template") : name,
				to = Paths.join([target, targetName]),
				shown = relative == "" ? targetName : relative + "/" + targetName;
			if (FileSystem.isDirectory(from)) {
				// App runner directories are SDK-managed by default; copy them only when the user runs --eject.
				if (skipRunners && relative == "" && AppManifest.PLATFORMS.indexOf(name) >= 0)
					continue;
				copy(from, to, shown, values, created, kept, skipRunners);
				continue;
			}
			if (FileSystem.exists(to)) {
				kept.push(shown);
				continue;
			}
			FileSystem.createDirectory(Paths.directory(to));
			if (Paths.extension(name) == "jar")
				File.copy(from, to);
			else
				File.saveContent(to, fill(File.getContent(from), values, shown));
			created.push(shown);
		}
	}

	/**
	 * `text` with each `{{NAME}}` replaced by its value; a placeholder with no value is an error in the template. In an
	 * HTML `file` the values are escaped, so a name with `<` or `&` stays text.
	 */
	static function fill(text:String, values:Map<String, String>, file:String):String {
		var result = new StringBuilder(),
			position = text.startIndex(),
			html = StringTools.endsWith(file, ".html") || StringTools.endsWith(file, ".html.template");
		while (true) {
			var start = text.find("{{", position);
			if (start == null)
				break;
			var end = text.find("}}", start);
			if (end == null)
				break;
			var key = text.slice(text.indexAfter(text.indexAfter(start)), end), value = values.get(key);
			if (value == null)
				throw new UsageError('Template file $file has an unknown placeholder {{$key}}');
			result.append(text.slice(position, start));
			result.append(html ? StringTools.htmlEscape(value, true) : value);
			position = text.indexAfter(text.indexAfter(end));
		}
		result.append(text.slice(position));
		return result.toString();
	}

	/** The platforms whose runner directories `templateDirectory` has, by name. */
	static function runnerPlatforms(templateDirectory:String):Array<String> {
		var names = [
			for (name in FileSystem.readDirectory(templateDirectory))
				if (AppManifest.PLATFORMS.indexOf(name) >= 0 && FileSystem.isDirectory(Paths.join([
					templateDirectory,
					name
				]))) name
		];
		names.sort(Reflect.compare);
		return names;
	}

	/** `my_app` and `my-app` as "My App". */
	static function displayName(packageName:String):String
		return [
			for (word in ~/[-_]+/g.split(packageName))
				if (!word.isEmpty()) word.slice(word.startIndex(), word.indexAfter(word.startIndex())).toUpperCase()
				+ word.slice(word.indexAfter(word.startIndex()))
		].join(" ");

	/** The package name as the last part of an identifier: `my-app` as `my_app`. */
	static function identifierPart(packageName:String):String
		return packageName.split("-").join("_").toLowerCase();

	static function isPackageName(name:String):Bool
		return ~/^[A-Za-z][A-Za-z0-9_-]*$/.match(name);

	static function isOrg(org:String):Bool
		return ~/^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)*$/.match(org);
}
