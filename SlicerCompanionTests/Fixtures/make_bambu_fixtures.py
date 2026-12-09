#!/usr/bin/env python3
"""Generate synthetic Bambu Studio-layout 3MF fixtures (deterministic, stdlib only).

Run from the repo root:  python3 -I SlicerCompanionTests/Fixtures/make_bambu_fixtures.py

Outputs into SlicerCompanionTests/Resources/:
  Bambu synthetic single.3mf      one object, one component (open-top box, 60 triangles)
  Bambu synthetic global ids.3mf  two objects (2, 4) -> sub-objects 1 and 3 (global ids),
                                  parts with different extruders (60 + 12 triangles)
"""
import os
import struct
import zipfile
import zlib

CORE = "http://schemas.microsoft.com/3dmanufacturing/core/2015/02"
PROD = "http://schemas.microsoft.com/3dmanufacturing/production/2015/06"
BAMBU = "http://schemas.bambulab.com/package/2021"
REL_NS = "http://schemas.openxmlformats.org/package/2006/relationships"
MODEL_REL = "http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"
THUMB_REL = "http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail"
ZIP_TIME = (2026, 1, 1, 0, 0, 0)
XML = '<?xml version="1.0" encoding="UTF-8"?>\n'


def box(x0, y0, z0, x1, y1, z1):
    v = [(x0, y0, z0), (x1, y0, z0), (x1, y1, z0), (x0, y1, z0),
         (x0, y0, z1), (x1, y0, z1), (x1, y1, z1), (x0, y1, z1)]
    t = [(0, 2, 1), (0, 3, 2), (4, 5, 6), (4, 6, 7), (0, 1, 5), (0, 5, 4),
         (1, 2, 6), (1, 6, 5), (2, 3, 7), (2, 7, 6), (3, 0, 4), (3, 4, 7)]
    return v, t


def merge(boxes):
    verts, tris = [], []
    for v, t in boxes:
        base = len(verts)
        verts += v
        tris += [(a + base, b + base, c + base) for a, b, c in t]
    return verts, tris


def open_top_box():
    """40x40x20 box, 2 mm walls, open top: floor + 4 walls = 5 boxes = 60 triangles."""
    return merge([
        box(-20, -20, 0, 20, 20, 2),
        box(-20, -20, 2, 20, -18, 20),
        box(-20, 18, 2, 20, 20, 20),
        box(-20, -18, 2, -18, 18, 20),
        box(18, -18, 2, 20, 18, 20),
    ])


def slab():
    """30x30x5 slab: 12 triangles."""
    return merge([box(-15, -15, 0, 15, 15, 5)])


def object_model(object_id, mesh):
    verts, tris = mesh
    lines = [XML + f'<model unit="millimeter" xml:lang="en-US" xmlns="{CORE}" xmlns:BambuStudio="{BAMBU}" '
             f'xmlns:p="{PROD}" requiredextensions="p">',
             ' <metadata name="BambuStudio:3mfVersion">1</metadata>',
             ' <resources>',
             f'  <object id="{object_id}" p:UUID="{object_id:08x}-81cb-4c03-9d28-80fed5dfa1dc" type="model">',
             '   <mesh>', '    <vertices>']
    lines += [f'     <vertex x="{x}" y="{y}" z="{z}"/>' for x, y, z in verts]
    lines += ['    </vertices>', '    <triangles>']
    lines += [f'     <triangle v1="{a}" v2="{b}" v3="{c}"/>' for a, b, c in tris]
    lines += ['    </triangles>', '   </mesh>', '  </object>', ' </resources>', ' <build/>', '</model>', '']
    return "\n".join(lines)


def root_model(objects):
    """objects: list of (object_id, sub_id, path, (tx, ty, tz))"""
    lines = [XML + f'<model unit="millimeter" xml:lang="en-US" xmlns="{CORE}" xmlns:BambuStudio="{BAMBU}" '
             f'xmlns:p="{PROD}" requiredextensions="p">',
             ' <metadata name="Application">BambuStudio-02.09.02.65</metadata>',
             ' <metadata name="BambuStudio:3mfVersion">1</metadata>',
             ' <resources>']
    for oid, sub, path, (tx, ty, tz) in objects:
        lines += [f'  <object id="{oid}" p:UUID="{oid:08x}-61cb-4c03-9d28-80fed5dfa1dc" type="model">',
                  '   <components>',
                  f'    <component p:path="{path}" objectid="{sub}" p:UUID="{sub:04x}0000-b206-40ff-9872-83e8017abed1" '
                  f'transform="1 0 0 0 1 0 0 0 1 {tx} {ty} {tz}"/>',
                  '   </components>', '  </object>']
    lines += [' </resources>', ' <build p:UUID="2c7c17d8-22b5-4d84-8835-1976022ea369">']
    lines += [f'  <item objectid="{oid}" p:UUID="{oid:08x}-b1ec-4553-aec9-835e5b724bb4" '
              f'transform="1 0 0 0 1 0 0 0 1 0 0 0" printable="1"/>' for oid, _, _, _ in objects]
    lines += [' </build>', '</model>', '']
    return "\n".join(lines)


