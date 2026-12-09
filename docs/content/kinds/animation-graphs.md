# Animation graphs

Animation graphs are `.animation_graph` text files in the content roots. A graph has:
- parameters that gameplay sets;
- the clips that it plays, each with the events at its times;
- a state machine whose states each play a clip or a blend of clips, with transitions that cross-fade between them;
- layers over the base state machine, each a state machine that poses part of the skeleton, by a mask of its joints, or adds its clips' motion;
- inverse kinematics goals, which turn the presented pose's legs, arms or head toward targets that gameplay gives.

Clips are the Animation sub-assets of models (see [Skins and animations](skins-and-animations.md#animations)). `just animation_graphs` runs `cook animation_graphs --cache build/<target>/content --config dev|release --root game=<content root> --root engine=lib/engine/content`. The daemon cooks graphs like any other kind (`tools/cook/animation_graphs.odin`).

An `Animator` plays a graph (see [Animation](../../animation/design.md#the-ecs)).

```
animation_graph 1
root_motion = "b_Root_00"
entry = idle

param speed float 0
param look trigger

clip survey = $3918fb8bad25fb7d58abb5d2a6f2cadd
clip walk = $dea303d3f0374a9e56b0bb58f4a85315
	event 0.2 footstep "left"
	event 0.55 footstep "right"
clip run = $cf6a8cd8cc1591bd3e6e09437d5754a1

node 1 state
	position = [0, 0]
	name = idle
	motion = survey
node 2 state
	name = move
	motion = @10.pose
	enter_event = started
node 10 blend_1d
	parameter = speed
	input.0 = walk
	at.0 = 0.4
	input.1 = run
	at.1 = 3
node 20 transition
	from = idle
	to = move
	when = speed > 0.1
	duration = 0.25
node 21 transition
	from = any
	to = idle
	when = look
	duration = 0.2
```

A layer adds a state machine over the base. This one plays the survey on the neck, the head and part of the upper spine, at the weight that gameplay sets:

```
mask head
	joint "b_Spine02_03" 0.4
	joint "b_RightUpperArm_06" 0
	joint "b_LeftUpperArm_09" 0
	joint "b_Neck_04"

layer head
	entry = gaze
	mask = head
	weight = 0

node 4 state
	name = gaze
	layer = head
	motion = survey
```

Inverse kinematics goals name the joints that they turn, and gameplay gives each its target ([Animation: Inverse kinematics](../../animation/design.md#inverse-kinematics)). These stand a hind foot on the ground, which moves the pelvis, and turn the head toward a point:

```
pelvis = "b_Hip_01"

ik hind_left foot
	root = "b_LeftLeg01_015"
	middle = "b_LeftLeg02_016"
	end = "b_LeftFoot01_017"
	foot_height = 0.09
ik head look_at
	joint = "b_Head_05"
	limit = 60
```

## The text

- **The first line** is `animation_graph 1`. A `#` starts a comment, except inside quotes.
- **`entry = <state>`** is the state that the base layer starts in, one without a `layer`. It is required.
- **`root_motion = "<joint>"`** names the joint whose motion the graph reports as root motion. Without it, the graph reports none.
- **`pelvis = "<joint>"`** names the joint that foot placement moves up and down. Without it, the feet's legs bend and the body stays.
- **Parameters.** `param <name> float [<default>]`, `param <name> bool [true|false]` and `param <name> trigger` declare at most `MAX_ANIMATION_GRAPH_PARAMETERS` (16) parameters. A float starts at 0 and a bool at false, unless a default is given. A trigger is set for the graph's next tick only, so it has no default.
- **Clips.** `clip <name> = $<guid>` names an Animation sub-asset. Each line indented under it is an event, `event <time> <name> [<argument>]...`, or its reference:
  - The time is in seconds from the clip's start.
  - The name is a word.
  - At most `MAX_ANIMATION_GRAPH_ARGS` (2) arguments follow, each a number or a quoted string.
  - The cooker orders a clip's events by their times.
  - `reference = <clip>` names the clip whose pose at time 0 an additive layer takes the clip's difference from. Without it, the difference is from the clip's own pose at time 0.
- **Masks.** `mask <name>` starts a mask. Each line indented under it is `joint "<joint>" [<weight>]`: a joint of the skin, and its weight from 0 to 1, or 1 without one. A joint takes the weight of the nearest joint at or above it that the mask names, or 0, so a joint named at 0 leaves its branch out of a named joint above it.
- **Layers.** `layer <name>` starts a layer over the base, with `<field> = <value>` lines indented under it. The layers are in the order of their blocks, the first over the base, at most `MAX_ANIMATION_GRAPH_LAYERS` (4) with the base:
  - `entry = <state>` is the state that the layer starts in, one of its own. It is required.
  - `blend = override` poses the joints of its mask over the layers below; `blend = additive` adds its clips' differences from their references. The default is `override`.
  - `weight = <number>`, from 0 to 1, is the weight that the layer starts at, which gameplay changes. The default is 1.
  - `mask = <mask>` names the joints that it changes. Without one, it changes every joint.
- **Inverse kinematics goals.** `ik <name> two_bone|look_at|foot` starts a goal, with `<field> = <value>` lines indented under it, at most `MAX_ANIMATION_GRAPH_IK` (8). Gameplay finds a goal by its name, and the goals are solved in the order of their blocks, the feet first. A joint is a name in quotes, and a goal names a joint once. A direction is `[x, y, z]` in the model's space, and not zero.

  | Goal | Field | Values | Default |
  |---|---|---|---|
  | `two_bone` | `root`, `middle`, `end` | Joints, each an ancestor of the next. | required |
  | | `pole` | The direction that the middle joint bends toward where the pose holds the chain straight and the target gives none. | `[0, 0, 1]` |
  | `foot` | `root`, `middle`, `end`, `pole` | As `two_bone`'s: the leg from the hip to the ankle. | as `two_bone`'s |
  | | `foot_height` | The end joint's least height over the ground, in meters, from 0. | 0 |
  | `look_at` | `joint` | The joint that turns. | required |
  | | `forward` | The direction that the joint looks along at rest. | `[0, 0, 1]` |
  | | `limit` | The largest turn from the pose, in degrees, from 0 to 180. | 180 |
- **Nodes.** `node <id> <kind>` starts a node, with an ID above 0 that no other node has. Its block is the `<field> = <value>` lines indented under it. Every node may have a `position`, where an editor draws it, which the cooker does not read.

| Node | Field | Values | Default |
|---|---|---|---|
| `state` | `name` | A word, unique among the states of every layer. `any` is not a state's name. | required |
| | `layer` | The layer that it is in. | the base |
| | `motion` | A clip's name, or `@<id>.pose` of a `blend_1d` node. | required |
| | `speed` | How fast the motion plays, from 0. | 1 |
| | `loop` | `true`, or `false` to hold at the end. | `true` |
| | `enter_event`, `exit_event` | A word: the event that the graph raises when it enters or leaves the state. | none |
| `blend_1d` | `parameter` | A float parameter. | required |
| | `input.<n>`, `at.<n>` | A clip's name, and the parameter's value where that clip plays alone. Between two values, the two clips blend. There are 2 to `MAX_ANIMATION_GRAPH_POINTS` (8) inputs, numbered from 0, and no two have the same value. | required |
| `transition` | `from` | A state, or `any` for every state of the `to` state's layer but the `to` state. | required |
| | `to` | A state other than `from`, in its layer. | required |
| | `when` | Conditions joined by `and`. A condition is one of:<br>- a trigger's name;<br>- a bool's name, or `!` and a bool's name;<br>- a float's name, then `>`, `<`, `==` or `!=`, then a number. | none |
| | `exit_time` | How many plays of the from state's motion pass before the transition can be taken. A transition from `any` has none. | none |
| | `duration` | The cross-fade, in seconds. | 0 |

A transition has a `when`, an `exit_time` or both, or it would be taken at every tick. A state's transitions are tried in the order of their lines, and then the transitions from `any` to its layer's states.

## The blob

An `Animation_Graph_Blob` (`lib/engine/asset/format/animation_graph.odin`) holds records:
- **Parameters**, each with its name and `animation_graph_hash` (FNV-1a, 32 bits) of the name, which gameplay finds it by.
- **Clips**, with their markers and their reference: the clip itself without a `reference`.
- **Events**, with their arguments.
- **States**, each with its motion's points.
- **Transitions**, grouped by their from state in the states' order. The transitions from `any` are last, from `first_any`, grouped by their layer.
- **Conditions.**
- **Layers**, the base first, with its entry, `NONE` for a mask, and a weight of 1. Each has its name's hash, its blend, its mask, its weight, and its runs of the states and of the transitions from `any`. A layer's states are together, in the layers' order.
- **Masks**, each with its run of **mask joints**: a joint's name and its weight. The skin's joints are not known to the cooker, so the game gives each joint its weight when it loads the graph.
- **Inverse kinematics goals**, an `Animation_Graph_Ik` each: its name and hash, its kind, the names of its three joints (a look-at's second and third are empty), its direction, its limit in radians and its foot height. The game finds the joints in the skin when it loads the graph. The blob also has the pelvis joint's name, or an empty one.

A state and a transition keep their node's ID, which an editor or a debugger names them by. The view checks every index between the records, and that a transition stays in its layer.

- **Problems** have their line. They include:
  - an unknown name;
  - a state, parameter, clip, layer, mask or inverse kinematics goal named twice, or a joint that a mask names twice;
  - two names with the same hash;
  - a condition that does not fit its parameter's kind;
  - a blend's inputs out of number;
  - a transition to its own state, or to a state of another layer, at its `to` line;
  - an entry that is not a state of its layer;
  - more layers than `MAX_ANIMATION_GRAPH_LAYERS`, or more goals than `MAX_ANIMATION_GRAPH_IK`;
  - a weight outside 0 to 1, or a blend other than `override` or `additive`;
  - an inverse kinematics goal without a joint that its kind has, with a field of another kind, with a joint that is not in quotes or that it names twice, with a direction that is not three numbers or is zero, with a limit outside 0 to 180, or with a foot height below 0.

  A graph with a problem keeps its old blob, so the running game keeps the last good version.
- **The cooker does not read the clips' blobs.** A marker past its clip's end, and a root motion joint, a mask's joint, a goal's joint or the pelvis that the skin does not have, are found when the game loads the graph. So is a goal's chain whose joints are not each an ancestor of the next.
- **The cache key** covers the cooker version, the layout, the source path, the source and the GUID. The graph depends on its clips.
- **The editor** opens a graph in the [animation graph editor](../../editor/animation-graph-editor.md#animation-graph-editor). It shows a clip's reference, and keeps the layers', masks' and inverse kinematics goals' blocks and the `pelvis` line as their text has them, but does not edit them. **New Animation Graph** makes one from a template: a speed parameter and one state, whose clip's GUID the author fills in.
