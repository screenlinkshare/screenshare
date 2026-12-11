"""Adds what screen sharing needs to the generated Android project.

Run after `flutter create --platforms=android .` (the GitHub workflow does this).
- permissions: internet, foreground service (media projection), notifications
- the flutter_background service declared with foregroundServiceType="mediaProjection"
  (required on Android 14+)
- app label
- MainActivity.kt with the agent's pointer overlay (tool/MainActivity.kt)
"""
import pathlib
import re
import sys

APP_NAME = "ScreenLink"
manifest = pathlib.Path("android/app/src/main/AndroidManifest.xml")
if not manifest.exists():
    sys.exit("AndroidManifest.xml not found - run `flutter create --platforms=android .` first")

xml = manifest.read_text(encoding="utf-8")

# tools namespace (needed for tools:node="replace")
if "xmlns:tools" not in xml:
    xml = xml.replace(
        'xmlns:android="http://schemas.android.com/apk/res/android"',
        'xmlns:android="http://schemas.android.com/apk/res/android"\n    xmlns:tools="http://schemas.android.com/tools"',
        1,
    )

permissions = [
    "android.permission.INTERNET",
    "android.permission.ACCESS_NETWORK_STATE",
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_MEDIA_PROJECTION",
    "android.permission.POST_NOTIFICATIONS",
    "android.permission.WAKE_LOCK",
    "android.permission.SYSTEM_ALERT_WINDOW",  # agent's pointer over other apps
]
block = "".join(
    f'    <uses-permission android:name="{p}" />\n' for p in permissions if p not in xml
)
xml = re.sub(r"(<manifest[^>]*>\n?)", lambda m: m.group(1) + block, xml, count=1)

service = (
    '        <service\n'
    '            android:name="de.julianassmann.flutter_background.IsolateHolderService"\n'
    '            android:enabled="true"\n'
    '            android:exported="false"\n'
    '            android:foregroundServiceType="mediaProjection"\n'
    '            tools:node="replace" />\n'
)
if "IsolateHolderService" not in xml:
    xml = xml.replace("</application>", service + "    </application>", 1)

xml = re.sub(r'android:label="[^"]*"', f'android:label="{APP_NAME}"', xml, count=1)

manifest.write_text(xml, encoding="utf-8")
print("AndroidManifest.xml patched:")
print(xml)

# ---- pointer overlay: replace the generated MainActivity with ours ----
here = pathlib.Path(__file__).resolve().parent
ours = (here / "MainActivity.kt").read_text(encoding="utf-8")
generated = list(pathlib.Path("android/app/src/main").rglob("MainActivity.kt")) + \
            list(pathlib.Path("android/app/src/main").rglob("MainActivity.java"))
if not generated:
    sys.exit("MainActivity not found in the generated project")
target = generated[0]
m = re.search(r"^package\s+([\w.]+)", target.read_text(encoding="utf-8"), re.M)
if m:
    ours = re.sub(r"^package\s+[\w.]+", "package " + m.group(1), ours, count=1, flags=re.M)
if target.suffix == ".java":
    target.unlink()
    target = target.with_suffix(".kt")
target.write_text(ours, encoding="utf-8")
print("MainActivity replaced:", target)
