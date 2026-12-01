import os
import subprocess

application = "Meerkat.app"

format = "UDZO"
filesystem = "APFS"
files = [(defines["app"], application)]
symlinks = {"Applications": "/Applications"}

background = "design/dmg/dune-gold.png"
window_rect = ((160, 500), (600, 360))
icon_size = 100
text_size = 12
icon_locations = {application: (186, 166), "Applications": (426, 166)}


def create_hook(mount_point, _options):
    app_path = os.path.join(mount_point, application)
    subprocess.run(
        ["/usr/bin/codesign", "--deep", "--strict", "--verify", app_path],
        check=True,
    )
