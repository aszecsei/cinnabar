// Package asset_format defines what tools/cook writes and the asset runtime reads: GUIDs, .meta files and blob
// layouts. It imports nothing from core, so the cooker can use it. See docs/content/README.md.
package asset_format

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:strings"

import "cinnabar:core/layout"

// Guid identifies a source asset. Content refers to other content only by GUID.
Guid :: distinct [16]u8

// guid_parse reads the 32 hex digits that guid_format writes.
guid_parse :: proc "contextless" (text: string) -> (guid: Guid, ok: bool) {
	if len(text) != 2 * len(Guid) {
		return
	}
	for i in 0 ..< len(Guid) {
		high, high_ok := hex_digit(text[2 * i])
		low, low_ok := hex_digit(text[2 * i + 1])
		if !high_ok || !low_ok {
			return
		}
		guid[i] = high << 4 | low
	}
	return guid, true
}

// guid_format writes 32 lowercase hex digits into buffer.
guid_format :: proc "contextless" (guid: Guid, buffer: ^[2 * len(Guid)]u8) -> string {
	digits := "0123456789abcdef"
	for b, i in guid {
		buffer[2 * i] = digits[b >> 4]
		buffer[2 * i + 1] = digits[b & 0xf]
	}
	return string(buffer[:])
}

@(private)
hex_digit :: proc "contextless" (c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	case 'A' ..= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

META_EXTENSION :: ".meta"
// The comment that a new .meta file starts with.
META_HEADER :: "# cinnabar asset metadata. Keep this file next to its asset (see docs/content/identity-and-cooking.md#identity)."

// guid_new is a new random GUID, as an asset without a .meta file gets.
guid_new :: proc() -> (guid: Guid) {
	crypto.rand_bytes(guid[:])
	return
}

// meta_text is the text of a .meta file with a GUID, import settings and sub-assets. It keeps the comments of an old
// .meta file, or starts with META_HEADER. With no sub-assets given, it keeps the old file's. The cooker and the tools
// that make projects write .meta files with it.
meta_text :: proc(
	guid: Guid,
	old_text: string,
	settings: []Meta_Setting,
	subassets: Maybe([]Meta_Subasset) = nil,
	allocator := context.allocator,
) -> string {
	b := strings.builder_make(allocator)
	rest := old_text
	for line in strings.split_lines_iterator(&rest) {
		if trimmed := strings.trim_space(line); strings.has_prefix(trimmed, "#") {
			fmt.sbprintln(&b, trimmed)
		}
	}
	if strings.builder_len(b) == 0 {
		fmt.sbprintln(&b, META_HEADER)
	}
	buffer: [32]u8
	fmt.sbprintfln(&b, "guid = %s", guid_format(guid, &buffer))
	sections := make([dynamic]string, context.temp_allocator)
	for s in settings {
		section, key := meta_section(s.key)
		if section == "" {
			fmt.sbprintfln(&b, "%s = %s", key, s.value)
			continue
		}
		known := false
		for other in sections {
			known ||= other == section
		}
		if !known {
			append(&sections, section)
		}
	}
	lines, given := subassets.?
	if !given {
		old, _ := meta_parse(old_text, context.temp_allocator)
		lines = old.subassets
	}
	for s in lines {
		fmt.sbprintfln(&b, "%s.%s = %s", s.kind, s.name, guid_format(s.guid, &buffer))
	}
	for section in sections {
		fmt.sbprintfln(&b, "\n[%s]", section)
		for s in settings {
			if in_section, key := meta_section(s.key); in_section == section {
				fmt.sbprintfln(&b, "%s = %s", key, s.value)
			}
		}
	}
	return strings.to_string(b)
}

// meta_section splits a setting's key into its section and its key in that section. A key in a `[section]` of a .meta
// file is `section.key` in its Meta_Setting. A key outside every section has no section.
meta_section :: proc(key: string) -> (section, name: string) {
	if dot := strings.index_byte(key, '.'); dot >= 0 {
		return key[:dot], key[dot + 1:]
	}
	return "", key
}

// After a cook writes blobs into a configuration's cache directory, it writes a counter to this file in it. The
// runtime checks the blobs it has loaded only when the file changes (see docs/content/blobs-and-loading.md#loading).
GENERATION_FILE :: ".generation"

// Meta is a parsed .meta file: lines of `key = value`, with `#` comments. Every .meta has a guid. A key with a dot,
// `<kind>.<name>`, gives the GUID of a sub-asset that the file makes (see docs/content/identity-and-cooking.md#identity). The other
// keys are the asset's import settings. A `[section]` line starts a group of settings, which lasts to the next section or
// the end of the file, and a setting in it has the key `section.key`. The guid and the sub-assets come before every
// section.
Meta :: struct {
	guid:      Guid,
	settings:  []Meta_Setting,
	subassets: []Meta_Subasset,
}

Meta_Setting :: struct {
	key, value: string,
}

// Meta_Subasset is a sub-asset's line: its kind's name, such as "mesh", its name and its GUID.
Meta_Subasset :: struct {
	kind, name: string,
	guid:       Guid,
}

// The names of the other kinds of sub-asset in .meta files, which a USD stage makes besides meshes (see
// docs/content/kinds/stages.md#sub-assets).
TEXTURE_KIND :: "texture"
MATERIAL_INSTANCE_KIND :: "material_instance"
PREFAB_KIND :: "prefab"

// SUBASSET_KIND_NAMES is the name that each kind of sub-asset has in .meta files, such as "mesh". A kind that is never
// a sub-asset has none. subasset_kind_name and subasset_kind_of both read it, so the two directions cannot disagree.
@(rodata)
SUBASSET_KIND_NAMES := #partial [Asset_Kind]string {
	.Mesh              = MESH_KIND,
	.Texture           = TEXTURE_KIND,
	.Material_Instance = MATERIAL_INSTANCE_KIND,
	.Prefab            = PREFAB_KIND,
	.Instance_Set      = INSTANCE_SET_KIND,
	.Skin              = SKIN_KIND,
	.Animation         = ANIMATION_KIND,
	.Nav_Mesh          = NAV_MESH_KIND,
	.Scene             = SUBLEVEL_KIND,
}

