-- ============================================================================
--  Wire-format test helper (no MAME needed).
--
--  Builds one complete 115216-byte frame exactly as the plugin would send it
--  (16-byte header + 115200-byte RGB565 payload) from a synthetic
--  screen:pixels()-style buffer, and writes it to a file so a Python
--  receiver mimicking unity_bridge.py can validate it.
--
--  Usage: /usr/bin/lua5.4 tests/make_frame.lua [outfile]
-- ============================================================================

local script_dir = arg and arg[0] and arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
local plugin_path = script_dir .. "/../plugins/lightgun_scope/init.lua"
local outfile = arg[1] or "/tmp/lg_frame.bin"

local chunk = assert(loadfile(plugin_path))
local exports = chunk()
local P = assert(exports._pure)

-- Simulate screen:pixels() output for a 320x224 screen: native-endian u32,
-- 0xAARRGGBB per pixel, row-major (little-endian host assumption, matching
-- the plugin's documented byte layout [B,G,R,A] per pixel).
local sw, sh = 320, 224
local function mkpixel(r, g, b)
    return string.pack("I4", 0xFF000000 | (r << 16) | (g << 8) | b)
end
local px = {}
for y = 0, sh - 1 do
    for x = 0, sw - 1 do
        px[#px + 1] = mkpixel((x * 7) % 256, (y * 13) % 256, (x + y * 3) % 256)
    end
end
local buf = table.concat(px)

-- Center crop on a crosshair at (160, 112) -> origin (40, 0) on this screen.
local cx, cy = 160, 112
local x0, y0 = P.crop_rect(cx, cy, sw, sh, 240, 240)
local payload = P.crop_to_rgb565(buf, sw, sh, x0, y0, 240, 240, 0x0000)
local header = P.build_header(240, 240, 0, 0, 7)
local frame = header .. payload

assert(#header == 16, "header size")
assert(#payload == 115200, "payload size")
assert(#frame == 115216, "frame size")

local f = assert(io.open(outfile, "wb"))
f:write(frame)
f:close()
print("wrote " .. #frame .. " bytes to " .. outfile)
print("crop origin: " .. x0 .. "," .. y0 .. "  payload: " .. #payload)
