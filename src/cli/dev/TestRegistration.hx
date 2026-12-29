package cli.dev;

import compiler.core.InternalError;
import compiler.core.Paths;
import project.ManifestSchema.ManifestObject;
import project.PackageManifest;
import sys.FileSystem;
import sys.io.File;

/** A tests project of a first-party package: a manifest under packages/NAME/tests, and the sources its source roots hold. */
private typedef PackageTests = {
	final manifest:String;
	final directory:String;
	final entry:Null<String>;
	final sources:Array<String>;
}

/**
 * `haxeon dev check-tests`: fails when a runnable test file under tests/ or a package's tests/ is run by nothing, so a new test cannot be added and silently
 * never run. The `test-registration` suite of tests/suites.txt runs it; tests/driver/TestCatalog.hx checks tests/programs the same way.
 *
 * The test files are the scripts (`.sh`, `.py`, `.ps1`), the `.hxml` entry files and the `*Main.hx` mains directly in a directory of
 * tests/, and tests/TestMain.hx. A file is run when what runs the tests names it: a suite command of tests/suites.txt, the test driver
 * (tests/driver, which the driver-default suite runs), a GitHub workflow, or a file one of those reaches in turn (a test script, a
 * helper script under scripts/, an hxml file, a test main, a source file beside the mains). A file names another by its file name
 * (`test-hot-reload.sh`, `hot-reload-test.hxml`) or, for Haxe, by its class name (`ModuleMain`), as a whole word.
 *
 * A package's tests project (packages/NAME/tests/haxeon.toml) is run when what runs the tests has `test --project packages/NAME`. Its
 * sources are then run when `haxeon test` starts them, being the entry or marking a function `@:test`, or when one of those names
 * them in turn. A project nested in a package's tests/ (packages/ui/tests/host-idle), a program with a `main`, is run by
 * `run --project` of its directory. Another `.hx` file under a package's tests/ (a compile fixture) is run when a runner names it or its directory.
 *
 * tests/unregistered.txt lists the files that are deliberately not run, each with its reason: helpers, manual tools, and tests that
 * fail today or need what CI does not have. A listed file that something runs, or that does not exist, is an error too, so the list
 * cannot go stale.
 */
class TestRegistration {
	static final SCRIPT_EXTENSIONS = ["sh", "py", "ps1", "hxml"];

	public static function run(arguments:Array<String>, home:String):Int {
		if (arguments.length != 0) {
			Sys.stderr().writeString("Usage: haxeon dev check-tests\n");
			return 2;
		}
		var tests = testFiles(home), excluded = readExclusions(home), problems = [];
		var runners = roots(home);
		var reached = reach(home, runners, carriers(home, tests), excluded);
		for (path in reached.keys())
			if (!excluded.exists(path))
				runners.push({path: path, text: content(home, path)});
		var packageTests = reachPackageTests(home, runners, excluded, reached);
		for (path in tests)
			if (!reached.exists(path) && !excluded.exists(path))
				problems.push('$path is run by no suite, test driver case or workflow: register it, or list it with its reason in '
					+ 'tests/unregistered.txt');
		for (path in packageTests)
			if (!reached.exists(path) && !excluded.exists(path))
				problems.push(isManifest(path)
					? '$path: no suite or workflow runs this tests project: add a suite with `haxeon test '
					+ '--project ${projectName(path)}`, or list it with its reason in tests/unregistered.txt'
					: '$path is run by nothing: mark '
					+ 'its tests @:test, name it from a test that runs, or list it with its reason in tests/unregistered.txt');
		var isTest = [for (path in tests.concat(packageTests)) path => true];
		for (path => _ in excluded) {
			if (!isTest.exists(path))
				problems.push('tests/unregistered.txt lists $path, which is not a test file (or does not exist)');
			else if (reached.exists(path))
				problems.push('tests/unregistered.txt lists $path, but ${reached.get(path)} runs it: remove it from the list');
		}
		problems.sort(Reflect.compare);
		for (problem in problems)
			Sys.stderr().writeString('FAIL: $problem\n');
		if (problems.length > 0)
			return 1;
		var count = 0;
		for (_ in excluded)
			count++;
		Sys.println('PASS: ${tests.length + packageTests.length - count} test files under tests/ and packages/*/tests/ are run by a suite, '
			+ 'the test driver or a workflow; $count more are listed in tests/unregistered.txt');
		return 0;
	}

