"""Local-only source and release-profile checks. Run only on trusted local changes."""
from concurrent.futures import ThreadPoolExecutor
import ctypes
from hashlib import sha256
import json
from contextlib import chdir
import os
from pathlib import Path
import platform
import re
from shutil import which
import subprocess
import sys
from tempfile import NamedTemporaryFile, TemporaryDirectory, TemporaryFile, gettempdir
from threading import Event, Lock
import time
import tomllib
from xml.etree import ElementTree


def require(ok, detail):
    if not ok:
        raise SystemExit(f"FAIL: {detail}")


def output(*cmd):
    return subprocess.check_output(cmd, text=True).strip()


# Compilers use every processor. Other gates on this Mac may be running tests that
# must keep time, so builds only take what those leave.
GENTLY = ("nice", "-n", "10")


def cargo(command, *args):
    subprocess.run([*(() if command == "test" else GENTLY), "cargo", command, "--locked", "--offline", *args], check=True)


def source():
    # These tests mostly wait for Git, so they run beside the compilers.
    with subprocess.Popen([sys.executable, "-B", "-m", "unittest", "-q", "scripts.test_check"]) as tests:
        code()
    require(tests.returncode == 0, "tests of this gate")
    print("PASS mpx/source", flush=True)


def code():
    subprocess.run(["cargo", "fmt", "--all", "--", "--check"], check=True)
    manifest = tomllib.loads(Path("Cargo.toml").read_text())
    lock = tomllib.loads(Path("Cargo.lock").read_text())
    package = manifest["package"]
    require(package["publish"] is False and lock["package"] == [
        {"name": "mpx-client", "version": package["version"]}], "dependency or identity change")
    for flags in [[], ["--no-default-features"]]:
        cargo("clippy", "--all-targets", *flags, "--", "-D", "warnings")
        cargo("test", *flags)
    if sys.platform == "darwin":
        cargo("clippy", "--features", "apple", "--all-targets", "--", "-D", "warnings")
        cargo("test", "--features", "apple", "--lib")


def cli(binary, renderer):
    def run(*args, status=0):
        p = subprocess.run([binary, *args], capture_output=True, timeout=10)
        require(p.returncode == status, f"exit {p.returncode}")
        require(not (p.stdout if status else p.stderr), "unexpected output")
        data = json.loads(p.stderr if status else p.stdout)
        require(data["schema"] == 1, "CLI schema")
        return data

    info = run()
    require(info == run("discover") == run("--help") and not info["network"], "discovery")
    effects = {row["argv"][0]: row["effect"] for row in info["commands"]}
    expected = {"discover": "read", "snapshot": "read"}
    if renderer:
        expected["play"] = "output"
    require(effects == expected, "unexpected command profile")
    state = run("snapshot", "--fixture")
    a, b = state["libraries"]
    require(state["source"] == "fixture" and a["server"] != b["server"]
            and a | {"server": b["server"]} == b, "fixture scope")
    reference = next(row["reply"]["result"] for row in
                     map(json.loads, Path("fixtures/alpha6.jsonl").read_text().splitlines())
                     if row["case"] == "paused_4")
    for key in ("session", "queue", "occurrence", "position_ms", "position_seq", "playing", "rev", "track"):
        require(a[key] == reference[key], f"fixture disagreement: {key}")
    for args in [("play",), ("snapshot",), ("play", "--local", "bad", "extra")]:
        require(run(*args, status=2)["error"] == "invalid_arguments", "implicit command")
    error = run("play", "--local", "Cargo.toml", status=4 if renderer else 3)
    require(error["error"] == ("invalid_wave" if renderer else "output_unavailable"), "format gate")
    require(run("play", "--local", "missing-file", status=4 if renderer else 3)["error"]
            == ("missing" if renderer else "output_unavailable"), "missing file")


