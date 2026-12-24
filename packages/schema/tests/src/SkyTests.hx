import std.expression.Context;
import std.schema.BlockHeader;
import std.schema.Hxon;
import std.schema.Schema;
import std.test.Expect;

struct Atmosphere {
	public final header:BlockHeader;
	public final haze:Float;
	public final height:Int;
}
struct CelestialBody {
	public final header:BlockHeader;
	public final kind:String;
	public final orbitPeriod:Int;
}
struct Clouds {
	public final header:BlockHeader;
	public final cover:Float;
}
struct Sky {
	public final header:BlockHeader;
	public final version:Int;
	public final assetId:String;
	public final atmosphere:Array<Atmosphere>;
	public final body:Array<CelestialBody>;
	public final clouds:Array<Clouds>;
}

@:test function skyBinding():Void {
	final source = Embed.text("sky.hxon");
	final schema =
		Schema.parse('schema "SkyProfile" {
   block "SkyProfile" {
     children=["atmosphere","body","clouds"]
     field "version" { type="Int" }
     field "assetId" { type="String" }
   }
   block "atmosphere" {
     field "haze" { type="Float" }
     field "height" { type="Int" }
   }
   block "body" {
     field "kind" { type="String" }
     field "orbitPeriod" { type="Int" }
   }
   block "clouds" { field "cover" { type="Float" } }
 }')
		.unwrap();
	final sky = Hxon.bind<Sky>(source, schema, new Context(), b -> b.kind).unwrap();
	final body = sky.value.body[0];
	Expect.that(body.header.kind == "body" && body.kind == "sun" && body.header.id == "57b5463d62161253");
	final haze = sky.document.roots[0].children[0].fields[0];
	final edited = sky.edit([{field: haze, value: Number(0.25, "")}]).unwrap();
	Expect.equal(edited.document.source, source.replace("0.15", "0.25"));
	Expect.that(edited.value.atmosphere[0].haze == 0.25);
}
