"""大金原厂 TCP OTA 协议核心（零第三方依赖，无 GUI 依赖）。"""
import hashlib
from pathlib import Path
import socket
import struct
import time


def recv_exact(sock: socket.socket, count: int) -> bytes:
    buf = bytearray()
    while len(buf) < count:
        part = sock.recv(count - len(buf))
        if not part:
            raise RuntimeError("设备提前断开了连接")
        buf.extend(part)
    return bytes(buf)


def check_image(path: Path) -> tuple[bytes, str]:
    data = path.read_bytes()
    if not (24 <= len(data) <= 0x180000 and data[0] == 0xE9 and data[12:14] == b"\x00\x00"):
        raise ValueError("不是有效的经典 ESP32 应用镜像（需 0xE9 头且 ≤ 1.5 MiB，非 factory.bin）")
    if data[-3:] == b"End" and len(data) % 1024 == 3:
        raise ValueError("镜像末尾与协议结束符冲突，请重新编译")
    return data, hashlib.sha256(data).hexdigest()


class StockOTAClient:
    def __init__(self, host: str, log=print, progress=None):
        self.host = host
        self.log = log
        self.progress = progress or (lambda pct, msg="": None)

    def _connect(self) -> socket.socket:
        s = socket.create_connection((self.host, 8555), timeout=4)
        s.settimeout(15)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return s

    def probe_version(self, version: str) -> bool:
        with self._connect() as s:
            s.sendall(b"Kit2 Version Up")
            if recv_exact(s, 4) != b"Okey":
                raise RuntimeError("设备未返回 Okey（OTA 服务未就绪，请重新按 RESET 三连按）")
            s.sendall(version.encode("ascii"))
            reply = bytearray()
            while len(reply) < 4:
                part = s.recv(4 - len(reply))
                if not part:
                    if reply == b"No":
                        return False
                    raise RuntimeError(f"版本应答不完整: {bytes(reply)!r}")
                reply.extend(part)
                if reply == b"ToDo":
                    return True
                if not any(x.startswith(reply) for x in (b"No", b"ToDo")):
                    raise RuntimeError(f"未知版本应答: {bytes(reply)!r}")
            return False

    def sniff(self) -> str | None:
        self.log(f"正在嗅探 {self.host}:8555 ...")
        try:
            with self._connect():
                self.log("● TCP 8555 端口在线，开始无损探测版本标签（不发送固件）...")
        except Exception as e:
            raise RuntimeError(f"无法连接 {self.host}:8555（{e}）。请确认已连 daikin! 热点并按 RESET 三连按。")

        for start, end in ((10, 40), (41, 80)):
            for n in range(start, end + 1):
                ver = f"SV.02.00.01.{n:02d}"
                self.log(f"  测试 {ver} ...")
                if self.probe_version(ver):
                    self.log(f"● 设备接受标签：{ver}（推测当前版本低于此标签）")
                    return ver
                time.sleep(0.15)
        raise RuntimeError("未探测到可接受版本标签")

    def upload(self, image: bytes, version: str) -> None:
        self.log(f"开始刷写 {len(image)} 字节固件（标签 {version}），请勿断电...")
        with self._connect() as s:
            s.sendall(b"Kit2 Version Up")
            if recv_exact(s, 4) != b"Okey":
                raise RuntimeError("握手失败")
            s.sendall(version.encode("ascii"))
            if recv_exact(s, 4) != b"ToDo":
                raise RuntimeError("版本标签被拒绝")

            acked = 0
            last_pct = -1
            for offset in range(0, len(image), 1024):
                chunk = image[offset:offset + 1024]
                s.sendall(chunk)
                got = 0
                while got < len(chunk):
                    length, = struct.unpack("<I", recv_exact(s, 4))
                    if not 0 < length <= len(chunk) - got:
                        raise RuntimeError(f"偏移 {offset} 处收到非法 ACK: {length}")
                    got += length
                acked += got
                pct = acked * 100 // len(image)
                if pct != last_pct:
                    last_pct = pct
                    self.progress(pct, f"已发送 {acked}/{len(image)} 字节 ({pct}%)")

            total = sum(image) & 0xFFFFFFFF
            while total > 255:
                total = (total & 255) + (total >> 8)
            checksum = (~total) & 255
            s.sendall(b"End")
            time.sleep(3)
            s.sendall(bytes([checksum]))
            reply = recv_exact(s, 2)
            if reply != b"OK":
                raise RuntimeError(f"设备拒绝刷写: {reply!r}")
        self.progress(100, "刷写成功！设备正在重启")
        self.log("✅ 刷写成功！设备正在重启进入新固件（MJWSD07MMC）。")
