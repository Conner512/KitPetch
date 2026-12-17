"""Create KitPetch's Finder layout in a fresh, unmounted HFS+ image.

The staging directory has different file IDs from the finished volume. Reserve
a single page store before makehybrid, then fill its data fork using the HFS+
catalog. No Finder preferences, desktop automation or pip dependencies.
"""
from pathlib import Path
import plistlib
from struct import pack, pack_into
import subprocess
import sys

from Verify import read_layout, require, verify

WIDTH, HEIGHT = 600, 318
APP_X, FOLDER_X, CENTER_Y, ICON_SIZE = 146, 454, 129, 120
STORE_SIZE = 8196


def background_alias(info):
    # Finder's icvp uses a version-2 AliasRecord. Keep the volume-relative
    # path as well as catalog IDs so it also works at a suffixed mount point.
    volume, folder, file = info["volumeName"].encode("ascii"), b".background", b"Installer.tiff"
    created, file_created = info["rootCreated"], info["backgroundCreated"]
    parent = info["backgroundParentCNID"]

    def tag(key, value):
        return pack(">hH", key, len(value)) + value + b"\0" * (len(value) % 2)

    def unicode_name(name):
        return pack(">H", len(name)) + name.decode("ascii").encode("utf-16be")

    extra = b"".join([
        tag(0, folder), tag(16, pack(">Q", created << 16)), tag(17, pack(">Q", file_created << 16)),
        tag(1, pack(">I", parent)), tag(2, b":".join([volume, folder, file])),
        tag(14, unicode_name(file)), tag(15, unicode_name(volume)),
        tag(18, b"/" + folder + b"/" + file), tag(19, b"/Volumes/" + volume), tag(-1, b"")
    ])
    return pack(">4xHHH28pI2sHI64pII8xhh16x", 150 + len(extra), 2, 0, volume, created,
                b"H+", 5, parent, file, info["backgroundCNID"], file_created, -1, -1) + extra


def finder_store(alias):
    window = dict(WindowBounds="{{180, 170}, {%d, %d}}" % (WIDTH, HEIGHT),
                  ShowStatusBar=False, ShowToolbar=False, ShowTabView=False, ShowPathbar=False,
                  ShowSidebar=False, ContainerShowSidebar=False, PreviewPaneVisibility=False,
                  SidebarWidth=180)
    icons = dict(viewOptionsVersion=1, arrangeBy="none", backgroundType=2,
                 backgroundImageAlias=alias, backgroundColorRed=1.0, backgroundColorGreen=1.0,
                 backgroundColorBlue=1.0, gridSpacing=100.0, gridOffsetX=0.0, gridOffsetY=0.0,
                 labelOnBottom=True, showItemInfo=False, showIconPreview=True,
                 iconSize=float(ICON_SIZE), textSize=14.0, scrollPositionX=0.0, scrollPositionY=0.0)

    def position(x):
        return pack(">4I", x, CENTER_Y, 0xffffffff, 0xffff0000)

    records = [
        (".", b"bwsp", b"blob", plistlib.dumps(window, fmt=plistlib.FMT_BINARY)),
        (".", b"icvl", b"type", b"icnv"),
        (".", b"icvp", b"blob", plistlib.dumps(icons, fmt=plistlib.FMT_BINARY)),
        (".", b"vSrn", b"long", pack(">I", 1)),
        (".", b"vstl", b"type", b"icnv"),
        ("Applications", b"Iloc", b"blob", position(FOLDER_X)),
        ("KitPetch.app", b"Iloc", b"blob", position(APP_X))
    ]
    # One sorted B-tree leaf. All buddy allocator addresses start after
    # the four-byte magic. The low five bits give log2(block size).
    page = bytearray(pack(">II", 0, len(records)))
    for name, key, type_id, value in records:
        page += pack(">I", len(name)) + name.encode("utf-16be") + key + type_id
        if type_id == b"blob":
            page += pack(">I", len(value))
        page += value
    require(len(page) <= 2048, "Finder records do not fit in one leaf")
    store = bytearray(STORE_SIZE)
    pack_into(">I4sIIII", store, 0, 1, b"Bud1", 6144, 2048, 6144, 4096 | 11)
    pack_into(">5I", store, 4 + 64, 2, 0, len(records), 1, 4096)
    store[4100:4100 + len(page)] = page
    pack_into(">5I", store, 6148, 3, 0, 6144 | 11, 64 | 5, 4096 | 11)
    table = bytearray(pack(">IB4sI", 1, 4, b"DSDB", 1))
    for power in range(32):
        free = [32, 96] if power == 5 else []
        if 7 <= power <= 11 or 13 <= power <= 30:
            free = [1 << power]
        table += pack(">I", len(free)) + b"".join(pack(">I", offset) for offset in free)
    start = 6148 + 8 + 256 * 4
    store[start:start + len(table)] = table
    return store


def prepare(stage, preview):
    (stage / ".background").mkdir()
    args = ["/usr/bin/swift", "-module-cache-path", stage.parent / "modules",
            Path(__file__).with_name("Backdrop.swift"), stage]
    args.extend(map(str, (WIDTH, HEIGHT, APP_X, FOLDER_X, CENTER_Y, ICON_SIZE)))
    if preview:
        args.append(preview)
    subprocess.run(args, check=True)
    # Nonzero bytes ensure an ordinary, allocated data fork.
    (stage / ".DS_Store").write_bytes(b"\x5a" * STORE_SIZE)


def apply(raw, stage):
    info = read_layout(raw)
    store = finder_store(background_alias(info))
    require(len(store) == info["storeLength"], "Unexpected Finder data fork size")
    with raw.open("r+b") as image:
        offset = info["storeOffset"]
        image.seek(offset)
        require(image.read(len(store)) == b"\x5a" * STORE_SIZE, "Unexpected Finder data fork")
        image.seek(offset)
        image.write(store)
        # Only reset default icon coordinates added by makehybrid to this
        # new volume. Do not change any data fork inside the signed app.
        for position in info["appPositions"]:
            image.seek(position)
            require(image.read(4) == b"\xff" * 4, "Unexpected Finder icon position")
            image.seek(position)
            image.write(bytes(4))
    (stage / ".DS_Store").write_bytes(store)
    verify(raw, stage)


if __name__ == "__main__":
    action, folder, *options = sys.argv[1:]
    if action == "prepare":
        prepare(Path(folder), options[0] if options else None)
    elif action == "apply":
        apply(Path(options[0]), Path(folder))
    else:
        sys.exit("Expected prepare or apply")
