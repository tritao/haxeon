package build.shader;

import compiler.core.DynamicJson;
import compiler.core.UsageError;
import platform.HostFiles;
import project.ManifestSchema.ManifestObject;

typedef Attribute = {
	final slot:Int;
	final name:String;
	final type:String;
	final semantic:String;
	final semanticIndex:Int;
}

typedef Member = {
	final name:String;
	final type:String;
	final arrayCount:Int;
	final offset:Int;
	final arrayStride:Null<Int>;
}

typedef Block = {
	final slot:Int;
	final binding:Int;
	final size:Int;
	final stage:String;
	final name:String;
	final members:Array<Member>;
	final uniforms:Array<Member>;
}

typedef ShaderImage = {
	final slot:Int;
	final binding:Int;
	final stage:String;
	final name:String;
	final type:String;
	final sampleType:String;
	final multisampled:Bool;
}

typedef ShaderSampler = {
	final slot:Int;
	final binding:Int;
	final stage:String;
	final name:String;
	final type:String;
}

typedef ImageSampler = {
	final image:Int;
	final sampler:Int;
	final samplerBinding:Int;
	final name:String;
}

typedef StorageBuffer = {
	final slot:Int;
	final stage:String;
	final name:String;
	final readonly:Bool;
}

typedef Threads = {
	final x:Int;
	final y:Int;
	final z:Int;
}

/** A graphics program has vertex and fragment sources; a compute program has only a compute source. */
typedef Program = {
	final name:String;
	final variant:String;
	final attributes:Array<Attribute>;
	final blocks:Array<Block>;
	final images:Array<ShaderImage>;
	final samplers:Array<ShaderSampler>;
	final pairs:Array<ImageSampler>;
	final storage:Array<StorageBuffer>;
	final vertex:Null<String>;
	final fragment:Null<String>;
	final compute:Null<String>;
	final threads:Null<Threads>;
}

/** The boundary between the NativeKit reflection document and typed shader generation. */
class ShaderSchema {
	public static function read(path:String, target:String):Array<Program>
		return parseJson(HostFiles.readText(path), target, path);

	public static function parseJson(text:String, target:String, ?context:String):Array<Program> {
		var label = context ?? "nkgpu-shader-reflection/1";
		var root = ManifestObject.tryOf(DynamicJson.parse(text), label);
		if (root == null)
			throw invalid("schema", "string");
		if (string(root, "schema") != "nkgpu-shader-reflection/1")
			throw new UsageError("Unsupported NativeKit shader reflection schema");
		var programs = object(root, "programs"), sources = object(root, "sources"), result = [];
		var names = programs.keys();
		names.sort(Reflect.compare);
		for (name in names) {
			var named = object(programs, name), variants = named.keys();
			variants.sort(Reflect.compare);
			for (variant in variants)
				result.push(program(name, variant, target, object(object(object(named, variant), "targets"), target),
					sources));
		}
		return result;
	}

	static function program(name:String, variant:String, target:String, data:ManifestObject,
			sources:ManifestObject):Program {
		var stages = object(data, "stages"), entry = target.startsWith("metal_") ? "main0" : "main";
		function source(stage:String):Null<String> {
			if (!stages.has(stage))
				return null;
			var value = object(stages, stage);
			if (string(value, "entry_point") != entry)
				throw new UsageError('Expected entry point $entry for $stage in $name');
			return string(sources, string(value, "source"));
		}
		var vertex = source("vertex"), fragment = source("fragment"), compute = source("compute");
		if (compute == null ? vertex == null || fragment == null : vertex != null || fragment != null)
			throw new UsageError('$name needs @vs and @fs stages or one @cs stage');
		var threads = object(data, "threads");
		var samplerBindings:Map<Int, Int> = [];
		var samplers:Array<ShaderSampler> = [];
		for (sampler in array(data, "samplers")) {
			var samplerSlot = integer(sampler, "slot"), samplerBinding = integer(sampler, "binding");
			samplerBindings.set(samplerSlot, samplerBinding);
			samplers.push({
				slot: samplerSlot,
				binding: samplerBinding,
				stage: string(sampler, "stage"),
				name: string(sampler, "name"),
				type: string(sampler, "type")
			});
		}
		return {
			name: name,
			variant: variant,
			attributes: array(data, "attributes").map(attribute),
			blocks: array(data, "uniform_blocks").map(block),
			images: [for (image in array(data, "images")) {
				slot: integer(image, "slot"),
				binding: integer(image, "binding"),
				stage: string(image, "stage"),
				name: image.has("name") ? string(image, "name") : "",
				type: string(image, "type"),
				sampleType: string(image, "sample_type"),
				multisampled: boolean(image, "multisampled")
			}],
			samplers: samplers,
			pairs: [for (pair in array(data, "image_sampler_pairs")) imageSampler(pair, samplerBindings, name)],
			storage: [for (buffer in array(data, "storage_buffers")) {
				slot: integer(buffer, "slot"),
				stage: string(buffer, "stage"),
				name: string(buffer, "name"),
				readonly: boolean(buffer, "readonly")
			}],
			vertex: vertex,
			fragment: fragment,
			compute: compute,
			threads: threads.has("x") ? {
				x: integer(threads, "x"),
				y: integer(threads, "y"),
				z: integer(threads, "z")
			} : null
		};
	}

