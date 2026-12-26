class_name MobPacker
extends RefCounted
## Per-member culling and bucketing, in GDScript.
##
## Holds every member's transform, colour, variant and draw flag in flat
## arrays. Each frame [method pack] culls members against the camera frustum,
## sorts the survivors into one bucket per variant and distance tier, and
## uploads each bucket's MultiMesh buffer.
##
## The native MobCore class has the same methods and is used instead when
## the binary is present; this version keeps the addon working without it.

const STRIDE := 20

var _xf := PackedFloat32Array()
var _color := PackedFloat32Array()
var _group := PackedInt32Array()  # _layers per member, -1 = draws nothing
var _layers := 1
var _draw := PackedByteArray()
var _count := 0

var _variants := 1
var _far_distance := 0.0
var _max_distance := 0.0
var _radius := 1.0
var _centre_y := 1.0
var _buckets: Array = []
var _buffers: Array[PackedFloat32Array] = []
var _bounds := AABB()
var _stamp := -1.0


## Grows storage to hold ids below [param count]. Buffers are reallocated, so
## the caller must give every bucket MultiMesh the same instance count.
func resize(count: int) -> void:
	_count = count
	_xf.resize(count * 12)
	_color.resize(count * 4)
	var had := _group.size()
	_group.resize(count * _layers)
	for i in range(had, _group.size()):
		_group[i] = 0
	_draw.resize(count)
	for i in _buffers.size():
		_buffers[i].resize(count * STRIDE)


## [param variants] (draw groups) x 2 buckets are used: index = group * 2 + tier, where
## tier 0 is near and 1 is far. [param far_distance] 0 means no far tier and
## [param max_distance] 0 means no limit. [param radius] and
## [param centre_y] describe a sphere around a member for culling.
func configure(variants: int, far_distance: float, max_distance: float, radius: float, centre_y: float) -> void:
	_variants = maxi(1, variants)
	_far_distance = far_distance
	_max_distance = max_distance
	_radius = radius
	_centre_y = centre_y
	_buckets.resize(_variants * 2)
	_buffers.resize(_variants * 2)
	for i in _buffers.size():
		if _buckets[i] == null:
			_buckets[i] = []
		_buffers[i] = PackedFloat32Array()
		_buffers[i].resize(_count * STRIDE)


## MultiMesh RIDs that draw a bucket. Each must have [method resize]'s count
## as its instance count, with colours and custom data on.
func set_bucket(index: int, multimeshes: Array) -> void:
	_buckets[index] = multimeshes


func set_transform(id: int, xform: Transform3D) -> void:
	var o := id * 12
	var b := xform.basis
	_xf[o] = b.x.x
	_xf[o + 1] = b.y.x
	_xf[o + 2] = b.z.x
	_xf[o + 3] = xform.origin.x
	_xf[o + 4] = b.x.y
	_xf[o + 5] = b.y.y
	_xf[o + 6] = b.z.y
	_xf[o + 7] = xform.origin.y
	_xf[o + 8] = b.x.z
	_xf[o + 9] = b.y.z
	_xf[o + 10] = b.z.z
	_xf[o + 11] = xform.origin.z


## Sets many transforms at once. [param packed] holds 12 floats per id, the
## rows of a 3x4 matrix, in the order of [param ids].
func set_transforms(ids: PackedInt32Array, packed: PackedFloat32Array) -> void:
	for i in ids.size():
		var o := ids[i] * 12
		var s := i * 12
		for k in 12:
			_xf[o + k] = packed[s + k]


func get_transform(id: int) -> Transform3D:
	var o := id * 12
	return Transform3D(
			Vector3(_xf[o], _xf[o + 4], _xf[o + 8]),
			Vector3(_xf[o + 1], _xf[o + 5], _xf[o + 9]),
			Vector3(_xf[o + 2], _xf[o + 6], _xf[o + 10]),
			Vector3(_xf[o + 3], _xf[o + 7], _xf[o + 11]))


func set_color(id: int, color: Color) -> void:
	var o := id * 4
	_color[o] = color.r
	_color[o + 1] = color.g
	_color[o + 2] = color.b
	_color[o + 3] = color.a


## How many times a member is drawn: once, or once for the body plus once per
## equipment slot. Call before [method resize]; it clears every group.
func set_layers(layers: int) -> void:
	_layers = maxi(1, layers)
	_group.resize(_count * _layers)
	_group.fill(0)


