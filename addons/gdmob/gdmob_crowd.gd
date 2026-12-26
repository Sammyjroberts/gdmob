@icon("res://addons/gdmob/icon.svg")
class_name MobCrowd
extends Node3D
## Draws and animates many characters that share one [MobRig].
##
## Members are plain rows, not nodes. Each has a transform, a tint and one
## animation state (clip, phase, speed, optional fading-out clip). The GPU
## plays the animation from the rig's bone texture, so a member that is not
## moving or changing clip costs nothing on the CPU.
##
## Members are grouped into square cells, one MultiMesh per cell and mesh
## part, so the engine can frustum-cull and distance-switch cells on its own.
## With [member hero_scene] set, the members nearest the camera are swapped
## for real scenes (AnimationTree, IK, ragdoll) at the same clip and phase.

## Emitted after a member has been swapped for a real scene.
signal member_promoted(id: int, hero: Node3D)
## Emitted just before a member's real scene goes back to the pool.
signal member_demoted(id: int, hero: Node3D)

const MEMBERS_PER_ROW := 256
const STRIDE := 20
## Texels of the member table each member uses.
const MEMBER_TEXELS := 5
## Most equipment slots a member can have.
const EQUIP_MAX := 8
const REBASE_AFTER := 900.0

## The baked character every member of this crowd uses.
@export var rig: MobRig:
	set(value):
		rig = value
		if is_inside_tree():
			_rebuild()
## How members are culled and switched between tiers.
## [br][b]Cells[/b]: members are grouped into square cells and the engine culls
## whole cells. Standing members cost no CPU; best for mostly static crowds.
## [br][b]Per member[/b]: every member is tested against the camera each frame
## and sorted into near and far buckets. Exact, and best when most members
## move every frame. Fast with the native core, slower without it.
@export_enum("Cells", "Per member") var culling := 0
## Per member culling: extra metres around a member before it is culled, so
## shadows of members just outside the view do not vanish.
@export var cull_margin := 2.0
## Use the native core for per member culling when its binary is present.
@export var use_native := true
## Side of a culling cell in metres. Smaller cells cull and switch tiers more
## precisely but cost more draw calls.
@export_range(4.0, 512.0) var cell_size := 32.0
## Beyond this distance a cell draws the far tier (fewer bone influences, no
## frame blending). 0 turns the far tier off.
@export var far_distance := 60.0
## Beyond this distance a cell is not drawn. 0 means no limit.
@export var max_distance := 0.0
## Shadow casting for the near tier.
@export var near_shadows := GeometryInstance3D.SHADOW_CASTING_SETTING_ON
## Shadow casting for the far tier.
@export var far_shadows := GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
## Makes motion vectors follow the animation, not only where a member
## stands, so TAA, FSR2 and motion blur do not smear swinging limbs. Each
## instance is stamped with the frame number every frame. With per member
## culling that is free, the buffers are written anyway. With cells it uploads
## every cell every frame, which gives up the "standing members cost nothing"
## side of cells, so prefer per member culling when this is on.
@export var animated_motion_vectors := false
## Speed of the crowd clock. 0 pauses every member.
@export var time_scale := 1.0

@export_group("Heroes")
## Scene swapped in for the nearest members. It should look like the rig and
## hold an AnimationPlayer with the same clip names. Empty turns this off.
@export var hero_scene: PackedScene
## Most members that can be real scenes at once.
@export var hero_count := 8
## Members farther than this are never promoted.
@export var hero_distance := 12.0
## Extra distance before a promoted member is demoted, to stop flicker.
@export var hero_margin := 2.0
## Frames between promotion passes.
@export var hero_interval := 6

var _time := 0.0
var _prev_time := 0.0
var _frame := 0

# Member columns, indexed by id.
var _alive := PackedByteArray()
var _xform: Array[Transform3D] = []
var _color := PackedColorArray()
var _hidden := PackedByteArray()
var _variant := PackedInt32Array()
# Option worn in each equipment slot, EQUIP_MAX per member.
var _equip := PackedInt32Array()
# A member is drawn once per layer: one layer without equipment, else the
# body plus one per slot. These two hold _layers entries per member.
var _layers := 1
var _cell_of: Array[Vector3i] = []
var _index_in_cell := PackedInt32Array()
var _group_drawn := PackedByteArray()
# Animation state: 12 floats per member, mirrors the member texture.
var _anim := PackedFloat32Array()
# Overlay state: 8 floats per member, the member texture's last two texels.
# (first row, frames, phase in frames at t0, frames per second) and
# (mask + 1 or 0, fade start, fade seconds: positive in / negative out, loop).
var _over := PackedFloat32Array()
var _clip_c := PackedInt32Array()
var _clip_a := PackedInt32Array()
var _clip_b := PackedInt32Array()
var _free: Array[int] = []
var _count := 0

var _member_image: Image
var _member_texture: ImageTexture
var _member_rows := 0
var _members_dirty := false

var _cells := {}
var _dirty_cells := {}
var _near_meshes: Array[Mesh] = []
var _far_meshes: Array[Mesh] = []
var _materials: Array[ShaderMaterial] = []

