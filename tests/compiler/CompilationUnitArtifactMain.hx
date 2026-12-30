import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.modules.CompilationUnitArtifact;
import compiler.modules.CompilationUnitArtifact.CompilationUnitHeader;
import compiler.modules.CompilationUnitArtifact.CompilationUnitImplementation;
import compiler.modules.CompilationUnitArtifact.CompilationUnitInterface;
import compiler.modules.CompilationUnitArtifact.CompilationUnitTables;
import compiler.modules.CompilationUnitArtifact.ExportedModuleInterface;
import compiler.modules.CompilationUnitArtifact.RootKind;
import compiler.modules.CompilationUnitArtifact.UnitDependencyInterface;
import compiler.modules.CompilationUnitArtifact.UnitDigest;
import compiler.modules.CompilationUnitCache;
import compiler.modules.CompilationUnitCodec;
import platform.HostFiles;
import runtime.SystemRandom;
import std.bytes.Bytes;
import std.fs.FileTree;
import std.process.Environment;
import std.time.Clock;

/**
 * Round-trip, determinism, interface-digest stability, and cache resilience tests for
 * persistent compilation unit artifacts (ADR 0005 Migration Step 1).
 */
@:nullSafety(Strict)
class CompilationUnitArtifactMain {
	static function main():Void {
		testDigestHexRoundTrip();
		testFullRoundTrip();
		testByteForByteDeterminism();
		testInterfaceDigestStability();
		testCacheStoreLoadAndResilience();
		testCachePrune();
		trace("ok: compilation unit artifact tests passed");
	}

	static function assert(condition:Bool, message:String):Void {
		if (!condition)
			throw new InternalError("CompilationUnitArtifactMain failed: " + message);
	}

	static function testDigestHexRoundTrip():Void {
		var sample = UnitDigest.ofString("haxeon-unit-digest-sample");
		var hex = sample.toHex();
		assert(hex.byteLength() == 32, 'expected 32 hex chars, got ${hex.byteLength()}');
		var parsed = UnitDigest.fromHex(hex);
		assert(parsed != null && parsed.equals(sample), "UnitDigest hex round-trip mismatch");
		assert(UnitDigest.fromHex("too-short") == null, "invalid short hex must return null");
		assert(UnitDigest.fromHex("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz") == null, "non-hex chars must return null");
	}

	static function testFullRoundTrip():Void {
		var artifact = buildSampleArtifact(false);
		var encoded = CompilationUnitCodec.encode(artifact);
		assert(encoded.length > CompilationUnitCodec.PROLOGUE_SIZE, "encoded artifact must be non-empty");
		assert(encoded.getInt32(0) == CompilationUnitArtifact.MAGIC, "encoded magic must be HXCU");
		assert(encoded.getInt32(4) == CompilationUnitArtifact.FORMAT_VERSION, "encoded version mismatch");

		var decoded = CompilationUnitCodec.decode(encoded);
		assert(decoded.equals(artifact), "decoded artifact must equal original across all sections");

		var headerOnly = CompilationUnitCodec.decodeHeader(encoded);
		assert(headerOnly != null && headerOnly.equals(artifact.header), "decodeHeader must match original header");

		var ifaceOnly = CompilationUnitCodec.decodeInterface(encoded);
		assert(ifaceOnly != null && ifaceOnly.equals(artifact.unitInterface),
			"decodeInterface must match original interface");
	}

	static function testLargePayload(cache:CompilationUnitCache):Void {
		var artifact = buildSampleArtifact(false);
		var payload = Bytes.alloc(256 * 1024 + 3);
		payload.set(0, 17);
		payload.set(payload.length - 1, 42);
		artifact.implementation.irPayloads.push({name: "zz-large", bytes: payload});
		var encoded = CompilationUnitCodec.encode(artifact);
		var decoded = CompilationUnitCodec.decode(encoded);
		assert(decoded.equals(artifact), "large shared payload and following sections must round-trip");
		var stored = HostFiles.readBytes(cache.store(artifact));
		assert(CompilationUnitArtifact.sameBytes(stored, encoded), "file and in-memory encoders must agree");
		payload.set(0, 99);
		assert(CompilationUnitCodec.decode(encoded).equals(decoded), "encoded bytes must own their payload");
	}