	static function imageSampler(data:ManifestObject, samplerBindings:Map<Int, Int>, program:String):ImageSampler {
		var sampler = integer(data, "sampler_slot"), binding = samplerBindings.get(sampler);
		if (binding == null)
			throw new UsageError("Missing shader table sampler in " + program);
		var samplerBinding:Int = binding;
		return {
			image: integer(data, "image_slot"),
			sampler: sampler,
			samplerBinding: samplerBinding,
			name: string(data, "name")
		};
	}

	static function attribute(data:ManifestObject):Attribute {
		var semantic = object(data, "semantic"), format = string(data, "format");
		var type = switch format {
			case "float": "float";
			case "float2": "vec2";
			case "float3": "vec3";
			case "float4": "vec4";
			case _: throw new UsageError("Unsupported shader vertex format " + format);
		};
		return {
			slot: integer(data, "slot"),
			name: string(data, "name"),
			type: type,
			semantic: string(semantic, "name"),
			semanticIndex: integer(semantic, "index")
		};
	}

	static function block(data:ManifestObject):Block {
		return {
			slot: integer(data, "slot"),
			binding: integer(data, "binding"),
			size: integer(data, "size"),
			stage: string(data, "stage"),
			name: string(data, "name"),
			members: [for (item in array(data, "members")) member(item, true)],
			uniforms: [for (item in array(data, "gl_uniforms")) member(item, false)]
		};
	}

	static function member(data:ManifestObject, layout:Bool):Member {
		return {
			name: string(data, "name"),
			type: string(data, "type"),
			arrayCount: integer(data, "array_count"),
			offset: layout ? integer(data, "offset") : 0,
			arrayStride: data.has("array_stride") ? integer(data, "array_stride") : null
		};
	}

	static function object(data:ManifestObject, field:String):ManifestObject {
		var value = ManifestObject.tryOf(data.rawField(field), data.context);
		if (value == null)
			throw invalid(field, "object");
		return value;
	}

	/** The objects of the array at `field`; an item that is not an object makes the array invalid. */
	static function array(data:ManifestObject, field:String):Array<ManifestObject> {
		var value:Dynamic = data.rawField(field);
		if (!(value is Array))
			throw invalid(field, "array");
		var items:Array<Dynamic> = cast value, result:Array<ManifestObject> = [];
		for (item in items) {
			var entry = ManifestObject.tryOf(item, data.context);
			if (entry == null)
				throw invalid(field, "array");
			result.push(entry);
		}
		return result;
	}

	static function integer(data:ManifestObject, field:String):Int {
		var value:Dynamic = data.rawField(field);
		if (!(value is Int))
			throw invalid(field, "non-negative integer");
		var result:Int = cast value;
		if (result < 0)
			throw invalid(field, "non-negative integer");
		return result;
	}

	static function string(data:ManifestObject, field:String):String {
		var value:Dynamic = data.rawField(field);
		if (!(value is String))
			throw invalid(field, "string");
		var result:String = cast value;
		return result;
	}

	static function boolean(data:ManifestObject, field:String):Bool {
		var value:Dynamic = data.rawField(field);
		if (!(value is Bool))
			throw invalid(field, "boolean");
		var result:Bool = cast value;
		return result;
	}

	static function invalid(field:String, type:String):UsageError
		return new UsageError('Invalid NativeKit shader reflection. Expected a $type in "$field".');
}
