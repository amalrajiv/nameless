#!/usr/bin/env python3
"""S1 probe proxy: SOCKS5 on 127.0.0.1 that requires username/password auth and logs every
request as one JSON line. Modes:
  deny    -> every CONNECT is refused after logging (any page request that still succeeds went direct)
  forward -> CONNECT is forwarded to the real destination
UDP ASSOCIATE and BIND are always refused and logged.
Usage: socks_probe.py <port> <mode> <user> <password> <logfile>
"""
import asyncio, json, socket, sys, time

PORT, MODE, USER, PASSWORD, LOG = int(sys.argv[1]), sys.argv[2], sys.argv[3].encode(), sys.argv[4].encode(), sys.argv[5]

def log(**entry):
    entry["t"] = round(time.time(), 3)
    with open(LOG, "a") as f:
        f.write(json.dumps(entry) + "\n")

async def pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass

async def handle(reader, writer):
    try:
        ver, n = await reader.readexactly(2)
        methods = list(await reader.readexactly(n))
        if ver != 5:
            log(event="not-socks5", version=ver); writer.close(); return
        if 2 not in methods:
            log(event="no-credentials-offered", methods=methods)
            writer.write(b"\x05\xff"); await writer.drain(); writer.close(); return
        writer.write(b"\x05\x02"); await writer.drain()
        _, ulen = await reader.readexactly(2)
        user = await reader.readexactly(ulen)
        (plen,) = await reader.readexactly(1)
        password = await reader.readexactly(plen)
        if user != USER or password != PASSWORD:
            log(event="bad-credentials")
            writer.write(b"\x01\x01"); await writer.drain(); writer.close(); return
        writer.write(b"\x01\x00"); await writer.drain()

        ver, cmd, _, atyp = await reader.readexactly(4)
        if atyp == 1:
            host = socket.inet_ntop(socket.AF_INET, await reader.readexactly(4)); kind = "ipv4"
        elif atyp == 3:
            (hlen,) = await reader.readexactly(1)
            host = (await reader.readexactly(hlen)).decode(errors="replace"); kind = "domain"
        elif atyp == 4:
            host = socket.inet_ntop(socket.AF_INET6, await reader.readexactly(16)); kind = "ipv6"
        else:
            log(event="bad-atyp", atyp=atyp); writer.close(); return
        port = int.from_bytes(await reader.readexactly(2), "big")
        command = {1: "connect", 2: "bind", 3: "udp-associate"}.get(cmd, f"cmd-{cmd}")
        log(event="request", command=command, address_type=kind, host=host, port=port, mode=MODE)

        if cmd != 1:
            writer.write(b"\x05\x07\x00\x01" + b"\x00" * 6); await writer.drain(); writer.close(); return
        if MODE == "deny":
            writer.write(b"\x05\x02\x00\x01" + b"\x00" * 6); await writer.drain(); writer.close(); return
        try:
            up_reader, up_writer = await asyncio.wait_for(asyncio.open_connection(host, port), 15)
        except Exception as e:
            log(event="upstream-failed", host=host, port=port, error=type(e).__name__)
            writer.write(b"\x05\x05\x00\x01" + b"\x00" * 6); await writer.drain(); writer.close(); return
        writer.write(b"\x05\x00\x00\x01" + b"\x00" * 6); await writer.drain()
        await asyncio.gather(pipe(reader, up_writer), pipe(up_reader, writer))
    except asyncio.IncompleteReadError:
        pass
    except Exception as e:
        log(event="error", error=type(e).__name__)

async def main():
    server = await asyncio.start_server(handle, "127.0.0.1", PORT)
    log(event="listening", port=PORT, mode=MODE)
    async with server:
        await server.serve_forever()

asyncio.run(main())