	static function testByteForByteDeterminism():Void {
		var forward = buildSampleArtifact(false);
		var reversed = buildSampleArtifact(true);

		var bytesForward = CompilationUnitCodec.encode(forward);
		var bytesReversed = CompilationUnitCodec.encode(reversed);

		assert(CompilationUnitArtifact.sameBytes(bytesForward, bytesReversed),
			"encoding must be byte-for-byte identical regardless of input insertion order");
		assert(forward.header.interfaceDigest.equals(reversed.header.interfaceDigest),
			"interfaceDigest must be identical regardless of input order");
		assert(forward.header.cacheKey.equals(reversed.header.cacheKey),
			"cacheKey must be identical regardless of input order");
	}

	static function testInterfaceDigestStability():Void {
		// Base dependency unit ("std") with v1 implementation.
		var stdV1 = buildStdUnit("return a + b;", "fn add(Int, Int):Int");

		// Implementation-only edit in "std": IR/lowered bytes and tables change, exported interface stays identical.
		var stdV2ImplOnly = buildStdUnit("return (a + b) | 0; // optimized", "fn add(Int, Int):Int");

		assert(stdV1.header.interfaceDigest.equals(stdV2ImplOnly.header.interfaceDigest),
			"implementation-only change must NOT change interfaceDigest");
		assert(!stdV1.implementation.equals(stdV2ImplOnly.implementation),
			"sanity check: v1 and v2 implementations should differ");

		// Dependent unit ("app") depends on "std" via its interface digest only.
		var appSource = UnitDigest.ofString("app-source-v1");
		var appKeyWithV1 = CompilationUnitCache.computeKey("app", "0.1.0", "hl-64", "O2", appSource,
			[{unitName: "std", interfaceDigest: stdV1.header.interfaceDigest}]);
		var appKeyWithV2 = CompilationUnitCache.computeKey("app", "0.1.0", "hl-64", "O2", appSource,
			[{unitName: "std", interfaceDigest: stdV2ImplOnly.header.interfaceDigest}]);

		assert(appKeyWithV1.equals(appKeyWithV2),
			"implementation-only change in dependency must NOT invalidate dependent cache key");

		// Exported interface edit in "std": signature changes.
		var stdV3InterfaceChange = buildStdUnit("return a + b;", "fn add(Float, Float):Float");
		assert(!stdV1.header.interfaceDigest.equals(stdV3InterfaceChange.header.interfaceDigest),
			"exported interface change MUST change interfaceDigest");

		var appKeyWithV3 = CompilationUnitCache.computeKey("app", "0.1.0", "hl-64", "O2", appSource,
			[{unitName: "std", interfaceDigest: stdV3InterfaceChange.header.interfaceDigest}]);
		assert(!appKeyWithV1.equals(appKeyWithV3),
			"exported interface change in dependency MUST invalidate dependent cache key");
	}

