#include "gdmob_core.h"

#include <godot_cpp/classes/rendering_server.hpp>
#include <godot_cpp/core/class_db.hpp>

#include <algorithm>
#include <cstring>
#include <utility>
#include <unordered_map>
#include <unordered_set>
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
	ClassDB::bind_method(D_METHOD("simplify", "poses", "pose_count", "wedge_pos", "wedge_surf", "island", "uvs", "tris", "target"), &MobCore::simplify);
	ClassDB::bind_method(D_METHOD("set_stamp", "stamp"), &MobCore::set_stamp);
	ClassDB::bind_method(D_METHOD("set_layers", "layers"), &MobCore::set_layers);
	ClassDB::bind_method(D_METHOD("set_group", "id", "layer", "group"), &MobCore::set_group);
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
	group.resize(count * layers);
	draw.resize(count);
	for (int i = old; i < count; i++) {
		draw[i] = 0;
	}
	for (int i = old * layers; i < count * layers; i++) {
		group[i] = 0;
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

void MobCore::set_layers(int p_layers) {
	layers = MAX(1, p_layers);
	group.resize(count * layers);
	for (uint32_t i = 0; i < group.size(); i++) {
		group[i] = 0;
	}
}

void MobCore::set_group(int p_id, int p_layer, int p_group) {
	ERR_FAIL_INDEX(p_id, count);
	ERR_FAIL_INDEX(p_layer, layers);
	group[p_id * layers + p_layer] = p_group;
}

void MobCore::set_variant(int p_id, int p_variant) {
	ERR_FAIL_INDEX(p_id, count);
	group[p_id * layers] = p_variant;
}

void MobCore::set_stamp(float p_stamp) {
	stamp = p_stamp;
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
		const int tier = (far2 > 0.0f && d2 >= far2) ? 1 : 0;
		for (int layer = 0; layer < layers; layer++) {
			const int g = group[id * layers + layer];
			if (g < 0 || g >= variants) {
				continue;
			}
			const int bucket = g * 2 + tier;
			float *w = out[bucket] + cw[bucket] * STRIDE;
			memcpy(w, m, sizeof(float) * 12);
			memcpy(w + 12, &color[id * 4], sizeof(float) * 4);
			w[16] = (float)(id % 1024);
			w[17] = (float)(id / 1024);
			w[18] = stamp >= 0.0f ? stamp : 0.0f;
			w[19] = stamp >= 0.0f ? 1.0f : 0.0f;
			cw[bucket]++;
		}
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

// --- mesh simplifier ---------------------------------------------------------
// The collapse loop of MobBaker._simplify, line for line; the GDScript version
// (MobBaker._collapse) is the reference. Setup and the rebuild of the surfaces
// stay in GDScript.

namespace {

struct Simplifier {
	const Vector3 *poses = nullptr; // pose * point_count + point
	int pose_count = 1;
	int point_count = 0;
	int stride = 10;
	std::vector<double> quadrics;
	std::vector<int> version;
	std::vector<double> heap_cost;
	std::vector<int> heap_data;

	inline const Vector3 &at(int pose, int point) const { return poses[pose * point_count + point]; }

	void add_plane(int o, const Vector3 &n, double d, double weight) {
		double *q = &quadrics[o];
		const double x = n.x, y = n.y, z = n.z;
		q[0] += weight * x * x;
		q[1] += weight * x * y;
		q[2] += weight * x * z;
		q[3] += weight * x * d;
		q[4] += weight * y * y;
		q[5] += weight * y * z;
		q[6] += weight * y * d;
		q[7] += weight * z * z;
		q[8] += weight * z * d;
		q[9] += weight * d * d;
	}

	double error(int a, int b, int to) const {
		double total = 0.0;
		for (int pi = 0; pi < pose_count; pi++) {
			const Vector3 &p = at(pi, to);
			const double x = p.x, y = p.y, z = p.z;
			const double *qa = &quadrics[a * stride + pi * 10];
			const double *qb = &quadrics[b * stride + pi * 10];
			total += (qa[0] + qb[0]) * x * x + 2.0 * (qa[1] + qb[1]) * x * y + 2.0 * (qa[2] + qb[2]) * x * z + 2.0 * (qa[3] + qb[3]) * x + (qa[4] + qb[4]) * y * y + 2.0 * (qa[5] + qb[5]) * y * z + 2.0 * (qa[6] + qb[6]) * y + (qa[7] + qb[7]) * z * z + 2.0 * (qa[8] + qb[8]) * z + qa[9] + qb[9];
		}
		return total;
	}

	void swap(int a, int b) {
		std::swap(heap_cost[a], heap_cost[b]);
		for (int k = 0; k < 4; k++) {
			std::swap(heap_data[a * 4 + k], heap_data[b * 4 + k]);
		}
	}

	void push_edge(int a, int b) {
		const double to_b = error(a, b, b);
		const double to_a = error(a, b, a);
		const int from = to_b <= to_a ? a : b;
		const int to = to_b <= to_a ? b : a;
		const double c = MAX(0.0, MIN(to_a, to_b)) + 1e-9 * (double)at(0, a).distance_squared_to(at(0, b));
		int i = (int)heap_cost.size();
		heap_cost.push_back(c);
		heap_data.push_back(from);
		heap_data.push_back(to);
		heap_data.push_back(version[from]);
		heap_data.push_back(version[to]);
		while (i > 0) {
			const int parent = (i - 1) / 2;
			if (heap_cost[parent] <= heap_cost[i]) {
				break;
			}
			swap(i, parent);
			i = parent;
		}
	}

	void pop(int top[4]) {
		for (int k = 0; k < 4; k++) {
			top[k] = heap_data[k];
		}
		const int last = (int)heap_cost.size() - 1;
		swap(0, last);
		heap_cost.resize(last);
		heap_data.resize(last * 4);
		int i = 0;
		while (true) {
			const int l = i * 2 + 1;
			const int r = l + 1;
			int m = i;
			if (l < last && heap_cost[l] < heap_cost[m]) {
				m = l;
			}
			if (r < last && heap_cost[r] < heap_cost[m]) {
				m = r;
			}
			if (m == i) {
				break;
			}
			swap(i, m);
			i = m;
		}
	}
};

inline uint64_t edge_key(int a, int b) {
	return ((uint64_t)(uint32_t)MIN(a, b) << 32) | (uint32_t)MAX(a, b);
}

PackedInt32Array to_packed(const std::vector<int> &v) {
	PackedInt32Array out;
	out.resize(v.size());
	if (!v.empty()) {
		memcpy(out.ptrw(), v.data(), sizeof(int32_t) * v.size());
	}
	return out;
}

} // namespace

Dictionary MobCore::simplify(const PackedVector3Array &p_poses, int p_pose_count, const PackedInt32Array &p_wedge_pos, const PackedInt32Array &p_wedge_surf, const PackedInt32Array &p_island, const PackedVector2Array &p_uvs, const PackedInt32Array &p_tris, int p_target) const {
	Simplifier sm;
	sm.pose_count = MAX(1, p_pose_count);
	sm.point_count = p_poses.size() / sm.pose_count;
	sm.poses = p_poses.ptr();
	sm.stride = sm.pose_count * 10;
	const int point_count = sm.point_count;
	const int wedge_count = p_wedge_pos.size();
	ERR_FAIL_COND_V(p_wedge_surf.size() != wedge_count || p_island.size() != wedge_count || p_uvs.size() != wedge_count, Dictionary());

	std::vector<int> wedge_pos(p_wedge_pos.ptr(), p_wedge_pos.ptr() + wedge_count);
	std::vector<int> wedge_surf(p_wedge_surf.ptr(), p_wedge_surf.ptr() + wedge_count);
	std::vector<int> wedge_geo(wedge_count), wedge_att(wedge_count);
	for (int i = 0; i < wedge_count; i++) {
		wedge_geo[i] = i;
		wedge_att[i] = i;
	}
	const int32_t *island = p_island.ptr();
	const Vector2 *uvs = p_uvs.ptr();
	std::vector<int> tris(p_tris.ptr(), p_tris.ptr() + p_tris.size());
	const int tri_count = (int)tris.size() / 3;
	for (int i = 0; i < tri_count * 3; i++) {
		ERR_FAIL_INDEX_V(tris[i], wedge_count, Dictionary());
	}
	for (int i = 0; i < wedge_count; i++) {
		ERR_FAIL_INDEX_V(wedge_pos[i], point_count, Dictionary());
	}

	std::vector<uint8_t> alive(tri_count, 0);
	std::vector<std::vector<int>> point_tris(point_count);
	sm.quadrics.assign((size_t)point_count * sm.stride, 0.0);
	// Edges in the order they are first met, like a Dictionary.
	std::unordered_map<uint64_t, int> edge_at;
	std::vector<std::pair<int, int>> edges;
	std::vector<int> edge_use;
	int live = 0;
	for (int t = 0; t < tri_count; t++) {
		const int a = wedge_pos[tris[t * 3]];
		const int b = wedge_pos[tris[t * 3 + 1]];
		const int c = wedge_pos[tris[t * 3 + 2]];
		if (a == b || b == c || a == c) {
			continue;
		}
		alive[t] = 1;
		live++;
		for (int pi = 0; pi < sm.pose_count; pi++) {
			Vector3 n = (sm.at(pi, b) - sm.at(pi, a)).cross(sm.at(pi, c) - sm.at(pi, a));
			const real_t area = n.length();
			if (area > 0.0) {
				n /= area;
				const double d = (double)(-n.dot(sm.at(pi, a)));
				sm.add_plane(a * sm.stride + pi * 10, n, d, area);
				sm.add_plane(b * sm.stride + pi * 10, n, d, area);
				sm.add_plane(c * sm.stride + pi * 10, n, d, area);
			}
		}
		const int e[3][2] = { { a, b }, { b, c }, { c, a } };
		for (int k = 0; k < 3; k++) {
			point_tris[e[k][0]].push_back(t);
			const uint64_t key = edge_key(e[k][0], e[k][1]);
			auto found = edge_at.find(key);
			if (found == edge_at.end()) {
				edge_at[key] = (int)edges.size();
				edges.emplace_back(MIN(e[k][0], e[k][1]), MAX(e[k][0], e[k][1]));
				edge_use.push_back(1);
			} else {
				edge_use[found->second]++;
			}
		}
	}
	// Open borders.
	for (int t = 0; t < tri_count; t++) {
		if (!alive[t]) {
			continue;
		}
		const int ids[3] = { wedge_pos[tris[t * 3]], wedge_pos[tris[t * 3 + 1]], wedge_pos[tris[t * 3 + 2]] };
		for (int k = 0; k < 3; k++) {
			const int a = ids[k];
			const int b = ids[(k + 1) % 3];
			if (edge_use[edge_at[edge_key(a, b)]] != 1) {
				continue;
			}
			for (int pi = 0; pi < sm.pose_count; pi++) {
				const Vector3 n = (sm.at(pi, ids[1]) - sm.at(pi, ids[0])).cross(sm.at(pi, ids[2]) - sm.at(pi, ids[0])).normalized();
				const Vector3 edge = sm.at(pi, b) - sm.at(pi, a);
				const Vector3 side = edge.cross(n).normalized();
				const double weight = (double)edge.length_squared() * 10.0;
				const double d = (double)(-side.dot(sm.at(pi, a)));
				sm.add_plane(a * sm.stride + pi * 10, side, d, weight);
				sm.add_plane(b * sm.stride + pi * 10, side, d, weight);
			}
		}
	}

	sm.version.assign(point_count, 0);
	for (const std::pair<int, int> &e : edges) {
		sm.push_edge(e.first, e.second);
	}

	std::vector<int> dying, at_v;
	std::unordered_map<int, int> turn;
	std::unordered_set<int> pushed;
	while (live > p_target && !sm.heap_cost.empty()) {
		int top[4];
		sm.pop(top);
		const int u = top[0];
		const int v = top[1];
		if (sm.version[u] != top[2] || sm.version[v] != top[3]) {
			continue;
		}
		bool ok = true;
		dying.clear();
		for (int t : point_tris[u]) {
			if (!alive[t]) {
				continue;
			}
			int ids[3] = { wedge_pos[tris[t * 3]], wedge_pos[tris[t * 3 + 1]], wedge_pos[tris[t * 3 + 2]] };
			if (ids[0] == v || ids[1] == v || ids[2] == v) {
				dying.push_back(t);
				continue;
			}
			const Vector3 before = (sm.at(0, ids[1]) - sm.at(0, ids[0])).cross(sm.at(0, ids[2]) - sm.at(0, ids[0]));
			for (int k = 0; k < 3; k++) {
				if (ids[k] == u) {
					ids[k] = v;
					break;
				}
			}
			const Vector3 after = (sm.at(0, ids[1]) - sm.at(0, ids[0])).cross(sm.at(0, ids[2]) - sm.at(0, ids[0]));
			if ((double)before.dot(after) <= 0.05 * (double)before.length() * (double)after.length()) {
				ok = false;
				break;
			}
		}
		if (!ok || dying.empty()) {
			continue;
		}
		turn.clear();
		int first_turn = -2;
		bool has_first = false;
		for (int t : dying) {
			int wu = -1;
			int wv = -1;
			for (int k = 0; k < 3; k++) {
				const int w = tris[t * 3 + k];
				if (wedge_pos[w] == u) {
					wu = w;
				} else if (wedge_pos[w] == v) {
					wv = w;
				}
			}
			if (!has_first) {
				first_turn = wu;
				has_first = true;
			}
			turn[wu] = wv;
			alive[t] = 0;
			live--;
		}
		at_v.clear();
		for (int t : point_tris[v]) {
			if (alive[t]) {
				for (int k = 0; k < 3; k++) {
					const int w = tris[t * 3 + k];
					if (wedge_pos[w] == v && std::find(at_v.begin(), at_v.end(), w) == at_v.end()) {
						at_v.push_back(w);
					}
				}
			}
		}
		for (int t : point_tris[u]) {
			if (!alive[t]) {
				continue;
			}
			for (int k = 0; k < 3; k++) {
				const int w = tris[t * 3 + k];
				if (wedge_pos[w] != u) {
					continue;
				}
				auto known = turn.find(w);
				int to;
				if (known == turn.end()) {
					int best = -1;
					real_t best_d = 1e30f;
					for (int c : at_v) {
						if (wedge_surf[c] == wedge_surf[w] && island[wedge_att[c]] == island[wedge_att[w]]) {
							const real_t d = uvs[wedge_att[c]].distance_squared_to(uvs[wedge_att[w]]);
							if (d < best_d) {
								best_d = d;
								best = c;
							}
						}
					}
					if (best < 0) {
						best = (int)wedge_surf.size();
						wedge_surf.push_back(wedge_surf[w]);
						wedge_pos.push_back(v);
						wedge_geo.push_back(!at_v.empty() ? wedge_geo[at_v[0]] : wedge_geo[turn[first_turn]]);
						wedge_att.push_back(wedge_att[w]);
						at_v.push_back(best);
					}
					turn[w] = best;
					to = best;
				} else {
					to = known->second;
				}
				tris[t * 3 + k] = to;
			}
			point_tris[v].push_back(t);
		}
		for (int i = 0; i < sm.stride; i++) {
			sm.quadrics[v * sm.stride + i] += sm.quadrics[u * sm.stride + i];
		}
		sm.version[u] = -1;
		sm.version[v] += 1;
		pushed.clear();
		const std::vector<int> &around = point_tris[v];
		for (size_t i = 0; i < around.size(); i++) {
			const int t = around[i];
			if (!alive[t]) {
				continue;
			}
			for (int k = 0; k < 3; k++) {
				const int n = wedge_pos[tris[t * 3 + k]];
				if (n != v && pushed.insert(n).second) {
					sm.push_edge(v, n);
				}
			}
		}
	}

	PackedByteArray alive_out;
	alive_out.resize(tri_count);
	if (tri_count > 0) {
		memcpy(alive_out.ptrw(), alive.data(), tri_count);
	}
	Dictionary out;
	out["tris"] = to_packed(tris);
	out["alive"] = alive_out;
	out["wedge_surf"] = to_packed(wedge_surf);
	out["wedge_pos"] = to_packed(wedge_pos);
	out["wedge_geo"] = to_packed(wedge_geo);
	out["wedge_att"] = to_packed(wedge_att);
	return out;
}
