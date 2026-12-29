"""Portable checks. No SDK, emulator, audio session or device access."""
import os
from pathlib import Path
import subprocess
import tempfile
from xml.etree import ElementTree

base = Path(__file__).resolve().parent
tests = base / "tests"
jdk = Path(os.environ["JAVA_HOME"]) / "bin"
manifest = ElementTree.parse(base / "AndroidManifest.xml").getroot()
application = manifest.find("application")
android = "{http://schemas.android.com/apk/res/android}"
if ([item.tag for item in manifest] != ["uses-sdk", "application"]
        or [item.tag for item in application] != ["activity"]
        or application.find("activity").get(android + "enableOnBackInvokedCallback") != "true"
        or application.get(android + "supportsRtl") != "true"
        or application.get(android + "allowBackup") != "false"
        or application.get(android + "usesCleartextTraffic") != "false"):
    raise SystemExit("Expected one activity with predictive Back, no permissions, backup disabled and cleartext disabled.")
layers = {"background": "icon_sky", "foreground": "icon_wizard", "monochrome": "icon_mono"}
icon = "".join(f'    <{tag} android:drawable="@drawable/{name}" />\n' for tag, name in layers.items())
if (application.get(android + "icon") != "@drawable/icon"
        or not (base / "res/drawable/icon.xml").read_text().endswith(
            f'<adaptive-icon xmlns:android="{android[1:-1]}">\n{icon}</adaptive-icon>\n')
        or {str(path.relative_to(base / "res")) for path in (base / "res").rglob("*") if path.is_file()}
        != {f"drawable/{name}.xml" for name in ("icon", *layers.values())}):
    raise SystemExit("Expected the icon in three layers and no other resources.")
with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    oracle = work / "oracle"
    subprocess.run(["rustc", "--edition", "2024", "-Dwarnings", tests / "oracle.rs",
                    "-o", oracle], check=True)
    subprocess.run([jdk / "javac", "--release", "8", "-proc:none", "-Xlint:all,-options",
                    "-Werror", "-d", work, base / "src/Shelf.java", base / "src/WavCopy.java",
                    base / "src/DisplayTags.java", base / "src/Foreground.java",
                    base / "src/Diagnostics.java", tests / "DiagnosticsChecks.java",
                    base / "src/Navigation.java", tests / "NavigationChecks.java",
                    tests / "ShelfChecks.java", tests / "RestoreChecks.java"], check=True)
    subprocess.run([jdk / "java", "-cp", work, "org.example.mpxlocal.DiagnosticsChecks"], check=True)
    subprocess.run([jdk / "java", "-cp", work, "org.example.mpxlocal.NavigationChecks"], check=True)
    source = work / "synthetic"
    subprocess.run(["python3", "-IB", tests / "fixtures.py", source], check=True)
    reference = subprocess.check_output([oracle])
    subprocess.run([jdk / "java", "-cp", work, "org.example.mpxlocal.ShelfChecks", source],
                   input=reference, check=True)
    subprocess.run([jdk / "java", "-cp", work, "org.example.mpxlocal.RestoreChecks",
                    work / "restore", source / "Field 1.wav", source / "Field 2.wav",
                    source / "Field 3.wav"], check=True)
