import build.BuildEnvironment;
import build.BuildEnvironment.BuildProfile;
import compiler.core.DynamicJson;
import compiler.core.Paths;
import lint.TypedLint;
import platform.HostFiles;
import platform.Target;
import platform.TargetLayout;
import project.CompilerInputs;
import project.ProjectDiscovery;
import project.ResolvedProject;
import runtime.SystemRandom;
import runtime.ValueText;

/**
 * `TypedLint` materializes `[[generate]]` source outputs declared by a project and its transitive path dependencies
 * and includes their generated source roots, so packages importing generated `hxon-schema` modules
 * type cleanly without a prior `haxeon build` or `haxeon check`, still catch typed lint violations, and regenerate when
 * the schema input changes.
 */
class LintGeneratedSourcesMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"),
			"lint-generated-sources-" + SystemRandom.next(0x7fffffff)]),
			repoRoot = HostFiles.fullPath("."),
			exprPkg = Paths.join([repoRoot, "packages", "expression"]),
			docPkg = Paths.join([repoRoot, "packages", "document"]),
			schemaPkg = Paths.join([repoRoot, "packages", "schema"]),
			libDir = Paths.join([base, "schemalib"]),
			appDir = Paths.join([base, "app"]);

		try {
			// Transitive dependency library declaring its own [[generate]] hxon-schema (no entry point).
			write(libDir, "schemas/part.schema.hxon", [
				'schema "part" {',
				'  block "part" {',
				'    labels = 1',
				'    field "label" { type = "String" default = "Part" }',
				'  }',
				'}',
				''
			].join("\n"));
			write(libDir, "src/schemalib/PartHelper.hx", [
				'package schemalib;',
				'',
				'import schemalib.gen.LibHxonSchema.HxonPart;',
				'',
				'function labelOf(part:HxonPart):String',
				'	return part.label;',
				''
			].join("\n"));
			write(libDir, "haxeon.toml", [
				'version = 1',
				'sourceRoots = ["src"]',
				'scopeSourceRoots = false',
				'nullSafety = "strict"',
				'publish = false',
				'',
				'[package]',
				'name = "schemalib"',
				'',
				'[dependencies]',
				'haxeon-expression = { path = ${DynamicJson.stringify(exprPkg)} }',
				'haxeon-document = { path = ${DynamicJson.stringify(docPkg)} }',
				'haxeon-schema = { path = ${DynamicJson.stringify(schemaPkg)} }',
				'',
				'[[generate]]',
				'kind = "hxon-schema"',
				'input = "schemas/part.schema.hxon"',
				'package = "schemalib.gen"',
				'name = "LibHxonSchema"',
				''
			].join("\n"));

			// Consumer library (no entry point) declaring its own prefixed [[generate]] hxon-schema and depending on schemalib.
			var appSchemaPath = Paths.join([appDir, "schemas/doc.schema.hxon"]);
			write(appDir, "schemas/doc.schema.hxon", [
				'schema "doc" {',
				'  block "doc" {',
				'    labels = 1',
				'    field "title" { type = "String" default = "Untitled" }',
				'  }',
				'}',
				''
			].join("\n"));
			var docPath = Paths.join([appDir, "src/app/DocView.hx"]);
			write(appDir, "src/app/DocView.hx", [
				'package app;',
				'',
				'import app.gen.AppHxonSchema.GenDoc;',
				'import schemalib.gen.LibHxonSchema.HxonPart;',
				'',
				'typedef Scratch = {',
				'	count:Int',
				'}',
				'',
				'function summarize(doc:GenDoc, part:HxonPart, scratch:Scratch):String {',
				'	scratch.count = 1;',
				'	return doc.title + ":" + schemalib.PartHelper.labelOf(part);',
				'}',
				''
			].join("\n"));
			write(appDir, "haxeon.toml", [
				'version = 1',
				'sourceRoots = ["src"]',
				'scopeSourceRoots = false',
				'nullSafety = "strict"',
				'publish = false',
				'',
				'[package]',
				'name = "app"',
				'',
				'[dependencies]',
				'haxeon-expression = { path = ${DynamicJson.stringify(exprPkg)} }',
				'haxeon-document = { path = ${DynamicJson.stringify(docPkg)} }',
				'haxeon-schema = { path = ${DynamicJson.stringify(schemaPkg)} }',
				'schemalib = { path = "../schemalib" }',
				'',
				'[[generate]]',
				'kind = "hxon-schema"',
				'input = "schemas/doc.schema.hxon"',
				'package = "app.gen"',
				'name = "AppHxonSchema"',
				'prefix = "Gen"',
				''
			].join("\n"));

			// 1. Cold run (no prior build/ directory): types both own and transitive generated schemas and catches the violation.
			var first = TypedLint.find("no-typedef-mutation", [docPath], "/");
			if (first.failed)
				throw 'Expected DocView.hx to type cleanly with generated schemas, got failed=true:\n${first.lines.join("\n")}';
			if (first.lines.length != 1)
				throw 'Expected 1 no-typedef-mutation finding, got ${first.lines.length}:\n${first.lines.join("\n")}';
			var expectedPrefix = '$docPath:11: mutating field "count"';
			if (!first.lines[0].startsWith(expectedPrefix))
				throw 'Expected finding starting with "$expectedPrefix", got "${first.lines[0]}"';

			var generated = CompilerInputs.of(project(appDir), layoutOf(appDir)).generatedSources,
				paths = [for (source in generated) source.outputPath];
			if (paths.length != 2)
				throw 'Expected a module of the project and one of its dependency, got ${paths.join(", ")}';
			for (path in paths)
				if (!path.startsWith(Paths.join([appDir, "build/generators/"])) || !HostFiles.exists(path))
					throw 'Expected materialized generator artifact "$path" to exist in the project\'s build directory';
			var appGenHx = paths.find(path -> path.endsWith("/src/app/gen/AppHxonSchema.hx"));
			if (appGenHx == null)
				throw 'Expected AppHxonSchema.hx among ${paths.join(", ")}';

			// 2. Warm run: modules that are up to date are left untouched. A file that is replaced is another inode.
			var appModuleBefore = HostFiles.readText(appGenHx),
				appInodesBefore = inodes(paths);
			var second = TypedLint.find("no-typedef-mutation", [docPath], "/");
			if (second.failed || second.lines.length != 1)
				throw 'Expected warm lint run to match cold run, got failed=${second.failed}:\n${second.lines.join("\n")}';
			if (inodes(paths) != appInodesBefore)
				throw 'Expected warm run not to rewrite the generated modules';

			// 3. A schema edit regenerates AppHxonSchema.hx, and types the new field cleanly.
			HostFiles.writeText(appSchemaPath, [
				'schema "doc" {',
				'  block "doc" {',
				'    labels = 1',
				'    field "title" { type = "String" default = "Untitled" }',
				'    field "revision" { type = "Int" default = 1 }',
				'  }',
				'}',
				''
			].join("\n"));
			HostFiles.writeText(docPath, [
				'package app;',
				'',
				'import app.gen.AppHxonSchema.GenDoc;',
				'import schemalib.gen.LibHxonSchema.HxonPart;',
				'',
				'typedef Scratch = {',
				'	count:Int',
				'}',
				'',
				'function summarize(doc:GenDoc, part:HxonPart, scratch:Scratch):String {',
				'	scratch.count = doc.revision;',
				'	return doc.title + ":" + schemalib.PartHelper.labelOf(part);',
				'}',
				''
			].join("\n"));
			var third = TypedLint.find("no-typedef-mutation", [docPath], "/");
			if (third.failed)
				throw 'Expected DocView.hx to type cleanly after schema edit, got failed=true:\n${third.lines.join("\n")}';
			if (third.lines.length != 1 || !third.lines[0].startsWith(expectedPrefix))
				throw 'Expected 1 finding after schema edit, got:\n${third.lines.join("\n")}';
			if (HostFiles.readText(appGenHx) == appModuleBefore)
				throw 'Expected AppHxonSchema.hx to change after schema edit';

			println("PASS: TypedLint materializes own and transitive [[generate]] sources and rewrites only what changed");
		}
		catch (error:Dynamic) {
			removeTree(base);
			throw error;
		}
		removeTree(base);
	}

	static function project(directory:String):ResolvedProject
		return ProjectDiscovery.discover(Paths.join([directory, "haxeon.toml"]));

	static function layoutOf(directory:String):TargetLayout
		return new TargetLayout(BuildEnvironment.ofProject(project(directory), BuildProfile.Debug,
			Target.detectHost()));

	static function inodes(paths:Array<String>):String
		return [for (path in paths) ValueText.of(HostFiles.status(path).ino)].join(" ");

	static function write(base:String, path:String, content:String):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, content);
	}

	static function removeTree(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				removeTree(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else {
			HostFiles.deleteFile(path);
		}
	}
}