	/** The runnable test files, relative to the checkout. */
	static function testFiles(home:String):Array<String> {
		var result = [];
		for (directory in [""].concat(directories(home, "tests")))
			for (name in FileSystem.readDirectory(Paths.join([home, "tests", directory]))) {
				var relative = directory == "" ? 'tests/$name' : 'tests/$directory/$name';
				if (FileSystem.isDirectory(Paths.join([home, relative])))
					continue;
				var extension = Paths.extension(name);
				if (directory == "" ? name == "TestMain.hx" : (SCRIPT_EXTENSIONS.indexOf(extension) >= 0
					|| StringTools.endsWith(name, "Main.hx")))
					result.push(relative);
			}
		result.sort(Reflect.compare);
		return result;
	}

	/** What runs the tests: the suite commands, the test driver and the workflows. */
	static function roots(home:String):Array<{path:String, text:String}> {
		var suites = Paths.join([home, "tests", "suites.txt"]);
		var result = [
			{
				path: "tests/suites.txt",
				text: [for (suite in SuiteManifest.parse(suites)) suite.command].join("\n")
			}
		];
		for (path in files(home, "tests/driver").concat(files(home, ".github/workflows")))
			result.push({path: path, text: File.getContent(Paths.join([home, path]))});
		return result;
	}

	/**
	 * The files that carry a reference on when something reaches them: the test files, the other files beside them (sources a main
	 * calls, helper scripts) and the scripts under scripts/ and packages' tools/. Program and fixture sources run no tests.
	 */
	static function carriers(home:String, tests:Array<String>):Array<String> {
		var result = tests.copy(), seen = [for (path in tests) path => true];
		for (directory in directories(home, "tests"))
			if (["driver", "programs", "fixtures"].indexOf(directory) < 0)
				for (path in files(home, 'tests/$directory'))
					if (!seen.exists(path))
						result.push(path);
		var pending = ["scripts"].concat([for (name in directories(home, "packages")) 'packages/$name/tools']);
		while (pending.length > 0) {
			var directory = pending.pop();
			if (directory == null || !FileSystem.exists(Paths.join([home, directory])))
				continue;
			result = result.concat(files(home, directory));
			for (name in directories(home, directory))
				pending.push('$directory/$name');
		}
		return result;
	}

	/**
	 * Every carrier the roots reach, transitively, with the file that first named it. An excluded file can be reached (and is then
	 * reported as stale), but what it names is not run on its account.
	 */
	static function reach(home:String, roots:Array<{path:String, text:String}>, carriers:Array<String>,
			excluded:Map<String, String>):Map<String, String> {
		var byName = new Map<String, Array<String>>();
		for (path in carriers) {
			var name = Paths.withoutDirectory(path);
			if (Paths.extension(name) == "hx")
				name = Paths.withoutExtension(name);
			var named = byName.get(name);
			if (named == null)
				byName.set(name, named = []);
			named.push(path);
		}
		var reached = new Map<String, String>(), queue = roots.copy();
		while (true) {
			var source = queue.shift();
			if (source == null)
				break;
			for (word in words(source.text))
				for (path in byName.get(word) ?? [])
					if (path != source.path && !reached.exists(path)) {
						reached.set(path, source.path);
						if (!excluded.exists(path))
							queue.push({path: path, text: content(home, path)});
					}
		}
		return reached;
	}

