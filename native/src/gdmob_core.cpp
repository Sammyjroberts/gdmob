#include "gdmob_core.h"

#include <godot_cpp/classes/rendering_server.hpp>
#include <godot_cpp/core/class_db.hpp>

#include <algorithm>
#include <cstring>
#include <utility>
#include <vector>

using namespace godot;

void MobCore::_bind_methods() {
	ClassDB::bind_method(D_METHOD("resize", "count"), &MobCore::resize);
	ClassDB::bind_method(D_METHOD("configure", "variants", "far_distance", "max_distance", "radius", "centre_y"), &MobCore::configure);
	ClassDB::bind_method(D_METHOD("set_bucket", "index", "multimeshes"), &MobCore::set_bucket);
	ClassDB::bind_method(D_METHOD("set_transform", "id", "xform"), &MobCore::set_transform);
	ClassDB::bind_method(D_METHOD("set_transforms", "ids", "packed"), &MobCore::set_transforms);
	ClassDB::bind_method(D_METHOD("get_transform", "id"), &MobCore::get_transform);
	ClassDB::bind_method(D_METHOD("set_color", "id", "color"), &MobCore::set_color);
	ClassDB::bind_method(D_METHOD("set_variant", "id", "variant"), &MobCore::set_variant);
	ClassDB::bind_method(D_METHOD("set_drawn", "id", "drawn"), &MobCore::set_drawn);
	ClassDB::bind_method(D_METHOD("pack", "planes", "eye"), &MobCore::pack);
	ClassDB::bind_method(D_METHOD("get_bounds"), &MobCore::get_bounds);
	ClassDB::bind_method(D_METHOD("nearest", "eye", "distance", "limit", "alive", "skip"), &MobCore::nearest);
}

void MobCore::resize(int p_count) {
	ERR_FAIL_COND(p_count < 0);
	int old = count;
	count = p_count;
	xf.resize(count * 12);
	color.resize(count * 4);
	variant.resize(count);
	draw.resize(count);
	for (int i = old; i < count; i++) {
		draw[i] = 0;
		variant[i] = 0;
	}
	for (uint32_t i = 0; i < buffers.size(); i++) {
		buffers[i].resize(count * STRIDE);
	}
}

void MobCore::configure(int p_variants, float p_far_distance, float p_max_distance, float p_radius, float p_centre_y) {
	variants = MAX(1, p_variants);
	far_distance = p_far_distance;
	max_distance = p_max_distance;
	radius = p_radius;
	centre_y = p_centre_y;
	buckets.resize(variants * 2);
	buffers.resize(variants * 2);
	for (uint32_t i = 0; i < buffers.size(); i++) {
		buffers[i].resize(count * STRIDE);
	}
}

void MobCore::set_bucket(int p_index, const Array &p_multimeshes) {
	ERR_FAIL_INDEX(p_index, (int)buckets.size());
	buckets[p_index].clear();
	for (int i = 0; i < p_multimeshes.size(); i++) {
		buckets[p_index].push_back(p_multimeshes[i]);
	}
}

void MobCore::set_transform(int p_id, const Transform3D &p_xform) {
	ERR_FAIL_INDEX(p_id, count);
	float *w = &xf[p_id * 12];
	const Basis &b = p_xform.basis;
	for (int r = 0; r < 3; r++) {
		w[r * 4] = b.rows[r].x;
		w[r * 4 + 1] = b.rows[r].y;
		w[r * 4 + 2] = b.rows[r].z;
		w[r * 4 + 3] = p_xform.origin[r];
	}
}

void MobCore::set_transforms(const PackedInt32Array &p_ids, const PackedFloat32Array &p_packed) {
	int n = p_ids.size();
	ERR_FAIL_COND(p_packed.size() < n * 12);
	const int32_t *ids = p_ids.ptr();
	const float *src = p_packed.ptr();
	for (int i = 0; i < n; i++) {
		int id = ids[i];
		ERR_CONTINUE(id < 0 || id >= count);
		memcpy(&xf[id * 12], src + i * 12, sizeof(float) * 12);
	}
}

Transform3D MobCore::get_transform(int p_id) const {
	ERR_FAIL_INDEX_V(p_id, count, Transform3D());
	const float *r = &xf[p_id * 12];
	return Transform3D(
			Vector3(r[0], r[4], r[8]),
			Vector3(r[1], r[5], r[9]),
			Vector3(r[2], r[6], r[10]),
			Vector3(r[3], r[7], r[11]));
}

void MobCore::set_color(int p_id, const Color &p_color) {
	ERR_FAIL_INDEX(p_id, count);
	float *w = &color[p_id * 4];
	w[0] = p_color.r;
	w[1] = p_color.g;
	w[2] = p_color.b;
	w[3] = p_color.a;
}

