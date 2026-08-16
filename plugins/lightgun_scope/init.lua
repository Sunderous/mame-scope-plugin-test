-- license:BSD-3-Clause
-- copyright-holders:tom-scope-test
-- ============================================================================
--  lightgun_scope - MAME Lua plugin
--
--  Streams a 240x240 RGB565 crop of the emulated screen, centered on the
--  player-1 lightgun (fallback: mouse, then trackball) crosshair position,
--  to an external 240x240 display via TCP.
--
--  It is a DROP-IN REPLACEMENT for the Unity sender that previously fed
--  unity_bridge.py: a TCP *client* connecting to 127.0.0.1:5005 that sends
--  complete 115216-byte frames (16-byte header + 115200-byte RGB565 payload).
--  unity_bridge.py is NOT modified; it keeps reading FRAME_SIZE bytes per
--  frame and forwarding the payload over USB.
--
--  Wire format (16-byte header, little-endian):
--    offset 0  "TSCP" magic               (4 bytes)
--    offset 4  uint16 width               (240)
--    offset 6  uint16 height              (240)
--    offset 8  uint16 format              (0 = RGB565)
--    offset 10 uint16 reserved            (0)
--    offset 12 uint32 frame counter
--  followed by WIDTH*HEIGHT*2 = 115200 bytes of RGB565, row-major,
--  little-endian (low byte first). Total frame = 115216 bytes.
--
--  API facts used (all verified against mamedev/mame master and the mame0289
--  release tag; docs at https://docs.mamedev.org/luascript/):
--    * screen:pixels() -> (string, width, height): full visible area as
--      native-endian u32 pixels, row-major. Palette (IND16) screens are
--      converted to ARGB rgb_t values by screen_device::pixels()
--      (src/emu/screen.cpp). 32-bit value is 0xAARRGGBB, so in memory on a
--      little-endian host the bytes are [B, G, R, A].
--      - binding: src/frontend/mame/luaengine.cpp, screen_dev_type
--        "pixels" (master ~line 1993, tag mame0289 ~line 1856)
--      - docs: https://docs.mamedev.org/luascript/ref-devices.html
--        ("screen:pixels() Returns all visible pixels, the visible area
--         width and visible area height. Pixels are returned as 32-bit
--         integers packed into a binary string in host Endian order...")
--    * emu.file(path, mode) + file:open("socket.HOST:PORT") = TCP client.
--      osd_file::open() dispatches "socket." prefixed paths to
--      posix_open_socket() (src/osd/modules/file/posixfile.cpp), which
--      creates SOCK_STREAM with TCP_NODELAY and connect()s. Without
--      OPEN_FLAG_CREATE it is a client (OPEN_FLAG_CREATE would make a
--      listening socket!). file:open returns nil on success / an error
--      message string on failure (sol_lua_push(std::error_condition),
--      luaengine.cpp ~line 548). file:write returns the number of bytes
--      written (emu_file::write, src/emu/fileio.h line 177); a short write
--      means the peer is gone.
--      - precedent: plugins/gdbstub/init.lua uses emu.file("", 7) with
--        socket:open("socket.127.0.0.1:2159")
--    * emu.register_frame_done(cb) fires once per video frame, after the
--      frame is drawn (lua_engine::frame_hook executes LUA_ON_FRAME_DONE;
--      called from video_manager::frame_update(), src/emu/video.cpp ~line
--      221). screen:pixels() therefore reflects the latest rendered frame.
--      - docs: https://docs.mamedev.org/luascript/ref-common.html and
--        luaengine.cpp ~line 1010
--    * emu.add_machine_pause_notifier / resume_notifier / reset_notifier /
--      stop_notifier (luaengine.cpp ~lines 964-970) - used to stop sending
--      while paused and to re-scan on soft reset.
--    * machine.ioport.ports (tag -> port), port.fields (name -> field),
--      ioport_manager:token_to_input_type(token) -> (type, player):
--      - src/frontend/mame/luaengine_input.cpp (ioport_port_type,
--        ioport_field_type bindings)
--      - ioport_manager::token_to_input_type (src/emu/ioport.cpp ~3920)
--    *      - input type tokens: src/emu/inpttype.ipp (INPUT_PORT_ANALOG_TYPE
--    *        macro): every player gets a prefixed token, P1 included -
--    *        "P1_LIGHTGUN_X", "P1_MOUSE_X", "P1_TRACKBALL_X", ...
--    * ioport_field properties (luaengine_input.cpp): type (numeric
--      ioport_type; the IPT_* names are NOT exposed to Lua as constants),
--      player (zero-based; src/emu/ioport.h line 677 "player number
--      (0-based)", field_set_player does player-1), name, default_name,
--      mask, minvalue/maxvalue (nil for digital fields), is_analog,
--      enabled, analog_reset (incremental input reset every frame),
--      crosshair_scale, crosshair_offset.
--    * Value -> screen mapping replicates ioport_field::crosshair_read()
--      (src/emu/ioport.cpp ~1281) and analog_field::crosshair_read()
--      (ioport.cpp ~3905):
--          raw = (port:read() & field.mask) >> countr_zero(mask)
--          v01 = (raw - minvalue) / (maxvalue - minvalue)
--          if scale < 0 then v01 = -(1 - v01) * scale
--          else               v01 =  v01 * scale
--          v01 = v01 + offset
--      then pixel = round(v01 * (size - 1)), clamped to [0, size - 1].
--      This is exactly how MAME's own crosshair renders lightgun position
--      (crosshair_read value is used directly as a normalized container
--      coordinate, src/emu/crsshair.cpp render_crosshair::draw()).
--      For relative (mouse/trackball) fields the raw value is either a
--      per-frame delta (field.analog_reset == true) or an accumulated
--      wrapping position; both are handled (see current_position()).
--
--  MAME requirement: screen:pixels() (string form) verified in MAME 0.260,
--  0.269, 0.270 and master (luaengine.cpp screen_dev_type "pixels"). Older
--  builds will print a clear error.
--
--  Linux SIGPIPE caveat: MAME never ignores SIGPIPE, so a write to a socket
--  whose peer has closed can terminate the whole MAME process. Mitigation:
--  close the socket immediately after any short write (we do), keep the
--  bridge running, and/or launch MAME with SIGPIPE ignored, e.g.
--      bash -c 'trap "" PIPE; exec mame -plugin lightgun_scope <rom>'
--
--  Enable with:  mame -plugin lightgun_scope <rom>
--  (pluginspath must contain the directory that CONTAINS this plugin's
--   folder, i.e. this workspace root; see plugins/boot.lua - package.path
--   is built as <pluginspath>/?/init.lua)
-- ============================================================================

-- ----------------------------------------------------------------------------
--  CONFIGURATION (edit these to taste)
-- ----------------------------------------------------------------------------
local HOST                  = "127.0.0.1"   -- unity_bridge.py listens here
local PORT                  = 5005          -- unity_bridge.py PORT constant
local CAPTURE_W             = 240           -- external display width  (WIDTH in unity_bridge.py)
local CAPTURE_H             = 240           -- external display height (HEIGHT in unity_bridge.py)
local FORMAT_RGB565         = 0             -- wire format tag (0 = RGB565)
local HEADER_SIZE           = 16            -- bytes of wire header (fixed by receiver)
local FRAME_INTERVAL        = 1             -- send every Nth frame (1 = every frame at screen refresh)
local RECONNECT_DELAY_FRAMES= 60            -- frames to wait between connect attempts (~1s at 60fps)
local PREFER_PLAYER         = 0             -- zero-based player to track (0 = player 1)
local PAD_PIXEL             = 0x0000        -- RGB565 value used where the screen is smaller than the crop
-- Relative-axis conversion. MAME scales relative input by RELATIVE_PER_PIXEL
-- (512; see ioport.cpp "relative and positional controls all map directly
-- with a 512x scale factor"), then analog_field::update() divides by 8 and
-- apply_settings() by 512, so 1 host mouse count shows up as 1/8 of a field
-- unit. 8.0 field units per pixel => 1 host count ~= 1 pixel. Tune to taste.
local RELATIVE_PIXELS_PER_UNIT = 8.0

local exports = {
    name = "lightgun_scope",
    version = "0.1.0",
    description = "Streams a 240x240 RGB565 crop centered on the lightgun/mouse crosshair (unity_bridge-compatible TCP sender)",
    license = "BSD-3-Clause",
    author = { name = "tom-scope-test" },
}
local lightgun_scope = exports

-- ============================================================================
--  PURE MATH SECTION (no emu/manager/machine dependencies - unit-testable
--  with plain Lua 5.4 by loading this file and reading exports._pure)
-- ============================================================================
local P = {}

-- Clamp v to [lo, hi].
function P.clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- Number of trailing zero bits in a field mask (== countr_zero).
-- e.g. mask 0x0f00 -> 8 (value is right-aligned within the port bits).
function P.mask_shift(mask)
    local s = 0
    mask = mask or 0
    while mask ~= 0 and (mask & 1) == 0 do
        s = s + 1
        mask = mask >> 1
    end
    return s
end

-- Normalize an analog value to [0, 1] using the field's min/max.
-- Mirrors analog_field::crosshair_read()'s (raw - min) / (max - min).
-- Degenerate ranges (nil, min >= max) map to 0.5 (center).
function P.normalize(value, minv, maxv)
    if minv == nil or maxv == nil or maxv <= minv then return 0.5 end
    return P.clamp((value - minv) / (maxv - minv), 0.0, 1.0)
end

-- Replicates ioport_field::crosshair_read()'s scale/offset handling:
--   if scale < 0: value = -(1 - value) * scale, else value = value * scale
--   value += offset
function P.apply_crosshair(v01, scale, offset)
    scale = scale or 1.0
    offset = offset or 0.0
    local v = v01
    if scale < 0 then
        v = -(1.0 - v) * scale
    else
        v = v * scale
    end
    return v + offset
end

-- Map a [0,1] position to a pixel index in [0, size-1] (round-half-up).
function P.axis_to_pixel(v01, size)
    if size <= 1 then return 0 end
    return P.clamp(math.floor(v01 * (size - 1) + 0.5), 0, size - 1)
end

-- Pack r,g,b (0..255) into RGB565.
function P.rgb565_from_rgb(r, g, b)
    return ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)
end

-- Compute the crop origin for a CAPTURE_W x CAPTURE_H window centered on
-- (px, py), clamped so the window stays inside [0, sw) x [0, sh).
-- Screens narrower/taller than the crop produce x0=0/y0=0 (padding handled
-- by crop_to_rgb565).
function P.crop_rect(px, py, sw, sh, cw, ch)
    local x0 = P.clamp(math.floor(px - cw / 2), 0, math.max(0, sw - cw))
    local y0 = P.clamp(math.floor(py - ch / 2), 0, math.max(0, sh - ch))
    return x0, y0
end

-- Build the 16-byte wire header: "TSCP" + u16 w + u16 h + u16 format +
-- u16 reserved + u32 frame counter, all little-endian.
function P.build_header(w, h, format, reserved, counter)
    local hdr = string.pack("<c4HHHHI",
        "TSCP",
        w % 0x10000, h % 0x10000,
        format % 0x10000, reserved % 0x10000,
        counter % 0x100000000)
    assert(#hdr == HEADER_SIZE, "header must be " .. HEADER_SIZE .. " bytes")
    return hdr
end

-- Convert a crop region of a screen:pixels() buffer to an RGB565 payload.
--
-- srcbuf : binary string of native-endian u32 pixels (4 bytes/pixel),
--          row-major; value is 0xAARRGGBB so on a little-endian host the
--          bytes at each pixel are [B, G, R, A] (alpha ignored).
-- sw, sh : source width/height in pixels.
-- x0, y0 : crop origin (from P.crop_rect).
-- cw, ch : crop size. The OUTPUT is always cw*ch*2 bytes; source pixels
--          outside the visible area (narrow screens, clamped edges) are
--          replaced with `black` (RGB565) so the wire payload stays fixed
--          at 115200 bytes regardless of the source screen size.
-- Returns the RGB565 payload string, little-endian (low byte first).
local _rowbuf = {} -- reused byte buffer (per-row RGB565 output)
function P.crop_to_rgb565(srcbuf, sw, sh, x0, y0, cw, ch, black)
    if cw <= 0 or ch <= 0 then return "" end
    if type(srcbuf) ~= "string" then
        -- nothing to sample: all black
        return string.rep(string.char(black & 0xff, (black >> 8) & 0xff), cw * ch)
    end
    local blackrow = string.rep(string.char(black & 0xff, (black >> 8) & 0xff), cw)
    local rows = {}
    local outlen = cw * 2
    local needs_pad_x = (x0 < 0) or (x0 + cw > sw)
    for oy = 0, ch - 1 do
        local sy = y0 + oy
        if sy < 0 or sy >= sh then
            -- row entirely outside the source: black
            rows[oy + 1] = blackrow
        elseif not needs_pad_x then
            -- fast path: the full row segment is inside the source
            local soff = (sy * sw + x0) * 4 + 1
            local b = { string.byte(srcbuf, soff, soff + cw * 4 - 1) }
            local j = 1
            for i = 1, cw * 4, 4 do
                -- memory bytes [B, G, R, A] (little-endian 0xAARRGGBB)
                local rgb = ((b[i + 2] >> 3) << 11) | ((b[i + 1] >> 2) << 5) | (b[i] >> 3)
                _rowbuf[j] = rgb & 0xff
                _rowbuf[j + 1] = rgb >> 8
                j = j + 2
            end
            rows[oy + 1] = string.char(table.unpack(_rowbuf, 1, outlen))
        else
            -- slow path: pad with black at the clamped edges
            local base = sy * sw
            local j = 1
            for ox = 0, cw - 1 do
                local sx = x0 + ox
                if sx >= 0 and sx < sw then
                    local soff = (base + sx) * 4 + 1
                    local b0, b1, b2 = string.byte(srcbuf, soff, soff + 2)
                    local rgb = ((b2 >> 3) << 11) | ((b1 >> 2) << 5) | (b0 >> 3)
                    _rowbuf[j] = rgb & 0xff
                    _rowbuf[j + 1] = rgb >> 8
                else
                    _rowbuf[j] = black & 0xff
                    _rowbuf[j + 1] = (black >> 8) & 0xff
                end
                j = j + 2
            end
            rows[oy + 1] = string.char(table.unpack(_rowbuf, 1, outlen))
        end
    end
    return table.concat(rows)
end

-- test seam (documented, harmless to MAME: boot.lua only calls
-- plugin.set_folder / plugin.startplugin)
exports._pure = P

-- ============================================================================
--  PLUGIN BODY (emu-dependent)
-- ============================================================================
function lightgun_scope.startplugin()
    local screen = nil
    local ioport_mgr = nil
    local field_x, field_y = nil, nil   -- ioport_field for X and Y axes
    local x_kind, y_kind = nil, nil     -- "absolute" | "delta" | "position"
    local rel_x, rel_y = 0, 0           -- accumulated position (relative axes)
    local init_done = false
    local disabled = false              -- fatal setup problem; stop trying
    local fatal_msg = nil
    local logged = false                -- warn only once per MAME run
    local sock = nil                    -- emu.file socket
    local sock_open = false
    local retry_frames = 0              -- frames remaining before next connect attempt
    local frame_counter = 0
    local frame_tick = 0
    local paused = false

    -- Resolve an IPT_* type number at runtime. MAME does not expose the
    -- IPT_* constants to Lua, so we use ioport:token_to_input_type(token)
    -- (tokens from src/emu/inpttype.ipp: "P1_LIGHTGUN_X", "P1_MOUSE_X",
    -- ... - every player, including player 1, gets a prefixed token).
    -- A round-trip through input_type_to_token rejects the IPT_UNKNOWN
    -- fallback. If the manager is unavailable or the token round-trip
    -- fails, fall back to scanning ioport.types by display name
    -- ("Lightgun X", "Mouse X", ...; type entries store player 0-based,
    -- same as fields).
    local function resolve_type(token, display_name)
        if ioport_mgr and ioport_mgr.token_to_input_type then
            local t, p = ioport_mgr:token_to_input_type(token)
            if ioport_mgr.input_type_to_token(t, p) == token then
                return t
            end
        end
        local types = ioport_mgr and ioport_mgr.types
        if types then
            local ok, err = pcall(function()
                for _, entry in pairs(types) do
                    if entry.name == display_name and entry.player == PREFER_PLAYER then
                        return entry.type
                    end
                end
            end)
            if ok and err then return err end
        end
        return nil
    end

    -- Find the first enabled analog field of `typeval` for PREFER_PLAYER.
    -- port.fields is a name-keyed table that may list a field under several
    -- names, so dedupe by field object.
    local function find_axis(typeval)
        local seen = {}
        for _, port in pairs(ioport_mgr.ports) do
            for _, f in pairs(port.fields) do
                if not seen[f] then
                    seen[f] = true
                    if f.player == PREFER_PLAYER and f.type == typeval
                        and f.enabled and f.is_analog then
                        return f
                    end
                end
            end
        end
        return nil
    end

    -- Extract a field's current right-aligned value from its port.
    -- (Analog values are merged into the port value at the field's bit
    -- position: ioport_port::read() "insert analog portions",
    -- analog_field::read(), src/emu/ioport.cpp.)
    local function read_field_value(f)
        local v = f.port:read()
        return (v & f.mask) >> P.mask_shift(f.mask)
    end

    -- Signed variant for per-frame deltas: negative deltas are stored in
    -- the mask bits in two's complement, e.g. -1 with an 8-bit field reads
    -- back as 255.
    local function read_field_delta(f)
        local v = read_field_value(f)
        local range = f.mask >> P.mask_shift(f.mask)  -- max unsigned value
        if v > (range + 1) // 2 then                  -- sign-extend
            v = v - (range + 1)
        end
        return v
    end

    -- Scan the machine for the screen and the axis fields. Returns false
    -- (and sets disabled/fatal_msg) when there is nothing to stream.
    local function init_machine()
        local m = manager.machine
        if not m then return false end

        local scr = nil
        for _, s in pairs(m.screens) do scr = s break end -- first/main screen
        if not scr then
            disabled, fatal_msg = true, "no screen device found"
            return false
        end
        if type(scr.pixels) ~= "function" then
            disabled = true
            fatal_msg = "screen:pixels() is not available (MAME 0.260 or newer required)"
            return false
        end
        screen = scr
        ioport_mgr = m.ioport

        -- Prefer player-1 lightgun, fall back to mouse, then trackball.
        -- Tokens are 1-based-prefixed for every player, including P1
        -- (inpttype.ipp: token = "P" _player "_" _type for _player >= 1;
        -- emplace_core_* then stores player as _player - 1, so P1 type
        -- entries have player == 0 to match 0-based field.player).
        local lgx = resolve_type("P1_LIGHTGUN_X", "Lightgun X")
        local lgy = resolve_type("P1_LIGHTGUN_Y", "Lightgun Y")
        local mx  = resolve_type("P1_MOUSE_X", "Mouse X")
        local my  = resolve_type("P1_MOUSE_Y", "Mouse Y")
        local tx  = resolve_type("P1_TRACKBALL_X", "Trackball X")
        local ty  = resolve_type("P1_TRACKBALL_Y", "Trackball Y")

        local fx, fy = nil, nil
        if lgx and lgy then
            fx, fy = find_axis(lgx), find_axis(lgy)
        end
        if not (fx and fy) then
            fx, fy = find_axis(mx), find_axis(my)
        end
        if not (fx and fy) then
            fx, fy = find_axis(tx), find_axis(ty)
        end
        if not (fx and fy) then
            disabled = true
            fatal_msg = "no player-1 lightgun/mouse/trackball X/Y analog fields found"
            return false
        end
        field_x, field_y = fx, fy

        if lgx and lgy then
            x_kind, y_kind = "absolute", "absolute" -- lightgun: absolute position
        else
            -- relative input: either a per-frame delta (analog_reset flag)
            -- or an accumulated wrapping position
            x_kind = fx.analog_reset and "delta" or "position"
            y_kind = fy.analog_reset and "delta" or "position"
        end
        rel_x = math.floor((screen.width - 1) / 2)
        rel_y = math.floor((screen.height - 1) / 2)
        init_done = true
        disabled = false
        return true
    end

    -- Current crosshair position in screen pixels (already clamped).
    local function current_position()
        local px, py
        if x_kind == "absolute" then
            local raw = read_field_value(field_x)
            local v01 = P.apply_crosshair(
                P.normalize(raw, field_x.minvalue, field_x.maxvalue),
                field_x.crosshair_scale, field_x.crosshair_offset)
            px = P.axis_to_pixel(v01, screen.width)
        elseif x_kind == "delta" then
            rel_x = rel_x + read_field_delta(field_x) * RELATIVE_PIXELS_PER_UNIT
            px = P.clamp(rel_x, 0, screen.width - 1)
        else -- "position": accumulated wrapping position, map min..max -> screen
            px = P.axis_to_pixel(
                P.normalize(read_field_value(field_x), field_x.minvalue, field_x.maxvalue),
                screen.width)
        end
        -- mirror for Y
        if y_kind == "absolute" then
            local raw = read_field_value(field_y)
            local v01 = P.apply_crosshair(
                P.normalize(raw, field_y.minvalue, field_y.maxvalue),
                field_y.crosshair_scale, field_y.crosshair_offset)
            py = P.axis_to_pixel(v01, screen.height)
        elseif y_kind == "delta" then
            rel_y = rel_y + read_field_delta(field_y) * RELATIVE_PIXELS_PER_UNIT
            py = P.clamp(rel_y, 0, screen.height - 1)
        else
            py = P.axis_to_pixel(
                P.normalize(read_field_value(field_y), field_y.minvalue, field_y.maxvalue),
                screen.height)
        end
        return px, py
    end

    local function close_socket()
        if sock_open and sock then
            sock:close()
        end
        sock_open = false
    end

    -- Connect lazily, at most once every RECONNECT_DELAY_FRAMES frames.
    -- file:open() is a blocking connect(), but against a closed loopback
    -- port it fails immediately (ECONNREFUSED), so this never stalls
    -- emulation for long.
    local function ensure_connected()
        if sock_open then return true end
        if retry_frames > 0 then
            retry_frames = retry_frames - 1
            return false
        end
        if not sock then
            -- mode "w" = OPEN_FLAG_WRITE only; OPEN_FLAG_CREATE would make
            -- this a LISTENING socket instead of a client!
            sock = emu.file("", "w")
        end
        local err = sock:open("socket." .. HOST .. ":" .. PORT)
        if err ~= nil then
            retry_frames = RECONNECT_DELAY_FRAMES
            emu.print_verbose("lightgun_scope: connect to " .. HOST .. ":" .. PORT
                .. " failed: " .. tostring(err) .. " (retrying in "
                .. RECONNECT_DELAY_FRAMES .. " frames)")
            return false
        end
        sock_open = true
        emu.print_info("lightgun_scope: connected to " .. HOST .. ":" .. PORT)
        return true
    end

    -- Capture the crop, build the frame and send it. Called from the frame
    -- hook only.
    local function send_frame()
        local buf, bw, bh = screen:pixels()
        if type(buf) ~= "string" then
            disabled = true
            fatal_msg = "screen:pixels() returned unexpected data (MAME 0.260 or newer required)"
            logged = false
            return
        end
        if bw < 1 or bh < 1 or #buf < bw * bh * 4 then
            return -- bitmap not ready on this frame yet
        end
        local px, py = current_position()
        local x0, y0 = P.crop_rect(px, py, bw, bh, CAPTURE_W, CAPTURE_H)
        local payload = P.crop_to_rgb565(buf, bw, bh, x0, y0, CAPTURE_W, CAPTURE_H, PAD_PIXEL)
        local header = P.build_header(CAPTURE_W, CAPTURE_H, FORMAT_RGB565, 0, frame_counter)
        frame_counter = (frame_counter + 1) % 0x100000000
        local frame = header .. payload

        if not ensure_connected() then return end
        local written = sock:write(frame)
        if written == nil or written ~= #frame then
            -- peer gone (possibly mid-stream); drop and reconnect later.
            -- NOTE (Linux): closing right after a short write limits the
            -- window for SIGPIPE, but MAME never ignores SIGPIPE - if the
            -- bridge dies while MAME is streaming, the write itself can
            -- kill MAME. Keep the bridge running, or launch MAME via
            -- `bash -c 'trap "" PIPE; exec mame ...'`.
            emu.print_verbose("lightgun_scope: short write " .. tostring(written)
                .. "/" .. #frame .. "; closing socket, will reconnect")
            close_socket()
            retry_frames = RECONNECT_DELAY_FRAMES
        end
    end

    local frame_cb = function()
        if paused or disabled then return end
        local m = manager.machine
        if not m then return end
        if m.paused then return end -- belt & braces with the pause notifier
        if not init_done then
            local ok = pcall(init_machine)
            if not ok then
                disabled = true
                fatal_msg = "unexpected error during setup"
            elseif not init_done and not logged then
                logged = true
                emu.print_warning("lightgun_scope: " .. tostring(fatal_msg)
                    .. " - nothing to stream")
            end
            if not init_done then return end
            emu.print_info("lightgun_scope: streaming " .. CAPTURE_W .. "x" .. CAPTURE_H
                .. " P" .. (PREFER_PLAYER + 1) .. " scope ('"
                .. tostring(field_x.default_name) .. "'/'" .. tostring(field_y.default_name)
                .. "') to " .. HOST .. ":" .. PORT)
        end
        frame_tick = frame_tick + 1
        if frame_tick % FRAME_INTERVAL ~= 0 then return end
        local ok, err = pcall(send_frame)
        if not ok then
            emu.print_verbose("lightgun_scope: frame error: " .. tostring(err))
        end
    end

    local pause_cb = function() paused = true end
    local resume_cb = function() paused = false end
    local reset_cb = function()
        -- soft reset: re-scan (machine may have changed), recenter
        init_done = false
        disabled = false
        rel_x, rel_y = 0, 0
    end
    local stop_cb = function()
        close_socket()
    end

    emu.register_frame_done(frame_cb)
    emu.add_machine_pause_notifier(pause_cb)
    emu.add_machine_resume_notifier(resume_cb)
    emu.add_machine_reset_notifier(reset_cb)
    emu.add_machine_stop_notifier(stop_cb)
end

return exports
