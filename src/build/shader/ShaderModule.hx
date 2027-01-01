package build.shader;

import build.shader.ShaderSchema.Attribute;
import build.shader.ShaderSchema.Member;
import build.shader.ShaderSchema.Program;
import build.shader.ShaderSchema.ShaderImage;
import compiler.core.JsonText;
import compiler.core.UsageError;
import std.regex.Regex;

class ShaderModule {
	static final targets = [
		"glsl410" => "Glsl410",
		"glsl300es" => "Glsl300Es",
		"hlsl5" => "Hlsl5",
		"metal_macos" => "MetalMacos",
		"metal_ios" => "MetalIos",
		"glsl430" => "Glsl430",
		"glsl310es" => "Glsl310Es"
	];
	static final types = [
		"float" => "Float",
		"vec2" => "Float2",
		"vec3" => "Float3",
		"vec4" => "Float4",
		"int" => "Int",
		"ivec2" => "Int2",
		"ivec3" => "Int3",
		"ivec4" => "Int4",
		"mat4" => "Mat4"
	];
	static final images = ["2d" => "TwoD", "array" => "Array", "cube" => "Cube", "cube_array" => "CubeArray"];

	public static function generate(module:String, target:String, entries:Array<Program>):String {
		var parts = module.split("."),
			popped = parts.pop(),
			name = popped == null ? "" : popped,
			first:Null<Array<Attribute>> = null;
		var definitions = [], declarations = [], programs:Map<String, Array<{variant:String, program:Program}>> = [];
		var blocks:Map<String, String> = [];
		for (program in entries) {
			var attrs = program.attributes;
			attrs.sort((a, b) -> a.slot - b.slot);
			if (program.compute == null) {
				if (first == null)
					first = attrs;
				else if (!sameAttributes(first, attrs))
					throw new UsageError("Graphics programs in a module require one vertex interface");
			}
			for (block in program.blocks) {
				var fields = block.members;
				var record = name + pascal(block.name);
				var definition = uniformRecord(record, block.size, fields);
				if (blocks.exists(record)) {
					if (blocks.get(record) != definition)
						throw new UsageError('Conflicting layouts for ${block.name}');
				} else {
					blocks.set(record, definition);
					definitions.push(definition);
					declarations.push('public static final ${camel(block.name)} = new ShaderUniformBlock<$record>(${block.slot}, ShaderStage.${pascal(block.stage)}, sizeof<$record>());');
				}
			}
			var items = programs.get(program.name);
			if (items == null) {
				items = [];
				programs.set(program.name, items);
			}
			items.push({variant: program.variant, program: program});
		}
		if (entries.length == 0)
			throw new UsageError("Shader has no programs");
		if (first != null && first.length > 0) {
			var offset = 0, fields = [], attributes = [];
			for (attr in first) {
				var field = camel(attr.name);
				fields.push('${field}Offset: $offset');
				attributes.push('{slot: ${attr.slot}, bufferIndex: 0, offset: $offset, format: VertexFormat.${types.get(attr.type)}}');
				offset += 4 * components(attr.type);
			}
			// One field per line: people read this record to see the offsets the shader implies.
			declarations.push('public static final Vertex = {\n\t\tstride: $offset,\n\t\t${fields.join(",\n\t\t")},\n\t\tlayout: new VertexLayout($offset, [\n\t\t\t${attributes.join(",\n\t\t\t")}\n\t\t])\n\t};');
		}
		var names = [for (key in programs.keys()) key];
		std.Comparison.sort(names);
		for (key in names) {
			var field = camel(key),
				programEntries = programs.get(key),
				variantType = name + (names.length == 1 ? "" : pascal(key)) + "Variant";
			if (programEntries == null)
				continue;
			if (programEntries.length == 1) {
				declarations.push('public static final $field = ${descriptor(programEntries[0].program, target)};');
				if (names.length == 1)
					declarations.push('public static function create(renderer:Renderer):Result<Shader, GpuError> return Shader.create(renderer, $field);');
				continue;
			}
			var labels = [for (entry in programEntries) pascal(entry.variant)];
			definitions.push('enum $variantType { ${labels.join("; ")}; }');
			for (index => entry in programEntries)
				declarations.push('private static final $field${labels[index]} = ${descriptor(entry.program, target)};');
			var cases = [for (label in labels) 'case $label: $field$label;'];
			declarations.push('public static function $field(variant:$variantType):ShaderProgram return switch variant { ${cases.join(" ")} };');
			if (names.length == 1)
				declarations.push('public static function create(renderer:Renderer, variant:$variantType):Result<Shader, GpuError> return Shader.create(renderer, $field(variant));');
		}
		return 'package ${parts.join(".")};\n\nimport haxeon.gpu.Enums;\nimport haxeon.gpu.GpuError;\nimport haxeon.gpu.Renderer;\nimport haxeon.gpu.Shader;\nimport haxeon.gpu.ShaderProgram;\nimport haxeon.gpu.ShaderUniformBlock;\nimport haxeon.gpu.VertexLayout;\n\n${definitions.join("\n")}\nclass $name {\n\t${declarations.join("\n\t")}\n}\n';
	}

