package compiler.backend.hl;

import compiler.backend.hl.HlCode.HlDebugSection;
import compiler.backend.hl.HlCode.HlTypeDef;
import compiler.backend.hl.HlFunction.HlDebugLocation;
import compiler.backend.hl.HlFunction.HlInstruction;
import compiler.backend.hl.HlType.HlValueKind;
import compiler.core.DiskFiles;
import compiler.core.ErrorStream;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.SegmentedOutput;
import compiler.core.SourceAnchor.SourceAnchors;
import runtime.SystemRandom;
import runtime.ValueText;
import std.bytes.Bytes as HaxeBytes;
import std.bytes.BytesBuffer;
import std.bytes.SegmentedBytes;
import std.compression.Lz4Block;

/** The source locations of one function's opcodes, by the function's index; `locations[i]` belongs to opcode i. */
typedef HlOpcodeSourceSpanGroup = {
	final index:Int;
	final locations:std.collections.ReadonlyArray<HlDebugLocation>;

	/** The function's instructions, which say which of them are written (`HlWriter.layoutBody`). */
	final body:HlBody;

	/** The variables of the functions inlined into it (`HlFunction.inlineVariables`), for its inline frames. */
	final ?inlineVariables:std.collections.ReadonlyArray<Int>;
}

/** A debug section's header flags and payload as a module stores them. */
private typedef HlStoredSection = {
	final flags:Int;
	final payload:HaxeBytes;
}

/** Serializes the in-memory HashLink model using canonical HLB encodings. */
@:allow(compiler.backend.hl)
class HlWriter {
	public static inline final FUNCTION_IDENTITIES = 1;
	public static inline final OPCODE_SOURCE_SPANS = 2;
	public static inline final SOURCE_SNAPSHOTS = 3;

	/** The lifetime groups of types (docs/adr/0037): a placement hint the VM reads at load, which other readers skip. */
	public static inline final LIFETIME_GROUPS = 4;

	/** The inline frames of functions (ADR 0026, decision 4), which only a debugger reads. */
	public static inline final INLINE_FRAMES = 5;

	/** A debug section flag: the payload is its decoded size (an unsigned index) followed by one LZ4 block (Lz4Block). */
	public static inline final COMPRESSED = 1;

	final output = new BytesBuffer();
	var hasDebug:Bool = false;
	var debugFiles:Array<String> = [];
	var debugFileIndices:Map<String, Int> = [];

	@:processWide("an empty anchor table, never changed")
	static final EMPTY_SOURCES:SourceAnchors = new SourceAnchors([]);

	/** Where the module's debug locations count from (`HlCode.sources`). */
	var sources:SourceAnchors = EMPTY_SOURCES;

	/** By anchor id, the index of its file in `debugFiles` once looked up, else -1; in a module section, the index of the anchor. */
	var anchorFiles:Array<Int> = [];

	var functionScratch:Null<HlFunctionScratch>;

	/** In a module section, the section's index of each table entry the functions name (`HlSectionWriter`); null in a dense module. */
	var local:Null<HlSectionIndices>;

	public function new() {}

	/** What this writer wrote, which it empties: a writer makes one result after another in one buffer. */
	function bytes():HaxeBytes
		return output.takeBytes();

	/** Moves what this writer wrote to the end of `target`'s output, and leaves this one empty. */
	function moveInto(target:HlWriter):Void {
		target.output.addBytes(output.rawBytes(), 0, output.length);
		output.reset();
	}

	/**
	 * The module as one dense HLB 8 module: what an AOT image holds (`CImage`), and what a test writes of a module it lowered by
	 * itself. A build's module is written as sections (`HlSectionWriter`), which the loader links. The functions' names, when the
	 * module has them, go in a function identities section, by which the loader names them.
	 */
	public static function encode(code:HlCode):HaxeBytes {
		if (code.relocations != null)
			throw new compiler.core.InternalError("A build's module is written as sections");
		HlValidator.validate(code);
		var writer = new HlWriter();
		writer.writeCode(code);
		return writer.bytes();
	}

	/** Validate before opening the destination, preserving an older file on validation failure. */
	public static function writeFile(code:HlCode, path:String):Void {
		var module = new SegmentedBytes();
		module.addShared(encode(code));
		saveSegments(module, path);
	}

	/** Writes a module to `path` through a temporary file beside it, so a reader never sees half a module. */
	public static function saveSegments(module:SegmentedBytes, path:String):Void {
		var temporary = path + ".tmp." + ValueText.of(SystemRandom.next(0x3fffffff)),
			destination = DiskFiles.open(temporary, Write),
			open = true;
		try {
			SegmentedOutput.writeStream(module, destination);
			open = false;
			DiskFiles.written(destination.close());
			DiskFiles.rename(temporary, path);
		} catch (error:Exception) {
			if (open)
				_ = destination.close();
			try DiskFiles.deleteFile(temporary) catch (_:Exception) {}
			throw error;
		}
	}

	/** Public because index encoding is part of the HLB format contract. */
	public static function encodeIndex(value:Int):HaxeBytes {
		var writer = new HlWriter();
		writer.writeIndex(value);
		return writer.bytes();
	}

	/** Encodes one function using its canonical HLB function representation. */
	public static function encodeFunction(fn:HlFunction):HaxeBytes {
		var writer = new HlWriter();
		writer.writeFunction(fn);
		return writer.bytes();
	}

	/** Measure exactly the components written by writeCode, without changing the module. */
	public static function reportSize(code:HlCode):Void {
		var writer = new HlWriter();
		writer.prepareDebugFiles(code);
		var part = new HlWriter();
		part.writeStrings(code.strings);
		var strings = part.output.length;
		part = new HlWriter();
		if (writer.hasDebug) {
			part.writeUnsignedIndex(writer.debugFiles.length);
			part.writeStrings(writer.debugFiles);
		}
		var debugFiles = part.output.length;
		var typeSizes:Array<{index:Int, bytes:Int}> = [], types = 0, reflection = 0;
		for (index in 0...code.types.length) {
			part = new HlWriter();
			part.writeType(code.types[index]);
			var size = part.output.length;
			types += size;
			part = new HlWriter();
			part.writeReflectionMembers(code.types[index]);
			reflection += part.output.length;
			typeSizes.push({index: index, bytes: size});
		}
		typeSizes.sort((a, b) -> a.bytes != b.bytes ? b.bytes - a.bytes : a.index - b.index);
		var stringSizes:Array<{index:Int, bytes:Int}> = [];
		for (index in 0...code.strings.length)
			stringSizes.push({index: index, bytes: HaxeBytes.ofString(code.strings[index]).length});
		stringSizes.sort((a, b) -> a.bytes != b.bytes ? b.bytes - a.bytes : a.index - b.index);
		var uses:Map<Int, Int> = [];
		for (fn in code.functions) {
			var body = fn.body;
			for (i in 0...body.length)
				if (body.opcode(i) == HlOp.LoadString) {
					var index = body.argB(i);
					uses.set(index, (uses.get(index) ?? 0) + 1);
				} else if (body.opcode(i) == HlOp.DynGet) {
					var index = body.argC(i);
					uses.set(index, (uses.get(index) ?? 0) + 1);
				}
		}
		var stringUses = [for (index => count in uses) {
			index: index, count: count
		}];
		stringUses.sort((a, b) -> a.count != b.count ? b.count - a.count : a.index - b.index);
		part = new HlWriter();
		for (global in code.globals)
			part.writeIndex(global);
		var globals = part.output.length;
		part = new HlWriter();
		for (native in code.natives) {
			part.writeIndex(native.library);
			part.writeIndex(native.name);
			part.writeIndex(native.type);
			part.writeUnsignedIndex(native.functionIndex);
		}
		var natives = part.output.length;
		part = new HlWriter();
		part.writePrefixWithDebug(code, writer);
		var prefix = part.output.length;
		var functions = 0, functionDebug = 0, debugSizes:Array<{index:Int, bytes:Int}> = [];
		for (fn in code.functions) {
			var plain = encodeFunction(fn).length;
			functions += plain;
			var debug = writer.encodePreparedFunction(fn).length - plain;
			functionDebug += debug;
			if (debug > 0)
				debugSizes.push({index: fn.functionIndex, bytes: debug});
		}
		debugSizes.sort((a, b) -> a.bytes != b.bytes ? b.bytes - a.bytes : a.index - b.index);
		part = new HlWriter();
		part.writeConstants(code);
		var constants = part.output.length;
		part = new HlWriter();
		part.writeDebugSections(code);
		var debugSections = part.output.length;
		var scalarConstants = code.ints.length * 4 + code.floats.length * 8;
		var header = prefix - strings - debugFiles - types - globals - natives - scalarConstants;
		var out = JsonText.writer().beginObject();
		out.name("target").string("hl").name("header").int(header).name("scalarConstants").int(scalarConstants);
		out.name("strings").int(strings).name("debugFiles").int(debugFiles).name("types").int(types - reflection);
		out.name("reflectionMembers").int(reflection).name("globals").int(globals).name("natives").int(natives);
		out.name("functions").int(functions).name("functionDebug").int(functionDebug);
		out.name("constants").int(constants).name("debugSections").int(debugSections).name("sections").beginArray();
		for (section in code.debugSections) {
			if (section.kind == INLINE_FRAMES && section.payload.length == 0)
				continue;
			out.beginObject().name("kind").int(section.kind).name("version").int(section.version);
			out.name("payload").int(storedSection(section).payload.length);
			out.name("decoded").int(section.payload.length).endObject();
		}
		out.endArray().name("topTypes").beginArray();
		for (entry in typeSizes.slice(0, 30)) {
			out.beginObject().name("index").int(entry.index).name("bytes").int(entry.bytes);
			out.name("type").string(typeDescription(code.types[entry.index], code.strings)).endObject();
		}
		out.endArray().name("topStrings").beginArray();
		for (entry in stringSizes.slice(0, 30)) {
			out.beginObject().name("index").int(entry.index).name("bytes").int(entry.bytes);
			out.name("value").string(code.strings[entry.index]).endObject();
		}
		out.endArray().name("topStringUses").beginArray();
		for (entry in stringUses.slice(0, 30)) {
			out.beginObject().name("index").int(entry.index).name("references").int(entry.count);
			out.name("value").string(code.strings[entry.index]).endObject();
		}
		out.endArray().name("topFunctionDebug").beginArray();
		for (entry in debugSizes.slice(0, 30))
			out.beginObject().name("index").int(entry.index).name("bytes").int(entry.bytes).endObject();
		ErrorStream.write("SIZE_CENSUS " + out.endArray().endObject().toString() + "\n");
	}

