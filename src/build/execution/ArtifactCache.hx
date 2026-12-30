package build.execution;

import compiler.core.DynamicJson;
import std.process.Command;
import platform.HostSystem;
import platform.HostFiles;
import std.text.StringBuilder;
import compiler.core.InternalError;
import std.crypto.Sha256;
import compiler.core.Paths;
import platform.ProcessRunner;
import platform.UserCache;
import std.fs.Files;
import std.fs.FileTree;
import project.ManifestSchema;
import project.ManifestSchema.ManifestObject;

private typedef CachedOutput = {
	final file:String;
	final checksum:String;
	final mode:Int;
}

/** Shared cache for complete, validated process-action outputs. */
class ArtifactCache {
	final cacheRoot:String;

	public function new()
		cacheRoot = UserCache.directory("artifacts", "HAXEON_ARTIFACT_CACHE");

	public function restore(action:ExecutionAction, key:String):Bool {
		if (!isShareable(action))
			return false;
		var directory = Paths.join([cacheRoot, key]),
			manifestPath = Paths.join([directory, "manifest.json"]);
		if (!HostFiles.exists(manifestPath))
			return false;
		var outputs = readManifest(manifestPath);
		if (outputs == null || outputs.length != action.outputs.length)
			return false;
		var temporary:Array<String> = [];
		try {
			for (index in 0...action.outputs.length) {
				var cached = outputs[index],
					source = Paths.join([directory, cached.file]);
				if (!HostFiles.exists(source)
					|| HostFiles.isDirectory(source)
					|| Sha256.digest(HostFiles.readBytes(source)).toHex() != cached.checksum)
					throw new InternalError("invalid cached output");
				var temp = AtomicFile.uniqueTemp(action.outputs[index], 'haxeon-cache-$index');
				Files.createDirectory(Paths.directory(temp)).unwrap();
				HostFiles.copy(source, temp);
				temporary.push(temp);
			}
			for (index in 0...action.outputs.length) {
				var output = action.outputs[index];
				if (HostFiles.exists(output) && HostFiles.isDirectory(output))
					throw new InternalError("cannot replace directory output");
				AtomicFile.replaceFile(temporary[index], output);
				applyMode(output, outputs[index].mode);
			}
			return true;
		} catch (_:Exception) {
			for (temp in temporary)
				try
					if (HostFiles.exists(temp))
						HostFiles.deleteFile(temp)
				catch (_:Exception) {}
			return false;
		}
	}

	public function publish(action:ExecutionAction, key:String):Void {
		if (!isShareable(action) || !outputsExist(action))
			return;
		var directory = Paths.join([cacheRoot, key]),
			manifestPath = Paths.join([directory, "manifest.json"]);
		if (HostFiles.exists(manifestPath))
			return;
		var temporary = AtomicFile.uniqueTemp(Paths.join([cacheRoot, '.artifact-$key']), "tmp");
		try {
			Files.createDirectory(temporary).unwrap();
			var outputs:Array<CachedOutput> = [];
			for (index in 0...action.outputs.length) {
				var output = action.outputs[index],
					cachedFile = 'output-$index',
					destination = Paths.join([temporary, cachedFile]);
				HostFiles.copy(output, destination);
				outputs.push({
					file: cachedFile,
					checksum: Sha256.digest(HostFiles.readBytes(destination)).toHex(),
					mode: HostFiles.status(output).mode & 0x1ff
				});
			}
			AtomicFile.writeText(Paths.join([temporary, "manifest.json"]),
				DynamicJson.stringify({version: 2, outputs: outputs}) + "\n");
			Files.createDirectory(cacheRoot).unwrap();
			if (!HostFiles.exists(directory))
				HostFiles.rename(temporary, directory);
			else
				FileTree.removeAll(temporary).unwrap();
		} catch (_:Exception) {
			if (HostFiles.exists(temporary))
				FileTree.removeAll(temporary).unwrap();
		}
	}

	/** The outputs a version-2 `manifest.json` lists, each a file in its directory; null when it is unreadable or not one. */
	static function readManifest(path:String):Null<Array<CachedOutput>> {
		try {
			var manifest = ManifestObject.parseJson(HostFiles.readText(path), path);
			manifest.requireVersion(2);
			var rawOutputs = manifest.optionalArray("outputs");
			if (rawOutputs == null)
				return null;
			var outputs:Array<CachedOutput> = [];
			for (rawOutput in rawOutputs) {
				var output = ManifestObject.of(rawOutput, path), file = output.requiredString("file");
				ManifestSchema.validatePathSegment(file, "cached output file");
				outputs.push({
					file: file,
					checksum: output.requiredString("checksum"),
					mode: output.requiredInt("mode")
				});
			}
			return outputs;
		} catch (_:Exception) {
			return null;
		}
	}

	static function outputsExist(action:ExecutionAction):Bool {
		for (output in action.outputs)
			if (!HostFiles.exists(output) || HostFiles.isDirectory(output))
				return false;
		return true;
	}

	public static function isShareable(action:ExecutionAction):Bool {
		if (
			ProcessRunner.environmentValue("HAXEON_DISABLE_ARTIFACT_CACHE") == "1"
				|| action.outputs.length == 0
				|| action.directoryOutputs.length > 0
				|| action.alwaysRun
				|| !action.shareable // It works on a shared native tree or toolchain probe, whose outputs are a small part of what it leaves there.
				|| action.sharedLock
		)
			return false;
		return switch action.action {
			case Process(_, _, _, _): true;
			case Compiler(_, _, _, _, _) | InProcess(_, _): false;
		};
	}

	static function applyMode(path:String, mode:Int):Void {
		if (HostSystem.isWindows())
			return;
		var digits = new StringBuilder();
		for (shift in [6, 3, 0])
			digits.append('${(mode >> shift) & 7}');
		if (!new Command("chmod").args([digits.toString(), path]).status().match(Ok(Exited(0))))
			throw new InternalError('Could not restore permissions for $path');
	}

}
