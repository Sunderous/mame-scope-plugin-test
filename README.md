# lightgun_scope

MAME Lua plugin that streams a 240x240 RGB565 crop of the emulated screen,
centered on the player-1 lightgun (fallback: mouse, then trackball)
crosshair, to an external 240x240 display.

It is a **drop-in replacement for the Unity sender** that previously fed
`unity_bridge.py`: a TCP *client* connecting to `127.0.0.1:5005` that sends
complete 115216-byte frames (16-byte header + 115200-byte RGB565 payload).
`unity_bridge.py` is unmodified and keeps forwarding the payload over USB to
an ESP32-P4 display.

---

## 1. System architecture

```
+----------------+   screen:pixels()    +--------------------+
| MAME emulation |<--u32 RGBA buffer----|  lightgun_scope    |
|  (game screen) |   (full visible area)|  Lua plugin        |
+----------------+                      |  - lightgun X/Y    |
                                        |  - 240x240 crop    |
                                        |  - RGB565 convert  |
                                        |  - TCP client      |
                                        +--------------------+
                                                 |
                                    TCP 127.0.0.1:5005
                                   (115216 bytes/frame)
                                                 |
                                        +--------------------+
                                        | unity_bridge.py    |
                                        |  TCP server        |
                                        |  -> USB bulk EP    |
                                        +--------------------+
                                                 |
                                                 USB
                                                 v
                                        +--------------------+
                                        | ESP32-P4 240x240   |
                                        | display (external) |
                                        +--------------------+
```

Data flow per emulated video frame:

1. `screen:pixels()` grabs the full visible screen area as a binary string
   of 32-bit pixels (0xAARRGGBB, host-endian).
2. The lightgun (or mouse/trackball) analog port values are read and mapped
   to a screen pixel coordinate using MAME's own crosshair math.
3. A 240x240 window centered on that point is cropped out of the buffer
   (clamped at screen edges; black-padded if the screen is smaller).
4. Pixels are converted to RGB565 little-endian, prefixed with a 16-byte
   header, and written to the socket in one `write()` call.

---

## 2. Repository layout

```
tom-scope-test/
├── README.md                         # this file
├── unity_bridge.py                   # UNCHANGED receiver: TCP -> USB bridge
├── plugins/
│   └── lightgun_scope/
│       ├── plugin.json               # MAME plugin manifest (schema-valid)
│       └── init.lua                  # the plugin (593 lines, fully commented)
└── tests/
    ├── lightgun_scope_math.lua       # 84 pure-Lua assertions + bench
    └── make_frame.lua                # writes a sample 115216-byte frame
```

`init.lua` is split into two sections:

- **Pure math section** (`exports._pure`, no `emu`/`manager` dependencies):
  `clamp`, `mask_shift`, `normalize`, `apply_crosshair`, `axis_to_pixel`,
  `rgb565_from_rgb`, `crop_rect`, `build_header`, `crop_to_rgb565`.
  This is what the unit tests exercise with plain Lua 5.4.
- **Plugin body**: `startplugin()` and everything emu-dependent. It is only
  executed by MAME's plugin loader (`boot.lua` calls `startplugin()`), so the
  file is safe to `loadfile()` in plain Lua for testing.

---

## 3. Wire protocol

Fixed per-frame size: **115216 bytes** = 16-byte header + 115200-byte payload
(`unity_bridge.py` reads exactly `FRAME_SIZE` bytes per frame; it ignores the
header and forwards the payload in <=512-byte USB chunks).

### Header (16 bytes, little-endian)

| offset | size | field            | value                          |
|--------|------|------------------|--------------------------------|
| 0      | 4    | magic            | `"TSCP"`                       |
| 4      | 2    | width            | 240                            |
| 6      | 2    | height           | 240                            |
| 8      | 2    | format           | 0 = RGB565                     |
| 10     | 2    | reserved         | 0                              |
| 12     | 4    | frame counter    | increments per sent frame, wraps at 2^32 |