	function writePrefixWithDebug(code:HlCode, prepared:HlWriter):Void {
		hasDebug = prepared.hasDebug;
		debugFiles = prepared.debugFiles;
		debugFileIndices = prepared.debugFileIndices;
		sources = prepared.sources;
		writePrefix(code);
	}

	static function typeDescription(type:HlTypeDef, strings:Array<String>):String
		return switch type {
			case Object(name, _, _, _, _, _, _, _): "object " + strings[name];
			case Structure(name, _, _, _, _, _): "struct " + strings[name];
			case Enum(name, _, _): "enum " + strings[name];
			case Abstract(name): "abstract " + strings[name];
			default: ValueText.of(type);
		};

	/** Member records within the type table; their names and type headers remain in their own categories. */
	function writeReflectionMembers(type:HlTypeDef):Void
		switch type {
			case Object(_, _, _, fields, methods, bindings, _, _) | Structure(_, _, fields, methods, bindings, _):
				writeObjectMembers(fields, methods, bindings);
			case Virtual(_, fields):
				writeFields(fields);
			case Enum(_, _, constructors):
				writeEnumConstructors(constructors);
			default:
		}

	function writeCode(code:HlCode):Void {
		prepareDebugFiles(code);
		writePrefix(code);
		for (fn in code.functions)
			writeFunction(fn);
		writeConstants(code);
		writeDebugSections(code);
	}

	/** Constants follow the functions in the HLB layout. */
	function writeConstants(code:HlCode):Void
		for (constant in code.constants) {
			writeUnsignedIndex(constant.global);
			writeUnsignedIndex(constant.fields.length);
			for (field in constant.fields)
				writeUnsignedIndex(field);
		}

	function writePrefix(code:HlCode):Void {
		output.writeUtf8("HLB");
		output.writeByte(HlCode.VERSION);
		writeUnsignedIndex(hasDebug ? 1 : 0);
		writeUnsignedIndex(code.ints.length);
		writeUnsignedIndex(code.floats.length);
		writeUnsignedIndex(code.strings.length);
		writeUnsignedIndex(0); // byte blobs
		writeUnsignedIndex(code.types.length);
		writeUnsignedIndex(code.globals.length);
		writeUnsignedIndex(code.natives.length);
		writeUnsignedIndex(code.functions.length);
		writeUnsignedIndex(code.constants.length);
		writeUnsignedIndex(code.entryPoint);

		for (value in code.ints)
			output.writeInt32(value);
		for (value in code.floats)
			output.writeDouble(value);
		writeStrings(code.strings);
		output.writeInt32(0); // byte blob storage size
		if (hasDebug) {
			writeUnsignedIndex(debugFiles.length);
			writeStrings(debugFiles);
		}

		for (type in code.types)
			writeType(type);
		// HashLink's decoder reads the global type table before natives.
		for (global in code.globals)
			writeIndex(global);
		for (native in code.natives) {
			writeIndex(native.library);
			writeIndex(native.name);
			writeIndex(native.type);
			writeUnsignedIndex(native.functionIndex);
		}
	}

	function encodePreparedFunction(fn:HlFunction):HaxeBytes {
		var writer = new HlWriter();
		writer.hasDebug = hasDebug;
		writer.debugFiles = debugFiles;
		writer.debugFileIndices = debugFileIndices;
		writer.sources = sources;
		writer.anchorFiles = anchorFiles;
		writer.functionScratch = scratch();
		writer.writeFunction(fn);
		return writer.bytes();
	}

	function writeDebugSections(code:HlCode):Void {
		var named = code.functionNames.length == code.functions.length && code.functions.length > 0,
			sections = named
				? [HlDebugSection.of(FUNCTION_IDENTITIES, 1, 0, encodeFunctionIdentities(code), Lz4Block.HIGH)]
				.concat(code.debugSections) : code.debugSections;
		// A module that inlined nothing has no inline frames to say.
		sections = [for (section in sections) if (section.kind != INLINE_FRAMES || section.payload.length > 0) section];
		if (code.typeLifetimes.length > 0)
			sections = sections.concat([
				HlDebugSection.of(LIFETIME_GROUPS, 1, 0, encodeLifetimes(code.typeLifetimes, index -> index))
			]);
		writeUnsignedIndex(sections.length);
		for (section in sections) {
			if (section.kind <= 0 || section.version <= 0 || section.flags < 0)
				throw new InternalError("Invalid HLB debug section header");
			var stored = storedSection(section);
			writeUnsignedIndex(section.kind);
			writeUnsignedIndex(section.version);
			writeUnsignedIndex(stored.flags);
			writeUnsignedIndex(stored.payload.length);
			output.add(stored.payload);
		}
	}

	/** A section's header flags and payload as the module stores them: compressed when it asks to be. */
	static function storedSection(section:HlDebugSection):HlStoredSection {
		var payload = section.payload, level = section.compression;
		if (level == null)
			return {flags: section.flags, payload: payload};
		var block = Lz4Block.compress(payload, level);
		var writer = new HlWriter();
		writer.writeUnsignedIndex(payload.length);
		writer.output.add(block);
		return {flags: section.flags | COMPRESSED, payload: writer.bytes()};
	}

	/**
	 * The function identities of a dense module, by which the loader names its functions: each function's index is its stable id, as
	 * the loader of sections gives it, and its name the qualified name (`HlCode.functionNames`).
	 */
	static function encodeFunctionIdentities(code:HlCode):HaxeBytes {
		var writer = new HlWriter(), names = code.functionNames;
		writer.writeUnsignedIndex(code.functions.length);
		for (position in 0...code.functions.length) {
			var index = code.functions[position].functionIndex, name = names[position], dot = name.findLast(".");
			writer.writeUnsignedIndex(index);
			writer.writeUnsignedIndex(index);
			writer.writeSizedString(name);
			writer.writeSizedString(dot == null ? name : name.slice(name.indexAfter(dot)));
			writer.writeSizedString("");
			writer.writeIndex(0);
			writer.writeIndex(0);
			writer.writeUnsignedIndex(0);
			writer.writeUnsignedIndex(name.startsWith("__") ? 1 : 0);
		}
		return writer.bytes();
	}

