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
var _frame := 0

# Member columns, indexed by id.
var _alive := PackedByteArray()
var _xform: Array[Transform3D] = []
var _color := PackedColorArray()
var _hidden := PackedByteArray()
var _cell_of: Array[Vector3i] = []
var _variant := PackedInt32Array()
var _index_in_cell := PackedInt32Array()
# Animation state: 12 floats per member, mirrors the member texture.
var _anim := PackedFloat32Array()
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
## Members drawn per bucket by the last per member pass (variant * 2 + tier).
var bucket_counts := PackedInt32Array()

var _heroes := {}
var _hero_pool: Array[Node3D] = []


class Cell:
	var coord: Vector3i
	var root: Node3D
	var ids := PackedInt32Array()
	var buffer := PackedFloat32Array()
	var capacity := 0
	var multimeshes: Array[MultiMesh] = []
	var instances: Array[MultiMeshInstance3D] = []


func _ready() -> void:
	_rebuild()


func _process(delta: float) -> void:
	_time += delta * time_scale
	_frame += 1
	if _time > REBASE_AFTER:
		_rebase()
	for mat in _materials:
		mat.set_shader_parameter(&"gdmob_time", _time)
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
		_cell_of.append(Vector3i.ZERO)
		_variant.append(variant)
		_index_in_cell.append(-1)
		_clip_a.append(0)
		_clip_b.append(0)
		_anim.resize(_anim.size() + 12)
	else:
		id = _free.pop_back()
		_alive[id] = 1
		_xform[id] = xform
		_color[id] = color
		_hidden[id] = 0
		_variant[id] = variant
	_count += 1
	var ci := maxi(0, rig.find_clip(clip)) if rig else 0
	_set_clip(id, ci, phase, 1.0, 0.0)
	if _packer:
		if id >= _pm_capacity:
			_pm_grow(id + 1)
		_packer.set_transform(id, xform)
		_packer.set_color(id, color)
		_packer.set_variant(id, variant)
		_packer.set_drawn(id, true)
	else:
		_enter_cell(id, _coord(xform.origin, variant))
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
		_leave_cell(id)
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
	var coord := _coord(xform.origin, _variant[id])
	if coord != _cell_of[id]:
		_leave_cell(id)
		_enter_cell(id, coord)
	else:
		_write_instance(_cells[coord], _index_in_cell[id], id)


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
	_write_instance(_cells[_cell_of[id]], _index_in_cell[id], id)


## Hides a member's crowd instance without removing it, for games that swap
## in their own body. Heroes use this internally.
func set_member_hidden(id: int, hidden: bool) -> void:
	_hidden[id] = 1 if hidden else 0
	if _packer:
		_packer.set_drawn(id, not hidden)
		return
	_write_instance(_cells[_cell_of[id]], _index_in_cell[id], id)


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
	var a := rig.sample_joint(slot, _clip_a[id], _phase_now(id, 0))
	var fade := _fade_now(id)
	if fade < 1.0:
		a = rig.sample_joint(slot, _clip_b[id], _phase_now(id, 1)).interpolate_with(a, fade)
	return a


## Skinning transform of a slot for a member right now: the exact matrix the
## shader applies to vertices weighted to that slot, crossfade included.
func get_skin_transform(id: int, slot: int) -> Transform3D:
	var a := rig.sample_slot(slot, _clip_a[id], _phase_now(id, 0))
	var fade := _fade_now(id)
	if fade < 1.0:
		a = MobRig.mix(rig.sample_slot(slot, _clip_b[id], _phase_now(id, 1)), a, fade)
	return a


## The variant (outfit or body type) a member wears.
func get_member_variant(id: int) -> int:
	return _variant[id]


## The real scene standing in for a member, or null.
func get_hero(id: int) -> Node3D:
	return _heroes.get(id)


## Uploads pending changes now. Called automatically every frame.
func flush() -> void:
	if _members_dirty and _member_texture:
		_member_texture.update(_member_image)
		_members_dirty = false
	if _packer:
		_pack()
		return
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
	_pm_variants = 1
	for v in rig.part_variants:
		_pm_variants = maxi(_pm_variants, v + 1)
	var use_far := far_distance > 0.0
	_packer.configure(_pm_variants, far_distance, max_distance,
			rig.aabb.size.length() * 0.5 + cull_margin, rig.aabb.get_center().y)
	var far_variants := rig.far_part_variants if not rig.far_parts.is_empty() else rig.part_variants
	for variant in _pm_variants:
		for tier in (2 if use_far else 1):
			var meshes := _far_meshes if tier == 1 else _near_meshes
			var tags := far_variants if tier == 1 else rig.part_variants
			var rids := []
			for i in meshes.size():
				if not _wears(tags, i, variant):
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
	var x := (id % MEMBERS_PER_ROW) * 3
	var o := id * 12
	_member_image.set_pixel(x, row, Color(_anim[o], _anim[o + 1], _anim[o + 2], _anim[o + 3]))
	_member_image.set_pixel(x + 1, row, Color(_anim[o + 4], _anim[o + 5], _anim[o + 6], _anim[o + 7]))
	_member_image.set_pixel(x + 2, row, Color(_anim[o + 8], _anim[o + 9], _anim[o + 10], _anim[o + 11]))
	_members_dirty = true