var _packer: Object
var _pm_capacity := 0
var _pm_multimeshes: Array[MultiMesh] = []
var _pm_instances: Array[MultiMeshInstance3D] = []
var _pm_variants := 1
## Members drawn per bucket by the last per member pass (group * 2 + tier,
## see [method MobRig.get_group_count]).
var bucket_counts := PackedInt32Array()

var _heroes := {}
var _hero_pool: Array[Node3D] = []


class Cell:
	var coord: Vector3i
	var layer := 0
	var root: Node3D
	var ids := PackedInt32Array()
	var buffer := PackedFloat32Array()
	var capacity := 0
	var multimeshes: Array[MultiMesh] = []
	var instances: Array[MultiMeshInstance3D] = []


func _ready() -> void:
	_rebuild()


func _process(delta: float) -> void:
	_prev_time = _time
	_time += delta * time_scale
	_frame += 1
	if _time > REBASE_AFTER:
		# The previous clock moves with the base, so the frame of a rebase
		# still has true motion vectors.
		_prev_time -= _time
		_rebase()
	var stamp := float(_frame % 1024) if animated_motion_vectors else -1.0
	for mat in _materials:
		mat.set_shader_parameter(&"gdmob_time", _time)
		mat.set_shader_parameter(&"gdmob_prev_time", _prev_time)
		mat.set_shader_parameter(&"gdmob_frame", stamp)
	if hero_scene != null and _frame % maxi(1, hero_interval) == 0:
		_update_heroes()
	flush()


## Seconds on the crowd clock. Resets now and then; use it only for deltas.
func get_time() -> float:
	return _time


## True when the native core is doing the per member work.
func is_native() -> bool:
	return _packer != null and not (_packer is MobPacker)


## Number of live members.
func get_member_count() -> int:
	return _count


## Adds a member and returns its id. The id stays valid until
## [method remove_member], whatever tier the member is drawn in.
## [param variant] picks which of the rig's mesh sets the member wears (an
## outfit or body type); see [member MobRig.part_variants].
func add_member(xform: Transform3D, clip: StringName = &"", phase := 0.0, color := Color.WHITE, variant := 0) -> int:
	var id: int
	if _free.is_empty():
		id = _alive.size()
		_alive.append(1)
		_xform.append(xform)
		_color.append(color)
		_hidden.append(0)
		_variant.append(variant)
		for k in EQUIP_MAX:
			_equip.append(0)
		for k in _layers:
			_cell_of.append(Vector3i.ZERO)
			_index_in_cell.append(-1)
		_clip_a.append(0)
		_clip_b.append(0)
		_clip_c.append(0)
		_anim.resize(_anim.size() + 12)
		_over.resize(_over.size() + 8)
	else:
		id = _free.pop_back()
		_alive[id] = 1
		_xform[id] = xform
		_color[id] = color
		_hidden[id] = 0
		_variant[id] = variant
		for k in EQUIP_MAX:
			_equip[id * EQUIP_MAX + k] = 0
	for k in 8:
		_over[id * 8 + k] = 0.0
	_count += 1
	var ci := maxi(0, rig.find_clip(clip)) if rig else 0
	_set_clip(id, ci, phase, 1.0, 0.0)
	if _packer:
		if id >= _pm_capacity:
			_pm_grow(id + 1)
		_packer.set_transform(id, xform)
		_packer.set_color(id, color)
		for layer in _layers:
			_packer.set_group(id, layer, _group_of(id, layer))
		_packer.set_drawn(id, true)
	else:
		_enter(id)
	return id


## Removes a member and frees its id for reuse.
func remove_member(id: int) -> void:
	if not is_member(id):
		return
	if _heroes.has(id):
		_demote(id)
	if _packer:
		_packer.set_drawn(id, false)
	else:
		_leave(id)
	_alive[id] = 0
	_free.append(id)
	_count -= 1


## True when [param id] names a live member.
func is_member(id: int) -> bool:
	return id >= 0 and id < _alive.size() and _alive[id] == 1


## Moves a member. Cheap enough to call for every moving member each frame.
func set_member_transform(id: int, xform: Transform3D) -> void:
	var hero: Node3D = _heroes.get(id)
	if hero:
		hero.transform = xform
	if _packer:
		_packer.set_transform(id, xform)
		return
	_xform[id] = xform
	var cx := floori(xform.origin.x / cell_size)
	var cz := floori(xform.origin.z / cell_size)
	for layer in _layers:
		var k := id * _layers + layer
		if _index_in_cell[k] < 0:
			continue
		var coord := Vector3i(cx, cz, _cell_of[k].z)
		if coord != _cell_of[k]:
			_leave_cell(id, layer)
			_enter_cell(id, layer, coord)
		else:
			_write_instance(_cells[coord], _index_in_cell[k], id)


