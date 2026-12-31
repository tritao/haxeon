using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.compilation.AllBackendsRegistry.AllBackendSessionCaches;
import compiler.ir.IrBody;
import compiler.ir.IrFunction;
import compiler.ir.IrPackedBody;
import compiler.ir.codec.IrFunctionStateEquality;

/**
 * A session holds the forms its IR stages made packed between builds (`IrStageMemos.pack`). Each packed form decodes to the body
 * it was made from, word for word, and the function then holds it undecoded: every one where the backend reads only the functions
 * a build changed, the forms that backend makes itself among them (`IrSharedRuntimeCalls`), all but the forms the program ended
 * with where it reads every function in each build. A warm build after packing, of an edit to a function body or to a value type
 * many functions read, writes the module a fresh build does, as it is and checking its reuse.
 */
@:access(compiler.ir.IrBody)
@:access(compiler.ir.reuse.IrStageMemos)
@:access(compiler.ir.reuse.IrStagePacking)
@:access(compiler.ir.reuse.IrFunctionValues)
class IrPackedBodyMain {
	static final posSource =
		"struct Pos { public final x:Int; public final y:Int; public function new(x:Int, y:Int) { this.x = x; this.y = y; } }";
	static final sumSource = "class Sum { public static function of(p:Pos):Int return p.x + p.y; }";
	static final useSource = "class Use { public static function run(n:Int):Int { var total = 0; "
		+ "for (i in 0...n) total += Sum.of(new Pos(i, n)); return total; } }";
	static final textSource =
		"class Text { public static function of(n:Int):Null<String> return n < 0 ? null : 'n=' + n; }";
	static final listSource = "class List { public static function of(n:Int):Array<Int> { var out:Array<Int> = []; "
		+ "for (i in 0...n) out.push(i); return out; } }";
	static final mainSource = "class Main { static function main():Int { var t = Text.of(2); "
		+ "return Use.run(3) + List.of(4).length + (t == null ? 0 : t.byteLength()); } }";

	static function initialSources():Map<String, String>
		return [
			"Pos.hx" => posSource,
			"Sum.hx" => sumSource,
			"Use.hx" => useSource,
			"Text.hx" => textSource,
			"List.hx" => listSource,
			"Main.hx" => mainSource
		];

	/**
	 * The lifecycle steps of `SessionState` and `SessionScope`: a build after sealing the session, and one after going through it
	 * cold, give a fresh build's module (checked by the reuse checks); the scratch is gone after each; a candidate starts with no
	 * retyped units; and releasing the scope leaves it none of its written values.
	 */
	static function sessionLifecycle():Void {
		var session = new Compiler("stdlib");
		session.options = new CompileOptions({checkReuse: true});
		for (name => source in initialSources())
			session.update(name, source);
		session.compile("Main");
		var state = @:privateAccess session.state, scope = @:privateAccess state.sessionScope;

		state.sealBetweenBuilds();
		expectLifecycle(scope.packedBetweenBuilds && !scope.bodiesToPack, "sealing did not pack the bodies");
		expectLifecycle(state.canonicalProvider.compute == null, "sealing kept the canonicalizer");
		expectNoScratch(state, "sealing");
		session.update("Sum.hx", sumSource.replace("p.x + p.y", "p.x + p.y + 1"));
		session.compile("Main");

		state = @:privateAccess session.state;
		compiler.core.ColdArena.during("out/ir-packed-body-cold", state.keepCold);
		expectLifecycle(!scope.bodiesToPack, "going through cold left bodies to pack");
		expectNoScratch(state, "going through cold");
		session.update("Sum.hx", sumSource.replace("p.x + p.y", "p.x + p.y + 2"));
		session.compile("Main");

		state = @:privateAccess session.state;
		state.recordFastBodyRetyped("Sum", []);
		expectLifecycle(!state.fastBodyRetypedUnits.exists("Sum"), "no units recorded a module");
		state.recordFastBodyRetyped("Sum", ["Sum.of"]);
		state.recordFastBodyRetyped("Sum", ["Sum.other"]);
		expectLifecycle(!state.copyForCandidate().fastBodyRetypedUnits.exists("Sum"),
			"a candidate took the retyped units");
		var retyped = state.consumeFastBodyRetyped().get("Sum");
		expectLifecycle(retyped != null && retyped.exists("Sum.of") && retyped.exists("Sum.other"),
			"lost retyped units");
		expectLifecycle(!state.fastBodyRetypedUnits.exists("Sum"), "consuming kept the retyped units");

		expectLifecycle(scope.pipelineSnapshot != null && scope.programUnits != null,
			"the build left no written values");
		scope.release();
		expectLifecycle(scope.pipelineSnapshot == null && scope.pipelineInputsCache == null
			&& scope.registrationSummary == null
			&& scope.retentionCache == null && scope.openedStructuresCache == null && scope.assemblySnapshot == null
			&& scope.programUnits == null && scope.demandWalkGivers == null && scope.demandIrSnapshot == null
			&& scope.unitCheck == null,
			"releasing the scope kept a written value");
	}

