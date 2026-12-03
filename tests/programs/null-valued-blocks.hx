// A null that is a block's value, a conditional's or a try expression's, assigned to a local typed by its assignments:
// wrapped where it is written once the local's type is known to be nullable.
class Failure {
	public final code:Int;

	public function new(code:Int)
		this.code = code;
}

function touch():Void {}

function pick(fail:Bool):Null<Failure> {
	var result;
	if (!fail)
		result = {touch();
		null;
		};
	else
		result = new Failure(42);
	return result;
}

function direct(fail:Bool):Null<Failure> {
	var result:Null<Failure> = fail ? new Failure(42) : {touch();
	null;
	};
	return result;
}

function either(fail:Bool, quiet:Bool):Null<Failure> {
	var result;
	if (!fail)
		result = quiet ? null : null;
	else
		result = new Failure(42);
	return result;
}

function caught(fail:Bool):Null<Failure>
	return try {
		if (fail)
			throw new Failure(42);
		null;
	} catch (error:Failure) error;

function main():Int {
	var a = pick(true), b = caught(true);
	if (pick(false) != null || direct(false) != null || either(false, true) != null || caught(false) != null)
		return 1;
	return a != null && b != null && either(true, false) != null ? a.code : 2;
}