	/** Encode the locations that lowering already keeps grouped by function: one mapping per opcode. */
	public static function encodeOpcodeSourceSpanGroups(groups:Array<HlOpcodeSourceSpanGroup>,
			sources:SourceAnchors):HaxeBytes {
		var writer = new HlWriter();
		writer.sources = sources;
		writer.writeOpcodeSourceSpanGroups(groups);
		return writer.bytes();
	}

	/** Writes what `encodeOpcodeSourceSpanGroups` encodes, for locations whose anchors are of this writer's `sources`. */
	function writeOpcodeSourceSpanGroups(groups:Array<HlOpcodeSourceSpanGroup>):Void {
		var files:Array<String> = [],
			fileIndices:Map<String, Int> = [],
			previousAnchor = -1;
		for (group in groups)
			for (location in group.locations)
				if (location.anchor != previousAnchor) {
					previousAnchor = location.anchor;
					var file = sources.path(previousAnchor);
					if (!fileIndices.exists(file)) {
						if (file == "")
							throw new InternalError("Invalid HLB opcode source span");
						fileIndices.set(file, files.length);
						files.push(file);
					}
				}
		var ordered = orderedSpanGroups(groups);
		writeUnsignedIndex(files.length);
		for (file in files)
			writeSizedString(file);
		writeUnsignedIndex(ordered.length);
		for (group in ordered) {
			var positions = startSpanGroup(group), fileIndex = -1, offset = 0, line = 0, hash = 0;
			previousAnchor = -1;
			for (index in 0...group.locations.length) {
				if (positions[index + 1] == positions[index])
					continue;
				var location = group.locations[index];
				if (location.anchor != previousAnchor) {
					previousAnchor = location.anchor;
					fileIndex = cast fileIndices.get(sources.path(previousAnchor));
					offset = sources.offset(previousAnchor);
					line = sources.line(previousAnchor);
					hash = sources.hash(previousAnchor);
				}
				writeUnsignedIndex(positions[index]);
				writeUnsignedIndex(fileIndex);
				writeSpanPlace(location, offset, line);
				output.writeInt32(location.generatedText ? 0 : hash);
				writeUnsignedIndex(location.flags);
			}
		}
	}

	/**
	 * A module section's opcode spans (version 4): as a dense module's, but each names its anchor by the section's index
	 * (`anchorFiles`) in place of a file and the hash of its text, and its offsets and lines count from the anchor's. The lowest
	 * bit of the flags says that the text is the compiler's, of which no snapshot is carried (`HlDebugLocation.generatedText`).
	 */
	public function writeAnchoredSpanGroups(groups:Array<HlOpcodeSourceSpanGroup>):Void {
		var ordered = orderedSpanGroups(groups);
		writeUnsignedIndex(ordered.length);
		for (group in ordered) {
			var positions = startSpanGroup(group);
			for (index in 0...group.locations.length) {
				if (positions[index + 1] == positions[index])
					continue;
				var location = group.locations[index];
				writeUnsignedIndex(positions[index]);
				writeUnsignedIndex(anchorFiles[location.anchor]);
				writeSpanPlace(location, 0, 0);
				writeUnsignedIndex(location.flags << 1 | (location.generatedText ? 1 : 0));
			}
		}
	}

	/** `groups`, checked, by rising function index: lowering and a section's encoder give them so, and only another order is sorted. */
	static function orderedSpanGroups(groups:Array<HlOpcodeSourceSpanGroup>):Array<HlOpcodeSourceSpanGroup> {
		var rising = true;
		for (position in 0...groups.length) {
			var group = groups[position];
			if (group.index < 0)
				throw new InternalError("Invalid HLB opcode source-span function");
			if (position > 0 && group.index <= groups[position - 1].index)
				rising = false;
			for (location in group.locations) {
				var validRange = (location.start == -1 && location.end == -1) || (location.start >= 0
					&& location.end >= location.start);
				if (location.line < 0
					|| location.column < 1
					|| location.endLine < location.line
					|| location.endColumn < 1
					|| (location.endLine == location.line
					&& location.endColumn < location.column)
					|| location.flags < 0
					|| !validRange)
					throw new InternalError("Invalid HLB opcode source span");
			}
		}
		if (rising)
			return groups;
		var ordered = groups.copy();
		ordered.sort((left, right) -> left.index - right.index);
		for (position in 1...ordered.length)
			if (ordered[position].index == ordered[position - 1].index)
				throw new InternalError("Invalid HLB opcode source-span function");
		return ordered;
	}

	/**
	 * Writes anchored opcode source spans into `this` and, when any function has inline frames or inline variables, writes
	 * section 5:2 into `framesWriter` in the same pass — validating span groups and laying out each function body once.
	 * Returns whether `framesWriter` received any inline frames.
	 */
	public function writeAnchoredSpanGroupsAndInlineFrames(groups:Array<HlOpcodeSourceSpanGroup>,
			framesWriter:HlWriter):Bool {
		var ordered = orderedSpanGroups(groups);
		var s = scratch(), frameSet = s.inlineFrames;
		frameSet.reset();
		writeUnsignedIndex(ordered.length);
		for (group in ordered) {
			var positions = startSpanGroup(group);
			var hasInlined = group.inlineVariables != null && group.inlineVariables.length > 0;
			var previousInlined = -1;
			for (index in 0...group.locations.length) {
				if (positions[index + 1] == positions[index])
					continue;
				var location = group.locations[index];
				if (!hasInlined && location.toInt() != previousInlined) {
					previousInlined = location.toInt();
					if (location.isInlined())
						hasInlined = true;
				}
				writeUnsignedIndex(positions[index]);
				writeUnsignedIndex(anchorFiles[location.anchor]);
				writeSpanPlace(location, 0, 0);
				writeUnsignedIndex(location.flags << 1 | (location.generatedText ? 1 : 0));
			}
			if (hasInlined)
				frameSet.collect(group.index, group.locations, group.inlineVariables ?? NO_INLINE_VARS, positions);
		}
		if (frameSet.groupCount() == 0)
			return false;
		framesWriter.anchorFiles = anchorFiles;
		framesWriter.writeAnchoredInlineFrameSet(frameSet, s);
		return true;
	}

	@:processWide("immutable empty inline variable list sentinel, never mutated")
	static final NO_INLINE_VARS:std.collections.ReadonlyArray<Int> = [];

	/**
	 * The inline frames of `groups` as a dense module holds them (section 5:1); empty bytes when no function has any. The
	 * functions and their opcodes are numbered as their source spans number them.
	 */
	public static function encodeInlineFrames(groups:Array<HlOpcodeSourceSpanGroup>, sources:SourceAnchors):HaxeBytes {
		var writer = new HlWriter();
		writer.sources = sources;
		var s = writer.scratch(), frameSet = s.inlineFrames;
		writer.collectInlineFrames(groups, frameSet);
		if (frameSet.groupCount() == 0)
			return HaxeBytes.alloc(0);
		writer.collectInlineNames(frameSet, s);
		var files:Array<String> = [], fileIndices:Map<String, Int> = [];
		var frames = frameSet.frames, at = 0;
		while (at < frames.length) {
			var call = HlDebugLocation.fromInt(frames[at + 2]);
			if (call.located) {
				var file = sources.path(call.anchor);
				if (!fileIndices.exists(file)) {
					if (file == "")
						throw new InternalError("Invalid HLB inline call site");
					fileIndices.set(file, files.length);
					files.push(file);
				}
			}
			at += HlInlineFrames.FRAME_STRIDE;
		}
		writer.writeInlineNames(s.inlineNameList);
		writer.writeUnsignedIndex(files.length);
		for (file in files)
			writer.writeSizedString(file);
		writer.writeUnsignedIndex(frameSet.groupCount());
		for (group in 0...frameSet.groupCount())
			writer.writeDenseInlineGroup(frameSet, group, s.inlineNameIndices, fileIndices, sources);
		return writer.bytes();
	}

