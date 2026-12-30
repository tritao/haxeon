import compiler.core.Paths;
import compiler.formatter.FormatToken.FormatTokenTools;
import lint.ClassViewLint;
import lint.LintCommand;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.FileTree;

/**
 * `haxeon lint --only class-view` names each class that implements `View`, `ScopedView`, `Component` or `Stateful`, by
 * name or package path and among other interfaces. It leaves structs, interfaces extending them, classes implementing
 * other interfaces, and a file that turns the rule off. The rule is opt-in and has no fix.
 */
class LintClassViewMain {
	static function main():Void {
		var reported = names([
			"class Plain implements View {}",
			"private class Scoped implements haxeon.ui.core.ScopedView {}",
			"class Counter implements Observable implements Component {}",
			"class Holder<T:Equatable> implements Stateful<Holder<T>> {}",
			"internal class Panel extends Base implements Disposable implements View {}"
		]);
		expect(reported, [
			"Plain View",
			"Scoped haxeon.ui.core.ScopedView",
			"Counter Component",
			"Holder Stateful",
			"Panel View"
		]);
		var kept = names([
			"struct Label implements View implements Equatable {}",
			"interface Screen extends View {}",
			"class Model implements Observable {}",
			"class Preview implements Reviewable {}",
			"class Base {}",
			"// class Commented implements View {}",
			"var text = \"class Quoted implements View\";"
		]);
		expect(kept, []);

		var base = Paths.join([HostFiles.absolutePath("out"), "lint-class-view-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		var path = Paths.join([base, "Label.hx"]);
		HostFiles.writeText(path, "class Label implements View {}\n");
		if (LintCommand.run(["--only", "class-view", path]) != 1)
			throw "lint did not report a class description";
		if (LintCommand.run([path]) != 0)
			throw "the opt-in rule ran without --only";
		var refused = try {
			LintCommand.run(["--fix", "--only", "class-view", path]);
			false;
		} catch (_:compiler.core.InternalError) true;
		if (!refused)
			throw "lint --fix accepted a rule that has no fix";
		var off = Paths.join([base, "Off.hx"]);
		HostFiles.writeText(off, "// @lint:off class-view: the subject of this test\nclass Off implements View {}\n");
		if (LintCommand.run(["--only", "class-view", off]) != 0)
			throw "lint reported a class in a file that turns the rule off";
		FileTree.removeAll(base).unwrap();
		println("PASS: lint names the classes that implement a description interface, and leaves the rest");
	}

	static function names(lines:Array<String>):Array<String>
		return [
			for (found in ClassViewLint.find(FormatTokenTools.code("Test.hx", lines.join("\n") + "\n")))
				'${found.name} ${found.implemented}'
		];

	static function expect(actual:Array<String>, expected:Array<String>):Void
		if (actual.join(", ") != expected.join(", "))
			throw 'found [${actual.join(", ")}], expected [${expected.join(", ")}]';
}
