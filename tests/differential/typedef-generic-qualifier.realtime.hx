// A typedef names its declaration's statics, constructors and values as the declaration does: a generic one without type
// arguments (`Box.of`, `Choice.Some`), a bound one with them (`IntChoice.Some`), and through another typedef (`Levels.High`).
enum abstract Level(Int) to Int {
	var Low = 1;
	var High = 2;
}

enum Opt<T> {
	Some(value:T);
	None;
}

class Holder<T> {
	public final items:Array<T>;

	public function new(items:Array<T>)
		this.items = items;

	public static function of<T>(items:Array<T>):Holder<T>
		return new Holder(items);
}

typedef LevelAlias = Level;
typedef Levels = LevelAlias;
typedef Box<T> = Holder<T>;
typedef Choice<T> = Opt<T>;
typedef IntChoice = Opt<Int>;

class Main {
	static function main():Void {
		var box = Box.of([7, 8]);
		var level:Level = Levels.High;
		var word = Choice.Some("abc");
		var number = IntChoice.Some(4);
		var total = switch word {
			case Some(value): (value:String).byteLength();
			case None: 0;
		}
		total += switch number {
			case Some(value): value;
			case None: 0;
		}
		Sys.println(box.items.length + " " + (LevelAlias.Low:Int) + " " + (level:Int) + " " + total);
	}
}
