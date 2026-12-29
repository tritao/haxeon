import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.core.UnresolvedNameKind;

class MissingImportMain {
	static function main():Void {
		for (fixture in [
			{
				body: "var value:Widget;",
				code: "E1020",
				kind: UnresolvedNameKind.WantedType,
				name: "Widget",
				message: 'Unknown type "Widget"',
				imports: ["first.Controls.Widget", "second.Widget"]
			},
			{
				body: "var value = new Widget();",
				code: "E2001",
				kind: UnresolvedNameKind.WantedModule,
				name: "Widget",
				message: 'Missing module "Widget"',
				imports: ["first.Controls.Widget", "second.Widget"]
			},
			{
				body: "var value = Bytes;",
				code: "E1005",
				kind: UnresolvedNameKind.WantedVariable,
				name: "Bytes",
				message: 'Unknown variable "Bytes"',
				imports: ["haxe.io.Bytes", "hl.Bytes", "std.bytes.Bytes"]
			},
			{
				body: "var value:NoSuchType;",
				code: "E1020",
				kind: UnresolvedNameKind.WantedType,
				name: "NoSuchType",
				message: 'Unknown type "NoSuchType"',
				imports: []
			}
		]) {
			var compiler = new Compiler("stdlib");
			compiler.update("first/Controls.hx", "package first; class Controls {} class Widget {}");
			compiler.update("second/Widget.hx", "package second; class Widget {}");
			compiler.update("hidden/Widget.hx", "package hidden; private class Widget {}");
			compiler.update("Main.hx", 'function main():Int { ${fixture.body} return 0; }');
			var failure:Null<CompileError> = null;
			try compiler.compile("Main") catch (error:CompileError) failure = error;
			if (failure == null || failure.diagnostic.code != fixture.code
				|| failure.diagnostic.message != fixture.message)
				throw 'Unexpected diagnostic for ${fixture.body}: $failure';
			var unresolved = failure.diagnostic.unresolvedName;
			if (unresolved == null || unresolved.kind != fixture.kind || unresolved.name != fixture.name)
				throw 'Unexpected unresolved name for ${fixture.body}: $unresolved';
			if (compiler.modules.exists("haxe.io.Bytes") || compiler.modules.exists("hl.Bytes"))
				throw "The import search retained a standard-library candidate";
			// A missing module is reported at the name, not at the start of the file.
			if (fixture.code == "E2001"
				&& failure.diagnostic.span.start != failure.diagnostic.span.file.text.utf8Bytes().indexOf(fixture.name))
				throw 'Diagnostic for ${fixture.body} is not at "${fixture.name}": ${failure.diagnostic.format()}';
			var lines = failure.formatAll().split("\n");
			if (lines[0] != failure.diagnostic.format() || lines.slice(1).join("\n")
				!= [for (path in fixture.imports) '  help: import $path;'].join("\n"))
				throw 'Unexpected import suggestions for ${fixture.body}: ${failure.formatAll()}';
		}
		// Without an import, a module sees a module's own type in its package or any package around it, the nearest first, as in
		// Haxe; a type declared beside a module's own is named through an import or its module (`Controls.Widget`). That holds in
		// the root package too, whose types declared beside a module's own have simple names for paths.
		for (fixture in ([
			{
				module: "first.Panel",
				source: "package first; class Panel { public static function make():Int return Widget.size; }",
				missing: "first.Controls.Widget"
			},
			{
				module: "first.Panel",
				source: "package first; class Panel { public static function make():Int return Controls.Widget.size; }",
				missing: null
			},
			{
				module: "first.Panel",
				source: "package first; import first.Controls.Widget; class Panel { public static function make():Int return Widget.size; }",
				missing: null
			},
			{
				module: "first.inner.Panel",
				source: "package first.inner; class Panel { public static function make():Int return Item.size; }",
				missing: null
			},
			{
				module: "first.inner.Panel",
				source: "package first.inner; class Panel { public static function make():Int return Widget.size; }",
				missing: "first.Controls.Widget"
			},
			{
				module: "second.Panel",
				source: "package second; class Panel { public static function make():Int return Widget.size; }",
				missing: "first.Controls.Widget"
			},
			{
				module: "Panel",
				source: "class Panel { public static function make():Int return Gadget.size; }",
				missing: "Tools.Gadget"
			},
			{
				module: "first.Panel",
				source: "package first; class Panel { public static function make():Int return Gadget.size; }",
				missing: "Tools.Gadget"
			},
			{
				module: "Panel",
				source: "class Panel { public static function make():Gadget return null; }",
				missing: "Tools.Gadget"
			}
		]:Array<{
			module:String,
			source:String,
			missing:Null<String>
		}>)) {
			var compiler = new Compiler("stdlib");
			compiler.update("first/Controls.hx",
				"package first; class Controls {} class Widget { public static final size = 1; }");
			compiler.update("first/Item.hx", "package first; class Item { public static final size = 2; }");
			compiler.update("Tools.hx", "class Tools {} class Gadget { public static final size = 3; }");
			compiler.update(fixture.module.split(".").join("/") + ".hx", fixture.source);
			compiler.update("Main.hx",
				'import first.Controls; import first.Item; import Tools; import ${fixture.module}; function main():Int return Panel.make();');
			var failure:Null<CompileError> = null;
			try compiler.compile("Main") catch (error:CompileError) failure = error;
			var missing = fixture.missing;
			if (missing != null) {
				if (failure == null || !failure.formatAll().contains('help: import $missing;'))
					throw 'A type that needs an import was visible from ${fixture.module}, or the import was not suggested: ${failure == null ? null : failure.formatAll()}';
			} else if (failure != null)
				throw 'A visible type was not found from ${fixture.module}: ${failure.formatAll()}';
		}
		// Whether a name resolves does not depend on what else the build loaded: a type a module of the package declares beside
		// its own stays unseen across builds, and a module of that name is found once it exists, as a fresh build finds it.
		var compiler = new Compiler("stdlib");
		compiler.update("first/Controls.hx",
			"package first; class Controls {} class Widget { public static final size = 1; }");
		compiler.update("first/Panel.hx",
			"package first; class Panel { public static function make():Int return Widget.size; }");
		compiler.update("Main.hx",
			"import first.Controls; import first.Panel; function main():Int return Panel.make();");
		for (_ in 0...2) {
			var failure:Null<CompileError> = null;
			try compiler.compile("Main") catch (error:CompileError) failure = error;
			if (failure == null)
				throw "A type declared beside another module's own type was visible without an import";
		}
		compiler.update("first/Widget.hx", "package first; class Widget { public static final size = 2; }");
		compiler.update("first/Controls.hx", "package first; class Controls {}");
		compiler.compile("Main");
		// An imported enum's constructor keeps its name in an expression though a root module the build loads declares a type of
		// that name beside its own, which this module does not see.
		var compiler = new Compiler("stdlib");
		compiler.update("Tools.hx",
			"class Tools { public function new() {} } class Circle { public function new() {} }");
		compiler.update("pack/Shape.hx", "package pack; enum Shape { Circle(r:Int); Square; }");
		compiler.update("Main.hx", "import pack.Shape;\n\nfunction main():Int {\n\tvar tools = new Tools();\n"
			+ "\tvar shape:Shape = Circle(3);\n\treturn tools == null ? 0 : switch shape {\n\t\tcase Circle(r): r;\n"
			+ "\t\tcase Square: 0;\n\t}\n}\n");
		compiler.compile("Main");
		// A type declared beside its module's own is named through the module: its declaration path names no module, whether or
		// not the module is loaded, and a private one is never suggested.
		var compiler = new Compiler("stdlib");
		compiler.update("first/Controls.hx",
			"package first; class Controls {} class Widget {} private interface Face {}");
		compiler.update("Main.hx",
			"import first.Controls;\n\nfunction main():Int {\n\tvar widget:first.Widget = null;\n"
			+ "\treturn widget == null ? 0 : 1;\n}\n");
		var failure:Null<CompileError> = null;
		try compiler.compile("Main") catch (error:CompileError) failure = error;
		if (failure == null || failure.diagnostic.message != 'Unknown type "first.Widget"')
			throw 'A declaration path through no module resolved: ${failure == null ? null : failure.formatAll()}';
		// In the module that declares it, the path names that declaration, as in Haxe: in a type position, a constructor call
		// and a static call, for a private type too.
		compiler.update("first/Controls.hx",
			"package first; class Controls { public static function make():first.Widget return new first.Widget(); "
			+ "public static function hidden():first.Secret return first.Secret.value(); } "
			+ "class Widget { public function new() {} } private class Secret { public static function value() "
			+ "return new Secret(); function new() {} }");
		compiler.update("Main.hx", "import first.Controls;\n\nfunction main():Int\n\treturn Controls.make() == null "
			+ "|| Controls.hidden() == null ? 1 : 0;\n");
		compiler.compile("Main");
		compiler.update("Main.hx", "class Main implements Face {}\n\nfunction main():Int\n\treturn 0;\n");
		var failure:Null<CompileError> = null;
		try compiler.compile("Main") catch (error:CompileError) failure = error;
		if (failure == null || failure.formatAll().contains("help: import"))
			throw 'A private interface was suggested as an import: ${failure == null ? null : failure.formatAll()}';
		// A C type named without its interface's import, by the name its projection renames, is offered by its Haxe name, at
		// the line that names it.
		var compiler = new Compiler("stdlib");
		compiler.addFfiProjection("geometry.hxmap", '{"interface":"Geometry","typeNames":{"geo_point":"Point"}}');
		compiler.addFfiInterface("geometry.hxi", 'interface Geometry @target("portable-abi64") @library("geometry") { '
			+ 'extern fn geo_translate(point: ptr<geo_point>, dx: f64, dy: f64) -> void; struct geo_point { x: f64; y: f64; } }');
		compiler.update("Main.hx", "function main():Int {\n\tvar point = new geo_point();\n\treturn 0;\n}\n");
		var failure:Null<CompileError> = null;
		try compiler.compile("Main") catch (error:CompileError) failure = error;
		if (failure == null || failure.diagnostic.message != 'Missing module "geo_point"'
			|| failure.diagnostic.span.file.lineColumnAt(failure.diagnostic.span.start).line != 2
			|| failure.formatAll().split("\n").slice(1).join("\n")
			!= '  help: the FFI interface Geometry names the C type "geo_point" Point\n  help: import Geometry.Point;')
			throw 'Unexpected diagnostic for an FFI C type named without its import: ${failure == null ? null : failure.formatAll()}';
		// The prelude's declarations live in `std` (ADR 0007, section 2): an import of the old root name names a module that
		// does not exist, which no fallback to the prelude hides.
		var compiler = new Compiler("stdlib");
		compiler.update("Main.hx", "import Equatable;\n\nfunction main():Int\n\treturn 0;\n");
		var failure:Null<CompileError> = null;
		try compiler.compile("Main") catch (error:CompileError) failure = error;
		if (failure == null || failure.diagnostic.code != "E2001"
			|| failure.diagnostic.message != 'Missing module "Equatable"'
			|| failure.formatAll().split("\n").slice(1).join("\n") != "  help: import std.Equatable;")
			throw 'Unexpected diagnostic for an import of the prelude\'s old root name: $failure';
	}
}
