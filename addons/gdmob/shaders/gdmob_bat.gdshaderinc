// gdmob bone animation texture skinning.
//
// Include this in any spatial shader and call gdmob_skin() from vertex():
//
//     #include "res://addons/gdmob/shaders/gdmob_bat.gdshaderinc"
//     void vertex() {
//         gdmob_skin(INSTANCE_CUSTOM, CUSTOM0, CUSTOM1, VERTEX, NORMAL, TANGENT, BINORMAL);
//     }
//
// Define before the include to trade quality for speed:
//     GDMOB_INFLUENCES 1..4   bone influences per vertex (default 4)
//     GDMOB_NO_INTERPOLATION  snap to baked frames instead of blending them
//     GDMOB_NO_CROSSFADE      ignore the fading-out clip
//     GDMOB_DIRECT            rows come from INSTANCE_CUSTOM (see gdmob_skin)

#ifndef GDMOB_INFLUENCES
#define GDMOB_INFLUENCES 4
#endif

// Bone texture. Quaternion mode: two texels per bone per frame, (quat) then
// (translation, uniform scale). Affine mode: three texels, the rows of a 3x4
// matrix, for rigs with non-uniform or mirrored bone scale. Both draw the same
// thing; quaternion mode is a third smaller.
uniform sampler2D gdmob_bones : filter_nearest, repeat_disable;
// Member table: three texels per member, see MobCrowd.
uniform sampler2D gdmob_members : filter_nearest, repeat_disable;
// x = texels per frame block (bones * z), y = rows per block,
// z = texels per bone (2 = quaternion, 3 = affine).
uniform ivec3 gdmob_layout = ivec3(2, 1, 2);
// Crowd clock in seconds, set by MobCrowd every frame.
uniform float gdmob_time = 0.0;

const int GDMOB_MEMBERS_PER_ROW = 256;

vec3 gdmob_rotate(vec4 q, vec3 v) {
	return v + 2.0 * cross(q.xyz, cross(q.xyz, v) + q.w * v);
}

// A bone pose is the three rows of a 3x4 matrix. Quaternion texels are only
// compression: they are expanded to rows here, and everything after this point
// blends rows linearly. Blending quaternion and translation separately is wrong
// for these transforms, because they include the bind pose and so pivot on the
// model origin, not on the joint.
void gdmob_fetch(int slot, int frame, out vec4 a, out vec4 b, out vec4 c) {
	int block = frame / gdmob_layout.y;
	ivec2 p = ivec2(block * gdmob_layout.x + slot * gdmob_layout.z, frame - block * gdmob_layout.y);
	a = texelFetch(gdmob_bones, p, 0);
	b = texelFetch(gdmob_bones, p + ivec2(1, 0), 0);
	if (gdmob_layout.z == 3) {
		c = texelFetch(gdmob_bones, p + ivec2(2, 0), 0);
	} else {
		// Quaternion (a) and translation + uniform scale (b) to matrix rows.
		vec4 q = a;
		vec3 q2 = q.xyz * 2.0 * b.w;
		vec3 qx = q.x * q2;
		vec3 qy = q.y * q2;
		vec3 qw = q.w * q2;
		float qzz = q.z * q2.z;
		a = vec4(b.w - qy.y - qzz, qx.y - qw.z, qx.z + qw.y, b.x);
		c = vec4(qx.z - qw.y, qy.z + qw.x, b.w - qx.x - qy.y, b.z);
		b = vec4(qx.y + qw.z, b.w - qx.x - qzz, qy.z - qw.x, b.y);
	}
}

// clip = (first row, frame count, phase in frames at t0, frames per second).
// Returns a texture row with fraction; row + 1 is always valid because each
// clip is followed by a guard row.
float gdmob_row(vec4 clip, float elapsed, bool loop) {
	float n = clip.y;
	float p = clip.z + elapsed * clip.w;
	p = loop ? mod(p, n) : clamp(p, 0.0, n - 1.0);
	return clip.x + min(p, n - 0.0001);
}