	/**
	 * Writes a module section's inline frames (section 5:2): as a dense module's, but each call names its anchor by the
	 * section's index (`anchorFiles`), its offsets and lines counting from the anchor's, as the section's opcode spans do.
	 * Returns whether any function has one: when none has, nothing is written.
	 */
	public function writeAnchoredInlineFrames(groups:Array<HlOpcodeSourceSpanGroup>):Bool {
		var s = scratch(), frameSet = s.inlineFrames;
		collectInlineFrames(groups, frameSet);
		if (frameSet.groupCount() == 0)
			return false;
		writeAnchoredInlineFrameSet(frameSet, s);
		return true;
	}

	function writeAnchoredInlineFrameSet(frameSet:HlInlineFrames, s:HlFunctionScratch):Void {
		collectInlineNames(frameSet, s);
		writeInlineNames(s.inlineNameList);
		writeUnsignedIndex(frameSet.groupCount());
		for (group in 0...frameSet.groupCount())
			writeAnchoredInlineGroup(frameSet, group, s.inlineNameIndices);
	}

	/** Collects the inline frames of the functions of `groups` that have any, by rising function index, into `frameSet`. */
	function collectInlineFrames(groups:Array<HlOpcodeSourceSpanGroup>, frameSet:HlInlineFrames):Void {
		frameSet.reset();
		for (group in orderedSpanGroups(groups)) {
			var variables = group.inlineVariables,
				inlined = variables != null && variables.length > 0,
				previous = -1;
			if (!inlined)
				for (location in group.locations)
					if (location.toInt() != previous) {
						previous = location.toInt();
						if (location.isInlined()) {
							inlined = true;
							break;
						}
					}
			if (!inlined)
				continue;
			var positions = scratch().positions;
			layoutBodyInto(group.body, positions, scratch().labelIndices, scratch().loopHeads);
			frameSet.collect(group.index, group.locations, variables ?? NO_INLINE_VARS, positions);
		}
	}

	/** Populates `s.inlineNameList` and `s.inlineNameIndices` with every `IrSymbol` named by `frameSet`, in order of first use. */
	function collectInlineNames(frameSet:HlInlineFrames, s:HlFunctionScratch):Void {
		var list = s.inlineNameList, indices = s.inlineNameIndices;
		list.truncate(0);
		indices.clear();
		var frames = frameSet.frames, variables = frameSet.variables;
		for (group in 0...frameSet.groupCount()) {
			var fStart = frameSet.groupFrameStarts[group],
				fEnd = fStart + frameSet.groupFrameCounts[group] * HlInlineFrames.FRAME_STRIDE;
			var at = fStart;
			while (at < fEnd) {
				var symbol = frames[at + 1];
				if (!indices.exists(symbol)) {
					indices.set(symbol, list.length);
					list.push(compiler.ir.IrSymbol.at(symbol).name);
				}
				at += HlInlineFrames.FRAME_STRIDE;
			}
			var vStart = frameSet.groupVarStarts[group],
				vEnd = vStart + frameSet.groupVarCounts[group] * HlInlineFrames.VARIABLE_STRIDE;
			at = vStart + 1;
			while (at < vEnd) {
				var symbol = variables[at];
				if (!indices.exists(symbol)) {
					indices.set(symbol, list.length);
					list.push(compiler.ir.IrSymbol.at(symbol).name);
				}
				at += HlInlineFrames.VARIABLE_STRIDE;
			}
		}
	}

	function writeInlineNames(names:Array<String>):Void {
		writeUnsignedIndex(names.length);
		for (name in names)
			writeSizedString(name);
	}

	function writeAnchoredInlineGroup(frameSet:HlInlineFrames, group:Int, names:Map<Int, Int>):Void {
		writeUnsignedIndex(frameSet.groupIndices[group]);
		var fCount = frameSet.groupFrameCounts[group],
			fAt = frameSet.groupFrameStarts[group],
			frames = frameSet.frames;
		writeUnsignedIndex(fCount);
		for (_ in 0...fCount) {
			writeUnsignedIndex(frames[fAt]);
			writeUnsignedIndex(cast names.get(frames[fAt + 1]));
			var call = HlDebugLocation.fromInt(frames[fAt + 2]);
			if (call.located) {
				writeUnsignedIndex(call.generatedText ? 3 : 1);
				writeUnsignedIndex(anchorFiles[call.anchor]);
				writeSpanPlace(call, 0, 0);
			} else
				writeUnsignedIndex(0);
			fAt += HlInlineFrames.FRAME_STRIDE;
		}
		writeInlineRangesAndVars(frameSet, group, names);
	}

	function writeDenseInlineGroup(frameSet:HlInlineFrames, group:Int, names:Map<Int, Int>,
			fileIndices:Map<String, Int>, sources:SourceAnchors):Void {
		writeUnsignedIndex(frameSet.groupIndices[group]);
		var fCount = frameSet.groupFrameCounts[group],
			fAt = frameSet.groupFrameStarts[group],
			frames = frameSet.frames;
		writeUnsignedIndex(fCount);
		for (_ in 0...fCount) {
			writeUnsignedIndex(frames[fAt]);
			writeUnsignedIndex(cast names.get(frames[fAt + 1]));
			var call = HlDebugLocation.fromInt(frames[fAt + 2]);
			if (call.located) {
				var anchor = call.anchor;
				writeUnsignedIndex(1);
				writeUnsignedIndex(cast fileIndices.get(sources.path(anchor)));
				writeSpanPlace(call, sources.offset(anchor), sources.line(anchor));
				output.writeInt32(call.generatedText ? 0 : sources.hash(anchor));
			} else
				writeUnsignedIndex(0);
			fAt += HlInlineFrames.FRAME_STRIDE;
		}
		writeInlineRangesAndVars(frameSet, group, names);
	}

	function writeInlineRangesAndVars(frameSet:HlInlineFrames, group:Int, names:Map<Int, Int>):Void {
		var rCount = frameSet.groupRangeCounts[group],
			rStart = frameSet.groupRangeStarts[group],
			rEnd = rStart + rCount * HlInlineFrames.RANGE_STRIDE,
			ranges = frameSet.ranges;
		writeUnsignedIndex(rCount);
		var at = rStart;
		while (at < rEnd) {
			writeUnsignedIndex(ranges[at++]);
		}
		var vCount = frameSet.groupVarCounts[group],
			vAt = frameSet.groupVarStarts[group],
			variables = frameSet.variables;
		writeUnsignedIndex(vCount);
		for (_ in 0...vCount) {
			writeUnsignedIndex(variables[vAt]);
			writeUnsignedIndex(cast names.get(variables[vAt + 1]));
			writeUnsignedIndex(variables[vAt + 2]);
			writeUnsignedIndex(variables[vAt + 3]);
			vAt += HlInlineFrames.VARIABLE_STRIDE;
		}
	}

	/** Writes a group's function and opcode count; returns the position of each of its instructions. */
	function startSpanGroup(group:HlOpcodeSourceSpanGroup):Array<Int> {
		var positions = scratch().positions;
		layoutBodyInto(group.body, positions, scratch().labelIndices, scratch().loopHeads);
		writeUnsignedIndex(group.index);
		writeUnsignedIndex(positions[group.body.length]);
		return positions;
	}

	/** A location's offsets, lines and columns, counted from an anchor at `offset` and `line`. */
	function writeSpanPlace(location:HlDebugLocation, offset:Int, line:Int):Void {
		writeIndex(location.start < 0 ? 0 : offset + location.start + 1);
		writeIndex(location.end < 0 ? 0 : offset + location.end + 1);
		writeUnsignedIndex(line + location.line);
		writeUnsignedIndex(location.column);
		writeUnsignedIndex(line + location.endLine);
		writeUnsignedIndex(location.endColumn);
	}

	/**
	 * Lifetime groups: their count, then each group's name (its UTF-8 length and bytes), its type count and its types'
	 * indices as `index` maps them.
	 */
	public static function encodeLifetimes(groups:Array<compiler.backend.hl.HlCode.HlTypeLifetimes>,
			index:(Int) -> Int):HaxeBytes {
		var writer = new HlWriter();
		writer.writeLifetimes(groups, index);
		return writer.bytes();
	}

	/** Writes what `encodeLifetimes` encodes. */
	public function writeLifetimes(groups:Array<compiler.backend.hl.HlCode.HlTypeLifetimes>, index:(Int) -> Int):Void {
		writeUnsignedIndex(groups.length);
		for (entry in groups) {
			writeSizedString(entry.group);
			writeUnsignedIndex(entry.types.length);
			for (type in entry.types)
				writeUnsignedIndex(index(type));
		}
	}

