"""Measure Rekr at rest on a dedicated Mac with no user input."""
import statistics
import subprocess
import time

ram, cpu = [], []
for run in range(4):
    with subprocess.Popen(["build/Rekr.app/Contents/MacOS/rekr"]) as app:
        try:
            time.sleep(5 if not run else 30)
            if app.poll() is not None:
                raise RuntimeError("Rekr exited before sampling")
            if not run:
                continue  # Discard first launch
            samples = []
            for _ in range(60):
                start = time.monotonic()
                raw = subprocess.check_output(
                    ["ps", "-o", "rss=,%cpu=", "-p", str(app.pid)], text=True
                )
                rss, percent = map(float, raw.split())
                samples.append((rss * 1024 / 1e6, percent))
                time.sleep(max(0, 1 - (time.monotonic() - start)))
            ram.append(statistics.mean(x[0] for x in samples))
            cpu.append(statistics.mean(x[1] for x in samples))
            print(f"Run {run}: {ram[-1]:.2f} MB RSS, {cpu[-1]:.2f}% CPU", flush=True)
        finally:
            app.terminate()
            try:
                app.wait(5)
            except subprocess.TimeoutExpired:
                app.kill()
print(f"Median: {statistics.median(ram):.2f} MB RSS, {statistics.median(cpu):.2f}% CPU")