// Adds weight * (pose of a slot at a row) to the rows in a, b, c.
void gdmob_pose(int slot, float row, float weight, inout vec4 a, inout vec4 b, inout vec4 c) {
	int f0 = int(row);
	vec4 a0;
	vec4 b0;
	vec4 c0;
	gdmob_fetch(slot, f0, a0, b0, c0);
#ifndef GDMOB_NO_INTERPOLATION
	float fr = row - float(f0);
	if (fr > 0.001) {
		vec4 a1;
		vec4 b1;
		vec4 c1;
		gdmob_fetch(slot, f0 + 1, a1, b1, c1);
		a0 = mix(a0, a1, fr);
		b0 = mix(b0, b1, fr);
		c0 = mix(c0, c1, fr);
	}
#endif
	a += weight * a0;
	b += weight * b0;
	c += weight * c0;
}

// custom: INSTANCE_CUSTOM of the MultiMesh.
//   Default: xy = member index split in two; the member table holds the state.
//   GDMOB_DIRECT: x = row of the current pose, y = row of the pose it fades
//   from, z = weight of y (0 = only x). The game computes rows itself with
//   MobRig.get_row(); no member table is read.
// indices / weights: CUSTOM0 / CUSTOM1 of a baked mesh, heaviest first.
void gdmob_skin(vec4 custom, vec4 indices, vec4 weights, inout vec3 vertex, inout vec3 normal, inout vec3 tangent, inout vec3 binormal) {
#ifdef GDMOB_DIRECT
	float row_a = custom.x;
	float row_b = custom.y;
	float fade = 1.0 - clamp(custom.z, 0.0, 1.0);
#else
	int member = int(custom.x + 0.5) + int(custom.y + 0.5) * 1024;
	ivec2 mp = ivec2((member % GDMOB_MEMBERS_PER_ROW) * 3, member / GDMOB_MEMBERS_PER_ROW);
	vec4 clip_a = texelFetch(gdmob_members, mp, 0);
	vec4 state = texelFetch(gdmob_members, mp + ivec2(2, 0), 0);
	// state = (t0, blend start, blend duration, flags: 1 = loop A, 2 = loop B)
	int flags = int(state.w + 0.5);
	float elapsed = gdmob_time - state.x;
	float row_a = gdmob_row(clip_a, elapsed, (flags & 1) != 0);
	float row_b = 0.0;
	float fade = 1.0;
#ifndef GDMOB_NO_CROSSFADE
	if (state.z > 0.0) {
		fade = clamp((gdmob_time - state.y) / state.z, 0.0, 1.0);
		fade = fade * fade * (3.0 - 2.0 * fade);
	}
	if (fade < 1.0) {
		vec4 clip_b = texelFetch(gdmob_members, mp + ivec2(1, 0), 0);
		row_b = gdmob_row(clip_b, elapsed, (flags & 2) != 0);
	}
#endif
#endif

	// Linear blend skinning: one weighted sum of matrices over influences,
	// frames and both clips, applied once.
	vec4 ra = vec4(0.0);
	vec4 rb = vec4(0.0);
	vec4 rc = vec4(0.0);
	float total = 0.0;
	for (int i = 0; i < GDMOB_INFLUENCES; i++) {
		float w = weights[i];
		if (w <= 0.0) {
			continue;
		}
		int slot = int(indices[i] + 0.5);
		gdmob_pose(slot, row_a, w * fade, ra, rb, rc);
#ifndef GDMOB_NO_CROSSFADE
		if (fade < 1.0) {
			gdmob_pose(slot, row_b, w * (1.0 - fade), ra, rb, rc);
		}
#endif
		total += w;
	}
	if (total > 0.0) {
		// The rows are weighted sums, translation included, so the vertex is
		// a plain point here; dividing by the total makes up for influences
		// that GDMOB_INFLUENCES left out.
		vec4 h = vec4(vertex, 1.0);
		vertex = vec3(dot(ra, h), dot(rb, h), dot(rc, h)) / total;
		normal = normalize(vec3(dot(ra.xyz, normal), dot(rb.xyz, normal), dot(rc.xyz, normal)) + vec3(0.0, 1e-6, 0.0));
		tangent = normalize(vec3(dot(ra.xyz, tangent), dot(rb.xyz, tangent), dot(rc.xyz, tangent)) + vec3(1e-6, 0.0, 0.0));
		binormal = normalize(vec3(dot(ra.xyz, binormal), dot(rb.xyz, binormal), dot(rc.xyz, binormal)) + vec3(0.0, 0.0, 1e-6));
	}
}
