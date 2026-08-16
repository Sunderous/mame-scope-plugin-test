import socket
import struct
import usb.core
import usb.util
import sys
import time

HOST = "127.0.0.1"
PORT = 5005

WIDTH = 240
HEIGHT = 240
HEADER_SIZE = 16
PAYLOAD_SIZE = WIDTH * HEIGHT * 2
FRAME_SIZE = HEADER_SIZE + PAYLOAD_SIZE

print("Looking for ESP32-P4 device...")
dev = usb.core.find(idVendor=0x303A, idProduct=0x4001)
if dev is None:
    print("ERROR: ESP device not found. Is the high-speed cable plugged in and WinUSB installed?")
    sys.exit(1)

print("ESP device found")
dev.set_configuration()

cfg = dev.get_active_configuration()
intf = cfg[(0, 0)]
ep_out = usb.util.find_descriptor(
    intf,
    custom_match=lambda e: usb.util.endpoint_direction(e.bEndpointAddress) == usb.util.ENDPOINT_OUT
)

if ep_out is None:
    print("ERROR: Could not find OUT endpoint")
    sys.exit(1)

print(f"USB OUT endpoint: 0x{ep_out.bEndpointAddress:02x}")
print(f"Starting TCP server on {HOST}:{PORT}")
print("Waiting for Unity to connect...\n")

server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind((HOST, PORT))
server.listen(1)

conn, addr = server.accept()
print(f"Unity connected from {addr}")

try:
    while True:
        # Receive exact frame size
        data = b""
        while len(data) < FRAME_SIZE:
            chunk = conn.recv(FRAME_SIZE - len(data))
            if not chunk:
                raise ConnectionError("Unity disconnected")
            data += chunk

        # Forward to USB
        offset = 0
        while offset < len(data):
            chunk = data[offset:offset+512]
            written = ep_out.write(chunk)
            offset += written

        print(f"Forwarded frame ({len(data)} bytes)", end="\r")

except KeyboardInterrupt:
    print("\nStopped by user")
except Exception as e:
    print(f"\nError: {e}")
finally:
    conn.close()
    server.close()
    print("Bridge closed")