// subasset_kind_name is the name that a kind of sub-asset has in .meta files, or "" for a kind that is never one.
subasset_kind_name :: proc(kind: Asset_Kind) -> string {
	return SUBASSET_KIND_NAMES[kind]
}

// subasset_kind_of is the kind of asset that a sub-asset line's kind names, or .None.
subasset_kind_of :: proc(name: string) -> Asset_Kind {
	if name == "" {
		return .None
	}
	for kind_name, kind in SUBASSET_KIND_NAMES {
		if kind_name == name {
			return kind
		}
	}
	return .None
}

// meta_subasset is the GUID of a sub-asset of a kind and a name.
meta_subasset :: proc(meta: Meta, kind, name: string) -> (guid: Guid, ok: bool) {
	for s in meta.subassets {
		if s.kind == kind && s.name == name {
			return s.guid, true
		}
	}
	return
}

// meta_parse parses a .meta file. The settings and sub-assets point into text, but for the keys of settings in a
// section, which are in allocator. It fails on a malformed line, a sub-asset without a GUID, a missing guid, a section
// whose name is not an identifier, or a key in a section that is not one.
meta_parse :: proc(text: string, allocator := context.allocator) -> (meta: Meta, ok: bool) {
	settings := make([dynamic]Meta_Setting, allocator)
	subassets := make([dynamic]Meta_Subasset, allocator)
	defer if !ok {
		delete(settings)
		delete(subassets)
	}
	has_guid := false
	section := ""
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		trimmed := strings.trim_space(line)
		if trimmed == "" || trimmed[0] == '#' {
			continue
		}
		if trimmed[0] == '[' {
			if !strings.has_suffix(trimmed, "]") {
				return
			}
			section = strings.trim_space(trimmed[1:len(trimmed) - 1])
			if !meta_identifier(section) {
				return
			}
			continue
		}
		equals := strings.index_byte(trimmed, '=')
		if equals < 0 {
			return
		}
		key := strings.trim_space(trimmed[:equals])
		value := strings.trim_space(trimmed[equals + 1:])
		if section != "" {
			if !meta_identifier(key) {
				return
			}
			append(
				&settings,
				Meta_Setting{strings.concatenate({section, ".", key}, allocator), value},
			)
		} else if key == "guid" {
			meta.guid, has_guid = guid_parse(value)
			if !has_guid {
				return
			}
		} else if dot := strings.index_byte(key, '.'); dot > 0 {
			guid, guid_ok := guid_parse(value)
			if !guid_ok {
				return
			}
			append(&subassets, Meta_Subasset{key[:dot], key[dot + 1:], guid})
		} else {
			append(&settings, Meta_Setting{key, value})
		}
	}
	if !has_guid {
		return
	}
	meta.settings = settings[:]
	meta.subassets = subassets[:]
	return meta, true
}

