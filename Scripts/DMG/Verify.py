"""Read the small, contiguous HFS+ volumes produced by makehybrid without mounting."""
import os
from pathlib import Path
import stat
import struct
import sys


SPARKLE = Path("KitPetch.app/Contents/Frameworks/Sparkle.framework")
SPARKLE_LINKS = {SPARKLE / name: "Versions/Current/" + name for name in (
    "Autoupdate", "Headers", "Modules", "PrivateHeaders", "Resources", "Sparkle", "Updater.app", "XPCServices"
)}
SPARKLE_LINKS[SPARKLE / "Versions/Current"] = "B"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def number(data, offset, size=4):
    return int.from_bytes(data[offset:offset + size], "big")


def leaf_offsets(tree, size):
    # With a larger app, makehybrid splits B-tree nodes. Follow the catalog
    # links in key order so a parent folder is processed before its children.
    leaves = {pos for pos in range(0, len(tree), size) if tree[pos + 8] == 0xff}
    previous, current = 0, number(tree, 24)
    while current:
        pos = current * size
        require(pos in leaves and number(tree, pos + 4) == previous, "Invalid catalog leaf link")
        leaves.remove(pos)
        yield pos
        previous, current = current, number(tree, pos)
    require(not leaves and previous == number(tree, 28), "Incomplete catalog leaf chain")


def catalog(raw):
    image = memoryview(raw.read_bytes())
    # makehybrid emits an Apple partition map with 512-byte sectors.
    entries = number(image, 516)
    require(image[512:514] == b"PM" and 1 <= entries <= 63, "Bad partition map")
    start, = (number(image, p + 8) * 512 for p in range(512, 512 * (entries + 1), 512)
              if image[p + 48:p + 58] == b"Apple_HFS\0")
    header = image[start + 1024:start + 1536]
    require(header[:4] == b"H+\0\4", "Expected HFS+ volume")
    block = number(header, 40)

    def fork(record, pos):
        # A newly created KitPetch image needs a single extent per data fork.
        length, _, _, first, count = struct.unpack_from(">QIIII", record, pos)
        offset = start + first * block
        require(length <= count * block and offset + length <= len(image), "Invalid extent")
        return offset, image[offset:offset + length]

    tree_offset, tree = fork(header, 272)
    size = number(tree, 32, 2)
    require(size >= 512 and len(tree) % size == 0, "Invalid catalog node size")
    folders, files, icon_positions = {}, {}, []
    for pos in leaf_offsets(tree, size):
        node = tree[pos:pos + size]
        for i in range(number(node, 10, 2)):
            index = number(node, size - 2 * (i + 1), 2)
            record = node[index:]
            start_value = 2 + number(record, 0, 2)
            value = record[start_value:]
            kind = number(value, 0, 2)
            if kind not in (1, 2):  # Skip thread records.
                continue
            parent = number(record, 2)
            name = bytes(record[8:8 + 2 * number(record, 6, 2)]).decode("utf-16be")
            cnid, created = struct.unpack_from(">II", value, 8)
            if cnid == 2:
                require(name.startswith("KitPetch ") and parent == 1 and kind == 1, "Unexpected volume")
                volume_name = name
                folders[2] = Path(".")
                root_created = created
                continue
            require(name not in ("", ".", "..") and "/" not in name, "Invalid HFS+ name")
            path = folders[parent] / name
            # makehybrid writes a sentinel Point(-1,-1) in the FinderInfo
            # of every HFS+ catalog entry. Even this default causes a strict
            # code-signature check to reject otherwise identical app files.
            if path.parts[0] == "KitPetch.app":
                # Keep HFS+ link type/creator and kIsAlias on framework links.
                # Layout.py clears only the four default coordinate bytes.
                is_link = kind == 2 and stat.S_ISLNK(number(value, 42, 2))
                require(is_link == (path in SPARKLE_LINKS), f"Unexpected link type on {path}")
                prefix = b"slnkrhap\x80\0" if is_link else bytes(10)
                require(value[48:58] == prefix and value[62:80] == bytes(18)
                        and value[58:62] in (bytes(4), b"\xff" * 4),
                        f"Unexpected Finder metadata on {path}")
                if any(value[58:62]):
                    icon_positions.append(tree_offset + pos + index + start_value + 58)
            if kind == 1:
                folders[cnid] = path
            else:
                require(path not in files, "Duplicate catalog file")
                offset, data = fork(value, 88)
                files[path] = number(value, 42, 2), data
                if path == Path(".background/Installer.tiff"):
                    background = dict(backgroundCNID=cnid, backgroundParentCNID=parent,
                                      backgroundCreated=created)
                elif path == Path(".DS_Store"):
                    store = dict(storeOffset=offset, storeLength=len(data))
    require(Path(".background/Installer.tiff") in files and Path(".DS_Store") in files,
            "Missing Finder layout or background")
    return dict(volumeName=volume_name, volumeCreated=number(header, 16), rootCreated=root_created,
                appPositions=icon_positions, **background, **store), files


def read_layout(raw):
    """HFS+ creation times in Mac seconds (volume local, others UTC), absolute byte offset."""
    return catalog(raw)[0]


def verify(raw, stage):
    info, files = catalog(raw)
    require(not info["appPositions"], "Unexpected FinderInfo in the app bundle")
    require(info["volumeName"] == stage.name, "Volume name does not match the Finder alias")
    link = Path("Applications")
    expected = {Path(".DS_Store"), Path(".background/Installer.tiff"), link}
    require(not (stage / "KitPetch.app").is_symlink(), "Unexpected application symlink")
    expected.update(p.relative_to(stage) for p in (stage / "KitPetch.app").rglob("*")
                    if p.is_symlink() or not p.is_dir())
    require(set(files) == expected, f"Unexpected file set: {expected ^ files.keys()}")
    if any(SPARKLE in p.parents for p in files):
        require(SPARKLE_LINKS.keys() <= files.keys(), "Missing Sparkle links")
    for path, (mode, data) in files.items():
        source = stage / path
        if path == link:
            require(stat.S_ISLNK(mode) and data == b"/Applications"
                    and os.readlink(source) == "/Applications", "Invalid Applications link")
        elif path in SPARKLE_LINKS:
            target = SPARKLE_LINKS[path]
            require(stat.S_ISLNK(mode) and data == target.encode("ascii")
                    and os.readlink(source) == target, f"Invalid Sparkle link: {path}")
        else:
            src_mode = source.lstat().st_mode
            require(stat.S_ISREG(mode) and stat.S_ISREG(src_mode)
                    and not ((mode ^ src_mode) & 0o111) and data == source.read_bytes(),
                    f"File data or permissions differ: {path}")
    require(files[Path("KitPetch.app/Contents/MacOS/KitPetch")][0] & 0o111, "Not executable")
    print("Verified", len(files), "HFS+ files including /Applications.", info)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("Usage: Verify.py raw.dmg staging-folder")
    verify(Path(sys.argv[1]), Path(sys.argv[2]))
