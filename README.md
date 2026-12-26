# gdmob

Crowd animation for Godot 4. Draw thousands of animated characters, keep real
AnimationTree bodies only where they matter, and spend a fixed slice of each
frame on the rest.

Status: 0.5.0, early. Everything works in GDScript and shaders alone, so it
runs on every platform and all three renderers with nothing to compile. An
optional native core (C++, Windows and Linux binaries included) makes large
moving crowds cheap.

## Why

Godot's cost with many characters is on the CPU. Every `Skeleton3D` sends one
call per bone per frame to the renderer, skinned meshes are never instanced,
and the animation mixer runs on one thread. gdmob goes around that with
three pieces that work together or alone:

| Piece | What it does | Keeps |
|---|---|---|
| `MobBudget` | Updates real skeletons every frame near the camera and every Nth frame farther away, staggered, under a millisecond budget | Everything: AnimationTree, IK, ragdoll |
| `MobCrowd` | Draws members from a baked bone texture on MultiMesh, with crossfades, tints, culling cells and a cheaper far tier | Bone attachments, events from the CPU clock |
| Heroes | Swaps the members nearest the camera for a real scene at the same clip and phase, and back | Everything, for a capped few |

A member has one animation state (clip, phase, speed) that every tier reads,
so moving between tiers does not pop.

## Install

Copy `addons/gdmob` into your project and enable **gdmob** under
Project > Project Settings > Plugins. Needs Godot 4.5 or later.

## Use

### Throttle the skeletons you already have

Nothing to bake. Add a `MobBudget` node and register each character:

```gdscript
@onready var budget: MobBudget = $MobBudget

func _on_enemy_spawned(enemy: Node3D) -> void:
    budget.register(enemy.get_node("AnimationTree"), enemy, enemy.get_node("Skeleton3D"))
```

`budget.set_forced_interval(tree, 1)` pins a character to every frame (in a
fight, in a cutscene). `budget.set_significance(tree, 0.25)` treats it as four
times closer.

Distance is measured the way the player sees it. A zoomed camera (a scope,
aiming down sights) makes a far character count as near by the same factor,
so a target filling a 10x scope animates as smoothly as one 10 times closer.
If the scope is drawn by its own camera in a SubViewport, tell the budget
about it with `budget.add_camera(scope_camera)` while it is up, and
`remove_camera` when it is put away. A character is on screen while any part
of its body is in any of the cameras, it is slowed for being out of view only
after `offscreen_delay` frames, and it changes to a slower distance tier only
once it is 10% past the limit (`hysteresis`), so nothing flickers between
rates on a tier line.

### Draw a crowd

Bake any character scene (an imported glTF works as is): select its root and
run Project > Tools > Bake gdmob Rig, or in code:

```gdscript
var rig := MobBaker.bake(character_root)   # Skeleton3D + meshes + AnimationPlayer
ResourceSaver.save(rig, "res://soldier.res")
```

Then add a `MobCrowd`, give it the rig, and add members:

```gdscript
var id := crowd.add_member(Transform3D(Basis(), position), &"walk")
crowd.set_member_transform(id, new_transform)   # when it moves
crowd.play(id, &"run", 0.25)                    # crossfade over 0.25 s
crowd.set_member_color(id, Color.RED)
var hand := crowd.get_member_transform(id) * crowd.get_bone_pose(id, "hand_r")
```

Members that do not move or change clip cost no CPU: the GPU plays the clip.
Because each member runs on its own clock, a far player that the server only
updates a few times a second still animates at full frame rate.

Outfits and body types are variants. Tag meshes at bake time and pick one per
member; each variant draws in its own MultiMesh:

```gdscript
var rig := MobBaker.bake(root, {"variants": {"Knight": 0, "Mage": 1}})
crowd.add_member(xform, &"idle", 0.0, Color.WHITE, 1)   # a mage
```

### Crowds where everyone moves

Set `culling` to **Per member**. Every member is tested against the camera
each frame, sorted into near and far buckets by its own distance, and
uploaded in one go. Feed positions in bulk:

```gdscript
crowd.set_member_transforms(ids, packed)   # 12 floats per id, MultiMesh row layout
```

With the native core present this costs about 0.6 ms for 10,000 members.
Without it the same code runs in GDScript (about 1.8 ms per 1,000).

### Your own packer

Games that already track and cull characters natively can skip `MobCrowd`
and write MultiMesh buffers straight into a `MobBatch`:
`(row_a, row_b, weight_b)` in the custom data, rows from `rig.get_row()` or
`rig.get_manifest()`. See `docs/direct-mode.md`.

### Lighter meshes for the far tier