// meta_identifier is whether a section's name, or a key in a section, is letters, digits and underscores. So a guid or a
// sub-asset line in a section fails to parse, as `guid` is not a GUID line there and a dotted key is not an identifier.
@(private = "file")
meta_identifier :: proc(name: string) -> bool {
	if name == "" {
		return false
	}
	for c in name {
		if !(c == '_' ||
			   (c >= 'a' && c <= 'z') ||
			   (c >= 'A' && c <= 'Z') ||
			   (c >= '0' && c <= '9')) {
			return false
		}
	}
	return name != "guid"
}

meta_value :: proc(meta: Meta, key: string) -> (value: string, ok: bool) {
	for s in meta.settings {
		if s.key == key {
			return s.value, true
		}
	}
	return
}

// meta_guid is the GUID in a .meta file's text.
meta_guid :: proc(text: string) -> (Guid, bool) {
	meta, ok := meta_parse(text, context.temp_allocator)
	return meta.guid, ok
}

// script_mutable_globals lists the engine globals whose fields change while scripts run, such as Time.delta. In a
// sandbox, luau_load resolves a chain like Time.delta once and keeps the value, so every call of luau.compile passes
// these as mutableGlobals, which turns that off for them. The list ends with nil, as the compiler expects. Keep it in
// a local while the compiler runs.
script_mutable_globals :: proc "contextless" () -> [3]cstring {
	return {"Time", "Input", nil}
}

// "CNB1" in a little-endian u32.
BLOB_MAGIC :: 0x31424e43
// The runtime loads blobs at this alignment, so every structure in a blob is aligned to it at most.
BLOB_ALIGN :: 16

