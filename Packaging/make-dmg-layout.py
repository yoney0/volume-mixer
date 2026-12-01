#!/usr/bin/env python3
"""디스크 이미지 창의 크기와 아이콘 위치를 정하는 .DS_Store 파일을 만든다.

Finder를 자동화하면 권한 창이 뜨므로 파일 형식을 직접 쓴다. 인자: 출력 경로
"""
import plistlib
import struct
import sys
import unicodedata

WINDOW_ORIGIN = (320, 400)
WINDOW_SIZE = (600, 400)
ICON_SIZE = 96
ICONS = {
    "VolumeMixer.app": (160, 120),
    "응용 프로그램": (440, 120),
    "볼륨 믹서 제거.pkg": (300, 270),
}

# 파일은 4바이트 표식 뒤에 블록들이 놓인다. 블록 위치는 표식 다음부터 센다.
FILE_MAGIC_SIZE = 4
HEADER_UNKNOWN = bytes.fromhex("0000100C000000870000200B00000000")
ROOT_OFFSET = 2048
TREE_HEADER_OFFSET = 32
NODE_OFFSET = 4096
NODE_SIZE = 4096
ROOT_BLOCK, TREE_HEADER_BLOCK, NODE_BLOCK = 0, 1, 2


def blob(data):
    return b"blob" + struct.pack(">I", len(data)) + data


def binary_plist(value):
    return plistlib.dumps(value, fmt=plistlib.FMT_BINARY)


def window_records():
    x, y = WINDOW_ORIGIN
    width, height = WINDOW_SIZE
    return [
        (".", b"bwsp", blob(binary_plist({
            "WindowBounds": f"{{{{{x}, {y}}}, {{{width}, {height}}}}}",
            "ContainerShowSidebar": False,
            "PreviewPaneVisibility": False,
            "SidebarWidth": 180,
            "ShowPathbar": False,
            "ShowSidebar": False,
            "ShowStatusBar": False,
            "ShowTabView": False,
            "ShowToolbar": False,
        }))),
        (".", b"icvl", b"type" + b"icnv"),
        (".", b"icvp", blob(binary_plist({
            "viewOptionsVersion": 1,
            "arrangeBy": "none",
            "backgroundType": 0,
            "backgroundColorRed": 1.0,
            "backgroundColorGreen": 1.0,
            "backgroundColorBlue": 1.0,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "gridSpacing": 100.0,
            "iconSize": float(ICON_SIZE),
            "labelOnBottom": True,
            "scrollPositionX": 0.0,
            "scrollPositionY": 0.0,
            "showIconPreview": True,
            "showItemInfo": False,
            "textSize": 13.0,
        }))),
        (".", b"vSrn", b"long" + struct.pack(">I", 1)),
        (".", b"vstl", b"type" + b"icnv"),
    ]


def icon_records():
    return [
        (name, b"Iloc", blob(struct.pack(">IIII", x, y, 0xFFFFFFFF, 0xFFFF0000)))
        for name, (x, y) in ICONS.items()
    ]


def encode_node(records):
    # 파일 시스템의 이름 표기(NFD)에 맞추고, Finder가 찾는 순서대로 정렬한다.
    normalized = [(unicodedata.normalize("NFD", name), code, value) for name, code, value in records]
    normalized.sort(key=lambda record: (record[0].casefold(), record[1]))
    node = struct.pack(">II", 0, len(normalized))
    for name, code, value in normalized:
        encoded = name.encode("utf-16-be")
        node += struct.pack(">I", len(encoded) // 2) + encoded + code + value
    if len(node) > NODE_SIZE:
        raise SystemExit("레코드가 블록 하나에 들어가지 않습니다.")
    return node


def encode_root():
    # 블록 주소는 위치와 크기의 2의 지수를 합친 값이다.
    addresses = [ROOT_OFFSET | 11, TREE_HEADER_OFFSET | 5, NODE_OFFSET | 12]
    root = struct.pack(">II", len(addresses), 0)
    root += struct.pack(">256I", *(addresses + [0] * (256 - len(addresses))))
    root += struct.pack(">I", 1) + bytes([4]) + b"DSDB" + struct.pack(">I", TREE_HEADER_BLOCK)
    # 쓰지 않는 구간의 목록. 디스크 이미지는 읽기 전용이지만 형식상 필요하다.
    for width in range(32):
        if 6 <= width <= 10 or 13 <= width <= 30:
            root += struct.pack(">II", 1, 2 ** width)
        else:
            root += struct.pack(">I", 0)
    return root


def main():
    if len(sys.argv) != 2:
        raise SystemExit("사용법: make-dmg-layout.py <출력 경로>")
    records = window_records() + icon_records()
    node = encode_node(records)
    root = encode_root()

    data = bytearray(FILE_MAGIC_SIZE + NODE_OFFSET + NODE_SIZE)
    data[:36] = struct.pack(">I4sIII16s", 1, b"Bud1", ROOT_OFFSET, len(root), ROOT_OFFSET, HEADER_UNKNOWN)
    tree_header = struct.pack(">IIIII", NODE_BLOCK, 0, len(records), 1, NODE_SIZE)
    data[FILE_MAGIC_SIZE + TREE_HEADER_OFFSET:FILE_MAGIC_SIZE + TREE_HEADER_OFFSET + len(tree_header)] = tree_header
    data[FILE_MAGIC_SIZE + ROOT_OFFSET:FILE_MAGIC_SIZE + ROOT_OFFSET + len(root)] = root
    data[FILE_MAGIC_SIZE + NODE_OFFSET:FILE_MAGIC_SIZE + NODE_OFFSET + len(node)] = node
    with open(sys.argv[1], "wb") as output:
        output.write(data)


if __name__ == "__main__":
    main()
