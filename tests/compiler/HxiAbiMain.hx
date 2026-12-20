import compiler.ffi.hxi.HxiAbi;
import compiler.ffi.hxi.HxiAbi.HxiAbiValue;
import compiler.ffi.hxi.HxiAbi.HxiIntegerSign;
import compiler.ffi.hxi.HxiParser;
import compiler.ffi.hxi.HxiProjection;
import compiler.ffi.hxi.HxiProjectionProfile;
import compiler.ffi.hxi.HxiSemantics.HxiSemanticParameterKind;
import compiler.ffi.hxi.HxiSemantics.HxiSemanticResultKind;
import compiler.ffi.hxi.HxiValidator;
import compiler.ir.Ir.IrCNativeArgumentMode;
import compiler.ir.Ir.IrType;

class HxiAbiMain {
	static function main():Void {
		var linux = parse("x86_64-linux-gnu"),
			windows = parse("x86_64-pc-windows-msvc");
		verifyValueRecordTargets();
		verifyScalarAlignment();
		expectInteger(linux.classify(compiler.ffi.hxi.HxiModel.HxiType.Primitive("c_long")), 64, Signed);
		expectInteger(windows.classify(compiler.ffi.hxi.HxiModel.HxiType.Primitive("c_long")), 32, Signed);
		expectInteger(linux.classify(compiler.ffi.hxi.HxiModel.HxiType.Primitive("c_char")), 8, PlainChar);
		switch linux.classify(compiler.ffi.hxi.HxiModel.HxiType
			.Nullable(compiler.ffi.hxi.HxiModel.HxiType.Primitive("utf8"))) {
			case Utf8Value(true):
			case _:
				throw "nullable UTF-8 ABI did not retain its contract";
		}
		expect(HxiProjection.source(linuxModel("x86_64-linux-gnu")).indexOf(":Int64") >= 0,
			"LP64 c_long should project as Int64");
		expect(HxiProjection.source(linuxModel("x86_64-pc-windows-msvc")).indexOf(":Int64") < 0,
			"LLP64 c_long should remain a 32-bit Int");
		var enumModel = HxiParser.parse("enum.hxi",
			'interface sample @target("x86_64-linux-gnu") @library("sample") { enum result : i32 { OK = 0; ERROR = -1; } extern fn check(value: result) -> result; }'),
			enumAbi = HxiAbi.forInterface(enumModel);
		switch enumAbi.functions()[0] {
			case {arguments: [EnumerationValue("result", 32, Signed)], result: EnumerationValue("result", 32, Signed)}:
			case _:
				throw "enum ABI did not retain its nominal type";
		}
		var callbackModel = HxiParser.parse("callback.hxi",
			'interface sample @target("x86_64-linux-gnu") @library("sample") { callback Binary = fn(left: i32, right: i32) -> i32; extern fn apply(callback: Binary) -> i32; }');
		switch HxiAbi.forInterface(callbackModel).functions()[0].arguments[0] {
			case CallbackValue("Binary", [IntegerValue(32, Signed), IntegerValue(32, Signed)], IntegerValue(32, Signed),
				false):
			case _:
				throw "callback ABI did not retain its typed signature";
		}
		var handleModel = HxiParser.parse("handle.hxi",
			'interface sample @target("x86_64-linux-gnu") @library("sample") { handle resource : u32; extern fn use(value: resource) -> resource; }'),
			handleAbi = HxiAbi.forInterface(handleModel);
		switch handleAbi.functions()[0] {
			case {arguments: [HandleValue("resource")], result: HandleValue("resource")}:
			case _:
				throw "handle ABI did not retain its nominal type";
		}
		var ownedModel = HxiParser.parse("owned.hxi",
			'interface owned @target("x86_64-linux-gnu") @library("owned") { handle resource : u32 @destroy("resource_destroy"); extern fn create() -> resource @owned; extern fn create_out(value: ptr<resource> @out @owned) -> i32; extern fn destroy(value: resource) -> void @symbol("resource_destroy"); }');
		HxiValidator.validate(ownedModel, []);
		var ownedFunctions = HxiAbi.forInterface(ownedModel).functions();
		switch ownedFunctions[0].semantics.result {
			case OwnedHandle("resource", "resource_destroy"):
			case _:
				throw "owned value handle result was not normalized with its destructor";
		}
		switch ownedFunctions[1].semantics.parameters[0].kind {
			case OutputHandle("resource", true, "resource_destroy"):
			case _:
				throw 'owned value handle output was not normalized independently of pointer ownership: ${ownedFunctions[1].semantics.parameters[0].kind}';
		}
		expect(ownedModel.declarations.length == 4, "owned handle fixture should parse all declarations");
		var semanticModel = HxiParser.parse("semantic.hxi",
			'interface semantic @target("x86_64-linux-gnu") @library("semantic") { callback Frame = fn() -> void; extern fn send(data: ptr<const<u8>> @in_array("size"), size: u32) -> i32; extern fn set(callback: nullable<Frame> @retained) -> void; }');
		HxiValidator.validate(semanticModel, []);
		var semanticFunctions = HxiAbi.forInterface(semanticModel).functions();
		switch semanticFunctions[0].semantics.parameters[0].kind {
			case InputBytes("size"):
			case _:
				throw "byte arrays were not normalized as counted input bytes";
		}
		switch semanticFunctions[1].semantics.parameters[0].kind {
			case RetainedCallback(_):
			case _:
				throw "retained callback semantics were not resolved";
		}
		var nativeKitModel = HxiParser.parse("nativekit.hxi",
			'interface NativeKit @target("x86_64-linux-gnu") @library("nativekit") { enum nk_result : i32 { NK_OK = 0; NK_ERROR = -1; } handle nk_window : u32 @destroy("nk_window_destroy"); extern fn nk_window_create(out_window: ptr<nk_window> @out @owned) -> nk_result; extern fn nk_window_destroy(window: nk_window) -> nk_result @symbol("nk_window_destroy"); extern fn nk_last_error() -> utf8; }');
		HxiValidator.validate(nativeKitModel, []);
		var nativeKitProfile = HxiProjectionProfile.parse("nativekit.hxmap",
			'{"interface":"NativeKit","typePrefix":"nk_","typeNames":{"nk_window":"WindowHandle"},"resultPolicies":{"nk_result":{"successValue":"NK_OK","diagnosticFunction":"nk_last_error","failure":"NativeKitStatus.failure","checkedSuffix":"_checked"}}}'),
			nativeKitPlan = HxiProjection.plan("nativekit.hxmap", nativeKitModel, null, null, null, nativeKitProfile),
			windowCreate = Lambda.find(nativeKitPlan.functions, fn -> fn.nativeName == "nk_window_create");
		if (windowCreate == null)
			throw "projection planner omitted nk_window_create";
		expect(windowCreate.outputs.length == 1
			&& windowCreate.outputs[0].type == "OwnedWindowHandle"
			&& windowCreate.outputs[0].owned
			&& windowCreate.outputs[0].destroy == "nk_window_destroy",
			"owned nk_window output planning should resolve its projected owner type and destructor");
		if (windowCreate.checked == null
			|| windowCreate.checked.name != "nk_window_create_checked"
			|| windowCreate.checked.returnType != "OwnedWindowHandle")
			throw "checked nk_window_create should return the planned owned handle value";
		var handleSource = HxiProjection.source(handleModel);
		expect(handleSource.indexOf("abstract resource(Int) {") >= 0
			&& handleSource.indexOf("function new(value:Int = 0)") >= 0
			&& handleSource.indexOf("function isValid():Bool return cast(this, Int) != 0") >= 0
			&& handleSource.indexOf("function get_rawValue():Int return cast this") >= 0
			&& handleSource.indexOf("\tid:") < 0,
			"handles should project as opaque value abstracts");
		switch linux.functions()[0] {
			case {
				name: "open",
				symbol: "open_v1",
				library: "sample",
				arguments: [PointerValue(64, false, "context", null)],
				result: IntegerValue(32, Signed)
			}:
			case _:
				throw "function ABI did not resolve";
		}
		var opaqueModel = HxiParser.parse("opaque.hxi",
			'interface sample @target("x86_64-linux-gnu") @library("sample") { opaque Context; opaque Window; type ContextAlias = Context; extern fn use_context(value: ptr<ContextAlias>) -> void; extern fn maybe_context(value: nullable<ptr<const<Context>>>) -> void; extern fn use_window(value: ptr<Window>) -> void; extern fn create_context() -> ptr<Context> @borrowed; extern fn maybe_return_context() -> nullable<ptr<Context>> @borrowed; extern fn create_owned_context() -> ptr<Context> @owned("destroy_context"); extern fn maybe_create_owned_context() -> nullable<ptr<Context>> @owned("destroy_context"); extern fn destroy_context(value: ptr<void>) -> void @symbol("destroy_context"); }'),
			opaqueAbi = HxiAbi.forInterface(opaqueModel);
		switch opaqueAbi.functions()[0].arguments[0] {
			case PointerValue(64, false, "Context", null):
			case _:
				throw "opaque pointer ABI should preserve its canonical pointee through aliases";
		}
		switch opaqueAbi.functions()[1].arguments[0] {
			case PointerValue(64, true, "Context", null):
			case _:
				throw "nullable const opaque pointer ABI should preserve its pointee identity";
		}
		switch opaqueAbi.functions()[3].result {
			case PointerValue(64, false, "Context", null):
			case _:
				throw "opaque pointer results should preserve their pointee identity";
		}
		switch opaqueAbi.functions()[4].result {
			case PointerValue(64, true, "Context", null):
			case _:
				throw "nullable opaque pointer results should preserve their pointee identity";
		}
		var opaqueSource = HxiProjection.source(opaqueModel);
		expect(opaqueSource.indexOf('abstract Context(runtime.NativeHandle<"native_pointer">) {') >= 0
			&& opaqueSource.indexOf("extern function use_context(arg0:Context):Void") >= 0
			&& opaqueSource.indexOf("extern function maybe_context(arg0:Null<Context>):Void") >= 0
			&& opaqueSource.indexOf("extern function use_window(arg0:Window):Void") >= 0
			&& opaqueSource.indexOf("extern function create_context():Context") >= 0
			&& opaqueSource.indexOf("extern function maybe_return_context():Null<Context>") >= 0
			&& opaqueSource.indexOf("abstract OwnedContext(runtime.NativeHandle<\"native_pointer\">)") >= 0
			&& opaqueSource.indexOf("function borrow():Context") >= 0
			&& opaqueSource.indexOf("extern function create_owned_context():OwnedContext") >= 0
			&& opaqueSource.indexOf("extern function maybe_create_owned_context():Null<OwnedContext>") >= 0,
			"opaque pointer types should project as distinct nominal Haxe handles");
		var borrowedOpaqueStart = opaqueSource.indexOf('abstract Context(runtime.NativeHandle<"native_pointer">) {'),
			ownedOpaqueStart = opaqueSource.indexOf('abstract OwnedContext(runtime.NativeHandle<"native_pointer">) {');
		expect(borrowedOpaqueStart >= 0
			&& ownedOpaqueStart > borrowedOpaqueStart
			&& opaqueSource.substr(borrowedOpaqueStart,
			ownedOpaqueStart - borrowedOpaqueStart).indexOf("function close()") < 0
			&& opaqueSource.substr(ownedOpaqueStart).indexOf("function close():Bool") >= 0,
			"only owned opaque results should expose close()");
		var opaqueNative = HxiProjection.cNatives(opaqueModel)[0];
		expect(opaqueNative.signature == "11>0", "opaque handle identity must not change the C pointer ABI signature");
		switch opaqueNative.arguments[0] {
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER):
			case _:
				throw "opaque Haxe handles should retain the generic native pointer ABI representation";
		}
		var opaqueResultNative = HxiProjection.cNatives(opaqueModel)[3];
		expect(opaqueResultNative.signature == ">11",
			"opaque pointer results must keep the generic C pointer ABI signature");
		switch opaqueResultNative.result {
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER):
			case _:
				throw "opaque Haxe handle results should retain the generic native pointer ABI representation";
		}
		var ownedOpaqueNative = HxiProjection.cNatives(opaqueModel)[5];
		expect(ownedOpaqueNative.signature == ">11"
			&& ownedOpaqueNative.pointerOwnership == "owned"
			&& ownedOpaqueNative.pointerRelease == "destroy_context",
			"owned opaque results should retain ownership metadata without changing the C pointer ABI");
		var opaqueProfile = HxiProjectionProfile.parse("opaque.hxmap",
			'{"interface":"sample","typeNames":{"Context":"ContextHandle"}}');
		HxiProjection.validateProfile("opaque.hxmap", opaqueModel, null, null, opaqueProfile);
		var mappedOpaqueSource = HxiProjection.source(opaqueModel, null, null, null, opaqueProfile);
		expect(mappedOpaqueSource.indexOf('abstract ContextHandle(runtime.NativeHandle<"native_pointer">)') >= 0
			&& mappedOpaqueSource.indexOf("abstract OwnedContextHandle(runtime.NativeHandle<\"native_pointer\">)") >= 0
			&& mappedOpaqueSource.indexOf("extern function use_context(arg0:ContextHandle):Void") >= 0
			&& mappedOpaqueSource.indexOf("extern function create_owned_context():OwnedContextHandle") >= 0,
			"opaque handle types should respect Haxe projection naming rules");
		var ownerCollisionModel = HxiParser.parse("owner-collision.hxi",
			'interface owner_collision @target("x86_64-linux-gnu") @library("owner_collision") { opaque Context; opaque OwnedContext; }'),
			ownerCollisionRejected = false;
		try {
			HxiProjection.validateProfile("owner-collision.hxmap", ownerCollisionModel, null, null,
				HxiProjectionProfile.parse("owner-collision.hxmap", '{"interface":"owner_collision"}'));
		} catch (_:Dynamic)
			ownerCollisionRejected = true;
		expect(ownerCollisionRejected, "generated owned opaque type names should participate in Haxe collision checks");
		var cycle = 'interface bad @target("x86_64-linux-gnu") { type a = b; type b = a; }';
		var rejected = false;
		try
			HxiValidator.validate(HxiParser.parse("cycle.hxi", cycle), [])
		catch (_:Dynamic)
			rejected = true;
		expect(rejected, "cyclic aliases should be rejected before ABI classification");
		Sys.println("PASS: HXI types classify for target C ABIs");
	}

	/** 64-bit scalars align to 8 except in System V i386 records, so a record of doubles passes by value on Wasm32. */
	static function verifyScalarAlignment():Void {
		for (entry in [
			{target: "wasm32-unknown-emscripten", align: 8},
			{target: "portable-abi32", align: 8},
			{target: "armv7-linux-androideabi", align: 8},
			{target: "i686-pc-windows-msvc", align: 8},
			{target: "i686-linux-gnu", align: 4},
			{target: "x86_64-linux-gnu", align: 8}
		]) {
			var abi = HxiAbi.forTarget(entry.target);
			for (primitive in ["f64", "i64"]) {
				var layout = abi.layout(compiler.ffi.hxi.HxiModel.HxiType.Primitive(primitive));
				expect(layout != null && layout.size == 8 && layout.align == entry.align,
					'${entry.target}: $primitive should align to ${entry.align}');
			}
		}
		var model = HxiParser.parse("vec3.hxi",
			'interface vectors @target("portable-abi32") @library("vectors") {'
			+ ' struct vec3 { x: f64; y: f64; z: f64; }'
			+ ' extern fn length(value: vec3) -> f64;'
			+ ' }');
		HxiValidator.validate(model, []);
		expect(Type.enumEq(HxiProjection.cNatives(model)[0].argumentModes[0], FixedValue(24, 8, true)),
			"portable-abi32: a record of doubles should pass by value");
	}

	static function verifyValueRecordTargets():Void {
		var targets = [
			{target: "x86_64-linux-gnu", pointerSize: 8},
			{target: "x86_64-pc-windows-msvc", pointerSize: 8},
			{target: "aarch64-linux-android21", pointerSize: 8},
			{target: "wasm32-unknown-unknown", pointerSize: 4}
		];
		for (entry in targets) {
			var model = HxiParser.parse('value-record-${entry.target}.hxi',
				'interface value_records @target("${entry.target}") @library("value_records") {'
				+ ' struct point { x: i32; y: i32; }'
				+ ' struct gapped { tag: i8; value: i32; }'
				+ ' extern fn read(value: ptr<const<point>>) -> i32;'
				+ ' extern fn write(value: ptr<point> @out) -> void;'
				+ ' extern fn update(value: ptr<point> @inout) -> void;'
				+ ' extern fn sum(value: point) -> i32;'
				+ ' extern fn make(seed: i32) -> point;'
				+ ' extern fn makeGapped(seed: i32) -> gapped;'
				+ ' }');
			HxiValidator.validate(model, []);
			var natives = HxiProjection.cNatives(model),
				source = HxiProjection.source(model);
			expect(natives.length == 6, '${entry.target}: value-record native count changed');
			expect(natives[0].pointerSize == entry.pointerSize, '${entry.target}: pointer ABI width changed');
			expect(Type.enumEq(natives[0].argumentModes[0], FixedInput(8, 4, true)),
				'${entry.target}: const struct* must lower as a fixed input');
			expect(Type.enumEq(natives[1].argumentModes[0], FixedOutput(8, 4, true)),
				'${entry.target}: struct* @out must lower as a fixed output');
			expect(Type.enumEq(natives[2].argumentModes[0], FixedInputOutput(8, 4, true)),
				'${entry.target}: struct* @inout must lower as fixed input/output');
			expect(Type.enumEq(natives[3].argumentModes[0], FixedValue(8, 4, true)),
				'${entry.target}: by-value struct input must retain aggregate storage');
			expect(natives[4].fixedResult != null && natives[4].fixedResult.size == 8
				&& natives[4].fixedResult.alignment == 4,
				'${entry.target}: by-value struct result lost its layout');
			expect(natives[5].signature == "5>{8;4;1,2,2,2,5}",
				'${entry.target}: gapped by-value result lost its padding');
			expect(source.indexOf('extern function read(arg0:point):Int;') >= 0
				&& source.indexOf('function write():point') >= 0
				&& source.indexOf('function update(value:point):point') >= 0,
				'${entry.target}: generated const, @out, and @inout Haxe signatures changed');
		}
	}

	static function parse(target:String):HxiAbi {
		return HxiAbi.forInterface(linuxModel(target));
	}

	static function linuxModel(target:String):compiler.ffi.hxi.HxiModel.HxiInterface {
		var source = 'interface sample @target("$target") @library("sample") {'
			+ ' opaque context; type result = c_int;'
			+ ' extern fn open(value: ptr<context>) -> result @symbol("open_v1");'
			+ ' extern fn longValue() -> c_long;'
			+ '}';
		return HxiParser.parse("sample.hxi", source);
	}

	static function expectInteger(value:HxiAbiValue, bits:Int, sign:HxiIntegerSign):Void
		switch value {
			case IntegerValue(actualBits, actualSign):
				expect(actualBits == bits && actualSign == sign, "integer ABI mismatch");
			case _:
				throw "expected integer ABI";
		}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