	public static function encodeSourceSnapshots(snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):HaxeBytes {
		var writer = new HlWriter();
		writer.writeSourceSnapshots(snapshots);
		return writer.bytes();
	}

	/** Writes what `encodeSourceSnapshots` encodes. */
	public function writeSourceSnapshots(snapshots:Array<compiler.backend.hl.HlCode.HlSourceSnapshot>):Void {
		var ordered = snapshots;
		if (snapshots.length > 1) {
			ordered = snapshots.copy();
			ordered.sort((left, right) -> left.sourceHash < right.sourceHash ? -1 : left.sourceHash > right.sourceHash
				? 1 : 0);
		}
		writeUnsignedIndex(ordered.length);
		for (position in 0...ordered.length) {
			var snapshot = ordered[position];
			if (snapshot.sourceHash == 0 || (position > 0 && ordered[position - 1].sourceHash == snapshot.sourceHash))
				throw new InternalError("Invalid HLB source snapshot");
			output.writeInt32(snapshot.sourceHash);
			writeUnsignedIndex(snapshot.content.length);
			output.add(snapshot.content);
		}
	}

	function writeSizedString(value:String):Void {
		writeUnsignedIndex(value.byteLength());
		output.writeUtf8(value);
	}

	/** A string table: the size of its text, each string and a zero byte, then their sizes. */
	function writeStrings(strings:Array<String>):Void {
		var total = 0;
		for (value in strings)
			total += checkedLength(value) + 1;
		output.writeInt32(total);
		for (value in strings) {
			output.writeUtf8(value);
			output.writeByte(0);
		}
		for (value in strings)
			writeUnsignedIndex(value.byteLength());
	}

	/**
	 * The string table of the strings of `strings` at `indices`. `checked` has those already found to be strings a table can hold,
	 * for a writer of many tables that share them.
	 */
	function writeStringsAt(strings:Array<String>, indices:Array<Int>, checked:Null<Array<Bool>>):Void {
		var total = 0;
		for (index in indices) {
			if (checked != null && index < checked.length && checked[index]) {
				total += strings[index].byteLength() + 1;
				continue;
			}
			total += checkedLength(strings[index]) + 1;
			if (checked != null) {
				if (index >= checked.length)
					checked.resize(index + 1);
				checked[index] = true;
			}
		}
		output.writeInt32(total);
		for (index in indices) {
			output.writeUtf8(strings[index]);
			output.writeByte(0);
		}
		for (index in indices)
			writeUnsignedIndex(strings[index].byteLength());
	}

	/** How many bytes `value` takes in a string table, which ends each with a zero and so can hold none with one. */
	static function checkedLength(value:String):Int {
		var bytes = value.utf8Bytes();
		for (index in 0...bytes.length)
			if (bytes.get(index) == 0)
				throw new InternalError("HashLink String cannot contain NUL; use Bytes for binary data");
		return bytes.length;
	}

	function writeType(type:HlTypeDef):Void {
		switch type {
			case EnumTag(boxedType, cacheGlobals):
				output.writeByte(HlType.EnumTag);
				writeIndex(boxedType);
				writeUnsignedIndex(cacheGlobals.length);
				for (global in cacheGlobals)
					writeUnsignedIndex(global);
			case Simple(kind):
				output.writeByte(kind);
			case Flavored(kind, value):
				output.writeByte(HlValueKind.MARKER);
				output.writeByte(kind);
				output.writeByte(value);
			case Parameterized(kind, parameter):
				if (kind != HlType.Ref && kind != HlType.Null && kind != HlType.Packed)
					throw new InternalError('Unsupported parameterized HashLink type $kind');
				output.writeByte(kind);
				writeIndex(parameter);
			case Abstract(name):
				output.writeByte(HlType.Abstract);
				writeIndex(name);
			case Function(arguments, result), Method(arguments, result):
				if (arguments.length > 255)
					throw new InternalError("HL function types support at most 255 arguments");
				output.writeByte(type.match(Method(_, _)) ? HlType.Method : HlType.Fun);
				output.writeByte(arguments.length);
				for (argument in arguments)
					writeIndex(argument);
				writeIndex(result);
			case Object(name, base, global, fields, methods, bindings, classId, interfaces):
				output.writeByte(HlType.Obj);
				writeObjectType(name, classId, base, global, fields, methods, bindings, interfaces);
			case Structure(name, global, fields, methods, bindings, interfaces):
				output.writeByte(HlType.Struct);
				writeObjectType(name, -1, -1, global, fields, methods, bindings, interfaces);
			case Virtual(name, fields):
				output.writeByte(HlType.Virtual);
				writeIndex(name);
				writeUnsignedIndex(fields.length);
				writeFields(fields);
			case Enum(name, global, constructors):
				output.writeByte(HlType.Enum);
				writeIndex(name);
				writeUnsignedIndex(global);
				writeUnsignedIndex(constructors.length);
				writeEnumConstructors(constructors);
		}
	}

	function writeObjectType(name:Int, classId:Int, base:Int, global:Int,
			fields:Array<compiler.backend.hl.HlCode.HlObjectField>,
			methods:Array<compiler.backend.hl.HlCode.HlObjectMethod>,
			bindings:Array<Int>, interfaces:Array<Int>):Void {
		writeIndex(name);
		writeIndex(classId);
		writeIndex(base);
		writeUnsignedIndex(global);
		writeUnsignedIndex(fields.length);
		writeUnsignedIndex(methods.length);
		writeUnsignedIndex(Math.trunc(bindings.length / 2));
		writeUnsignedIndex(interfaces.length);
		writeObjectMembers(fields, methods, bindings);
		for (type in interfaces)
			writeIndex(type);
	}

	function writeFields(fields:Array<compiler.backend.hl.HlCode.HlObjectField>):Void {
		for (field in fields) {
			writeIndex(field.name);
			writeIndex(field.type);
		}
	}

	function writeEnumConstructors(constructors:Array<compiler.backend.hl.HlCode.HlEnumConstructor>):Void {
		for (constructor in constructors) {
			writeIndex(constructor.name);
			writeUnsignedIndex(constructor.params.length);
			for (param in constructor.params)
				writeIndex(param);
		}
	}

	function writeObjectMembers(fields:Array<compiler.backend.hl.HlCode.HlObjectField>,
			methods:Array<compiler.backend.hl.HlCode.HlObjectMethod>, bindings:Array<Int>):Void {
		writeFields(fields);
		for (method in methods) {
			writeIndex(method.name);
			writeUnsignedIndex(method.functionIndex);
			writeIndex(method.prototype);
		}
		for (binding in bindings)
			writeUnsignedIndex(binding);
	}

	/**
	 * Where each of a function's instructions lands in what HashLink is given: `positions[i]` for instruction `i`, or, when `i` is
	 * left out, for the instruction written after it; `positions[opcodes.length]` is how many are written. Only labels are left out,
	 * those no jump at or after them lands on: the VM needs a label where a loop is entered again and finds every other jump target
	 * from the jump. Everything that names an instruction by position (jumps, debug lines, assignments, opcode spans, patch
	 * relocations) uses these positions.
	 */
	public static function layout(opcodes:Array<HlInstruction>):Array<Int>
		return layoutBody(HlBody.encode(opcodes));

	public static function layoutBody(body:HlBody):Array<Int> {
		var positions:Array<Int> = [];
		layoutBodyInto(body, positions, [], []);
		return positions;
	}

