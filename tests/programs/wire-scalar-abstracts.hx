import std.Int64;
import std.json.Json;
import std.wire.JsonWire;
import std.wire.JsonWireWriter;
import std.wire.MessagePack;
import std.wire.MessagePackWriter;

abstract Metres(Float) {
	inline function new(value:Float) this = value;
	public var value(get, never):Float;
	inline function get_value():Float return this;
	public static inline function of(value:Float):Metres return new Metres(value);
	public static inline function zero():Metres return new Metres(0.0);
	@:op(A == B) public static inline function eq(a:Metres, b:Metres):Bool return a.value == b.value;
	@:op(A != B) public static inline function neq(a:Metres, b:Metres):Bool return a.value != b.value;
}

abstract SubMetres(Metres) {
	inline function new(value:Metres) this = value;
	public var value(get, never):Float;
	inline function get_value():Float return this.value;
	public static inline function of(value:Float):SubMetres return new SubMetres(Metres.of(value));
}

abstract Count(Int) {
	inline function new(value:Int) this = value;
	public var value(get, never):Int;
	inline function get_value():Int return this;
	public static inline function of(value:Int):Count return new Count(value);
}

abstract Flag(Bool) {
	inline function new(value:Bool) this = value;
	public var value(get, never):Bool;
	inline function get_value():Bool return this;
	public static inline function of(value:Bool):Flag return new Flag(value);
}

abstract Label(String) {
	inline function new(value:String) this = value;
	public var value(get, never):String;
	inline function get_value():String return this;
	public static inline function of(value:String):Label return new Label(value);
}

abstract Stamp(Int64) {
	inline function new(value:Int64) this = value;
	public var value(get, never):Int64;
	inline function get_value():Int64 return this;
	public static inline function of(value:Int64):Stamp return new Stamp(value);
}

@:wire
struct RawPose {
	@:id(1) public final x:Float;
	@:id(2) public final opt:Null<Float>;
	@:id(3) public final xs:Array<Float>;
	@:id(4) public final m:Map<String, Float>;
}

@:wire
struct TypedPose {
	@:id(1) public final x:Metres;
	@:id(2) public final opt:Null<Metres>;
	@:id(3) public final xs:Array<Metres>;
	@:id(4) public final m:Map<String, Metres>;
}

@:wire @:omitNull
struct FullScalarAbstracts {
	public final len:Metres;
	public final optLen:Null<Metres>;
	public final sub:SubMetres;
	public final count:Count;
	public final optCount:Null<Count>;
	public final flag:Flag;
	public final label:Label;
	public final stamp:Stamp;
	public final arr:Array<Metres>;
	public final optArr:Array<Null<Metres>>;
	public final byName:Map<String, Metres>;
	public final byLabel:Map<Label, Metres>;
	public final byCount:Map<Count, Metres>;
}

@:wire
class DefaultedDims {
	@:id(1) public var required:Metres;
	@:id(2) public var fallback:Metres = Metres.of(7.5);
	@:id(3) public var origin:Metres = Metres.zero();
	@:id(4) public var neg:Metres = Metres.of(-1.25);

	public function new() {
		required = Metres.zero();
	}
}

@:wire
enum DimCommand {
	@:id(1) Move(dist:Metres);
	@:id(2) Optional(dist:Null<Metres>, steps:Null<Count>, tag:Null<Label>);
	@:id(3) Path(points:Array<Metres>);
}

@:wire(tag = "kind")
enum TaggedDimCommand {
	Step(dist:Metres, opt:Null<Metres>);
}

