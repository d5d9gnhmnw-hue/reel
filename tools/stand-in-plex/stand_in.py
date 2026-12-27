"""Stand-in for a Plex media server and for plex.tv, on 127.0.0.1 only. See README.md. Start: python3 -I stand_in.py"""
import argparse
import json
import os
import shutil
import signal
import sys
import tempfile
import time

sys.dont_write_bytecode = True  # nothing is left behind in tools/
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))  # -I leaves the script's folder out

from app import App  # noqa: E402
from certs import make_certificates  # noqa: E402


def arguments():
    p = argparse.ArgumentParser(allow_abbrev=False)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--media", action="append", default=[], help="file served as media part; repeat for more (default: Fixtures/)")
    p.add_argument("--subtitle", help="file served as outside subtitle (default: Fixtures/pattern.srt)")
    p.add_argument("--real-durations", action="store_true", help="say the file's running time, not an invented one")
    p.add_argument("--tls", choices=["full", "missing-link"], help="https for the media server, with throwaway certificates")
    p.add_argument("--seconds", type=float, default=900, help="end by itself after this long")
    p.add_argument("--parent", type=int, help="end when this process is gone (default: the one that started it)")
    return p.parse_args()


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False


def main():
    args = arguments()
    first_parent = os.getppid()
    deadline = time.monotonic() + args.seconds
    stop = []
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, lambda *_: stop.append(True))

    folder = tempfile.mkdtemp(prefix="stand-in-plex-") if args.tls else None
    try:
        certificates = make_certificates(folder, args.tls) if args.tls else None
        app = App(args, certificates)
        ready = app.start()
        print(json.dumps(ready), flush=True)
        while not stop and time.monotonic() < deadline:
            if args.parent is not None and not alive(args.parent):
                break
            if args.parent is None and os.getppid() != first_parent:
                break
            time.sleep(0.2)
    finally:
        if folder:
            shutil.rmtree(folder, ignore_errors=True)
    os._exit(0)  # answering threads may be asleep in a fault; nothing is left to save


if __name__ == "__main__":
    main()