	static function sameAttributes(left:Array<Attribute>, right:Array<Attribute>):Bool {
		if (left.length != right.length)
			return false;
		for (index => a in left) {
			var b = right[index];
			if (a.slot != b.slot || a.name != b.name || a.type != b.type || a.semantic != b.semantic
				|| a.semanticIndex != b.semanticIndex)
				return false;
		}
		return true;
	}

	static function descriptor(program:Program, target:String):String {
		var attrs = [for (attr in program.attributes)
			'{slot: ${attr.slot}, name: ${JsonText.quote(attr.name)}, semantic: ${JsonText.quote(attr.semantic)}, semanticIndex: ${attr.semanticIndex}}'];
		var blocks:Array<String> = [], uniforms:Array<String> = [], textures:Array<String> = [];
		for (block in program.blocks) {
			blocks.push('{slot: ${block.slot}, binding: ${block.binding}, stage: ShaderStage.${pascal(block.stage)}, size: ${block.size}}');
			for (index => member in block.uniforms)
				uniforms.push('{block: ${block.slot}, member: $index, name: ${JsonText.quote(member.name)}, type: UniformType.${types.get(member.type)}, count: ${member.arrayCount}}');
		}
		var views:Map<Int, ShaderImage> = [];
		for (image in program.images)
			views.set(image.slot, image);
		for (pair in program.pairs) {
			var image = views.get(pair.image);
			if (image == null || image.sampleType != "float" || image.multisampled || !images.exists(image.type))
				throw new UsageError("Unsupported shader texture type");
			textures.push('{view: ${image.slot}, sampler: ${pair.sampler}, viewBinding: ${image.binding}, samplerBinding: ${pair.samplerBinding}, stage: ShaderStage.${pascal(image.stage)}, type: ImageType.${images.get(image.type)}, name: ${JsonText.quote(pair.name)}}');
		}
		var storage = [for (buffer in program.storage)
			'{view: ${buffer.slot}, stage: ShaderStage.${pascal(buffer.stage)}, readonly: ${buffer.readonly}, name: ${JsonText.quote(buffer.name)}}'];
		var threads = program.threads == null
			? "null" : '{x: ${program.threads.x}, y: ${program.threads.y}, z: ${program.threads.z}}';
		var vertex = JsonText.quote(program.vertex),
			fragment = JsonText.quote(program.fragment),
			compute = JsonText.quote(program.compute);
		return 'new ShaderProgram([${attrs.join(", ")}], [{\n\t\ttarget: ShaderTarget.${targets.get(target)},\n\t\tvertex: $vertex,\n\t\tfragment: $fragment,\n\t\tcompute: $compute,\n\t\tthreads: $threads,\n\t\tblocks: [${blocks.join(", ")}],\n\t\tuniforms: [${uniforms.join(", ")}],\n\t\ttextures: [${textures.join(", ")}],\n\t\tstorageBuffers: [${storage.join(", ")}]\n\t}])';
	}

	static function uniformRecord(name:String, size:Int, fields:Array<Member>):String {
		var declarations = [], assertions = ['$size'], cursor = 0;
		for (field in fields) {
			var member = camel(field.name), width = components(field.type);
			var scalar = field.type.startsWith("i") ? "Int" : "Float32";
			var stride:Int = field.arrayStride ?? width * 4;
			for (index in 0...field.arrayCount) {
				var offset:Int = field.offset + index * stride;
				if (offset < cursor || (offset - cursor) % 4 != 0)
					throw new UsageError("Invalid offset in " + name);
				while (cursor < offset) {
					declarations.push('private var pad$cursor:Int;');
					cursor += 4;
				}
				var label = index == 0 ? member : member + "_" + index;
				assertions.push(JsonText.quote(label));
				assertions.push('$offset');
				for (component in 0...width)
					declarations.push('public var ${component == 0 ? label : label + "_c" + component}:$scalar;');
				cursor += width * 4;
			}
		}
		if (cursor > size || (size - cursor) % 4 != 0)
			throw new UsageError("Invalid size in " + name);
		while (cursor < size) {
			declarations.push('private var pad$cursor:Int;');
			cursor += 4;
		}
		return '@:value @:repr("C") @:assertLayout(${assertions.join(", ")})\nclass $name {\n\t${declarations.join("\n\t")}\n}';
	}

	static function components(kind:String):Int
		return switch kind {
			case "float" | "int": 1;
			case "vec2" | "ivec2": 2;
			case "vec3" | "ivec3": 3;
			case "vec4" | "ivec4": 4;
			case "mat4": 16;
			case _: throw new UsageError("Unsupported shader type " + kind);
		};

	static function pascal(name:String):String {
		if (name == null || !Regex.compile("^[A-Za-z][A-Za-z0-9_]*$").unwrap().isMatch(name))
			throw new UsageError('Invalid shader identifier "$name"');
		return [
			for (part in name.split("_"))
				if (part != "") withFirst(part, first -> first.toUpperCase())
		].join("");
	}

	static function camel(name:String):String {
		var title = pascal(name);
		return withFirst(title, first -> first.toLowerCase());
	}

	/** `text`, which is not empty, with `map` applied to its first code point. */
	static function withFirst(text:String, map:String->String):String {
		var second = text.indexAfter(text.startIndex());
		return map(text.slice(text.startIndex(), second)) + text.slice(second);
	}
}
