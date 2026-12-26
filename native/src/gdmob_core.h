// gdmob native core: per-member culling, bucketing and MultiMesh upload.
// Same methods as addons/gdmob/gdmob_packer.gd, which is the reference.
#pragma once

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/aabb.hpp>
#include <godot_cpp/variant/color.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_float32_array.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_vector2_array.hpp>
#include <godot_cpp/variant/packed_vector3_array.hpp>
#include <godot_cpp/variant/rid.hpp>
#include <godot_cpp/variant/transform3d.hpp>
#include <godot_cpp/variant/typed_array.hpp>
#include <godot_cpp/templates/local_vector.hpp>

namespace godot {

class MobCore : public RefCounted {
	GDCLASS(MobCore, RefCounted)

	static const int STRIDE = 20;

	LocalVector<float> xf; // 12 per member, rows of a 3x4 matrix
	LocalVector<float> color; // 4 per member
	LocalVector<int32_t> group; // layers per member, -1 draws nothing
	int layers = 1;
	LocalVector<uint8_t> draw;
	int count = 0;

	int variants = 1;
	float far_distance = 0.0f;
	float max_distance = 0.0f;
	float radius = 1.0f;
	float centre_y = 1.0f;
	LocalVector<LocalVector<RID>> buckets;
	LocalVector<PackedFloat32Array> buffers;
	AABB bounds;
	float stamp = -1.0f;

protected:
	static void _bind_methods();

public:
	void resize(int p_count);
	void configure(int p_variants, float p_far_distance, float p_max_distance, float p_radius, float p_centre_y);
	void set_bucket(int p_index, const Array &p_multimeshes);
	void set_transform(int p_id, const Transform3D &p_xform);
	void set_transforms(const PackedInt32Array &p_ids, const PackedFloat32Array &p_packed);
	Transform3D get_transform(int p_id) const;
	void set_color(int p_id, const Color &p_color);
	void set_layers(int p_layers);
	void set_group(int p_id, int p_layer, int p_group);
	void set_variant(int p_id, int p_variant);
	void set_stamp(float p_stamp);
	void set_drawn(int p_id, bool p_drawn);
	PackedInt32Array pack(const PackedFloat32Array &p_planes, const Vector3 &p_eye);
	AABB get_bounds() const;
	Dictionary simplify(const PackedVector3Array &p_poses, int p_pose_count, const PackedInt32Array &p_wedge_pos, const PackedInt32Array &p_wedge_surf, const PackedInt32Array &p_island, const PackedVector2Array &p_uvs, const PackedInt32Array &p_tris, int p_target) const;
	PackedInt32Array nearest(const Vector3 &p_eye, float p_distance, int p_limit, const PackedByteArray &p_alive, const PackedByteArray &p_skip) const;
};

} // namespace godot
