package cli.live;

import build.AotCompiler;
import build.BuildSession;
import build.LiveEntryPoints;
import build.ProjectBuild;
import compiler.core.InternalError;
import compiler.core.JsonValues;
import compiler.core.Paths;
import compiler.core.ReportStyle;
import compiler.core.Source.SourceFile;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import platform.HostFiles;
import project.CompilerInputs;
import project.PackageManifest;
import project.ProjectDiscovery;
import project.ResolvedProject;
import project.Sdk;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/**
 * The live development host (`cli.live.LiveHost`) that `haxeon run --watch` runs an app in when it can host it
 * (`missingEntryPoints`): a module built with Haxeon from the compiler's sources, in the ordinary flavor or, under
 * `--profile`, the instrumented one, so a capture shows the host's polling and patching beside the app's calls. A release
 * ships both beside its VM (`AotCompiler.shipped`, which `haxeon dev package` builds with `build`), as it has no sources to
 * build them from; a checkout builds the one it needs.
 */
class LiveHostBuild {
	/** The name of a flavor's host beside the VM. */
	public static function name(instrument:Bool):String
		return instrument ? "haxeon-live-host-instrument.hl" : "haxeon-live-host.hl";

	/** The host to run: the one beside the SDK's VM while it is current, else one built from the SDK's checkout. */
	public static function program(home:String, jobs:Int, instrument:Bool, ?session:BuildSession,
			?style:ReportStyle):String {
		var shipped = AotCompiler.currentShipped(home, name(instrument), null,
			session == null ? null : session.digests);
		// Built once a watch: the build shares the session's file digests, but not its workers, which the watch keeps resident
		// (`BuildSession.workerPings`) for its rebuilds.
		return shipped != null ? shipped : build(home, jobs, instrument,
			session == null ? null : new BuildSession(session.digests), style);
	}

	/**
	 * Builds the host from the sources of the SDK's checkout, as a project of its own under the checkout's `out/live-host`, and
	 * returns the module.
	 */
	public static function build(home:String, jobs:Int, instrument:Bool, ?session:BuildSession,
			?style:ReportStyle):String {
		var source = Sdk.requireSource(home, "Building the live development host"),
			root = Paths.join([source, "out", "live-host"]),
			manifestPath = Paths.join([root, PackageManifest.TOML_NAME]),
			legacyManifestPath = Paths.join([root, PackageManifest.JSON_NAME]);
		HostFiles.createDirectory(root);
		if (HostFiles.exists(legacyManifestPath))
			HostFiles.deleteFile(legacyManifestPath);
		var manifest = PackageManifest.toToml(JsonObject.of([
			new JsonField("version", JsonValue.Integer(1)),
			new JsonField("package",
				JsonValue.Object(JsonObject.of([new JsonField("name", JsonValue.Text("haxeon-live-host"))]))),
			new JsonField("entry", JsonValue.Text("cli.live.LiveHost")),
			new JsonField("sourceRoots", JsonValues.strings([Paths.join([source, "src"])])),
			new JsonField("scopeSourceRoots", JsonValue.Bool(false)),
			new JsonField("target", JsonValue.Text("host")),
			new JsonField("outputDir", JsonValue.Text("build"))
		]));
		if (!HostFiles.exists(manifestPath) || HostFiles.readText(manifestPath) != manifest)
			HostFiles.writeText(manifestPath, manifest);
		var project = ProjectDiscovery.resolve(manifestPath),
			output = Paths.join([ProjectBuild.outputDirectory(project, instrument), "host", "live-host.hl"]);
		if (ProjectBuild.build(project, home, output, {
			jobs: jobs,
			instrument: instrument,
			session: session,
			style: style
		}) != 0)
			throw new InternalError("Could not build the live development host");
		return output;
	}

	/**
	 * The entry points the live host calls (`LiveEntryPoints.REQUIRED`) that the project's entry class does not declare as static
	 * functions; `haxeon run --watch` patches the app in the live host when none is missing, and relaunches it otherwise. They are
	 * read from the entry module's source, with no defines set, before anything is built; a module the source roots do not hold,
	 * or one that does not parse, is missing them all.
	 */
	public static function missingEntryPoints(project:ResolvedProject):Array<String> {
		var entry = project.manifest.entry, declared:Array<String> = [];
		if (entry != null) {
			var parts = entry.split("."),
				name = parts[parts.length - 1],
				path = CompilerInputs.resolveModuleFile(project.rootPackage, entry, true, entry);
			if (path != null) {
				try {
					var file = new SourceFile(path, HostFiles.readText(path)),
						program =
							new Parser(new Lexer(new SourceFile(path,
							ConditionalCompilation.process(file, [], false).text))
							.tokenize()).parseProgram();
					// A module's own functions are static functions of the class named like it.
					for (method in program.functions)
						declared.push(method.name);
					for (declaration in program.classes)
						if (declaration.name == name)
							for (method in declaration.methods)
								if (method.isStatic)
									declared.push(method.name);
				} catch (_:Exception)
					declared = [];
			}
		}
		return [for (point in LiveEntryPoints.REQUIRED) if (declared.indexOf(point) < 0) point];
	}
}