	/**
	 * `layoutBody` into `positions`, leaving in `labelIndices` the instruction index of each label by id (-1 for an id no label has);
	 * all three arrays are overwritten, so a writer reuses them for every function.
	 */
	static function layoutBodyInto(body:HlBody, positions:Array<Int>, labelIndices:Array<Int>,
			loopHeads:Array<Bool>):Void {
		var count = body.length, labelCount = 0;
		for (index in 0...count)
			if (body.opcode(index) == HlOp.Label) {
				var id = body.argA(index);
				if (id < 0)
					throw new InternalError('Negative HashLink label $id');
				if (id >= labelCount)
					labelCount = id + 1;
			}
		labelIndices.resize(labelCount);
		loopHeads.resize(labelCount);
		for (id in 0...labelCount) {
			labelIndices[id] = -1;
			loopHeads[id] = false;
		}
		for (index in 0...count)
			if (body.opcode(index) == HlOp.Label)
				labelIndices[body.argA(index)] = index;
		for (index in 0...count) {
			var target = jumpTargetAt(body, index);
			if (target >= 0 && target < labelCount) {
				var label = labelIndices[target];
				if (label >= 0 && label <= index)
					loopHeads[target] = true;
			}
		}
		positions.resize(count + 1);
		var written = 0;
		for (index in 0...count) {
			positions[index] = written;
			if (body.opcode(index) != HlOp.Label || loopHeads[body.argA(index)])
				written++;
		}
		positions[count] = written;
	}

	/** The label a jump or trap at `index` in `body` names, or -1 for any other instruction. */
	public static function jumpTargetAt(body:HlBody, index:Int):Int
		return switch body.opcode(index) {
			case HlOp.JumpSignedLessOrEqual | HlOp.JumpSignedLess | HlOp.JumpUnsignedLess | HlOp.JumpEqual
				| HlOp.JumpNotEqual | HlOp.JumpNotLess | HlOp.JumpNotGreaterOrEqual | HlOp.JumpSignedGreaterOrEqual
				| HlOp.JumpSignedGreater | HlOp.JumpUnsignedGreaterOrEqual:
				body.argC(index);
			case HlOp.JumpNull | HlOp.JumpTrue | HlOp.JumpFalse | HlOp.JumpNotNull | HlOp.Trap:
				body.argB(index);
			case HlOp.Jump:
				body.argA(index);
			default: -1;
		};

	/** Whether instruction `index` in `body` can transfer control to a label. */
	public static function jumpsAt(body:HlBody, index:Int):Bool
		return body.opcode(index) == HlOp.Switch ? body.poolCount(index) > 0 : jumpTargetAt(body, index) >= 0;

	/** Every label `instruction` can transfer to: a jump's or trap's one, each of a switch's. */
	public static function jumpTargets(instruction:HlInstruction):Array<Int>
		return switch instruction {
			case Switch(_, targets): targets;
			default:
				var target = jumpTarget(instruction);
				target < 0 ? [] : [target];
		};

	/** Whether `instruction` can transfer control to a label: `jumpTargets` is not empty, without building it. */
	public static function jumps(instruction:HlInstruction):Bool
		return switch instruction {
			case Switch(_, targets): targets.length > 0;
			default: jumpTarget(instruction) >= 0;
		};

	/** The label a jump or trap names, or -1 for any other instruction (a switch names several: `jumpTargets`). */
	public static function jumpTarget(instruction:HlInstruction):Int
		return switch instruction {
			case JumpSignedLessOrEqual(_, _, target), JumpSignedLess(_, _, target), JumpUnsignedLess(_, _, target),
				JumpNull(_, target), JumpEqual(_, _, target), JumpTrue(_, target), Jump(target), Trap(_, target, _),
				JumpFalse(_, target), JumpNotNull(_, target), JumpNotEqual(_, _, target), JumpNotLess(_, _, target),
				JumpNotGreaterOrEqual(_, _, target), JumpSignedGreaterOrEqual(_, _, target),
				JumpSignedGreater(_, _, target),
				JumpUnsignedGreaterOrEqual(_, _, target): target;
			default: -1;
		};

	function scratch():HlFunctionScratch {
		if (functionScratch == null)
			functionScratch = new HlFunctionScratch();
		return functionScratch;
	}

	function writeFunction(fn:HlFunction):Void {
		var scratch = scratch(), positions = scratch.positions, body = fn.body;
		layoutBodyInto(body, positions, scratch.labelIndices, scratch.loopHeads);
		var count = body.length, local = this.local;
		// A section's function is named by its head, not by its body.
		if (local == null) {
			writeIndex(fn.type);
			writeUnsignedIndex(fn.functionIndex);
		}
		writeUnsignedIndex(fn.registers.length);
		writeUnsignedIndex(positions[count]);
		for (type in fn.registers)
			writeIndex(local == null ? type : local.types[type]);
		for (index in 0...count) {
			if (positions[index + 1] == positions[index])
				continue;
			var opcode = lowerBodyAt(body, index, positions[index], scratch);
			HlOpcodeSchema.validate(opcode, operands);
			writeOpcode(opcode, operands);
		}
		if (hasDebug) {
			writeDebugLocations(fn, positions, scratch.located);
			var packed = fn.packedDebugAssignments;
			writeUnsignedIndex(Math.trunc(packed.length / 3));
			var at = 0;
			while (at < packed.length) {
				var name = packed[at], pos = packed[at + 1], scopeEnd = packed[at + 2];
				writeUnsignedIndex(local == null ? name : local.strings[name]);
				writeIndex(pos < 0 ? 0 : positions[pos] + 1);
				writeIndex(scopeEnd < 0 ? 0 : positions[scopeEnd] + 1);
				at += 3;
			}
		}
	}

	function prepareDebugFiles(code:HlCode):Void {
		sources = code.sources;
		hasDebug = false;
		for (fn in code.functions)
			if (fn.hasDebugLocations()) {
				hasDebug = true;
				break;
			}
		if (!hasDebug)
			return;
		for (fn in code.functions) {
			if (!fn.hasDebugLocations()) {
				internDebugFile("<generated>");
				continue;
			}
			for (anchor in fn.anchors())
				internDebugFile(sources.path(anchor));
		}
	}

	function internDebugFile(path:String):Int {
		var existing = debugFileIndices.get(path);
		if (existing != null)
			return existing;
		var index = debugFiles.length;
		if (index > 0x7FFF)
			throw new InternalError("Too many HashLink debug files");
		debugFiles.push(path);
		debugFileIndices.set(path, index);
		return index;
	}

	/** The location of a function that was given none. */
	static final generatedLocation = HlDebugLocation.inFile("<generated>", 1, 1, 1, 1, -1, -1, 1);

	/** The index in `debugFiles` of the file `anchor` is in. */
	function anchorFile(anchor:Int):Int {
		if (anchor < anchorFiles.length && anchorFiles[anchor] >= 0)
			return anchorFiles[anchor];
		var path = sources.path(anchor), file = debugFileIndices.get(path);
		if (file == null)
			throw new InternalError('Missing HashLink debug file index for "$path"');
		while (anchorFiles.length <= anchor)
			anchorFiles.push(-1);
		anchorFiles[anchor] = file;
		return file;
	}

	/**
	 * The line of each opcode, in runs: a file is given when it changes, and a line as the distance from the last. In a module
	 * section an anchor stands for its file, whose lines count from the anchor's.
	 */
	function writeDebugLocations(fn:HlFunction, positions:Array<Int>, located:Array<HlDebugLocation>):Void {
		located.truncate(0);
		var bodyLen = fn.body.length, locs = fn.hasDebugLocations() ? fn.debugLocations : null;
		for (index in 0...bodyLen)
			if (positions[index + 1] != positions[index])
				located.push(locs == null ? generatedLocation : locs[index]);
		var anchored = local != null, currentFile = -1, currentLine = 0, index = 0;
		while (index < located.length) {
			var location:HlDebugLocation = located[index],
				line = anchored ? location.line : sources.line(location.anchor) + location.line;
			if (line > 0x1FFFFF)
				throw new InternalError('Debug line $line exceeds the HashLink format limit');
			var file = anchorFile(location.anchor);
			if (file != currentFile) {
				if (anchored) {
					output.writeByte(1);
					writeUnsignedIndex(file);
					currentLine = 0;
				} else {
					output.writeByte(((file >> 8) << 1) | 1);
					output.writeByte(file & 0xFF);
				}
				currentFile = file;
			}
			if (line == currentLine) {
				var count = 1;
				while (count < 15 && index + count < located.length) {
					var next = located[index + count];
					if (anchorFile(next.anchor) != file
						|| (anchored ? next.line : sources.line(next.anchor) + next.line) != currentLine)
						break;
					count++;
				}
				output.writeByte((count << 2) | 2);
				index += count;
			} else {
				var delta = line - currentLine;
				if (delta > 0 && delta <= 31)
					output.writeByte((delta << 3) | 4);
				else {
					output.writeByte((line & 0x1F) << 3);
					output.writeByte((line >> 5) & 0xFF);
					output.writeByte((line >> 13) & 0xFF);
				}
				currentLine = line;
				index++;
			}
		}
	}

