import haxeon.editor.ChangeDesc;
import haxeon.editor.ChangeDesc.ChangeSpan;
import haxeon.editor.ChangeDesc.MapMode;
import haxeon.editor.ChangeDesc.RangeTouch;

/** ChangeDesc semantics checked against mapPosition/compose/invert/touchesRange rules. */
class ChangeCheck {
	static var seed:Int = 12345;

	static function check(ok:Bool, label:String):Void
		if (!ok)
			throw Exception(label);

	static function random(limit:Int):Int {
		seed = (seed * 1103515245 + 12345) & 0x7fffffff;
		return (seed >> 8) % limit;
	}

	static function equalPosition(actual:Null<Int>, expected:Null<Int>, label:String):Void
		check(actual == expected, label + ": expected " + expected + " got " + actual);

	static function randomChange(length:Int):ChangeDesc {
		var spans:Array<ChangeSpan> = [];
		var position = 0;
		while (position <= length && random(3) != 0) {
			var start = position + random((length - position + 1).min(6));
			var end = start + random((length - start + 1).min(5));
			spans.push(ChangeSpan(start, end, random(5)));
			position = end + (end == start ? 1 : 0);
		}
		return ChangeDesc.fromSpans(length, spans);
	}

	static function insertion():Void {
		var change = ChangeDesc.replacement(10, 5, 5, 3);
		check(change.length == 10 && change.newLength == 13, "insertion lengths");
		equalPosition(change.mapPosition(5, -1), 5, "insertion before");
		equalPosition(change.mapPosition(5, 1), 8, "insertion after");
		equalPosition(change.mapPos(5, 1), 8, "mapPos alias");
		equalPosition(change.mapPosition(4, -1), 4, "before insertion");
		equalPosition(change.mapPosition(6, -1), 9, "after insertion");
		equalPosition(change.mapPosition(10, 1), 13, "document end");
		equalPosition(change.mapPosition(0, 1), 0, "document start");
	}

	static function deletion():Void {
		var change = ChangeDesc.replacement(10, 3, 7, 0);
		equalPosition(change.mapPosition(5, -1), 3, "deleted interior before");
		equalPosition(change.mapPosition(5, 1), 3, "deleted interior after");
		equalPosition(change.mapPosition(5, 1, MapMode.TrackDel), null, "tracked deleted interior");
		equalPosition(change.mapPosition(3, 1, MapMode.TrackDel), 3, "deletion start is not deleted");
		equalPosition(change.mapPosition(7, -1, MapMode.TrackDel), 3, "deletion end is not deleted");
		equalPosition(change.mapPosition(5, 1, MapMode.TrackBefore), null, "tracked before");
		equalPosition(change.mapPosition(7, 1, MapMode.TrackBefore), null, "end tracked before");
		equalPosition(change.mapPosition(3, 1, MapMode.TrackBefore), 3, "start tracked before");
		equalPosition(change.mapPosition(3, 1, MapMode.TrackAfter), null, "start tracked after");
		equalPosition(change.mapPosition(7, 1, MapMode.TrackAfter), 3, "end tracked after");
		equalPosition(change.mapPosition(8, -1), 4, "after deletion");
	}

