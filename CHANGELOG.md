# Changelog

## 0.5.0

- Equipment: the `equipment` bake option and `set_member_equipment()` /
  `set_member_look()`. A member wears the body and one item per slot; every
  item is one MultiMesh however items are combined. `MobBatch` has
  `equip_slot` and `equip_option`.
- Overlays: the `masks` bake option and `play_overlay()` / `stop_overlay()`
  play a second clip on part of the body (an upper body that reloads while
  the legs walk), layered in bone space like an engine does. Near tier only.
- Motion vectors that follow the animation: `animated_motion_vectors` on
  `MobCrowd`; direct mode has them without doing anything.
- The mesh simplifier's inner loop also lives in the native core and makes
  the same mesh as the GDScript one, about ten times faster.
- The member table has five texels per member (was three) and the native
  core has new methods, so update the binaries together with the scripts.
  Custom shaders only need the new include.

## 0.4.1

- Bone attachments: baked from a scene that is not in the tree (the bone is
  looked up by name), also when they sit elsewhere and point at the skeleton.
  Their vertices are stored at rest in model space on the bone's own slot, so
  no extra slot, sane bounds, and the simplifier sees them in place. Mirrored
  attachments (negative scale) are wound the right way.
- A mesh is left out of the bake when it or any node above it is hidden. This
  now holds for skinned meshes too, not only attachments.
- `MobRecorder.record()` steps and waits for you. `stop()` warns when no frame
  was taken (stepping without waiting for a frame).
- `MobBudget`: zoom counts (`reference_fov`), extra cameras such as a scope
  (`add_camera`), 10% `hysteresis` on tier limits, `offscreen_delay` before a
  character out of view is slowed, and the view test uses the whole body
  (`body_radius`), not one point.
- The default material keeps normal, roughness, metallic, occlusion and
  emission maps (new `*_maps` shader variants; plain materials stay on the
  cheap shaders).
- Removed the unused `gdmob_rotate()` from the shader include.

## 0.4.0

- `MobRecorder`: records a live skeleton (AnimationTree, blend spaces, IK and
  other skeleton modifiers) into clips the baker takes, cut to one loop.
- `animations` bake option: bake given clips instead of an AnimationPlayer's.
- Meshes on a `BoneAttachment3D` (hats, pouches, held items) are baked into
  the character. `attachments: false` turns it off; `exclude` leaves named
  meshes out; hidden meshes are skipped.

## 0.3.2

- Cheaper quaternion expansion in the skinning shader.
- The full suite (546 headless checks, 42 GPU comparisons) also passes on
  Windows with Godot 4.8 on Vulkan, native core included.

## 0.3.1

First public version.

- Bone animation textures on MultiMesh (`MobBaker`, `MobRig`, `MobCrowd`),
  quaternion or 3x4 matrix encoding, guard rows, two-clip crossfade.
- Bake-time check against true skinning on every surface, on frames and
  between them. Honours `Skeleton3D.motion_scale`. Half-float textures,
  switching to full float when a large character needs it.
- One mesh per variant, one surface per material (`merge`).
- Pose-aware simplifier for far meshes with exact triangle targets; never
  mixes UV islands.
- Cell or per-member culling, with an optional native core (C++).
- Promotion of the nearest members to real scenes.
- `MobBudget`: update-rate scheduler for real skeletons.
- `MobBatch`: direct mode for games with their own packer.
- Checks: headless suite and a GPU comparison against the engine's skinning,
  on a test mannequin and on two real characters.

Known gaps: no macOS, mobile or web binaries yet; one clip plus a crossfade per member (no
blend trees or masks).