	static function testCacheStoreLoadAndResilience():Void {
		var tmpRoot = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			'haxeon-cua-test-${Math.trunc(Clock.unixTime() * 1000)}-${SystemRandom.next(1000000)}'
		]);
		var cache = new CompilationUnitCache(tmpRoot);
		try {
			testLargePayload(new CompilationUnitCache(Paths.join([tmpRoot, "large"])));
			var artifact = buildSampleArtifact(false);
			var key = artifact.header.cacheKey;
			var unitName = artifact.header.unitName;

			assert(!cache.hasUnitDirectory(unitName), "missing unit must not require a key lookup");
			// Missing entry returns null cleanly.
			assert(cache.load(unitName, key) == null, "missing artifact must return null");
			assert(!cache.exists(unitName, key), "missing artifact must not report exists");

			// Atomic store and reload.
			var storedPath = cache.store(artifact);
			assert(cache.hasUnitDirectory(unitName), "stored unit must be discoverable");
			assert(HostFiles.exists(storedPath), "stored artifact file must exist");
			assert(cache.exists(unitName, key), "stored artifact must report exists");
			assert(storedPath.endsWith(CompilationUnitCache.FILE_EXTENSION),
				"stored artifact path must end with .hxcu");

			// Verify no leftover temp files in unit directory.
			var unitDir = Paths.directory(storedPath);
			for (entry in HostFiles.readDirectory(unitDir))
				assert(!entry.contains(".tmp."), 'unexpected leftover temp file: $entry');

			var reloaded = cache.load(unitName, key);
			assert(reloaded != null && reloaded.equals(artifact), "reloaded artifact must equal stored artifact");

			// Wrong expected key returns null.
			var wrongKey = UnitDigest.ofString("different-key");
			assert(cache.load(unitName, wrongKey) == null, "wrong key lookup must return null");

			// 1. Corrupt byte in body -> checksum mismatch -> returns null cleanly.
			var originalBytes = HostFiles.readBytes(storedPath);
			var corrupted = Bytes.alloc(originalBytes.length);
			corrupted.blit(0, originalBytes, 0, originalBytes.length);
			var flipPos = originalBytes.length - 1;
			corrupted.set(flipPos, corrupted.get(flipPos) ^ 0x5A);
			HostFiles.writeBytes(storedPath, corrupted);
			assert(cache.load(unitName, key) == null, "corrupted artifact must return null");

			// 2. Truncated file -> returns null cleanly.
			HostFiles.writeBytes(storedPath, originalBytes.sub(0, 12));
			assert(cache.load(unitName, key) == null, "truncated artifact must return null");

			// 3. Version mismatch -> returns null cleanly.
			var wrongVersion = Bytes.alloc(originalBytes.length);
			wrongVersion.blit(0, originalBytes, 0, originalBytes.length);
			wrongVersion.setInt32(4, CompilationUnitArtifact.FORMAT_VERSION + 99);
			HostFiles.writeBytes(storedPath, wrongVersion);
			assert(cache.load(unitName, key) == null, "version-mismatched artifact must return null");

			// 4. Bad magic -> returns null cleanly.
			var wrongMagic = Bytes.alloc(originalBytes.length);
			wrongMagic.blit(0, originalBytes, 0, originalBytes.length);
			wrongMagic.setInt32(0, 0x12345678);
			HostFiles.writeBytes(storedPath, wrongMagic);
			assert(cache.load(unitName, key) == null, "bad-magic artifact must return null");

			// 5. Tampered header interfaceDigest (re-encoded with valid checksum, wrong interfaceDigest) -> returns null.
			var badHeader = new CompilationUnitHeader(artifact.header.unitName, artifact.header.compilerVersion,
				artifact.header.targetProfileKey, artifact.header.optionsKey, artifact.header.sourceDigest,
				artifact.header.dependencyInterfaces, UnitDigest.ofString("forged-interface-digest"),
				artifact.header.cacheKey);
			var tampered = new CompilationUnitArtifact(badHeader, artifact.unitInterface, artifact.implementation,
				artifact.tables);
			HostFiles.writeBytes(storedPath, CompilationUnitCodec.encode(tampered));
			assert(cache.load(unitName, key) == null, "artifact with mismatched interfaceDigest must return null");

			// 6. Overwriting with valid artifact restores clean load.
			cache.store(artifact);
			var restoredAgain = cache.load(unitName, key);
			assert(restoredAgain != null && restoredAgain.equals(artifact),
				"atomic overwrite with valid artifact must succeed");

			assert(cache.remove(unitName, key), "remove must delete existing artifact");
			assert(!cache.exists(unitName, key), "removed artifact must no longer exist");
		} catch (error:Dynamic) {
			if (HostFiles.exists(tmpRoot))
				FileTree.removeAll(tmpRoot).unwrap();
			throw error;
		}
		if (HostFiles.exists(tmpRoot))
			FileTree.removeAll(tmpRoot).unwrap();
	}

	static function testCachePrune():Void {
		var tmpRoot = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			'haxeon-cua-prune-${Math.trunc(Clock.unixTime() * 1000)}-${SystemRandom.next(1000000)}'
		]);
		try {
			// 1. Missing directory and empty directory are safe no-ops.
			var missingCache = new CompilationUnitCache(Paths.join([tmpRoot, "does-not-exist"]));
			assert(missingCache.prune() == 0, "prune on missing directory must return 0");

			HostFiles.createDirectory(tmpRoot);
			var emptyDir = Paths.join([tmpRoot, "empty"]);
			HostFiles.createDirectory(emptyDir);
			assert(new CompilationUnitCache(emptyDir).prune() == 0, "prune on empty directory must return 0");

			// 2. Per-unit cap with deterministic (mtime, filename) eviction.
			var perUnitCache = new CompilationUnitCache(Paths.join([tmpRoot, "per-unit"]));
			var pkgAArtifacts:Array<CompilationUnitArtifact> = [];
			for (i in 0...5) {
				var art = buildUnitVariant("pkgA", 'v$i', 64);
				perUnitCache.store(art);
				pkgAArtifacts.push(art);
			}
			var pkgBArtifacts:Array<CompilationUnitArtifact> = [];
			for (i in 0...2) {
				var art = buildUnitVariant("pkgB", 'b$i', 64);
				perUnitCache.store(art);
				pkgBArtifacts.push(art);
			}

			var pkgAOrdered = pkgAArtifacts.copy();
			pkgAOrdered.sort((left, right) -> {
				var leftPath = perUnitCache.artifactPath("pkgA", left.header.cacheKey);
				var rightPath = perUnitCache.artifactPath("pkgA", right.header.cacheKey);
				var leftMtime = HostFiles.status(leftPath).modifiedMilliseconds;
				var rightMtime = HostFiles.status(rightPath).modifiedMilliseconds;
				if (leftMtime != rightMtime)
					return leftMtime < rightMtime ? -1 : 1;
				return std.Comparison.compare(left.header.cacheKey.toHex(), right.header.cacheKey.toHex());
			});

			var removedPerUnit = perUnitCache.prune(2, 512 * 1024 * 1024);
			assert(removedPerUnit == 3, 'expected 3 evicted artifacts for per-unit cap, got $removedPerUnit');
			for (i in 0...3)
				assert(!perUnitCache.exists("pkgA", pkgAOrdered[i].header.cacheKey),
					'oldest pkgA artifact #$i must be evicted');
			for (i in 3...5)
				assert(perUnitCache.exists("pkgA", pkgAOrdered[i].header.cacheKey),
					'newest pkgA artifact #$i must survive per-unit prune');
			for (art in pkgBArtifacts)
				assert(perUnitCache.exists("pkgB", art.header.cacheKey),
					"pkgB artifacts under cap must not be evicted");

			// 3. keepKeys protection (raw hex key and unit/keyHex) under both per-unit and byte caps.
			var keepCache = new CompilationUnitCache(Paths.join([tmpRoot, "keep-keys"]));
			var pkgCArtifacts:Array<CompilationUnitArtifact> = [];
			for (i in 0...4) {
				var art = buildUnitVariant("pkgC", 'c$i', 64);
				keepCache.store(art);
				pkgCArtifacts.push(art);
			}
			var pkgCOrdered = pkgCArtifacts.copy();
			pkgCOrdered.sort((left, right) -> {
				var leftPath = keepCache.artifactPath("pkgC", left.header.cacheKey);
				var rightPath = keepCache.artifactPath("pkgC", right.header.cacheKey);
				var leftMtime = HostFiles.status(leftPath).modifiedMilliseconds;
				var rightMtime = HostFiles.status(rightPath).modifiedMilliseconds;
				if (leftMtime != rightMtime)
					return leftMtime < rightMtime ? -1 : 1;
				return std.Comparison.compare(left.header.cacheKey.toHex(), right.header.cacheKey.toHex());
			});
			var keepKeys:Map<String, Bool> = [];
			keepKeys.set(pkgCOrdered[0].header.cacheKey.toHex(), true);
			keepKeys.set("pkgC/" + pkgCOrdered[1].header.cacheKey.toHex(), true);

			var removedWithKeep = keepCache.prune(1, 512 * 1024 * 1024, keepKeys);
			assert(removedWithKeep == 2, 'expected 2 unprotected artifacts evicted, got $removedWithKeep');
			assert(keepCache.exists("pkgC", pkgCOrdered[0].header.cacheKey),
				"protected key (raw hex) must never be evicted");
			assert(keepCache.exists("pkgC", pkgCOrdered[1].header.cacheKey),
				"protected key (unit/hex) must never be evicted");
			assert(!keepCache.exists("pkgC", pkgCOrdered[2].header.cacheKey)
				&& !keepCache.exists("pkgC", pkgCOrdered[3].header.cacheKey),
				"unprotected excess artifacts must be evicted");

			// Even with maxTotalBytes = 1, protected keys must still survive.
			var removedProtectedUnderByteCap = keepCache.prune(10, 1, keepKeys);
			assert(removedProtectedUnderByteCap == 0,
				'protected keys must not be evicted under tight byte cap (removed $removedProtectedUnderByteCap)');
			assert(keepCache.exists("pkgC", pkgCOrdered[0].header.cacheKey)
				&& keepCache.exists("pkgC", pkgCOrdered[1].header.cacheKey),
				"both protected keys must survive global byte cap");

			// 4. Global maxTotalBytes cap across multiple units.
			var byteCache = new CompilationUnitCache(Paths.join([tmpRoot, "byte-cap"]));
			var allArts:Array<CompilationUnitArtifact> = [];
			var sizes:Array<Int> = [];
			for (u in ["unit1", "unit2"]) {
				for (i in 0...2) {
					var art = buildUnitVariant(u, 'payload-$u-$i', 512);
					var path = byteCache.store(art);
					allArts.push(art);
					sizes.push(HostFiles.status(path).size);
				}
			}
			var singleSize = sizes[0];
			var byteBudget = singleSize * 2 + 16;
			var removedByBytes = byteCache.prune(10, byteBudget);
			assert(removedByBytes == 2, 'expected 2 artifacts evicted for byte cap, got $removedByBytes');
			var remainingBytes = 0;
			var remainingCount = 0;
			for (art in allArts) {
				var p = byteCache.artifactPath(art.header.unitName, art.header.cacheKey);
				if (HostFiles.exists(p)) {
					remainingCount++;
					remainingBytes += HostFiles.status(p).size;
					assert(byteCache.load(art.header.unitName, art.header.cacheKey) != null,
						"surviving artifact after byte-cap prune must load cleanly");
				}
			}
			assert(remainingCount == 2 && remainingBytes <= byteBudget,
				'expected 2 remaining artifacts within budget $byteBudget, got $remainingCount ($remainingBytes bytes)');
		} catch (error:Dynamic) {
			if (HostFiles.exists(tmpRoot))
				FileTree.removeAll(tmpRoot).unwrap();
			throw error;
		}
		if (HostFiles.exists(tmpRoot))
			FileTree.removeAll(tmpRoot).unwrap();
	}

	static function buildUnitVariant(unitName:String, tag:String, payloadBytes:Int):CompilationUnitArtifact {
		var payload = Bytes.alloc(payloadBytes);
		for (i in 0...payloadBytes)
			payload.set(i, (i + tag.byteLength()) & 0xFF);
		var mod:ExportedModuleInterface = {
			moduleName: unitName + ".Mod",
			outlineDigest: UnitDigest.ofString(unitName + ".outline." + tag),
			declarationDigests: [{name: unitName + ".Mod.run", digest: UnitDigest.ofString(tag)}],
			signatures: [{name: unitName + ".Mod.run", signature: "() -> Int"}],
			outlineBytes: Bytes.ofString("outline:" + unitName + ":" + tag)
		};
		var iface = new CompilationUnitInterface([mod], [], [], []);
		var impl = new CompilationUnitImplementation([{name: unitName + ".Mod.run", bytes: payload}], []);
		var tables = new CompilationUnitTables([], [], [], [], []);
		return CompilationUnitArtifact.create(unitName, "0.1.0", "hl-64", "O2",
			UnitDigest.ofString(unitName + ":" + tag), [], iface, impl, tables);
	}

	static function buildStdUnit(implBody:String, addSignature:String):CompilationUnitArtifact {
		var mod:ExportedModuleInterface = {
			moduleName: "std.Math",
			outlineDigest: UnitDigest.ofString("std.Math.outline"),
			declarationDigests: [{name: "std.Math.add", digest: UnitDigest.ofString(addSignature)}],
			signatures: [{name: "std.Math.add", signature: addSignature}],
			outlineBytes: Bytes.ofString("outline:std.Math")
		};
		var iface = new CompilationUnitInterface([mod],
			[{name: "std.Array<T>", bytes: Bytes.ofString("generic:Array")}],
			[{name: "std.Math.abs", bytes: Bytes.ofString("inline:abs")}],
			[{name: "purity", bytes: Bytes.ofString("pure:std.Math.add")}]);
		var impl = new CompilationUnitImplementation([{name: "std.Math.add", bytes: Bytes.ofString(implBody)}],
			[{name: "std.Math.add#hl", bytes: Bytes.ofString("hl:" + implBody)}]);
		var tables = new CompilationUnitTables([{typeName: "std.Math", operation: "eq"}],
			[{kind: RootKind.StaticInitializer, symbol: "std.Math.__init__"}],
			[{name: "hl_math_sin", library: "std", symbol: "sin"}], ["std.Runtime"],
			[{module: "std.Runtime", functions: ["std.Runtime.start"]}]);
		return CompilationUnitArtifact.create("std", "0.1.0", "hl-64", "O2", UnitDigest.ofString("std-src:" + implBody),
			[], iface, impl, tables);
	}

	static function buildSampleArtifact(reverseOrder:Bool):CompilationUnitArtifact {
		var deps:Array<UnitDependencyInterface> = [
			{unitName: "nativekit", interfaceDigest: UnitDigest.ofString("dep:nativekit")},
			{unitName: "std", interfaceDigest: UnitDigest.ofString("dep:std")}
		];
		var modA:ExportedModuleInterface = {
			moduleName: "cadkit.Geometry",
			outlineDigest: UnitDigest.ofString("outline:Geometry"),
			declarationDigests: [
				{name: "cadkit.Geometry.Point", digest: UnitDigest.ofString("decl:Point")},
				{name: "cadkit.Geometry.Vec3", digest: UnitDigest.ofString("decl:Vec3")}
			],
			signatures: [
				{name: "cadkit.Geometry.dot", signature: "(Vec3, Vec3) -> Float"},
				{name: "cadkit.Geometry.len", signature: "(Vec3) -> Float"}
			],
			outlineBytes: Bytes.ofString("outline-bytes-geometry")
		};
		var modB:ExportedModuleInterface = {
			moduleName: "cadkit.Mesh",
			outlineDigest: UnitDigest.ofString("outline:Mesh"),
			declarationDigests: [{name: "cadkit.Mesh.Tri", digest: UnitDigest.ofString("decl:Tri")}],
			signatures: [{name: "cadkit.Mesh.area", signature: "(Tri) -> Float"}],
			outlineBytes: Bytes.ofString("outline-bytes-mesh")
		};
		var modules = [modA, modB];
		var generics = [
			{name: "cadkit.Buffer<T>", bytes: Bytes.ofString("gen-buffer")},
			{name: "cadkit.Grid<T>", bytes: Bytes.ofString("gen-grid")}
		];
		var inlines = [
			{name: "cadkit.Geometry.dot", bytes: Bytes.ofString("inline-dot")},
			{name: "cadkit.Geometry.len", bytes: Bytes.ofString("inline-len")}
		];
		var summaries = [
			{name: "escape", bytes: Bytes.ofString("summary-escape")},
			{name: "purity", bytes: Bytes.ofString("summary-purity")}
		];
		var irPayloads = [
			{name: "cadkit.Geometry.dot", bytes: Bytes.ofString("ir-dot-payload")},
			{name: "cadkit.Mesh.area", bytes: Bytes.ofString("ir-area-payload")}
		];
		var loweredPayloads = [
			{name: "cadkit.Geometry.dot", bytes: Bytes.ofString("hl-dot-payload")},
			{name: "cadkit.Mesh.area", bytes: Bytes.ofString("hl-area-payload")}
		];
		var providers = [
			{typeName: "cadkit.Geometry.Vec3", operation: "eq"},
			{typeName: "cadkit.Geometry.Vec3", operation: "hash"},
			{typeName: "cadkit.Mesh.Tri", operation: "toString"}
		];
		var roots = [
			{kind: RootKind.Keep, symbol: "cadkit.Mesh.Tri"},
			{kind: RootKind.Expose, symbol: "cadkit.Geometry.dot"},
			{kind: RootKind.StaticInitializer, symbol: "cadkit.Mesh.__init__"},
			{kind: RootKind.NativeCallback, symbol: "cadkit.Geometry.onMesh"}
		];
		var natives = [
			{name: "nk_mesh_build", library: "nativekit", symbol: "nk_mesh_build"},
			{name: "nk_vec_norm", library: "nativekit", symbol: "nk_vec_norm"}
		];
		var runtimeModules = ["haxe.io.Bytes", "sys.FileSystem"];
		var required = [
			{module: "haxe.io.Bytes", functions: ["haxe.io.Bytes.alloc", "haxe.io.Bytes.get"]},
			{module: "sys.FileSystem", functions: ["sys.FileSystem.exists"]}
		];

		if (reverseOrder) {
			deps.reverse();
			modA.declarationDigests.reverse();
			modA.signatures.reverse();
			modules.reverse();
			generics.reverse();
			inlines.reverse();
			summaries.reverse();
			irPayloads.reverse();
			loweredPayloads.reverse();
			providers.reverse();
			roots.reverse();
			natives.reverse();
			runtimeModules.reverse();
			required.reverse();
		}

		return CompilationUnitArtifact.create("cadkit", "0.1.0-dev", "hl-64-linux", "release=1;inline=1",
			UnitDigest.ofString("cadkit-source-tree"), deps,
			new CompilationUnitInterface(modules, generics, inlines, summaries),
			new CompilationUnitImplementation(irPayloads, loweredPayloads),
			new CompilationUnitTables(providers, roots, natives, runtimeModules, required));
	}
}
