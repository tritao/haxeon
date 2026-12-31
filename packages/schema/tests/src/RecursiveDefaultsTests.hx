import std.schema.BlockHeader;
import std.schema.Hxon;
import std.schema.Schema;
import std.test.Expect;

struct Computed {
	public final x:Int;
	public final y:Int = 3 + 4;
	public final ratio:Float = (1.0 + 2) / 4;
	public final label:String = "a" + "b";
	public final off:Bool = !true || false;
	public final tags:Array<String> = ["a", "b"];
	public final none:Array<Int> = [];
	public final spare:Null<Array<Int>> = [1];
}

struct ComputedHost {
	public final at:Computed;
	public final spots:Array<Computed>;
}

struct Chain {
	public final n:Int = 1 + 1;
	public final next:Array<Chain>;
}

struct ChainHost {
	public final chain:Chain;
}

struct Node {
	public final header:BlockHeader;
	public final size:Int = 2 * 5;
	public final node:Array<Node>;
}

struct Forest {
	public final node:Array<Node>;
}

@:test function computedInlineDefaultsAreFilled():Void {
	final bound = Hxon.bindStruct<ComputedHost>('ComputedHost { at = { x = 1 } spots = [{ x = 2, y = 1 }] }').unwrap()
		.value;
	Expect.that(bound.at.y == 7 && bound.at.label == "ab" && !bound.at.off);
	Expect.equal(bound.at.ratio, 0.75);
	Expect.equal(bound.at.tags.join(","), "a,b");
	Expect.that(bound.at.none.length == 0);
	Expect.that(bound.spots[0].y == 1 && bound.spots[0].tags.length == 2);
}

@:test function computedRootDefaultsAreFilled():Void {
	final bound = Hxon.bindStruct<Computed>('Computed { x = 1 }').unwrap().value;
	Expect.that(bound.y == 7 && bound.label == "ab" && bound.tags.length == 2 && bound.none.length == 0);
	Expect.equal(bound.spare?.length ?? 0, 1);
	Expect.that(Hxon.bindStruct<Computed>('Computed { x = 1 spare = null }').unwrap().value.spare == null);
	// Only a default excuses a field.
	Expect.that(Hxon.bindStruct<Computed>('Computed { y = 1 }').isErr());
	Expect.equal(Hxon.decode<Computed>('Computed { x = 1 }').unwrap().spare?.length ?? 0, 1);
}

@:test function recursiveInlineRecords():Void {
	final bound = Hxon.bindStruct<ChainHost>('ChainHost { chain = { next = [{ n = 5, next = [{ next = [] }] }] } }')
		.unwrap().value;
	Expect.equal(bound.chain.n, 2);
	Expect.equal(bound.chain.next[0].n, 5);
	Expect.equal(bound.chain.next[0].next[0].n, 2);
}

typedef Step = {
	final next:Null<Step>;
	final tag:Null<String>;
}

struct LinkedHost {
	public final link:Step;
}

@:test function recursiveNullableTypedef():Void {
	final bound =
		Hxon.bindStruct<LinkedHost>('LinkedHost { link = { next = { next = { tag = "c" } } } }').unwrap().value;
	Expect.equal(bound.link.next?.next?.tag ?? "", "c");
}

@:test function typeInfoRecordsDefaultsAndRecursiveRecords():Void {
	final info = typeInfo<Computed>();
	final fields = [for (field in info.fields) field.name => field];
	Expect.that(fields.get("x")?.hasDefault == false);
	Expect.that(fields.get("y")?.defaultValue?.value == 7);
	Expect.that(fields.get("tags")?.hasDefault == true && fields.get("tags")?.defaultValue == null);
	final forest = typeInfo<Forest>();
	final element = forest.fields[0].arguments[0];
	final records = runtime.TypeInfo.recordFields(forest);
	final fieldsOfElement = records.get(element.type);
	if (fieldsOfElement == null) throw "no record for a recursive node";
	final nested = fieldsOfElement.filter(field -> field.name == "node");
	Expect.equal(nested.length, 1);
	final again = nested[0].arguments[0];
	Expect.that(again.recursive && again.fields.length == 0 && records.get(again.type) != null);
}

@:test function recursiveChildBlocks():Void {
	final schema = Schema.fromStruct(typeInfo<Forest>()).unwrap();
	Expect.equal(schema.kinds().join(","), "Forest,node");
	final rule = schema.rule("node");
	Expect.equal(rule == null ? "" : rule.children.join(","), "node");
	final bound = Hxon.bindStruct<Forest>('Forest { node "a" { node "b" { size = 3 node "c" {} } } }').unwrap().value;
	final top = bound.node[0];
	Expect.equal(top.size, 10);
	Expect.equal(top.node[0].size, 3);
	Expect.equal(top.node[0].node[0].header.labels[0], "c");
}