Asset_Kind :: enum u32 {
	None,
	Script,
	Scene,
	Shader,
	Texture,
	// A glTF file, which has no blob: its meshes are Mesh sub-assets.
	Model,
	Mesh,
	// A lighting model's declaration, which materials compile with. It has no blob.
	Shading_Model,
	Material,
	Material_Instance,
	// A graph that materials call as a node, which they compile in. It has no blob.
	Material_Function,
	// A scene with one root that scenes instantiate. Its blob is a flat Scene blob.
	Prefab,
	// Emitters of particles, which a Particle_System places.
	Effect,
	// A USD stage, which has no blob: its meshes, textures, material instances, instance sets and prefab are sub-assets.
	Stage,
	// The poses of a USD point instancer's points, which an Instanced_Mesh_Renderer draws a mesh at.
	Instance_Set,
	// A glTF skin's joints, which pose a skinned mesh.
	Skin,
	// A glTF animation's keys for the joints of a skin.
	Animation,
	// Parameters, clips with their events, and a state machine of clips and blends, which an Animator plays.
	Animation_Graph,
	// A sound as PCM, which an Audio_Source or a script plays.
	Audio,
	// A font's metrics, glyphs and outlines' file, which UI text is shaped and drawn with. Its atlas of distance fields is
	// a Texture sub-asset.
	Font,
	// A tree of boxes, text and images with named styles, which a Ui_Document puts on the screen.
	Ui,
	// The frames of a texture and the animations that play them, which a Sprite_Renderer draws. The atlas of a sheet that
	// the cooker packs is a Texture sub-asset.
	Sprite_Sheet,
	// The polygons that agents of one type walk on inside a Nav_Mesh_Volume, which the cooker bakes from a scene's
	// static colliders. It is a sub-asset of the scene.
	Nav_Mesh,
	// The typed keys that an agent's decision reads and its actions write, each at a slot in the agent's values.
	Blackboard,
	// The conditions, actions and blackboard writes of an agent's decision, and the part that its technique reads.
	Decision,
	// The tags that an agent's Perceiver notices, and the rows that fill its blackboard's keys from what it perceives.
	Perception,
	// The scenes of a streamed world: each one's bounds and load and unload distances, or that it is always loaded.
	World,
	// The bindings and tracks of a cinematic on one time axis, which a cutscene player plays.
	Cutscene,
	// A sequence of frames of density in sparse bricks, and how it plays and looks, which a Fume_Renderer places.
	Fume,
}

// Slice is a range of a blob, in bytes from the blob's start.
Slice :: struct {
	offset, size: u32,
}

// Blob_Header starts every blob. layout is the layout hash of the kind's structures, so a blob from a cooker with
// other structures is rejected. key is the cache key that the blob was cooked with.
Blob_Header :: struct {
	magic:  u32,
	kind:   Asset_Kind,
	layout: u64,
	key:    u64,
	guid:   Guid,
}

Script_Flag :: enum u32 {
	// Compile to machine code at load.
	Native,
	// The module returns a behaviour class, and fields holds its schema.
	Behaviour,
	// The module returns an action class: class_name is the action's name, and fields holds its parameters.
	Action,
	// The behaviour class runs in the editor's Edit mode too (see docs/scripting/behaviours.md#edit-mode).
	Edit_Mode,
}

Script_Flags :: bit_set[Script_Flag;u32]

// Script_Blob is the start of a script blob (see docs/content/blobs-and-loading.md#blob-format).
Script_Blob :: struct {
	header:      Blob_Header,
	flags:       Script_Flags,
	bytecode:    Slice,
	// Script_Require records, sorted by path.
	requires:    Slice,
	// The path relative to the content root, prefixed with the root's name, such as "game/scripts/hello.luau".
	source_path: Slice,
	// For a behaviour: the class name, and its Script_Field records, sorted by name. For an action: its name, and its
	// parameters as Script_Field records, sorted by name.
	class_name:  Slice,
	fields:      Slice,
	// For a behaviour, the Add Component picker's folder that it names, or "" for none.
	category:    Slice,
}

Script_Field_Kind :: enum u32 {
	Number,
	Boolean,
	String,
	Vector,
	Entity,
	// An asset reference. text holds the kind of asset that it takes, as the cook link names kinds in lowercase, such
	// as "prefab", or "" for any.
	Asset,
	// A World_Position, only an action's parameter, which has no default.
	Position,
}

// Script_Field is a field of a behaviour, from Behaviour.define. number holds the default of a Number, and 1 or 0
// for a Boolean. text holds a String's default, and an Asset's kind of asset.
Script_Field :: struct {
	name:   Slice,
	kind:   Script_Field_Kind,
	number: f64,
	vector: [3]f32,
	text:   Slice,
}

