using compiler.compilation.BackendArtifacts;
import compiler.Compiler;
import platform.HostFiles;
import std.process.Environment;

/** Compiles a minimal HXI program whose generated struct is retained in an object field. */
class HxiRetainedMain {
	static function main():Void {
		var output = Environment.arguments()[0],
			library = Environment.arguments()[1],
			compiler = new Compiler("stdlib");
		var target = Environment.variable("HAXEON_GC_BOUNDARY_TARGET");
		if (target == null)
			target = "x86_64-linux-gnu";
		compiler.addFfiInterface("retained.hxi",
			'interface FixtureRetained @target("$target") @library("$library") {\n'
			+ '\tstruct fixture_item { name: utf8; }\n'
			+ '\tstruct fixture_options { items: ptr<const<fixture_item>> @borrowed @length_field("item_count"); item_count: u32; paths: ptr<utf8> @borrowed @length_field("path_count"); path_count: u32; data: ptr<const<u8>> @borrowed @length_field("size"); size: u32; }\n'
			+ '\tstruct fixture_container { value: fixture_options; options: ptr<const<fixture_options>> @borrowed @length_field("count"); count: u32; }\n'
			+ '\textern fn i64Value() -> i64 @symbol("native_fixture_i64_value");\n'
			+ '\textern fn check(value: ptr<const<fixture_container>>, extracted: ptr<const<fixture_options>>) -> i32 @symbol("native_fixture_check_retained_container");\n'
			+ '}\n');
		compiler.update("Main.hx",
			'import FixtureRetained; function makeOptions():fixture_options { var items = new fixture_itemBuffer(); items.resize(1); items.set_name(0, "retained-entry"); var options = new fixture_options(); options.set_items_packed(items); options.set_paths(["alpha", "beta"]); options.set_data_bytes(std.bytes.Bytes.ofString("buffer!")); return options; } function makeContainer():fixture_container { var options = makeOptions(); var container = new fixture_container(); container.set_value(options); var optionsBuffer = new fixture_optionsBuffer(1); optionsBuffer.set(0, options); container.set_options_packed(optionsBuffer); return container; } function main():Int { var container = makeContainer(); var index = 0; while (index < 30000) { var garbage = std.bytes.Bytes.alloc(256); var transient = [index, index + 1, index + 2, index + 3]; if (garbage == null || transient[0] != index) return 1; index = index + 1; } return FixtureRetained.check(container, container.get_value()); }');
		var result = compiler.compile("Main");
		HostFiles.writeBytes(output, result.artifact.hashLink().hashLinkBytes().toBytes());
	}
}
