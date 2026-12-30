interface Solver {
	function count():Int;
}

class Plain implements Solver {
	public function new() {}

	public function count():Int
		return 1;
}

class Special implements Solver {
	public function new() {}

	public function count():Int
		return 2;

	public function extra():Int
		return 40;
}

class SpecialChild extends Special {
	public function new() {
		super();
	}
}

// A typedef names what it stands for, as in Haxe.
typedef SolverAlias = Solver;
typedef SpecialAlias = Special;

function check(solver:Solver):Int {
	if ((solver is Special)) {
		var special:Special = cast solver;
		return special.extra() + special.count();
	}
	return solver.count();
}

function main():Int {
	var plain:Solver = new Plain(),
		special:Solver = new Special(),
		child:Solver = new SpecialChild();
	if ((plain is Special))
		return 1;
	if (!(special is Special) || !(special is Solver) || !(plain is Solver))
		return 2;
	// A value typed as its class, and a subclass, pass an interface test too.
	var concrete = new SpecialChild();
	if (!(concrete is Solver) || ("text" is Solver) || (null is Solver))
		return 6;
	if (!(child is Special) || (special is SpecialChild))
		return 3;
	if (!(plain is Plain) || (special is Plain))
		return 4;
	if (!(special is SpecialAlias) || (plain is SpecialAlias) || !(plain is SolverAlias))
		return 7;
	if (check(plain) != 1)
		return 5;
	return check(special);
}
