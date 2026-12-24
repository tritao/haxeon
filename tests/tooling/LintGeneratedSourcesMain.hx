import cli.lint.TypedLint;
import haxe.Json;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * `TypedLint` materializes `[[generate]]` source outputs declared by a project and its transitive path dependencies
 * (fingerprint-cached) and includes their generated source roots, so packages importing generated `hxon-schema` modules
 * type cleanly without a prior `haxeon build` or `haxeon check`, still catch typed lint violations, and regenerate when
 * the schema input changes.
 */
class LintGeneratedSourcesMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-generated-sources-" + Std.random(0x7fffffff)]),
			repoRoot = FileSystem.fullPath("."),
			exprPkg = Path.join([repoRoot, "packages", "expression"]),
			docPkg = Path.join([repoRoot, "packages", "document"]),
			schemaPkg = Path.join([repoRoot, "packages", "schema"]),
			libDir = Path.join([base, "schemalib"]),
			appDir = Path.join([base, "app"]);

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
				'haxeon-expression = { path = ${Json.stringify(exprPkg)} }',
				'haxeon-document = { path = ${Json.stringify(docPkg)} }',
				'haxeon-schema = { path = ${Json.stringify(schemaPkg)} }',
				'',
				'[[generate]]',
				'kind = "hxon-schema"',
				'input = "schemas/part.schema.hxon"',
				'package = "schemalib.gen"',
				'name = "LibHxonSchema"',
				''
			].join("\n"));

			// Consumer library (no entry point) declaring its own prefixed [[generate]] hxon-schema and depending on schemalib.
			var appSchemaPath = Path.join([appDir, "schemas/doc.schema.hxon"]);
			write(appDir, "schemas/doc.schema.hxon", [
				'schema "doc" {',
				'  block "doc" {',
				'    labels = 1',
				'    field "title" { type = "String" default = "Untitled" }',
				'  }',
				'}',
				''
			].join("\n"));
			var docPath = Path.join([appDir, "src/app/DocView.hx"]);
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
				'haxeon-expression = { path = ${Json.stringify(exprPkg)} }',
				'haxeon-document = { path = ${Json.stringify(docPkg)} }',
				'haxeon-schema = { path = ${Json.stringify(schemaPkg)} }',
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
			if (!StringTools.startsWith(first.lines[0], expectedPrefix))
				throw 'Expected finding starting with "$expectedPrefix", got "${first.lines[0]}"';

			var appGenHx = Path.join([appDir, "build/host/generators/app/AppHxonSchema/src/app/gen/AppHxonSchema.hx"]),
				appStamp = Path.join([appDir, "build/host/generators/app/AppHxonSchema/input.sha256"]),
				libGenHx = Path.join([
					appDir,
					"build/host/generators/schemalib/LibHxonSchema/src/schemalib/gen/LibHxonSchema.hx"
				]),
				libStamp = Path.join([appDir, "build/host/generators/schemalib/LibHxonSchema/input.sha256"]);
			for (path in [appGenHx, appStamp, libGenHx, libStamp])
				if (!FileSystem.exists(path))
					throw 'Expected materialized generator artifact "$path" to exist';

			// 2. Warm run: fingerprint cache hit leaves generated files and stamps untouched.
			var appDigestBefore = File.getContent(appStamp),
				libDigestBefore = File.getContent(libStamp),
				appMtimeBefore = FileSystem.stat(appGenHx).mtime.getTime();
			var second = TypedLint.find("no-typedef-mutation", [docPath], "/");
			if (second.failed || second.lines.length != 1)
				throw 'Expected warm lint run to match cold run, got failed=${second.failed}:\n${second.lines.join("\n")}';
			if (File.getContent(appStamp) != appDigestBefore || File.getContent(libStamp) != libDigestBefore)
				throw 'Expected fingerprint stamps to stay unchanged on warm run';
			if (FileSystem.stat(appGenHx).mtime.getTime() != appMtimeBefore)
				throw 'Expected warm run not to rewrite AppHxonSchema.hx';

			// 3. Schema edit invalidates the fingerprint, regenerates AppHxonSchema.hx, and types the new field cleanly.
			File.saveContent(appSchemaPath, [
				'schema "doc" {',
				'  block "doc" {',
				'    labels = 1',
				'    field "title" { type = "String" default = "Untitled" }',
				'    field "revision" { type = "Int" default = 1 }',
				'  }',
				'}',
				''
			].join("\n"));
			File.saveContent(docPath, [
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
			if (third.lines.length != 1 || !StringTools.startsWith(third.lines[0], expectedPrefix))
				throw 'Expected 1 finding after schema edit, got:\n${third.lines.join("\n")}';
			if (File.getContent(appStamp) == appDigestBefore)
				throw 'Expected AppHxonSchema fingerprint stamp to update after schema edit';

			Sys.println("PASS: TypedLint materializes own and transitive [[generate]] sources and caches by fingerprint");
		}
			catch (error:Dynamic) {
			removeTree(base);
			throw error;
		}
		removeTree(base);
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Path.join([base, path]);
		FileSystem.createDirectory(Path.directory(full));
		File.saveContent(full, content);
	}

	static function removeTree(path:String):Void {
		if (!FileSystem.exists(path))
			return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path))
				removeTree(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else {
			FileSystem.deleteFile(path);
		}
	}
}
