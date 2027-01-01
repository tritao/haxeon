package build.shader;

import build.shader.ShaderSchema.Block;
import build.shader.ShaderSchema.Member;
import build.shader.ShaderSchema.Program;
import build.shader.ShaderSchema.ShaderImage;
import build.shader.ShaderSchema.ShaderSampler;
import build.shader.ShaderSchema.StorageBuffer;
import compiler.core.JsonText;
import compiler.core.UsageError;

private typedef CollectedImage = {
	final name:String;
	final image:ShaderImage;
	final pairings:Array<String>;
}

private typedef CollectedBlock = {
	final kind:String;
	final block:Block;
	final members:Array<Member>;
}

/**
 * Generates a deterministic `.schema.hxon` contract from NativeKit `nkgpu-shader-reflection/1` programs.
 *
 * Human-authored `.material.hxon` / shader-preset files can be validated directly against GLSL uniform blocks,
 * texture/sampler slots, storage buffers, and named variants at compile time and in the LSP while keeping
 * NativeKit 100% HXON-free.
 */
class ShaderHxonSchema {
	static final RESERVED_IDENTIFIERS:Map<String, Bool> = [
		"abstract" => true, "break" => true, "case" => true, "cast" => true, "catch" => true, "class" => true,
		"continue" => true, "default" => true, "do" => true, "dynamic" => true, "else" => true, "enum" => true,
		"extends" => true, "extern" => true, "false" => true, "final" => true, "for" => true, "function" => true,
		"header" => true, "if" => true, "implements" => true, "import" => true, "in" => true, "inline" => true,
		"interface" => true, "internal" => true, "macro" => true, "new" => true, "null" => true, "operator" => true,
		"overload" => true, "override" => true, "package" => true, "private" => true, "public" => true,
		"return" => true, "static" => true, "struct" => true, "super" => true, "switch" => true, "this" => true,
		"throw" => true, "true" => true, "try" => true, "typedef" => true, "untyped" => true, "using" => true,
		"var" => true, "while" => true
	];

	/** Parse a `nkgpu-shader-reflection/1` JSON document and emit a canonical `.schema.hxon` contract. */
	public static function fromReflectionJson(module:String, jsonText:String, target:String,
			?rootKind:String):String
		return generate(module, ShaderSchema.parseJson(jsonText, target), rootKind);