def model_settings(entries):
    """entries: list of (object_id, name, object_extruder, part_id, part_extruder, faces)"""
    lines = [XML + '<config>']
    for oid, name, oext, pid, pext, faces in entries:
        lines += [f'  <object id="{oid}">',
                  f'    <metadata key="name" value="{name}"/>',
                  f'    <metadata key="extruder" value="{oext}"/>',
                  f'    <metadata face_count="{faces}"/>',
                  f'    <part id="{pid}" subtype="normal_part">',
                  f'      <metadata key="name" value="{name}"/>',
                  f'      <metadata key="extruder" value="{pext}"/>',
                  f'      <mesh_stat face_count="{faces}" edges_fixed="0" degenerate_facets="0" '
                  'facets_removed="0" facets_reversed="0" backwards_edges="0"/>',
                  '    </part>', '  </object>']
    lines += ['  <plate>',
              '    <metadata key="plater_id" value="1"/>',
              '    <metadata key="plater_name" value="synthetic"/>',
              '    <metadata key="thumbnail_file" value="Metadata/plate_1.png"/>']
    for oid, *_ in entries:
        lines += ['    <model_instance>',
                  f'      <metadata key="object_id" value="{oid}"/>',
                  '      <metadata key="instance_id" value="0"/>', '    </model_instance>']
    lines += ['  </plate>', '</config>', '']
    return "\n".join(lines)


def png(w, h, rgb):
    def chunk(tag, data):
        c = tag + data
        return struct.pack(">I", len(data)) + c + struct.pack(">I", zlib.crc32(c) & 0xFFFFFFFF)
    raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def rels(targets):
    lines = [XML + f'<Relationships xmlns="{REL_NS}">']
    lines += [f' <Relationship Target="{t}" Id="rel-{i}" Type="{ty}"/>' for i, (t, ty) in enumerate(targets, 1)]
    lines += ['</Relationships>']
    return "\n".join(lines)


CONTENT_TYPES = (XML + '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\n'
                 ' <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\n'
                 ' <Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/>\n'
                 ' <Default Extension="png" ContentType="image/png"/>\n'
                 '</Types>\n')


def write_zip(path, files):
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in files:
            info = zipfile.ZipInfo(name, ZIP_TIME)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            z.writestr(info, data if isinstance(data, bytes) else data.encode("utf-8"))


def main():
    out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Resources")
    out = os.path.normpath(out)
    thumb = png(32, 32, (0x00, 0xAE, 0x42))

    box_mesh = open_top_box()
    write_zip(os.path.join(out, "Bambu synthetic single.3mf"), [
        ("[Content_Types].xml", CONTENT_TYPES),
        ("_rels/.rels", rels([("/3D/3dmodel.model", MODEL_REL), ("/Metadata/plate_1.png", THUMB_REL)])),
        ("Metadata/plate_1.png", thumb),
        ("3D/3dmodel.model", root_model([(2, 1, "/3D/Objects/object_1.model", (128, 128, 0))])),
        ("3D/_rels/3dmodel.model.rels", rels([("/3D/Objects/object_1.model", MODEL_REL)])),
        ("3D/Objects/object_1.model", object_model(1, box_mesh)),
        ("Metadata/project_settings.config", '{"filament_colour": ["#00AE42"]}\n'),
        ("Metadata/model_settings.config", model_settings([(2, "Synthetic box", 1, 1, 1, 60)])),
    ])

    slab_mesh = slab()
    write_zip(os.path.join(out, "Bambu synthetic global ids.3mf"), [
        ("[Content_Types].xml", CONTENT_TYPES),
        ("_rels/.rels", rels([("/3D/3dmodel.model", MODEL_REL), ("/Metadata/plate_1.png", THUMB_REL)])),
        ("Metadata/plate_1.png", thumb),
        ("3D/3dmodel.model", root_model([(2, 1, "/3D/Objects/object_1.model", (100, 128, 0)),
                                         (4, 3, "/3D/Objects/object_2.model", (160, 128, 0))])),
        ("3D/_rels/3dmodel.model.rels", rels([("/3D/Objects/object_1.model", MODEL_REL),
                                              ("/3D/Objects/object_2.model", MODEL_REL)])),
        ("3D/Objects/object_1.model", object_model(1, box_mesh)),
        ("3D/Objects/object_2.model", object_model(3, slab_mesh)),
        ("Metadata/project_settings.config", '{"filament_colour": ["#00AE42", "#E4002B"]}\n'),
        ("Metadata/model_settings.config", model_settings([(2, "Synthetic box", 1, 1, 1, 60),
                                                           (4, "Synthetic slab", 1, 3, 2, 12)])),
    ])


if __name__ == "__main__":
    main()
