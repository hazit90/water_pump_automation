# The password for firmware updates over Wi-Fi (see src/ota.h).
#
# It lives outside the repository, which is public, in
# ~/.config/water-pump/ota-password; the first build on a machine makes one.
# The firmware gets only its SHA-256, and the uploader gets the password
# itself whenever the upload goes over Wi-Fi.
#
# Both boards use the same file, and a board takes updates only from a machine
# with the password it was built with. To change it, delete the file and upload
# once more over USB.

Import("env", "projenv")

import hashlib
import os
import secrets

path = os.path.expanduser("~/.config/water-pump/ota-password")
if not os.path.exists(path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
        f.write(secrets.token_urlsafe(24) + "\n")
    print("Made a new password for updates over Wi-Fi: " + path)

with open(path) as f:
    password = f.read().strip()

projenv.Append(CPPDEFINES=[
    ("OTA_PASSWORD_SHA256", env.StringifyMacro(hashlib.sha256(password.encode()).hexdigest())),
])

if env.subst("$UPLOADER").endswith("espota.py"):
    env.Append(UPLOADERFLAGS=["--auth=" + password])
