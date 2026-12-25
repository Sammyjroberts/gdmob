# Direct mode: your own packer

Use this when your game already tracks, culls and sorts its characters in
native code (Rust, C++, C#) and only needs something to draw them. You keep
your packer; gdmob supplies the bake, the shader and the MultiMesh.

## Bake

```gdscript
var rig := MobBaker.bake(character_root, {
    "clips": PackedStringArray(["Idle", "Walk", "Run", "Jump"]),   # index order
    "variants": {"Knight_Helmet": 0, "Knight_Body": 0, "Rogue_Hood": 1},
})
ResourceSaver.save(rig, "res://crowd/character.res")
var lod1 := MobBaker.simplify_parts(rig, 0.0, [], 2800)   # triangles per variant
var lod2 := MobBaker.simplify_parts(rig, 0.0, [], 800)
```

Each variant (outfit) becomes one mesh, however many meshes the source
character has, so each bucket is one MultiMesh.

## Clip table

`rig.get_manifest()` returns plain data to hand to native code:

```
{ bone_count, texels_per_bone, rows, row_total, tex_width, tex_height, bones,
  clips: [{ index, name, start_row, frame_count, fps, looping, length }] }
```

A pose is a row of the bone texture: `start_row + frame`, with a fraction
for in-between frames. Row `start_row + frame_count` is a guard row (the
first frame again for a looping clip, the last frame otherwise), so reading
`row + 1` never needs a wrap. `rig.get_row(clip, frame)` does the same sum.

## Buffer

One `MobBatch` per variant and distance tier. Its instance count is fixed at
`capacity`; only the visible count changes.

```gdscript
var batch := MobBatch.new()
batch.rig = rig
batch.variant = outfit
batch.meshes = [lod1[outfit]] as Array[Mesh]   # leave empty for the full mesh
batch.capacity = 1024
batch.bounds = AABB(...)                       # culling box for the whole bucket
add_child(batch)
```

Write a standard MultiMesh buffer, 20 floats per character, and call
`batch.set_buffer(buffer, count)`, or upload it yourself to every RID in
`batch.get_multimesh_rids()`:

| floats | meaning |
|---|---|
| 0-11 | transform, three rows of a 3x4 matrix, relative to the batch |
| 12-15 | colour |
| 16 | row of the current pose |
| 17 | row of the pose it is fading from |
| 18 | weight of the pose it is fading from (0 = current pose only) |
| 19 | unused |

## Your own shader

The standard shaders are a starting point. In your own, keep `fragment()`
and replace the skinning:

```glsl
#define GDMOB_DIRECT
// far tier: #define GDMOB_INFLUENCES 2
// far tier: #define GDMOB_NO_INTERPOLATION
#include "res://addons/gdmob/shaders/gdmob_bat.gdshaderinc"

void vertex() {
    gdmob_skin(INSTANCE_CUSTOM, CUSTOM0, CUSTOM1, VERTEX, NORMAL, TANGENT, BINORMAL);
}
```

`MobBatch` binds `gdmob_bones` and `gdmob_layout` on every material. It only
swaps gdmob's own standard shaders for their far versions, so a custom far
shader is a second `.gdshader` whose material you put on the far meshes.

Crossfades are a linear mix of skinning matrices, so limbs shorten slightly
half way through a fade between very different poses. Keep fades short
(0.15 to 0.25 s).