## Moves many members in one call. [param packed] holds 12 floats per id (the
## rows of a 3x4 matrix, the MultiMesh layout) in the order of [param ids].
## With per member culling and the native core this is a straight copy.
func set_member_transforms(ids: PackedInt32Array, packed: PackedFloat32Array) -> void:
	if _packer:
		_packer.set_transforms(ids, packed)
		if not _heroes.is_empty():
			for id: int in _heroes:
				_heroes[id].transform = _packer.get_transform(id)
		return
	for i in ids.size():
		var o := i * 12
		set_member_transform(ids[i], Transform3D(
				Vector3(packed[o], packed[o + 4], packed[o + 8]),
				Vector3(packed[o + 1], packed[o + 5], packed[o + 9]),
				Vector3(packed[o + 2], packed[o + 6], packed[o + 10]),
				Vector3(packed[o + 3], packed[o + 7], packed[o + 11])))


func get_member_transform(id: int) -> Transform3D:
	return _packer.get_transform(id) if _packer else _xform[id]


## Tints a member. The standard shader multiplies albedo by this.
func set_member_color(id: int, color: Color) -> void:
	_color[id] = color
	if _packer:
		_packer.set_color(id, color)
		return
	_rewrite(id)


## Hides a member's crowd instance without removing it, for games that swap
## in their own body. Heroes use this internally.
func set_member_hidden(id: int, hidden: bool) -> void:
	_hidden[id] = 1 if hidden else 0
	if _packer:
		_packer.set_drawn(id, not hidden)
		return
	_rewrite(id)


## Starts a clip on a member, crossfading from what it was playing.
## [param phase] is the start position in seconds.
func play(id: int, clip: StringName, blend := 0.2, speed := 1.0, phase := 0.0) -> void:
	var ci := rig.find_clip(clip)
	if ci < 0:
		push_warning("MobCrowd: unknown clip '%s'" % clip)
		return
	_set_clip(id, ci, phase, speed, blend)
	var hero: Node3D = _heroes.get(id)
	if hero:
		var player := _hero_player(hero)
		if player and player.has_animation(clip):
			player.play(clip, blend, speed)
			player.seek(phase, true)


## Plays a second clip on part of the body, over whatever [method play] has
## the rest doing: an upper body that aims, reloads or waves while the legs
## keep walking. [param mask] names one of the rig's masks (the baker's
## [code]masks[/code] option). The masked bones take the overlay clip's pose
## relative to the bone above the mask, so the part stays attached and rides
## the main clip's hips. It fades in over [param blend] seconds; a new
## overlay on a member that already has one replaces it at once.
## Drawn by the near tier only: the far tier shows the main clip.
func play_overlay(id: int, clip: StringName, mask: StringName, blend := 0.2, speed := 1.0, phase := 0.0) -> void:
	var ci := rig.find_clip(clip)
	var mi := rig.find_mask(mask)
	if ci < 0 or mi < 0:
		push_warning("MobCrowd: unknown overlay clip '%s' or mask '%s'" % [clip, mask])
		return
	var p := id * 8
	var c: Dictionary = rig.clips[ci]
	var fresh := _overlay_strength(id) <= 0.0
	_over[p] = c.start
	_over[p + 1] = c.frames
	# Phases are counted from the member's shared start time.
	_over[p + 2] = phase * c.fps - (_time - _anim[id * 12 + 8]) * c.fps * speed
	_over[p + 3] = c.fps * speed
	_over[p + 4] = mi + 1
	if fresh:
		_over[p + 5] = _time
		_over[p + 6] = blend
	elif _over[p + 6] < 0.0:
		# It was fading out: turn round from where it is.
		var s := _overlay_strength(id)
		_over[p + 6] = maxf(blend, 0.0001)
		_over[p + 5] = _time - _unsmooth(s) * _over[p + 6]
	_over[p + 7] = 1.0 if c.loop else 0.0
	_clip_c[id] = ci
	_write_member(id)


## Fades a member's overlay out over [param blend] seconds.
func stop_overlay(id: int, blend := 0.2) -> void:
	var p := id * 8
	var s := _overlay_strength(id)
	if s <= 0.0:
		return
	if blend <= 0.0:
		_over[p + 4] = 0.0
	else:
		_over[p + 6] = -blend
		_over[p + 5] = _time - _unsmooth(1.0 - s) * blend
	_write_member(id)


## The clip a member's overlay is playing, or an empty name.
func get_member_overlay(id: int) -> StringName:
	return StringName(rig.clips[_clip_c[id]].name) if _overlay_strength(id) > 0.0 else &""


## Name of the clip a member is playing.
func get_member_clip(id: int) -> StringName:
	return StringName(rig.clips[_clip_a[id]].name)


## Position in the current clip, in seconds.
func get_member_position(id: int) -> float:
	var c: Dictionary = rig.clips[_clip_a[id]]
	var frames := _phase_now(id, 0)
	if c.loop:
		frames = fposmod(frames, float(c.frames))
	else:
		frames = clampf(frames, 0.0, float(c.frames - 1))
	return frames / c.fps


## Changes playback speed without a jump in the pose.
func set_member_speed(id: int, speed: float) -> void:
	var o := id * 12
	var c: Dictionary = rig.clips[_clip_a[id]]
	_anim[o + 2] = _phase_now(id, 0)
	_anim[o + 6] = _phase_now(id, 1)
	_over[id * 8 + 2] = _overlay_phase(id)
	_anim[o + 8] = _time
	_anim[o + 3] = c.fps * speed
	_write_member(id)


