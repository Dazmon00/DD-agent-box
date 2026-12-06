"""Socket-activated HTTPS CONNECT proxy for the Claude network namespace."""
import asyncio
import ipaddress
import socket
from pathlib import Path

POLICY = Path("/etc/claude-box/domains")
CLIENT_LIMIT = 96


async def connect_public(host):
    loop = asyncio.get_running_loop()
    addresses = await loop.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
    for family, _, _, _, address in addresses:
        ip = ipaddress.ip_address(address[0])
        if not ip.is_global or ip.is_multicast or getattr(ip, "ipv4_mapped", None):
            continue
        try:
            # Dial the numeric address we validated, without another DNS lookup.
            return await asyncio.wait_for(asyncio.open_connection(str(ip), 443, family=family), 8)
        except OSError:
            continue
    raise OSError("No public upstream reachable")


async def pump(reader, writer):
    while chunk := await reader.read(65536):
        writer.write(chunk)
        await writer.drain()
    if writer.can_write_eof():
        writer.write_eof()


async def serve():
    allowed = set(POLICY.read_text().splitlines())
    clients = set()

    async def handle(reader, writer):
        upstream = None
        tasks = []
        active = asyncio.current_task()
        try:
            if len(clients) >= CLIENT_LIMIT:
                return
            clients.add(active)
            header = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 8)
            line = header.split(b"\r\n", 1)[0].decode("ascii").split()
            if (len(line) != 3 or line[0] != "CONNECT" or line[2] not in {"HTTP/1.0", "HTTP/1.1"}
                    or not line[1].endswith(":443") or line[1][:-4].lower() not in allowed):
                writer.write(b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n")
                await writer.drain()
                return
            remote, upstream = await asyncio.wait_for(connect_public(line[1][:-4].lower()), 20)
            writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            await writer.drain()
            tasks = [asyncio.create_task(pump(reader, upstream)), asyncio.create_task(pump(remote, writer))]
            await asyncio.wait_for(asyncio.gather(*tasks), 14400)
        except (OSError, ValueError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError):
            if upstream is None and not writer.is_closing():
                writer.write(b"HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n")
        finally:
            for task in tasks:
                task.cancel()
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)
            if upstream:
                upstream.close()
            writer.close()
            clients.discard(active)

    # systemd owns the filesystem socket and passes it as fd 3.
    server = await asyncio.start_unix_server(handle, sock=socket.socket(fileno=3), limit=8192)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(serve())
