class_name MobRig
extends Resource
## A baked character: bone animation texture, clip table and skin-ready meshes.
##
## Made by [MobBaker]. One rig serves every mesh part and every crowd that
## uses the same skeleton, because the texture is bones x frames and does not
## depend on vertex count.
##
## Texture layout: each bone slot takes [member texels_per_slot] texels per
## frame. With 2 they are [code](qx, qy, qz, qw)[/code] then
## [code](tx, ty, tz, uniform_scale)[/code]; with 3 they are the rows of a 3x4
## matrix. The transform is model space with the bind pose already multiplied
## in. Frame [code]f[/code] of slot [code]b[/code] lives at
## [code]x = (f / rows) * slots * texels + b * texels[/code],
## [code]y = f % rows[/code].

## Texels are read with texelFetch, so the image must stay uncompressed.
@export var bone_image: Image
## Number of bone slots (skin binds actually used by the meshes).
@export var slot_count := 0
## Texels per slot: 2 = quaternion + translation + uniform scale, 3 = the
## rows of a 3x4 matrix (any scale or shear).
@export var texels_per_slot := 2
## Frames stacked vertically before the layout wraps into a new block.
@export var rows := 1
## Total baked frames over all clips.
@export var frame_total := 0
## Skeleton bone name behind each slot, for attachments.
@export var slot_bones := PackedStringArray()
## Bone joint transform relative to each slot's skinning transform (the
## inverse bind pose). Skinning transform x this = the joint in model space.
@export var slot_rests: Array[Transform3D] = []
## One entry per clip: name, start (first texture row), frames, fps, loop,
## length. Each clip is followed by one guard row, so the next clip starts at
## start + frames + 1.
@export var clips: Array[Dictionary] = []
## Meshes with bone indices in CUSTOM0 and weights in CUSTOM1.
@export var parts: Array[Mesh] = []
## Which member variant wears each part: an outfit or body type index, or -1
## (or no entry) for parts every member wears. Members pick a variant in
## [method MobCrowd.add_member]; each variant draws in its own MultiMesh.
@export var part_variants := PackedInt32Array()
## Optional cheaper meshes for the far tier. Empty reuses [member parts].
@export var far_parts: Array[Mesh] = []
## Variant of each far part, like [member part_variants].
@export var far_part_variants := PackedInt32Array()
## Names of the equipment slots (head, torso, ...) when the rig was baked
## with the [code]equipment[/code] option. A member then wears the body plus
## one option per slot, each drawn by its own MultiMesh, so 4 slots of 5
## options cost at most 21 draws per cell, not 625.
@export var equip_slots := PackedStringArray()
## Per part: -1 for the body every member wears, else slot * 1024 + option.
## Far parts line up with [member parts] one to one.
@export var part_equip := PackedInt32Array()
## Body masks from the baker's [code]masks[/code] option, for
## [method MobCrowd.play_overlay]. Each has a name, a weight per slot (0 = not
## in the mask) and a pivot slot per slot: the bone above the mask, which the
## overlay pose hangs from (-1 = none).
@export var masks: Array[Dictionary] = []
## Bounds of the character over every baked frame, in model space.
@export var aabb := AABB()

## Largest skinning error the baker measured, in metres.
@export var bake_error := 0.0

var _texture: ImageTexture
var _mask_texture: ImageTexture
var _cpu := PackedFloat32Array()
var _clip_index := {}


## The bone texture, created on first use.
func get_bone_texture() -> ImageTexture:
	if _texture == null and bone_image != null:
		_texture = ImageTexture.create_from_image(bone_image)
	return _texture


## Index of a mask by name, or -1.
func find_mask(mask: StringName) -> int:
	for i in masks.size():
		if masks[i].name == String(mask):
			return i
	return -1


## The masks as a texture for the shader: x = slot, y = mask, red = weight,
## green = pivot slot + 1.
func get_mask_texture() -> ImageTexture:
	if _mask_texture == null:
		var img := Image.create_empty(maxi(1, slot_count), maxi(1, masks.size()), false, Image.FORMAT_RGF)
		for m in masks.size():
			for s in slot_count:
				img.set_pixel(s, m, Color(masks[m].weights[s], masks[m].pivots[s] + 1, 0.0))
		_mask_texture = ImageTexture.create_from_image(img)
	return _mask_texture