## Model-space transform of a bone joint for a member right now, for weapons,
## effects and seeding a ragdoll. Reads the CPU copy of the bake, so it matches
## what the GPU draws without any readback. Multiply by the member transform
## for world space.
func get_bone_pose(id: int, bone: String) -> Transform3D:
	var slot := rig.find_slot(bone)
	if slot < 0:
		return Transform3D.IDENTITY
	if _overlay_weight(id, slot) > 0.0:
		return (get_skin_transform(id, slot) * rig.slot_rests[slot]).orthonormalized()
	var a := rig.sample_joint(slot, _clip_a[id], _phase_now(id, 0))
	var fade := _fade_now(id)
	if fade < 1.0:
		a = rig.sample_joint(slot, _clip_b[id], _phase_now(id, 1)).interpolate_with(a, fade)
	return a


## Skinning transform of a slot for a member right now: the exact matrix the
## shader applies to vertices weighted to that slot, crossfade included.
func get_skin_transform(id: int, slot: int) -> Transform3D:
	var base := _base_skin(id, slot)
	var weight := _overlay_weight(id, slot)
	if weight <= 0.0:
		return base
	# The overlay pose, hung from the main clip's pivot bone.
	var phase := _overlay_phase(id)
	var over := rig.sample_slot(slot, _clip_c[id], phase)
	var pivot: int = rig.masks[int(_over[id * 8 + 4]) - 1].pivots[slot]
	if pivot >= 0:
		over = _base_skin(id, pivot) * rig.sample_slot(pivot, _clip_c[id], phase).affine_inverse() * over
	return MobRig.mix(base, over, weight)


func _base_skin(id: int, slot: int) -> Transform3D:
	var a := rig.sample_slot(slot, _clip_a[id], _phase_now(id, 0))
	var fade := _fade_now(id)
	if fade < 1.0:
		a = MobRig.mix(rig.sample_slot(slot, _clip_b[id], _phase_now(id, 1)), a, fade)
	return a


## How strongly the overlay shows right now, 0 to 1.
func _overlay_strength(id: int) -> float:
	var p := id * 8
	if _over[p + 4] < 0.5:
		return 0.0
	var dur := _over[p + 6]
	if dur == 0.0:
		return 1.0
	var s := clampf((_time - _over[p + 5]) / absf(dur), 0.0, 1.0)
	s = s * s * (3.0 - 2.0 * s)
	return 1.0 - s if dur < 0.0 else s


func _overlay_weight(id: int, slot: int) -> float:
	var s := _overlay_strength(id)
	if s <= 0.0:
		return 0.0
	return s * rig.masks[int(_over[id * 8 + 4]) - 1].weights[slot]


func _overlay_phase(id: int) -> float:
	var p := id * 8
	return _over[p + 2] + (_time - _anim[id * 12 + 8]) * _over[p + 3]


## Inverse of the smoothstep the fades use, so a fade can turn round in place.
func _unsmooth(s: float) -> float:
	var lo := 0.0
	var hi := 1.0
	for i in 20:
		var mid := (lo + hi) * 0.5
		if mid * mid * (3.0 - 2.0 * mid) < s:
			lo = mid
		else:
			hi = mid
	return (lo + hi) * 0.5


## The variant (outfit or body type) a member wears.
func get_member_variant(id: int) -> int:
	return _variant[id]


## Changes what a member wears in one equipment slot of a rig baked with the
## [code]equipment[/code] option. [param slot] is the slot's name or index,
## [param option] the index of the item in that slot's list, or -1 for
## nothing. A new member wears option 0 in every slot.
func set_member_equipment(id: int, slot: Variant, option: int) -> void:
	var s: int = slot if slot is int else rig.find_equip_slot(slot)
	if s < 0 or s >= mini(rig.equip_slots.size(), EQUIP_MAX):
		push_error("MobCrowd: no equipment slot '%s'" % str(slot))
		return
	if _equip[id * EQUIP_MAX + s] == option:
		return
	_equip[id * EQUIP_MAX + s] = option
	var layer := s + 1
	var group := _group_of(id, layer)
	if _packer:
		_packer.set_group(id, layer, group)
		return
	if _index_in_cell[id * _layers + layer] >= 0:
		_leave_cell(id, layer)
	if group >= 0:
		var at := _xform[id].origin
		_enter_cell(id, layer, Vector3i(floori(at.x / cell_size), floori(at.z / cell_size), group))


## Sets every slot at once: one option index per slot, in the order of
## [member MobRig.equip_slots].
func set_member_look(id: int, options: PackedInt32Array) -> void:
	for s in mini(options.size(), rig.equip_slots.size()):
		set_member_equipment(id, s, options[s])


## The option a member wears in a slot (name or index), or -1 for nothing.
func get_member_equipment(id: int, slot: Variant) -> int:
	var s: int = slot if slot is int else rig.find_equip_slot(slot)
	return _equip[id * EQUIP_MAX + s] if s >= 0 and s < EQUIP_MAX else -1


## The real scene standing in for a member, or null.
func get_hero(id: int) -> Node3D:
	return _heroes.get(id)