	static function expectNoScratch(state:compiler.compilation.SessionState, after:String):Void
		for (kind in state.queries.memoryByKind())
			expectLifecycle(kind.scratchBytes == 0,
				'${kind.name} holds ${kind.scratchBytes} scratch bytes after $after');

	static function expectLifecycle(holds:Bool, failure:String):Void
		if (!holds)
			throw "session lifecycle: " + failure;

	static function main():Void {
		for (check in [false, true]) {
			roundTrip(check, null);
			roundTrip(check, "wasm-gc");
			warmAfterPacking(check, "Sum.hx", sumSource.replace("p.x + p.y", "p.x + p.y + 1"));
			warmAfterPacking(check, "Pos.hx",
				posSource.replace("public final y:Int;", "public final y:Int; public final z:Int = 0;"));
		}
		numberedOnce();
		hlFunctionPacking();
		inlinedFormPacking();
		transposeAndAstSpanPacking();
		packedStringPoolRoundTrip();
		sessionLifecycle();
		println("IrPackedBodyMain: ok");
	}

	/**
	 * Packing a HashLink function with `keepReferencedSlots = true` (live patching) releases its decoded body and RLE-packs
	 * its debug locations while preserving `referencedSlots()`, `debugLocations`, `anchors()`, and `digestDebugLocations()`.
	 */
	static function hlFunctionPacking():Void {
		var locA = compiler.backend.hl.HlFunction.HlDebugLocation.inFile("A.hx", 10, 1, 10, 12, 0, 11, 0),
			locB = compiler.backend.hl.HlFunction.HlDebugLocation.inFile("A.hx", 20, 1, 20, 12, 12, 23, 0),
			locC = compiler.backend.hl.HlFunction.HlDebugLocation.inFile("B.hx", 5, 1, 5, 10, 0, 9, 0);
		var ops:Array<compiler.backend.hl.HlFunction.HlInstruction> = [
			Call0(0, 11),
			Call1(0, 22, 0),
			Call2(0, 11, 0, 1),
			CallN(0, 33, [0, 1]),
			StaticClosure(0, 44),
			InstanceClosure(0, 55, 0),
			StructGet(0, 0, 66, 0, 0, 0),
			StructSet(0, 0, 77, 0, 0, 0),
			Return(0)
		];
		var locs = [locA, locA, locA, locA, locB, locB, locB, locC, locC];
		var fn = new compiler.backend.hl.HlFunction(0, 1, [0, 1], ops, locs);
		var digestBefore = new compiler.core.WideDigest(), anchorsBefore:Map<Int, Int> = [];
		fn.digestDebugLocations(digestBefore, anchorsBefore, true);
		digestBefore.finish();
		var scratch = new compiler.core.Lz4Scratch();
		fn.pack(scratch, true);
		if (fn.bodyDecoded())
			throw "HlFunction.pack did not release its body and RLE-packable debug locations";
		if (!fn.hasDebugLocations() || fn.debugLocationCount() != locs.length)
			throw "HlFunction debug location count changed after pack";
		var slots = fn.referencedSlots(), expectedSlots = [11, 22, 33, 44, 55, 66, 77];
		if (slots.length != expectedSlots.length)
			throw 'expected ${expectedSlots.length} referenced slots, got ${slots.length}';
		for (i in 0...expectedSlots.length)
			if (slots[i] != expectedSlots[i])
				throw 'referenced slot $i: expected ${expectedSlots[i]}, got ${slots[i]}';
		var digestAfter = new compiler.core.WideDigest(), anchorsAfter:Map<Int, Int> = [];
		fn.digestDebugLocations(digestAfter, anchorsAfter, true);
		digestAfter.finish();
		if (digestBefore.first != digestAfter.first || digestBefore.second != digestAfter.second
			|| digestBefore.third != digestAfter.third || digestBefore.fourth != digestAfter.fourth)
			throw "HlFunction.digestDebugLocations differs after RLE packing";
		var decodedLocs = fn.debugLocations;
		if (decodedLocs.length != locs.length)
			throw "decoded HlFunction debug locations length mismatch";
		for (i in 0...locs.length)
			if (decodedLocs[i] != locs[i])
				throw 'decoded debug location $i mismatch';
	}

