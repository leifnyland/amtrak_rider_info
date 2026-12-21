#!/usr/bin/env python3
"""Mock Icomera onboard-GPS feed for off-train testing.

Serves GET /api/jsonp/position/ on 127.0.0.1:8787 in the same JSONP shape as
https://www.ombord.info: `({...});` with all values as strings.

Simulated train starts near Alexandria VA (38.8055, -77.0865), heads NE at
course 45 deg, accelerates 0 -> 35 m/s at 0.6 m/s^2, then cruises. Each
5-minute cycle restarts from the origin, so the position and speed keep changing
with wall-clock time.
"""
import json
import math
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST, PORT = "127.0.0.1", 8787
START_LAT, START_LON = 38.8055, -77.0865
COURSE_DEG = 45.0
ACCEL = 0.6          # m/s^2
V_MAX = 35.0         # m/s
CYCLE_S = 300.0      # restart the run every 5 minutes
M_PER_DEG_LAT = 111_320.0

T_START = time.time()


def state(now):
    """Return (distance_m, speed_mps) for the current point in the cycle."""
    t = (now - T_START) % CYCLE_S
    t_acc = V_MAX / ACCEL
    if t < t_acc:
        speed = ACCEL * t
        dist = 0.5 * ACCEL * t * t
    else:
        speed = V_MAX
        dist = 0.5 * ACCEL * t_acc * t_acc + V_MAX * (t - t_acc)
    return dist, speed


def position_payload(now):
    dist, speed = state(now)
    course = math.radians(COURSE_DEG)
    north = dist * math.cos(course)
    east = dist * math.sin(course)
    lat = START_LAT + north / M_PER_DEG_LAT
    lon = START_LON + east / (M_PER_DEG_LAT * math.cos(math.radians(START_LAT)))
    fields = {
        "time": str(int(now)),
        "age": "0",
        "latitude": f"{lat:.6f}",
        "longitude": f"{lon:.6f}",
        "altitude": "20",
        "speed": f"{speed:.2f}",
        "cmg": f"{COURSE_DEG:.1f}",
        "satellites": "9",
        "mode": "3",
    }
    return "(" + json.dumps(fields) + ");"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.split("?", 1)[0] != "/api/jsonp/position/":
            self.send_error(404)
            return
        body = position_payload(time.time()).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/javascript; charset=utf-8")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass  # keep the terminal quiet


if __name__ == "__main__":
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"mock feed on http://{HOST}:{PORT}/api/jsonp/position/", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