`P.build_header(w, h, format, reserved, counter)` packs this with
`string.pack("<c4HHHHI", ...)` and asserts exactly 16 bytes.

### Payload (115200 bytes)

`240*240*2` bytes of RGB565, row-major, little-endian (low byte first).
Conversion from the screen buffer (memory bytes `[B, G, R, A]` per pixel on a
little-endian host):

```
rgb565 = ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)
low byte  = rgb565 & 0xff
high byte = rgb565 >> 8
```

The header is defined by this project (the bridge never parses it); the
payload format must stay RGB565 16bpp because the ESP32 screen expects
2 bytes per pixel and the bridge payload size is `WIDTH*HEIGHT*2`.

---

## 4. MAME-specific knowledge (all verified against mamedev/mame source)

This section exists so a future maintainer does not have to redo the
research. Everything was checked against `mamedev/mame` master and the
mame0260 / mame0269 / mame0270 release tags. **The public Lua docs
(docs.mamedev.org) are stale in places** (e.g. they still describe
`screen:pixels(x, y, w, h)` returning a `bitmap_t`); trust the source.

### 4.1 Plugin structure and loading

- Manifest `plugin.json` must validate against `plugins/plugin.schema`:
  required `name` (regex `^[A-Za-z][0-9A-Za-z_]*$`), `description`,
  `version`, `author`, `type` (`"plugin"` or `"library"`); optional `start`
  is a **string** `"true"`/`"false"` (default-off is recommended).
- `plugins/boot.lua` builds `package.path` from the `-pluginspath` option as
  `<dir>/?.lua;<dir>/?/init.lua`, `require()`s the plugin, calls
  `plugin.set_folder(dir)` if present, then `plugin.startplugin()`.
- The init.lua returns an exports table (template: `plugins/vector/init.lua`):

```lua
local exports = {
    name = "lightgun_scope", version = "0.1.0",
    description = "...", license = "BSD-3-Clause",
    author = { name = "..." },
}
function exports.startplugin() ... end
return exports
```

- Enable with `mame -plugin lightgun_scope <rom>`; the pluginspath must
  contain the directory that *contains* the plugin folder (i.e. this
  workspace root).

### 4.2 Hooks used

- `emu.register_frame_done(cb)` — fires once per video frame **after** the
  frame is drawn (`video_manager::frame_update` -> `lua_engine::frame_hook`
  executes `LUA_ON_FRAME_DONE`), so `screen:pixels()` reflects the new
  frame. This is the correct capture hook (used by the stock cheat plugin).
- `emu.add_machine_pause_notifier / resume_notifier / reset_notifier /
  stop_notifier` — pause/resume stop/restart streaming; reset re-scans the
  machine; stop closes the socket.
- `manager.machine.paused` property is checked as belt-and-braces inside the
  frame hook.
- There is **no** `emu.register_start/stop` in the `emu` table.

### 4.3 Screen pixel access

`screen:pixels()` (no arguments) returns
`(string, visible_width, visible_height)`:

- Full visible area, row-major, one `u32` per pixel (4 bytes), **host
  endian**. Value layout is `0xAARRGGBB`; on little-endian hosts the bytes
  are `[B, G, R, A]`. Alpha is ignored by the converter.
- Indexed (IND16) screens are palette-converted to the same format by
  `screen_device::pixels()` (src/emu/screen.cpp).
- Binding: `luaengine.cpp`, `screen_dev_type["pixels"]` (master ~line 1993;
  identical in mame0260/69/70 ~line 1784). The **string form is verified
  from MAME 0.260 onward**; older builds produce a clear plugin error.
- There is no sub-rect argument — crop by `string.sub` per row (the plugin
  does this in `P.crop_to_rgb565`).
- `screen.width` / `screen.height` are properties of the *visible area*.
- `manager.machine.screens` is a device enumerator: `pairs()` yields
  `(tag, screen)`; `:at(n)` is 1-based. The plugin picks the **first screen
  in device order** (typically the main screen).

