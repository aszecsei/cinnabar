# Animation

Skeletal animation on skinned meshes: the animation graph that poses a skeleton from clips, raises events, reports root motion and turns the pose toward inverse kinematics targets, in `lib/engine/anim/graph`, and the components and systems that run it in fixed ticks, in `lib/engine/anim`. Skins, clips and graphs are content: see [Content: Skins and animations](../content/kinds/skins-and-animations.md#skins-and-animations) and [Animation graphs](../content/kinds/animation-graphs.md#animation-graphs).

## Documents

| Document | What it covers |
|---|---|
| [Design](design.md) | What the graph does and does not do, the instance and its samples, ticks and presentation, transitions and fades, blends, layers, events, root motion, inverse kinematics and where its targets come from, and the components and systems that run graphs on entities. |

## Overview

| Package | Side | Responsibility |
|---|---|---|
| `lib/engine/anim/graph` | Game | The graph: from its blob, its clips, an instance and a tick's seconds, it gives the instance's next state, the tick's events and root motion, and the pose between two ticks, which its inverse kinematics solvers turn toward targets in the model's space. It imports nothing from the world, scripts or the renderer. |
| `lib/engine/anim` | Game | `Animator`, `Root_Motion`, `Ik_Targets` and `Joint_Attach`, the `animate` system in the `Fixed` stage, the events for systems and scripts, the poses that `Frame_Desc.skins` takes, and the joints' places for gameplay. |

The data flow: in a fixed tick, the graph moves each instance from its parameters and gives the tick's events and root motion. Gameplay writes inverse kinematics targets in the same tick, from physics queries or other entities. When a frame is presented, each instance's samples are posed between the last two ticks and blended, inverse kinematics turns the pose toward the targets between the last two ticks, and the renderer skins the mesh with the palette.

## References

- Unity, [*Animator Controller*](https://docs.unity3d.com/Manual/class-AnimatorController.html): parameters, triggers that a transition consumes, exit times, transitions from any state, and the freeze of an interrupted transition, which the state machine follows.
- Unreal Engine, [*Animation Notifies*](https://dev.epicgames.com/documentation/en-us/unreal-engine/animation-notifies-in-unreal-engine) and [*Root Motion*](https://dev.epicgames.com/documentation/en-us/unreal-engine/root-motion-in-unreal-engine): events at a clip's times, raised by the clip that weighs most, and root motion that the pose leaves out and gameplay applies.
- Guillaume Blanc, [ozz-animation](https://github.com/guillaumeblanc/ozz-animation): sampling and blending local poses by weight, with rotations on one side, before composing them.
- Glenn Fiedler, [*Fix Your Timestep!*](https://gafferongames.com/post/fix_your_timestep/): stepping in fixed ticks and presenting between the last two.