	/** The operands of the instruction being lowered; reused by every instruction of the writer. */
	final operands:Array<Int> = [];

	inline function put0():Void
		operands.truncate(0);

	inline function put1(a:Int):Void {
		operands.truncate(0);
		operands.push(a);
	}

	inline function put2(a:Int, b:Int):Void {
		operands.truncate(0);
		operands.push(a);
		operands.push(b);
	}

	inline function put3(a:Int, b:Int, c:Int):Void {
		put2(a, b);
		operands.push(c);
	}

	inline function put4(a:Int, b:Int, c:Int, d:Int):Void {
		put3(a, b, c);
		operands.push(d);
	}

	inline function put5(a:Int, b:Int, c:Int, d:Int, e:Int):Void {
		put4(a, b, c, d);
		operands.push(e);
	}

	inline function put6(a:Int, b:Int, c:Int, d:Int, e:Int, f:Int):Void {
		put5(a, b, c, d, e);
		operands.push(f);
	}

	/** `destination, target, arguments.length, ...arguments` */
	function putCallPool(destination:Int, target:Int, body:HlBody, start:Int, count:Int):Void {
		put3(destination, target, count);
		for (offset in 0...count)
			operands.push(body.pool[start + offset]);
	}

	/** A structure field access's operands: its two registers, then from the pool the function, the record type, the field and
	 * the name's global. */
	function putStructure(first:Int, second:Int, body:HlBody, start:Int):Void {
		var local = this.local,
			accessor = body.pool[start],
			record = body.pool[start + 1],
			name = body.pool[start + 3];
		put4(first, second, local == null ? accessor : local.functions[accessor],
			local == null ? record : local.types[record]);
		operands.push(body.pool[start + 2]);
		operands.push(local == null ? name : local.globals[name]);
	}

	/** Lowers the instruction at `index` in `body` into `opcode` and the operands left in `operands`; nothing is allocated per instruction. */
	function lowerBodyAt(body:HlBody, index:Int, position:Int, scratch:HlFunctionScratch):HlOpcode {
		var local = this.local,
			op = body.opcode(index),
			f0 = body.argA(index),
			f1 = body.argB(index),
			f2 = body.argC(index),
			f3 = body.argD(index);
		return switch op {
			case HlOp.Move:
				put2(f0, f1);
				HlOpcode.Mov;
			case HlOp.LoadInt:
				put2(f0, local == null ? f1 : local.ints[f1]);
				HlOpcode.Int;
			case HlOp.LoadFloat:
				put2(f0, local == null ? f1 : local.floats[f1]);
				HlOpcode.Float;
			case HlOp.LoadString:
				put2(f0, local == null ? f1 : local.strings[f1]);
				HlOpcode.String;
			case HlOp.LoadBool:
				put2(f0, f1);
				HlOpcode.Bool;
			case HlOp.LoadNull:
				put1(f0);
				HlOpcode.Null;
			case HlOp.LoadType:
				put2(f0, local == null ? f1 : local.types[f1]);
				HlOpcode.Type;
			case HlOp.ToDyn:
				put2(f0, f1);
				HlOpcode.ToDyn;
			case HlOp.GetType:
				put2(f0, f1);
				HlOpcode.GetType;
			case HlOp.GetTID:
				put2(f0, f1);
				HlOpcode.GetTID;
			case HlOp.ToSFloat:
				put2(f0, f1);
				HlOpcode.ToSFloat;
			case HlOp.ToInt:
				put2(f0, f1);
				HlOpcode.ToInt;
			case HlOp.UnsafeCast:
				put2(f0, f1);
				HlOpcode.UnsafeCast;
			case HlOp.Ref:
				put2(f0, f1);
				HlOpcode.Ref;
			case HlOp.StackArea:
				put2(f0, f1);
				HlOpcode.StackArea;
			case HlOp.Unref:
				put2(f0, f1);
				HlOpcode.Unref;
			case HlOp.Setref:
				put2(f0, f1);
				HlOpcode.Setref;
			case HlOp.RefOffset:
				put3(f0, f1, f2);
				HlOpcode.RefOffset;
			case HlOp.SafeCast:
				put2(f0, f1);
				HlOpcode.SafeCast;
			case HlOp.GlobalGet:
				put2(f0, local == null ? f1 : local.globals[f1]);
				HlOpcode.GetGlobal;
			case HlOp.GlobalSet:
				put2(local == null ? f0 : local.globals[f0], f1);
				HlOpcode.SetGlobal;
			case HlOp.Add:
				put3(f0, f1, f2);
				HlOpcode.Add;
			case HlOp.Sub:
				put3(f0, f1, f2);
				HlOpcode.Sub;
			case HlOp.Mul:
				put3(f0, f1, f2);
				HlOpcode.Mul;
			case HlOp.Div:
				put3(f0, f1, f2);
				HlOpcode.SDiv;
			case HlOp.Mod:
				put3(f0, f1, f2);
				HlOpcode.SMod;
			case HlOp.BitAnd:
				put3(f0, f1, f2);
				HlOpcode.And;
			case HlOp.BitXor:
				put3(f0, f1, f2);
				HlOpcode.Xor;
			case HlOp.BitOr:
				put3(f0, f1, f2);
				HlOpcode.Or;
			case HlOp.Neg:
				put2(f0, f1);
				HlOpcode.Neg;
			case HlOp.Not:
				put2(f0, f1);
				HlOpcode.Not;
			case HlOp.Incr:
				put1(f0);
				HlOpcode.Incr;
			case HlOp.Decr:
				put1(f0);
				HlOpcode.Decr;
			case HlOp.ShiftLeft:
				put3(f0, f1, f2);
				HlOpcode.Shl;
			case HlOp.ShiftRight:
				put3(f0, f1, f2);
				HlOpcode.SShr;
			case HlOp.UnsignedShiftRight:
				put3(f0, f1, f2);
				HlOpcode.UShr;
			case HlOp.UnsignedDiv:
				put3(f0, f1, f2);
				HlOpcode.UDiv;
			case HlOp.UnsignedMod:
				put3(f0, f1, f2);
				HlOpcode.UMod;
			case HlOp.ToUFloat:
				put2(f0, f1);
				HlOpcode.ToUFloat;
			case HlOp.Call0:
				put2(f0, local == null ? f1 : local.functions[f1]);
				HlOpcode.Call0;
			case HlOp.Call1:
				put3(f0, local == null ? f1 : local.functions[f1], f2);
				HlOpcode.Call1;
			case HlOp.Call2:
				put4(f0, local == null ? f1 : local.functions[f1], f2, f3);
				HlOpcode.Call2;
			case HlOp.CallN:
				var target = local == null ? f1 : local.functions[f1];
				if (f3 == 3) {
					put5(f0, target, body.pool[f2], body.pool[f2 + 1], body.pool[f2 + 2]);
					HlOpcode.Call3;
				} else if (f3 == 4) {
					put6(f0, target, body.pool[f2], body.pool[f2 + 1], body.pool[f2 + 2], body.pool[f2 + 3]);
					HlOpcode.Call4;
				} else {
					putCallPool(f0, target, body, f2, f3);
					HlOpcode.CallN;
				}
			case HlOp.StaticClosure:
				put2(f0, local == null ? f1 : local.functions[f1]);
				HlOpcode.StaticClosure;
			case HlOp.InstanceClosure:
				put3(f0, local == null ? f1 : local.functions[f1], f2);
				HlOpcode.InstanceClosure;
			case HlOp.NullCheck:
				put1(f0);
				HlOpcode.NullCheck;
			case HlOp.CallClosure:
				putCallPool(f0, f1, body, f2, f3);
				HlOpcode.CallClosure;
			case HlOp.CallMethod:
				putCallPool(f0, f1, body, f2, f3);
				HlOpcode.CallMethod;
			case HlOp.New:
				// ONew has no encoded type operand. HashLink derives the allocation type from the destination register's type.
				put1(f0);
				HlOpcode.New;
			case HlOp.FieldGet:
				if (f1 == 0) {
					put2(f0, f2);
					HlOpcode.GetThis;
				} else {
					put3(f0, f1, f2);
					HlOpcode.Field;
				}
			case HlOp.DynGet:
				put3(f0, f1, local == null ? f2 : local.strings[f2]);
				HlOpcode.DynGet;
			case HlOp.FieldSet:
				if (f0 == 0) {
					put2(f1, f2);
					HlOpcode.SetThis;
				} else {
					put3(f0, f1, f2);
					HlOpcode.SetField;
				}
			case HlOp.ArrayGet:
				put3(f0, f1, f2);
				HlOpcode.GetArray;
			case HlOp.ArraySet:
				put3(f0, f1, f2);
				HlOpcode.SetArray;
			case HlOp.ArrayGetUnchecked:
				put3(f0, f1, f2);
				HlOpcode.GetArrayUnchecked;
			case HlOp.ArraySetUnchecked:
				put3(f0, f1, f2);
				HlOpcode.SetArrayUnchecked;
			case HlOp.Select:
				put4(f0, f1, f2, f3);
				HlOpcode.Select;
			case HlOp.FloatUnary:
				put3(f0, f1, f2);
				HlOpcode.FloatUnary;
			case HlOp.SpanGet:
				put4(f0, f1, f2, f3);
				HlOpcode.SpanGet;
			case HlOp.BitCast:
				put2(f0, f1);
				HlOpcode.BitCast;
			case HlOp.AllocArray:
				put3(f0, local == null ? f1 : local.types[f1], f2);
				HlOpcode.AllocArray;
			case HlOp.GetI8:
				put3(f0, f1, f2);
				HlOpcode.GetI8;
			case HlOp.GetI16:
				put3(f0, f1, f2);
				HlOpcode.GetI16;
			case HlOp.GetMem:
				put3(f0, f1, f2);
				HlOpcode.GetMem;
			case HlOp.SetI8:
				put3(f0, f1, f2);
				HlOpcode.SetI8;
			case HlOp.SetI16:
				put3(f0, f1, f2);
				HlOpcode.SetI16;
			case HlOp.SetMem:
				put3(f0, f1, f2);
				HlOpcode.SetMem;
			case HlOp.ArraySize:
				put2(f0, f1);
				HlOpcode.ArraySize;
			case HlOp.RefData:
				put2(f0, f1);
				HlOpcode.RefData;
			case HlOp.MakeEnum:
				putCallPool(f0, f1, body, f2, f3);
				HlOpcode.MakeEnum;
			case HlOp.EnumIndex:
				put2(f0, f1);
				HlOpcode.EnumIndex;
			case HlOp.EnumField:
				put4(f0, f1, f2, f3);
				HlOpcode.EnumField;
			case HlOp.JumpSignedLessOrEqual:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JSLte;
			case HlOp.JumpSignedLess:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JSLt;
			case HlOp.JumpUnsignedLess:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JULt;
			case HlOp.JumpNull:
				put2(f0, scratch.labelPosition(f1) - (position + 1));
				HlOpcode.JNull;
			case HlOp.JumpEqual:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JEq;
			case HlOp.JumpTrue:
				put2(f0, scratch.labelPosition(f1) - (position + 1));
				HlOpcode.JTrue;
			case HlOp.JumpFalse:
				put2(f0, scratch.labelPosition(f1) - (position + 1));
				HlOpcode.JFalse;
			case HlOp.JumpNotNull:
				put2(f0, scratch.labelPosition(f1) - (position + 1));
				HlOpcode.JNotNull;
			case HlOp.JumpNotEqual:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JNotEq;
			case HlOp.JumpNotLess:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JNotLt;
			case HlOp.JumpNotGreaterOrEqual:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JNotGte;
			case HlOp.JumpSignedGreaterOrEqual:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JSGte;
			case HlOp.JumpUnsignedGreaterOrEqual:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JUGte;
			case HlOp.JumpSignedGreater:
				put3(f0, f1, scratch.labelPosition(f2) - (position + 1));
				HlOpcode.JSGt;
			case HlOp.Switch:
				operands.truncate(0);
				operands.push(f0);
				operands.push(f3);
				for (offset in 0...f3)
					operands.push(scratch.labelPosition(body.pool[f2 + offset]) - (position + 1));
				operands.push(0);
				HlOpcode.Switch;
			case HlOp.Jump:
				put1(scratch.labelPosition(f0) - (position + 1));
				HlOpcode.JAlways;
			case HlOp.Trap:
				put2(f0, scratch.labelPosition(f1) - (position + 1));
				f2 != 0 ? HlOpcode.CleanupTrap : HlOpcode.Trap;
			case HlOp.EndTrap:
				put1(f0);
				f1 != 0 ? HlOpcode.EndCleanupTrap : HlOpcode.EndTrap;
			case HlOp.Label:
				put0();
				HlOpcode.Label;
			case HlOp.StructGet:
				putStructure(f0, f1, body, f2);
				HlOpcode.StructGet;
			case HlOp.StructSet:
				putStructure(f0, f1, body, f2);
				HlOpcode.StructSet;
			case HlOp.Return:
				put1(f0);
				HlOpcode.Ret;
			case HlOp.Throw:
				put1(f0);
				HlOpcode.Throw;
			case HlOp.Rethrow:
				put1(f0);
				HlOpcode.Rethrow;
			default:
				throw new InternalError('Unknown HlOp $op');
		};
	}

