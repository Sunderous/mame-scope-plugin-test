-- ============================================================================
--  lightgun_scope math tests - pure Lua, no emu required.
--
--  Run with:  /usr/bin/lua5.4 tests/lightgun_scope_math.lua
--  (or:        lua tests/lightgun_scope_math.lua)
--  Exits non-zero if any assertion fails.
--
--  The plugin keeps its pure helpers in exports._pure so they can be
--  exercised without a MAME runtime.
-- ============================================================================

local script_dir = arg and arg[0] and arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
local plugin_path = script_dir .. "/../plugins/lightgun_scope/init.lua"

local chunk, load_err = loadfile(plugin_path)
if not chunk then
    io.stderr:write("FATAL: cannot load " .. plugin_path .. ": " .. tostring(load_err) .. "\n")
    os.exit(1)
end
local exports = chunk()          -- top level must not need emu/manager
local P = assert(exports._pure, "exports._pure missing")

local passed, failed = 0, 0
local function check(name, cond)
    if cond then
        passed = passed + 1
    else
        failed = failed + 1
        io.write("FAIL: " .. name .. "\n")
    end
end
local function check_eq(name, got, want)
    if got == want then
        passed = passed + 1
    else
        failed = failed + 1
        io.write(string.format("FAIL: %s (got %s, want %s)\n", name, tostring(got), tostring(want)))
    end
