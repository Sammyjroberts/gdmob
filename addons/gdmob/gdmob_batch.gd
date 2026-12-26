@icon("res://addons/gdmob/icon.svg")
class_name MobBatch
extends Node3D
## One fixed-size bucket of baked characters, fed by the game's own packer.
##
## Use this instead of [MobCrowd] when the game already tracks, culls and
## sorts its characters natively and only needs something to draw them. The
## game writes a standard MultiMesh buffer, 20 floats per character:
## [br]- 12: the transform, rows of a 3x4 matrix, relative to this node
## [br]- 4: colour (tint)
## [br]- 4: [code](row_a, row_b, weight_b, unused)[/code] where a row comes
##   from [method MobRig.get_row] and [code]weight_b[/code] fades from
##   pose a (0) to pose b (1)
## [br]and hands it over with [method set_buffer]. The instance count is never
## resized after [method _ready]; only the visible count changes.

## The baked character.
@export var rig: MobRig
## Which variant's meshes to draw (see [member MobRig.part_variants]).
@export var variant := 0
## For a rig baked with the [code]equipment[/code] option: which slot this
## batch draws (index into [member MobRig.equip_slots]), or -1 for the body.
## The game runs one batch per item it shows and writes the wearers into it;
## they all share the rig's one bone texture.
@export var equip_slot := -1
## The option of [member equip_slot] this batch draws.
@export var equip_option := 0
## Draw the rig's far meshes with the cheaper far shader.
@export var far := false
## Meshes to draw instead of the rig's own, for extra distance tiers. Give
## it the whole result of [method MobBaker.simplify_parts] (one entry per
## rig part) and the batch picks the ones [member variant] wears; give it any
## other list and every mesh in it is drawn as it is.
@export var meshes: Array[Mesh] = []
## Most characters this bucket can draw.
@export var capacity := 1024
## Shadow casting for this bucket.
@export var shadows := GeometryInstance3D.SHADOW_CASTING_SETTING_ON
## Bounds used for culling the whole bucket, in this node's space.
@export var bounds := AABB(Vector3(-256, -64, -256), Vector3(512, 160, 512))

var _multimeshes: Array[MultiMesh] = []


func _ready() -> void:
	if rig == null:
		return
	var use_far := far and not rig.far_parts.is_empty()
	var parts := rig.far_parts if use_far else rig.parts
	var variants := rig.far_part_variants if use_far else rig.part_variants
	if not meshes.is_empty():
		parts = meshes
		# Only a list that lines up with the rig's parts can be filtered.
		variants = rig.part_variants if meshes.size() == rig.parts.size() else PackedInt32Array()
	var group := rig.get_equip_group(equip_slot, equip_option) if equip_slot >= 0 else 0
	var lined_up := meshes.is_empty() or meshes.size() == rig.parts.size()
	for i in parts.size():
		if rig.uses_equipment():
			if lined_up and rig.get_part_group(i) != group:
				continue
		elif i < variants.size() and variants[i] >= 0 and variants[i] != variant:
			continue
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_colors = true
		mm.use_custom_data = true
		mm.mesh = rig.instance_mesh(parts[i], far, true)
		mm.instance_count = capacity
		mm.visible_instance_count = 0
		var mmi := MultiMeshInstance3D.new()
		mmi.multimesh = mm
		mmi.cast_shadow = shadows
		mmi.custom_aabb = bounds
		add_child(mmi)
		_multimeshes.append(mm)


## Draws the first [param count] characters of [param buffer], which must hold
## exactly [code]capacity * 20[/code] floats.
func set_buffer(buffer: PackedFloat32Array, count: int) -> void:
	for mm in _multimeshes:
		mm.buffer = buffer
		mm.visible_instance_count = mini(count, capacity)


## How many MultiMeshes this bucket draws: one per mesh its variant wears.
## A rig baked with the default [code]merge[/code] option has exactly one.
func get_multimesh_count() -> int:
	return _multimeshes.size()


## The MultiMesh RIDs, for packers that upload with
## [method RenderingServer.multimesh_set_buffer] themselves. Upload to every
## one of them, or part of the character goes missing.
func get_multimesh_rids() -> Array[RID]:
	var out: Array[RID] = []
	for mm in _multimeshes:
		out.append(mm.get_rid())
	return out


## Writes one character into a buffer at [param index]. Handy for tools and
## tests; a real packer does this natively.
static func write(buffer: PackedFloat32Array, index: int, xform: Transform3D, color: Color,
		row_a: float, row_b := 0.0, weight_b := 0.0) -> void:
	var o := index * 20
	var b := xform.basis
	buffer[o] = b.x.x
	buffer[o + 1] = b.y.x
	buffer[o + 2] = b.z.x
	buffer[o + 3] = xform.origin.x
	buffer[o + 4] = b.x.y
	buffer[o + 5] = b.y.y
	buffer[o + 6] = b.z.y
	buffer[o + 7] = xform.origin.y
	buffer[o + 8] = b.x.z
	buffer[o + 9] = b.y.z
	buffer[o + 10] = b.z.z
	buffer[o + 11] = xform.origin.z
	buffer[o + 12] = color.r
	buffer[o + 13] = color.g
	buffer[o + 14] = color.b
	buffer[o + 15] = color.a
	buffer[o + 16] = row_a
	buffer[o + 17] = row_b
	buffer[o + 18] = weight_b
	buffer[o + 19] = 0.0
