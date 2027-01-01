import compiler.ffi.clang.CHeaderImporter;
import compiler.ffi.clang.ClangAstTools;
import compiler.ffi.clang.ClangJson;
import compiler.ffi.clang.ClangNode;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiProjection;
import compiler.ffi.hxi.HxiWriter;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.regex.Regex;

@:access(compiler.ffi.clang.CHeaderImporter)
class CHeaderImporterMain {
	static function main():Void {
		var windowsLayout = CHeaderImporter.parseLayouts("*** Dumping AST Record Layout\r\n"
			+ "         0 | struct sample_options\r\n"
			+ "         0 |   uint32_t struct_size\r\n"
			+ "         8 |   const char * title\r\n"
			+ "        16 |   uint64_t reserved[2]\r\n"
			+ "           | [sizeof=32, dsize=32, align=8, nvsize=32, nvalign=8]\r\n")
			.get("sample_options");
		expect(windowsLayout != null && windowsLayout.size == 32 && windowsLayout.align == 8
			&& windowsLayout.offsets.get("title") == 8,
			"record layout parser should accept Clang's Windows CRLF output");
		var labeledLayout =
			CHeaderImporter.parseLayouts("*** Dumping AST Record Layout\n" + "         0 | class sample_class\n"
			+ "         0 |   uint32_t value\n" + "           | Size:32\n" + "           | Alignment:8\n")
			.get("sample_class");
		expect(labeledLayout != null && labeledLayout.size == 32 && labeledLayout.align == 8
			&& labeledLayout.offsets.get("value") == 0,
			"record layout parser should accept labeled Clang size and alignment trailers");
		var nestedLayout =
			CHeaderImporter.parseLayouts("*** Dumping AST Record Layout\n" + "         0 | struct sample_parent\n"
			+ "         0 |   struct sample_child child\n" + "         8 |   uint32_t value\n"
			+ "           | [sizeof=16, align=8]\n");
		expect(nestedLayout.get("sample_parent") != null
			&& nestedLayout.get("sample_parent").size == 16
			&& nestedLayout.get("sample_child") == null,
			"record layout parser should not treat indented nested records as top-level layouts");
		// A nested record's own fields follow it, more deeply indented. They must
		// not replace same-named fields of the enclosing record.
		var shadowedLayout =
			CHeaderImporter.parseLayouts("*** Dumping AST Record Layout\n" + "         0 | struct sample_outer\n"
			+ "         0 |   uint32_t struct_size\n" + "         4 |   uint32_t reserved0\n"
			+ "         8 |   struct sample_pose pose\n"
			+ "         8 |     uint32_t struct_size\n" + "        12 |     uint32_t reserved0\n"
			+ "        16 |     double[3] position\n"
			+ "        40 |   uint64_t[2] reserved\n" + "           | [sizeof=56, align=8]\n")
			.get("sample_outer");
		expect(shadowedLayout != null
			&& shadowedLayout.offsets.get("struct_size") == 0
			&& shadowedLayout.offsets.get("reserved0") == 4
			&& shadowedLayout.offsets.get("pose") == 8
			&& shadowedLayout.offsets.get("reserved") == 40
			&& !shadowedLayout.offsets.exists("position"),
			"record layout parser should keep only a record's own fields, not those of nested records");
		expect(CHeaderImporter.isUserDeclaration(new ClangNode(ClangJson.parse('{"loc":{}}')), ["D:/project/include"],
			"D:\\project\\include\\fixture.h"),
			"C header declaration filtering should normalize Windows path separators");
		// The typed readers of Clang's JSON give null, or false, for a missing field or one of another type.
		var node = ClangJson.parse('{"kind":"FunctionDecl","inner":[{"kind":"ParmVarDecl"}],"isImplicit":true,'
			+ '"offset":12,"name":3,"none":null}');
		expect(ClangAstTools.stringField(node, "kind") == "FunctionDecl"
			&& ClangAstTools.stringField(node, "name") == null
			&& ClangAstTools.stringField(node, "missing") == null && ClangAstTools.stringField(null, "kind") == null,
			"stringField should read only strings");
		var inner = ClangAstTools.arrayField(node, "inner");
		expect(inner != null && inner.length == 1 && ClangAstTools.arrayField(node, "kind") == null
			&& ClangAstTools.arrayField(null, "inner") == null, "arrayField should read only arrays");
		expect(ClangAstTools.boolField(node, "isImplicit") && !ClangAstTools.boolField(node, "kind")
			&& !ClangAstTools.boolField(node, "missing") && !ClangAstTools.boolField(null, "isImplicit"),
			"boolField should be true only for true");
		expect(ClangAstTools.intField(node, "offset") == 12 && ClangAstTools.intField(node, "kind") == null
			&& ClangAstTools.intField(null, "offset") == null, "intField should read only integers");
		var parent = new ClangNode(node);
		expect(parent.children().length == 1 && parent.children()[0] == parent.children()[0]
			&& new ClangNode(ClangJson.parse("{}")).children().length == 0,
			"children should keep their identity and be empty for a node without inner");
		expect(ClangAstTools.field(node, "none") == null && ClangAstTools.field(node, "kind") != null,
			"field should read JSON null as missing");
		var repeated = ClangJson.parse('{"kind":"first","kind":"last"}');
		expect(ClangAstTools.stringField(repeated, "kind") == "last", "the last of a repeated name should win");
		expect(locationPath('{"range":{"begin":{"spellingLoc":{"file":"a.h"}}},"loc":{"file":"b.h"}}') == "b.h"
			&& locationPath('{"range":{"begin":{"expansionLoc":{"file":"c.h"}}},"loc":{"file":"b.h"}}') == "c.h"
			&& locationPath("{}") == null,
			"locationPath should prefer expansion, then location, then spelling");
		var unnamed = HxiWriter.write(CHeaderImporter.importHeader("tests/ffi/import_unnamed_parameter.h",
			"x86_64-linux-gnu", ["tests/ffi"]),
			generatedHeader("tests/ffi/import_unnamed_parameter.h", "x86_64-linux-gnu"));
		expect(unnamed.contains("sample_unnamed_add(arg0: i32, right: i32) -> i32"),
			'an unnamed C parameter should be named by its position: $unnamed');
		var conflictingGroups = false;
		try CHeaderImporter.importHeader("tests/ffi/import_conflicting_enum.h", "x86_64-linux-gnu", ["tests/ffi"])
		catch (error:Dynamic) {
			if (!ValueText.of(error).contains('Conflicting C enum value groups for "sample_mode"')) throw error;
			conflictingGroups = true;
		}
		expect(conflictingGroups, "C enum extension groups must agree on their flags contract");
		// HXI computes natural C layouts, so the importer rejects what would give a record another.
		for (variant in [
			{define: "PACKED_RECORD", reason: "uses packed"},
			{define: "ALIGNED_FIELD", reason: "uses an explicit alignment"},
			{define: "PRAGMA_PACK", reason: "uses #pragma pack"},
			{define: "BIT_FIELD", reason: "uses a bit-field"},
			{define: "ALIGNED_TYPEDEF", reason: "uses an explicit alignment"}
		]) {
			var rejected = "";
			try
				CHeaderImporter.importHeaderWithOptions("tests/ffi/import_packed.h", "x86_64-linux-gnu", ["tests/ffi"],
					"clang", null, null, null, null, [variant.define])
			catch (error:Dynamic)
				rejected = ValueText.of(error);
			expect(rejected.contains(variant.reason) && rejected.contains("natural C layout"),
				'${variant.define} should be rejected for its layout: $rejected');
		}
		var firstModel = CHeaderImporter.importHeader("tests/ffi/import_fixture.h", "x86_64-linux-gnu", ["tests/ffi"]),
			first = HxiWriter.write(firstModel, generatedHeader("tests/ffi/import_fixture.h", "x86_64-linux-gnu")),
			second = importHeaderText("tests/ffi/import_fixture.h", "x86_64-linux-gnu", ["tests/ffi"]);
		expect((firstModel is HxiInterface)
			&& firstModel.name == "import_fixture_h", "C header importer should return a typed HXI interface");
		expect(first == second, "C header import must be deterministic");
		// A header says nothing about blocking, so every imported function blocks; only a human writes @nonBlocking.
		expect(![for (declaration in firstModel.declarations) switch declaration {
			case Function(_, _, _, _, blocking, _, _, _): blocking;
			default: true;
		}].contains(false) && !first.contains("@nonBlocking"), "imported C functions should be blocking");
		expect(first.contains("struct sample_options"), "record layout should come from Clang");
		expect(first.contains("title: nullable<utf8>"),
			"annotated UTF-8 field offsets should be preserved");
		expect(first.contains('data: ptr<const<void>> @borrowed @length_field("data_size")'),
			"borrowed buffer field annotations should retain their length contract");
		expect(first.contains("extern fn sample_error() -> utf8 @borrowed"),
			"annotated borrowed UTF-8 results should import with their ownership contract");
		expect(first.contains('extern fn sample_values(handle: sample_handle) -> ptr<const<f64>> @span("sample_values_count")'),
			"span results should import with their count function");
		expect(first.contains("extern fn sample_check_utf8(value: utf8, optional: nullable<utf8>)"),
			"explicit UTF-8 marker typedefs should import as string contracts");
		expect(first.contains("extern fn sample_check_annotated_utf8(value: utf8, optional: nullable<utf8>)"),
			"parameter annotations should import as UTF-8 string contracts");
		expect(first.contains("extern fn sample_create("), "functions should import");
		expect(first.contains("output: ptr<sample_handle> @out"),
			"output annotations should import as parameter directions");
		expect(first.contains('data: nullable<ptr<u8>> @out_buffer("size"), size: ptr<u32> @inout'),
			"paired output-buffer annotations should retain their size parameter");
		expect(first.contains('extern fn sample_read_mixed(\n'
			+ '\t\tvalues: nullable<ptr<i32>> @out_array("count") @initial_capacity(16),\n'
			+ '\t\tcount: ptr<u32> @inout,\n'
			+ '\t\tdata: nullable<ptr<u8>> @out_buffer("size"),\n'
			+ '\t\tsize: ptr<u32> @inout,\n'
			+ '\t\ttotal: ptr<i32> @out\n'
			+ '\t) -> i32;'),
			"imported headers should keep several outputs and an initial capacity spelled through a macro");
		expect(first.contains('extern fn sample_read_plain(values: nullable<ptr<u32>> @out_array("count"), count: ptr<u32> @inout) -> i32;'),
			"queried output arrays should import as nullable pointers for their size query");
		expect(first.contains('values: nullable<ptr<utf8>> @out_array("count"), count: ptr<u32> @inout'),
			"counted UTF-8 pointer-array outputs should import with their count contract");
		expect(first.contains('options: ptr<const<sample_options>> @in_array("count"), count: u32')
			&& first.contains('paths: ptr<utf8> @in_array("count"), count: u32'),
			"paired structure and UTF-8 input arrays should retain their count parameter");
		expect(first.contains("handle sample_handle : u32"),
			"annotated fixed-width handles should use nominal HXI handles");
		expect(first.contains('handle sample_owned_handle : u32 @destroy("sample_owned_handle_destroy")'),
			"annotated handle destroy symbols should survive C-to-HXI import");
		expect(first.contains('extern fn sample_create_owned() -> sample_owned_handle @owned')
			&& first.contains('output: ptr<sample_owned_handle> @out @owned'),
			"C ownership-transfer annotations should mark returned and output value handles explicitly");
		expect(first.contains("handle sample_resource : u32") && !first.contains("struct sample_resource"),
			"annotated one-field handle records should use nominal HXI handles");
		expect(first.contains("callback sample_binary_callback = fn(arg0: i32, arg1: i32) -> i32"),
			"function pointer typedefs should import as typed callbacks");
		expect(first.contains("callback sample_visit_callback = fn(arg0: ptr<const<sample_options>>, arg1: ptr<void>) -> void"),
			"function pointer imports should preserve structure and user-data pointers");
		expect(first.contains("extern fn sample_apply_nullable(callback: nullable<sample_binary_callback>)"),
			"Clang callback nullability should survive HXI import");
		expect(first.contains("extern fn sample_set_retained(callback: sample_binary_callback @retained)"),
			"retained callback annotations should survive C header import");
		expect(first.contains("paths: ptr<const<ptr<const<c_char>>>>, out_path: ptr<ptr<const<c_char>>>"),
			"pointer-to-pointer types should preserve pointee qualifiers");
		expect(first.contains("const SAMPLE_FLAG = 8"), "constant expressions should use Clang's evaluated value");
		expect(first.contains("const SAMPLE_U32_MAX = -1"),
			"unsigned 32-bit constants should preserve their bit pattern as Haxe Int values");
		expect(first.contains("enum sample_result : c_int") && first.contains("SAMPLE_RESULT_FAILED = -1"),
			"named C enums should import as nominal HXI enums");
		expect(first.contains("extern fn sample_check_result(value: sample_result) -> sample_result"),
			"enum function signatures should retain their nominal type");
		expect(first.contains("opaque sample_opaque;"),
			"annotated incomplete C structs should import as opaque HXI types");
		expect(first.contains("sample_opaque_create(out_value: ptr<ptr<sample_opaque>> @out @borrowed)"),
			"borrowed opaque output slots should preserve their ownership annotation");
		expect(first.contains("enum sample_mode : u32")
			&& first.contains("SAMPLE_MODE_ALTERNATE = 1")
			&& first.contains("SAMPLE_MODE_EXTRA = 2")
			&& first.split("enum sample_mode : u32").length == 2
			&& !first.contains("type sample_mode = u32"),
			"annotated fixed-width enum aliases should import as nominal HXI enums");
		expect(first.contains("flags sample_flags : u32")
			&& first.contains("SAMPLE_FLAGS_READ_WRITE = 3")
			&& first.contains("flags sample_wide_flags : u64")
			&& first.contains("SAMPLE_WIDE_FLAGS_HIGH = -9223372036854775808"),
			"annotated fixed-width bitmask aliases should retain flags semantics and 64-bit values");
		expect(first.contains("extern fn sample_check_mode(value: sample_mode) -> sample_mode"),
			"annotated enum aliases should retain their nominal type in function signatures");
		expect(first.contains("extern fn sample_check_flags(value: sample_flags) -> sample_flags")
			&& first.contains("extern fn sample_check_wide_flags(value: sample_wide_flags) -> sample_wide_flags"),
			"annotated flags aliases should retain their nominal type in function signatures");
		expect(!first.contains("int_fast16_t"), "system-header declarations should not leak into imported HXI");
		var parsed = HxiParser.parse("import_fixture.hxi", first);
		expect(parsed.target == "x86_64-linux-gnu", "generated HXI should satisfy the validated parser contract");
		var named = importHeaderText("tests/ffi/import_fixture.h", "x86_64-linux-gnu", ["tests/ffi"], "clang", "sample",
			"Sample");
		var projected = HxiProjection.source(HxiParser.parse("import_fixture.hxi", named));
		expect(projected.contains("class Ownedsample_owned_handle")
			&& projected.contains("Sample.sample_owned_handle_destroy(__value)"),
			"C handle lifecycle annotations should produce a managed owned value handle");
		expect(projected.contains("static inline function byteSize():Int return 32"),
			"projected structures should expose their ABI size");
		var found = Regex.compile("abstract sample_dimensions[^\\n]*\\n([\\s\\S]*?)\\n\\}").unwrap().find(projected),
			dimensions = found?.group(1) ?? "";
		expect(found != null
			&& dimensions.contains("var size(get, set):Int")
			&& dimensions.contains("var array(get, set):Int")
			&& dimensions.contains("static inline function byteSize():Int return 8")
			&& dimensions.contains("static function arrayOf(values:Array<sample_dimensions>)"),
			"C records should expose size and array properties alongside the generated helpers");
		expect(projected.contains("function set_title(value:Null<String>)")
			&& projected.contains("structSetUtf8"),
			"UTF-8 structure fields should project managed accessors");
		expect(projected.contains("enum abstract SampleFlags(Int)")
			&& projected.contains("enum abstract SampleWideFlags(Int64) implements Flags"),
			"C header flags should project to nominal Haxe bitmasks at both integer widths");
		expect(named.contains('interface Sample @target("x86_64-linux-gnu") @library("sample")'),
			"callers should be able to select a stable projected interface name");
		var dependent = importHeaderText("tests/ffi/import_fixture.h", "x86_64-linux-gnu", ["tests/ffi"], "clang",
			"sample", "Dependent", ["Sample"]);
		expect(dependent.contains('@depends("Sample")'), "header importer should preserve HXI dependency metadata");
		var dependencyHeader = HostFiles.fullPath("tests/ffi/import_fixture.h"),
			filtered = importHeaderText("tests/ffi/dependency_wrapper.h", "x86_64-linux-gnu", ["tests/ffi"], "clang",
				"sample", "Filtered", ["Sample"], null,
				[dependencyHeader]);
		expect(!filtered.contains("handle sample_handle") && !filtered.contains("struct sample_options"),
			"excluded dependency headers should not be projected into the dependent HXI");
		expect(filtered.contains("struct dependency_extra")
			&& filtered.contains("extern fn dependency_use(value: sample_handle"),
			"dependent headers should retain their own declarations and dependency references");
		var windows = importHeaderText("tests/ffi/import_fixture.h", "i686-w64-windows-gnu", ["tests/ffi"]);
		expect(windows.contains('callback sample_stdcall_callback = fn(arg0: i32) -> i32 @callconv("stdcall")')
			&& windows.contains('extern fn sample_stdcall_function(value: i32) -> i32 @callconv("stdcall")')
			&& windows.contains('extern fn sample_stdcall_ticks() -> ptr<const<i64>> @callconv("stdcall") @span("sample_stdcall_ticks_count")'),
			"Clang calling conventions should survive callback and function import");
		HxiParser.parse("import_fixture-windows.hxi", windows);
		var orderAb = importHeaderText("tests/ffi/import_order_ab.h", "x86_64-linux-gnu", ["tests/ffi"], "clang",
			"sample", "Order"),
			orderBa = importHeaderText("tests/ffi/import_order_ba.h", "x86_64-linux-gnu", ["tests/ffi"], "clang",
				"sample", "Order");
		var bodyAb = Needed.present(orderAb.splitOnce("interface "), "an interface").after,
			bodyBa = Needed.present(orderBa.splitOnce("interface "), "an interface").after;
		expect(bodyAb == bodyBa && bodyAb.contains("extern fn import_order_a")
			&& bodyAb.contains("extern fn import_order_b"),
			"included declarations should be complete and deterministic regardless of include order");
		var diagnostic = "";
		try
			importHeaderText("tests/ffi/unsupported_fixture.h", "x86_64-linux-gnu", ["tests/ffi"])
		catch (error:Dynamic)
			diagnostic = ValueText.of(error);
		expect(diagnostic.contains("unsupported_fixture.h:1:")
			&& diagnostic.contains("unsupported variadic function"),
			'unsupported declarations should report their source location: $diagnostic');
		var documented = importHeaderText("tests/ffi/documentation_fixture.h", "x86_64-linux-gnu", ["tests/ffi"],
			"clang", "docs", "Docs");
		expect(documented.contains("/**")
			&& documented.contains("An opaque resource identifier used by the documentation fixture."),
			"Doxygen comments should be preserved in generated HXI");
		expect(documented.contains("@param options Creation options; the label is copied before returning."),
			"Doxygen parameter comments should be preserved in generated HXI");
		// Clang reports byte offsets, so text before an annotated parameter must not move the argument lookup.
		var unicodeDirectory = HostFiles.fullPath("out") + "/c-header-unicode-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(unicodeDirectory);
		var unicodeHeader = unicodeDirectory + "/unicode.h";
		HostFiles.writeText(unicodeHeader,
			"#include <stdint.h>\n"
			+ "#define HXI_OUT_ARRAY(count) __attribute__((annotate(\"hxi:out_array\")))\n"
			+ "#define HXI_OUT_BUFFER(size) __attribute__((annotate(\"hxi:out_buffer\")))\n"
			+ "#define HXI_INOUT __attribute__((annotate(\"hxi:inout\")))\n"
			+ "// Größe – 座標 – ñandú – 😀 – non-ASCII text ahead of the declarations.\n"
			+ "int32_t unicode_read(uint32_t *values HXI_OUT_ARRAY(count), uint32_t *count HXI_INOUT);\n"
			+ "/** Größe – 座標 – documented after multibyte text. */\n"
			+ "int32_t unicode_fill(uint8_t *data HXI_OUT_BUFFER(size), uint32_t *size HXI_INOUT);\n");
		var unicodeText = importHeaderText(unicodeHeader, "x86_64-linux-gnu", [unicodeDirectory]);
		HostFiles.deleteFile(unicodeHeader);
		HostFiles.deleteDirectory(unicodeDirectory);
		expect(unicodeText.contains('values: nullable<ptr<u32>> @out_array("count")'),
			"non-ASCII header text must not shift byte offsets when resolving annotation arguments");
		expect(unicodeText.contains('data: ptr<u8> @out_buffer("size")')
			|| unicodeText.contains('data: nullable<ptr<u8>> @out_buffer("size")'),
			"non-ASCII header text must not shift byte offsets when resolving output-buffer macro arguments");
		expect(unicodeText.contains("documented after multibyte text."),
			"doc comments after non-ASCII header text must be sliced by byte offset");
		var labeled = importHeaderText(HostFiles.fullPath("tests/ffi/documentation_fixture.h"), "x86_64-linux-gnu",
			["tests/ffi"], "clang", "docs", "Docs",
			null, "tests/ffi/documentation_fixture.h");
		expect(labeled.startsWith("// Generated by Haxeon from tests/ffi/documentation_fixture.h"),
			"generated HXI source labels should be stable and path-independent");
		var documentedModel = HxiParser.parse("documentation_fixture.hxi", documented),
			documentation = documentedModel.documentation;
		expect(Needed.present(documentation.get("docs_mode"),
			"documentation.get(\"docs_mode\")").raw.contains("Display mode accepted"),
			"generated HXI type documentation should be retained by the parser");
		expect(Needed.present(documentation.get("docs_mode.DOCS_MODE_DEFAULT"),
			"documentation.get(\"docs_mode.DOCS_MODE_DEFAULT\")").raw.contains("platform default"),
			"generated HXI enum-value documentation should be retained by the parser");
		expect(Needed.present(documentation.get("docs_level.DOCS_LEVEL_LOW"),
			"documentation.get(\"docs_level.DOCS_LEVEL_LOW\")").raw.contains("The documented level")
			&& !documentation.exists("docs_level.DOCS_LEVEL_MEDIUM")
			&& !documentation.exists("docs_level.DOCS_LEVEL_HIGH"),
			"an undocumented enumerator should not take the comment of a documented one before it");
		expect(Needed.present(documentation.get("docs_options"),
			"documentation.get(\"docs_options\")").raw.contains("Options supplied"),
			"generated HXI structure documentation should be retained by the parser");
		expect(Needed.present(documentation.get("docs_create"),
			"documentation.get(\"docs_create\")").raw.contains("@param options"),
			"generated HXI documentation should be retained by the parser");
		expect(Needed.present(documentation.get("docs_options.count"),
			"documentation.get(\"docs_options.count\")").raw.contains("Number of entries"),
			"generated HXI field documentation should be retained by the parser");
		var documentedProjection = HxiProjection.source(documentedModel);
		expect(documentedProjection.contains("Creates a documented resource.")
			&& documentedProjection.contains("@param options Creation options"),
			"C documentation should reach the generated Haxe projection");
		expect(documentedProjection.contains("Number of entries to reserve."),
			"structure field documentation should reach generated Haxe accessors");
		println("PASS: Clang C headers import into deterministic raw HXI");
	}

	static function importHeaderText(header:String, target:String, includes:Array<String>, clang:String = "clang",
			?library:String, ?interfaceName:String,
			?dependencies:Array<String>, ?sourceLabel:String, ?excludedHeaders:Array<String>):String {
		var model = CHeaderImporter.importHeader(header, target, includes, clang, library, interfaceName, dependencies,
			excludedHeaders),
			label = sourceLabel == null ? header : sourceLabel;
		return HxiWriter.write(model, generatedHeader(label, target));
	}

	static function locationPath(json:String):Null<String>
		return ClangAstTools.locationPath(new ClangNode(ClangJson.parse(json)));

	static function generatedHeader(label:String, target:String):String
		return '// Generated by Haxeon from $label for $target. Do not edit.';

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