end
local function check_bytes(name, str, off, ...)
    local want = { ... }
    local n = select("#", ...)
    local got = { string.byte(str, off, off + n - 1) }
    local ok = (#got == n)
    if ok then
        for i = 1, n do
            if got[i] ~= want[i] then ok = false break end
        end
    end
    if ok then
        passed = passed + 1
    else
        failed = failed + 1
        io.write(string.format("FAIL: %s (bytes at %d: %s, want %s)\n", name, off,
            table.concat(got, ","), table.concat(want, ",")))
    end
end
local function approx(a, b)
    return math.abs(a - b) < 1e-9
end

-- ---------------------------------------------------------------------------
-- clamp
-- ---------------------------------------------------------------------------
check_eq("clamp mid", P.clamp(5, 0, 10), 5)
check_eq("clamp low", P.clamp(-3, 0, 10), 0)
check_eq("clamp high", P.clamp(17, 0, 10), 10)
check_eq("clamp equal", P.clamp(0, 0, 10), 0)

-- ---------------------------------------------------------------------------
-- mask_shift (countr_zero)
-- ---------------------------------------------------------------------------
check_eq("mask_shift 0xffff", P.mask_shift(0xffff), 0)
check_eq("mask_shift 0x0f00", P.mask_shift(0x0f00), 8)
check_eq("mask_shift 0x80000000", P.mask_shift(0x80000000), 31)
check_eq("mask_shift 0x00000001", P.mask_shift(0x00000001), 0)
check_eq("mask_shift 0", P.mask_shift(0), 0)
check_eq("mask_shift nil", P.mask_shift(nil), 0)

-- ---------------------------------------------------------------------------
-- normalize (analog min/max -> [0,1])
-- ---------------------------------------------------------------------------
check("normalize min", P.normalize(0, 0, 0xffff) == 0.0)
check("normalize max", P.normalize(0xffff, 0, 0xffff) == 1.0)
check("normalize half", approx(P.normalize(0x8000, 0, 0xffff), 0x8000 / 0xffff))
check("normalize out-of-range low", P.normalize(-5, 0, 10) == 0.0)
check("normalize out-of-range high", P.normalize(15, 0, 10) == 1.0)
check("normalize degenerate", P.normalize(7, 7, 7) == 0.5)
check("normalize nil", P.normalize(3, nil, 10) == 0.5)

-- ---------------------------------------------------------------------------
-- apply_crosshair (replicates ioport_field::crosshair_read scale/offset)
-- ---------------------------------------------------------------------------
check("crosshair default", approx(P.apply_crosshair(0.5, 1.0, 0.0), 0.5))
check("crosshair scale", approx(P.apply_crosshair(0.5, 2.0, 0.0), 1.0))
check("crosshair offset", approx(P.apply_crosshair(0.25, 1.0, 0.1), 0.35))
-- MAME: if scale < 0 then value = -(1 - value) * scale, i.e. mirror:
--   v=0 -> 1, v=0.5 -> 0.5, v=1 -> 0  (for scale = -1)
check("crosshair negative scale", approx(P.apply_crosshair(0.5, -1.0, 0.0), 0.5))
check("crosshair neg scale mirror 0", approx(P.apply_crosshair(0.0, -1.0, 0.0), 1.0))
check("crosshair neg scale mirror 1", approx(P.apply_crosshair(1.0, -1.0, 0.0), 0.0))
check("crosshair neg scale 2", approx(P.apply_crosshair(0.75, -2.0, 0.0), 0.5))
check("crosshair nil args", approx(P.apply_crosshair(0.5, nil, nil), 0.5))

-- ---------------------------------------------------------------------------
-- axis_to_pixel
-- ---------------------------------------------------------------------------
check_eq("axis 0 -> 0", P.axis_to_pixel(0.0, 320), 0)
check_eq("axis 1 -> 319", P.axis_to_pixel(1.0, 320), 319)
check_eq("axis 0.5 -> 160", P.axis_to_pixel(0.5, 320), 160)
check_eq("axis tiny", P.axis_to_pixel(-0.2, 320), 0)
check_eq("axis big", P.axis_to_pixel(1.5, 320), 319)
check_eq("axis size 1", P.axis_to_pixel(0.0, 1), 0)
check_eq("axis size 1 clamp", P.axis_to_pixel(1.0, 1), 0)

-- ---------------------------------------------------------------------------
-- rgb565 packing
-- ---------------------------------------------------------------------------
check_eq("rgb565 white", P.rgb565_from_rgb(0xff, 0xff, 0xff), 0xffff)
check_eq("rgb565 red", P.rgb565_from_rgb(0xff, 0x00, 0x00), 0xf800)
check_eq("rgb565 green", P.rgb565_from_rgb(0x00, 0xff, 0x00), 0x07e0)
check_eq("rgb565 blue", P.rgb565_from_rgb(0x00, 0x00, 0xff), 0x001f)
check_eq("rgb565 black", P.rgb565_from_rgb(0x00, 0x00, 0x00), 0x0000)
-- (r>>3)<<11 | (g>>2)<<5 | (b>>3) with r=0x10,g=0x20,b=0x30 -> 0x1000|0x100|0x06
check_eq("rgb565 mixed", P.rgb565_from_rgb(0x10, 0x20, 0x30), 0x1106)

-- ---------------------------------------------------------------------------
-- build_header: exactly 16 bytes, LE fields, round-trip
-- ---------------------------------------------------------------------------
local hdr = P.build_header(240, 240, 0, 0, 0x12345678)
check_eq("header size", #hdr, 16)
local magic, w, h, fmt, res, cnt, nextpos = string.unpack("<c4HHHHI", hdr)
check("header magic", magic == "TSCP")
check_eq("header w", w, 240)
check_eq("header h", h, 240)
check_eq("header fmt", fmt, 0)
check_eq("header reserved", res, 0)
check_eq("header counter", cnt, 0x12345678)
check("header full width consumed", nextpos == 17)
-- counter at its max value must survive the u32 round-trip
local hdr2 = P.build_header(240, 240, 0, 0, 0xFFFFFFFF)
local _, _, _, _, _, cnt2 = string.unpack("<c4HHHHI", hdr2)
check_eq("header counter wrap", cnt2, 0xFFFFFFFF)
-- little-endian check: counter 0x12345678 must appear as bytes 78 56 34 12
local b13, b14, b15, b16 = string.byte(hdr, 13, 16)
check("header LE byte order", b13 == 0x78 and b14 == 0x56 and b15 == 0x34 and b16 == 0x12)

-- ---------------------------------------------------------------------------
-- crop_rect
-- ---------------------------------------------------------------------------
-- 320x224 screen, 240x240 crop: window is wider than the screen, so it can
-- only be centered horizontally; vertically it is clamped to y0 = 0.
local x0, y0 = P.crop_rect(200, 150, 320, 224, 240, 240)
check_eq("crop center x0", x0, 80)
check_eq("crop center y0 (window taller than screen)", y0, 0)
-- 640x480 screen, full centering possible
x0, y0 = P.crop_rect(400, 300, 640, 480, 240, 240)
check_eq("crop big-screen x0", x0, 280)
check_eq("crop big-screen y0", y0, 180)
x0, y0 = P.crop_rect(5, 5, 640, 480, 240, 240)
check_eq("crop near-left x0", x0, 0)
check_eq("crop near-top y0", y0, 0)
x0, y0 = P.crop_rect(630, 470, 640, 480, 240, 240)
check_eq("crop near-right x0", x0, 400)
check_eq("crop near-bottom y0", y0, 240)
x0, y0 = P.crop_rect(50, 50, 100, 100, 240, 240) -- screen smaller than crop
check_eq("crop small-screen x0", x0, 0)
check_eq("crop small-screen y0", y0, 0)
x0, y0 = P.crop_rect(160, 112, 320, 224, 240, 240)
check_eq("crop 320x224 x0", x0, 40)
check_eq("crop 320x224 y0", y0, 0)

-- ---------------------------------------------------------------------------
-- crop_to_rgb565: exact pixel conversion + byte order + padding
-- ---------------------------------------------------------------------------
local function mkpixel(r, g, b)
    -- ARGB 0xAARRGGBB as native-endian u32 (matches screen:pixels() output
    -- on a little-endian host; alpha byte ignored by the converter)
    return string.pack("I4", 0xFF000000 | (r << 16) | (g << 8) | b)
end

-- 2x2 source:
--   [red   ] [green ]
--   [blue  ] [white ]
local src = mkpixel(0xff, 0x00, 0x00) .. mkpixel(0x00, 0xff, 0x00)
       .. mkpixel(0x00, 0x00, 0xff) .. mkpixel(0xff, 0xff, 0xff)

-- crop whole 2x2
local payload = P.crop_to_rgb565(src, 2, 2, 0, 0, 2, 2, 0x0000)
check_eq("payload size 2x2", #payload, 2 * 2 * 2)
check_bytes("pixel(0,0) red LE", payload, 1, 0x00, 0xf8)   -- 0xf800 LE
check_bytes("pixel(1,0) green LE", payload, 3, 0xe0, 0x07) -- 0x07e0 LE
check_bytes("pixel(0,1) blue LE", payload, 5, 0x1f, 0x00)  -- 0x001f LE
check_bytes("pixel(1,1) white LE", payload, 7, 0xff, 0xff) -- 0xffff LE

-- crop a sub-rectangle: 1x1 at (1,0) == green
payload = P.crop_to_rgb565(src, 2, 2, 1, 0, 1, 1, 0x0000)
check_eq("sub-crop size", #payload, 2)
check_bytes("sub-crop pixel green", payload, 1, 0xe0, 0x07)

-- padding: request 3x3 from the 2x2 source at origin (0,0) -> black outside
payload = P.crop_to_rgb565(src, 2, 2, 0, 0, 3, 3, 0x0000)
check_eq("padded size", #payload, 3 * 3 * 2)
check_bytes("padded pixel(0,0) red", payload, 1, 0x00, 0xf8)
check_bytes("padded pixel(2,2) black", payload, 17, 0x00, 0x00)
check_bytes("padded bottom row black", payload, 13, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00)

-- padding with a non-black pad value
payload = P.crop_to_rgb565(src, 2, 2, 0, 0, 2, 3, 0xF800)
check_eq("pad color size", #payload, 2 * 3 * 2)
check_bytes("pad color bottom row", payload, 9, 0x00, 0xf8, 0x00, 0xf8)

-- non-string source -> all black
payload = P.crop_to_rgb565(nil, 2, 2, 0, 0, 4, 4, 0x0000)
check_eq("nil source size", #payload, 4 * 4 * 2)
check_bytes("nil source all black", payload, 1, 0x00, 0x00, 0x00, 0x00)

-- ---------------------------------------------------------------------------
-- end-to-end: 320x224 screen, 240x240 crop at (40, 0) -> exactly 115200 bytes
-- (classic lightgun resolution)
-- ---------------------------------------------------------------------------
local sw, sh = 320, 224
local gradient = {}
for y = 0, sh - 1 do
    for x = 0, sw - 1 do
        gradient[#gradient + 1] = mkpixel(x % 256, y % 256, (x + y) % 256)
    end
end
local bigsrc = table.concat(gradient)
local bx0, by0 = P.crop_rect(160, 112, sw, sh, 240, 240)
check_eq("e2e crop x0", bx0, 40)
check_eq("e2e crop y0", by0, 0)
local bigpayload = P.crop_to_rgb565(bigsrc, sw, sh, bx0, by0, 240, 240, 0x0000)
check_eq("e2e payload size", #bigpayload, 240 * 240 * 2)
check_eq("e2e payload size constant", #bigpayload, 115200)
-- spot-check: source pixel at (40,0) -> r=40,g=0,b=40 -> rgb565
local expect_rgb = P.rgb565_from_rgb(40, 0, 40)
check_bytes("e2e pixel(0,0)", bigpayload, 1, expect_rgb & 0xff, expect_rgb >> 8)
-- source pixel at (279,223) == crop pixel (239,223) [crop origin (40,0)]
local expect_rgb2 = P.rgb565_from_rgb(279 % 256, 223 % 256, (279 + 223) % 256)
local off = ((223 * 240) + 239) * 2 + 1
check_bytes("e2e pixel(239,223)", bigpayload, off, expect_rgb2 & 0xff, expect_rgb2 >> 8)
-- crop pixel (239,239) maps to source row 239 which is outside the 224-row
-- source: must be padded black (window taller than the screen)
local offpad = ((239 * 240) + 239) * 2 + 1
check_bytes("e2e padded row 239 black", bigpayload, offpad, 0x00, 0x00)
-- full frame size with header
local full = P.build_header(240, 240, 0, 0, 42) .. bigpayload
check_eq("e2e full frame size", #full, 115216)
check_eq("e2e header magic", full:sub(1, 4), "TSCP")

-- ---------------------------------------------------------------------------
-- micro-benchmark of the crop conversion (informative only)
-- ---------------------------------------------------------------------------
local t0 = os.clock()
local frames = 60
for _ = 1, frames do
    P.crop_to_rgb565(bigsrc, sw, sh, bx0, by0, 240, 240, 0x0000)
end
local dt = (os.clock() - t0) / frames
io.write(string.format("bench: crop 240x240 from 320x224: %.2f ms/frame (~%.0f fps)\n",
    dt * 1000, 1 / dt))

-- ---------------------------------------------------------------------------
io.write(string.format("\n%d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
os.exit(0)