## Index of a clip by name, or -1.
func find_clip(clip_name: StringName) -> int:
	if _clip_index.is_empty():
		for i in clips.size():
			_clip_index[StringName(clips[i].name)] = i
	return _clip_index.get(clip_name, -1)


## Index of the slot driven by a skeleton bone, or -1.
func find_slot(bone_name: String) -> int:
	return slot_bones.find(bone_name)


## Shader layout vector: (block width in texels, rows, texels per slot).
func get_layout() -> Vector3i:
	return Vector3i(slot_count * texels_per_slot, rows, texels_per_slot)


## Texture frame for a clip at a phase measured in frames. Returns
## [code][frame0, frame1, fraction][/code], matching the shader exactly.
func resolve_frames(clip: int, phase: float) -> Array:
	var c: Dictionary = clips[clip]
	var n: int = c.frames
	var f0: int
	var f1: int
	var fr: float
	var p := fposmod(phase, float(n)) if c.loop else clampf(phase, 0.0, float(n - 1))
	f0 = mini(int(p), n - 1)
	fr = p - float(f0)
	# The row after a clip's last frame is its guard row.
	f1 = f0 + 1
	return [c.start + f0, c.start + f1, fr]


## Texture row, with fraction, for a clip at a phase in frames. This is what a
## direct-mode shader expects in INSTANCE_CUSTOM.x and .y.
func get_row(clip: int, phase: float) -> float:
	var c: Dictionary = clips[clip]
	var n := float(c.frames)
	return c.start + (fposmod(phase, n) if c.loop else clampf(phase, 0.0, n - 1.0))


## Plain data for a game's own packer (for example in Rust): layout and one
## entry per clip with index, name, start_row, frame_count, fps and looping.
## Row start_row + frame_count is the clip's guard row. Clips made with the
## baker's [code]aliases[/code] option appear as entries that share rows.
func get_manifest() -> Dictionary:
	var out := []
	for i in clips.size():
		var c: Dictionary = clips[i]
		out.append({
			"index": i, "name": c.name, "start_row": c.start, "frame_count": c.frames,
			"fps": c.fps, "looping": c.loop, "length": c.length,
		})
	return {
		"bone_count": slot_count, "texels_per_bone": texels_per_slot, "rows": rows,
		"row_total": frame_total, "tex_width": bone_image.get_width(),
		"tex_height": bone_image.get_height(), "bones": Array(slot_bones), "clips": out,
	}


## True when members wear one option per equipment slot instead of a variant.
func uses_equipment() -> bool:
	return not equip_slots.is_empty()


## Index of an equipment slot by name, or -1.
func find_equip_slot(slot: StringName) -> int:
	return equip_slots.find(String(slot))


## How many options a slot has.
func get_equip_option_count(slot: int) -> int:
	var n := 0
	for code in part_equip:
		if code >= 0 and code / 1024 == slot:
			n = maxi(n, code % 1024 + 1)
	return n


## Draw groups: members that share a group share a MultiMesh. With equipment,
## group 0 is the body and every (slot, option) pair has its own; without,
## a group is a variant.
func get_group_count() -> int:
	if uses_equipment():
		var n := 1
		for s in equip_slots.size():
			n += get_equip_option_count(s)
		return n
	var most := 1
	for v in part_variants:
		most = maxi(most, v + 1)
	return most


## The group of one option of a slot, or -1 if the slot has no such option.
func get_equip_group(slot: int, option: int) -> int:
	if slot < 0 or slot >= equip_slots.size() or option < 0 or option >= get_equip_option_count(slot):
		return -1
	var g := 1
	for s in slot:
		g += get_equip_option_count(s)
	return g + option


## The group that draws a part (see [method get_group_count]); -1 means every
## group does. [param far] reads the far parts' tags.
func get_part_group(part: int, far := false) -> int:
	if uses_equipment():
		if part >= part_equip.size() or part_equip[part] < 0:
			return 0
		return get_equip_group(part_equip[part] / 1024, part_equip[part] % 1024)
	var tags := far_part_variants if far and not far_parts.is_empty() else part_variants
	return tags[part] if part < tags.size() else -1