function main():Int {
	// 1. Byte-for-byte wire identity with raw Float across MessagePack, JsonWire, and plain Json.
	final raw = new RawPose(1.5, 2.25, [3.0, -4.5], ["b" => 2.0, "a" => 1.0]);
	final typed = new TypedPose(Metres.of(1.5), Metres.of(2.25), [Metres.of(3.0), Metres.of(-4.5)],
		["b" => Metres.of(2.0), "a" => Metres.of(1.0)]);
	if (MessagePack.encode(typed).compare(MessagePack.encode(raw)) != 0) return 1;
	if (JsonWire.encode(typed) != JsonWire.encode(raw)) return 2;
	if (Json.encode(typed) != Json.encode(raw)) return 3;

	final rawNull = new RawPose(0.5, null, [], []);
	final typedNull = new TypedPose(Metres.of(0.5), null, [], []);
	if (MessagePack.encode(typedNull).compare(MessagePack.encode(rawNull)) != 0) return 4;
	if (JsonWire.encode(typedNull) != JsonWire.encode(rawNull)) return 5;

	// 2. Full scalar-abstract struct round-trip (non-null and null with @:omitNull) across all codecs.
	final byLabel:Map<Label, Metres> = [];
	byLabel.set(Label.of("z"), Metres.of(9.0));
	byLabel.set(Label.of("a"), Metres.of(1.0));
	final byCount:Map<Count, Metres> = [];
	byCount.set(Count.of(2), Metres.of(20.0));
	byCount.set(Count.of(1), Metres.of(10.0));
	final full = new FullScalarAbstracts(Metres.of(1.25), Metres.of(2.5), SubMetres.of(3.75),
		Count.of(42), Count.of(-7),
		Flag.of(true), Label.of("beam"), Stamp.of(Int64.ofInt(987654)),
		[Metres.of(1.0), Metres.of(2.0)],
		[Metres.of(3.0), null],
		["k" => Metres.of(4.0)],
		byLabel,
		byCount);
	final fullMp = MessagePack.decode<FullScalarAbstracts>(MessagePack.encode(full)).unwrap();
	final fullJw = JsonWire.decode<FullScalarAbstracts>(JsonWire.encode(full)).unwrap();
	final fullJs = Json.decode<FullScalarAbstracts>(Json.encode(full)).unwrap();
	if (fullMp.len != Metres.of(1.25) || fullMp.optLen == null || fullMp.optLen.value != 2.5
		|| fullMp.sub.value != 3.75 || fullMp.count.value != 42 || fullMp.optCount == null
		|| fullMp.optCount.value != -7 || !fullMp.flag.value || fullMp.label.value != "beam"
		|| Int64.compare(fullMp.stamp.value, Int64.ofInt(987654)) != 0
		|| fullMp.arr.length != 2 || fullMp.arr[1].value != 2.0
		|| fullMp.optArr.length != 2 || fullMp.optArr[0] == null || fullMp.optArr[1] != null) return 6;
	final mpByName = fullMp.byName.get("k");
	final mpByLabel = fullMp.byLabel.get(Label.of("a"));
	final mpByCount = fullMp.byCount.get(Count.of(2));
	if (mpByName == null || mpByName.value != 4.0 || mpByLabel == null || mpByLabel.value != 1.0
		|| mpByCount == null || mpByCount.value != 20.0) return 7;
	if (fullJw.len != fullMp.len || fullJs.len != fullMp.len || fullJs.label.value != "beam") return 8;
	final jwByCount = fullJw.byCount.get(Count.of(1));
	final jsByCount = fullJs.byCount.get(Count.of(1));
	if (jwByCount == null || jwByCount.value != 10.0 || jsByCount == null || jsByCount.value != 10.0) return 9;

	final omitted = new FullScalarAbstracts(Metres.of(5.0), null, SubMetres.of(6.0),
		Count.of(1), null,
		Flag.of(false), Label.of("empty"), Stamp.of(Int64.ofInt(0)),
		[], [], [], [], []);
	final omittedJson = Json.encode(omitted);
	if (omittedJson.utf8Bytes().indexOf("optLen") >= 0 || omittedJson.utf8Bytes().indexOf("optCount") >= 0) return 10;
	final omittedBack = Json.decode<FullScalarAbstracts>(omittedJson).unwrap();
	final omittedMp = MessagePack.decode<FullScalarAbstracts>(MessagePack.encode(omitted)).unwrap();
	if (omittedBack.optLen != null || omittedBack.optCount != null || omittedMp.optLen != null) return 11;

	// 3. Inline scalar-abstract default initializers on a @:wire class.
	final onlyRequired = new MessagePackWriter();
	onlyRequired.writeMapHeader(1);
	onlyRequired.writeInt(1);
	onlyRequired.writeFloat(4.5);
	final defaulted = MessagePack.decode<DefaultedDims>(onlyRequired.getBytes()).unwrap();
	if (defaulted.required != Metres.of(4.5) || defaulted.fallback != Metres.of(7.5)
		|| defaulted.origin != Metres.zero() || defaulted.neg != Metres.of(-1.25)) return 12;

	final missingRequired = new JsonWireWriter();
	missingRequired.writeMapHeader(0);
	if (!JsonWire.decode<DefaultedDims>(missingRequired.getString()).isErr()) return 13;

	// 4. Enum payloads (numbered and internally tagged).
	final e1 = MessagePack.decode<DimCommand>(MessagePack.encode(Move(Metres.of(12.5)))).unwrap();
	switch e1 {
		case Move(d) if (d == Metres.of(12.5)):
		default: return 14;
	}
	final e2 = JsonWire.decode<DimCommand>(JsonWire.encode(Optional(null, Count.of(3), Label.of("ok")))).unwrap();
	switch e2 {
		case Optional(d, c, t) if (d == null && c != null && c.value == 3 && t != null && t.value == "ok"):
		default: return 15;
	}
	final e3 = MessagePack.decode<DimCommand>(MessagePack.encode(Path([Metres.of(1.0), Metres.of(2.0)]))).unwrap();
	switch e3 {
		case Path(ps) if (ps.length == 2 && ps[1] == Metres.of(2.0)):
		default: return 16;
	}
	final t1 = Json.decode<TaggedDimCommand>(Json.encode(Step(Metres.of(8.0), null))).unwrap();
	switch t1 {
		case Step(d, o) if (d == Metres.of(8.0) && o == null):
		default: return 17;
	}
	return 42;
}