def test_app_guard():
    project = Path("apple/MPX.xcodeproj/project.pbxproj").read_text()
    require("Trial.swift" not in project, "test entry point in normal target")
    helper = Path("apple/stage-test").resolve()
    with TemporaryDirectory() as scratch:
        test = Path(scratch)
        project_path = test / "apple/MPX.xcodeproj/project.pbxproj"
        project_path.parent.mkdir(parents=True)
        config = Path("apple/Apple.xcconfig").read_text()
        for filename, override in [
            ("project", 'PRODUCT_BUNDLE_IDENTIFIER = org.example.mpx-local;'),
            ("settings", 'PRODUCT_BUNDLE_IDENTIFIER[sdk=iphoneos*] = org.example.mpx-local')
        ]:
            project_path.write_text(project.replace("buildSettings = {};", "buildSettings = {" + override + "};")
                                    if filename == "project" else project)
            (test / "apple/Apple.xcconfig").write_text(config + (override if filename == "settings" else ""))
            isolated = test / "apple/stage-test"
            isolated.write_bytes(helper.read_bytes())
            for flavor in ["short", "background", "offline"]:
                rejection = subprocess.run(["sh", isolated, flavor, "device"], capture_output=True)
                require(rejection.returncode == 1 and b"clean, unsigned" in rejection.stderr and
                        not (test / "target").exists(), "test staging accepted local override")


def test_app(case):
    source = Path("apple/Sources/App.swift").read_bytes()
    target, sdk, entry = {"short": ("simulator", "iphonesimulator", "Trial"),
                          "background": ("device", "iphoneos", "BackgroundTrial"),
                          "offline": ("device", "iphoneos", "OfflineTrial")}[case]
    result = subprocess.run([*GENTLY, "apple/stage-test", case, target], capture_output=True,
                            text=True, timeout=600)
    if result.returncode:
        for line in result.stderr.splitlines():
            if "error:" in line:
                print(line)
        raise SystemExit(f"FAIL: unsigned {case} test build")
    root = Path(result.stdout.strip())
    require(root.resolve().parent == Path("target").resolve(), "test build outside target")
    expected = Path(f"apple/Tests/Device/{entry}.swift").read_bytes()
    if case == "short":
        expected += Path("apple/Tests/Device/MeasuredOutput.swift").read_bytes()
    if case == "offline":
        for part in ["LocalChecks", "OfflineRun", "TransferChecks", "WaveSeries"]:
            expected += Path(f"apple/Tests/Offline/{part}.swift").read_bytes()
    require((root / "apple/Sources/App.swift").read_bytes() == expected, "wrong test entry point")
    app = root / "target/apple/derived/Build/Products" / ("Release-" + sdk) / "MPX.app"
    require(output("plutil", "-extract", "CFBundleIdentifier", "raw", app / "Info.plist") ==
            f"org.example.mpx-test-{case}", "test bundle identity")
    require(output("lipo", "-archs", app / "MPX") == "arm64" and
            not (app / "embedded.mobileprovision").exists(), "test target or profile")
    print(f"Unsigned {case} {sdk} test app built separately", flush=True)
    require(source == Path("apple/Sources/App.swift").read_bytes(), "normal entry point changed")


def profiles():
    require(sys.platform == "darwin" and platform.machine() == "arm64", "requires Apple Silicon")
    for name, flags in [("controller", ["--no-default-features"]), ("player", [])]:
        path = Path("target", name)
        cargo("build", "--release", "--bin", "mpx", "--target-dir", str(path), *flags)
        binary = path / "release/mpx"
        require(output("lipo", "-archs", binary) == "arm64", "native architecture")
        cli(binary, name == "player")
        linked = output("otool", "-L", binary)
        require(("AudioToolbox.framework" in linked) == (name == "player"), "renderer linkage")
        print(name, binary.stat().st_size, "bytes", flush=True)


def mac_shell():
    subprocess.run([*GENTLY, "apple/build", "mac"], check=True)
    require(output("lipo", "-archs", "target/apple/MPX") == "arm64", "native Mac shell")
    print("Native shell", Path("target/apple/MPX").stat().st_size, "bytes")


