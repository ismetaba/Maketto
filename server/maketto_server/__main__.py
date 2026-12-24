"""python -m maketto_server"""
import argparse
import socket

import uvicorn

from . import design
from .app import make_app


def addresses(port):
    name = socket.gethostname()
    if name.endswith(".local"):
        yield f"http://{name}:{port}"
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 9))              # sends nothing; picks the LAN interface
            yield f"http://{s.getsockname()[0]}:{port}"
    except OSError:
        pass


if __name__ == "__main__":
    args = argparse.ArgumentParser()
    args.add_argument("--port", type=int, default=8000)
    port = args.parse_args().port
    app = make_app()
    print("\nMaketto sunucusu\n  Adres:", "\n     ya da ".join(addresses(port)) or f"http://localhost:{port}")
    print("  Eşleştirme kodu:", app.state.code)
    print("  Gemini anahtarı:", "var" if design.api_key() else "YOK (server/.env dosyasına GEMINI_API_KEY=... yazın)")
    print("  Durdurmak için: Ctrl-C\n", flush=True)
    uvicorn.run(app, host="0.0.0.0", port=port, log_level="warning")
