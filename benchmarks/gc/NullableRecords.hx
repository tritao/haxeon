// Retain every record so peak RSS includes the complete list.
class Record {
	public var temperature:Null<Float>;
	public var count:Null<Int>;
	public var ready:Null<Bool>;
	public var next:Null<Record>;

	public inline function new(i:Int, link:Null<Record>) {
		this.temperature = i * 0.5;
		this.count = i;
		this.ready = i % 2 == 0 ? false : null;
		this.next = link;
	}
}

class NullableRecords {
	public static function main() {
		var head:Null<Record> = null;
		for (i in 0...1000000)
			head = new Record(i, head);
		var length = 0;
		while (head != null) {
			var i = 999999 - length;
			if (head.temperature != i * 0.5 || head.count != i
				|| (i % 2 == 0 ? head.ready != false : head.ready != null))
				throw "Invalid record";
			length++;
			head = head.next;
		}
		if (length != 1000000)
			throw "Unexpected list length";
		println(length);
	}
}