## The draw group (variant, or body / equipment option) of one of a member's
## layers. -1 draws nothing for that layer.
func set_group(id: int, layer: int, group: int) -> void:
	_group[id * _layers + layer] = group


func set_variant(id: int, variant: int) -> void:
	_group[id * _layers] = variant


## A frame number written into every instance packed from now on, for motion
## vectors that follow the animation; -1 writes none.
func set_stamp(stamp: float) -> void:
	_stamp = stamp


## False skips the member when packing (removed, hidden or promoted).
func set_drawn(id: int, drawn: bool) -> void:
	_draw[id] = 1 if drawn else 0


## Culls, buckets and uploads. [param planes] holds the six frustum planes as
## (nx, ny, nz, d) with outward normals, in the crowd's space, and
## [param eye] is the camera position there. Returns the count per bucket.
func pack(planes: PackedFloat32Array, eye: Vector3) -> PackedInt32Array:
	var counts := PackedInt32Array()
	counts.resize(_buffers.size())
	var far2 := _far_distance * _far_distance
	var max2 := _max_distance * _max_distance
	var lo := Vector3.INF
	var hi := -Vector3.INF
	var plane_count := planes.size() / 4
	for id in _count:
		if _draw[id] == 0:
			continue
		var o := id * 12
		var x := _xf[o + 3]
		var y := _xf[o + 7] + _centre_y
		var z := _xf[o + 11]
		var dx := x - eye.x
		var dy := y - eye.y
		var dz := z - eye.z
		var d2 := dx * dx + dy * dy + dz * dz
		if max2 > 0.0 and d2 > max2:
			continue
		var outside := false
		for p in plane_count:
			var q := p * 4
			if planes[q] * x + planes[q + 1] * y + planes[q + 2] * z - planes[q + 3] > _radius:
				outside = true
				break
		if outside:
			continue
		var tier := 1 if far2 > 0.0 and d2 >= far2 else 0
		var c := id * 4
		for layer in _layers:
			var group := _group[id * _layers + layer]
			if group < 0 or group >= _variants:
				continue
			var bucket := group * 2 + tier
			var buf := _buffers[bucket]
			var w := counts[bucket] * STRIDE
			for k in 12:
				buf[w + k] = _xf[o + k]
			buf[w + 12] = _color[c]
			buf[w + 13] = _color[c + 1]
			buf[w + 14] = _color[c + 2]
			buf[w + 15] = _color[c + 3]
			buf[w + 16] = float(id % 1024)
			buf[w + 17] = float(id / 1024)
			buf[w + 18] = maxf(_stamp, 0.0)
			buf[w + 19] = 1.0 if _stamp >= 0.0 else 0.0
			counts[bucket] += 1
		lo = lo.min(Vector3(x, y, z))
		hi = hi.max(Vector3(x, y, z))
	_bounds = AABB(lo, hi - lo).grow(_radius) if lo.x != INF else AABB()
	for b in _buffers.size():
		for rid: RID in _buckets[b]:
			if counts[b] > 0:
				RenderingServer.multimesh_set_buffer(rid, _buffers[b])
			RenderingServer.multimesh_set_visible_instances(rid, counts[b])
	return counts


## Bounds of the members drawn by the last [method pack].
func get_bounds() -> AABB:
	return _bounds


## Ids of up to [param limit] drawn or hidden members within
## [param distance] of [param eye], nearest first. [param skip] flags ids to
## leave out (one byte per id).
func nearest(eye: Vector3, distance: float, limit: int, alive: PackedByteArray, skip: PackedByteArray) -> PackedInt32Array:
	var found := []
	var d2max := distance * distance
	for id in _count:
		if alive[id] == 0 or skip[id] == 1:
			continue
		var o := id * 12
		var dx := _xf[o + 3] - eye.x
		var dy := _xf[o + 7] - eye.y
		var dz := _xf[o + 11] - eye.z
		var d2 := dx * dx + dy * dy + dz * dz
		if d2 <= d2max:
			found.append([d2, id])
	found.sort_custom(func(a, b): return a[0] < b[0])
	var out := PackedInt32Array()
	for i in mini(limit, found.size()):
		out.append(found[i][1])
	return out