	/** Emit a deterministic, canonical `.schema.hxon` contract describing `entries` for shader `module`. */
	public static function generate(module:String, entries:Array<Program>, ?rootKind:String):String {
		if (entries.length == 0)
			throw new UsageError("Shader has no programs");
		var parts = module.split(".");
		var shortName = parts.length > 0 ? parts[parts.length - 1] : "";
		var root = rootKind ?? (shortName + "Material");
		if (!isValidIdentifier(root) || RESERVED_IDENTIFIERS.exists(root))
			throw new UsageError('Invalid shader HXON schema root "$root"');

		var programSet:Map<String, Bool> = [];
		var variantSet:Map<String, Bool> = [];
		var blocksByName:Map<String, {block:Block, members:Array<Member>, signature:String}> = [];
		var imagesByName:Map<String, {image:ShaderImage, pairings:Map<String, Bool>}> = [];
		var samplersByName:Map<String, ShaderSampler> = [];
		var storageByName:Map<String, StorageBuffer> = [];

		for (program in entries) {
			programSet.set(program.name, true);
			variantSet.set(program.variant, true);

			for (block in program.blocks) {
				var sortedMembers = block.members.copy();
				sortedMembers.sort(compareMembers);
				var signature = blockSignature(block, sortedMembers);
				var existing = blocksByName.get(block.name);
				if (existing != null) {
					if (existing.signature != signature)
						throw new UsageError('Conflicting layouts for ${block.name}');
				} else {
					blocksByName.set(block.name, {block: block, members: sortedMembers, signature: signature});
				}
			}

			var samplerNamesBySlot:Map<Int, String> = [];
			for (sampler in program.samplers) {
				samplerNamesBySlot.set(sampler.slot, sampler.name);
				if (!samplersByName.exists(sampler.name))
					samplersByName.set(sampler.name, sampler);
			}

			var pairLabelsByImageSlot:Map<Int, Array<String>> = [];
			var firstPairNameByImageSlot:Map<Int, String> = [];
			for (pair in program.pairs) {
				if (!firstPairNameByImageSlot.exists(pair.image))
					firstPairNameByImageSlot.set(pair.image, pair.name);
				var samplerName = samplerNamesBySlot.get(pair.sampler);
				var label = samplerName != null ? 'sampler $samplerName at slot ${pair.sampler} as ${pair.name}'
					: 'sampler slot ${pair.sampler} as ${pair.name}';
				var existing = pairLabelsByImageSlot.get(pair.image);
				if (existing == null)
					pairLabelsByImageSlot.set(pair.image, [label]);
				else if (existing.indexOf(label) < 0)
					existing.push(label);
			}

			for (image in program.images) {
				var imageName = image.name != ""
					? image.name : (firstPairNameByImageSlot.get(image.slot) ?? ('tex_' + image.slot));
				var entry = imagesByName.get(imageName);
				if (entry == null) {
					entry = {image: image, pairings: []};
					imagesByName.set(imageName, entry);
				}
				var pairings = pairLabelsByImageSlot.get(image.slot);
				if (pairings != null)
					for (label in pairings)
						entry.pairings.set(label, true);
			}

			for (buffer in program.storage)
				if (!storageByName.exists(buffer.name))
					storageByName.set(buffer.name, buffer);
		}

		var programNames = sortedKeys(programSet);
		var variantNames = sortedKeys(variantSet);

		var rawBlocks = [for (entry in blocksByName) entry];
		rawBlocks.sort((a, b) -> {
			var stageDiff = stageRank(a.block.stage) - stageRank(b.block.stage);
			if (stageDiff != 0)
				return stageDiff;
			var slotDiff = a.block.slot - b.block.slot;
			return slotDiff != 0 ? slotDiff : std.Comparison.compare(a.block.name, b.block.name);
		});

		var usedBlockKinds:Map<String, Bool> = [root => true];
		var collectedBlocks:Array<CollectedBlock> = [];
		for (entry in rawBlocks) {
			var kind = allocateKind(entry.block.name, "uniform_", usedBlockKinds);
			collectedBlocks.push({kind: kind, block: entry.block, members: entry.members});
		}

		var images:Array<CollectedImage> = [for (name => entry in imagesByName) {
			name: name,
			image: entry.image,
			pairings: sortedKeys(entry.pairings)
		}];
		images.sort((a, b) -> {
			var stageDiff = stageRank(a.image.stage) - stageRank(b.image.stage);
			if (stageDiff != 0)
				return stageDiff;
			var slotDiff = a.image.slot - b.image.slot;
			return slotDiff != 0 ? slotDiff : std.Comparison.compare(a.name, b.name);
		});

		var samplers = [for (sampler in samplersByName) sampler];
		samplers.sort((a, b) -> {
			var stageDiff = stageRank(a.stage) - stageRank(b.stage);
			if (stageDiff != 0)
				return stageDiff;
			var slotDiff = a.slot - b.slot;
			return slotDiff != 0 ? slotDiff : std.Comparison.compare(a.name, b.name);
		});

		var storageBuffers = [for (buffer in storageByName) buffer];
		storageBuffers.sort((a, b) -> {
			var stageDiff = stageRank(a.stage) - stageRank(b.stage);
			if (stageDiff != 0)
				return stageDiff;
			var slotDiff = a.slot - b.slot;
			return slotDiff != 0 ? slotDiff : std.Comparison.compare(a.name, b.name);
		});

		var texturesKind = images.length > 0 ? allocateKind("textures", "shader_", usedBlockKinds) : null;
		var samplersKind = samplers.length > 0 ? allocateKind("samplers", "shader_", usedBlockKinds) : null;
		var storageKind = storageBuffers.length > 0 ? allocateKind("storage_buffers", "shader_", usedBlockKinds) : null;

		var rootChildren:Array<String> = [for (item in collectedBlocks) item.kind];
		if (texturesKind != null)
			rootChildren.push(texturesKind);
		if (samplersKind != null)
			rootChildren.push(samplersKind);
		if (storageKind != null)
			rootChildren.push(storageKind);

		var lines:Array<String> = [];
		lines.push('// Generated by Haxeon from shader reflection for $module. Do not edit.');
		lines.push('schema ${JsonText.quote(root)} {');

		// Root block: selects shader @program and named variant, and owns uniform/resource child blocks.
		lines.push('  block ${JsonText.quote(root)} {');
		if (rootChildren.length > 0)
			lines.push('    children = [${[for (child in rootChildren) JsonText.quote(child)].join(", ")}]');
		emitStringField(lines, "program", programNames.length == 1 ? programNames[0] : null, programNames,
			'Shader @program name in $module.');
		var defaultVariant = variantNames.indexOf("default") >= 0 ? "default"
			: (variantNames.length == 1 ? variantNames[0] : null);
		emitStringField(lines, "variant", defaultVariant, variantNames, 'Named shader variant for $module.');
		lines.push('  }');

		// Uniform block rules.
		for (item in collectedBlocks) {
			var block = item.block;
			lines.push('  block ${JsonText.quote(item.kind)} {');
			lines.push('    labels = 0');
			for (member in item.members) {
				var fieldName = validFieldName(member.name, item.kind);
				var fieldType = hxonType(member);
				var description = memberDescription(block, member);
				lines.push('    field ${JsonText.quote(fieldName)} {');
				lines.push('      type = ${JsonText.quote(fieldType)}');
				lines.push('      required = false');
				lines.push('      description = ${JsonText.quote(description)}');
				lines.push('    }');
			}
			lines.push('  }');
		}

		// Texture slot rules.
		if (texturesKind != null) {
			lines.push('  block ${JsonText.quote(texturesKind)} {');
			lines.push('    labels = 0');
			for (item in images) {
				var fieldName = validFieldName(item.name, texturesKind);
				var image = item.image;
				var kindLabel = image.multisampled ? 'multisampled ${image.type}' : image.type;
				var pairingText = item.pairings.length > 0 ? ', paired with ${item.pairings.join("; ")}' : "";
				var description =
					'${capitalize(image.stage)} $kindLabel ${image.sampleType} texture at slot ${image.slot} (binding ${image.binding}$pairingText).';
				lines.push('    field ${JsonText.quote(fieldName)} {');
				lines.push('      type = "String"');
				lines.push('      required = false');
				lines.push('      description = ${JsonText.quote(description)}');
				lines.push('    }');
			}
			lines.push('  }');
		}

		// Sampler slot rules.
		if (samplersKind != null) {
			lines.push('  block ${JsonText.quote(samplersKind)} {');
			lines.push('    labels = 0');
			for (sampler in samplers) {
				var fieldName = validFieldName(sampler.name, samplersKind);
				var description =
					'${capitalize(sampler.stage)} ${sampler.type} sampler at slot ${sampler.slot} (binding ${sampler.binding}).';
				lines.push('    field ${JsonText.quote(fieldName)} {');
				lines.push('      type = "String"');
				lines.push('      required = false');
				lines.push('      description = ${JsonText.quote(description)}');
				lines.push('    }');
			}
			lines.push('  }');
		}

		// Storage buffer slot rules (for compute / SSBO shaders).
		if (storageKind != null) {
			lines.push('  block ${JsonText.quote(storageKind)} {');
			lines.push('    labels = 0');
			for (buffer in storageBuffers) {
				var fieldName = validFieldName(buffer.name, storageKind);
				var access = buffer.readonly ? "readonly" : "read-write";
				var description = '${capitalize(buffer.stage)} $access storage buffer at slot ${buffer.slot}.';
				lines.push('    field ${JsonText.quote(fieldName)} {');
				lines.push('      type = "String"');
				lines.push('      required = false');
				lines.push('      description = ${JsonText.quote(description)}');
				lines.push('    }');
			}
			lines.push('  }');
		}

		lines.push('}');
		return lines.join("\n") + "\n";
	}