```gdscript
MobBaker.make_far_parts(rig, 0.3)        # keep about 30% of the triangles
MobBaker.make_far_parts(rig, 0.0, 820)   # or exactly 820 triangles per mesh
```

gdmob has its own simplifier (quadric error edge collapse). It works on
positions, so the split vertices along hard edges, UV seams and material
borders do not stop it, and it measures error in poses from the baked clips
as well as the bind pose, so joints keep the loops they bend with.

### Characters driven by an AnimationTree

`MobBaker` reads the clips of an AnimationPlayer. When the motion you want
only exists as the output of an AnimationTree, blend spaces or IK, record it:

```gdscript
var rec := MobRecorder.new(skeleton)
rec.start("walk")
for i in 90:
    await get_tree().process_frame       # the game animates the character
rec.stop(true)                           # true: cut to one loop
var rig := MobBaker.bake(character, {"animations": rec.animations})
```

Step the character at 30 fps while recording (one skeleton update is one
frame). A skeleton only finishes updating at the end of a frame, so a loop
that calls `advance()` many times without an `await` between them records
nothing (`stop()` warns and returns null). To step an AnimationTree yourself,
let the recorder do the stepping and the waiting:

```gdscript
tree.callback_mode_process = AnimationMixer.ANIMATION_CALLBACK_MODE_PROCESS_MANUAL
await rec.record("walk", 90, tree.advance, true)
```

Meshes that hang from a `BoneAttachment3D`, such as hats, pouches or a held
weapon, are baked into the character as well, whether the scene is in the
tree or not. A mesh is left out when it, or any node above it inside the
character, is hidden.

### Materials

A mesh with its own `ShaderMaterial` keeps it. Any other material becomes a
standard gdmob material: colour, albedo map, roughness and metallic, and when
the source has them, its normal, roughness, metallic, ambient occlusion and
emission maps (`StandardMaterial3D` or `ORMMaterial3D`). The far tier keeps
the roughness, metallic and emission maps and drops the normal map and
occlusion. Transparency, UV scale and detail maps are not carried over; use
your own shader for those.

### Characters made of many meshes

A character exported as six or nine separate meshes is merged at bake time
into one mesh per variant (one surface per material), so each outfit is one
MultiMesh. Tag meshes with `"variants": {"HatA": 0, "HatB": 1}`; untagged
meshes are worn by every variant. `"merge": false` keeps the meshes apart.

### Characters dressed from parts

For a game where every character wears a different mix of gear, bake with
`equipment` instead of `variants`:

```gdscript
var rig := MobBaker.bake(character, {"equipment": {
    "head": ["Cap", "Helmet"],
    "torso": ["Vest", ["Coat", "CoatBelt"]],   # an item can be several meshes
    "legs": ["Jeans", "Shorts"],
}})
var id := crowd.add_member(xform, &"idle")
crowd.set_member_equipment(id, &"head", 1)    # the helmet; -1 wears nothing
crowd.set_member_look(id, PackedInt32Array([1, 0, 1]))
```

Unlisted meshes are the body. Every item is one mesh in one MultiMesh, and a
member is an instance in the body's and in one item's per slot, so 4 slots
of 5 items cost at most 21 draws per cell, not one per combination (625).
They all read the one bone texture. With `MobBatch`, run one batch per item
(`equip_slot`, `equip_option`) and write the wearers into it.

### A second clip on part of the body

Name the body parts at bake time and play a clip on one of them over the
main clip:

```gdscript
var rig := MobBaker.bake(character, {"masks": {"upper": ["Spine"]}})
crowd.play(id, &"walk")
crowd.play_overlay(id, &"reload", &"upper")   # legs keep walking
crowd.stop_overlay(id)
```

A mask is a bone and everything below it. The masked bones take the overlay
clip's pose relative to the bone above the mask, the way an engine layers
animations, so the upper body stays attached and rides the walk's hips.
`get_bone_pose()` follows it, so a held weapon does too. A Dictionary of
bone to weight (`{"Spine": 0.5, "Chest": 1.0}`) feathers the join. The far
tier ignores overlays, and direct mode has none.

### Real bodies up close

Set `hero_scene` on the crowd to a scene with the same clip names. The
`hero_count` nearest members within `hero_distance` become that scene and go
back to the crowd when the camera leaves. Connect `member_promoted` and
`member_demoted` to attach your own logic. Games that manage their own bodies
can call `set_member_hidden(id, true)` instead.

### Your own shader

```glsl
shader_type spatial;
#include "res://addons/gdmob/shaders/gdmob_bat.gdshaderinc"
void vertex() {
    gdmob_skin(INSTANCE_CUSTOM, CUSTOM0, CUSTOM1, VERTEX, NORMAL, TANGENT, BINORMAL);
}
```

