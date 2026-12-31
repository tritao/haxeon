package lint;

import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Paths;
import compiler.modules.ModuleReachability;
import compiler.modules.PackageSourceRoot;
import lint.SharedLint.LintMember;
import lint.SharedLint.LintSource;
import platform.HostFiles;
import platform.Target;
import platform.TargetLayout;
import project.ModuleBoundary;
import project.PackageManifest;
import project.ProjectDiscovery;
import project.ResolvedPackage;
import project.ResolvedProject;

/**
 * Rule `boundaries` of `haxeon lint`: checks the `[[boundaries]]` of a haxeon.toml (`project.ModuleBoundary`) against the module
 * graph of its project, typed as `haxeon check` types it for the manifest's target, with no code generated. The roots of every
 * boundary of the project are analyzed together, once.
 */
class BoundaryLint {
	/** Checks each of `manifests`, printing what breaks its boundaries, and returns 1 when anything does. */
	public static function run(manifests:Array<String>, base:String, stdlib:String):Int {
		var status = 0;
		for (manifest in manifests) {
			var path = Paths.normalize(Paths.isAbsolute(manifest) ? manifest : Paths.join([base, manifest]));
			for (finding in find(path, stdlib)) {
				var directory = Paths.addTrailingSlash(Paths.normalize(base));
				println('${path.startsWith(directory) ? path.removePrefix(directory) : path}: $finding');
				status = 1;
			}
		}
		return status;
	}

	/** What breaks the boundaries of the manifest at `path`, and why its program could not be read when it could not. */
	public static function find(path:String, stdlib:String):Array<String> {
		var boundaries = PackageManifest.parseBoundaries(path, HostFiles.readText(path));
		if (boundaries.length == 0)
			return [];
		var project = ProjectDiscovery.resolve(path, null, false, null, false),
			target = Target.parse(project.manifest.target),
			layout = new TargetLayout(BuildEnvironment.ofProject(project, BuildProfile.Debug, target)),
			member = new LintMember(project.manifest.packageName, project, layout,
				inputs -> sources(project, inputs.packageRoots));
		// What a `package.*` root ranges over: the modules of the project and its dependencies, not the standard library's.
		var known = member.modules.copy(), findings:Array<String> = [];
		var checked:Array<{boundary:ModuleBoundary, roots:Array<String>}> = [], all:Array<String> = [];
		for (boundary in boundaries) {
			var named = boundary.rootModules(known);
			for (pattern in named.unmatched)
				findings.push('boundary "${boundary.name}": root $pattern matches no module of the project');
			checked.push({boundary: boundary, roots: named.roots});
			for (root in named.roots)
				if (all.indexOf(root) < 0)
					all.push(root);
		}
		if (all.length == 0)
			return findings;
		var compiler = member.compiler(stdlib), dependencies:Map<String, Array<String>> = [];
		try {
			compiler.analyze(ModuleReachability.NO_ENTRY, null, {
				requireEntry: false,
				roots: all,
				indexSemantics: false,
				fastCheck: true
			});
			for (name => state in compiler.modules)
				dependencies.set(name, state.dependencies);
		} catch (error:CompileError) {
			// A program that does not type has no graph to vouch for.
			findings.push('cannot check boundaries: $error');
			compiler.close();
			return findings;
		}
		compiler.close();
		for (entry in checked)
			findings = findings.concat(entry.boundary.check(entry.roots, dependencies));
		return findings;
	}

	/** The `.hx` sources of the project and of the packages it depends on, as the compiler names their modules. */
	static function sources(project:ResolvedProject,
			packageRoots:Array<project.CompilerInputs.PackageSourceRoot>):Array<LintSource> {
		var result:Array<LintSource> = [], seen:Map<String, Bool> = [];
		function add(pkg:ResolvedPackage, isRoot:Bool):Void {
			for (source in pkg.sources) {
				if (!source.endsWith(".hx") || source.endsWith("/import.hx") || !HostFiles.exists(source))
					continue;
				var path = LintMember.canonicalPath(source);
				if (seen.exists(path))
					continue;
				seen.set(path, true);
				var info = TypedLint.projectFileInfo(path, pkg, isRoot, packageRoots, project.manifest.entry);
				result.push({
					path: path,
					relPath: info.relPath,
					source: info.source,
					module: info.module,
					dependency: !isRoot
				});
			}
		}
		add(project.rootPackage, true);
		for (pkg in project.packages.packages)
			add(pkg, false);
		return result;
	}
}