	/**
	 * Release-mode `IrInlinedForm` bodies with their own modified IR are packed between builds by `IrStageMemos.pack()`,
	 * and a subsequent warm edit still produces a module byte-identical to a fresh build.
	 */
	static function inlinedFormPacking():Void {
		var files = initialSources(), session = newCompiler(files, false);
		session.developmentMetadata = false;
		session.compile("Main");
		session.sessionScope.stageMemos.pack();
		var inliner = session.sessionScope.stageMemos.inliner();
		@:privateAccess {
			if (inliner.formsToPack.length != 0)
				throw "IrInlineQueries.pack left forms queued";
			for (slot in 0...inliner.cleaned.length)
				if (inliner.forms.verifiedIn(slot) != 0 && inliner.forms.value(slot).hasUnpackedBody())
					throw 'IrInlinedForm at slot $slot stayed unpacked after IrStageMemos.pack()';
		}
		var edited = sumSource.replace("p.x + p.y", "p.x + p.y + 7");
		files.set("Sum.hx", edited);
		session.update("Sum.hx", edited);
		var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		var freshSession = newCompiler(files, false);
		freshSession.developmentMetadata = false;
		var fresh = freshSession.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (warm.compare(fresh) != 0)
			throw "warm release build after IrInlinedForm packing differs from fresh build";
	}

	/**
	 * A query store's table writes a packed body once and holds no decode of it: the number is noted with the packed form, so the
	 * function stays packed, each later decode carries the number, and a function made of one adds no body to the next segment.
	 */
	static function numberedOnce():Void {
		var session = newCompiler(initialSources(), false);
		session.compile("Main");
		var memos = session.sessionScope.stageMemos, made = memos.packing.madeToPack.copy();
		var directory = "build/tests/packed-ir";
		platform.HostFiles.createDirectory(directory);
		var moved = compiler.core.ColdArena.during(directory, memos.pack);
		if (moved == 0 && platform.HostSystem.systemName() != "Windows")
			throw "packing moved no IR buffers to the cold arena";
		std.memory.Collector.collectFully();
		var packed = [for (fn in made) if (!fn.bodyDecoded()) fn];
		if (packed.length == 0)
			throw "packing held no form packed";
		var table = new compiler.ir.codec.IrFunctionTable();
		for (fn in packed)
			table.numberOf(fn);
		@:privateAccess {
			var writer = new compiler.query.QueryStore.QueryStoreWriter(), section = writer.beginSection();
			table.save(writer);
			writer.endSection(section);
			var written = table.nextBody, epoch = table.epoch;
			if (written != packed.length)
				throw 'the store wrote $written bodies for ${packed.length} packed functions';
			for (fn in packed) {
				if (fn.bodyDecoded())
					throw '${fn.name}: writing the store left a packed form held decoded';
				var number = fn.bodyNumberIn(epoch), decoded = fn.encodedBody();
				if (number < 0 || decoded.storeEpoch != epoch || decoded.storeNumber != number)
					throw '${fn.name}: a decode of a body the store wrote does not carry its number';
				table.numberOf(IrFunction.ofBody(decoded));
			}
			writer = new compiler.query.QueryStore.QueryStoreWriter();
			section = writer.beginSection();
			table.save(writer);
			writer.endSection(section);
			if (table.nextBody != written)
				throw "the store wrote again a body it had written packed";
		}
	}