	static function emitStringField(lines:Array<String>, name:String, defaultValue:Null<String>,
			values:Array<String>, description:String):Void {
		lines.push('    field ${JsonText.quote(name)} {');
		lines.push('      type = "String"');
		if (defaultValue != null)
			lines.push('      default = ${JsonText.quote(defaultValue)}');
		if (values.length > 0)
			lines.push('      values = [${[for (v in values) JsonText.quote(v)].join(", ")}]');
		lines.push('      description = ${JsonText.quote(description)}');
		lines.push('    }');
	}

	static function hxonType(member:Member):String {
		var base = switch member.type {
			case "float": "Float";
			case "int": "Int";
			case "vec2" | "vec3" | "vec4" | "mat4": "List<Float>";
			case "ivec2" | "ivec3" | "ivec4": "List<Int>";
			case _: throw new UsageError("Unsupported shader type " + member.type);
		};
		return member.arrayCount > 1 ? 'List<$base>' : base;
	}

	static function memberDescription(block:Block, member:Member):String {
		var label = switch member.type {
			case "float": "Float";
			case "vec2": "Vec2, 2 floats";
			case "vec3": "Vec3, 3 floats";
			case "vec4": "Vec4, 4 floats";
			case "int": "Int";
			case "ivec2": "IVec2, 2 ints";
			case "ivec3": "IVec3, 3 ints";
			case "ivec4": "IVec4, 4 ints";
			case "mat4": "Mat4, 16 floats";
			case _: throw new UsageError("Unsupported shader type " + member.type);
		};
		var glsl = member.arrayCount > 1 ? '${member.type}[${member.arrayCount}]' : member.type;
		var detail = member.arrayCount > 1 ? '${member.arrayCount} x $label' : label;
		var stride = member.arrayStride != null ? ', stride ${member.arrayStride}' : "";
		return 'GLSL $glsl ($detail, std140 offset ${member.offset}$stride) in ${block.stage} uniform block ${block.name} (slot ${block.slot}, ${block.size} bytes).';
	}