## Uploads pending changes now. Called automatically every frame.
func flush() -> void:
	if _members_dirty and _member_texture:
		_member_texture.update(_member_image)
		_members_dirty = false
	if _packer:
		_packer.set_stamp(float(_frame % 1024) if animated_motion_vectors else -1.0)
		_pack()
		return
	if animated_motion_vectors:
		var stamp := float(_frame % 1024)
		for cell: Cell in _cells.values():
			var buf := cell.buffer
			for i in cell.ids.size():
				buf[i * STRIDE + 18] = stamp
				buf[i * STRIDE + 19] = 1.0
			cell.buffer = buf
			_dirty_cells[cell.coord] = true
	if _dirty_cells.is_empty():
		return
	for coord in _dirty_cells:
		var cell: Cell = _cells.get(coord)
		if cell == null:
			continue
		var n := cell.ids.size()
		for mm in cell.multimeshes:
			mm.buffer = cell.buffer
			mm.visible_instance_count = n
		cell.root.visible = n > 0
		if n > 0:
			_update_bounds(cell)
	_dirty_cells.clear()


# --- per member culling ------------------------------------------------------

func _pack() -> void:
	var planes := PackedFloat32Array()
	var eye := Vector3.ZERO
	var camera := get_viewport().get_camera_3d() if is_inside_tree() else null
	if camera:
		var to_local := global_transform.affine_inverse()
		eye = to_local * camera.global_position
		for plane: Plane in camera.get_frustum():
			var local := to_local * plane
			planes.append_array([local.normal.x, local.normal.y, local.normal.z, local.d])
	bucket_counts = _packer.pack(planes, eye)
	var box: AABB = _packer.get_bounds()
	for mmi in _pm_instances:
		mmi.custom_aabb = box


func _pm_grow(count: int) -> void:
	var capacity := maxi(64, _pm_capacity)
	while capacity < count:
		capacity *= 2
	_pm_capacity = capacity
	_packer.resize(capacity)
	# Only here does the instance count change; frames just set the visible count.
	for mm in _pm_multimeshes:
		mm.instance_count = capacity
		mm.visible_instance_count = 0


func _pm_build() -> void:
	_pm_variants = rig.get_group_count()
	var use_far := far_distance > 0.0
	_packer.configure(_pm_variants, far_distance, max_distance,
			rig.aabb.size.length() * 0.5 + cull_margin, rig.aabb.get_center().y)
	for variant in _pm_variants:
		for tier in (2 if use_far else 1):
			var meshes := _far_meshes if tier == 1 else _near_meshes
			var rids := []
			for i in meshes.size():
				if not _wears(i, variant, tier == 1):
					continue
				var mm := MultiMesh.new()
				mm.transform_format = MultiMesh.TRANSFORM_3D
				mm.use_colors = true
				mm.use_custom_data = true
				mm.mesh = meshes[i]
				mm.instance_count = _pm_capacity
				mm.visible_instance_count = 0
				var mmi := MultiMeshInstance3D.new()
				mmi.multimesh = mm
				mmi.cast_shadow = far_shadows if tier == 1 else near_shadows
				add_child(mmi, false, Node.INTERNAL_MODE_BACK)
				_pm_multimeshes.append(mm)
				_pm_instances.append(mmi)
				rids.append(mm.get_rid())
			_packer.set_bucket(variant * 2 + tier, rids)


# --- animation state ---------------------------------------------------------

func _phase_now(id: int, which: int) -> float:
	var o := id * 12 + which * 4
	return _anim[o + 2] + (_time - _anim[id * 12 + 8]) * _anim[o + 3]


func _fade_now(id: int) -> float:
	var o := id * 12
	if _anim[o + 10] <= 0.0:
		return 1.0
	var f := clampf((_time - _anim[o + 9]) / _anim[o + 10], 0.0, 1.0)
	return f * f * (3.0 - 2.0 * f)


func _set_clip(id: int, clip: int, phase_seconds: float, speed: float, blend: float) -> void:
	if rig == null or rig.clips.is_empty():
		return
	var o := id * 12
	var c: Dictionary = rig.clips[clip]
	# The shared start time moves to now, and the overlay's phase with it.
	_over[id * 8 + 2] = _overlay_phase(id)
	if blend > 0.0:
		# The old clip keeps running as B while it fades out.
		var old: Dictionary = rig.clips[_clip_a[id]]
		_anim[o + 4] = old.start
		_anim[o + 5] = old.frames
		_anim[o + 6] = _phase_now(id, 0)
		_anim[o + 7] = _anim[o + 3]
		_clip_b[id] = _clip_a[id]
	_anim[o] = c.start
	_anim[o + 1] = c.frames
	_anim[o + 2] = phase_seconds * c.fps
	_anim[o + 3] = c.fps * speed
	_anim[o + 8] = _time
	_anim[o + 9] = _time
	_anim[o + 10] = blend
	_clip_a[id] = clip
	var flags := 1 if c.loop else 0
	if blend > 0.0 and rig.clips[_clip_b[id]].loop:
		flags |= 2
	_anim[o + 11] = flags
	_write_member(id)