void MobCore::set_variant(int p_id, int p_variant) {
	ERR_FAIL_INDEX(p_id, count);
	variant[p_id] = p_variant;
}

void MobCore::set_drawn(int p_id, bool p_drawn) {
	ERR_FAIL_INDEX(p_id, count);
	draw[p_id] = p_drawn ? 1 : 0;
}

PackedInt32Array MobCore::pack(const PackedFloat32Array &p_planes, const Vector3 &p_eye) {
	int bucket_count = buffers.size();
	PackedInt32Array counts;
	counts.resize(bucket_count);
	int32_t *cw = counts.ptrw();
	LocalVector<float *> out;
	out.resize(bucket_count);
	for (int i = 0; i < bucket_count; i++) {
		cw[i] = 0;
		out[i] = buffers[i].ptrw();
	}
	const float far2 = far_distance * far_distance;
	const float max2 = max_distance * max_distance;
	const float *planes = p_planes.ptr();
	const int plane_count = p_planes.size() / 4;
	const float ex = p_eye.x, ey = p_eye.y, ez = p_eye.z;
	float lo[3] = { 1e30f, 1e30f, 1e30f };
	float hi[3] = { -1e30f, -1e30f, -1e30f };
	bool any = false;

	for (int id = 0; id < count; id++) {
		if (!draw[id]) {
			continue;
		}
		const float *m = &xf[id * 12];
		const float x = m[3];
		const float y = m[7] + centre_y;
		const float z = m[11];
		const float dx = x - ex, dy = y - ey, dz = z - ez;
		const float d2 = dx * dx + dy * dy + dz * dz;
		if (max2 > 0.0f && d2 > max2) {
			continue;
		}
		bool outside = false;
		for (int p = 0; p < plane_count; p++) {
			const float *q = planes + p * 4;
			if (q[0] * x + q[1] * y + q[2] * z - q[3] > radius) {
				outside = true;
				break;
			}
		}
		if (outside) {
			continue;
		}
		const int v = CLAMP(variant[id], 0, variants - 1);
		const int bucket = v * 2 + ((far2 > 0.0f && d2 >= far2) ? 1 : 0);
		float *w = out[bucket] + cw[bucket] * STRIDE;
		memcpy(w, m, sizeof(float) * 12);
		memcpy(w + 12, &color[id * 4], sizeof(float) * 4);
		w[16] = (float)(id % 1024);
		w[17] = (float)(id / 1024);
		w[18] = 0.0f;
		w[19] = 0.0f;
		cw[bucket]++;
		lo[0] = MIN(lo[0], x);
		lo[1] = MIN(lo[1], y);
		lo[2] = MIN(lo[2], z);
		hi[0] = MAX(hi[0], x);
		hi[1] = MAX(hi[1], y);
		hi[2] = MAX(hi[2], z);
		any = true;
	}
	bounds = any ? AABB(Vector3(lo[0], lo[1], lo[2]), Vector3(hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2])).grow(radius) : AABB();

	RenderingServer *rs = RenderingServer::get_singleton();
	for (int b = 0; b < bucket_count; b++) {
		for (uint32_t i = 0; i < buckets[b].size(); i++) {
			if (cw[b] > 0) {
				rs->multimesh_set_buffer(buckets[b][i], buffers[b]);
			}
			rs->multimesh_set_visible_instances(buckets[b][i], cw[b]);
		}
	}
	return counts;
}

AABB MobCore::get_bounds() const {
	return bounds;
}

PackedInt32Array MobCore::nearest(const Vector3 &p_eye, float p_distance, int p_limit, const PackedByteArray &p_alive, const PackedByteArray &p_skip) const {
	std::vector<std::pair<float, int>> found;
	const float d2max = p_distance * p_distance;
	const int n = MIN(count, MIN((int)p_alive.size(), (int)p_skip.size()));
	const uint8_t *alive = p_alive.ptr();
	const uint8_t *skip = p_skip.ptr();
	for (int id = 0; id < n; id++) {
		if (!alive[id] || skip[id]) {
			continue;
		}
		const float *m = &xf[id * 12];
		const float dx = m[3] - p_eye.x, dy = m[7] - p_eye.y, dz = m[11] - p_eye.z;
		const float d2 = dx * dx + dy * dy + dz * dz;
		if (d2 <= d2max) {
			found.emplace_back(d2, id);
		}
	}
	const int take = MIN(p_limit, (int)found.size());
	std::partial_sort(found.begin(), found.begin() + MAX(take, 0), found.end());
	PackedInt32Array out;
	out.resize(MAX(take, 0));
	for (int i = 0; i < take; i++) {
		out.set(i, found[i].second);
	}
	return out;
}