	/**
	 * Every form a build made to pack decodes from its packed form to the same body, and is held packed after `pack`: also the
	 * forms the program ended with for HashLink (`target` null), which lowers again only what changed, and all but those for a
	 * `target` whose backend reads every function in each build.
	 */
	static function roundTrip(check:Bool, target:Null<String>):Void {
		var session = newCompiler(initialSources(), check, target);
		session.compile("Main");
		var memos = session.sessionScope.stageMemos,
			made = memos.packing.madeToPack.copy(),
			packable:Array<IrFunction> = [];
		if (made.length == 0)
			throw "the build made no form to pack";
		var scratch = new compiler.core.Lz4Scratch();
		for (fn in made) {
			var body = fn.encodedBody(), form = IrPackedBody.of(body, scratch);
			if (form == null)
				continue;
			packable.push(fn);
			var decoded = form.body();
			if (!decoded.frozen)
				throw '${fn.name}: its packed form decodes to a body not frozen';
			if (!IrFunctionStateEquality.sameBodies(body, decoded) || !sameWords(body, decoded))
				throw '${fn.name}: its packed form decodes to another body';
		}
		if (packable.length == 0)
			throw "no form the build made could be packed";
		var ended = memos.packing.endedWith.copy(), endedMade = 0;
		if ((ended.length == 0) != (target == null))
			throw '${target ?? "hl"}: the build ${target == null ? "named functions it ended with" : "named no function it ended with"}';
		memos.pack();
		var held = 0;
		for (fn in made) {
			var packs = packable.indexOf(fn) >= 0 && ended.indexOf(fn) < 0;
			if (packs == fn.bodyDecoded())
				throw '${fn.name}: after packing, ${packs ? "a form to pack is held decoded" : "a form to leave decoded is held packed"}';
			if (packs)
				held++;
			else if (packable.indexOf(fn) >= 0)
				endedMade++;
		}
		if (held == 0)
			throw "packing held no form packed";
		if (target != null && endedMade == 0)
			throw '$target: the program ended with no form the build made, so the test left none decoded';
		if (memos.packing.madeToPack.length != 0)
			throw "packing left forms to pack";
		if (target == null) {
			var shared = 0;
			var caches = session.sessionScope.backendCaches as? AllBackendSessionCaches
				?? throw Exception("Expected AllBackendSessionCaches");
			for (form in caches.hlFunctions.sharedCalls.values) {
				var fn = form == null ? null : form.result;
				if (fn == null)
					continue;
				shared++;
				if (fn.bodyDecoded())
					throw '${fn.name}: after packing, its form with shared runtime calls is held decoded';
			}
			if (shared == 0)
				throw "no function of the program calls a shared runtime helper";
		}
	}

	/** After the first build's forms are packed, the build of `path` changed to `text` writes a fresh build's module. */
	static function warmAfterPacking(check:Bool, path:String, text:String):Void {
		var files = initialSources(), session = newCompiler(files, check);
		session.compile("Main");
		session.sessionScope.stageMemos.pack();
		files.set(path, text);
		session.update(path, text);
		var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
			fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (warm.compare(fresh) != 0)
			throw 'after packing, the warm build of an edit to $path (checking reuse: $check) differs from a fresh one';
	}

	/** Whether the blocks of `left` and `right` hold the same columns, word for word. */
	static function sameWords(left:IrBody, right:IrBody):Bool {
		if (left.length != right.length || left.rowDataLength != right.rowDataLength
			|| left.operandPoolLength != right.operandPoolLength || left.intsLength != right.intsLength
			|| left.blocksLength != right.blocksLength || left.valuesLength != right.valuesLength
			|| left.argumentIdsLength != right.argumentIdsLength || left.bindingsLength != right.bindingsLength
			|| left.opcodesLength != right.opcodesLength)
			return false;
		for (word in 0...left.length)
			if (IrBody.load(left.currentBlock(), word) != IrBody.load(right.currentBlock(), word))
				return false;
		return true;
	}

