import compiler.Compiler;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.ffi.hxi.HxiAbi;
import compiler.ffi.hxi.HxiModel.HxiDeclaration;
import compiler.ffi.hxi.HxiModel.HxiInterface;
import compiler.ffi.hxi.HxiModel.HxiParameterDirection;
import compiler.ffi.hxi.HxiModel.HxiType;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiProjection;
import compiler.ffi.hxi.HxiProjectionProfile;
import compiler.ffi.hxi.HxiValidator;
import compiler.ffi.hxi.HxiWriter;
import compiler.ir.Ir.IrCNativeArgumentMode;
import compiler.ir.Ir.IrType;
import compiler.ir.IrOpcode;
import compiler.ir.codec.CanonicalIrCodec;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import runtime.ValueText;
import std.Int64;

class HxiParserMain {
	static final valid = '// generated ABI\n'
		+ 'interface nativekit @target("x86_64-linux-gnu") @library("nativekit") {\n'
		+ '\topaque nk_context;\n'
		+ '\ttype nk_handle = u32;\n'
		+ '\ttype native_long = c_long;\n'
		+ '\tconst NK_OK = 0;\n'
		+ '\tstruct nk_options {\n'
		+ '\t\tcontext: ptr<nk_context>;\n'
		+ '\t\tflags: u32;\n'
		+ '\t}\n'
		+ '\textern fn nk_open(options: ptr<const<nk_options>>) -> nk_handle @symbol("nk_open_v1");\n'
		+ '\textern fn nk_version() -> u32 @nonBlocking;\n'
		+ '}\n';

	static function newCompiler():Compiler {
		var compiler = new Compiler("stdlib");
		return compiler;
	}

	static function checkWriterLayout():Void {
		var signature = "extern fn geo_distance(a: ptr<const<geo_point>>, b: ptr<const<geo_point>>) -> f64;",
			source =
				'interface Geometry @target("x86_64-linux-gnu") {
				extern fn version() -> i32;
				$signature
			}',
			model = HxiParser.parse("geometry.hxi", source),
			fitWidth = signature.codePointCount() + 4,
			flat = HxiWriter.write(model, null, null, fitWidth),
			width = fitWidth - 1,
			wrapped = HxiWriter.write(model, null, null, width);
		expect(flat.contains('\t$signature\n'), "a declaration at the column limit should stay on one line");
		expect(wrapped.contains("\textern fn geo_distance(\n\t\ta: ptr<const<geo_point>>,\n\t\tb: ptr<const<geo_point>>\n\t) -> f64;\n"),
			"an overflowing signature should wrap its parameters and keep nested pointer types intact");
		expect(wrapped.contains("\textern fn version() -> i32;\n"), "short declarations should stay on one line");
		for (text in [flat, wrapped]) {
			var reparsed = HxiParser.parse("geometry.hxi", text);
			expect(HxiWriter.write(reparsed, null, null, fitWidth) == flat
				&& HxiWriter.write(reparsed, null, null, width) == wrapped, "both layouts should round-trip");
		}

		var lists = HxiParser.parse("lists.hxi",
			'interface Lists @target("x86_64-linux-gnu")
			@depends("dependency_one", "dependency_two", "dependency_three") {
			callback distance = fn(a: ptr<const<geo_point>>, b: ptr<const<geo_point>>) -> f64;
			struct points { values: array<ptr<const<geo_point>>, 64>; }
		}'),
			narrow = HxiWriter.write(lists, null, null, 45);
		expect(narrow.contains('@depends(\n\t\t"dependency_one",\n\t\t"dependency_two",\n\t\t"dependency_three"\n\t) {'),
			"metadata arguments should wrap one per line");
		expect(narrow.contains("callback distance = fn(\n\t\ta: ptr<const<geo_point>>,"),
			"callback parameters should wrap like function parameters");
		expect(narrow.contains("values: array<\n\t\t\tptr<const<geo_point>>,\n\t\t\t64\n\t\t>;"),
			"generic arguments should wrap from the field's indentation");
		expect(HxiWriter.write(HxiParser.parse("lists.hxi", narrow)) == HxiWriter.write(lists),
			"multiline metadata, callbacks and generics should retain their model");
	}