	function writeOpcode(opcode:HlOpcode, operands:Array<Int>):Void {
		output.writeByte(opcode);
		// A variable-arity opcode's third operand is its count, which HashLink reads as one byte, not as an index.
		var variable = HlOpcodeSchema.arity(opcode) == HlOpcodeSchema.VARIABLE_ARITY;
		for (position in 0...operands.length) {
			var operand = operands[position];
			if (variable && position == 2) {
				if (operand < 0 || operand > HlOpcodeSchema.MAX_VARIABLE_OPERANDS)
					throw new InternalError('A HashLink call or enum takes at most ${HlOpcodeSchema.MAX_VARIABLE_OPERANDS} operands, not $operand');
				output.writeByte(operand);
			} else
				writeIndex(operand);
		}
	}

	function writeUnsignedIndex(value:Int):Void {
		if (value < 0)
			throw new InternalError('Expected unsigned index, got $value');
		writeIndex(value);
	}

	/** Inverse of HashLink's signed variable-width hl_read_index. */
	function writeIndex(value:Int):Void {
		if (value <= -0x20000000 || value >= 0x20000000)
			throw new InternalError('HL index is out of range: $value');
		var negative = value < 0;
		var magnitude = negative ? -value : value;
		if (magnitude < 0x80 && !negative) {
			output.writeByte(magnitude);
		} else if (magnitude < 0x2000) {
			output.writeByte(0x80 | (negative ? 0x20 : 0) | (magnitude >> 8));
			output.writeByte(magnitude & 0xFF);
		} else {
			output.writeByte(0xC0 | (negative ? 0x20 : 0) | (magnitude >> 24));
			output.writeByte((magnitude >> 16) & 0xFF);
			output.writeByte((magnitude >> 8) & 0xFF);
			output.writeByte(magnitude & 0xFF);
		}
	}
}

/** The working arrays of the function being written (see `HlWriter.layout`), reused by every function of a module. */
private class HlFunctionScratch {
	public final positions:Array<Int> = [];
	public final labelIndices:Array<Int> = [];
	public final loopHeads:Array<Bool> = [];
	public final located:Array<HlDebugLocation> = [];
	public final inlineFrames = new HlInlineFrames();
	public final inlineNameList:Array<String> = [];
	public final inlineNameIndices:Map<Int, Int> = [];

	public function new() {}

	/** The written position of the label `target` in the function laid out last. */
	public function labelPosition(target:Int):Int {
		var index = target >= 0 && target < labelIndices.length ? labelIndices[target] : -1;
		if (index < 0)
			throw new InternalError('Unknown HashLink jump label $target');
		return positions[index];
	}
}

/**
 * By index in a dense module's tables, the index in one module section's tables of each entry the section names
 * (`HlSectionWriter`); an entry the section does not name is unset.
 */
class HlSectionIndices {
	public final ints:Array<Int> = [];
	public final floats:Array<Int> = [];
	public final strings:Array<Int> = [];
	public final types:Array<Int> = [];
	public final globals:Array<Int> = [];
	public final functions:Array<Int> = [];

	public function new() {}
}