	/**
	 * The test files of the packages: the manifests of their tests projects and the `.hx` files. Adds those the runners run to
	 * `reached`; the sources of a project nothing runs are left out, as its manifest stands for them.
	 */
	static function reachPackageTests(home:String, runners:Array<{path:String, text:String}>,
			excluded:Map<String, String>,
			reached:Map<String, String>):Array<String> {
		var run = new Map<String, String>(), named = new Map<String, String>();
		for (runner in runners) {
			for (project in testedProjects(runner.text))
				if (!run.exists(project))
					run.set(project, runner.path);
			for (word in words(runner.text))
				if (!named.exists(word))
					named.set(word, runner.path);
		}
		var result:Array<String> = [],
			owned = new Map<String, Bool>(),
			all:Array<String> = [];
		for (name in directories(home, "packages"))
			all = all.concat(packageFiles(home, 'packages/$name/tests'));
		for (path in all) {
			if (!isManifest(path))
				continue;
			var tests = packageProject(home, path, all),
				runner = run.get(projectName(path)) ?? run.get(tests.directory);
			result.push(path);
			for (source in tests.sources)
				owned.set(source, true);
			if (runner == null)
				continue;
			reached.set(path, runner);
			result = result.concat(tests.sources);
			reachSources(home, tests, excluded, reached);
		}
		for (path in all) {
			if (isManifest(path) || owned.exists(path))
				continue;
			var runner = named.get(moduleName(path)) ?? named.get(Paths.withoutDirectory(Paths.directory(path)));
			result.push(path);
			if (runner != null)
				reached.set(path, runner);
		}
		return result;
	}

	/** Adds the sources of a project `haxeon test` runs to `reached`: its entry, or its `@:test` modules, and what they name. */
	static function reachSources(home:String, tests:PackageTests, excluded:Map<String, String>,
			reached:Map<String, String>):Void {
		var byName = new Map<String, Array<String>>(),
			queue:Array<String> = [],
			entry = tests.entry,
			marked = ~/@:test\b/;
		for (path in tests.sources) {
			var name = moduleName(path), named = byName.get(name);
			if (named == null)
				byName.set(name, named = []);
			named.push(path);
			if (entry == null
				? marked.match(content(home, path)) : StringTools.endsWith(path, '/${entry.split(".").join("/")}.hx')) {
				reached.set(path, tests.manifest);
				queue.push(path);
			}
		}
		while (true) {
			var source = queue.shift();
			if (source == null)
				break;
			if (excluded.exists(source))
				continue;
			for (word in words(content(home, source)))
				for (path in byName.get(word) ?? [])
					if (!reached.exists(path)) {
						reached.set(path, source);
						queue.push(path);
					}
		}
	}

	static function packageProject(home:String, manifest:String, files:Array<String>):PackageTests {
		var directory = Paths.directory(manifest),
			fields = ManifestObject.of(PackageManifest.decode(manifest, File.getContent(Paths.join([home, manifest]))),
				manifest),
			roots = [
				for (root in fields.stringArray("sourceRoots", ["src"]))
					Paths.addTrailingSlash(Paths.normalize('$directory/$root'))
			];
		return {
			manifest: manifest,
			directory: directory,
			entry: fields.optionalNullableString("entry"),
			sources: files.filter(path -> !isManifest(path) && Lambda.exists(roots,
				root -> StringTools.startsWith(path, root)))
		};
	}

	static function isManifest(path:String):Bool
		return Paths.withoutDirectory(path) == PackageManifest.TOML_NAME;

	static function moduleName(path:String):String
		return Paths.withoutDirectory(Paths.withoutExtension(path));

	/** What `haxeon test --project` calls a tests project: the package for its tests/, a nested project's own directory. */
	static function projectName(manifest:String):String {
		var directory = Paths.directory(manifest);
		return ~/^packages\/[^\/]+\/tests$/.match(directory) ? Paths.directory(directory) : directory;
	}

