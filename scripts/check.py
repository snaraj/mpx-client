"""Local-only source and release-profile checks. Run only on trusted local changes."""
from hashlib import sha256
import json
from contextlib import chdir
from pathlib import Path
import platform
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
import tomllib


def require(ok, detail):
    if not ok:
        raise SystemExit(f"FAIL: {detail}")


def output(*cmd):
    return subprocess.check_output(cmd, text=True).strip()


def cargo(command, *args):
    subprocess.run(["cargo", command, "--locked", "--offline", *args], check=True)


def source():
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
    print("PASS mpx/source", flush=True)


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


def device_test_apps():
    source = Path("apple/Sources/App.swift").read_bytes()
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
    for case, target, sdk, entry in [("short", "simulator", "iphonesimulator", "Trial"),
                                     ("background", "device", "iphoneos", "BackgroundTrial"),
                                     ("offline", "device", "iphoneos", "OfflineTrial")]:
        result = subprocess.run(["apple/stage-test", case, target], capture_output=True,
                                text=True, timeout=300)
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
    subprocess.run(["apple/build", "mac"], check=True)
    require(output("lipo", "-archs", "target/apple/MPX") == "arm64", "native Mac shell")
    print("Native shell", Path("target/apple/MPX").stat().st_size, "bytes")
    for target, sdk in [("simulator", "iphonesimulator"), ("device", "iphoneos")]:
        result = subprocess.run(["apple/build", target], text=True, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=300)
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
    device_test_apps()
    subprocess.run(["sh", "scripts/apple-observer.sh"], check=True, timeout=180)
    subprocess.run(["sh", "scripts/apple-filter.sh", "--parity-only"], check=True)
    for locale in ("en_US", "tr_TR", "sv_SE", "ja_JP"):
        subprocess.run(["target/apple/filter", "--parity-only", "-AppleLocale", locale], check=True)
    print("PASS mpx/arm64", flush=True)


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
    # The browser player and the Android app show Cobalt only. Compare every pixel with the drawing in Settings.
    letters = re.search(r'let letters = "(\w+)"', code)[1]
    shades = dict(zip(letters, re.search(r'\.cobalt: "([0-9a-f ]+)"', code)[1].split()))
    rows = re.search(r'let tile = """\n(.*?)\n"""', code, re.S)[1].split("\n")
    tile = {(x, y): letter for y, row in enumerate(rows) for x, letter in enumerate(row)}

    def painted(drawing, shape):
        """The color of every pixel. A later shape covers the ones below it."""
        return {(x + i, int(y)): color for color, runs in re.findall(shape, drawing)
                for x, y, width in ((int(x), y, int(width)) for x, y, width in re.findall(r"M(\d+)[ ,](\d+)h(\d+)v1", runs))
                for i in range(width)}

    mark = re.search(r'<symbol id="mark".*', Path("browser/index.html").read_text())[0]
    require(painted(mark, r'fill="#(\w+)" d="([^"]+)"') == {cell: shades[letter] for cell, letter in tile.items()},
            "pixels of the browser player's mark")
    sky, wizard, mono = (painted((Path("android/res/drawable") / f"icon_{name}.xml").read_text(),
                                 r'fillColor="#(\w+)".*? android:pathData="([^"]+)"') for name in ("sky", "wizard", "mono"))
    # Android's sky is larger, and the wizard stands 10 pixels further right and 13 further down.
    require(wizard == {(x + 10, y + 13): shades[letter] for (x, y), letter in tile.items() if letter not in "54321"}
            and wizard.keys() == mono.keys() and set(sky.values()) == {shades[letter] for letter in "54321"},
            "pixels of the Android icon")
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
    subprocess.run(["apple/build", "test", "--output"], check=True, timeout=180)
    print("PASS mpx/playback", flush=True)


def contract():
    subprocess.run([sys.executable, "-IB", "fixtures/verify.py"], check=True)
    cargo("test", "--test", "contract", "--test", "topology", "--test", "listener", "--test", "playlist")
    print("PASS mpx/contract", flush=True)


def verify():
    require(not output("git", "status", "--porcelain"), "commit or isolate pending changes")
    head = output("git", "rev-parse", "HEAD")
    print("Verifying", head, flush=True)
    with TemporaryDirectory(prefix="mpx-verify-") as root:
        # Copy tracked regular files from the exact local commit. No siblings,
        # untracked inputs, working tree filters, target caches, or Git links.
        for item in output("git", "ls-tree", "-rz", head).rstrip("\0").split("\0"):
            attrs, name = item.split("\t", 1)
            mode, kind, oid = attrs.split()
            require(mode in ("100644", "100755") and kind == "blob", "unexpected source type")
            dest = Path(root, name)
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(subprocess.check_output(["git", "cat-file", "blob", oid]))
            dest.chmod(int(mode, 8) & 0o777)
        with chdir(root):
            source()
            contract()
            profiles()
            package()
            playback()
    require(output("git", "rev-parse", "HEAD") == head and not output("git", "status", "--porcelain"),
            "checkout changed during verification")
    print("All local gates passed at", head)


if __name__ == "__main__":
    if sys.argv[1:] == ["check"]:
        source()
        contract()
    elif sys.argv[1:] == ["verify"]:
        verify()
    else:
        raise SystemExit("use check or verify")