func _grow_members(rows: int) -> void:
	var new_rows := maxi(4, _member_rows)
	while new_rows < rows:
		new_rows *= 2
	var img := Image.create_empty(MEMBERS_PER_ROW * 3, new_rows, false, Image.FORMAT_RGBAF)
	if _member_image:
		img.blit_rect(_member_image, Rect2i(0, 0, MEMBERS_PER_ROW * 3, _member_rows), Vector2i.ZERO)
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

func _coord(pos: Vector3, variant: int) -> Vector3i:
	return Vector3i(floori(pos.x / cell_size), floori(pos.z / cell_size), variant)


func _cell_origin(coord: Vector3i) -> Vector3:
	return Vector3((coord.x + 0.5) * cell_size, 0.0, (coord.y + 0.5) * cell_size)


func _enter_cell(id: int, coord: Vector3i) -> void:
	var cell: Cell = _cells.get(coord)
	if cell == null:
		cell = _make_cell(coord)
	var index := cell.ids.size()
	if index >= cell.capacity:
		_grow_cell(cell, maxi(16, cell.capacity * 2))
	cell.ids.append(id)
	_cell_of[id] = coord
	_index_in_cell[id] = index
	_write_instance(cell, index, id)


func _leave_cell(id: int) -> void:
	var cell: Cell = _cells[_cell_of[id]]
	var index := _index_in_cell[id]
	var last := cell.ids.size() - 1
	if index != last:
		var moved := cell.ids[last]
		cell.ids[index] = moved
		_index_in_cell[moved] = index
		_write_instance(cell, index, moved)
	cell.ids.resize(last)
	_index_in_cell[id] = -1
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
		if not _wears(rig.part_variants, i, coord.z):
			continue
		var mmi := _make_instance(cell, _near_meshes[i])
		mmi.cast_shadow = near_shadows
		if use_far:
			mmi.visibility_range_end = far_distance
		elif max_distance > 0.0:
			mmi.visibility_range_end = max_distance
	if use_far:
		var far_variants := rig.far_part_variants if not rig.far_parts.is_empty() else rig.part_variants
		for i in _far_meshes.size():
			if not _wears(far_variants, i, coord.z):
				continue
			var mmi := _make_instance(cell, _far_meshes[i])
			mmi.cast_shadow = far_shadows
			mmi.visibility_range_begin = far_distance
			if max_distance > 0.0:
				mmi.visibility_range_end = max_distance
	_cells[coord] = cell
	return cell


## A part with no entry, or -1, is worn by every variant.
func _wears(variants: PackedInt32Array, part: int, variant: int) -> bool:
	return part >= variants.size() or variants[part] < 0 or variants[part] == variant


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
	for part in rig.parts:
		_near_meshes.append(_own_mesh(part, false))
	if far_distance > 0.0:
		var source := rig.far_parts if not rig.far_parts.is_empty() else rig.parts
		for part in source:
			_far_meshes.append(_own_mesh(part, true))
	if culling == 1:
		_packer = ClassDB.instantiate(&"MobCore") if use_native and ClassDB.class_exists(&"MobCore") else MobPacker.new()
		_pm_capacity = 0
		_pm_grow(maxi(64, _alive.size()))
		_pm_build()
		for id in _alive.size():
			_packer.set_transform(id, _xform[id])
			_packer.set_color(id, _color[id])
			_packer.set_variant(id, _variant[id])
			_packer.set_drawn(id, _alive[id] == 1 and _hidden[id] == 0)
		return
	for id in _alive.size():
		if _alive[id] == 1:
			_enter_cell(id, _coord(_xform[id].origin, _variant[id]))


## A private copy of a rig mesh whose materials carry this crowd's textures.
func _own_mesh(part: Mesh, far: bool) -> Mesh:
	var mesh := rig.instance_mesh(part, far)
	for s in mesh.get_surface_count():
		var mat: ShaderMaterial = mesh.surface_get_material(s)
		mat.set_shader_parameter(&"gdmob_members", _member_texture)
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
	var c0 := _coord(eye - Vector3(hero_distance, 0, hero_distance), 0)
	var c1 := _coord(eye + Vector3(hero_distance, 0, hero_distance), 0)
	for cell: Cell in _cells.values():
		var c := cell.coord
		if c.x < c0.x or c.x > c1.x or c.y < c0.y or c.y > c1.y:
			continue
		for id in cell.ids:
			if _heroes.has(id):
				continue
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