	/**
	 * The packages/ directories a text runs `test --project` on, and the projects nested in a package's tests/ it runs `run --project`
	 * on, which are programs that check something in their `main`.
	 */
	static function testedProjects(text:String):Array<String> {
		var result:Array<String> = [],
			pattern = ~/\b(test|run)[ \t]+--project[ =]["']?[^ \t\r\n"';]*?(packages\/[A-Za-z0-9_\/.-]+)/,
			position = 0;
		while (pattern.matchSub(text, position)) {
			var matched = pattern.matchedPos();
			position = matched.pos + matched.len;
			var project = Paths.removeTrailingSlashes(pattern.matched(2));
			if (pattern.matched(1) == "test" || ~/^packages\/[^\/]+\/tests\/./.match(project))
				result.push(project);
		}
		return result;
	}

	/** The manifests and `.hx` files below a directory, without what builds write there. */
	static function packageFiles(home:String, directory:String):Array<String> {
		var result = files(home, directory).filter(path -> Paths.extension(path) == "hx" || isManifest(path));
		for (name in directories(home, directory))
			if (name != "build" && name != "out" && !StringTools.startsWith(name, "."))
				result = result.concat(packageFiles(home, '$directory/$name'));
		return result;
	}

	/** The words of a text a file can be named by: `a/b/test-x.sh.` gives `test-x.sh`, `test-x` and `sh`; `ModuleMain.run` gives both. */
	static function words(text:String):Array<String> {
		var result = [], pattern = ~/[A-Za-z0-9_.-]+/, position = 0;
		while (pattern.matchSub(text, position)) {
			var word = pattern.matched(0), matched = pattern.matchedPos();
			position = matched.pos + matched.len;
			while (StringTools.endsWith(word, "."))
				word = word.removeSuffix(".");
			result.push(word);
			if (word.contains("."))
				for (part in word.split("."))
					result.push(part);
		}
		return result;
	}

	/** A binary or unreadable file names nothing. */
	static function content(home:String, path:String):String {
		try {
			var bytes = File.getBytes(Paths.join([home, path]));
			for (index in 0...bytes.length)
				if (bytes.get(index) == 0)
					return "";
			return bytes.toString();
		} catch (_:haxe.Exception) {
			return "";
		}
	}

	/**
	 * tests/unregistered.txt: `<path> <reason>` lines, `#` comments; the reason is required. Groups (helpers, manual tools, tests not
	 * run) are comment headers.
	 */
	static function readExclusions(home:String):Map<String, String> {
		var result = new Map<String, String>(), number = 0;
		for (raw in File.getContent(Paths.join([home, "tests", "unregistered.txt"])).split("\n")) {
			number++;
			var line = StringTools.trim(raw);
			if (line == "" || StringTools.startsWith(line, "#"))
				continue;
			var space = ~/\s/;
			if (!space.match(line) || StringTools.trim(space.matchedRight()) == "")
				throw new InternalError('tests/unregistered.txt:$number: expected <path> <reason>');
			var path = space.matchedLeft();
			if (result.exists(path))
				throw new InternalError('tests/unregistered.txt:$number: $path is listed twice');
			result.set(path, StringTools.trim(space.matchedRight()));
		}
		return result;
	}

	static function directories(home:String, directory:String):Array<String> {
		var absolute = Paths.join([home, directory]);
		if (!FileSystem.exists(absolute))
			return [];
		var result = [
			for (name in FileSystem.readDirectory(absolute))
				if (FileSystem.isDirectory(Paths.join([absolute, name])) && name != "__pycache__") name
		];
		result.sort(Reflect.compare);
		return result;
	}

	static function files(home:String, directory:String):Array<String> {
		var absolute = Paths.join([home, directory]);
		if (!FileSystem.exists(absolute))
			return [];
		var result = [
			for (name in FileSystem.readDirectory(absolute))
				if (!FileSystem.isDirectory(Paths.join([absolute, name]))) '$directory/$name'
		];
		result.sort(Reflect.compare);
		return result;
	}
}