`#define GDMOB_INFLUENCES 2`, `GDMOB_NO_INTERPOLATION` and
`GDMOB_NO_CROSSFADE` before the include make a cheaper far-tier variant.
`GDMOB_DIRECT` reads pose rows from the instance data.

## How it works

- **Bake.** Each clip is sampled at 30 fps. For every bone the baker stores
  the model-space skinning transform (bind pose included) as a quaternion and
  a translation plus uniform scale: two half-float texels per bone per frame.
  The size is bones x frames, whatever the vertex count, and one texture
  serves every mesh on the rig. Each clip is followed by a guard row, so the
  shader reads frame + 1 without wrapping. Rigs with non-uniform or mirrored bone scale
  are baked as 3x4 matrix rows instead (three texels), chosen automatically.
  The rig is saved as a `.res` with the image inside, so the import pipeline
  never touches it. Every bake ends with a gate: vertices from every surface,
  skinned from the texture on frames and between them, must land within 5 mm
  of the true skinning or the bake fails. Meshes get bone indices and weights in
  `CUSTOM0` and `CUSTOM1`.
- **Draw.** One MultiMesh per culling cell and mesh part. The vertex shader
  reads the member's state from a small table texture, finds the two frames,
  blends them, and crossfades from the previous clip. Blending is always a
  linear mix of skinning matrices (quaternion texels are expanded first):
  these transforms include the bind pose, so mixing their rotation and
  translation separately would throw limbs about. All reads are
  `texelFetch`, so filtering, mipmaps and sRGB cannot corrupt the data.
- **Cull and tier.** A MultiMesh is culled as one object, so members are
  bucketed into cells; the engine frustum-culls cells and switches them to the
  far tier by distance.
- **Budget.** Modelled on Unreal's Animation Budget Allocator: measured cost,
  distance and on-screen tiers, staggered updates, and pressure that slows far
  characters first when over budget. Skipped time is carried, not lost.

## Current limits

- Bones a clip does not animate take the RESET pose, else the rest pose.
- No blend trees on crowd members: one clip plus a crossfade, and one
  masked overlay clip. A new overlay replaces the old one without a blend.
- Motion vectors follow the baked animation in direct mode (set the buffer
  every frame) and, with `animated_motion_vectors` on, in `MobCrowd`. Off by
  default there, because with cell culling it uploads every cell each frame.
- Native binaries are built for Windows and Linux x86_64 only so far. Other
  platforms use the GDScript path, which does the same things slower
  (simplifying a mesh takes about ten times as long).
- Per member culling drops members outside the view, so a shadow whose
  caster is more than `cull_margin` outside the view disappears.
- The standard materials are opaque and ignore UV scale and offset; use your
  own fragment shader with the include for anything more.
- Blend shapes are not baked.

## Measurements

CPU main-thread time per frame, headless on a 4-core cloud VM, 11-bone test
character. These are script and animation costs only; no GPU was involved.

| Scene | ms per frame |
|---|---:|
| 1,000 real skeletons with AnimationPlayer | 13.0 |
| 1,000 real skeletons under `MobBudget` (1 ms budget, settled) | 4.8 |
| 1,000 crowd members, standing | 0.3 |
| 1,000 crowd members, all moving every frame | 1.7 |
| 10,000 crowd members, standing | 0.9 |
| 10,000 crowd members, cells, all moved one by one from GDScript | 30 |
| 10,000 crowd members, per member culling, native core (cull, sort, upload) | 0.6 |
| 10,000 crowd members, per member culling, GDScript packer | 25 |

Not yet measured: GPU cost on real hardware. Run the benchmark yourself:

```
godot --path . -- --mode=gdmob --count=5000 --frames=300
godot --path . -- --mode=skeletons --count=1000 --frames=300
```

## Build and test

To build the native core: `cd native && scons platform=windows
target=template_release` (or `platform=linux`), with godot-cpp branch 4.5 at
`native/godot-cpp` or `GODOT_CPP=/path`.

`GODOT=/path/to/godot tools/check.sh` runs the headless suite (bake accuracy
against the engine's own skinning, crowd bookkeeping, clock, heroes, budget)
and a GPU check that draws a real skinned character and a crowd member at the
same pose and compares the pictures, on the test mannequin and on two real
characters (see `tests/assets/README.md` for their licences).

## Roadmap

1. Native binaries for macOS, Android, iOS and Web, built in CI; the core
   compiled as an engine module for console ports.
2. Per-bone masks (upper and lower body clips), additive aim offsets.
3. Ragdoll seeding from the baked pose and velocity.
4. Import-time baking, impostors.
5. Vertex animation textures for cloth and simulations (OpenVAT import).
6. Caps for very large scenes: most members drawn, most full-quality members.

## License

MIT.