	static function replacement():Void {
		var change = ChangeDesc.replacement(10, 2, 4, 5);
		equalPosition(change.mapPosition(2, -1), 2, "replacement start");
		equalPosition(change.mapPosition(2, 1), 2, "replacement start after");
		equalPosition(change.mapPosition(3, -1), 2, "replacement interior before");
		equalPosition(change.mapPosition(3, 1), 7, "replacement interior after");
		equalPosition(change.mapPosition(4, -1), 7, "replacement end");
		equalPosition(change.mapPosition(4, 1), 7, "replacement end after");
		equalPosition(change.mapPosition(3, 1, MapMode.TrackDel), null, "tracked replacement interior");
		var many = ChangeDesc.fromSpans(12, [ChangeSpan(1, 1, 2), ChangeSpan(5, 8, 1)]);
		check(many.length == 12 && many.newLength == 12 - 3 + 1 + 2, "multi-span lengths");
		equalPosition(many.mapPosition(1, -1), 1, "first insertion before");
		equalPosition(many.mapPosition(1, 1), 3, "first insertion after");
		equalPosition(many.mapPosition(9, -1), 9, "after both spans");
		var seen:Array<Int> = [];
		many.forEachChange((fromA, toA, fromB, toB) -> {
			seen.push(fromA);
			seen.push(toA);
			seen.push(fromB);
			seen.push(toB);
		});
		check(seen.join(",") == "1,1,1,3,5,8,7,8", "forEachChange: " + seen.join(","));
		check(ChangeDesc.none(7).empty && !change.empty, "empty flag");
		equalPosition(ChangeDesc.none(7).mapPosition(4, 1), 4, "identity mapping");
	}

	static function inversion():Void {
		var change = ChangeDesc.fromSpans(15, [ChangeSpan(2, 5, 4), ChangeSpan(10, 10, 3)]);
		var inv = change.invert();
		check(inv.length == change.newLength && inv.newLength == change.length, "invert swaps lengths");
		check(inv.invert().toString() == change.toString(), "double invert is identity");
		// Kept positions outside changed sections round-trip cleanly.
		for (pos in [0, 1, 6, 7, 8, 9, 11, 12, 14, 15]) {
			var mapped = change.mapPosition(pos, 1, MapMode.TrackDel);
			check(mapped != null, "kept pos maps non-null");
			if (mapped != null)
				equalPosition(inv.mapPosition(mapped, 1, MapMode.TrackDel), pos, "invert roundtrip " + pos);
		}
	}

	static function touches():Void {
		var change = ChangeDesc.replacement(20, 5, 10, 2);
		check(change.touchesRange(0, 4) == RangeTouch.None, "before change");
		check(change.touchesRange(0, 5) == RangeTouch.Touches, "adjacent to change start");
		check(change.touchesRange(7, 8) == RangeTouch.Covers, "inside change");
		check(change.touchesRange(3, 7) == RangeTouch.Touches, "overlapping change");
		check(change.touchesRange(10) == RangeTouch.Touches, "adjacent to change end");
		check(change.touchesRange(11, 19) == RangeTouch.None, "after change");
	}

	static function composition():Void {
		var first = ChangeDesc.replacement(10, 2, 5, 4);
		var second = ChangeDesc.replacement(11, 3, 3, 2);
		var both = first.compose(second);
		check(both.length == 10 && both.newLength == 13, "composed lengths");
		for (round in 0...500) {
			var length = random(30);
			var a = randomChange(length);
			var b = randomChange(a.newLength);
			var composed = a.compose(b);
			check(composed.length == length && composed.newLength == b.newLength, "composed lengths " + round);
			for (position in 0...length + 1) {
				var viaA = a.mapPosition(position, 1, MapMode.TrackAfter);
				var viaB = viaA == null ? null : b.mapPosition(viaA, 1, MapMode.TrackAfter);
				var direct = composed.mapPosition(position, 1, MapMode.TrackAfter);
				if (position < length) {
					check(viaB == direct,
						"composed character tracking " + round + " pos " + position + " a=" + a + " b=" + b + " c="
						+ composed + " via=" + viaB + " direct=" + direct);
				}
			}
			var identity = composed.compose(ChangeDesc.none(composed.newLength));
			check(identity.toString() == composed.toString(), "identity composition " + round);
			check(composed.invert().invert().toString() == composed.toString(), "composed double invert " + round);
		}
	}

	public static function run():Void {
		insertion();
		deletion();
		replacement();
		inversion();
		touches();
		composition();
		println("PASS ChangeDesc mapPosition, invert, touchesRange, compose");
	}
}