### 4.4 Networking from a plugin (no lua-socket needed)

`emu.file` wraps `osd_file`, and OSD supports TCP through a path prefix:

```lua
local sock = emu.file("", "w")              -- mode "w" = OPEN_FLAG_WRITE only
local err  = sock:open("socket.127.0.0.1:5005")
-- err == nil on success, error-message string on failure
```

- `osd_file::open` dispatches `"socket."`-prefixed paths to
  `posix_open_socket` (src/osd/modules/file/posixfile.cpp ~228,
  posixsocket.cpp) / `win_open_socket` (winfile.cpp ~178) — works on Linux
  and Windows. SOCK_STREAM, `TCP_NODELAY`, blocking `connect()`.
- **`OPEN_FLAG_CREATE` (mode char `c`) turns the socket into a LISTENER**
  (bind+listen) — never use it for a client. gdbstub's plugin uses the
  create mode because it *is* a listener.
- `file:open()` failure surfaces as an error string via
  `sol_lua_push(std::error_condition)` (luaengine.cpp ~548): success -> nil.
- `file:write(data)` returns the number of bytes written
  (`emu_file::write`, src/emu/fileio.cpp) — a short write (0) means the
  peer is gone. `file:read(len)`, `file:close()` also exist.
- A blocking `connect()` against a closed loopback port fails immediately
  (ECONNREFUSED), so retry attempts never stall emulation for long. Avoid
  non-loopback hosts: a firewalled address would block the connect for the
  TCP timeout.

### 4.5 Reading lightgun/mouse position (ioport)

- Access: `manager.machine.ioport`; `ioport.ports` is a tag->port map;
  `port.fields` is a name->field map (keys are `default_name`s, custom names
  have priority).
- **IPT_* constants are NOT exposed to Lua.** Resolve type numbers at
  runtime: `ioport:token_to_input_type("P1_LIGHTGUN_X")` returns
  `(type, player)`. Verify with a round-trip through
  `input_type_to_token(type, player)`.
- **Token naming gotcha**: every core player gets a prefixed token, P1
  included — `"P1_LIGHTGUN_X"`, not `"LIGHTGUN_X"` (`inpttype.ipp`
  `INPUT_PORT_ANALOG_TYPE` macro builds `"P" _player "_" _type` for
  `_player >= 1`; the `player == 0` branch yields bare tokens but no core
  input uses it). An earlier version of this plugin used bare tokens and
  only worked through the display-name fallback.
- **Player basis gotcha**: `emplace_core_*` stores `player - 1`, so type
  entries AND `ioport_field.player` are both **0-based** (P1 = 0;
  `ioport.h` "player number (0-based)"; `field_set_player` does `player-1`).
  Display names: P1 = `"Lightgun X"`, P2 = `"Lightgun X 2"`, same pattern
  for `"Mouse X"`, `"Trackball X"`.
- Field properties used (luaengine_input.cpp): `type`, `player`, `name`,
  `default_name`, `mask`, `minvalue`/`maxvalue` (nil for non-analog),
  `is_analog`, `enabled`, `analog_reset`, `crosshair_scale`,
  `crosshair_offset`, `port`.