func _write_member(id: int) -> void:
	var row := id / MEMBERS_PER_ROW
	if row >= _member_rows:
		_grow_members(row + 1)
	var x := (id % MEMBERS_PER_ROW) * MEMBER_TEXELS
	var o := id * 12
	var p := id * 8
	_member_image.set_pixel(x, row, Color(_anim[o], _anim[o + 1], _anim[o + 2], _anim[o + 3]))
	_member_image.set_pixel(x + 1, row, Color(_anim[o + 4], _anim[o + 5], _anim[o + 6], _anim[o + 7]))
	_member_image.set_pixel(x + 2, row, Color(_anim[o + 8], _anim[o + 9], _anim[o + 10], _anim[o + 11]))
	_member_image.set_pixel(x + 3, row, Color(_over[p], _over[p + 1], _over[p + 2], _over[p + 3]))
	_member_image.set_pixel(x + 4, row, Color(_over[p + 4], _over[p + 5], _over[p + 6], _over[p + 7]))
	_members_dirty = true


func _grow_members(rows: int) -> void:
	var new_rows := maxi(4, _member_rows)
	while new_rows < rows:
		new_rows *= 2
	var img := Image.create_empty(MEMBERS_PER_ROW * MEMBER_TEXELS, new_rows, false, Image.FORMAT_RGBAF)
	if _member_image:
		img.blit_rect(_member_image, Rect2i(0, 0, MEMBERS_PER_ROW * MEMBER_TEXELS, _member_rows), Vector2i.ZERO)
	_member_image = img
	_member_rows = new_rows
	_member_texture = ImageTexture.create_from_image(img)
	for mat in _materials:
		mat.set_shader_parameter(&"gdmob_members", _member_texture)


## Keeps the clock small so float precision never eats into playback.
func _rebase() -> void:
	for id in _alive.size():
		if _alive[id] == 0:
			continue
		var o := id * 12
		_anim[o + 2] = _phase_now(id, 0)
		_anim[o + 6] = _phase_now(id, 1)
		var p := id * 8
		_over[p + 2] = _overlay_phase(id)
		if _over[p + 7] > 0.5 and _over[p + 1] > 0.0:
			_over[p + 2] = fposmod(_over[p + 2], _over[p + 1])
		if _overlay_strength(id) <= 0.0:
			_over[p + 4] = 0.0
		elif absf(_time - _over[p + 5]) >= absf(_over[p + 6]):
			_over[p + 6] = 0.0  # fully in: no fade left to remember
		_over[p + 5] -= _time
		var loop_a: bool = rig.clips[_clip_a[id]].loop
		if loop_a:
			_anim[o + 2] = fposmod(_anim[o + 2], _anim[o + 1])
		if _anim[o + 5] > 0.0 and rig.clips[_clip_b[id]].loop:
			_anim[o + 6] = fposmod(_anim[o + 6], _anim[o + 5])
		_anim[o + 9] -= _time
		_anim[o + 8] = 0.0
		if _anim[o + 9] < -_anim[o + 10]:
			_anim[o + 9] = 0.0
			_anim[o + 10] = 0.0
		_write_member(id)
	_time = 0.0


# --- cells -------------------------------------------------------------------

func _coord(pos: Vector3, group: int) -> Vector3i:
	return Vector3i(floori(pos.x / cell_size), floori(pos.z / cell_size), group)


func _cell_origin(coord: Vector3i) -> Vector3:
	return Vector3((coord.x + 0.5) * cell_size, 0.0, (coord.y + 0.5) * cell_size)


## The draw group of one of a member's layers, or -1 when that layer draws
## nothing (an empty equipment slot, or a rig with no body mesh).
func _group_of(id: int, layer: int) -> int:
	var group := _variant[id]
	if rig.uses_equipment():
		group = 0 if layer == 0 else rig.get_equip_group(layer - 1, _equip[id * EQUIP_MAX + layer - 1])
	if group < 0 or (group < _group_drawn.size() and _group_drawn[group] == 0):
		return -1
	return group


func _enter(id: int) -> void:
	var at := _xform[id].origin
	var cx := floori(at.x / cell_size)
	var cz := floori(at.z / cell_size)
	for layer in _layers:
		var group := _group_of(id, layer)
		if group >= 0:
			_enter_cell(id, layer, Vector3i(cx, cz, group))


func _leave(id: int) -> void:
	for layer in _layers:
		if _index_in_cell[id * _layers + layer] >= 0:
			_leave_cell(id, layer)


## Writes a member's instance data again in every cell it is drawn in.
func _rewrite(id: int) -> void:
	for layer in _layers:
		var k := id * _layers + layer
		if _index_in_cell[k] >= 0:
			_write_instance(_cells[_cell_of[k]], _index_in_cell[k], id)


func _enter_cell(id: int, layer: int, coord: Vector3i) -> void:
	var cell: Cell = _cells.get(coord)
	if cell == null:
		cell = _make_cell(coord)
		cell.layer = layer
	var index := cell.ids.size()
	if index >= cell.capacity:
		_grow_cell(cell, maxi(16, cell.capacity * 2))
	cell.ids.append(id)
	_cell_of[id * _layers + layer] = coord
	_index_in_cell[id * _layers + layer] = index
	_write_instance(cell, index, id)