	/**
	 * Verifies byte-plane transpose/untranspose (4-byte with zigzag and prefix, 8-byte quads) and `AstBody.pack`
	 * round-tripping both the syntax slab and shared `AstSpanSlab` across parsed and canonical bodies.
	 */
	static function transposeAndAstSpanPacking():Void {
		// 4-byte transpose + LZ4 with raw prefix and negative/boundary signed ints.
		var prefix = 7, words = 64, total = prefix + words * 4;
		var raw = std.bytes.Bytes.alloc(total);
		for (i in 0...prefix)
			raw.set(i, (i * 37 + 11) & 0xFF);
		for (i in 0...words) {
			var v = switch (i & 7) {
				case 0: 0;
				case 1: -1;
				case 2: 1;
				case 3: -2;
				case 4: 0x7FFFFFFF;
				case 5: -2147483648;
				case 6: i * 17 - 400;
				default: (i << 16) | i;
			};
			raw.setInt32(prefix + i * 4, v);
		}
		for (zigzag in [false, true]) {
			var transposed = std.bytes.Bytes.alloc(total);
			transposed.blit(0, raw, 0, prefix);
			std.compression.Lz4Block.transpose4(raw, prefix, transposed, prefix, words, zigzag);
			var compressed = std.compression.Lz4Block.compress(transposed, std.compression.Lz4Block.FAST);
			if (compressed != null) {
				var decoded = std.compression.Lz4Block.decompressTranspose4(compressed, 0, compressed.length, prefix,
					words,
					zigzag);
				if (decoded.compare(raw) != 0)
					throw 'Lz4.decompressTranspose4 mismatch (zigzag=$zigzag)';
			}
		}
		// AstBody packing: pack a compiled session's bodies (including shared AstSpanSlab), then verify a warm edit matches fresh.
		var big = "class Big { public static function run(n:Int):Int { var s = 0; "
			+ [for (i in 0...40) 's += (n + $i) * ${i + 1};'].join(" ") + " return s; } }";
		var files = initialSources();
		files.set("Big.hx", big);
		files.set("Main.hx", "class Main { static function main():Int return Big.run(3) + Sum.of(new Pos(1, 2)); }");
		var session = newCompiler(files, false);
		session.compile("Main");
		session.state.packBodies();
		// Edit Main.hx and Big.hx after packing so both packed slab and packed shared spans are unpacked on demand.
		var editedBig = big.replace("var s = 0;", "var s = 1;");
		files.set("Big.hx", editedBig);
		session.update("Big.hx", editedBig);
		var warm = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes(),
			fresh = newCompiler(files, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (warm.compare(fresh) != 0)
			throw "after AstBody slab+span packing, warm rebuild differs from fresh build";
	}

	/**
	 * Verifies `IrPackedBody` string-pool packing (`strings`, sparse `valueNames`, `bindingIdentities`, `bindingNames`)
	 * across empty pools, sparse temporaries, UTF-8 text, and large LZ4-compressible binding tables.
	 */
	static function packedStringPoolRoundTrip():Void {
		var scratch = new compiler.core.Lz4Scratch();
		// 1. All-empty string pools store null `strings`.
		var emptyBuilder = new compiler.ir.IrBuilder();
		emptyBuilder.returnValue(emptyBuilder.constInt(7));
		var emptyFn = emptyBuilder.finish("EmptyPools.f", compiler.ir.Ir.IrType.I32, Ordinary),
			emptyBody = emptyFn.freezeBody(),
			emptyPacked = IrPackedBody.of(emptyBody, scratch);
		if (emptyPacked == null)
			throw "empty-pool body failed to pack";
		@:privateAccess if (emptyPacked.strings != null)
			throw "empty-pool body should not allocate strings";
		var emptyDecoded = emptyPacked.body();
		if (!IrFunctionStateEquality.sameBodies(emptyBody, emptyDecoded) || !sameWords(emptyBody, emptyDecoded))
			throw "empty-pool packed body round-trip mismatch";

		// 2. Sparse `valueNames` (many unnamed temps between named locals), UTF-8 string constants, and repeated bindings.
		var builder = new compiler.ir.IrBuilder();
		var argThis = builder.argument("this", compiler.ir.Ir.IrType.I32);
		var lastVal = argThis;
		for (i in 0...40) {
			var tmp = builder.constInt(i);
			lastVal = tmp;
		}
		var named = builder.constString("caf\u00e9-lambda-\u03bb");
		var emptyConst = builder.constString("");
		var tail = builder.constString("shared-prefix-value-alpha-shared-prefix-value-beta");
		var sum = builder.add(argThis, lastVal);
		var bindings:Array<compiler.ir.IrFunction.IrDebugBinding> = [
			for (i in 0...16) {
				identity: 'local:slot_$i:shared_scope_prefix',
				name: 'item_$i',
				value: sum,
				anchor: 0,
				scopeStart: i * 10,
				scopeEnd: i * 10 + 9
			}
		];
		bindings.push({
			identity: "local:utf8:\u00e9",
			name: "name_\u03bb",
			value: named,
			anchor: 0,
			scopeStart: 200,
			scopeEnd: 210
		});
		bindings.push({
			identity: "local:empty",
			name: "emptyStr",
			value: emptyConst,
			anchor: 0,
			scopeStart: 210,
			scopeEnd: 220
		});
		bindings.push({
			identity: "local:tail",
			name: "tailStr",
			value: tail,
			anchor: 0,
			scopeStart: 220,
			scopeEnd: 230
		});
		builder.returnValue(sum);
		var fn = builder.finish("PackedPools.run", compiler.ir.Ir.IrType.I32, Ordinary, bindings),
			body = fn.freezeBody(),
			packed = IrPackedBody.of(body, scratch);
		if (packed == null)
			throw "populated-pool body failed to pack";
		if (!packed.matchesHeader(body))
			throw "matchesHeader rejected identical body with bindings";
		if (packed.matchesHeader(emptyBody))
			throw "matchesHeader accepted mismatched body";
		var decoded = packed.body();
		// String pools remain lazily packed on decode until materialized by an edit.
		if (decoded.strings.length != 0 || decoded.valueNames.length != 0 || decoded.bindingIdentities.length != 0
			|| decoded.bindingNames.length != 0)
			throw "packed string pools were eagerly materialized on decode";
		if (!decoded.isThisValue(compiler.ir.IrValueId.of(argThis.id)))
			throw "isThisValue failed on lazily packed body";
		if (!IrFunctionStateEquality.sameBodies(body, decoded) || !sameWords(body, decoded))
			throw "populated-pool packed body round-trip mismatch";
		if (decoded.bindingCount() != bindings.length)
			throw "decoded bindingCount mismatch";
		for (i in 0...body.valueNames.length)
			if (decoded.valueName(compiler.ir.IrValueId.of(i)) != body.valueNames[i])
				throw 'decoded valueNames[$i] mismatch';
		for (i in 0...body.bindingIdentities.length)
			if (decoded.bindingIdentity(i) != body.bindingIdentities[i]
				|| decoded.bindingName(i) != body.bindingNames[i])
				throw 'decoded binding[$i] mismatch';
		// Re-packing a decoded body whose string pools were not mutated shares the packed string blob directly.
		var repacked = IrPackedBody.of(decoded, scratch);
		if (repacked == null || !repacked.sharesPackedStrings(packed))
			throw "unchanged packed body did not reuse packedStrings blob";
		// Verify thawed mutations do not corrupt decoded bodies or shared EMPTY_STRINGS.
		var thawedEmpty = emptyDecoded.thaw();
		thawedEmpty.newValue("extra", compiler.ir.IrTypeIds.id(compiler.ir.Ir.IrType.I32));
		if (emptyDecoded.valueName(compiler.ir.IrValueId.of(0)) != "")
			throw "thawed mutation corrupted empty decoded body valueNames";
		var thawedPopulated = decoded.thaw();
		thawedPopulated.removeBinding(0);
		if (decoded.bindingCount() != bindings.length)
			throw "thawed removeBinding corrupted decoded body";
		thawedPopulated.addString("added-after-thaw");
		var repackedMutated = IrPackedBody.of(thawedPopulated.freeze(true), scratch);
		if (repackedMutated == null || repackedMutated.sharesPackedStrings(packed))
			throw "mutated packed body erroneously reused old packedStrings blob";
		if (repackedMutated.body().bindingCount() != bindings.length - 1)
			throw "mutated repacked body bindingCount mismatch";
	}

	static function newCompiler(files:Map<String, String>, check:Bool, ?target:String):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new CompileOptions({checkReuse: check});
		if (target != null) {
			session.developmentMetadata = false;
			session.configure("packed-body-" + target, "packed-body", compiler.backend.BackendTargets.defines(target));
		}
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}
}
