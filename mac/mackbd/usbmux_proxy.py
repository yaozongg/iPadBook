#!/usr/bin/python3 -I
"""ssh ProxyCommand: connect to a device's TCP port over USB via usbmuxd.
usage: usbmux_proxy.py <UDID|any> <port>   (exit 1 if the device is not on USB; any = first USB device)"""
import socket, struct, plistlib, sys, os, select
SOCK = '/var/run/usbmuxd'
def msg(s, d, tag=1):
    p = plistlib.dumps(d); s.sendall(struct.pack('<IIII', 16 + len(p), 1, 8, tag) + p)
    h = b''
    while len(h) < 16:
        c = s.recv(16 - len(h))
        if not c: raise EOFError
        h += c
    n = struct.unpack('<I', h[:4])[0] - 16; b = b''
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c: raise EOFError
        b += c
    return plistlib.loads(b)
def main():
    udid, port = sys.argv[1], int(sys.argv[2])
    base = {'ClientVersionString': 'mackbd', 'ProgName': 'mackbd'}
    s = socket.socket(socket.AF_UNIX); s.connect(SOCK)
    devs = msg(s, dict(base, MessageType='ListDevices')).get('DeviceList', [])
    s.close()
    dev = [d for d in devs if (udid == 'any' or d['Properties'].get('SerialNumber', '').replace('-', '') == udid.replace('-', ''))
           and d['Properties'].get('ConnectionType') == 'USB']
    if not dev: sys.exit(1)
    s = socket.socket(socket.AF_UNIX); s.connect(SOCK)
    r = msg(s, dict(base, MessageType='Connect', DeviceID=dev[0]['DeviceID'],
                    PortNumber=((port & 0xff) << 8) | (port >> 8)))
    if r.get('Number', 1) != 0: sys.exit(1)
    fi, fo = sys.stdin.fileno(), sys.stdout.fileno()
    while True:
        rd, _, _ = select.select([fi, s], [], [])
        if fi in rd:
            d = os.read(fi, 65536)
            if not d: s.shutdown(socket.SHUT_WR); fi = -1
            else: s.sendall(d)
        if s in rd:
            d = s.recv(65536)
            if not d: break
            os.write(fo, d)
        if fi == -1:
            rd = [s]
            while True:
                d = s.recv(65536)
                if not d: return
                os.write(fo, d)
if __name__ == '__main__':
    main()
