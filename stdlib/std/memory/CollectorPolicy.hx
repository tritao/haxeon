package std.memory;

/**
 * How full and young collections and marking are arranged, for `Collector.setPolicy`. The policies exclude one another: the
 * runtime marks concurrently or keeps young collections on, never both.
 */
enum CollectorPolicy {
	/**
	 * Every collection is a whole one that stops the program: young collections are off until another policy, whatever
	 * they would cost and whatever `HL_GC_YOUNG` says.
	 */
	FullOnly;

	/**
	 * Marking stops the program, and the runtime turns young collections on where its own measurements say they pay, or
	 * keeps them on in a process started with `HL_GC_YOUNG=1`.
	 */
	AutoYoung;

	/**
	 * Young collections stay on from now, for a process that knows they pay, such as a server that keeps much alive and
	 * collects between its requests: `collect` then costs what was allocated since the last collection, and a full one comes
	 * once what survived them passes the trigger (`minimumTriggerBytes`, or `liveTriggerRatio` of what is alive).
	 */
	KeepYoung;

	/**
	 * Full collections mark on worker threads while the program runs, which pauses only twice per collection and briefly, for
	 * a write barrier on pointer stores while a mark is under way. There are no young collections meanwhile.
	 */
	ConcurrentMark;
}
