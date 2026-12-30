package build;

import compiler.core.InternalError;
import std.text.StringBuilder;

/** Semantic artifact graph. No command lines or filesystem probes live here. */
class BuildPlan {
	public final requested:Array<ArtifactId>;
	public final artifacts:Array<Artifact>;

	final byKey:Map<String, Artifact>;

	public function new(requested:Array<ArtifactId>, artifacts:Array<Artifact>) {
		this.requested = requested.copy();
		this.requested.sort((a, b) -> std.Comparison.compare(a.key(), b.key()));
		this.artifacts = artifacts.copy();
		this.artifacts.sort((a, b) -> std.Comparison.compare(a.id.key(), b.id.key()));
		byKey = new Map();
		for (artifact in this.artifacts) {
			var key = artifact.id.key();
			if (byKey.exists(key))
				throw new InternalError('Duplicate artifact in build plan: $key');
			byKey.set(key, artifact);
		}
		for (artifact in this.artifacts)
			for (dependency in artifact.dependencies)
				if (!byKey.exists(dependency.key()))
					throw new InternalError('Artifact ${artifact.id} depends on missing artifact $dependency');
		for (artifact in this.requested)
			if (!byKey.exists(artifact.key()))
				throw new InternalError('Requested artifact is missing from build plan: $artifact');
		validateAcyclic();
	}

	public function artifact(id:ArtifactId):Null<Artifact>
		return byKey.get(id.key());

	public function toDebugString():String {
		var output = new StringBuilder();
		output.append("Artifacts:\n");
		for (artifact in artifacts) {
			output.append('  ${artifact.id}\n');
			if (artifact.dependencies.length == 0) {
				output.append("    depends: none\n");
			} else {
				output.append("    depends:\n");
				for (dependency in artifact.dependencies)
					output.append('      $dependency\n');
			}
			var keys = [for (key in artifact.details.keys()) key];
			std.Comparison.sort(keys);
			for (key in keys)
				output.append('    $key: ${artifact.details.get(key)}\n');
		}
		return output.toString();
	}

	/** Explains why each artifact is present and what it contributes to the request. */
	public function toExplainString():String {
		var requestedKeys = new Map<String, Bool>();
		for (id in requested)
			requestedKeys.set(id.key(), true);
		var output = new StringBuilder();
		output.append("Build explanation:\n");
		for (artifact in artifacts) {
			output.append('  ${artifact.id}\n');
			if (requestedKeys.exists(artifact.id.key()))
				output.append("    reason: requested output\n");
			else if (artifact.dependencies.length == 0)
				output.append("    reason: provider input\n");
			else
				output.append('    reason: required by ${artifact.dependencies.join(", ")}\n');
			if (artifact.dependencies.length > 0)
				output.append('    depends on: ${artifact.dependencies.join(", ")}\n');
			var keys = [for (key in artifact.details.keys()) key];
			std.Comparison.sort(keys);
			for (key in keys)
				output.append('    detail $key: ${artifact.details.get(key)}\n');
		}
		return output.toString();
	}

	function validateAcyclic():Void {
		var active = new Map<String, Bool>(),
			complete = new Map<String, Bool>();
		function visit(key:String):Void {
			if (complete.exists(key))
				return;
			if (active.exists(key))
				throw new InternalError('Build plan dependency cycle at $key');
			active.set(key, true);
			var artifact = byKey.get(key);
			if (artifact == null)
				throw new InternalError('Build plan has no artifact $key');
			for (dependency in artifact.dependencies)
				visit(dependency.key());
			active.remove(key);
			complete.set(key, true);
		}
		for (key in byKey.keys())
			visit(key);
	}
}