- Read the current value with `port:read()` (the port merges digital and
  analog portions; `analog_field::read` inserts the applied value at the
  field's bit position). The right-aligned raw value is
  `(port:read() & mask) >> countr_zero(mask)`. `port:read()` throws if
  called before the machine is running — only read at runtime.
- Analog semantics (src/emu/ioport.cpp `analog_field`):
  - Lightgun (IPT_LIGHTGUN_X/Y): **absolute**, no autocenter, no
    interpolation. Default range `m_min=0`, `m_max=mask` (e.g. 0..0xffff for
    `PORT_BIT(0xffff, 0x8000, IPT_LIGHTGUN_X)`); drivers may add
    `PORT_MINMAX` (surfaced via `minvalue`/`maxvalue`).
  - Mouse/trackball/dial (IPT_MOUSE_X/Y, IPT_TRACKBALL_X/Y): **relative**,
    wrapping; the accumulated position is clamped/wrapped into the range.
  - If the field has the `analog_reset` flag, its value is a per-frame
    **delta** instead of an accumulated position.

### 4.6 Value -> screen coordinate mapping

Replicates MAME's own crosshair rendering
(`analog_field::crosshair_read()`, src/emu/ioport.cpp ~4038, used by
crsshair.cpp):

```
raw = (port:read() & field.mask) >> countr_zero(mask)
v01 = (raw - minvalue) / (maxvalue - minvalue)     -- clamp to [0,1]
if crosshair_scale < 0 then v01 = -(1 - v01) * scale
else                         v01 = v01 * scale
v01 = v01 + crosshair_offset
pixel = round(v01 * (size - 1)), clamped to [0, size-1]
```

Relative delta mode accumulates `rel += delta * RELATIVE_PIXELS_PER_UNIT`
(clamped); "position" mode (relative, non-reset) maps the accumulated
wrapping value like an absolute one.

### 4.7 Misc MAME facts

- MAME bundles **Lua 5.4** (3rdparty/lua/src/lua.h) — `string.pack`,
  bitwise operators, `//` all fine. Plain-Lua 5.4 tests are representative.
- `emu.file` sockets + `screen:pixels` exist on Linux and Windows builds.
- **SIGPIPE**: MAME never installs a SIGPIPE handler (verified by grepping
  all of src/osd, src/frontend, src/emu, src/lib). On Linux, the first
  `write()` to a peer-closed socket can terminate MAME. Windows is safe
  (WSA errors). Mitigations in place: close immediately after a short
  write; keep the bridge running; or launch via
  `bash -c 'trap "" PIPE; exec mame ...'` (see section 9).
- Logging: `emu.print_info` / `emu.print_warning` show by default;
  `emu.print_verbose` (reconnect retries, frame errors) requires `-verbose`.

---

## 5. Configuration (top of `init.lua`)

| constant                  | default | meaning                                        |
|---------------------------|---------|------------------------------------------------|
| `HOST`                    | `"127.0.0.1"` | bridge address (keep loopback)          |
| `PORT`                    | `5005`  | bridge port (matches unity_bridge.py)          |
| `CAPTURE_W` / `CAPTURE_H` | 240/240 | crop size (must match bridge WIDTH/HEIGHT)     |
| `FORMAT_RGB565`           | 0       | wire format tag                                 |
| `HEADER_SIZE`             | 16      | fixed by receiver                               |
| `FRAME_INTERVAL`          | 1       | send every Nth frame (1 = every frame)         |
| `RECONNECT_DELAY_FRAMES`  | 60      | frames between connect attempts (~1s @ 60fps)  |
| `PREFER_PLAYER`           | 0       | player to track, 0-based (0 = P1)               |
| `PAD_PIXEL`               | 0x0000  | RGB565 color for out-of-screen pixels (black)  |
| `RELATIVE_PIXELS_PER_UNIT`| 8.0     | mouse/trackball sensitivity (see 4.5/8)        |

Device preference is hardcoded in `init_machine()`: lightgun -> mouse ->
trackball, player 1 first.

---

## 6. Failure handling and edge cases

- **Bridge not running**: connect attempt fails fast (loopback
  ECONNREFUSED); retried every `RECONNECT_DELAY_FRAMES` frames. Emulation
  never blocks on this.
- **Bridge dies mid-stream**: next `write()` returns short/0 -> socket
  closed, backoff, retry. (Linux SIGPIPE caveat, section 4.7.)
- **Paused**: streaming stops (pause notifier + `machine.paused` check);
  resumes on unpause.
- **Soft reset (F3)**: re-scans screen/fields, recenters relative axes.
- **Small screens** (e.g. 320x224 with a 240x240 crop): the crop window is
  clamped to the visible area and out-of-source pixels are black-padded, so
  the payload is always exactly 115200 bytes.
- **No screen / no gun / old MAME**: plugin logs a one-time warning and
  disables itself instead of erroring every frame.
- **Multi-screen games**: captures the first screen in device order and maps
  the gun against its dimensions only.
- **Startup**: the frame hook lazily initializes (guarded by `pcall`); the
  socket is only opened on the first successful frame.

---

## 7. Performance

Measured in plain Lua 5.4 (representative of MAME's bundled Lua):

- Crop + RGB565 conversion of 240x240 from a 320x224 buffer:
  **~3.3 ms/frame** (~300 fps conversion capacity; 60 fps budget is
  16.6 ms). `P.crop_to_rgb565` reuses a row buffer and packs per row with
  `table.concat`.
- Per frame the plugin allocates one crop string (115200 bytes), one header
  and one concatenated frame string — that is the bulk of the work, and it
  is acceptable at 60 fps over loopback (6.9 MB/s).

---

## 8. Caveats / limitations

- **Host endianness**: `screen:pixels()` returns host-endian u32s; the
  converter assumes little-endian memory order `[B,G,R,A]` (true for all
  mainstream x86/ARM hosts). A big-endian host needs a byte-swap in
  `crop_to_rgb565`.
- **Screen orientation**: no rotation handling. `screen:pixels()` and the
  lightgun analog values are both in native screen space, so capture is
  consistent; the external display just shows native orientation.
- **Mouse/trackball feel**: `RELATIVE_PIXELS_PER_UNIT = 8.0` derives from
  MAME's relative scaling (512 per pixel, /8, /512) so ~1 host count ~= 1
  pixel, but per-game sensitivity varies — tune the constant.
- **Gun mapping exactness** depends on the driver's `PORT_MINMAX` /
  crosshair scale/offset. The plugin uses the same math as MAME's own
  crosshair, so it matches the on-screen crosshair by construction.
- **Blocking `write()`**: if the bridge stalls (USB backpressure), the
  write blocks emulation. Acceptable at these rates; not hardened.
- **No plugin menu / config file**: configuration is top-of-file constants
  only (intentional scope limit).

---

## 9. Setup and running

1. Copy this workspace's `plugins/` directory anywhere, or point
   `-pluginspath` at this workspace root.
2. Start the bridge (terminal 1):
   ```bash
   cd /home/stefan/workspace/tom-scope-test
   python3 unity_bridge.py
   ```
   It must find the ESP32-P4 (vendor 0x303A, product 0x4001) over the
   high-speed USB cable first, then it listens on 127.0.0.1:5005.
3. Start MAME (terminal 2) — the `trap` wrapper is the Linux SIGPIPE
   workaround:
   ```bash
   bash -c 'trap "" PIPE; exec mame -pluginspath /home/stefan/workspace/tom-scope-test -plugin lightgun_scope <rom>'
   ```

Expected output:

- Bridge: `Waiting for Unity to connect...` -> `Unity connected from <ip>`
  -> `Forwarded frame (115216 bytes)` counters.
- MAME (default logging): `lightgun_scope: connected to 127.0.0.1:5005`,
  then a streaming line naming the detected fields, e.g.
  `streaming 240x240 P1 scope ('Lightgun X'/'Lightgun Y')`.
- If the plugin is not listed: `mame -listplugins | grep lightgun_scope`
  (and double-check `-pluginspath` points at the directory *containing*
  `lightgun_scope/`).
- Troubleshooting: run MAME with `-verbose` to see reconnect retries and
  frame errors. A one-time warning names the reason when the plugin
  disables itself (no screen, no analog fields, or MAME too old).

---

## 10. Testing

```bash
# syntax + unit tests (pure Lua, no MAME needed)
luac -p plugins/lightgun_scope/init.lua
/usr/bin/lua5.4 tests/lightgun_scope_math.lua     # 84 assertions + bench

# wire-format helper: writes a real 115216-byte frame to /tmp/lg_frame.bin
/usr/bin/lua5.4 tests/make_frame.lua
```

The math tests cover: clamping, mask shift, analog normalization,
crosshair scale/offset replication, axis->pixel rounding, RGB565 byte
order, header size/LE/wrap, crop centering/clamping at edges, black
padding, and an end-to-end 320x224 -> 115200-byte payload check.

Since no MAME binary exists in this workspace, integration (real
`screen:pixels()`, `emu.file` socket behavior, ioport values) is verified
only against the mamedev/mame source (section 4) and must be confirmed on a
real MAME by the user.

---

## 11. Source references (mamedev/mame, master unless noted)

| fact                          | file / location                                  |
|-------------------------------|--------------------------------------------------|
| plugin.json schema            | `plugins/plugin.schema`                          |
| plugin loader                 | `plugins/boot.lua`                               |
| plugin template               | `plugins/vector/init.lua`, `plugins/cheat/init.lua` |
| `screen:pixels()` binding     | `src/frontend/mame/luaengine.cpp` (master ~1993; mame0260/69/70 ~1784) |
| pixel copy impl               | `src/emu/screen.cpp` `screen_device::pixels`     |
| `emu.file` binding            | `luaengine.cpp` ~1133 (read/write/open/close)    |
| socket file support           | `src/osd/modules/file/posixfile.cpp` ~228, `posixsocket.cpp`, `winfile.cpp` ~178 |
| `emu_file::write`             | `src/emu/fileio.cpp`                             |
| error_condition -> lua        | `luaengine.cpp` `sol_lua_push` ~548              |
| hooks                         | `luaengine.cpp` ~964-980, ~1023; `video_manager::frame_update` in `src/emu/video.cpp` |
| ioport bindings               | `src/frontend/mame/luaengine_input.cpp`          |
| IPT tokens / names            | `src/emu/inpttype.ipp` (INPUT_PORT_ANALOG_TYPE macro, emplace_core_*) |
| token conversions             | `src/emu/ioport.cpp` `token_to_input_type` ~4053, `input_type_to_token` ~4079 |
| player basis                  | `src/emu/ioport.h` (`m_player` "0-based", `field_set_player` `player-1`) |
| analog semantics/crosshair    | `src/emu/ioport.cpp` (`analog_field` ctor, `crosshair_read` ~4038) |
| min/max defaults              | `src/emu/ioport.cpp` field ctor (`m_min=0, m_max=maskbits`) |
| Lua version                   | `3rdparty/lua/src/lua.h` (5.4)                   |

---

## 12. Working on this project

**Change cycle**: edit `init.lua` -> `luac -p` -> extend/run
`tests/lightgun_scope_math.lua` -> (user) run against real MAME.

**Gotcha checklist** (things that burned time in the original research):

- Verify every MAME API against the source, not docs.mamedev.org (stale).
- P1 tokens are `P1_*`-prefixed; `field.player` and type entries are
  0-based; IPT constants are not exposed to Lua.
- `emu.file` mode `c` creates a LISTENER, not a client.
- `file:open()` returns nil/error-string; `write()` returns bytes written.
- `screen:pixels()` returns the full visible area, 4 bytes/pixel, host
  endian — crop manually, don't expect a sub-rect.
- No SIGPIPE handling anywhere in MAME — mind the Linux caveat.
- Keep payload size exactly `CAPTURE_W*CAPTURE_H*2`; the bridge's receive
  loop is byte-exact.

**Ideas for extension** (not implemented, by design): plugin menu / config
file for runtime tuning, screen-index selection for multi-screen games,
orientation handling, custom header formats for other displays, additional
input devices (positional/dial), delta smoothing for mouse mode.