## A private copy of a baked mesh, with materials bound to this rig's bone
## texture. [param far] and [param direct] pick the matching standard shader.
## A custom shader is kept exactly as it is, so a far mesh that should use a
## cheaper custom shader needs that material assigned to it in
## [member far_parts]; see the GDMOB_ defines in gdmob_bat.gdshaderinc.
func instance_mesh(part: Mesh, far := false, direct := false) -> Mesh:
	var mesh: Mesh = part.duplicate()
	var stem := "res://addons/gdmob/shaders/gdmob_" + ("direct" if direct else "standard")
	var tail := ("_far" if far else "") + ".gdshader"
	for s in mesh.get_surface_count():
		var mat := part.surface_get_material(s) as ShaderMaterial
		if mat == null:
			mat = MobBaker.make_material(part.surface_get_material(s))
		mat = mat.duplicate()
		var path := mat.shader.resource_path
		if path.begins_with("res://addons/gdmob/shaders/gdmob_"):
			# The variant that keeps the PBR maps stays one that does.
			var wanted := stem + ("_maps" if path.contains("_maps") else "") + tail
			if path != wanted:
				mat.shader = load(wanted)
		mat.set_shader_parameter(&"gdmob_bones", get_bone_texture())
		mat.set_shader_parameter(&"gdmob_layout", get_layout())
		mesh.surface_set_material(s, mat)
	return mesh


## Model-space skinning transform of a slot at one baked frame, read from the
## CPU copy of the texture. Includes the bind pose, like the shader's.
func get_slot_transform(slot: int, frame: int) -> Transform3D:
	var o := _texel_offset(slot, frame)
	if texels_per_slot == 3:
		return Transform3D(
				Vector3(_cpu[o], _cpu[o + 4], _cpu[o + 8]),
				Vector3(_cpu[o + 1], _cpu[o + 5], _cpu[o + 9]),
				Vector3(_cpu[o + 2], _cpu[o + 6], _cpu[o + 10]),
				Vector3(_cpu[o + 3], _cpu[o + 7], _cpu[o + 11]))
	var q := Quaternion(_cpu[o], _cpu[o + 1], _cpu[o + 2], _cpu[o + 3]).normalized()
	var s := _cpu[o + 7]
	return Transform3D(Basis(q).scaled(Vector3(s, s, s)), Vector3(_cpu[o + 4], _cpu[o + 5], _cpu[o + 6]))


## Skinning transform of a slot for a clip at a phase in frames, blended
## between baked frames exactly as the shader does: a linear mix of matrices.
## It includes the bind pose, so it is for skinning points, not for attaching
## things; use [method sample_joint] for that.
func sample_slot(slot: int, clip: int, phase: float) -> Transform3D:
	var f := resolve_frames(clip, phase)
	var a := get_slot_transform(slot, f[0])
	if f[2] <= 0.0:
		return a
	return mix(a, get_slot_transform(slot, f[1]), f[2])


## Model-space pose of a slot's joint for a clip at a phase in frames. Rotation
## is interpolated properly and stays rigid; the origin is where the shader
## puts the joint.
func sample_joint(slot: int, clip: int, phase: float) -> Transform3D:
	var f := resolve_frames(clip, phase)
	var a := get_slot_transform(slot, f[0]) * slot_rests[slot]
	if f[2] <= 0.0:
		return a
	return a.interpolate_with(get_slot_transform(slot, f[1]) * slot_rests[slot], f[2])


## Linear mix of two transforms, matrix element by element. This is what linear
## blend skinning does to a vertex, and the only safe way to blend transforms
## that include a bind pose.
static func mix(a: Transform3D, b: Transform3D, t: float) -> Transform3D:
	return Transform3D(a.basis.x.lerp(b.basis.x, t), a.basis.y.lerp(b.basis.y, t),
			a.basis.z.lerp(b.basis.z, t), a.origin.lerp(b.origin, t))


func _texel_offset(slot: int, frame: int) -> int:
	if _cpu.is_empty():
		var img := bone_image
		if img.get_format() != Image.FORMAT_RGBAF:
			img = img.duplicate()
			img.convert(Image.FORMAT_RGBAF)
		_cpu = img.get_data().to_float32_array()
	var block := frame / rows
	var x := block * slot_count * texels_per_slot + slot * texels_per_slot
	var y := frame - block * rows
	return (y * bone_image.get_width() + x) * 4
