"""Build the iOS Vita3K bridge with both Dynarmic and the Unicorn TCI interpreter."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

VEEB = "9f18e4ecbc06b7d3b787516e537937b6f00438af"
UNICORN = "a2dfdfa01546f57f45e6afec2384ef34b4de9044"
VION = "0e5a61c8ecf7a0c5a9edc34c4b3257885b0d2550"
ARCHIVES = (
    ("veebteam/Veeb", VEEB, "60482cda340e61f510965b80a5e83b79a43c866dd29957bf3749db96db211d39", "."),
    ("justjake/unicorn", UNICORN, "7b5811308fe4811b81c972a7226681eb444bffa42f8f7a2698339f5fcd396eb5", "external/unicorn"),
)
ADAPTER = {
    "src/unicorn_cpu.cpp": "c6374688ed033fdc6ef010d2aa13ba7d4779b15584bf9578ac36517565c66572",
    "include/cpu/impl/unicorn_cpu.h": "04c19285669bf800246bfb8abe38f5e29ef51f4315fa1d20c3408a3ff18d8a9a",
}

def stage_vita_core(cache, executable, destination, fetch):
    patch = Path(__file__).with_name("patches") / "vita3k-ios-interpreter.patch"
    revision = hashlib.sha256(Path(__file__).read_bytes() + patch.read_bytes()).hexdigest()[:16]
    cached = cache / ("Veeb-TCI-" + revision)
    if not cached.is_dir():
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            work = Path(tmp)
            source = work / "src"
            for repo, commit, digest, folder in ARCHIVES:
                archive = cache / (commit + ".tar.gz")
                fetch(f"https://api.github.com/repos/{repo}/tarball/{commit}", archive, digest)
                target = source / folder
                target.mkdir(parents=True, exist_ok=True)
                subprocess.run(["tar", "xzf", archive, "-C", target, "--strip-components", "1"], check=True)
            for name, digest in ADAPTER.items():
                blob = cache / (VION + "-" + Path(name).name)
                url = f"https://api.github.com/repos/vion-app-org/Vion/contents/vita3k/cpu/{name}?ref={VION}"
                fetch(url, blob, digest, headers={"Accept": "application/vnd.github.raw+json"})
                shutil.copyfile(blob, source / "vita3k/cpu" / name)
            subprocess.run(["patch", "--batch", "-p1", "-i", patch.resolve()], cwd=source, stdin=subprocess.DEVNULL, check=True)
            python = next((p for n in ("python3.14", "python3.13", "python3.12") if (p := shutil.which(n))), None)
            if not python and shutil.which("uv"):
                python = subprocess.check_output(["uv", "python", "find", ">=3.12"], text=True).strip()
            if not python:
                raise RuntimeError("Building Vita3K requires a host Python 3.12 or later")
            env = dict(os.environ, ARCHFLAGS="-arch arm64")
            subprocess.run(["cmake", "--preset", "ios-device", "-DUSE_LTO=NEVER",
                            "-D_VITA3K_HOST_PYTHON3=" + python, "-D_VITA3K_MODERN_PYTHON3=" + python],
                           cwd=source, env=env, check=True)
            subprocess.run(["cmake", "--build", "--preset", "ios-device", "--target", "vita3k",
                            "--parallel", str(min(os.cpu_count() or 1, 8))], cwd=source, env=env, check=True)
            staged = work / "result"
            staged.mkdir()
            binary = staged / "Vita3KCore"
            shutil.copyfile(source / "build/ios-device/vita3k/libVita3KCore.dylib", binary)
            subprocess.run(["xcrun", "strip", "-x", binary], check=True)
            for license_file in ("COPYING", "COPYING.LGPL2", "COPYING_GLIB"):
                shutil.copyfile(source / "external/unicorn" / license_file, staged / ("Unicorn-" + license_file))
            try:
                staged.rename(cached)
            except OSError:
                if not cached.is_dir():
                    raise
    shutil.copyfile(cached / "Vita3KCore", executable)
    for notice in cached.glob("Unicorn-*"):
        shutil.copyfile(notice, destination / notice.name)
    (destination / "Vita3K-interpreter-SOURCE.txt").write_text(
        f"https://github.com/veebteam/Veeb/tree/{VEEB}\n"
        f"https://github.com/vion-app-org/Vion/tree/{VION}\n"
        f"https://github.com/justjake/unicorn/tree/{UNICORN}\n"
    )
