"""Explicitly launched loopback helper. No downloads, model switches, or audio playback."""
import argparse
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from .contracts import decode_audio, validate_context, validate_envelope
from .runtime import Runtime, DEFAULT_CACHE, MANIFEST


def handler_for(runtimes, max_pending=5, queue_wait_seconds=2):
    lock = threading.Lock()
    slots = threading.BoundedSemaphore(max_pending)

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"

        def reply(self, status, value):
            data = json.dumps(value, allow_nan=False).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path != "/health":
                return self.reply(404, {"error": "Unknown endpoint"})
            self.reply(200, {"schemaVersion": 1, "models": {k: v.provenance for k, v in runtimes.items()}})

        def do_POST(self):
            self.connection.settimeout(4)
            # Browser pages cannot submit samples or occupy the model through this helper.
            host = self.headers.get("Host", "").split(":")[0]
            if self.headers.get("Origin") or host != "127.0.0.1":
                return self.reply(403, {"error": "Native loopback clients only"})
            if self.headers.get("Content-Type", "").split(";")[0] != "application/json" or self.headers.get("Transfer-Encoding"):
                return self.reply(400, {"error": "JSON with Content-Length required"})
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= 16 * 1024 * 1024:
                    raise ValueError("Request exceeds limits")
                body = json.loads(self.rfile.read(length))
                validate_envelope(body)
                model = body["model"]
                if self.path == "/v1/route-advice":
                    if model not in ("d1-2b", "joey-1", "clef-flash"):
                        raise ValueError("Unsupported decision model")
                    validate_context(body.get("context"))
                elif self.path == "/v1/audio-classify":
                    samples, rate = decode_audio(body)
                else:
                    return self.reply(404, {"error": "Unknown endpoint"})
            except (ValueError, TypeError, KeyError, OverflowError) as error:
                return self.reply(400, {"error": str(error)})
            if model not in runtimes:
                return self.reply(503, {"error": "Model not loaded; restart helper with --model. Downloads are explicit."})
            # Three audio sources and two shadow requests can arrive on the same
            # polling tick. Bound that burst instead of starving all but the first.
            if not slots.acquire(blocking=False):
                return self.reply(503, {"error": "Provider busy; bounded request capacity reached"})
            acquired = False
            try:
                acquired = lock.acquire(timeout=queue_wait_seconds)
                if not acquired:
                    return self.reply(503, {"error": "Provider busy; request wait limit reached"})
                validate_envelope(body)  # Waiting never refreshes an observation.
                runtime = runtimes[model]
                if self.path == "/v1/route-advice":
                    result, _, _ = runtime.route(body["context"], body["observedAt"])
                else:
                    result, _, _, _ = runtime.audio(samples, rate, body["observedAt"])
                # Echo observation time exactly; completion time never refreshes stale audio.
                self.reply(200, result)
            except Exception as error:
                self.reply(503, {"error": f"Provider failed: {type(error).__name__}: {error}"})
            finally:
                if acquired:
                    lock.release()
                slots.release()

        def log_message(self, fmt, *args):
            pass  # Never log app metadata or captured samples.

    return Handler


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", choices=MANIFEST["models"], action="append", required=True)
    p.add_argument("--cache", default=str(DEFAULT_CACHE))
    p.add_argument("--device", choices=("mps", "cpu", "cuda"), default="mps")
    p.add_argument("--port", type=int, default=8766)
    args = p.parse_args()
    runtimes = {m: Runtime(m, args.cache, args.device) for m in dict.fromkeys(args.model)}
    server = ThreadingHTTPServer(("127.0.0.1", args.port), handler_for(runtimes))
    server.daemon_threads = True
    print(f"Ready on http://127.0.0.1:{args.port}; loaded {', '.join(runtimes)}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
