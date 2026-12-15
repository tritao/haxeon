import compiler.compilation.ModuleFunctionEdges.RetentionEntry;
import compiler.compilation.RetentionDemand;
import compiler.compilation.RetentionDemand.RetentionScan;
import compiler.core.InternalError;
import compiler.query.QueryDatabase;
import compiler.semantic.DeclarationFacts;
import compiler.semantic.DeclarationFacts.UnitReads;

/** A generated owner's method roots a recursive chain. Only its last member names the enum whose helper closes the cycle. */
class RetentionDemandMain {
	static function main():Void {
		var facts = new DeclarationFacts(new QueryDatabase()), revision = facts.beginBuild(false);
		var scan = new RetentionScan(), known = ["Owner" => true, "Capture" => true], enums = ["Choice" => true];
		var chain = [for (i in 0...12000) facts.id(Unit, 'method$i')];
		function calls(id:Int, next:Int):Void
			facts.recordUnit(id, new UnitReads(revision, [next], "Module", [next]));
		for (i in 1...chain.length)
			calls(chain[i - 1], chain[i]);
		var last = chain[chain.length - 1];
		calls(last, chain[0]);
		calls(facts.id(Unit, "Owner.run"), chain[0]);
		var orphan = facts.id(Unit, "orphan");
		calls(orphan, orphan);

		function edge(name:String, classes:Array<String>, enums:Array<String>, ?owner:String):RetentionEntry
			return {
				name: name,
				owner: owner,
				enumHash: null,
				specialization: null,
				mentions: {classes: classes, enums: enums}
			};
		scan.roots.push(edge("main", ["Owner", "Source"], []));
		scan.byOwner.set("Owner", [edge("Owner.run", [], [], "Owner")]);
		scan.bySpecialization.set(facts.name(last), [edge(facts.name(last), [], ["Choice"])]);
		scan.byEnum.set("Choice", [edge("helper", ["Capture", "Owner"], [])]);

		var demand = new RetentionDemand(facts), visits = 0;
		demand.entries.push(scan.roots[0]);
		demand.drain(known, enums, (kind, name, into) -> {
			visits++;
			scan.members(kind, name, into);
		});
		demand.check(known, enums, scan);
		if (visits != chain.length + 3 || !demand.classes.exists("Capture") || demand.classes.exists("Source"))
			throw 'expected one visit per specialization, owner, capture and enum, got $visits';

		// With the root gone the cycle cannot keep itself alive.
		scan.roots.truncate(0);
		var empty = new RetentionDemand(facts);
		empty.drain(known, enums, scan.members);
		empty.check(known, enums, scan);
		function expectMismatch(actual:RetentionDemand, reason:String):Void {
			try {
				actual.check(known, enums, scan);
			} catch (error:InternalError) {
				if (error.message.indexOf(reason) >= 0)
					return;
				throw error;
			}
			throw 'retention check missed $reason';
		}
		expectMismatch(demand, "unreachable");
		// A specialization with no type mentions must also be compared.
		scan.requests.push(orphan);
		expectMismatch(empty, "missed specialization");
		Sys.println("PASS: generated demand follows deep cycles once and checks missing and stale roots");
	}
}
