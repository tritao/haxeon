package compiler.ir.reuse;

/**
 * How much of the program each IR stage looked at in a build, against how much it was given: what a warm build pays for the
 * program's size rather than for its edit (docs/design/COMPILER_FOUNDATIONS.md, gap 1). A stage is told which positions changed
 * (`IrStageChanges`) or compares them all; either way it says here what it compared and what it copied, so the count costs one
 * call per stage and is taken in every session. A metered build (`IrPassMeter`) tells no stage what changed, so its counts are
 * those of whole runs.
 */
class IrStageVisits {
	/** The stages, walks and summaries in the order they ran; one that ran again is there again. */
	public final names:Array<String> = [];

	/** By place in `names`, the positions it was given, compared, and copied from another list. */
	public final given:Array<Int> = [];

	public final compared:Array<Int> = [];
	public final copied:Array<Int> = [];

	/** The stages after which what changed was no longer known, where it was before them. */
	public final losses:Array<String> = [];

	/** The stages whose whole-program step was not told what changed, whatever it read (`IrFunctionPass.prepareRun`). */
	public final untold:Array<String> = [];

	/** Whether what changed was known after the last stage. */
	public var known(default, null) = false;

	public function new() {}

	public function add(name:String, given:Int, compared:Int, copied:Int = 0):Void {
		names.push(name);
		this.given.push(given);
		this.compared.push(compared);
		this.copied.push(copied);
	}

	/** After stage `name`, whether what changed is known (`IrStageChanges.previous`). */
	public function after(name:String, known:Bool):Void {
		if (this.known && !known)
			losses.push(name);
		this.known = known;
	}

	/** The places in `names` of what looked at more than half of a list, by comparing it or copying it. */
	public function whole():Array<Int>
		return [for (place in 0...names.length) if (2 * (compared[place] + copied[place]) > given[place]) place];

	/** The counts summed, then what looked at more than half of a list, the most first. */
	public function report():String {
		var allGiven = 0, allCompared = 0, allCopied = 0, whole = whole();
		for (place in 0...names.length) {
			allGiven += given[place];
			allCompared += compared[place];
			allCopied += copied[place];
		}
		whole.sort((left, right) -> compared[right] + copied[right] - compared[left] - copied[left]);
		return 'stage visits: compared $allCompared and copied $allCopied of $allGiven; whole: '
			+ [for (place in whole) '${names[place]}=${compared[place]}+${copied[place]}'].join(" ")
			+ "; changes lost after: "
			+ losses.join(" ")
			+ "; prepared untold: "
			+ untold.join(" ");
	}
}