func _leave_cell(id: int, layer: int) -> void:
	var k := id * _layers + layer
	var cell: Cell = _cells[_cell_of[k]]
	var index := _index_in_cell[k]
	var last := cell.ids.size() - 1
	if index != last:
		var moved := cell.ids[last]
		cell.ids[index] = moved
		_index_in_cell[moved * _layers + cell.layer] = index
		_write_instance(cell, index, moved)
	cell.ids.resize(last)
	_index_in_cell[k] = -1
	_dirty_cells[cell.coord] = true


func _write_instance(cell: Cell, index: int, id: int) -> void:
	var o := index * STRIDE
	var buf := cell.buffer
	var origin := _xform[id].origin - cell.root.position
	if _hidden[id] == 1:
		for k in 12:
			buf[o + k] = 0.0
	else:
		var b := _xform[id].basis
		buf[o] = b.x.x
		buf[o + 1] = b.y.x
		buf[o + 2] = b.z.x
		buf[o + 3] = origin.x
		buf[o + 4] = b.x.y
		buf[o + 5] = b.y.y
		buf[o + 6] = b.z.y
		buf[o + 7] = origin.y
		buf[o + 8] = b.x.z
		buf[o + 9] = b.y.z
		buf[o + 10] = b.z.z
		buf[o + 11] = origin.z
	var c := _color[id]
	buf[o + 12] = c.r
	buf[o + 13] = c.g
	buf[o + 14] = c.b
	buf[o + 15] = c.a
	# Member index split in two so it survives half-float instance data.
	buf[o + 16] = float(id % 1024)
	buf[o + 17] = float(id / 1024)
	buf[o + 18] = 0.0
	buf[o + 19] = 0.0
	cell.buffer = buf
	_dirty_cells[cell.coord] = true


func _make_cell(coord: Vector3i) -> Cell:
	var cell := Cell.new()
	cell.coord = coord
	cell.root = Node3D.new()
	cell.root.name = "Cell_%d_%d_v%d" % [coord.x, coord.y, coord.z]
	cell.root.position = _cell_origin(coord)
	add_child(cell.root, false, Node.INTERNAL_MODE_BACK)
	var use_far := far_distance > 0.0
	for i in _near_meshes.size():
		if not _wears(i, coord.z, false):
			continue
		var mmi := _make_instance(cell, _near_meshes[i])
		mmi.cast_shadow = near_shadows
		if use_far:
			mmi.visibility_range_end = far_distance
		elif max_distance > 0.0:
			mmi.visibility_range_end = max_distance
	if use_far:
		for i in _far_meshes.size():
			if not _wears(i, coord.z, true):
				continue
			var mmi := _make_instance(cell, _far_meshes[i])
			mmi.cast_shadow = far_shadows
			mmi.visibility_range_begin = far_distance
			if max_distance > 0.0:
				mmi.visibility_range_end = max_distance
	_cells[coord] = cell
	return cell


## True when a draw group draws this part. A part tagged -1 is in every group.
func _wears(part: int, group: int, far: bool) -> bool:
	var tag := rig.get_part_group(part, far)
	return tag < 0 or tag == group


func _make_instance(cell: Cell, mesh: Mesh) -> MultiMeshInstance3D:
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.use_custom_data = true
	mm.mesh = mesh
	var mmi := MultiMeshInstance3D.new()
	mmi.multimesh = mm
	cell.root.add_child(mmi)
	cell.multimeshes.append(mm)
	cell.instances.append(mmi)
	return mmi


func _grow_cell(cell: Cell, capacity: int) -> void:
	cell.capacity = capacity
	cell.buffer.resize(capacity * STRIDE)
	for mm in cell.multimeshes:
		mm.instance_count = capacity
	_dirty_cells[cell.coord] = true


func _update_bounds(cell: Cell) -> void:
	var lo := Vector3.INF
	var hi := -Vector3.INF
	var buf := cell.buffer
	for i in cell.ids.size():
		var p := Vector3(buf[i * STRIDE + 3], buf[i * STRIDE + 7], buf[i * STRIDE + 11])
		lo = lo.min(p)
		hi = hi.max(p)
	# The rig box can be turned any way and scaled, so use its bounding sphere.
	var reach := rig.aabb.get_center().length() + rig.aabb.size.length() * 0.5
	var box := AABB(lo, hi - lo).grow(reach * 1.5)
	for mmi in cell.instances:
		mmi.custom_aabb = box


