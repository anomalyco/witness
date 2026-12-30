# `.witness` recording format 2.1

A recording is a directory with the `.witness` extension. Paths below are relative to its root. A bundle can contain a take, a scan, or just one or more supporting captures. Inspect `info.json` and check which files exist before opening a stream.

## Identification and compatibility

The root `info.json` identifies the format. Version 2.1 uses an integer major version and a separate minor version:

```json
{
  "format": "witness",
  "version": 2,
  "schema_minor": 1,
  "app_version": "2.0"
}
```

`app_version` identifies the writer. Readers should accept unknown fields and missing optional sidecars. Writers must preserve existing JSON field types, omit absent optional values, and use finite numbers. The `main` field is `"phone front"`, `"phone back"`, `"other camera"`, or `""`. When present, `main_video` gives the relative movie path.

- `bundle_id` is a UUID. `date`, `mode`, `parts`, `seconds`, `take_seconds`, `scan` and `scan_shares_space` describe the recording and how its parts relate.
- `health` is `CLEAN`, `WARN` or `DROPS`. `health_issues`, `drops_by_stream` and `recovered` describe recording problems and recovery.
- `storage_kind` is `internal` or `external`. `is_simulated: true` identifies synthetic data. Optional `title` (user-assigned display name), `flagged`, `notes`, `sun`, `slate`, `script_id`, `script_title` and `script_take_number` carry library, production and script-project metadata.
- Presence flags include `has_hdri`, `has_ir`, `has_clean_plate`, `has_survey`, `has_object_scan`, `has_room_plan` and `has_face_scan`. Only earlier versions wrote `has_room_tone`.

`journal.jsonl` is an append-only recovery log. Its events include `begin`, `part_start`, `checkpoint`, `marker`, `drop`, `part_end`, `finalize_start` and `committed`. The optional `manifest.sha256.json` contains `schema: 1`, `created_at`, `total_bytes` and `files` entries with `path`, `bytes` and `sha256`. It excludes itself, `.DS_Store` and unfinished `.part` files.

## Time and coordinates

Capture times `t` and `t_host` are in seconds on the host clock unless a stream specifies otherwise. `clock_sync.json` describes the mapping from `canonical_clock: "mach_absolute_time_cmclock_host"` to wall time. For a host time `t`, the corresponding Unix time is approximately `wall_clock_unix_start_s + (t - wall_clock_host_start_s)`. `wall_clock_bracket_s` describes the sampling interval. The report can include `mach_continuous_minus_absolute_s`, `ar_minus_host_s`, timecode, `ntp` (`server`, `offset_s`, `rtt_s`, `stratum`) and synchronization anchors (`t_host`, `t_sync`, `offset_s`, `relative_rate`).

AR poses, survey points and room meshes use a right-handed, Y-up frame in metres. The camera looks along local −Z with +Y up. Pose matrices map camera to world; `mRC` denotes row R, column C, serialized by column. Motion sensor axes point right (+X), toward the top of the phone (+Y) and out of the screen (+Z). `attitude.csv` stores the phone-to-world quaternion, scalar first, with a vertical Z axis and arbitrary initial heading.

## CSV streams

Each file starts with its header. Every row has exactly the header's field count and ends in a newline, including the last row. Fields cannot contain commas or line breaks; writers replace embedded commas with semicolons. Quoting does not escape separators. Numeric values must be finite. The following column orders are fixed.

| Path | Header |
| --- | --- |
| `attitude.csv` | `t,qw,qx,qy,qz,gravity_x,gravity_y,gravity_z,user_x,user_y,user_z,rate_x,rate_y,rate_z` |
| `imu.csv` | `t,sensor,x,y,z` |
| `height.csv` | `t,relative_m,pressure_kpa` |
| `take/frames.csv` | `camera,frame,t,exposure,iso,lens,fx,fy,cx,cy,iso_exact,wb_red,wb_green,wb_blue` |
| `take/face_depth.csv`, `take/room_depth.csv`, `scan/room_depth*.csv` | `frame,t,offset,bytes,width,height,type` |
| `take/ride.csv` | `t,travel_m,speed_mps,doors,level,headroom` |
| `scan/path.csv`, `take/path.csv` | `frame,t,m00,m10,m20,m30,m01,m11,m21,m31,m02,m12,m22,m32,m03,m13,m23,m33,fx,fy,cx,cy,exposure,exposure_offset,tracking,light_lumen,light_kelvin,iso` |

`attitude.csv` is nominally 100 Hz. In `imu.csv`, `g` denotes angular velocity in rad/s, `a` acceleration in G and `m` magnetic field in µT. `height.csv` preserves the cumulative relative height offset when a scan follows a take. `camera` is `face`, `room` or `back`.

`scan/face.csv` and `scan/face/face.csv` have 73 columns: `face,t`, the 16 matrix elements in `path.csv` order, `look_x,look_y,look_z`, then the 52 blendshape coefficients in header order.

### Additional streams in 2.1

`take/frames_v2.csv` preserves raw presentation timestamps, timing, intrinsics, exposure and color information without extending `frames.csv`:

```text
camera,written_frame,seq,t_host,t_raw_pts,pts_value,pts_timescale,duration_s,t_callback_host,exposure_s,iso_exact,aperture,lens_pos,focus_dist_m,focus_dist_src,wb_r,wb_g,wb_b,cct_k,tint,ev_offset,fx,fy,cx,cy,stab_mode,ae_locked,awb_locked,af_locked,exp_shifted,readout_s,readout_axis,readout_sign,color_space,range,timecode
```

