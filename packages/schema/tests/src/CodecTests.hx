import std.schema.Hxon;
import std.schema.Schema;
import std.test.Expect;

struct Options {
	public final count:Int;
	public final title:String;
}

struct Config {
	public final options:Options;
	public final tags:Array<String>;
	public final enabled:Bool;
	public final ratio:Float;
	public final note:Null<String>;
}

@:test function optionsRoundtrip():Void {
	final value = new Options(3, "hello");
	final text = Hxon.encode(value).unwrap();
	final back = Hxon.decode<Options>(text).unwrap();
	Expect.equal(back.count, 3);
	Expect.equal(back.title, "hello");
}

@:test function nestedRoundtrip():Void {
	final config = new Config(new Options(-12, 'João "🌙"\n'), ["a", "b"], true, 1.25, null);
	final text = Hxon.encode(config).unwrap();
	final back = Hxon.decode<Config>(text).unwrap();
	Expect.equal(back.options.title, config.options.title);
	Expect.equal(back.options.count, -12);
	Expect.equal(back.tags.join(","), "a,b");
	Expect.that(back.enabled && back.note == null);
	Expect.that(back.ratio == 1.25);
	Expect.equal(text, Hxon.encode(back).unwrap());
}

@:test function defaults():Void {
	final schema =
		Schema.parse('schema "Flags" { block "Flags" { field "count" { type="Int" default=2*4 } field "title" { type="String" } } }')
		.unwrap();
	final value = Hxon.decode<Options>('Flags { title="test" }', schema).unwrap();
	Expect.equal(value.count, 8);
	Expect.that(Hxon.encode(value, schema).unwrap().startsWith("Flags {"));
}

@:test function rejectLossyInput():Void {
	for (source in [
		'Options { count=1 title="x" unknown=1 }',
		'Options #1 { count=1 title="x" }',
		'Options "x" { count=1 title="x" }',
		'Options { count=1 title="x" child {} }',
		'Options { count=1.5 title="x" }',
		'Options { count=2147483648 title="x" }',
		'Options { count=1mm title="x" }',
		'Options { count=1/0 title="x" }',
		'Options { count=1 title=2 }',
		'Options { count=1 }',
		'Options { count=1 title="x" ',
		'Options { count=Options.count title="x" }'
	]) {
		Expect.that(Hxon.decode<Options>(source).isErr(), source);
	}
	final doc =
		'Config { options = {count = 1, title = "ok", extra = true} tags = [] enabled = true ratio = 1.5 note = null }';
	Expect.that(Hxon.decode<Config>(doc).isErr(), "extra nested field");
}

struct Data {
	public final scale:Float;
	public final values:Array<Options>;
}

@:test function precision():Void {
	final data = new Data(1.25e-12, [new Options(-2147483648, "a"), new Options(2147483647, "b")]);
	final back = Hxon.decode<Data>(Hxon.encode(data).unwrap()).unwrap();
	Expect.that(back.scale == data.scale);
	Expect.equal(back.values[1].count, 2147483647);
	Expect.equal(back.values[0].count, -2147483648);
}

@:test function typedExpressions():Void {
	final source = 'Options { count=twice(3) title="x" }';
	final ctx = new std.expression.Context();
	Expect.that(Hxon.decode<Options>(source).isErr());
	ctx.functions.set("twice", args -> switch args[0] {
		case Number(n, ""): Ok(Number(n * 2, ""));
		default: Err("Expected scalar");
	});
	final decoded = Hxon.decode<Options>(source, null, ctx).unwrap();
	Expect.equal(decoded.count, 6);
	final bad = 'Data { scale=1 values=[{count=3,title="x",typo=true}] }';
	Expect.that(Hxon.decode<Data>(bad).isErr());
	final incompatible =
		Schema.parse('schema "Options" { block "Options" { field "count" { type="String" } field "title" { type="String" } } }')
		.unwrap();
	Expect.that(Hxon.encode(decoded, incompatible).isErr());
}

@:test function enrichedRecords():Void {
	final input = 'Config { options={count=6 / 2, title="home"} tags=[] enabled=false ratio=1e-3 note="ok" }';
	final cfg = Hxon.decode<Config>(input).unwrap();
	Expect.equal(cfg.options.count, 3);
	Expect.that(cfg.tags.length == 0 && !cfg.enabled && cfg.note == "ok");
	final copy = Hxon.decode<Config>(Hxon.encode(cfg).unwrap()).unwrap();
	Expect.that(copy.note == "ok" && copy.ratio == 0.001);
	final untyped = 'Config { options={title="missing count"} tags=[] enabled=false ratio=3 note=null }';
	Expect.that(Hxon.decode<Config>(untyped).isErr());
}

abstract CodecMetres(Float) {
	inline function new(value:Float) this = value;
	public var value(get, never):Float;
	inline function get_value():Float return this;
	public static inline function of(value:Float):CodecMetres return new CodecMetres(value);
}

abstract CodecCount(Int) {
	inline function new(value:Int) this = value;
	public var value(get, never):Int;
	inline function get_value():Int return this;
	public static inline function of(value:Int):CodecCount return new CodecCount(value);
}

struct AbstractSettings {
	public final length:CodecMetres;
	public final extra:Null<CodecMetres>;
	public final counts:Array<CodecCount>;
}

@:test function derivedScalarAbstractRoundtrip():Void {
	final input = new AbstractSettings(CodecMetres.of(2.5), null, [CodecCount.of(1), CodecCount.of(3)]);
	final encoded = Hxon.encode(input).unwrap();
	final decoded = Hxon.decode<AbstractSettings>(encoded).unwrap();
	Expect.equal(decoded.length.value, 2.5);
	Expect.that(decoded.extra == null);
	Expect.equal(decoded.counts.length, 2);
	Expect.equal(decoded.counts[1].value, 3);
}
