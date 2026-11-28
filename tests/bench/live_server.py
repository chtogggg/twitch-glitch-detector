"""«Живой эфир» для стенда: отдаёт эталон (MPEG-TS) как идущую трансляцию.

Usage: python3 -I live_server.py <case.ts> <duration_s> <dir>

Эфир начинается при запуске (время t0 пишется в <dir>/t0) и идёт duration_s
секунд. Каждое подключение получает поток не с начала файла, а как у Twitch: с
последнего ключевого кадра видео не позже текущей позиции эфира, перед ним -
таблицы PAT/PMT/SDT. Дальше байты идут не быстрее эфира: байт со смещением X
уходит не раньше t0 + X / скорость (у эталонов постоянная скорость TS, -muxrate).
Подключения независимы, как буфер и детектор скрипта. Когда эфир кончился -
404. Порт - в <dir>/port, подключения - в <dir>/server.log; там же, насколько
клиент отставал от эфира (не успевал читать - запись в сокет ждала): у детектора
скрипта это значит, что он не успевает за эфиром и время обнаружения завышено.
"""
import bisect
import http.server
import os
import socket
import socketserver
import sys
import time

path, duration, wdir = sys.argv[1], float(sys.argv[2]), sys.argv[3]
data = open(path, "rb").read()
TS = 188
if len(data) < TS or data[0] != 0x47:
    sys.exit("не MPEG-TS: " + path)
rate = len(data) / duration          # байт в секунду
CHUNK = 64 * TS


def pid_of(p):
    return ((data[p + 1] & 0x1F) << 8) | data[p + 2]


def payload_at(p):
    """Смещение полезной нагрузки пакета (после заголовка и adaptation field)."""
    afc = (data[p + 3] >> 4) & 3
    off = p + 4
    if afc & 2:
        off += 1 + data[p + 4]
    return off if afc & 1 else None


def section(p):
    """Начало секции PSI в пакете с PUSI (после pointer_field)."""
    off = payload_at(p)
    if off is None or not data[p + 1] & 0x40:
        return None
    return off + 1 + data[off]


# PAT -> PID таблицы PMT, PMT -> PID видео (H.264, stream_type 0x1b)
pmt_pid = video_pid = None
first = {}                            # PID -> смещение первого пакета (PAT, PMT, SDT)
for p in range(0, len(data) - TS + 1, TS):
    pid = pid_of(p)
    if pid in (0x0000, 0x0011) or pid == pmt_pid:
        first.setdefault(pid, p)
    if pid == 0 and pmt_pid is None and (s := section(p)) is not None:
        n = ((data[s + 1] & 0x0F) << 8) | data[s + 2]
        for e in range(s + 8, s + 3 + n - 4, 4):
            if (data[e] << 8 | data[e + 1]) != 0:
                pmt_pid = ((data[e + 2] & 0x1F) << 8) | data[e + 3]
                break
    elif pid == pmt_pid and video_pid is None and (s := section(p)) is not None:
        n = ((data[s + 1] & 0x0F) << 8) | data[s + 2]
        e = s + 12 + (((data[s + 10] & 0x0F) << 8) | data[s + 11])
        while e < s + 3 + n - 4:
            if data[e] == 0x1B:
                video_pid = ((data[e + 1] & 0x1F) << 8) | data[e + 2]
                break
            e += 5 + (((data[e + 3] & 0x0F) << 8) | data[e + 4])
    if video_pid is not None and 0x0011 in first:
        break
if video_pid is None:
    sys.exit("в потоке нет видео H.264: " + path)

# Ключевые кадры: пакет видео с random_access_indicator (ffmpeg ставит его на
# начало PES ключевого кадра).
keys = [p for p in range(0, len(data) - TS + 1, TS)
        if pid_of(p) == video_pid and (data[p + 3] & 0x20) and data[p + 4] and (data[p + 5] & 0x40)]
if not keys:
    sys.exit("в потоке нет ключевых кадров: " + path)
head_pids = [pid for pid in (0x0000, 0x0011, pmt_pid) if pid in first]


def header_for(start):
    """PAT/(SDT)/PMT перед потоком, счётчики непрерывности - на шаг раньше
    следующих таких же пакетов после start, чтобы демуксер не видел разрыва."""
    out = bytearray()
    for pid in head_pids:
        pkt = bytearray(data[first[pid]:first[pid] + TS])
        cc = None
        for p in range(start, min(len(data), start + 4000 * TS), TS):
            if pid_of(p) == pid:
                cc = data[p + 3] & 0x0F
                break
        if cc is not None:
            pkt[3] = (pkt[3] & 0xF0) | ((cc - 1) & 0x0F)
        out += pkt
    return bytes(out)


t0 = time.time()
log = open(os.path.join(wdir, "server.log"), "a", buffering=1)


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        now = time.time()
        live = int((now - t0) * rate)
        if live >= len(data):
            self.send_error(404, "offline")
            log.write(f"{now:.3f} 404 {self.client_address[1]}\n")
            return
        i = bisect.bisect_right(keys, live) - 1
        start = keys[max(i, 0)]
        log.write(f"{now:.3f} GET {self.client_address[1]} эфир {now - t0:.2f} с, с ключевого кадра {start / rate:.2f} с\n")
        # маленький буфер сокета: медленный клиент сразу виден по ожиданию записи
        self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 256 * 1024)
        self.send_response(200)
        self.send_header("Content-Type", "video/mp2t")
        self.send_header("Connection", "close")
        self.end_headers()
        sent, lag = start, 0.0
        try:
            self.wfile.write(header_for(start))
            while sent < len(data):
                end = min(sent + CHUNK, len(data))
                due = t0 + end / rate
                if due > time.time():
                    time.sleep(due - time.time())
                self.wfile.write(data[sent:end])
                if due > now + 3:          # первые секунды - разгон клиента
                    lag = max(lag, time.time() - due)
                sent = end
        except (BrokenPipeError, ConnectionResetError):
            pass
        log.write(f"{time.time():.3f} END {self.client_address[1]} отдано до {sent / rate:.2f} с, отставал до {lag:.1f} с\n")

    def log_message(self, *a):
        pass


class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


srv = S(("127.0.0.1", 0), H)
for name, val in (("t0", f"{t0:.3f}"), ("port", str(srv.server_address[1]))):
    with open(os.path.join(wdir, name + ".tmp"), "w") as f:
        f.write(val + "\n")
    os.replace(os.path.join(wdir, name + ".tmp"), os.path.join(wdir, name))
srv.serve_forever()