def ios_apps():
    for target, sdk in [("simulator", "iphonesimulator"), ("device", "iphoneos")]:
        result = subprocess.run([*GENTLY, "apple/build", target], text=True, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=600)
        if result.returncode:
            for line in result.stdout.splitlines():
                if "error:" in line:
                    print(line)
            raise SystemExit(f"FAIL: unsigned {target} build, check Xcode and Rust targets")
        app = Path("target/apple/derived/Build/Products", "Release-" + sdk, "MPX.app")
        require(output("lipo", "-archs", app / "MPX") == "arm64", sdk)
        require(output("plutil", "-extract", "DTPlatformName", "raw", app / "Info.plist") == sdk,
                "wrong SDK")
        require(output("plutil", "-extract", "UIBackgroundModes.0", "raw", app / "Info.plist") == "audio",
                "app missing background audio")
        built = json.loads(output("plutil", "-extract", "CFBundleIcons.CFBundleAlternateIcons", "json", "-o", "-",
                                  app / "Info.plist"))
        require(sorted(built) == icons(), "app missing icons to choose from")
        require(not (app / "embedded.mobileprovision").exists(), "unexpected profile")
        print("Unsigned", sdk, "executable", (app / "MPX").stat().st_size, "bytes", flush=True)
    test_app_guard()


def swift_checks():
    subprocess.run(["sh", "scripts/apple-observer.sh"], check=True, timeout=180)
    subprocess.run(["sh", "scripts/apple-filter.sh", "--parity-only"], check=True)
    for locale in ("en_US", "tr_TR", "sv_SE", "ja_JP"):
        subprocess.run(["target/apple/filter", "--parity-only", "-AppleLocale", locale], check=True)


# Independent work after the command-line builds, longest first. A lane keeps its
# order. The two app builds share Xcode state. Each test app has its own source.
LANES = {"sound": lambda: playback(), "apps": ios_apps, "mac": mac_shell, "swift": swift_checks,
         **{case: lambda case=case: test_app(case) for case in ("short", "background", "offline")}}


def idle_cores(sample=0.2):
    """Processors that were idle just now."""
    system = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    system.mach_host_self.restype = ctypes.c_uint32

    def ticks():  # user, system, idle, nice
        values, size = (ctypes.c_uint32 * 4)(), ctypes.c_uint32(4)
        if system.host_statistics(system.mach_host_self(), 3, values, ctypes.byref(size)):
            raise OSError("CPU counters unavailable")
        return list(values)

    before = ticks()
    time.sleep(sample)
    spent = [(after - start) % (1 << 32) for start, after in zip(before, ticks())]
    return (os.cpu_count() or 1) * spent[2] / max(1, sum(spent))