// Script_Require maps a require string to the module it resolves to.
Script_Require :: struct {
	path:   Slice,
	target: Guid,
}

script_layout :: proc() -> u64 {
	return(
		layout.hash(Script_Blob) ~
		layout.hash(Script_Require) * 31 ~
		layout.hash(Script_Field) * 961 \
	)
}

blob_bytes :: proc "contextless" (data: []byte, s: Slice) -> []byte {
	return data[s.offset:][:s.size]
}

blob_string :: proc "contextless" (data: []byte, s: Slice) -> string {
	return string(blob_bytes(data, s))
}

blob_header :: proc "contextless" (data: []byte) -> (^Blob_Header, bool) {
	if len(data) < size_of(Blob_Header) || uintptr(raw_data(data)) % align_of(Script_Blob) != 0 {
		return nil, false
	}
	header := (^Blob_Header)(raw_data(data))
	return header, header.magic == BLOB_MAGIC
}

// blob_open checks the start of a blob of a kind: its header, its kind, its layout hash and that it holds a B. Each
// <kind>_view starts with it, then checks its slices with slice_fits and its records with its own rules.
blob_open :: proc "contextless" (
	data: []byte,
	kind: Asset_Kind,
	layout: u64,
	$B: typeid,
) -> (
	blob: ^B,
	ok: bool,
) {
	header := blob_header(data) or_return
	if header.kind != kind || header.layout != layout || len(data) < size_of(B) {
		return nil, false
	}
	return (^B)(raw_data(data)), true
}

// slice_fits is whether a slice is inside a blob, its size a whole number of size-byte records, and its offset a
// multiple of align. The alignment is its own argument because some slices of records are packed tighter than their
// type's alignment, such as the GUIDs of a cutscene.
slice_fits :: proc "contextless" (data: []byte, s: Slice, size, align: int) -> bool {
	return(
		u64(s.offset) + u64(s.size) <= u64(len(data)) &&
		int(s.size) % size == 0 &&
		int(s.offset) % align == 0 \
	)
}

// blob_records is a slice of a blob as records of T. The blob's view has checked the slice with slice_fits.
blob_records :: proc "contextless" (data: []byte, s: Slice, $T: typeid) -> []T {
	bytes := blob_bytes(data, s)
	return ([^]T)(raw_data(bytes))[:len(bytes) / size_of(T)]
}

// script_view checks a script blob: its header, its layout and that every slice is inside it.
script_view :: proc(data: []byte) -> (blob: ^Script_Blob, ok: bool) {
	blob = blob_open(data, .Script, script_layout(), Script_Blob) or_return
	if !slice_fits(data, blob.bytecode, 1, 1) ||
	   !slice_fits(data, blob.requires, size_of(Script_Require), align_of(Script_Require)) ||
	   !slice_fits(data, blob.source_path, 1, 1) ||
	   !slice_fits(data, blob.class_name, 1, 1) ||
	   !slice_fits(data, blob.fields, size_of(Script_Field), align_of(Script_Field)) ||
	   !slice_fits(data, blob.category, 1, 1) {
		return nil, false
	}
	for r in script_requires(data, blob) {
		if !slice_fits(data, r.path, 1, 1) {
			return nil, false
		}
	}
	for f in script_fields(data, blob) {
		if !slice_fits(data, f.name, 1, 1) || !slice_fits(data, f.text, 1, 1) {
			return nil, false
		}
	}
	return blob, true
}

script_fields :: proc "contextless" (data: []byte, blob: ^Script_Blob) -> []Script_Field {
	return blob_records(data, blob.fields, Script_Field)
}

script_requires :: proc "contextless" (data: []byte, blob: ^Script_Blob) -> []Script_Require {
	return blob_records(data, blob.requires, Script_Require)
}