| Path | Header |
| --- | --- |
| `events.csv` | `t_host,kind,label,value` |
| `take/drops.csv`, `scan/drops.csv` | `stream,t_host,t_raw_pts,expected_seq,kind,reason,reason_info,gap_frames` |
| `scan/lighting.csv` | `t_host,ambient_lm,cct_k,grain_intensity,dir_x,dir_y,dir_z,dir_intensity` |
| `survey/points.csv` | `id,label,kind,x,y,z,t_host,confidence` |
| `slate/events.csv` | `t_host_scheduled,t_host_flash_presented,t_host_audio_peak,output_latency_s,kind,timecode,scene,shot,take` |
| `sensors/telemetry.csv` | `t_host,thermal,pressure,battery,charging,free_bytes,write_mbps,buffer_pressure,drops_total,hw_cost,pressure_cost` |
| `sensors/attitude_heading.csv` | `t_host,true_heading_deg,magnetic_heading_deg,accuracy_deg,lat,lon,alt_m,horiz_acc_m` |
| `sensors/altitude_abs.csv` | `t_host,altitude_m,accuracy_m,precision_m` |

`free_bytes` matches the value the app displays and may be an estimate between exact readings taken at least every 10 seconds.

## Video and depth

Movies are named for their streams: `take/face.mov`, `take/room.mov` and `take/back.mov`. Match each movie's samples in order to the rows for its camera in `take/frames.csv`. Movies use a single format description, two-second fragments and a timescale of 1,000,000 for movie and video media. HEVC frame reordering is disabled. Pixels retain sensor orientation; use the track's preferred transform or `rotation_in_file` for display. A live-tracked rear take can include `take/path.csv` and `take/room.obj`.

`take/info.json` uses `clock_domain: "host_mach_absolute"` and `camera_clock_shift: [0.0, 0.0]` because frame and depth times are already converted. `raw_camera_clock_shift` retains the original start and end offsets. Other fields include `stream_stats`, `drops_by_stream`, `drop_summary`, `exposure_shifts` and `timecode_start`.

For each camera in `cameras`, `log` is `true` for **both** Apple Log and Apple Log 2. Use `color_space` to distinguish `apple_log`, `apple_log_2`, `hlg_bt2020`, `p3_d65` and `rec709`. HLG uses the `arib-std-b67` transfer tag. Camera metadata can also specify primaries, transfer, YCbCr matrix, range, pixel format, chroma subsampling, bit depth, stabilization, exposure locks, lens and rolling-shutter readout, first and last timestamps, and written, expected and dropped frame counts.

Each depth CSV indexes a matching `.bin`. Read `bytes` bytes starting at byte `offset` and decode **one independent LZFSE stream** including its `bvx$` trailer. The result is `width × height` tightly packed samples in unrotated sensor order, without row padding.

- `take/face_depth.bin` and `take/room_depth.bin`: `f16`, two bytes per pixel, metres.
- `scan/room_depth.bin`: `f32`, four bytes per pixel, metres.
- `scan/room_depth_confidence.bin`: `u8`, one byte per pixel, values 0, 1 or 2.

`lenses.json` and `*_depth_camera.json` carry calibration data: `fx`, `fy`, `cx`, `cy`, `reference`, `pixel_mm`, distortion and undistortion tables, distortion center, `extrinsic_columns` (four columns of three values, translation in millimetres) and readout information.

## Optional captures

- **Audio:** The lead movie's first audio stream carries 48 kHz, 24-bit LPCM when recorded. For `other camera`, look in `take/room.mov`. The sync sweep runs linearly from 1 to 6 kHz over 0.35 seconds with 10 ms fades. `audio/info.json` describes the route, channel roles, levels, timing, distinctness and sync events. Audio files include `front.wav`, `back.wav`, `stereo.wav`, `external.wav` or multichannel CAF, and `foa_4ch.caf` (four channels, ACN/SN3D). Wild tracks use `wild_<nn>_<slug>.wav` with `wild_tracks.json`, and impulse responses use `ir_clap_<nn>.*`. Only earlier versions wrote `audio/room_tone.wav` and `audio/room_tone.json`.
- **Scan:** `scan/room.obj` and `take/room.obj` use the same space as the corresponding path and end with a newline. Other representations include `room_colored.ply` (binary little-endian with normals, RGB, confidence and class), `room.glb` and `room.usdz`. `scan/keyframes/` contains images and `keyframes.json`. `scan/world.arexperience` stores an AR world map. `scan/roomplan/` holds room models and JSON, `scan/object/` holds source images and reconstruction, and `scan/face/` can include `face_topology.json`, `face_vertices.f32` (three floats per vertex), `neutral.obj` and `info.json`.
- **Lighting:** `hdri/env.exr` is a linear half-float, 2:1 equirectangular OpenEXR image. `env.hdr` uses Radiance RGBE. Other files include `env_preview.png`, `probe.exr` or `probe.hdr`, `coverage.json`, `sh_lighting.json`, and source exposures with `brackets.json` under `brackets/`. `plates/` contains numbered clean plates, charts and metadata.
- **Production metadata:** `survey/points.json` carries survey points and optional `camera_height_m`. `slate/slate.json` describes the slate, and optional `slate/script.json` stores a snapshot of the linked script as read (see [SCRIPTS.md](SCRIPTS.md)). `metadata/` can contain `acam.json`, `sun.json`, `flicker.json` and `calibration_v2.json`. `take/practical_light.json` describes practical lighting. `take/said.json` is optional for scripted or transcribed dialogue.
