# SBCoop blob formats

The relay forwards `A` and `P` blobs without reading them (docs/PROTOCOL.md). Their formats belong
to the mod. Every blob is NUL-free text, because UE4SS's Lua string exports are not binary-safe.

## Appearance (`A`), `mod/SBCoop/Scripts/Appearance.lua`

One record per line, fields separated by `;`. Free text (names, paths) has `; , | \r \n` replaced by `_`.

```
v1
B;<track>;<meshPath>;<numBones>;<bone>,<bone>,...
C;<idx>;<SK|SM>;<parent>;<socket>;<meshPath>;<visible 0|1>;<x,y,z>;<pitch,yaw,roll>;<sx,sy,sz>;<follow>;<physicsAsset>;<shadow 0|1>
M;<idx>;<slot>;<materialPath>;<dynamic 0|1>
S;<idx>;<slot>;<param>;<value>
V;<idx>;<slot>;<param>;<r>,<g>,<b>,<a>
T;<idx>;<slot>;<param>;<texturePath>
R;<idx>;<c0><c1><c2>;<customDepth 0|1>;<stencil 0-255>
H;<idx>;<slot>,<slot>,...
Q;<idx>;<0|1>
```

- `B`: a skeleton streamed as pose track `<track>`. Track 0 is the body (ACharacter::Mesh). Other
  tracks are skinned parts that run their own animation instance and follow no other mesh (hair
  with its own physics AnimBP, for example). At most `Config.MaxTracks`.
- `C`: one visible part. `<parent>` is an earlier component's index, or `-1` for the body frame
  (the sender's body-mesh world transform). Location/rotation/scale are relative to the parent's
  `<socket>`. `<follow>` is the track that poses the part through master pose (`-1` = rigid, such as
  static meshes and weapons with their own small skeleton).
- `M`/`S`/`V`/`T`: material per slot. A dynamic material (MaterialInstanceDynamic) is sent as its
  asset parent plus the parameters set on it; the receiver recreates it.
- `R` (1.2.5): how the part is lit and marked, right after its `C` line: lighting channels as three
  0/1 digits (a light lights only parts sharing one of its channels), custom depth and its stencil.
  Sent only when not the engine default (`100;0;0`); receivers that do not know `R` skip it, as they
  skip every unknown record kind.
- `H` (1.2.6): material sections hidden at LOD 0 (`IsMaterialSectionShown(slot, 0)` false; the receiver
  calls `ShowMaterialSection(slot, 0, false, 0)`). Outfit mods show one variant of a piece this way.
- `Q` (1.2.6): `1` = the part's cloth simulation is off on the sender (`bDisableClothSimulation`).
- Runtime materials (anything under `/Engine/Transient`, or a subobject) are never sent by name: a
  material instance (dynamic, or made at runtime by a mod) goes as its asset parent with `dynamic = 1`
  plus the parameters set on it and on every runtime instance between (the nearest value wins).
- Since 1.2.6 every `S`/`V`/`T` line comes after all `C`/`M` lines, and the encoder stops adding them
  when the blob would pass 127 KiB (the relays refuse appearance blobs over 128 KiB).

Limits (decoder): 64 components, 64 slots (24 before 1.2.6), 96 parameters per material, 8 tracks,
4095 bones.

## Pose (`P`), `mod/SBCoop/Scripts/PoseMessage.lua`

```
1;<seq>;<lx>,<ly>,<lz>;<qx>,<qy>,<qz>,<qw>;<sx>,<sy>,<sz>;<track>=<trackText>;...[;c]
```

The transform is the sender's body-mesh world transform. Receivers render it one measured send
interval in the past, blending between buffered snapshots.

A last field `c` (since 1.2.15) says the sender is in one of the game's cutscenes: they send it
about four times a second with no tracks and the transform from before the cutscene, and
receivers hide them until a pose without it comes. Receivers older than 1.2.15 skip the field
(it is no `<track>=` field).

### Track text, `native/src/pose_codec.cpp`

```
('K' | 'D') <numBones> ':' entry*
entry := flag(1) index(2) [rot(8)] [trans(12)] [scale(9)]     base64url digits, MSB first
flag  := bit0 rotation, bit1 translation, bit2 scale
rot   := smallest-three quaternion: 2-bit dropped index + 3 x 15 bits
trans := 3 x 24 bits, 0.01 cm units, offset 2^23
scale := 3 x 18 bits, 1/1024 units, offset 2^17
```

`K` is a keyframe with every bone. `D` carries only bones that moved past the dead bands, relative to
the previous blob of the same track. A keyframe is sent every `Config.KeyframeSeconds`, when a
player joins, and after a dropped send. Receivers ignore deltas until their first keyframe.