def lanes():
    """Run each lane in its own process. Print its complete output in one piece.

    A lane starts when three processors are idle, no other lane is running or it
    waited ten seconds. A busy Mac so spreads the starts."""
    # Cargo rewrites this library on every call, so build it before anything links it.
    Path("target/apple").mkdir(parents=True, exist_ok=True)
    cargo("build", "--release", "--lib", "--features", "apple")
    printing, failed, door, running = Lock(), Event(), Lock(), []

    def lane(name):
        with door:
            patience = time.monotonic() + 10
            while running and not failed.is_set() and idle_cores() < 3 and time.monotonic() < patience:
                time.sleep(0.5)
            running.append(name)
        try:
            if not failed.is_set():
                run(name)
        finally:
            running.remove(name)

    def run(name):
        started = time.monotonic()
        # Output goes through a file. A compiler that outlives a timed-out step
        # cannot hold the gate open.
        with TemporaryFile() as log:
            code = subprocess.run([sys.executable, "-IB", "scripts/check.py", "lane", name], stdout=log,
                                  stderr=subprocess.STDOUT, env={**os.environ, "MPX_HOST_LIBRARY": "built"}).returncode
            if code:
                failed.set()
            log.seek(0)
            with printing:
                print(f"== {name}: {'FAILED' if code else 'passed'} in {time.monotonic() - started:.1f}s", flush=True)
                sys.stdout.write(log.read().decode("utf-8", "replace"))
                sys.stdout.flush()
        require(not code, f"{name} lane")

    # Xcode builds use several processors. Start at most one for every two.
    workers = 1 if os.environ.get("MPX_CHECK_JOBS") == "1" else max(1, min(len(LANES), (os.cpu_count() or 1) // 2))
    with ThreadPoolExecutor(workers) as pool:
        for result in [pool.submit(lane, name) for name in LANES]:
            result.result()
    print("PASS mpx/arm64", flush=True)


def copies(code):
    """The browser player and the Android app show Cobalt, with every pixel as Settings draws it from AppIcon.swift."""
    letters = re.search(r'let letters = "(\w+)"', code)[1]
    cobalt, graphite = (dict(zip(letters, re.search(rf'\.{name}: "([0-9a-f ]+)"', code)[1].split()))
                        for name in ("cobalt", "graphite"))
    lines = re.search(r'let tile = """\n(.*?)\n"""', code, re.S)[1].split("\n")
    tile = {(x, y): letter for y, line in enumerate(lines) for x, letter in enumerate(line)}
    wizard = {(x + 10, y + 13): letter for (x, y), letter in tile.items() if letter not in "54321"}

    def sky(x, y):
        """The tone of a pixel in Android's larger sky, by MPX's formula."""
        way = (.82 * (y - 10) + .3 * (49 - x)) / (1.12 * 39) * 4.6 - .1
        dither = ((1, 9, 3, 11), (13, 5, 15, 7), (2, 10, 0, 8), (14, 6, 12, 4))[y % 4][x % 4]
        return "54321"[min(4, int(max(0, way)) + (way - int(max(0, way)) > .625 + (dither + .5) / 64))]

    def strength(letter):
        """How solid a part of the themed icon is, by MPX's formula: as bright as in Graphite."""
        light = [v / 12.92 if v <= .04045 else ((v + .055) / 1.055) ** 2.4
                 for v in (value / 255 for value in bytes.fromhex(graphite[letter]))]
        return f"{max(.35, sum(map(float.__mul__, (.2126, .7152, .0722), light)) ** .5):.2f}"

    def painted(drawing, size, color, rows, *more):
        """What every pixel shows. Shapes may only be rows of pixels. A later one covers the ones below it,
        and see-through ones may not overlap, because they would add up."""
        cells, row = {}, r"M([0-9]+)[ ,]([0-9]+)h([0-9]+)v1h-\3z"
        require(drawing.attrib == size, "size of the wizard's copies")
        for path in drawing:
            require(path.tag == "path" and not len(path) and set(path.keys()) == {color, rows, *more}
                    and re.fullmatch(f"(?:{row})+", path.get(rows)), "shapes in the wizard's copies")
            for x, y, width in re.findall(row, path.get(rows)):
                run = {(int(x) + i, int(y)): [path.get(name) for name in (color, *more)] for i in range(int(width))}
                require(not more or run.keys().isdisjoint(cells), "overlapping parts in the themed icon")
                cells.update(run)
        return cells

    page = Path("browser/index.html").read_text()
    require(page.count('id="mark"') == 1, "one mark in the browser player")
    mark = ElementTree.fromstring(re.search(r'<symbol id="mark".*?</symbol>', page)[0])
    require(painted(mark, {"id": "mark", "viewBox": "0 0 36 36"}, "fill", "d")
            == {cell: ["#" + cobalt[letter]] for cell, letter in tile.items()}, "pixels of the browser player's mark")
    a = "{http://schemas.android.com/apk/res/android}"
    size = {a + "width": "108dp", a + "height": "108dp", a + "viewportWidth": "60", a + "viewportHeight": "60"}
    for name, more, pixels in (("sky", (), {(x, y): ["#" + cobalt[sky(x, y)]] for x in range(60) for y in range(60)}),
                               ("wizard", (), {cell: ["#" + cobalt[letter]] for cell, letter in wizard.items()}),
                               ("mono", (a + "fillAlpha",), {cell: ["#ffffff", strength(letter)] for cell, letter in wizard.items()})):
        layer = ElementTree.parse(f"android/res/drawable/icon_{name}.xml").getroot()
        require(painted(layer, size, a + "fillColor", a + "pathData", *more) == pixels, f"pixels of Android's icon_{name}")


def icons():
    """The icons to choose from have the same names everywhere, and Settings draws them in their real colors."""
    apple = Path("apple")
    code = (apple / "Sources/AppIcon.swift").read_text()
    names = re.findall(r'case (.*)', code)[:2]
    names = [name for line in names for name in re.findall(r'\w+ = "(\w+)"', line)]
    others = sorted(names[1:])
    require(names[0] == "Cobalt" and len(names) == 6, "icon names")
    require(sorted(path.stem for path in apple.glob("*.icon")) == sorted(["MPX", *others]), "icon folders")
    listed = re.search(r"^ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = (.*)$",
                       (apple / "Apple.xcconfig").read_text(), re.M)[1].split()
    project = (apple / "MPX.xcodeproj/project.pbxproj").read_text()
    require(sorted(listed) == others == sorted(set(re.findall(r"path = (\w+)\.icon;", project)) - {"MPX"}),
            "icons in the project")
    colors = {name.capitalize(): set(shades.split()) for name, shades in re.findall(r'\.(\w+): "([0-9a-f ]+)"', code)}
    for name in names:
        folder = apple / ("MPX.icon" if name == "Cobalt" else name + ".icon")
        used = set()
        for path in (folder / "Assets").iterdir():
            if not path.stem.endswith(("-dark", "-mono")):
                used |= set(re.findall(r'fill="#([0-9a-f]{6})"', path.read_text()))
        require(used and used == colors[name], f"colors of {name}")
        if name != "Cobalt":
            layers = [layer for group in json.loads((folder / "icon.json").read_text())["groups"]
                      for layer in group["layers"]]
            require(all([entry.get("appearance") for entry in layer["image-name-specializations"]] == [None, "dark"]
                        for layer in layers), f"dark version of {name}")
    copies(code)
    return others


def package():
    # Two local CLI archives, each with an explicit, closed file list.
    import tarfile
    for name in ["controller", "player"]:
        entries = {"mpx": Path("target", name, "release/mpx"), "README.md": Path("README.md"),
                   "CHANGELOG.md": Path("CHANGELOG.md")}
        for doc in map(Path, ["AGENTS.md", "docs/contract.md", "docs/renderer.md", "docs/apple.md", "docs/search.md",
                              "fixtures/alpha6.jsonl", "fixtures/listener-v1-proposal.jsonl",
                              "fixtures/listener-v1.jsonl", "fixtures/playlist-v1.jsonl"]):
            entries[doc.as_posix()] = doc
        archive = Path("target", f"{name}.tar")
        with tarfile.open(archive, "w", format=tarfile.USTAR_FORMAT) as tar:
            for dest, src in entries.items():
                require(src.is_file() and not src.is_symlink(), dest)
                info = tarfile.TarInfo(dest)
                info.size = src.stat().st_size
                info.mode = 0o755 if dest == "mpx" else 0o644
                with src.open("rb") as handle:
                    tar.addfile(info, handle)
        with tarfile.open(archive, "r:") as tar:
            require(tar.getnames() == list(entries), "package inventory")
            for member in tar:
                require(member.isfile() and member.mode == (0o755 if member.name == "mpx" else 0o644)
                        and tar.extractfile(member).read() == entries[member.name].read_bytes(),
                        "package mismatch")
        print(name, "archive", archive.stat().st_size, sha256(archive.read_bytes()).hexdigest())
    import plistlib
    for path in ["apple/Info.plist", "apple/MPX.xcodeproj/project.pbxproj"]:
        subprocess.run(["plutil", "-lint", path], check=True)
    info = plistlib.loads(Path("apple/Info.plist").read_bytes())
    require(info["UIBackgroundModes"] == ["audio"], "background entitlement")
    icons()
    print("PASS mpx/manifests", flush=True)


def playback():
    result = output("cargo", "test", "--offline", "--locked", "--test", "renderer",
                    "--", "--ignored", "--exact", "host_drain")
    require("test host_drain ... ok" in result and "1 passed" in result, "no host drain")
    subprocess.run(["clang", "-std=c11", "-Wall", "-Wextra", "-Werror", "tests/apple_bridge.c",
                    "target/release/libmpx_client.a", "-framework", "AudioToolbox", "-framework",
                    "CoreFoundation", "-framework", "Security", "-o", "target/apple/bridge"], check=True)
    subprocess.run(["target/apple/bridge"], check=True)
    # The compiler gets the time of an app build. The limit on the test only covers the test.
    subprocess.run([*GENTLY, "apple/build", "test", "--build"], check=True, timeout=600)
    subprocess.run(["target/apple/native-test", "--output"], check=True, timeout=180)
    print("PASS mpx/playback", flush=True)


def contract():
    subprocess.run([sys.executable, "-IB", "fixtures/verify.py"], check=True)
    cargo("test", "--test", "contract", "--test", "topology", "--test", "listener", "--test", "playlist")
    print("PASS mpx/contract", flush=True)


def git(*args):
    return output("git", "--no-replace-objects", *args)


# The gate keeps only these from its caller and drops everything else.
PASSED_ON = ("PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "SHELL", "LANG", "TERM", "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS")
SETTINGS = ("MPX_", "CARGO", "RUST", "CLIPPY", "XCODE_", "SWIFT", "MACOSX_", "IPHONEOS_", "LC_")
XCODE = Path("/Applications/Xcode.app/Contents/Developer")


def outside_settings():
    """Build settings outside the commit. A result is only reused without any."""
    home = Path.home()
    above = Path(gettempdir()).resolve()
    names = (".cargo/config", ".cargo/config.toml", "clippy.toml", ".clippy.toml", "rustfmt.toml", ".rustfmt.toml")
    files = [folder / name for folder in (above, *above.parents, home) for name in names]
    files += [Path(os.environ.get("CARGO_HOME") or home / ".cargo", name) for name in ("config", "config.toml")]
    files += [folder / "rustfmt" / name for folder in (home / ".config", home / "Library/Application Support")
              for name in names[-2:]]
    known = ("MPX_", "LC_", "CARGO_HOME", "RUSTUP_HOME", "RUSTUP_TOOLCHAIN")
    return [path for path in files if path.exists()] + [
        key for key in os.environ if key in ("SDKROOT", "TOOLCHAINS") or key.startswith(SETTINGS) and not key.startswith(known)]

def receipt(commit):
    """The name of this commit's result, or None if a pass could not be bound.

    The name binds the tools and settings that the gate uses, besides the commit.
    PATH is bound by where it finds each tool: agents add a folder of their own to
    it in every session."""
    if (not os.environ.get("DEVELOPER_DIR") and not XCODE.is_dir()) or outside_settings():
        return None
    # The app builds choose this Xcode themselves when no other one is selected.
    apps = ["env", f"DEVELOPER_DIR={os.environ.get('DEVELOPER_DIR') or XCODE}", "xcodebuild", "-version", "-sdk"]
    tools = (["cargo", "-vV"], ["rustc", "-vV"], ["cargo", "clippy", "-V"], ["cargo", "fmt", "--version"],
             ["swiftc", "--version"], ["clang", "--version"], ["git", "--version"], ["sw_vers"])
    try:
        seen = [sys.version, output(*apps), *(output(*tool) for tool in tools)]
    except (OSError, subprocess.SubprocessError):
        return None
    seen += [which(tool) for tool in ("cargo", "rustc", "swiftc", "clang", "git", "xcodebuild", "xcrun", "lipo", "otool", "plutil")]
    seen += sorted(f"{key}={value}" for key, value in os.environ.items() if key not in (
        "MPX_FRESH", "PATH", "TERM") and (key in PASSED_ON or key.startswith(SETTINGS)))
    return f"{commit}-{sha256(json.dumps(seen).encode()).hexdigest()[:32]}.json"


class Results:
    """The last results of some commits, shared by all worktrees.

    A new full run first drops every earlier result of its commits. A failure
    counts whatever its tools and settings were."""

    def __init__(self, *commits):
        self.folder = Path(git("rev-parse", "--path-format=absolute", "--git-common-dir"), "mpx-gates")
        self.commits = [commit for commit in commits if commit]

    def read(self, commit, name=None):
        found = []
        for path in self.folder.glob(name or commit + "-*.json"):
            try:
                found.append(json.loads(path.read_text()))
            except FileNotFoundError:
                pass
            except ValueError:
                found.append({"failed": "unreadable"})
        return found

    def failed(self):
        return any("failed" in result for commit in self.commits for result in self.read(commit))

    def passed(self, commit, name):
        """When the full run with exactly this name passed, unless one failed since."""
        return None if self.failed() else next((result.get("passed") for result in self.read(commit, name)), None)

    def drop(self):
        for commit in self.commits:
            for path in self.folder.glob(commit + "-*.json"):
                path.unlink(missing_ok=True)

    def record(self, result, name=None):
        self.folder.mkdir(exist_ok=True)
        for commit in self.commits:
            path = self.folder / (commit + name[len(commit):] if name else commit + "-failed.json")
            with NamedTemporaryFile("w", dir=self.folder, delete=False) as file:
                json.dump({result: time.strftime("%Y-%m-%d %H:%M:%S %z")}, file)
            os.replace(file.name, path)


def merged_topic(head):
    """The branch commit whose exact tree this landed merge has, otherwise None.

    Only merges on the fetched main count. A reviewer's test merge of an open
    pull request runs the whole gate."""
    main = git("for-each-ref", "--format=%(objectname)", "refs/remotes/origin/main")
    if not main or head not in git("rev-list", "--first-parent", "-n500", main).split():
        return None
    parents = git("rev-list", "--parents", "-n1", head).split()[1:]
    same = len(parents) == 2 and git("rev-parse", head + "^{tree}") == git("rev-parse", parents[1] + "^{tree}")
    return parents[1] if same else None


def recorded(gate, *, whole):
    """Run a gate and keep its result. A landed merge of a passed branch skips the whole gate."""
    for key in [key for key in os.environ if key not in PASSED_ON and not key.startswith(SETTINGS)]:
        del os.environ[key]
    if output("git", "status", "--porcelain"):
        require(not whole, "commit or isolate pending changes")
        return gate()
    head = git("rev-parse", "HEAD")
    name, topic = receipt(head), merged_topic(head)
    results = Results(head, topic)
    if (whole and topic and name and os.environ.get("MPX_FRESH") != "1"
            and (when := results.passed(topic, topic + name[len(head):]))):
        print(f"MPX gate not repeated. Merge {head} has the same source tree as {topic},\n"
              f"which passed here at {when} with the same tools and settings.\n"
              "Run MPX_FRESH=1 make verify to repeat it.")
        return
    if whole:
        results.drop()
    try:
        gate()
        require(git("rev-parse", "HEAD") == head and not output("git", "status", "--porcelain"),
                "checkout changed during verification")
    except BaseException:
        results.record("failed")
        raise
    if whole:
        # Keep a pass only if the tools are still those it started with. If another
        # run of the same source failed meanwhile, that failure counts.
        if name and receipt(head) == name:
            results.record("passed", name)
        else:
            print("This pass cannot be reused after a merge: a tool or setting changed or could not be identified.")
        print("All local gates passed at", head)


def quick():
    source()
    contract()


def verify():
    head = git("rev-parse", "HEAD")
    print("Verifying", head, flush=True)
    with TemporaryDirectory(prefix="mpx-verify-") as root:
        # Copy tracked regular files from the exact local commit. No siblings,
        # untracked inputs, working tree filters, target caches, or Git links.
        for item in git("ls-tree", "-rz", head).rstrip("\0").split("\0"):
            attrs, name = item.split("\t", 1)
            mode, kind, oid = attrs.split()
            require(mode in ("100644", "100755") and kind == "blob", "unexpected source type")
            dest = Path(root, name)
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(subprocess.check_output(["git", "--no-replace-objects", "cat-file", "blob", oid]))
            dest.chmod(int(mode, 8) & 0o777)
        with chdir(root):
            source()
            contract()
            profiles()
            lanes()
            package()


if __name__ == "__main__":
    if sys.argv[1:] == ["check"]:
        recorded(quick, whole=False)
    elif sys.argv[1:] == ["verify"]:
        recorded(verify, whole=True)
    elif sys.argv[1:2] == ["lane"] and len(sys.argv) == 3 and sys.argv[2] in LANES:
        LANES[sys.argv[2]]()
    else:
        raise SystemExit("use check or verify")