	static function main():Void {
		checkWriterLayout();
		checkDirectCallRule();
		var rawSource = 'interface raw @target("x86_64-linux-gnu") { extern fn invalid(value: i32 @out) -> void; }',
			raw = HxiParser.parse("raw.hxi", rawSource);
		switch raw.declarations[0] {
			case Function("invalid", [{direction: Out, metadata: metadata}], _, _, _, _, _, _):
				expect(metadata.exists("out"), "raw parsing should retain the annotation that validation will reject");
			case _:
				throw "expected parser to retain an invalid raw parameter model";
		}
		expectError(rawSource, "Output parameter");
		var parsed = parseValidated("nativekit.hxi", valid);
		var minimumIntCompiler = newCompiler();
		minimumIntCompiler.update("MinimumInt.hx",
			"function main():Int return -2147483648; function hexadecimal():Int return -0x80000000; function hexadecimalPositive():Int return 0x80000000; function hexadecimalAllBits():Int return 0xFFFFFFFF;");
		var minimumIntProgram = new Parser(new Lexer(new SourceFile("MinimumInt.hx",
			"function main():Int return 0x80000000;")).tokenize()).parseProgram();
		switch minimumIntProgram.functions[0].body.decode()[0] {
			case Return(HexBitsLiteral(value, _), _):
				expect(value == -2147483648, "hexadecimal high-bit literals should preserve their Int bit pattern");
			case _:
				throw "expected a hexadecimal integer return";
		}
		minimumIntCompiler.compile("MinimumInt");
		var serialized = HxiWriter.write(parsed);
		expect(HxiWriter.write(HxiParser.parse("roundtrip.hxi", serialized)) == serialized,
			"HXI serialization should be deterministic");
		expect(parsed.name == "nativekit" && parsed.target == "x86_64-linux-gnu" && parsed.library == "nativekit",
			"interface metadata should parse");
		var dependencyParsed = parseValidated("dependent.hxi",
			'interface dependent @target("x86_64-linux-gnu") @library("dependent") @depends("nativekit", "platform") { extern fn draw() -> void; }');
		expect(dependencyParsed.dependencies.length == 2
			&& dependencyParsed.dependencies[0] == "nativekit"
			&& dependencyParsed.dependencies[1] == "platform",
			"HXI dependencies should parse in declaration order");
		var dependencyTypes = parseValidated("dependency-types.hxi",
			'interface dependency_types @target("x86_64-linux-gnu") { opaque external_handle; }');
		parseValidated("visible-dependency.hxi",
			'interface visible_dependency @target("x86_64-linux-gnu") @depends("dependency_types") { extern fn use_handle(value: ptr<external_handle>) -> void; }',
			dependencyTypes.declarations);
		expect(parsed.declarations.length == 7, "all declarations should parse");
		var constantSource = HxiProjection.source(parsed);
		expect(constantSource.contains("class NativekitConstants")
			&& constantSource.contains("public static inline final NK_OK:Int = 0"),
			"HXI constants should project as named compile-time values");
		switch parsed.declarations[4] {
			case Structure("nk_options", fields, _):
				var layout = HxiAbi.forInterface(parsed).structLayout("nk_options");
				expect(fields.length == 2 && layout.size == 16 && layout.align == 8 && layout.offsets[1] == 8,
					"structs should be laid out from their fields");
			case _:
				throw "expected parsed structure";
		}
		switch parsed.declarations[5] {
			case Function("nk_open", _, Named("nk_handle"), "nk_open_v1", true, "cdecl", _, _):
			case _:
				throw 'expected symbol-bound function, got ${parsed.declarations[5]}';
		}
		expectError(valid.replace("ptr<nk_context>", "ptr<missing>"), 'Unknown HXI type "missing"');
		var enumerations = parseValidated("enums.hxi",
			'interface enums @target("x86_64-linux-gnu") @library("enums") { enum Result : i32 { OK = 0; ERROR = -1; } flags Options : u32 { NONE = 0; FIRST = 1; SECOND = 1 << 1; BOTH = 1 | (1 << 1); HIGH = 0x80000000; } extern fn check(value: Result, options: Options) -> Result; }');
		switch enumerations.declarations[1] {
			case Enumeration("Options", _, true, values, _):
				expect(Int64.compare(values[3].value, Int64.ofInt(3)) == 0
					&& Int64.compare(values[4].value, Int64.parseString("2147483648")) == 0,
					"flag expressions should preserve their 32-bit representation");
			case _:
				throw "expected parsed flags";
		}
		var enumSource = HxiProjection.source(enumerations);
		expect(enumSource.contains("enum Result:Int {")
			&& !enumSource.contains("from Int")
			&& !enumSource.contains("to Int")
			&& enumSource.contains("public static function decodeResult(value:Int):Result")
			&& enumSource.contains("\tOk = 0;")
			&& enumSource.contains("var Both = 3")
			&& enumSource.contains("extern function __hxi_raw_check(arg0:Result, arg1:Options):Result"),
			"enums should retain concise nominal types and integer ABI calls");
		expect(enumSource.contains("value >= -1 && value <= 0"),
			"consecutive native codes should use one exact range guard");
		var flagWidthsSource = 'interface flag_widths @target("x86_64-linux-gnu") @library("flag_widths") { '
			+ 'flags ByteFlags : u8 { NONE = 0; FIRST = 1; SECOND = 2; BOTH = 3; } '
			+ 'flags ShortFlags : u16 { NONE = 0; FIRST = 1; SECOND = 2; BOTH = 3; } '
			+ 'flags WordFlags : u32 { NONE = 0; FIRST = 1; SECOND = 2; BOTH = 3; } '
			+ 'flags WideFlags : u64 { NONE = 0; FIRST = 1; HIGH = 1 << 63; BOTH = (1 << 63) | 1; } '
			+ 'extern fn check_wide(value: WideFlags) -> WideFlags; }';
		var flagWidths = parseValidated("flag-widths.hxi", flagWidthsSource),
			flagWidthsProjection = HxiProjection.source(flagWidths),
			flagWidthsNatives = HxiProjection.cNatives(flagWidths);
		expect(flagWidthsProjection.contains("enum abstract ByteFlags(Int)")
			&& flagWidthsProjection.contains("enum abstract WideFlags(Int64) implements Flags")
			&& flagWidthsProjection.contains("var High = 0x8000000000000000")
			&& flagWidthsProjection.contains("function check_wide(arg0:WideFlags):WideFlags")
			&& flagWidthsNatives.length == 1,
			"flags should project as bitwise-friendly nominal types for 8/16/32/64-bit ABI storage");
		var flagsCompiler = newCompiler();
		flagsCompiler.addFfiInterface("flag-widths.hxi", flagWidthsSource);
		var flagsMainSource =
			'import flag_widths.*; function main():Int { var combined:WordFlags = WordFlags.First | WordFlags.Second; var preserved:WordFlags = combined; var rejected = false; try { WordFlags.fromRaw(8); } catch (error:Dynamic) { rejected = true; } var wide:WideFlags = WideFlags.First.insert(WideFlags.High); return wide.contains(WideFlags.High) && rejected && preserved.rawValue == 3 ? 42 : 0; }';
		flagsCompiler.update("FlagsMain.hx", flagsMainSource);
		flagsCompiler.analyze("FlagsMain");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : i32 { A = 1; } }',
			"require an unsigned 8/16/32/64-bit integer representation");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : u8 { A = 256; } }',
			"outside the representation");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : u32 { FIRST = 1; UNKNOWN = 5; } }',
			"not declared by a single-bit flag");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : u32 { FIRST = 1; DUPLICATE = 1; } }',
			"duplicates");
		expectError('interface bad @target("x86_64-linux-gnu") { flags value : u64 { A = 1 << 64; } }',
			"between 0 and 63");
		var mixedCaseEnum = parseValidated("mixed-case-enum.hxi",
			'interface mixed @target("x86_64-linux-gnu") @library("mixed") { enum FixtureResult : i32 { FIXTURE_OK = 0; } extern fn check(value: FixtureResult) -> FixtureResult; }');
		var mixedCaseSource = HxiProjection.source(mixedCaseEnum);
		expect(mixedCaseSource.contains("enum FixtureResult:Int {")
			&& mixedCaseSource.contains("extern function __hxi_raw_check(arg0:FixtureResult):FixtureResult"),
			"already mixed-case enum names should retain their spelling in the Haxe projection");
		var nativeNames = parseValidated("native-names.hxi",
			'interface native_names @target("x86_64-linux-gnu") @library("native_names") { enum nk_result : i32 { NK_OK = 0; NK_ERROR_INVALID_ARGUMENT = -2; } extern fn check(value: nk_result) -> nk_result; }');
		var nativeProfile = HxiProjectionProfile.parse("native-names.hxmap",
			'{"interface":"native_names","typePrefix":"nk_","enumValuePrefixes":["NK_"]}');
		var nativeNameSource = HxiProjection.source(nativeNames, null, null, null, nativeProfile);
		expect(nativeNameSource.contains("enum Result:Int {")
			&& nativeNameSource.contains("extern function __hxi_raw_check(arg0:Result):Result"),
			"snake-case enum names should project to concise PascalCase");
		var builtinValueEnums = parseValidated("builtin-enum-values.hxi",
			'interface builtin_enum_values @target("x86_64-linux-gnu") @library("builtin_enum_values") { '
			+ 'enum nkgpu_vertex_format : u32 { NKGPU_VERTEXFORMAT_FLOAT = 1; NKGPU_VERTEXFORMAT_FLOAT2 = 2; } '
			+ 'enum nkgpu_uniform_type : u32 { NKGPU_UNIFORMTYPE_FLOAT = 1; NKGPU_UNIFORMTYPE_INT = 5; } }');
		var builtinValueSource = HxiProjection.source(builtinValueEnums),
			builtinValueProfile = HxiProjectionProfile.parse("builtin-enum-values.hxmap",
				'{"interface":"builtin_enum_values","enumValueNames":{"nkgpu_uniform_type":{"NKGPU_UNIFORMTYPE_FLOAT":"Float","NKGPU_UNIFORMTYPE_INT":"Int"}}}'),
			builtinValueMappedSource = HxiProjection.source(builtinValueEnums, null, null, null, builtinValueProfile);
		expect(builtinValueSource.contains("\tFloat = 1;")
			&& builtinValueSource.contains("\tInt = 5;")
			&& builtinValueMappedSource.contains("\tFloat = 1;")
			&& builtinValueMappedSource.contains("\tInt = 5;"),
			"enum members may share names with built-in Haxe types while projected type names remain distinct");
		var genericProfile = HxiProjectionProfile.parse("generic.hxmap",
			'{"interface":"generic","typePrefix":"lib_","enumValuePrefixes":["LIB_"],"functionNames":{"check":"validate"},"fieldNames":{"lib_point":{"color":"shade"}},"constantNames":{"LIB_VERSION":"version"}}');
		var genericModel = parseValidated("generic.hxi",
			'interface generic @target("x86_64-linux-gnu") @library("generic") { const LIB_VERSION = 1; enum lib_color : i32 { LIB_RED = 1; } handle lib_handle : u32; struct lib_point { color: lib_color; } extern fn check(value: lib_point) -> lib_handle; }');
		var genericSource = HxiProjection.source(genericModel, null, null, null, genericProfile),
			genericNatives = HxiProjection.cNatives(genericModel, null, null, null, genericProfile);
		expect(genericSource.contains("enum Color:Int {")
			&& genericSource.contains("abstract Handle(Int)")
			&& genericSource.contains("abstract Point(std.bytes.Bytes)")
			&& genericSource.contains("get_shade():Color")
			&& genericSource.contains("extern function validate(arg0:Point):Handle")
			&& genericSource.contains("public static inline final version:Int = 1")
			&& genericNatives[0].name == "generic.validate",
			"projection policies should rename types, fields, functions, constants, and native references consistently");
		var resultPolicyModel = parseValidated("result-policy.hxi",
			'interface result_policy @target("x86_64-linux-gnu") @library("result_policy") { enum nk_status : i32 { NK_OK = 0; NK_ERROR = -1; } extern fn nk_last_error() -> utf8 @borrowed; extern fn nk_run(seed: u32) -> nk_status; extern fn nk_create(seed: u32, output: ptr<u32> @out) -> nk_status; }'),
			resultPolicyProfile = HxiProjectionProfile.parse("result-policy.hxmap",
				'{"interface":"result_policy","typePrefix":"nk_","enumValuePrefixes":["NK_"],"resultPolicies":{"nk_status":{"successValue":"NK_OK","diagnosticFunction":"nk_last_error","failure":"ProjectionError.of"}}}'),
			resultPolicySource = HxiProjection.source(resultPolicyModel, null, null, null, resultPolicyProfile);
		HxiProjection.validateProfile("result-policy.hxmap", resultPolicyModel, null, null, resultPolicyProfile);
		expect(resultPolicySource.contains("extern function __hxi_raw_nk_run(arg0:Int):Status")
			&& resultPolicySource.contains("function nk_run_checked(seed:Int):Void")
			&& resultPolicySource.contains("throw ProjectionError.of(__result, \"nk_run\", __diagnostic)")
			&& resultPolicySource.contains("function nk_create_checked(seed:Int):Int")
			&& resultPolicySource.contains("return __result.output;"),
			"result projection policies should preserve raw status calls and generate checked calls with typed output values");
		var invalidSuccessPolicy = HxiProjectionProfile.parse("bad-result-policy.hxmap",
			'{"interface":"result_policy","resultPolicies":{"nk_status":{"successValue":"NK_MISSING","failure":"ProjectionError.of"}}}');
		expectProfileError(() -> HxiProjection.validateProfile("bad-result-policy.hxmap", resultPolicyModel, null,
			null, invalidSuccessPolicy),
			"resultPolicies.nk_status.successValue");
		expectProfileError(() -> HxiProjection.validateProfile("omitted-diagnostic.hxmap", resultPolicyModel,
			["nk_last_error" => true], null,
			resultPolicyProfile),
			"cannot use omitted diagnostic function");
		var resultPolicyCompiler = newCompiler();
		resultPolicyCompiler.addFfiProjection("result-policy.hxmap",
			'{"interface":"result_policy","typePrefix":"nk_","enumValuePrefixes":["NK_"],"resultPolicies":{"nk_status":{"successValue":"NK_OK","diagnosticFunction":"nk_last_error","failure":"ProjectionError.of"}}}');
		resultPolicyCompiler.addFfiInterface("result-policy.hxi",
			'interface result_policy @target("x86_64-linux-gnu") @library("result_policy") { enum nk_status : i32 { NK_OK = 0; NK_ERROR = -1; } extern fn nk_last_error() -> utf8 @borrowed; extern fn nk_run(seed: u32) -> nk_status; extern fn nk_create(seed: u32, output: ptr<u32> @out) -> nk_status; }');
		resultPolicyCompiler.update("ProjectionError.hx",
			'class ProjectionError { public final result:result_policy.Status; public final operation:String; public final diagnostic:Null<String>; public function new(result:result_policy.Status, operation:String, diagnostic:Null<String>) { this.result = result; this.operation = operation; this.diagnostic = diagnostic; } public static function of(result:result_policy.Status, operation:String, diagnostic:Null<String>):ProjectionError return new ProjectionError(result, operation, diagnostic); }');
		var resultPolicyMain =
			'import result_policy; function main():Int { result_policy.nk_run_checked(1); return result_policy.nk_create_checked(1); }';
		resultPolicyCompiler.update("ResultPolicyMain.hx", resultPolicyMain);
		resultPolicyCompiler.analyze("ResultPolicyMain");
		var resultPolicyCompile = resultPolicyCompiler.compile("ResultPolicyMain");
		var resultPolicySymbols:Array<String> = [];
		for (native in resultPolicyCompile.ir.cNatives)
			if (resultPolicySymbols.indexOf(native.symbol) < 0)
				resultPolicySymbols.push(native.symbol);
		// nk_create's output crosses in the caller's frame on HashLink: a second entry for the same symbol.
		expect(resultPolicySymbols.join(" ") == "nk_last_error nk_run nk_create"
			&& resultPolicyCompile.ir.cNatives.any(native -> native.name == "result_policy.__hxi_frame_nk_create"),
			"checked result wrappers should typecheck without adding native symbols or hiding raw status calls");
		var styleProfile = HxiProjectionProfile.parse("style.hxmap",
			'{"interface":"style","typePrefix":"lib_","functionPrefix":"lib_","functionCase":"camel","fieldCase":"camel","constantPrefix":"LIB_","constantCase":"camel"}');
		var styleModel = parseValidated("style.hxi",
			'interface style @target("x86_64-linux-gnu") @library("style") { const LIB_VERSION = 1; enum lib_kind : i32 { LIB_KIND_PRIMARY = 0; } struct lib_point { kind: lib_kind; text_value: i32; } extern fn lib_check_value(value: lib_point) -> i32; }');
		var styleSource = HxiProjection.source(styleModel, null, null, null, styleProfile),
			styleNatives = HxiProjection.cNatives(styleModel, null, null, null, styleProfile);
		expect(styleSource.contains("public static inline final version:Int = 1")
			&& styleSource.contains("get_textValue():Int")
			&& styleSource.contains("extern function checkValue(arg0:Point):Int")
			&& styleNatives[0].name == "style.checkValue",
			"projection profiles should provide reusable C naming transforms");
		var layoutProfile = HxiProjectionProfile.parse("layout.hxmap",
			'{"interface":"style","package":"nativekit.ffi","typePrefix":"lib_","fieldCase":"camel","modules":{"types":"Types","constants":"Constants"}}'),
			layoutModules = HxiProjection.modules(styleModel, null, null, null, layoutProfile),
			layoutNatives = HxiProjection.cNatives(styleModel, null, null, null, layoutProfile),
			layoutFunctions = layoutModules.find(module -> module.path == "nativekit.ffi.style"),
			layoutTypes = layoutModules.find(module -> module.path == "nativekit.ffi.Types"),
			layoutConstants = layoutModules.find(module -> module.path == "nativekit.ffi.Constants");
		if (layoutTypes == null || layoutFunctions == null || layoutConstants == null)
			throw "split projection modules missing";
		var fieldOrigin = layoutTypes.origins.get("Point.get_textValue"),
			constantOrigin = layoutConstants.origins.get("StyleConstants.LIB_VERSION"),
			functionOrigin = layoutFunctions.origins.get("lib_check_value");
		expect(fieldOrigin != null
			&& fieldOrigin.file.path == "style.hxi"
			&& fieldOrigin.file.slice(fieldOrigin.start, fieldOrigin.end).contains("text_value"),
			"projected field accessors should retain their ABI field source");
		expect(constantOrigin != null
			&& functionOrigin != null
			&& constantOrigin.file.path == "style.hxi"
			&& functionOrigin.file.path == "style.hxi",
			"split constants and functions should retain their ABI declaration sources");
		expect(layoutModules.length == 3
			&& layoutFunctions != null
			&& layoutFunctions.source.contains("package nativekit.ffi;")
			&& layoutFunctions.source.contains("import nativekit.ffi.Types;")
			&& layoutTypes != null
			&& layoutTypes.source.contains("import nativekit.ffi.style as style;")
			&& !layoutTypes.source.contains("import nativekit.ffi.Types;")
			&& !layoutTypes.source.contains("nativekit.ffi.Types.")
			&& layoutTypes.source.contains("var kind(get, set):Kind")
			&& layoutTypes.source.contains("set_kind(value:Kind):Kind")
			&& layoutConstants != null
			&& layoutConstants.source.contains("class StyleConstants")
			&& layoutNatives[0].name == "nativekit.ffi.style.lib_check_value",
			"projection profiles should place generated declarations into configured package modules");
		var layoutCompiler = newCompiler();
		layoutCompiler.addFfiProjection("layout.hxmap",
			'{"interface":"style","package":"nativekit.ffi","typePrefix":"lib_","fieldCase":"camel","modules":{"types":"Types","constants":"Constants"}}');
		layoutCompiler.addFfiInterface("style.hxi", HxiWriter.write(styleModel));
		layoutCompiler.update("LayoutMain.hx",
			"import nativekit.ffi.*; function main():Int { var point:Point = new Point(); var kind:Types.Kind = Types.Kind.Primary; point.kind = kind; return (point.textValue = 42) == point.textValue ? point.textValue : 0; }");
		layoutCompiler.analyze("LayoutMain");
		layoutCompiler.update("QualifiedLayoutMain.hx",
			"import nativekit.ffi.Types as FfiTypes; function main():Int { var kind:FfiTypes.Kind = FfiTypes.Kind.Primary; return kind.rawValue; }");
		layoutCompiler.analyze("QualifiedLayoutMain");
		layoutCompiler.update("menu/Kind.hx",
			"package menu; class Kind { public function new(first:Int, second:Int, third:Int) {} }");
		layoutCompiler.update("ImportPrecedenceMain.hx",
			"import nativekit.ffi.Types; import menu.Kind; function main():Int { new Kind(1, 2, 3); return 0; }");
		layoutCompiler.analyze("ImportPrecedenceMain");
		layoutCompiler.update("ReverseImportPrecedenceMain.hx",
			"import menu.Kind; import nativekit.ffi.Types; function main():Int { new Kind(1, 2, 3); return 0; }");
		layoutCompiler.analyze("ReverseImportPrecedenceMain");
		var mappedDependencyCompiler = newCompiler();
		mappedDependencyCompiler.addFfiInterface("base.hxi",
			'interface base @target("x86_64-linux-gnu") @library("base") { handle nk_handle : u32; }');
		mappedDependencyCompiler.addFfiInterface("derived.hxi",
			'interface derived @target("x86_64-linux-gnu") @library("derived") @depends("base") { extern fn use_handle(value: nk_handle) -> void; }');
		mappedDependencyCompiler.addFfiProjection("derived.hxmap",
			'{"interface":"derived","dependencyModules":{"base":"library.base"},"dependencyTypeModules":{"base":"library.base.Types"},"typeNames":{"nk_handle":"Base.Handle"}}');
		var derived = mappedDependencyCompiler.modules.get("derived");
		expect(derived != null && derived.source.text.contains("import library.base as base;")
			&& derived.source.text.contains("import library.base.Types;")
			&& derived.source.text.contains("Base.Handle"),
			"dependency type mappings should accept qualified Haxe type paths");
		var dependentPolicyCompiler = newCompiler();
		dependentPolicyCompiler.addFfiInterface("policy_base.hxi",
			'interface policy_base @target("x86_64-linux-gnu") @library("base") { enum status : i32 { STATUS_OK = 0; STATUS_BAD = 1; } extern fn last_error() -> utf8; }');
		dependentPolicyCompiler.addFfiInterface("policy_derived.hxi",
			'interface policy_derived @target("x86_64-linux-gnu") @library("derived") @depends("policy_base") { extern fn open() -> status; }');
		dependentPolicyCompiler.addFfiProjection("policy_derived.hxmap",
			'{"interface":"policy_derived","resultPolicies":{"status":{"successValue":"STATUS_OK","diagnosticFunction":"library.Base.last_error","failure":"library.Errors.failure","checkedSuffix":"_checked"}}}');
		var dependentPolicy = dependentPolicyCompiler.modules.get("policy_derived");
		expect(dependentPolicy != null && dependentPolicy.source.text.contains("function open_checked()")
			&& dependentPolicy.source.text.contains("var __diagnostic = library.Base.last_error();"),
			"a result policy should cover an enum and a diagnostic function of a dependency");
		expectProfileError(() -> {
			var compiler = newCompiler();
			compiler.addFfiProjection("unknown-before.hxmap",
				'{"interface":"unknown_before","functionNames":{"z_missing":"valid","a_missing":"valid"}}');
			compiler.addFfiInterface("unknown-before.hxi",
				'interface unknown_before @target("x86_64-linux-gnu") @library("unknown_before") { extern fn check() -> i32; }');
		}, "functionNames.a_missing");
		var unknownAfterCompiler = newCompiler();
		unknownAfterCompiler.addFfiInterface("unknown-after.hxi",
			'interface unknown_after @target("x86_64-linux-gnu") @library("unknown_after") { extern fn check() -> i32; }');
		expectProfileError(() -> unknownAfterCompiler.addFfiProjection("unknown-after.hxmap",
			'{"interface":"unknown_after","functionNames":{"missing":"valid"}}'),
			"functionNames.missing");
		var invalidIdentifierCompiler = newCompiler();
		invalidIdentifierCompiler.addFfiInterface("invalid-identifier.hxi",
			'interface invalid_identifier @target("x86_64-linux-gnu") @library("invalid_identifier") { extern fn check() -> i32; }');
		expectProfileError(() -> invalidIdentifierCompiler.addFfiProjection("invalid-identifier.hxmap",
			'{"interface":"invalid_identifier","functionNames":{"check":"not-valid"}}'),
			"invalid Haxe identifier");
		var keywordCompiler = newCompiler();
		keywordCompiler.addFfiInterface("keyword.hxi",
			'interface keyword @target("x86_64-linux-gnu") @library("keyword") { extern fn lib_class() -> i32; }');
		expectProfileError(() -> keywordCompiler.addFfiProjection("keyword.hxmap",
			'{"interface":"keyword","functionPrefix":"lib_","functionCase":"camel"}'),
			"invalid Haxe identifier \"class\"");
		var functionCollisionCompiler = newCompiler();
		functionCollisionCompiler.addFfiInterface("function-collision.hxi",
			'interface function_collision @target("x86_64-linux-gnu") @library("function_collision") { extern fn lib_open_file() -> i32; extern fn lib_open__file() -> i32; }');
		expectProfileError(() -> functionCollisionCompiler.addFfiProjection("function-collision.hxmap",
			'{"interface":"function_collision","functionPrefix":"lib_","functionCase":"camel"}'),
			"both project to \"openFile\"");
		var typeCollisionCompiler = newCompiler();
		typeCollisionCompiler.addFfiInterface("type-collision.hxi",
			'interface type_collision @target("x86_64-linux-gnu") @library("type_collision") { handle lib_point : u32; handle lib__point : u32; }');
		expectProfileError(() -> typeCollisionCompiler.addFfiProjection("type-collision.hxmap",
			'{"interface":"type_collision","typePrefix":"lib_"}'),
			"both project to \"Point\"");
		var fieldCollisionCompiler = newCompiler();
		fieldCollisionCompiler.addFfiInterface("field-collision.hxi",
			'interface field_collision @target("x86_64-linux-gnu") @library("field_collision") { struct point { text_value: i32; text__value: i32; } }');
		expectProfileError(() -> fieldCollisionCompiler.addFfiProjection("field-collision.hxmap",
			'{"interface":"field_collision","fieldCase":"camel"}'),
			"both project to \"textValue\"");
		var unknownFieldCompiler = newCompiler();
		unknownFieldCompiler.addFfiInterface("unknown-field.hxi",
			'interface unknown_field @target("x86_64-linux-gnu") @library("unknown_field") { struct point { x: i32; } }');
		expectProfileError(() -> unknownFieldCompiler.addFfiProjection("unknown-field.hxmap",
			'{"interface":"unknown_field","fieldNames":{"point":{"missing":"value"}}}'),
			"fieldNames.point.missing");
		expectProfileError(() -> HxiProjectionProfile.parse("nested-name.hxmap",
			'{"interface":"nested_name","fieldNames":{"point":{"x":1}}}'),
			'"fieldNames.point.x" must be a string');
		var enumCollisionCompiler = newCompiler();
		enumCollisionCompiler.addFfiInterface("enum-collision.hxi",
			'interface enum_collision @target("x86_64-linux-gnu") @library("enum_collision") { enum mode : i32 { MODE_FAST = 1; MODE__FAST = 2; } }');
		expectProfileError(() -> enumCollisionCompiler.addFfiProjection("enum-collision.hxmap",
			'{"interface":"enum_collision"}'),
			"both project to \"Fast\"");
		var constantCollisionCompiler = newCompiler();
		constantCollisionCompiler.addFfiInterface("constant-collision.hxi",
			'interface constant_collision @target("x86_64-linux-gnu") @library("constant_collision") { const LIB_VERSION = 1; const VERSION = 2; }');
		expectProfileError(() -> constantCollisionCompiler.addFfiProjection("constant-collision.hxmap",
			'{"interface":"constant_collision","constantPrefix":"LIB_","constantCase":"camel"}'),
			"both project to \"version\"");
		var outputTypeCollisionCompiler = newCompiler();
		outputTypeCollisionCompiler.addFfiInterface("output-type-collision.hxi",
			'interface output_type_collision @target("x86_64-linux-gnu") @library("output_type_collision") { handle lib_read_out_result : u32; extern fn read(value: ptr<i32> @out) -> i32; }');
		expectProfileError(() -> outputTypeCollisionCompiler.addFfiProjection("output-type-collision.hxmap",
			'{"interface":"output_type_collision","typePrefix":"lib_"}'),
			'both project to "ReadOutResult"');
		var unknownInterfaceCompiler = newCompiler();
		unknownInterfaceCompiler.addFfiProjection("unknown-interface.hxmap", '{"interface":"unknown_interface"}');
		expectProfileError(() -> unknownInterfaceCompiler.ffi.cNatives(),
			"names unknown interface \"unknown_interface\"");
		var aliasCompiler = newCompiler();
		aliasCompiler.addFfiProjection("native-names.hxmap",
			'{"interface":"native_names","typePrefix":"nk_","enumValuePrefixes":["NK_"]}');
		aliasCompiler.addFfiInterface("native-names.hxi",
			'interface native_names @target("x86_64-linux-gnu") @library("native_names") { enum nk_status : i32 { NK_OK = 0; } extern fn check(value: nk_status) -> nk_status; }');
		aliasCompiler.update("AliasMain.hx",
			"import native_names.Status; function main():Int { var value:Status = Status.Ok; return value.rawValue; }");
		aliasCompiler.analyze("AliasMain");
		var forkedProjectionCompiler = newCompiler();
		forkedProjectionCompiler.addFfiProjection("renamed.hxmap",
			'{"interface":"renamed","functionNames":{"check":"validate"}}');
		forkedProjectionCompiler.addFfiInterface("renamed.hxi",
			'interface renamed @target("x86_64-linux-gnu") @library("renamed") { extern fn check() -> i32; }');
		var forkedProjectionMain = "import renamed; function main():Int return renamed.validate();";
		forkedProjectionCompiler.update("ProfileForkMain.hx", forkedProjectionMain);
		forkedProjectionCompiler.analyze("ProfileForkMain");
		var forkedProjectionCompile = forkedProjectionCompiler.compile("ProfileForkMain");
		expect(forkedProjectionCompile.ir.cNatives.length == 1
			&& forkedProjectionCompile.ir.cNatives[0].name == "renamed.validate"
			&& forkedProjectionCompile.ir.cNatives[0].symbol == "check",
			"transactional compiler candidates should preserve projected native names while retaining the C symbol");
		var forkedProjectionValidation = forkedProjectionCompiler.validate("ProfileForkMain.hx", forkedProjectionMain,
			"ProfileForkMain");
		expect(forkedProjectionValidation.valid,
			"forked compiler validation should retain Haxe projection names and their matching native registrations");
		var enumField = parseValidated("enum-field.hxi",
			'interface enums @target("x86_64-linux-gnu") @library("enums") { enum result : c_int { OK = 0; ERROR = -1; } struct Status { result: result; } }');
		var enumFieldSource = HxiProjection.source(enumField);
		expect(enumFieldSource.contains("enum Result:Int {")
			&& enumFieldSource.contains("function get_result():Result"),
			"named enums should retain their nominal type in fixed-layout structure fields");
		var enumCompiler = newCompiler();
		enumCompiler.addFfiInterface("enums.hxi",
			'interface enums @target("x86_64-linux-gnu") @library("enums") { enum Status : i32 { OK = 0; ERROR = -1; } extern fn check(value: Status) -> Status; }');
		enumCompiler.update("EnumMain.hx", "import enums; function main():Status return enums.check(Status.Ok);");
		enumCompiler.analyze("EnumMain");
		expectError('interface bad @target("x86_64-linux-gnu") { enum value : i64 { A = 0; } }',
			"requires an 8/16/32-bit integer representation");
		expectError('interface bad @target("x86_64-linux-gnu") { enum value : u8 { A = 256; } }',
			"outside the representation");
		expectError('interface bad @target("x86_64-linux-gnu") { enum value : i32 { A = 0; B = 0; } }', "duplicates");
		expectError('interface bad @target("x86_64-linux-gnu") { enum value : i32 { A = 1 << 32; } }', "shift count");
		var outputs = parseValidated("outputs.hxi",
			'interface outputs @target("x86_64-linux-gnu") @library("outputs") { struct point { x: i32; y: i32; } extern fn read(seed: i32, value: ptr<i32> @out, point: ptr<point> @out) -> i32; extern fn double(value: ptr<i32> @inout) -> void; }');
		switch outputs.declarations[1] {
			case Function(_, [_, {direction: Out}, {direction: Out}], _, _, _, _, _, _):
			case _:
				throw "expected parsed output directions";
		}
		var outputSource = HxiProjection.source(outputs),
			outputNatives = HxiProjection.cNatives(outputs);
		expect(outputSource.contains("extern function __hxi_raw_read")
			&& outputSource.contains("struct ReadOutResult")
			&& outputSource.contains("function read(seed:Int):ReadOutResult")
			&& outputSource.contains("function double(value:Int):Int")
			&& outputNatives[0].name == "outputs.__hxi_raw_read",
			"directed parameters should project private raw calls and typed public wrappers");
		// Scalar outputs: on HashLink, bytes in the caller's frame through a second extern; on Wasm, managed buffers.
		var frameRead = outputNatives.find(native -> native.name == "outputs.__hxi_frame_read");
		expect(frameRead != null && frameRead.arguments[1].match(RawPtr)
			&& frameRead.argumentModes[1].match(Value)
			&& outputSource.contains("extern function __hxi_frame_read(arg0:Int, arg1:runtime.memory.RawPtr<Int>, arg2:")
			&& outputSource.contains("runtime.memory.RawPtr.frameBytes(8)")
			&& outputSource.contains("#if wasm __hxi_raw_read("),
			"scalar outputs should cross in the caller's frame on HashLink and in buffers on Wasm");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(value: i32 @out) -> void; }',
			"requires a pointer type");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(value: nullable<ptr<i32>> @out) -> void; }',
			"cannot be nullable");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(value: ptr<const<i32>> @out) -> void; }',
			"cannot point to const data");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(value: ptr<ptr<i32>> @out) -> void; }',
			"requires a scalar, fixed-structure, or explicitly owned opaque-pointer pointee");
		var pointerOutputs = parseValidated("pointer-outputs.hxi",
			'interface pointer_outputs @target("x86_64-linux-gnu") @library("pointer_outputs") { opaque Context; extern fn create_owned(value: ptr<nullable<ptr<Context>>> @out @owned("destroy_context")) -> void; extern fn create_borrowed(value: ptr<nullable<ptr<Context>>> @out @borrowed) -> void; extern fn create_required(value: ptr<ptr<Context>> @out @borrowed) -> void; extern fn create_owned_status(result: ptr<nullable<ptr<Context>>> @out @owned("destroy_context")) -> i32; extern fn destroy_context(value: ptr<void>) -> void @symbol("destroy_context"); struct Sample { value: i32; } }');
		switch pointerOutputs.declarations[1] {
			case Function("create_owned", [{direction: Out, ownership: Owned("destroy_context")}], _, _, _, _, _, _):
			case _:
				throw "opaque pointer output ownership should be retained in the parameter model";
		}
		var pointerOutputSource = HxiProjection.source(pointerOutputs),
			pointerOutputNative = HxiProjection.cNatives(pointerOutputs)[0];
		expect(pointerOutputSource.contains("function new() { var bytes = std.bytes.Bytes.alloc(")
			&& pointerOutputSource.contains("bytes.set(index, 0); this = bytes;")
			&& pointerOutputSource.contains("function create_owned():Null<OwnedContext>")
			&& pointerOutputSource.contains("function create_borrowed():Null<Context>")
			&& pointerOutputSource.contains("function create_required():Context")
			&& pointerOutputSource.contains("struct Create_owned_statusOutResult")
			&& pointerOutputSource.contains("public var result:Null<OwnedContext>")
			&& pointerOutputSource.contains("native_pointer_owned_from_slot")
			&& pointerOutputNative.signature == "11>0"
			&& pointerOutputNative.arguments[0] == ManagedBytes
			&& runtime.EnumOf.enumEq(pointerOutputNative.argumentModes[0], FixedOutput(8, 8, true)),
			"opaque pointer output slots should project nullable typed handles over the unchanged C pointer ABI");
		expectError('interface bad @target("x86_64-linux-gnu") { opaque Context; extern fn create(value: ptr<ptr<Context>> @out) -> void; }',
			"requires @borrowed or @owned");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(value: ptr<i32> @out @borrowed) -> void; }',
			"requires a pointer to an opaque handle");
		expectError('interface bad @target("x86_64-linux-gnu") { opaque Context; extern fn create(value: ptr<ptr<Context>> @inout @owned("release")) -> void; }',
			"only with @out");
		expectError('interface bad @target("x86_64-linux-gnu") { opaque Context; extern fn create(value: ptr<ptr<Context>> @out @owned("release")) -> void; extern fn release(value: ptr<i32>) -> void @symbol("release"); }',
			"compatible input pointer");
		expectError('interface bad @target("x86_64-linux-gnu") { callback Read = fn(value: ptr<i32> @out) -> void; }',
			"cannot use output direction");
		var buffers = parseValidated("buffers.hxi",
			'interface buffers @target("x86_64-linux-gnu") @library("buffers") { extern fn read(seed: i32, data: nullable<ptr<u8>> @out_buffer("size"), size: ptr<u32> @inout) -> i32; }');
		switch buffers.declarations[0] {
			case Function(_, [_, {direction: OutBuffer("size")}, {direction: InOut}], _, _, _, _, _, _):
			case _:
				throw "expected parsed output buffer contract";
		}
		var bufferSource = HxiProjection.source(buffers);
		expect(bufferSource.contains("function read(seed:Int):ReadOutResult")
			&& bufferSource.contains("__hxi_raw_read(seed, null, __out_size)")
			&& bufferSource.contains("std.bytes.Bytes.alloc(__capacity_data)"),
			"output buffers should project a bounded size-query and fill wrapper");
		var bufferNatives = HxiProjection.cNatives(buffers),
			bufferProgram = compiler.Frontend.compile("function main():Int return 0;");
		bufferProgram.cNatives = bufferNatives;
		var restoredBufferNative = CanonicalIrCodec.decode(CanonicalIrCodec.encode(bufferProgram)).cNatives[0];
		expect(runtime.EnumOf.enumEq(bufferNatives[0].argumentModes[1], BytesOutput(2))
			&& bufferNatives[0].argumentModes[2] == BytesSize
			&& runtime.EnumOf.enumEq(restoredBufferNative.argumentModes[1], BytesOutput(2))
			&& restoredBufferNative.argumentModes[2] == BytesSize,
			"output buffer and size-pointer ABI modes should round-trip through canonical IR");
		var fixedOutputs = parseValidated("fixed-outputs.hxi",
			'interface fixed_outputs @target("x86_64-linux-gnu") @library("fixed_outputs") { struct position { x: i64; y: i64; } extern fn write(value: ptr<position> @out) -> void; extern fn update(value: ptr<position> @inout) -> void; }'),
			fixedOutputNatives = HxiProjection.cNatives(fixedOutputs),
			fixedOutputProgram = compiler.Frontend.compile("function main():Int return 0;");
		fixedOutputProgram.cNatives = fixedOutputNatives;
		var restoredFixedOutputs = CanonicalIrCodec.decode(CanonicalIrCodec.encode(fixedOutputProgram)).cNatives;
		expect(runtime.EnumOf.enumEq(fixedOutputNatives[0].argumentModes[0], FixedOutput(16, 8, true))
			&& runtime.EnumOf.enumEq(fixedOutputNatives[1].argumentModes[0], FixedInputOutput(16, 8, true))
			&& runtime.EnumOf.enumEq(restoredFixedOutputs[0].argumentModes[0], FixedOutput(16, 8, true))
			&& runtime.EnumOf.enumEq(restoredFixedOutputs[1].argumentModes[0], FixedInputOutput(16, 8, true))
			&& restoredFixedOutputs[0].pointerSize == 8,
			"fixed-layout HXI output pointers should preserve size and alignment through canonical IR");
		var pointerFieldOutput = parseValidated("pointer-field-output.hxi",
			'interface pointer_field_output @target("x86_64-linux-gnu") @library("pointer_field_output") { opaque Context; struct holder { context: ptr<Context> @borrowed; } extern fn read(value: ptr<holder> @out) -> void; }'),
			pointerFieldMode = HxiProjection.cNatives(pointerFieldOutput)[0].argumentModes[0];
		expect(runtime.EnumOf.enumEq(pointerFieldMode, FixedOutput(8, 8, false)),
			"fixed-layout output metadata should flag structures with raw pointer fields for backend-specific validation");
		var fixedCalls = parseValidated("fixed-calls.hxi",
			'interface fixed_calls @target("portable-abi32") @library("fixed_calls") { struct position { x: i32; y: i32; } extern fn read_pointer(value: ptr<const<position>>) -> i32; extern fn sum_value(value: position) -> i32; extern fn make_value(seed: i32) -> position; }'),
			fixedCallNatives = HxiProjection.cNatives(fixedCalls),
			fixedCallProgram = compiler.Frontend.compile("function main():Int return 0;");
		fixedCallProgram.cNatives = fixedCallNatives;
		var restoredFixedCalls = CanonicalIrCodec.decode(CanonicalIrCodec.encode(fixedCallProgram)).cNatives;
		expect(runtime.EnumOf.enumEq(fixedCallNatives[0].argumentModes[0], FixedInput(8, 4, true))
			&& runtime.EnumOf.enumEq(fixedCallNatives[1].argumentModes[0], FixedValue(8, 4, true))
			&& fixedCallNatives[2].fixedResult != null
			&& fixedCallNatives[2].fixedResult.size == 8
			&& fixedCallNatives[2].fixedResult.alignment == 4
			&& restoredFixedCalls[2].fixedResult != null
			&& restoredFixedCalls[2].fixedResult.pointerFree,
			"fixed-layout aggregate inputs and results should retain their ABI metadata through canonical IR");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(data: ptr<u8> @out_buffer("size"), size: ptr<u32> @inout) -> void; }',
			"must be nullable");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(data: nullable<ptr<u8>> @out_buffer("missing"), size: ptr<u32> @inout) -> void; }',
			"references missing size parameter");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(data: nullable<ptr<u8>> @out_buffer("size"), size: ptr<u64> @inout) -> void; }',
			"must be ptr<u32>");
		var pointerArrays = parseValidated("pointer-arrays.hxi",
			'interface pointer_arrays @target("portable-abi64") @library("pointer_arrays") { extern fn read(seed: i32, values: nullable<ptr<utf8>> @out_array("count"), count: ptr<u32> @inout) -> i32; }');
		var pointerArraySource = HxiProjection.source(pointerArrays);
		expect(pointerArraySource.contains("function read(seed:Int):ReadOutResult")
			&& pointerArraySource.contains("__hxi_raw_read(seed, null, __out_count)")
			&& pointerArraySource.contains("__hxi_raw_read(seed, __out_values, __out_count)")
			&& pointerArraySource.contains("Array<Null<String>>")
			&& pointerArraySource.contains("__hxi_struct_get_utf8(__out_values"),
			"counted UTF-8 pointer outputs should project as a bounded query-and-copy array wrapper");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(values: nullable<ptr<utf8>> @out_array("count"), count: ptr<u32>) -> i32; }',
			"must use @inout");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(values: nullable<ptr<u8>> @out_array("count"), count: ptr<u32> @inout) -> i32; }',
			"UTF-8 pointer array");
		for (target in ["portable-abi32", "portable-abi64"]) {
			var voidBytes = parseValidated("void-input-bytes.hxi",
				'interface void_bytes @target("$target") @library("void_bytes") { extern fn send(data: ptr<const<void>> @in_array("size"), size: u64) -> i32; }');
			var voidByteSource = HxiProjection.source(voidBytes);
			expect(voidByteSource.contains("function send(data:std.bytes.Bytes)")
				&& voidByteSource.contains("data.length"),
				"counted void pointers should project as borrowed byte buffers with inferred counts");
		}
		expectError('interface bad @target("portable-abi64") { extern fn send(data: ptr<const<void>> @in_array("size"), size: i32) -> void; }',
			"requires an unsigned integer count parameter");
		for (type in [I32, I64])
			expect(compiler.ir.IrVerifier.validByteInputCount(type),
				"byte inputs must accept both ABI count widths");
		for (type in [Bool, F32, F64, RawPtr, ManagedBytes, Dyn])
			expect(!compiler.ir.IrVerifier.validByteInputCount(type),
				"byte inputs must reject non-integer count metadata");
		var typedArrays = parseValidated("typed-arrays.hxi",
			'interface typed_arrays @target("portable-abi64") @library("typed_arrays") { struct point { x: i32; y: i32; } extern fn map_points(values: ptr<const<point>> @in_array("count"), count: u64, results: ptr<point> @out_array("count")) -> i32; extern fn map_values(values: ptr<const<i16>> @in_array("count"), count: u64, results: ptr<u16> @out_array("count")) -> i32; }');
		var typedArraySource = HxiProjection.source(typedArrays);
		expect(typedArraySource.contains("function map_points(values:Array<point>):Map_pointsOutResult")
			&& typedArraySource.contains("values.length")
			&& typedArraySource.contains("Array<point>")
			&& typedArraySource.contains("__hxi_struct_slice(__out_results")
			&& typedArraySource.contains("function map_values(values:Array<Int>):Map_valuesOutResult")
			&& typedArraySource.contains("__hxi_struct_setI16(__array_values")
			&& typedArraySource.contains("__hxi_struct_getU16(__out_results"),
			"counted typed arrays should marshal scalar and fixed-layout structure values with 64-bit counts");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(values: ptr<i32> @out_array("count"), count: i32) -> void; }',
			"requires an unsigned integer type");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(values: ptr<const<i32>> @out_array("count"), count: u32) -> void; }',
			"requires a writable element pointer");
		expectError('interface bad @target("x86_64-linux-gnu") { opaque context; struct item { context: ptr<context> @borrowed; } extern fn read(values: ptr<item> @out_array("count"), count: u32) -> void; }',
			"cannot contain structures with pointer fields");
		var mixedText =
			'interface mixed @target("portable-abi64") @library("mixed") { struct point { x: i32; y: i32; } '
			+ 'extern fn read(n: i32, points: nullable<ptr<point>> @out_array("pointCount"), pointCount: ptr<u32> @inout, bytes: nullable<ptr<u8>> @out_buffer("byteCount"), byteCount: ptr<u32> @inout, total: ptr<i32> @out, last: ptr<point> @out) -> i32; '
			+ 'extern fn hinted(n: i32, points: nullable<ptr<point>> @out_array("pointCount") @initial_capacity(8), pointCount: ptr<u32> @inout, bytes: nullable<ptr<u8>> @out_buffer("byteCount"), byteCount: ptr<u32> @inout) -> i32; '
			+ 'extern fn fill(count: u32, xs: ptr<i32> @out_array("count"), ys: ptr<i32> @out_array("count"), sum: ptr<u64> @out) -> void; }',
			mixed = parseValidated("mixed-outputs.hxi", mixedText),
			mixedSource = HxiProjection.source(mixed);
		expect(mixedSource.contains("function read(n:Int):ReadOutResult")
			&& mixedSource.contains("public var points:Array<point>;")
			&& mixedSource.contains("public var bytes:std.bytes.Bytes;")
			&& mixedSource.contains("public var total:Int;")
			&& mixedSource.contains("public var last:point;")
			&& mixedSource.contains("__hxi_raw_read(n, null, __out_pointCount, null, __out_byteCount, __out_total, __out_last);")
			&& mixedSource.contains("__status = __hxi_raw_read(n, __out_points, __out_pointCount, __out_bytes, __out_byteCount, __out_total, __out_last);")
			&& mixedSource.contains("return new ReadOutResult(__status, __items_points, __out_bytes, __hxi_struct_getI32(__out_total, 0), __out_last);"),
			"queried arrays, buffers and output slots should share one query-and-fill wrapper");
		expect(mixedSource.contains("var __capacity_points:Int = 8;")
			&& mixedSource.contains("var __capacity_bytes:Int = 0;")
			&& mixedSource.contains("if (__hxi_struct_getI32(__out_pointCount, 0) > __capacity_points || __hxi_struct_getI32(__out_byteCount, 0) > __capacity_bytes) {"),
			"@initial_capacity should call once with storage and fill again only on overflow");
		expect(mixedSource.contains("function fill(count:Int):FillOutResult")
			&& mixedSource.contains("var __capacity_xs = count;")
			&& mixedSource.contains("var __capacity_ys = count;")
			&& mixedSource.contains("__hxi_raw_fill(count, __out_xs, __out_ys, __out_sum);"),
			"fixed-capacity arrays should combine with each other and with output slots in one call");
		var mixedNatives = HxiProjection.cNatives(mixed);
		expect(mixedNatives[0].argumentModes[1] == Output
			&& mixedNatives[0].argumentModes[2] == InputOutput
			&& runtime.EnumOf.enumEq(mixedNatives[0].argumentModes[3], BytesOutput(4))
			&& mixedNatives[0].argumentModes[4] == BytesSize,
			"each queried output should keep its own ABI modes");
		var rewritten = HxiWriter.write(mixed);
		expect(rewritten.contains('@out_array("pointCount") @initial_capacity(8)')
			&& HxiWriter.write(HxiParser.parse("mixed-roundtrip.hxi", rewritten)) == rewritten,
			"@initial_capacity should round-trip through HXI serialization");
		var queriedArray = 'values: nullable<ptr<i32>> @out_array("count"), count: ptr<u32> @inout';
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(a: nullable<ptr<i32>> @out_array("count"), b: nullable<ptr<u8>> @out_buffer("count"), count: ptr<u32> @inout) -> i32; }',
			"cannot share the @inout count");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read($queriedArray, extra: ptr<i32> @inout) -> i32; }',
			"cannot combine the @inout parameter");
		expectError('interface bad @target("x86_64-linux-gnu") { opaque context; extern fn read($queriedArray, result: ptr<nullable<ptr<context>>> @out @owned("release")) -> i32; extern fn release(value: ptr<context>) -> void; }',
			"cannot combine the owned output");
		expectError('interface bad @target("x86_64-linux-gnu") { opaque context; extern fn read($queriedArray) -> ptr<context> @owned("release"); extern fn release(value: ptr<context>) -> void; }',
			"cannot return an owned result");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(count: u32, values: ptr<i32> @out_array("count") @initial_capacity(4)) -> i32; }',
			"requires an output buffer or array sized by an @inout count");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(values: nullable<ptr<i32>> @out_array("count") @initial_capacity(0), count: ptr<u32> @inout) -> i32; }',
			"requires one positive integer element count");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(values: ptr<i32> @out_array("count"), count: ptr<u32> @inout) -> i32; }',
			"must be nullable for its size query");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn read(values: nullable<ptr<u8>> @out_array("count"), count: ptr<u32> @inout) -> i32; }',
			"bytes use @out_buffer");
		var narrowCount = parseValidated("narrow-array-count.hxi",
			'interface narrow_array_count @target("portable-abi64") @library("narrow_array_count") { extern fn send(values: ptr<const<u16>> @in_array("count"), count: u8) -> i32; }');
		expect(HxiProjection.source(narrowCount).contains("values.length > 255"),
			"counted input arrays should guard against narrowing into small unsigned native count types");
		var callbacks = parseValidated("callbacks.hxi",
			'interface callbacks @target("x86_64-linux-gnu") @library("callbacks") { callback Binary = fn(left: i32, right: i32) -> i32; extern fn apply(callback: Binary, left: i32, right: i32) -> i32; }');
		var callbackSource = HxiProjection.source(callbacks);
		expect(callbackSource.contains("typedef Binary = (left:Int, right:Int)->Int")
			&& callbackSource.contains("abstract BinaryCallback")
			&& callbackSource.contains("function takeError():Null<std.bytes.Bytes>")
			&& callbackSource.contains("extern function apply(arg0:BinaryCallback"),
			"callbacks should project typed functions behind explicitly owned native handles");
		var nullableCallbacks = parseValidated("nullable-callbacks.hxi",
			'interface callbacks @target("x86_64-linux-gnu") @library("callbacks") { callback Binary = fn(value: i32) -> i32; extern fn set(callback: nullable<Binary>) -> void; }');
		expect(HxiProjection.source(nullableCallbacks).contains("extern function set(arg0:Null<BinaryCallback>):Void"),
			"nullable callback parameters should project as nullable managed handles");
		var retainedCallbacks = parseValidated("retained-callbacks.hxi",
			'interface callbacks @target("x86_64-linux-gnu") @library("callbacks") { callback Frame = fn() -> void; extern fn set(callback: nullable<Frame> @retained) -> void; }');
		var retainedCallbackSource = HxiProjection.source(retainedCallbacks);
		switch retainedCallbacks.declarations[1] {
			case Function(_, [parameter], _, _, _, _, _, _) if (parameter.retained):
			case _:
				throw "retained callback metadata should be represented in the HXI model";
		}
		expect(retainedCallbackSource.contains("Native retains this callback beyond the call"),
			"retained callback lifetime should remain visible in the projected binding");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn set(value: i32 @retained) -> void; }',
			'can use @retained only with a callback type');
		var conventions = parseValidated("conventions.hxi",
			'interface conventions @target("i686-pc-windows-msvc") @library("calls") { callback Hook = fn(value: i32) -> i32 @callconv("stdcall"); extern fn invoke(hook: Hook) -> i32 @callconv("system"); }');
		var conventionSource = HxiProjection.source(conventions);
		expect(conventionSource.contains('std.bytes.Bytes.ofString("5>5@stdcall")')
			&& conventionSource.contains('@:cNative("calls", "invoke", "11>5@system")'),
			"calling conventions should be part of callback and function ABI identity");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn value() -> i32 @callconv("stdcall"); }',
			"only available for Windows");
		expectError('interface bad @target("x86_64-linux-gnu") { callback Value = fn() -> i32 @callconv("fastcall"); }',
			"unsupported calling convention");
		var returnedCallbacks = parseValidated("returned-callbacks.hxi",
			'interface callbacks @target("x86_64-linux-gnu") @library("callbacks") { callback Binary = fn(value: i32) -> i32; extern fn get() -> nullable<Binary>; }');
		var returnedCallbackSource = HxiProjection.source(returnedCallbacks);
		expect(returnedCallbackSource.contains("function fromNative(pointer:runtime.NativeHandle<\"native_pointer\">)")
			&& returnedCallbackSource.contains("function call(value:Int):Int")
			&& returnedCallbackSource.contains("function get():Null<BinaryCallback>"),
			"callback results should project typed callable wrappers over returned native code pointers");
		var callbackCompiler = newCompiler();
		callbackCompiler.addFfiInterface("callbacks.hxi",
			'interface callbacks @target("x86_64-linux-gnu") @library("callbacks") { callback Binary = fn(left: i32, right: i32) -> i32; extern fn apply(callback: Binary) -> i32; }');
		callbackCompiler.update("CallbackMain.hx",
			"import callbacks; function main():Int { var callback = new BinaryCallback(function(left:Int, right:Int) return left + right); return callbacks.apply(callback); }");
		callbackCompiler.analyze("CallbackMain");
		var handle = parseValidated("handle.hxi",
			'interface handles @target("x86_64-linux-gnu") @library("handles") { handle resource : u32; extern fn create() -> resource; extern fn use(value: resource) -> resource; }');
		switch handle.declarations[0] {
			case Handle("resource", Primitive("u32"), null, _):
			case _:
				throw "handle declarations should retain their fixed-width representation";
		}
		var handleSource = HxiProjection.source(handle);
		expect(handleSource.contains("abstract resource(Int) {")
			&& !handleSource.contains("abstract resource(Int) from Int to Int"),
			"generated resource handles should not implicitly convert through their shared integer representation");
		expectError('interface bad @target("x86_64-linux-gnu") { handle resource : u64; }',
			"requires an unsigned 32-bit representation");
		var handleCompiler = newCompiler();
		handleCompiler.addFfiInterface("handles.hxi",
			'interface handles @target("x86_64-linux-gnu") @library("handles") { handle resource : u32; extern fn create() -> resource; }');
		handleCompiler.update("HandleMain.hx",
			"import handles; function main():Int { var value:resource = new resource(); value = handles.create(); var raw:Int = value.rawValue; var reconstructed:resource = new resource(raw); return reconstructed.isValid() ? reconstructed.rawValue : 0; }");
		handleCompiler.compile("HandleMain");
		var ownedValueHandle = parseValidated("owned-value-handles.hxi",
			'interface owned_values @target("x86_64-linux-gnu") @library("owned_values") { handle resource : u32 @destroy("resource_destroy"); extern fn create_resource() -> resource @owned; extern fn lookup_resource() -> resource; extern fn create_resource_out(value: ptr<resource> @out @owned) -> i32; extern fn destroy_resource(value: resource) -> void @symbol("resource_destroy"); extern fn use_resource(value: resource) -> i32; }'),
			ownedValueHandleSource = HxiProjection.source(ownedValueHandle);
		expect(ownedValueHandleSource.contains("class Ownedresource")
			&& ownedValueHandleSource.contains("public function close():Bool")
			&& ownedValueHandleSource.contains("if (this.__closed) return false")
			&& ownedValueHandleSource.contains("owned_values.destroy_resource(__value)")
			&& !ownedValueHandleSource.contains("function create_resource(arg0")
			&& ownedValueHandleSource.contains("function create_resource():Ownedresource"),
			"an owned value handle should project as an explicit, idempotently closable owner");
		var ownedValueNatives = HxiProjection.cNatives(ownedValueHandle),
			createResourceNative =
				ownedValueNatives.find(native -> native.name == "owned_values.__hxi_raw_create_resource");
		expect(createResourceNative != null
			&& createResourceNative.pointerOwnership == "unspecified"
			&& createResourceNative.signature == ">6",
			"value-handle ownership should not alter the raw 32-bit C ABI result");
		var ownedHandleCompiler = newCompiler();
		ownedHandleCompiler.addFfiInterface("owned_values.hxi",
			'interface owned_values @target("x86_64-linux-gnu") @library("owned_values") { handle resource : u32 @destroy("resource_destroy"); extern fn create_resource() -> resource @owned; extern fn lookup_resource() -> resource; extern fn create_resource_out(value: ptr<resource> @out @owned) -> i32; extern fn destroy_resource(value: resource) -> void @symbol("resource_destroy"); extern fn use_resource(value: resource) -> i32; }');
		ownedHandleCompiler.update("OwnedValueHandleMain.hx",
			"import owned_values; function main():Int { var borrowed:resource = owned_values.lookup_resource(); var owner:Ownedresource = owned_values.create_resource(); var view:resource = owner.borrow(); var raw:Int = owner.rawValue; var out = owned_values.create_resource_out(); var outOwner:Ownedresource = out.value; owned_values.use_resource(view); owner.close(); owner.close(); outOwner.close(); return borrowed.isValid() && raw >= 0 && owner.isClosed() ? 0 : 1; }");
		ownedHandleCompiler.compile("OwnedValueHandleMain");
		var borrowedValueCloseCompiler = newCompiler();
		borrowedValueCloseCompiler.addFfiInterface("owned_values.hxi",
			'interface owned_values @target("x86_64-linux-gnu") @library("owned_values") { handle resource : u32 @destroy("resource_destroy"); extern fn lookup_resource() -> resource; extern fn destroy_resource(value: resource) -> void @symbol("resource_destroy"); }');
		borrowedValueCloseCompiler.update("OwnedValueHandleMain.hx",
			"import owned_values; function main():Int { return owned_values.lookup_resource().close() ? 1 : 0; }");
		var borrowedValueCloseRejected = false;
		try {
			borrowedValueCloseCompiler.compile("OwnedValueHandleMain");
		} catch (_:CompileError)
			borrowedValueCloseRejected = true;
		expect(borrowedValueCloseRejected, "borrowed value handles must not expose close()");
		var implicitValueOwnerCompiler = newCompiler();
		implicitValueOwnerCompiler.addFfiInterface("owned_values.hxi",
			'interface owned_values @target("x86_64-linux-gnu") @library("owned_values") { handle resource : u32 @destroy("resource_destroy"); extern fn lookup_resource() -> resource; extern fn destroy_resource(value: resource) -> void @symbol("resource_destroy"); }');
		implicitValueOwnerCompiler.update("OwnedValueHandleMain.hx",
			"import owned_values; function main():Int { var owner:Ownedresource = owned_values.lookup_resource(); return owner.rawValue; }");
		var implicitValueOwnerRejected = false;
		try {
			implicitValueOwnerCompiler.compile("OwnedValueHandleMain");
		} catch (_:CompileError)
			implicitValueOwnerRejected = true;
		expect(implicitValueOwnerRejected,
			"ordinary value-handle returns must remain borrowed unless @owned is explicit");
		var statusOwnedValue = parseValidated("status-owned-value.hxi",
			'interface status_owned @target("x86_64-linux-gnu") @library("status_owned") { handle window : u32 @destroy("window_destroy"); enum Status : i32 { OK = 0; FAILED = -1; } extern fn create_window() -> window @owned; extern fn window_destroy(value: window) -> Status @symbol("window_destroy"); }'),
			statusOwnedSource = HxiProjection.source(statusOwnedValue);
		expect(statusOwnedSource.contains("public function close():Null<Status>")
			&& statusOwnedSource.contains("return status_owned.window_destroy(__value)"),
			"status-returning destroy functions should preserve their ABI result in an idempotent owner close");
		var statusOwnerCompiler = newCompiler();
		statusOwnerCompiler.addFfiInterface("status_owned.hxi",
			'interface status_owned @target("x86_64-linux-gnu") @library("status_owned") { handle window : u32 @destroy("window_destroy"); enum Status : i32 { OK = 0; FAILED = -1; } extern fn create_window() -> window @owned; extern fn window_destroy(value: window) -> Status @symbol("window_destroy"); }');
		statusOwnerCompiler.update("StatusOwnerMain.hx",
			"import status_owned; function main():Int { var owner = status_owned.create_window(); var result:Null<Status> = owner.close(); owner.close(); return owner.isClosed() ? 0 : 1; }");
		statusOwnerCompiler.compile("StatusOwnerMain");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { handle resource : u32; extern fn create() -> resource @owned; }',
			'requires handle "resource" to declare @destroy');
		var handleMismatchCompiler = newCompiler();
		handleMismatchCompiler.addFfiInterface("typed_handles.hxi",
			'interface typed_handles @target("x86_64-linux-gnu") @library("typed_handles") { handle window : u32; handle monitor : u32; extern fn use_window(value: window) -> i32; }');
		handleMismatchCompiler.update("HandleMismatchMain.hx",
			"import typed_handles; function main():Int { var monitor:monitor = new monitor(); return typed_handles.use_window(monitor); }");
		var mismatchedHandleRejected = false;
		try {
			handleMismatchCompiler.compile("HandleMismatchMain");
		} catch (_:CompileError)
			mismatchedHandleRejected = true;
		expect(mismatchedHandleRejected, "a monitor handle must not be accepted by an API requiring a window handle");
		var abiBoolean = parseValidated("abi-bool.hxi",
			'interface abi_bool @target("x86_64-linux-gnu") @library("abi_bool") { type nk_bool = bool32; struct options { struct_size: u32 @struct_size; enabled: nk_bool; } extern fn get_enabled() -> nk_bool; extern fn set_enabled(value: nk_bool) -> i32; extern fn get_enabled_out(value: ptr<nk_bool> @out) -> i32; }');
		var abiBooleanSource = HxiProjection.source(abiBoolean);
		expect(abiBooleanSource.contains("function get_enabled():Bool")
			&& abiBooleanSource.contains("__hxi_struct_setI32(bytes, 0, 8)")
			&& abiBooleanSource.contains("value ? 1 : 0")
			&& abiBooleanSource.contains("getI32(this, 4) != 0"),
			"32-bit ABI booleans should project as Bool and versioned struct_size fields should initialize from their HXI layout");
		var abiBooleanCompiler = newCompiler();
		abiBooleanCompiler.addFfiInterface("abi_bool.hxi",
			'interface abi_bool @target("x86_64-linux-gnu") @library("abi_bool") { type nk_bool = bool32; struct options { struct_size: u32 @struct_size; enabled: nk_bool; } extern fn get_enabled() -> nk_bool; extern fn set_enabled(value: nk_bool) -> i32; }');
		abiBooleanCompiler.update("AbiBoolMain.hx",
			"import abi_bool; function main():Int { var value:options = cast std.bytes.Bytes.alloc(8); value.enabled = true; return value.enabled ? 1 : 0; }");
		abiBooleanCompiler.compile("AbiBoolMain");
		var opaqueCompiler = newCompiler();
		opaqueCompiler.addFfiInterface("opaque_handles.hxi",
			'interface opaque_handles @target("x86_64-linux-gnu") @library("opaque_handles") { opaque Context; opaque Window; type ContextAlias = Context; extern fn create_context() -> ptr<Context> @borrowed; extern fn maybe_context(value: i32) -> nullable<ptr<Context>> @borrowed; extern fn create_owned_context() -> ptr<Context> @owned("destroy_context"); extern fn maybe_create_owned_context() -> nullable<ptr<Context>> @owned("destroy_context"); extern fn create_owned_out(result: ptr<nullable<ptr<Context>>> @out @owned("destroy_context")) -> void; extern fn create_borrowed_out(result: ptr<nullable<ptr<Context>>> @out @borrowed) -> void; extern fn create_owned_status(result: ptr<nullable<ptr<Context>>> @out @owned("destroy_context")) -> i32; extern fn destroy_context(value: ptr<void>) -> void @symbol("destroy_context"); extern fn use_context(value: ptr<ContextAlias>) -> void; extern fn use_window(value: ptr<Window>) -> void; extern fn create_window() -> ptr<Window> @borrowed; }');
		opaqueCompiler.update("OpaqueMain.hx",
			"import opaque_handles; function main():Int { var context:Context = opaque_handles.create_context(); opaque_handles.use_context(context); var maybe:Null<Context> = opaque_handles.maybe_context(1); if (maybe != null) opaque_handles.use_context(maybe); context.isClosed(); var owner:OwnedContext = opaque_handles.create_owned_context(); opaque_handles.use_context(owner.borrow()); owner.isClosed(); owner.close(); var maybeOwner:Null<OwnedContext> = opaque_handles.maybe_create_owned_context(); if (maybeOwner != null) maybeOwner.close(); var outOwner:Null<OwnedContext> = opaque_handles.create_owned_out(); var outBorrowed:Null<Context> = opaque_handles.create_borrowed_out(); if (outOwner != null) outOwner.close(); if (outBorrowed != null) opaque_handles.use_context(outBorrowed); var statusOutput = opaque_handles.create_owned_status(); if (statusOutput.result != null) statusOutput.result.close(); if (statusOutput.status == 0) return 1; var window:Window = opaque_handles.create_window(); opaque_handles.use_window(window); return 0; }");
		opaqueCompiler.compile("OpaqueMain");
		var borrowedCloseCompiler = newCompiler();
		borrowedCloseCompiler.addFfiInterface("opaque_handles.hxi",
			'interface opaque_handles @target("x86_64-linux-gnu") @library("opaque_handles") { opaque Context; extern fn create_context() -> ptr<Context> @borrowed; }');
		borrowedCloseCompiler.update("OpaqueMain.hx",
			"import opaque_handles; function main():Int { opaque_handles.create_context().close(); return 0; }");
		var borrowedCloseRejected = false;
		try {
			borrowedCloseCompiler.compile("OpaqueMain");
		} catch (_:CompileError)
			borrowedCloseRejected = true;
		expect(borrowedCloseRejected, "borrowed opaque handles should not expose close()");
		var implicitBorrowCompiler = newCompiler();
		implicitBorrowCompiler.addFfiInterface("opaque_handles.hxi",
			'interface opaque_handles @target("x86_64-linux-gnu") @library("opaque_handles") { opaque Context; extern fn create_owned_context() -> ptr<Context> @owned("destroy_context"); extern fn destroy_context(value: ptr<void>) -> void @symbol("destroy_context"); extern fn use_context(value: ptr<Context>) -> void; }');
		implicitBorrowCompiler.update("OpaqueMain.hx",
			"import opaque_handles; function main():Int { opaque_handles.use_context(opaque_handles.create_owned_context()); return 0; }");
		var implicitBorrowRejected = false;
		try {
			implicitBorrowCompiler.compile("OpaqueMain");
		} catch (_:CompileError)
			implicitBorrowRejected = true;
		expect(implicitBorrowRejected, "owned opaque handles should require an explicit borrow() view");
		var opaqueCallbackCompiler = newCompiler();
		opaqueCallbackCompiler.addFfiInterface("opaque_callbacks.hxi",
			'interface opaque_callbacks @target("x86_64-linux-gnu") @library("opaque_callbacks") { opaque Context; callback Visit = fn(context: nullable<ptr<Context>>) -> void; extern fn visit(callback: Visit) -> void; }');
		opaqueCallbackCompiler.update("OpaqueCallbackMain.hx",
			"import opaque_callbacks; function main():Int { var callback = new VisitCallback(function(value:Null<Context>) {}); opaque_callbacks.visit(callback); callback.errorKind(); callback.takeError(); callback.close(); return 0; }");
		opaqueCallbackCompiler.analyze("OpaqueCallbackMain");
		var distinctOpaqueCompiler = newCompiler();
		distinctOpaqueCompiler.addFfiInterface("opaque_handles.hxi",
			'interface opaque_handles @target("x86_64-linux-gnu") @library("opaque_handles") { opaque Context; opaque Window; extern fn create_context() -> ptr<Context> @borrowed; extern fn use_window(value: ptr<Window>) -> void; }');
		distinctOpaqueCompiler.update("OpaqueMain.hx",
			"import opaque_handles; function main():Int { opaque_handles.use_window(opaque_handles.create_context()); return 0; }");
		var distinctOpaqueRejected = false;
		try {
			distinctOpaqueCompiler.compile("OpaqueMain");
		} catch (_:CompileError)
			distinctOpaqueRejected = true;
		expect(distinctOpaqueRejected, "distinct opaque native pointer handles should not be interchangeable");
		var genericOpaqueCompiler = newCompiler();
		genericOpaqueCompiler.addFfiInterface("opaque_handles.hxi",
			'interface opaque_handles @target("x86_64-linux-gnu") @library("opaque_handles") { opaque Context; extern fn create_context() -> ptr<Context> @borrowed; }');
		genericOpaqueCompiler.update("OpaqueMain.hx",
			"import opaque_handles; function main():Int { var raw:runtime.NativeHandle<\"native_pointer\"> = opaque_handles.create_context(); return 0; }");
		var genericOpaqueRejected = false;
		try {
			genericOpaqueCompiler.compile("OpaqueMain");
		} catch (_:CompileError)
			genericOpaqueRejected = true;
		expect(genericOpaqueRejected, "opaque handles should not implicitly erase their nominal type");
		var pointerCallback = parseValidated("pointer-callback.hxi",
			'interface pointers @target("x86_64-linux-gnu") @library("pointers") { opaque Context; callback Visit = fn(context: nullable<ptr<Context>>) -> void; }');
		expect(HxiProjection.source(pointerCallback)
			.contains('abstract Context(runtime.NativeHandle<"native_pointer">)')
			&& HxiProjection.source(pointerCallback).contains("context:Null<Context>"),
			"callback pointer arguments should project as borrowed typed handles");
		expectError('interface bad @target("x86_64-linux-gnu") { callback Invalid = fn() -> ptr<void>; }',
			"Callbacks support scalar, aggregate, and pointer arguments");
		var aggregateCallbacks = parseValidated("aggregate-callbacks.hxi",
			'interface aggregates @target("x86_64-linux-gnu") @library("aggregates") { struct point { x: i32; y: i32; } callback Transform = fn(value: point) -> point; }');
		var aggregateCallbackSource = HxiProjection.source(aggregateCallbacks);
		expect(aggregateCallbackSource.contains("typedef Transform = (value:point)->point")
			&& aggregateCallbackSource.contains("{8;4;5,5}>{8;4;5,5}"),
			"aggregate callbacks should retain their recursive ABI descriptor");
		var strings = parseValidated("strings.hxi",
			'interface strings @target("x86_64-linux-gnu") @library("strings") { callback Filter = fn(value: utf8) -> nullable<utf8>; extern fn check(value: utf8, optional: nullable<utf8>) -> i32; extern fn current() -> utf8 @borrowed; extern fn copy() -> utf8 @owned("release"); extern fn release(value: ptr<void>) -> void @symbol("release"); }');
		var stringSource = HxiProjection.source(strings),
			stringNatives = HxiProjection.cNatives(strings);
		expect(stringSource.contains("typedef Filter = (value:String)->Null<String>")
			&& stringSource.contains('std.bytes.Bytes.ofString("13>14")')
			&& stringSource.contains("extern function check(arg0:String, arg1:Null<String>):Int")
			&& stringNatives[0].signature == "13,14>5"
			&& stringNatives[1].signature == ">13",
			"UTF-8 strings should project explicit nullability and ABI descriptors");
		expectError(valid + "garbage", "Unexpected token");
		expectError(valid.replace("flags: u32;", "flags: u32 @offset(8);"), "Unsupported @offset");
		expectError(valid.replace("struct nk_options {", "struct nk_options @layout(16, 8) {"),
			"Unsupported @layout");
		expectError('interface bad @target("x86_64-linux-gnu") { struct empty { } }', "declares no fields");
		expectError('interface bad @target("x86_64-linux-gnu") { struct ring { next: ring; } }', "no fixed C layout");
		expectError('interface bad @target("x86_64-linux-gnu") { struct sized { tag: u8; size: u32 @struct_size; } }',
			"must be its first field");
		expectError(valid.replace("type nk_handle = u32;", "type nk_handle = u32; type nk_handle = u64;"),
			"Duplicate HXI declaration");
		expectError(valid.replace('@target("x86_64-linux-gnu")', "@target(42)"),
			"requires a string value");
		expectError(valid.replace("@nonBlocking", "@nonBlocking(1)"), "does not accept values");
		expectError(valid.replace("@nonBlocking", "@unknown"), "Unsupported @unknown metadata");
		expectError(valid.replace("ptr<const<nk_options>>", "nullable<i32>"),
			"nullable<> requires a pointer or callback type");
		var pointerPolicies = parseValidated("pointers.hxi",
			'interface pointers @target("x86_64-linux-gnu") @library("pointers") { opaque context; extern fn create() -> ptr<u8> @owned("context_destroy") @length("context_size"); extern fn current() -> nullable<ptr<context>> @borrowed; extern fn destroy(value: ptr<void>) -> void @symbol("context_destroy"); extern fn size() -> c_size @symbol("context_size"); }');
		switch pointerPolicies.declarations[1] {
			case Function(_, _, _, _, _, "cdecl", {ownership: Owned("context_destroy"), length: "context_size"}, _):
			case _:
				throw "owned pointer result policy was not retained";
		}
		expectError('interface bad @target("x86_64-linux-gnu") { opaque context; extern fn value() -> ptr<context> @borrowed @owned("free"); }',
			"cannot combine @borrowed and @owned");
		expectError('interface bad @target("x86_64-linux-gnu") { extern fn value() -> i32 @borrowed; }',
			"requires a pointer return type");
		expectError('interface bad @target("x86_64-linux-gnu") { opaque context; extern fn value() -> ptr<context> @borrowed @length("size"); }',
			"requires a pointer to byte-sized data");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn create() -> ptr<u8> @owned("missing_release"); }',
			"must name a function declared in interface");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { opaque context; extern fn create() -> ptr<context> @owned("release"); extern fn release(value: ptr<i32>) -> void @symbol("release"); }',
			"compatible input pointer");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn create() -> ptr<u8> @owned("release"); extern fn release(value: ptr<void>) -> i32 @symbol("release"); }',
			"return void");
		expectError('interface bad @target("x86_64-w64-windows-gnu") @library("bad") { extern fn create() -> ptr<u8> @owned("release"); extern fn release(value: ptr<void>) -> void @symbol("release") @callconv("system"); }',
			"must be cdecl");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn create() -> ptr<u8> @borrowed @length("missing_length"); }',
			"must name a function declared in interface");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn create(value: i32) -> ptr<u8> @borrowed @length("length"); extern fn length(value: u64) -> c_size @symbol("length"); }',
			"must match the pointer function ABI type");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn create() -> ptr<u8> @borrowed @length("length"); extern fn length() -> u32 @symbol("length"); }',
			"return target-sized unsigned size_t");
		expectError('interface bad @target("x86_64-w64-windows-gnu") @library("bad") { extern fn create() -> ptr<u8> @borrowed @length("length"); extern fn length() -> c_size @symbol("length") @callconv("system"); }',
			"must use calling convention");
		var spanCount = 'extern fn count(value: i32) -> c_size @symbol("count");';
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn values(value: i32) -> ptr<const<u16>> @span("count"); $spanCount }',
			"requires a pointer to 32- or 64-bit integers or 64-bit floats");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn values(value: i32) -> i32 @span("count"); $spanCount }',
			"requires a pointer to 32- or 64-bit integers or 64-bit floats");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn values(value: i32) -> ptr<const<u8>> @span("count") @length("count"); $spanCount }',
			"are exclusive");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn values(value: i32) -> ptr<f64> @span("count") @owned("release"); extern fn release(value: ptr<void>) -> void @symbol("release"); $spanCount }',
			"cannot be @owned");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn values(value: i32, out: ptr<i32> @out) -> ptr<const<f64>> @span("count"); $spanCount }',
			"requires plain input parameters");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn values(value: i32) -> ptr<const<f64>> @span("missing"); }',
			"must name a function declared in interface");
		expectError('interface bad @target("x86_64-linux-gnu") @library("bad") { extern fn values(value: i64) -> ptr<const<f64>> @span("count"); $spanCount }',
			"must match the pointer function ABI type");
		var spans = HxiParser.parse("spans.hxi",
			'interface spans @target("x86_64-linux-gnu") @library("spans") { extern fn values(value: i32) -> ptr<const<f64>> @span("count"); $spanCount }');
		expect(HxiWriter.write(spans).contains('extern fn values(value: i32) -> ptr<const<f64>> @span("count");'),
			"span results should round-trip through the HXI writer");
		var compiler = newCompiler();
		compiler.addFfiInterface("nativekit.hxi", valid);
		expect(compiler.ffi.interfaces().length == 1
			&& compiler.ffi.interfaces()[0].library == "nativekit", "compiler should retain validated FFI models");
		var portableSource =
			'interface portable @target("portable") @library("portable") { struct holder { tag: u8; data: ptr<void>; } extern fn read(value: ptr<const<holder>>) -> u8; }';
		var web = newCompiler();
		web.configure("web", "web", ["target=wasm32"]);
		web.addFfiInterface("portable.hxi", portableSource);
		expect(web.ffi.interfaces()[0].target == "portable-abi32" && web.nativeLayoutTarget() == "portable-abi32",
			"a Wasm build should lay a portable interface out for the 32-bit profile");
		var native = newCompiler();
		native.addFfiInterface("portable.hxi", portableSource);
		expect(native.ffi.interfaces()[0].target == "portable-abi64",
			"a native build should lay a portable interface out for the 64-bit profile");
		var switched = false;
		try
			native.configure("web", "web", ["target=wasm32"])
		catch (error:Dynamic)
			switched = ValueText.of(error).contains("laid out for");
		expect(switched, "a session should not switch profiles under its portable interfaces");
		var composed = newCompiler();
		composed.addFfiInterface("base.hxi",
			'interface base @target("x86_64-linux-gnu") @library("base") { struct point { x: i32; y: i32; } extern fn open(value: point) -> point; }');
		composed.addFfiInterface("dependent.hxi",
			'interface dependent @target("x86_64-linux-gnu") @library("dependent") @depends("base") { struct point { x: i32; y: i32; } extern fn open(value: point) -> point; extern fn draw(value: point) -> point; }');
		var dependentProjection = composed.modules.get("dependent");
		expect(dependentProjection != null
			&& !dependentProjection.source.text.contains("abstract point(")
			&& dependentProjection.source.text.contains("extern function __hxi_raw_draw(arg0:point):point;")
			&& dependentProjection.source.text
			.contains("function draw(arg0:point):point return point.__hxi_attach(__hxi_raw_draw(arg0));")
			&& !dependentProjection.source.text.contains("function open("),
			"dependent HXI projections should reuse shared declarations and omit duplicate natives");
		var composedNatives = composed.ffi.cNatives();
		expect(composedNatives.length == 2
			&& composedNatives[0].name == "base.__hxi_raw_open"
			&& composedNatives[1].name == "dependent.__hxi_raw_draw",
			"dependent HXI interfaces should contribute only their owned native functions");
		var unknownDependencyRejected = false;
		try {
			newCompiler().addFfiInterface("missing.hxi",
				'interface missing @target("x86_64-linux-gnu") @depends("does_not_exist") { }');
		} catch (_:Dynamic)
			unknownDependencyRejected = true;
		expect(unknownDependencyRejected, "unknown HXI dependencies should be rejected before projection");
		var projection = compiler.modules.get("nativekit");
		expect(projection != null
			&& projection.source.text
			.contains("abstract nk_options(std.bytes.Bytes) from std.bytes.Bytes to std.bytes.Bytes")
			&& projection.source.text.contains("var flags(get, set):")
			&& projection.source.text.contains('@:cNative("nativekit", "nk_open_v1", "11>6")')
			&& projection.source.text.contains('extern function nk_version():Int;'),
			"compiler should expose bridgeable HXI functions through a generated source module");
		var nested = parseValidated("nested.hxi",
			'interface nested @target("x86_64-linux-gnu") @library("nested") { struct point { x: i32; y: i32; } struct box { start: point; end: point; } }');
		var nestedSource = HxiProjection.source(nested);
		var readOnly = parseValidated("readonly.hxi",
			'interface readonly @target("x86_64-linux-gnu") @library("readonly") { type fixed = const<i32>; struct sample { value: fixed; size: i32; array: i32; byteSize: i32; arrayOf: i32; } }');
		var readOnlySource = HxiProjection.source(readOnly);
		expect(readOnlySource.contains("var value(get, never):Int")
			&& readOnlySource.contains("function get_value():Int")
			&& !readOnlySource.contains("function set_value(value:Int)"),
			"const scalar fields should project a read-only property");
		expect(readOnlySource.contains("var size(get, set):Int")
			&& readOnlySource.contains("var array(get, set):Int")
			&& readOnlySource.contains("static inline function byteSize():Int return 20")
			&& readOnlySource.contains("static function arrayOf(values:Array<sample>)")
			&& readOnlySource.contains("var __hxi_field_byteSize(get, set):Int")
			&& readOnlySource.contains("var __hxi_field_arrayOf(get, set):Int"),
			"record helpers should reserve their own names and preserve size and array as properties");
		expect(nestedSource.contains("function get_start():point")
			&& nestedSource.contains("__hxi_struct_copy"),
			"nested fixed-layout structs should project typed copy accessors");
		var pointerFields = parseValidated("pointer-fields.hxi",
			'interface fields @target("x86_64-linux-gnu") @library("fields") { opaque context; struct holder { context: nullable<ptr<context>> @borrowed; } }');
		switch pointerFields.declarations[1] {
			case Structure(_, [{ownership: Borrowed}], _):
			case _:
				throw "borrowed pointer field policy was not retained";
		}
		expect(HxiProjection.source(pointerFields).contains("var context(get, set):"),
			"borrowed opaque pointer fields should project typed accessors");
		var arrays = parseValidated("arrays.hxi",
			'interface arrays @target("x86_64-linux-gnu") @library("arrays") { struct point { x: i32; y: i32; } struct values { bytes: array<u8, 4>; numbers: array<i32, 3>; points: array<point, 1>; } }');
		var arraySource = HxiProjection.source(arrays);
		expect(arraySource.contains("function get_numbers(index:Int):Int")
			&& arraySource.contains("function set_bytes_bytes")
			&& arraySource.contains("function get_points(index:Int):point"),
			"fixed scalar, byte, and nested structure arrays should project typed accessors");
		var gapped = parseValidated("gapped.hxi",
			'interface bad @target("x86_64-linux-gnu") @library("bad") { struct values { byte: u8; number: i32; tail: u8; } extern fn consume(value: values) -> void; }');
		expect(HxiProjection.cNatives(gapped)[0].signature == "{12;4;2,2,2,2,5,2,2,2,2}>0",
			"fixed-layout value records should keep interior and trailing padding in their ABI descriptor");
		expectError('interface bad @target("x86_64-linux-gnu") { opaque context; struct holder { context: ptr<context> @owned("destroy"); } }',
			"Owned pointer field");
		var borrowedBuffer = parseValidated("borrowed-buffer.hxi",
			'interface buffers @target("x86_64-linux-gnu") @library("buffers") { struct holder { data: ptr<const<void>> @borrowed @length_field("size"); size: u64; } }');
		var borrowedBufferSource = HxiProjection.source(borrowedBuffer);
		expect(borrowedBufferSource.contains("function get_data_bytes():std.bytes.Bytes")
			&& borrowedBufferSource.contains("__hxi_struct_copy_pointer(this, 0, 8, 8)")
			&& borrowedBufferSource.contains("function set_data_bytes(value:std.bytes.Bytes)")
			&& borrowedBufferSource.contains("__hxi_struct_roots(this, 3)[1] = value"),
			"borrowed structure buffers should project bounded copying accessors and retained setters");
		var borrowedArray = parseValidated("borrowed-array.hxi",
			'interface arrays @target("x86_64-linux-gnu") @library("arrays") { struct item { name: utf8; } struct holder { items: ptr<const<item>> @borrowed @length_field("count"); count: u32; } }');
		var borrowedArraySource = HxiProjection.source(borrowedArray);
		expect(borrowedArraySource.contains("static function arrayOf(values:Array<item>)")
			&& borrowedArraySource.contains("function set_items(values:Array<item>)")
			&& borrowedArraySource.contains("function set_items_packed(values:itemBuffer)")
			&& borrowedArraySource.contains("abstract itemBuffer(runtime.StructBufferStorage)")
			&& borrowedArraySource.contains("public function set_name(index:Int, value:String)")
			&& borrowedArraySource.contains("public function truncate(newLength:Int):Void")
			&& borrowedArraySource.contains("this.clearRootsRange(newLength, this.length)")
			&& borrowedArraySource.contains("item.arrayOf(values)")
			&& borrowedArraySource.contains("__hxi_struct_set_borrowed_bytes(this, 0, bytes)")
			&& borrowedArraySource.contains("__hxi_struct_roots(this, 3)[1] = bytes")
			&& borrowedArraySource.contains("__hxi_struct_setI32(this, 8, values.length)"),
			"borrowed structure arrays should pack elements, expose root-safe packed buffers, set their count, and retain the packed bytes");
		var borrowedStrings = parseValidated("borrowed-strings.hxi",
			'interface strings @target("x86_64-linux-gnu") @library("strings") { struct holder { paths: ptr<utf8> @borrowed @length_field("count"); count: u32; } }');
		var borrowedStringsSource = HxiProjection.source(borrowedStrings);
		expect(borrowedStringsSource.contains("function set_paths(values:Array<String>)")
			&& borrowedStringsSource.contains("function get_paths():Array<String>")
			&& borrowedStringsSource.contains("__hxi_struct_utf8_copy(values[index])")
			&& borrowedStringsSource.contains("roots[index + 1] = __text"),
			"borrowed UTF-8 pointer tables should expose managed string arrays with retained backing storage");
		var inputArrays = parseValidated("input-arrays.hxi",
			'interface inputs @target("x86_64-linux-gnu") @library("inputs") { enum status : i32 { OK = 0; FAIL = 1; } struct item { name: utf8; coords: array<f32, 4>; } extern fn send(items: ptr<const<item>> @in_array("count"), count: u32) -> status; extern fn paths(items: ptr<utf8> @in_array("count"), count: u32) -> i32; extern fn bytes(data: ptr<const<u8>> @in_array("size"), size: u32) -> i32; }');
		var inputArrayProfile = HxiProjectionProfile.parse("inputs.hxmap",
			'{"interface":"inputs","resultPolicies":{"status":{"successValue":"OK","failure":"Fail.fail","checkedSuffix":"_checked"}}}');
		var inputArraySource = HxiProjection.source(inputArrays, null, null, null, inputArrayProfile);
		expect(inputArraySource.contains("function send(items:Array<item>):Status")
			&& inputArraySource.contains("function send_packed(items:itemBuffer):Status")
			&& inputArraySource.contains("function send_packed_checked(items:itemBuffer):Void")
			&& inputArraySource.contains("var __array_items = items.__hxi_bytes();")
			&& inputArraySource.contains("public function set_coords(index:Int, elementIndex:Int, value:Float)")
			&& inputArraySource.contains("function paths(items:Array<String>):Int")
			&& inputArraySource.contains("function bytes(data:std.bytes.Bytes):Int")
			&& inputArraySource.contains("function bytes_slice(data:std.bytes.Bytes, offset:Int, length:Int):Int")
			&& inputArraySource.contains("std.bytes.Bytes.view(data, offset, length)")
			&& inputArraySource.contains("item.arrayOf(items)")
			&& inputArraySource.contains("items.length"),
			"input arrays should hide count parameters, project managed Haxe arrays, and emit zero-copy packed struct companions");
		expectError('interface bad @target("x86_64-linux-gnu") { struct holder { data: ptr<u8> @length_field("size"); size: u64; } }',
			"requires a borrowed byte, void, or structure pointer");
		expectError('interface bad @target("x86_64-linux-gnu") { struct holder { data: ptr<u8> @borrowed @length_field("missing"); size: u64; } }',
			"references missing field");
		compiler.update("Main.hx",
			"import nativekit; import nativekit.NativekitConstants; function main():Int return nativekit.nk_version() + NativekitConstants.NK_OK;");
		compiler.analyze("Main");
		expect(compiler.ffi.cNatives().length == 2 && compiler.ffi.cNatives()[1].name == "nativekit.nk_version",
			"compiler should retain executable C descriptors for projected functions");
		var constantCompiler = newCompiler();
		constantCompiler.addFfiInterface("fixture.hxi",
			'interface fixture @target("x86_64-linux-gnu") @library("fixture") { const VALUE = 16; }');
		constantCompiler.update("Main.hx",
			"import fixture; import fixture.FixtureConstants; class LayoutConstants { public static inline var HEADER:Int = FixtureConstants.VALUE; public static inline final TOTAL:Int = LayoutConstants.HEADER + 4; } function main():Int return LayoutConstants.TOTAL;");
		var constantResult = constantCompiler.compile("Main"),
			folded = false,
			runtimeRead = false;
		for (fn in constantResult.ir.functions) {
			if (IrRows.has(fn, IrOpcode.ConstInt, (body, row) -> body.aux(row) == 20))
				folded = true;
			if (IrRows.has(fn, IrOpcode.GlobalGet))
				runtimeRead = true;
		}
		var inlineStorage = false;
		for (field in constantResult.ir.staticFields)
			if (field.name.contains("LayoutConstants.") || field.name.contains("FixtureConstants."))
				inlineStorage = true;
		expect(folded && !runtimeRead && !inlineStorage,
			"inline HXI constants should lower to literals without runtime global reads or storage");
		var pointerDescriptors = HxiProjection.cNatives(pointerPolicies);
		expect(!pointerDescriptors[0].pointerNullable
			&& pointerDescriptors[1].pointerNullable, "pointer result nullability should survive IR projection");
		var duplicateRejected = false;
		try
			compiler.addFfiInterface("duplicate.hxi", valid)
		catch (_:Dynamic)
			duplicateRejected = true;
		expect(duplicateRejected, "compiler should reject duplicate FFI interface names");
		println("PASS: HXI parsing and semantic validation are separate stages");
	}

	/** What breaks the direct-call rule of the functions of `declarations`, as `function: reason` lines. */
	static function directCallBreaches(declarations:String):Array<String> {
		var model = parseValidated("rule.hxi", 'interface Rule @target("x86_64-linux-gnu") @library("rule") {\n'
			+ '\topaque rule_context;\n'
			+ '\thandle rule_window : u32;\n'
			+ '\tenum rule_mode : u8 { OFF = 0; ON = 1; }\n'
			+ '\tstruct rule_point { x: f32; y: f32; }\n'
			+ '\ttype rule_alias = rule_point;\n'
			+ '\tcallback rule_event = fn(context: ptr<rule_context>, user_data: nullable<ptr<void>>) -> void;\n'
			+ '\tcallback rule_bare = fn(value: i32) -> i32;\n'
			+ '\tcallback rule_record_event = fn(point: rule_point, user_data: nullable<ptr<void>>) -> void;\n'
			+ '\tcallback rule_record_result = fn(user_data: nullable<ptr<void>>) -> rule_point;\n'
			+ declarations
			+ '}\n');
		return [for (breach in HxiValidator.directCallBreaches(model, [])) '${breach.functionName}: ${breach.reason}'];
	}

	static function checkDirectCallRule():Void {
		var accepted =
			directCallBreaches('\textern fn integers(a: i8, b: u8, c: i16, d: u16, e: i32, f: u32, g: i64, h: u64, i: usize) -> c_long;\n'
			+ '\textern fn floats(a: f32, b: f64) -> f32;\n'
			+ '\textern fn flags(value: bool32, mode: rule_mode) -> bool32;\n'
			+ '\textern fn pointers(context: ptr<rule_context>, optional: nullable<ptr<rule_context>>, point: ptr<const<rule_point>>) -> ptr<rule_context> @borrowed;\n'
			+ '\textern fn handles(window: rule_window) -> rule_window;\n'
			+ '\textern fn text(value: utf8) -> nullable<utf8> @borrowed;\n'
			+ '\textern fn bytes(data: ptr<const<u8>> @in_array("count"), count: u64) -> void;\n'
			+ '\textern fn output(base: i32, point: ptr<rule_point> @out) -> i32;\n'
			+ '\textern fn listen(callback: rule_event, user_data: nullable<ptr<void>>) -> void;\n');
		expect(accepted.length == 0,
			'scalars, pointers, handles, UTF-8, bytes, out-pointers and callbacks with user data follow the direct-call rule: $accepted');
		var rejected = directCallBreaches('\textern fn byValue(point: rule_point) -> void;\n'
			+ '\textern fn constByValue(point: const<rule_point>) -> void;\n'
			+ '\textern fn aliasByValue(point: rule_alias) -> void;\n'
			+ '\textern fn recordResult() -> rule_point;\n'
			+ '\textern fn noUserData(callback: rule_event) -> void;\n'
			+ '\textern fn bareCallback(callback: rule_bare, user_data: nullable<ptr<void>>) -> void;\n'
			+ '\textern fn recordCallback(callback: rule_record_event, user_data: nullable<ptr<void>>) -> void;\n'
			+ '\textern fn recordResultCallback(callback: rule_record_result, user_data: nullable<ptr<void>>) -> void;\n');
		var expected = [
			'byValue: passes record "rule_point" by value (point)',
			'constByValue: passes record "rule_point" by value (point)',
			'aliasByValue: passes record "rule_point" by value (point)',
			'recordResult: returns record "rule_point" by value',
			'noUserData: takes callback "rule_event" with no user_data pointer (callback)',
			'bareCallback: takes callback "rule_bare", which has no pointer to carry its closure (callback)',
			'recordCallback: takes callback "rule_record_event", which passes record "rule_point" by value',
			'recordResultCallback: takes callback "rule_record_result", which returns record "rule_point" by value'
		];
		expect(rejected.join("\n") == expected.join("\n"),
			'the direct-call rule reports each breach:\n${rejected.join("\n")}');
		println("PASS: the direct-call rule accepts scalars, pointers, handles and callbacks with user data, and reports records by value");
	}

	static function parseValidated(path:String, text:String, ?visible:Array<HxiDeclaration>):HxiInterface {
		var model = HxiParser.parse(path, text);
		HxiValidator.validate(model, visible == null ? [] : visible);
		return model;
	}

	static function expectError(text:String, message:String):Void {
		try {
			parseValidated("invalid.hxi", text);
			throw 'expected "$message"';
		} catch (error:CompileError) {
			expect(error.diagnostic.code == "E3001"
				&& error.diagnostic.message.contains(message), 'expected HXI diagnostic "$message"');
		}
	}

	static function expectProfileError(action:Void->Void, message:String):Void {
		var errorMessage:Null<String> = null;
		try
			action()
		catch (error:Dynamic)
			errorMessage = ValueText.of(error);
		expect(errorMessage != null && errorMessage.contains(message),
			'expected projection profile error containing "$message"');
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
