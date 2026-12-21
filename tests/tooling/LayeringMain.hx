import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint --only layering` checks a workspace's units against the `layering` policy of its workspace file. The fixture is a
 * clean workspace, three layered libraries (low, mid, high), an application-only library and an application, and each case
 * changes it to break one check, or the policy itself.
 */
class LayeringMain {
	static final POLICY = '"layering":{"layers":[["low","app"],["mid"],["high*"]],"applicationOnly":["umbrella"]}';
	static final TOML_POLICY =
		'[layering]\nlayers = [\n  ["low", "app"],\n  ["mid"],\n  ["high*"],\n]\napplicationOnly = ["umbrella"]\n';

	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-layering-" + Std.random(0x7fffffff)]);
		expect(base, "clean", _ -> {}, []);
		expect(base, "a dependency on a higher layer", root -> {
			library(root, "mid", ["low", "high"]);
		}, ["mid/haxeon.toml:6: mid (layer 2) depends on high (layer 3), a higher layer"]);
		expect(base, "an import that reaches a higher layer through an unconstrained unit", root -> {
			library(root, "bridge", ["high"]);
			library(root, "low", ["bridge"]);
			source(root, "low", "low/Low.hx", "package low;\n\n#if never\nimport high.High;\n#end\n\nclass Low {}\n");
		}, [
			"low/src/low/Low.hx:4: low (layer 1) imports high.High from high (layer 3), a higher layer",
			"low/src/low/Low.hx:4: low imports high.High from high, which it does not declare as a dependency"
		]);
		expect(base, "an import of a dependency's dependency", root -> {
			source(root, "high", "high/High.hx", "package high;\n\nimport mid.Mid;\nimport low.*;\n\nclass High {}\n");
		}, ["high/src/high/High.hx:4: high imports low.* from low, which it does not declare as a dependency"]);
		expect(base, "a full name in code", root -> {
			library(root, "bridge", ["high"]);
			library(root, "low", ["bridge"]);
			source(root, "low", "low/Low.hx",
				"package low;\n\nclass Low {\n\tstatic var text = \"high.High\";\n\t// high.High\n"
				+ "\tstatic function make(value:Dynamic):Any\n\t\treturn [new high.High(), value.high.High];\n}\n");
		}, [
			"low/src/low/Low.hx:7: low (layer 1) names high.High from high (layer 3), a higher layer",
			"low/src/low/Low.hx:7: low names high.High from high, which it does not declare as a dependency"
		]);
		expect(base, "a package two libraries define", root -> {
			source(root, "high", "low/Extra.hx", "package low;\n\nclass Extra {}\n");
		}, ["low/src/low/Low.hx:1: package low is split across high (${root}/high/haxeon.toml), low (${root}/low/haxeon.toml)"]);
		expect(base, "access to a unit outside the closure", root -> {
			source(root, "low", "low/Low.hx",
				"package low;\n\n@:access(mid.Mid, low.Sibling)\n@:allow(high.High) class Low {}\n");
		}, [
			"low/src/low/Low.hx:3: @:access(mid.Mid) in low names mid, which low does not depend on",
			"low/src/low/Low.hx:4: @:allow(high.High) in low names high, which low does not depend on"
		]);
		expect(base, "a library on an application-only unit", root -> {
			library(root, "high", ["mid", "umbrella"]);
		}, ["high/haxeon.toml:6: library high depends on umbrella, which only applications may depend on: declare the units it uses"]);
		expectError(base, "a stale policy name", '"layering":{"layers":[["low"],["ghost"]]}',
			'"ghost" matches no unit');
		expectError(base, "a unit in two layers", '"layering":{"layers":[["low"],["lo*"]]}',
			"is in layer 1 and layer 2");
		// Verify TOML workspace and TOML policy files work identically.
		expectToml(base, "clean-toml", _ -> {}, []);
		expectToml(base, "higher-layer-toml", root -> {
			library(root, "mid", ["low", "high"]);
		}, ["mid/haxeon.toml:6: mid (layer 2) depends on high (layer 3), a higher layer"]);
		FileTree.remove(base);
		Sys.println("PASS: lint layering reports each check on its broken workspace and nothing on the clean one");
	}

	static function expectToml(base:String, name:String, change:String->Void, expected:Array<String>):Void {
		var root = fixture(base, name, POLICY);
		write(root, "demo.workspace.toml",
			'version = 1\n\n$TOML_POLICY\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n');
		write(root, "policy.toml", TOML_POLICY);
		change(root);
		var expanded = [for (line in expected) Path.join([root, StringTools.replace(line, "$" + "{root}", root)])];
		var ws = Path.join([root, "demo.workspace.toml"]);
		var foundEmbedded = cli.lint.LayeringLint.check(ws, ws);
		if (foundEmbedded.join("\n") != expanded.join("\n"))
			throw 'layering TOML embedded, $name: expected\n${expanded.join("\n")}\nfound\n${foundEmbedded.join("\n")}';
		var foundSeparate = cli.lint.LayeringLint.check(ws, Path.join([root, "policy.toml"]));
		if (foundSeparate.join("\n") != expanded.join("\n"))
			throw 'layering TOML policy, $name: expected\n${expanded.join("\n")}\nfound\n${foundSeparate.join("\n")}';
	}

	static function expect(base:String, name:String, change:String->Void, expected:Array<String>):Void {
		var root = fixture(base, name, POLICY);
		change(root);
		var expanded = [for (line in expected) Path.join([root, StringTools.replace(line, "$" + "{root}", root)])];
		var found = cli.lint.LayeringLint.check(Path.join([root, "workspace.json"]),
			Path.join([root, "workspace.json"]));
		if (found.join("\n") != expanded.join("\n"))
			throw 'layering, $name: expected\n${expanded.join("\n")}\nfound\n${found.join("\n")}';
	}

	static function expectError(base:String, name:String, policy:String, message:String):Void {
		var root = fixture(base, name, policy), workspace = Path.join([root, "workspace.json"]);
		var error = try {
			cli.lint.LayeringLint.check(workspace, workspace);
			null;
		} catch (error:compiler.core.InternalError) error.message;
		if (error == null || error.indexOf(message) < 0)
			throw 'layering, $name: expected an error saying "$message", got $error';
	}

	/** The clean workspace, in its own directory. */
	static function fixture(base:String, name:String, policy:String):String {
		var root = Path.join([base, StringTools.replace(name, " ", "-")]);
		library(root, "low", []);
		source(root, "low", "low/Low.hx", "package low;\n\n@:access(Sibling) class Low {}\n");
		source(root, "low", "low/Sibling.hx", "package low;\n\nclass Sibling {}\n");
		library(root, "mid", ["low"]);
		source(root, "mid", "mid/Mid.hx", "package mid;\n\nimport low.Low;\n\nclass Mid {}\n");
		library(root, "high", ["mid"]);
		source(root, "high", "high/High.hx",
			"package high;\n\nimport mid.Mid;\n\n@:allow(low.Low, mid.Mid) class High {}\n");
		library(root, "umbrella", ["high"]);
		source(root, "umbrella", "umbrella/Umbrella.hx", "package umbrella;\n\nclass Umbrella {}\n");
		write(root, "app/haxeon.toml",
			'version = 1\nentry = "app.Main"\n\n[package]\nname = "app"\n\n[dependencies]\numbrella = { path = "../umbrella" }\n');
		source(root, "app", "app/Main.hx",
			"package app;\n\nimport high.High;\nimport low.Low;\n\nfunction main() {}\n");
		// A program's sources may share a library's package: a test beside its subject.
		source(root, "app", "mid/MidCheck.hx", "package mid;\n\n@:access(high.High) class MidCheck {}\n");
		write(root, "workspace.json", '{"version":1,"projects":[{"path":"app/haxeon.toml","name":"app"}],$policy}');
		return root;
	}

	/** A library manifest, one dependency a line so that a finding names its line. */
	static function library(root:String, name:String, dependencies:Array<String>):Void {
		var lines = [for (dependency in dependencies) '$dependency = { path = "../$dependency" }'];
		write(root, '$name/haxeon.toml',
			'version = 1\n[package]\nname = "$name"\n[dependencies]\n${lines.join("\n")}\n');
	}

	static function source(root:String, unit:String, relative:String, text:String):Void
		write(root, '$unit/src/$relative', text);

	static function write(root:String, relative:String, text:String):Void {
		var path = Path.join([root, relative]);
		FileSystem.createDirectory(Path.directory(path));
		File.saveContent(path, text);
	}
}