// script_find_require is the module that a require string resolves to.
script_find_require :: proc(
	data: []byte,
	blob: ^Script_Blob,
	path: string,
) -> (
	target: Guid,
	ok: bool,
) {
	requires := script_requires(data, blob)
	low, high := 0, len(requires)
	for low < high {
		mid := (low + high) / 2
		switch name := blob_string(data, requires[mid].path); {
		case name == path:
			return requires[mid].target, true
		case name < path:
			low = mid + 1
		case:
			high = mid
		}
	}
	return
}

Require_Entry :: struct {
	path:   string,
	target: Guid,
}

Field_Entry :: struct {
	name:   string,
	kind:   Script_Field_Kind,
	number: f64,
	vector: [3]f32,
	text:   string,
}

Script_Contents :: struct {
	guid:        Guid,
	key:         u64,
	flags:       Script_Flags,
	bytecode:    []byte,
	// Sorted by path.
	requires:    []Require_Entry,
	source_path: string,
	class_name:  string,
	// Sorted by name.
	fields:      []Field_Entry,
	category:    string,
}

// script_write builds a script blob.
script_write :: proc(contents: Script_Contents, allocator := context.allocator) -> []byte {
	buffer := make([dynamic]byte, size_of(Script_Blob), allocator)
	requires := reserve_bytes(
		&buffer,
		len(contents.requires) * size_of(Script_Require),
		align_of(Script_Require),
	)
	fields := reserve_bytes(
		&buffer,
		len(contents.fields) * size_of(Script_Field),
		align_of(Script_Field),
	)
	bytecode := append_bytes(&buffer, contents.bytecode)
	source_path := append_bytes(&buffer, transmute([]byte)contents.source_path)
	class_name := append_bytes(&buffer, transmute([]byte)contents.class_name)
	category := append_bytes(&buffer, transmute([]byte)contents.category)
	for f, i in contents.fields {
		record := Script_Field {
			name   = append_bytes(&buffer, transmute([]byte)f.name),
			kind   = f.kind,
			number = f.number,
			vector = f.vector,
			text   = append_bytes(&buffer, transmute([]byte)f.text),
		}
		mem.copy(&buffer[fields.offset + u32(i * size_of(Script_Field))], &record, size_of(record))
	}
	for r, i in contents.requires {
		path := append_bytes(&buffer, transmute([]byte)r.path)
		record := Script_Require{path, r.target}
		mem.copy(
			&buffer[requires.offset + u32(i * size_of(Script_Require))],
			&record,
			size_of(record),
		)
	}
	blob := Script_Blob {
		header = {
			magic = BLOB_MAGIC,
			kind = .Script,
			layout = script_layout(),
			key = contents.key,
			guid = contents.guid,
		},
		flags = contents.flags,
		bytecode = bytecode,
		requires = requires,
		source_path = source_path,
		class_name = class_name,
		fields = fields,
		category = category,
	}
	mem.copy(raw_data(buffer), &blob, size_of(blob))
	return buffer[:]
}

@(private)
reserve_bytes :: proc(buffer: ^[dynamic]byte, size, align: int) -> Slice {
	offset := mem.align_forward_int(len(buffer), align)
	resize(buffer, offset + size)
	return {u32(offset), u32(size)}
}

// reserve_records reserves room for count records of T, aligned for T.
@(private)
reserve_records :: proc(buffer: ^[dynamic]byte, $T: typeid, count: int) -> Slice {
	return reserve_bytes(buffer, count * size_of(T), align_of(T))
}

// put_record copies a record into the index-th place of a slice that reserve_records made.
@(private)
put_record :: proc(buffer: ^[dynamic]byte, s: Slice, index: int, record: ^$T) {
	mem.copy(&buffer[int(s.offset) + index * size_of(T)], record, size_of(T))
}

@(private)
append_bytes :: proc(buffer: ^[dynamic]byte, data: []byte) -> Slice {
	s := reserve_bytes(buffer, len(data), 1)
	copy(buffer[s.offset:], data)
	return s
}
