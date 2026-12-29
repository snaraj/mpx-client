"""Build a fresh unsigned APK entirely with the local JDK and SDK."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zipfile


ICON = ("icon", "icon_mono", "icon_sky", "icon_wizard")


def run(command):
    subprocess.run(command, check=True, stdin=subprocess.DEVNULL)


def main():
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 -IB android/build.py NEW_UNSIGNED_APK")
    os.umask(0o077)
    project = Path(__file__).resolve().parent
    out = Path(sys.argv[1]).resolve()
    if out.exists() or project.parent in out.parents or out.suffix != ".apk":
        sys.exit("Choose a new .apk file outside the source tree.")
    sdk = Path(os.environ["ANDROID_HOME"])
    tools = sdk / "build-tools/35.0.0"
    platform = sdk / "platforms/android-35/android.jar"
    sources = [project / "src" / (name + ".java") for name in
               ("PlayerActivity", "Navigation", "Panels", "Playback", "Diagnostics", "Storage", "Shelf", "WavCopy", "DisplayTags", "Foreground")]
    with tempfile.TemporaryDirectory(dir=out.parent) as temp:
        folder = Path(temp)
        classes = folder / "classes"
        classes.mkdir()
        run([Path(os.environ["JAVA_HOME"]) / "bin/javac", "--release", "8", "-proc:none",
             "-Xlint:all,-options", "-Werror", "-classpath", platform, "-d", classes, *sources])
        run([tools / "d8", "--release", "--min-api", "26", "--lib", platform,
             "--output", folder, *sorted(classes.rglob("*.class"))])
        apk = folder / "base.apk"
        run([tools / "aapt2", "compile", "--dir", project / "res", "-o", folder / "res.zip"])
        run([tools / "aapt2", "link", "-I", platform, "--manifest", project / "AndroidManifest.xml",
             "-o", apk, folder / "res.zip"])
        # Use the ZIP epoch like aapt2. A direct archive.write would inherit
        # the local modification time of D8's output on each invocation.
        entry = zipfile.ZipInfo("classes.dex", date_time=(1980, 1, 1, 0, 0, 0))
        entry.create_system = 3  # Unix regular file, private build permissions.
        entry.external_attr = 0o100600 << 16
        with zipfile.ZipFile(apk, "a") as archive, (folder / "classes.dex").open("rb") as dex:
            with archive.open(entry, "w") as output:
                shutil.copyfileobj(dex, output)
        aligned = folder / "aligned.apk"
        run([tools / "zipalign", "4", apk, aligned])
        run([tools / "zipalign", "-c", "4", aligned])
        with zipfile.ZipFile(aligned) as archive:
            if sorted(archive.namelist()) != ["AndroidManifest.xml", "classes.dex",
                                              *(f"res/drawable/{name}.xml" for name in ICON), "resources.arsc"]:
                sys.exit("Unexpected package inventory.")
            if archive.getinfo("classes.dex").date_time != (1980, 1, 1, 0, 0, 0):
                sys.exit("Unexpected bytecode timestamp.")
        with aligned.open("rb") as source, out.open("xb") as destination:
            shutil.copyfileobj(source, destination)
    print(f"Unsigned Android APK, {out.stat().st_size} bytes")


if __name__ == "__main__":
    main()