	static function blockSignature(block:Block, members:Array<Member>):String {
		var out = JsonText.writer().beginObject();
		out.name("stage").string(block.stage).name("slot").int(block.slot).name("size").int(block.size);
		out.name("members").beginArray();
		for (member in members) {
			out.beginObject().name("name").string(member.name).name("type").string(member.type);
			out.name("arrayCount").int(member.arrayCount).name("offset").int(member.offset).name("arrayStride");
			var stride = member.arrayStride;
			if (stride == null)
				out.nil();
			else
				out.int(stride);
			out.endObject();
		}
		return out.endArray().endObject().toString();
	}

	static function compareMembers(a:Member, b:Member):Int {
		var offsetDiff = a.offset - b.offset;
		return offsetDiff != 0 ? offsetDiff : std.Comparison.compare(a.name, b.name);
	}

	static function stageRank(stage:String):Int
		return switch stage {
			case "vertex": 0;
			case "fragment": 1;
			case "compute": 2;
			case _: 3;
		};

	static function capitalize(text:String):String {
		if (text.isEmpty())
			return text;
		var second = text.indexAfter(text.startIndex());
		return text.slice(text.startIndex(), second).toUpperCase() + text.slice(second);
	}

	static function sortedKeys(set:Map<String, Bool>):Array<String> {
		var result = [for (key in set.keys()) key];
		std.Comparison.sort(result);
		return result;
	}

	static function allocateKind(preferred:String, fallbackPrefix:String, used:Map<String, Bool>):String {
		if (!isValidIdentifier(preferred))
			throw new UsageError('Invalid shader HXON block identifier "$preferred"');
		var candidate = RESERVED_IDENTIFIERS.exists(preferred) ? fallbackPrefix + preferred : preferred;
		if (!used.exists(candidate)) {
			used.set(candidate, true);
			return candidate;
		}
		var prefixed = fallbackPrefix + preferred;
		if (!used.exists(prefixed)) {
			used.set(prefixed, true);
			return prefixed;
		}
		var suffix = 2;
		while (used.exists(prefixed + "_" + suffix))
			suffix++;
		var unique = prefixed + "_" + suffix;
		used.set(unique, true);
		return unique;
	}

	static function validFieldName(name:String, blockKind:String):String {
		if (!isValidIdentifier(name) || RESERVED_IDENTIFIERS.exists(name))
			throw new UsageError('Invalid shader HXON field "$name" in block "$blockKind"');
		return name;
	}

	static function isValidIdentifier(name:String):Bool {
		if (name.isEmpty())
			return false;
		var bytes = name.utf8Bytes(), first = bytes.get(0);
		if (!(first == 95 || (first >= 65 && first <= 90) || (first >= 97 && first <= 122)))
			return false;
		for (i in 1...bytes.length) {
			var c = bytes.get(i);
			if (!(c == 95 || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57)))
				return false;
		}
		return true;
	}
}