func _rebuild() -> void:
	for cell: Cell in _cells.values():
		cell.root.queue_free()
	_cells.clear()
	_dirty_cells.clear()
	_near_meshes.clear()
	_far_meshes.clear()
	_materials.clear()
	for mmi in _pm_instances:
		mmi.queue_free()
	_pm_instances.clear()
	_pm_multimeshes.clear()
	if _packer:
		for id in _alive.size():
			_xform[id] = _packer.get_transform(id)
	_packer = null
	if rig == null:
		return
	if _member_image == null:
		_grow_members(1)
	_layers = 1 + mini(rig.equip_slots.size(), EQUIP_MAX) if rig.uses_equipment() else 1
	_cell_of.resize(_alive.size() * _layers)
	_index_in_cell.resize(_alive.size() * _layers)
	_index_in_cell.fill(-1)
	# A group with no mesh (a rig whose every mesh is equipment has no body)
	# is not worth a cell.
	_group_drawn.resize(rig.get_group_count())
	_group_drawn.fill(0)
	for i in rig.parts.size():
		var tag := rig.get_part_group(i)
		if tag < 0:
			_group_drawn.fill(1)
		elif tag < _group_drawn.size():
			_group_drawn[tag] = 1
	for part in rig.parts:
		_near_meshes.append(_own_mesh(part, false))
	if far_distance > 0.0:
		var source := rig.far_parts if not rig.far_parts.is_empty() else rig.parts
		for part in source:
			_far_meshes.append(_own_mesh(part, true))
	if culling == 1:
		_packer = ClassDB.instantiate(&"MobCore") if use_native and ClassDB.class_exists(&"MobCore") else MobPacker.new()
		_packer.set_layers(_layers)
		_pm_capacity = 0
		_pm_grow(maxi(64, _alive.size()))
		_pm_build()
		for id in _alive.size():
			_packer.set_transform(id, _xform[id])
			_packer.set_color(id, _color[id])
			for layer in _layers:
				_packer.set_group(id, layer, _group_of(id, layer))
			_packer.set_drawn(id, _alive[id] == 1 and _hidden[id] == 0)
		return
	for id in _alive.size():
		if _alive[id] == 1:
			_enter(id)


## A private copy of a rig mesh whose materials carry this crowd's textures.
func _own_mesh(part: Mesh, far: bool) -> Mesh:
	var mesh := rig.instance_mesh(part, far)
	for s in mesh.get_surface_count():
		var mat: ShaderMaterial = mesh.surface_get_material(s)
		mat.set_shader_parameter(&"gdmob_members", _member_texture)
		mat.set_shader_parameter(&"gdmob_masks", rig.get_mask_texture())
		mat.set_shader_parameter(&"gdmob_time", _time)
		_materials.append(mat)
	return mesh


# --- heroes ------------------------------------------------------------------

func _update_heroes() -> void:
	var camera := get_viewport().get_camera_3d()
	if camera == null:
		return
	var eye := to_local(camera.global_position)
	var keep := hero_distance + hero_margin
	for id: int in _heroes.keys():
		if get_member_transform(id).origin.distance_to(eye) > keep:
			_demote(id)
	if _heroes.size() >= hero_count:
		return
	if _packer:
		for id in _packer.nearest(eye, hero_distance, hero_count - _heroes.size(), _alive, _hidden):
			_promote(id)
		return
	# Only cells that can hold a member in range are scanned.
	var candidates := []
	var seen := {}  # a member with equipment is in several cells
	var c0 := _coord(eye - Vector3(hero_distance, 0, hero_distance), 0)
	var c1 := _coord(eye + Vector3(hero_distance, 0, hero_distance), 0)
	for cell: Cell in _cells.values():
		var c := cell.coord
		if c.x < c0.x or c.x > c1.x or c.y < c0.y or c.y > c1.y:
			continue
		for id in cell.ids:
			if _heroes.has(id) or seen.has(id):
				continue
			seen[id] = true
			var d := _xform[id].origin.distance_to(eye)
			if d <= hero_distance:
				candidates.append([d, id])
	candidates.sort_custom(func(a, b): return a[0] < b[0])
	for entry in candidates:
		if _heroes.size() >= hero_count:
			break
		_promote(entry[1])


func _promote(id: int) -> void:
	var hero: Node3D = _hero_pool.pop_back() if not _hero_pool.is_empty() else hero_scene.instantiate()
	if hero.get_parent() == null:
		add_child(hero)
	hero.transform = get_member_transform(id)
	hero.visible = true
	hero.process_mode = Node.PROCESS_MODE_INHERIT
	var player := _hero_player(hero)
	if player:
		var clip := get_member_clip(id)
		if player.has_animation(clip):
			player.play(clip, 0.0, _anim[id * 12 + 3] / rig.clips[_clip_a[id]].fps)
			player.seek(get_member_position(id), true)
	_heroes[id] = hero
	set_member_hidden(id, true)
	member_promoted.emit(id, hero)


func _demote(id: int) -> void:
	var hero: Node3D = _heroes[id]
	member_demoted.emit(id, hero)
	var player := _hero_player(hero)
	if player and player.is_playing() and rig.find_clip(player.current_animation) >= 0:
		# Carry the real skeleton's clip and phase back to the baked member.
		_set_clip(id, rig.find_clip(player.current_animation), player.current_animation_position,
				player.get_playing_speed(), 0.0)
	_heroes.erase(id)
	hero.visible = false
	hero.process_mode = Node.PROCESS_MODE_DISABLED
	_hero_pool.append(hero)
	set_member_hidden(id, false)


func _hero_player(hero: Node) -> AnimationPlayer:
	if hero.has_meta(&"gdmob_player"):
		return hero.get_meta(&"gdmob_player")
	var found: AnimationPlayer = MobBaker._find(hero, "AnimationPlayer")
	hero.set_meta(&"gdmob_player", found)
	return found
