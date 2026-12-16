"""Build independent 3D window mockups from Export-Preview.ps1 WPF frames.

Run with Blender 5.x --background --factory-startup --python-exit-code 2
--python design/render_previews.py. Only the final PNGs are publication assets.
"""
import math
import os
import struct
from pathlib import Path

import bpy

HERE = Path(__file__).resolve().parent
STAGING = HERE.parent / "output" / "previews"
if not bpy.app.background or bpy.data.filepath:
    raise RuntimeError("Use a new background Blender process with factory settings.")
print("Factory objects:", [(o.name, o.type) for o in bpy.context.scene.objects])
bpy.context.preferences.filepaths.file_preview_type = "NONE"
bpy.context.preferences.filepaths.save_version = 0
FONT = bpy.data.fonts.load(str(Path(os.environ["WINDIR"]) / "Fonts" / "segoeui.ttf"))


def color(hex_rgb):
    def srgb(value):
        f = value / 255.0
        return f / 12.92 if f <= 0.04045 else ((f + 0.055) / 1.055) ** 2.4

    return tuple(srgb(int(hex_rgb[n:n + 2], 16)) for n in (0, 2, 4)) + (1,)


def material(name, tint, image=None, lit=False):
    mat = bpy.data.materials.new(name)
    if mat.node_tree is None:
        mat.use_nodes = True
    nodes = mat.node_tree.nodes
    links = mat.node_tree.links
    nodes.clear()
    output = nodes.new("ShaderNodeOutputMaterial")
    shader = nodes.new("ShaderNodeBsdfDiffuse" if lit else "ShaderNodeEmission")
    shader.inputs["Color"].default_value = color(tint)
    if image:
        texture = nodes.new("ShaderNodeTexImage")
        texture.image = image
        texture.interpolation = "Closest"
        texture.extension = "EXTEND"
        links.new(texture.outputs["Color"], shader.inputs["Color"])
    links.new(shader.outputs[0], output.inputs["Surface"])
    return mat


def panel(scene, name, x, y, z, width, height, depth, radius, mat, bevel=0.0):
    """Closed rounded slab with its own front UVs, sized in logical screen units."""
    contour = []
    for cx, cy, angle in (
        (width/2-radius, height/2-radius, 0), (-width/2+radius, height/2-radius, 90),
        (-width/2+radius, -height/2+radius, 180), (width/2-radius, -height/2+radius, 270)
    ):
        for k in range(9):
            a = math.radians(angle + 90*k/8)
            contour.append((cx + radius*math.cos(a), cy + radius*math.sin(a)))
    count = len(contour)
    verts = [(u/100, v/100, h/100) for h in (-depth, 0) for u, v in contour]
    faces = [tuple(reversed(range(count))), tuple(range(count, count*2))]
    for i in range(count):
        j = (i + 1) % count
        faces.append((i, j, j + count, i + count))
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(verts, [], faces)
    mesh.update()
    uv = mesh.uv_layers.new(name="Display UV")
    for loop in mesh.loops:
        u, v = contour[loop.vertex_index % count]
        uv.data[loop.index].uv = (u/width + .5, v/height + .5)
    obj = bpy.data.objects.new(name, mesh)
    scene.collection.objects.link(obj)
    obj.location = (x/100, y/100, z/100)
    obj.data.materials.append(mat)
    if bevel:
        mod = obj.modifiers.new("Polished edge", "BEVEL")
        mod.width, mod.segments = bevel/100, 4
    return obj


def caption(scene, text, x, y, ink):
    data = bpy.data.curves.new("Window caption", type="FONT")
    data.body = text
    data.font = FONT
    data.size = .184
    data.align_y = "CENTER"
    data.extrude = .0003
    obj = bpy.data.objects.new("Window title", data)
    scene.collection.objects.link(obj)
    obj.location = (x/100, y/100, .029)
    obj.data.materials.append(ink)


def export_public_png(source, destination):
    """Copy the Blender PNG stream, keeping pixels and standard color/size chunks.

    Blender writes text chunks with the absolute blend file path even when
    render stamps are disabled. Keep that original only in output/previews.
    """
    data = source.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Blender did not write a PNG")
    keep = {b"IHDR", b"IDAT", b"IEND", b"gAMA", b"cHRM", b"sRGB", b"pHYs"}
    public = bytearray(data[:8])
    offset = 8
    seen = set()
    while offset < len(data):
        size, tag = struct.unpack_from(">I4s", data, offset)
        end = offset + size + 12
        if end > len(data):
            raise ValueError("Incomplete PNG chunk")
        if tag in keep:
            public.extend(data[offset:end])
            seen.add(tag)
        elif tag[0:1].isupper():
            raise ValueError(f"Unexpected critical PNG chunk {tag}")
        offset = end
    if not {b"IHDR", b"IDAT", b"IEND", b"sRGB"} <= seen:
        raise ValueError("Expected a complete RGB render in the sRGB color space")
    destination.write_bytes(public)


def build(name, tint):
    image = bpy.data.images.load(str(STAGING / (name + ".png")))
    image.pack()
    width, height = (v // 2 for v in image.size)
    if width != 1192 or height < 750:
        raise ValueError("Unexpected frame dimensions")
    scene = bpy.data.scenes.new("SCCM | " + name)
    scene.unit_settings.system = "METRIC"
    scene.world = bpy.data.worlds.new(name + " softbox")
    if scene.world.node_tree is None:
        scene.world.use_nodes = True
    scene.world.node_tree.nodes.get("Background").inputs["Strength"].default_value = .52
    scene.world.node_tree.nodes.get("Background").inputs["Color"].default_value = (1, 1, 1, 1)
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = 24
    scene.cycles.pixel_filter_type = "BOX"
    scene.render.dither_intensity = 0
    scene.cycles.max_bounces = 2
    scene.cycles.use_denoising = False
    scene.cycles.seed = 21
    scene.render.threads_mode = "FIXED"
    scene.render.threads = 8
    scene.view_settings.view_transform = "Standard"
    scene.view_settings.look = "None"
    scene.render.image_settings.file_format = "PNG"
    scene.render.image_settings.color_mode = "RGB"
    scene.render.image_settings.color_depth = "8"
    scene.render.use_stamp = False
    scene.render.resolution_percentage = 100
    scene.render.resolution_x = (width + 96) * 2
    scene.render.resolution_y = (height + 126) * 2
    scene.render.filter_size = .65
    scene.render.filepath = str(STAGING / ("render-" + name + ".png"))
    backdrop = material("Studio backdrop", tint, lit=True)
    rim = material("Edge", "628495", lit=True)
    china = material("Title bar", "EAF2F6")
    ink = material("Control ink", "264455")
    jade = material("App mark", "00736B")
    screen = material("Actual WPF controls", "FFFFFF", image)
    panel(scene, "Backdrop", 0, 0, -24, 2200, 1900, 4, 30, backdrop)
    panel(scene, "Enclosure", 0, 2, 1, width+4, height+40, 13, 13, rim, bevel=1.7)
    panel(scene, "Window chrome", 0, 2, 2, width, height+36, 2, 10, china)
    panel(scene, "WPF workspace", 0, -16, 3, width, height, .5, 6, screen)
    top = height/2 + 2
    panel(scene, "Header seam", 0, top-24, 3.2, width, 12, .2, .1, material("Header", "0E293E"))
    panel(scene, "Mark", -width/2+19, top, 2.6, 16, 16, .4, 3, jade)
    for i, length in enumerate([6, 10, 8]):
        panel(scene, "Status mark", -width/2+19, top-4+i*4, 2.8, length, 1.4, .1, .4, china)
    caption(scene, "SCCM SQL Triage", -width/2+37, top+1, ink)
    panel(scene, "Minimize", width/2-114, top, 2.8, 10, 1, .2, .1, ink)
    panel(scene, "Maximize", width/2-69, top, 2.8, 10, 10, .2, 1, ink)
    panel(scene, "Maximize inset", width/2-69, top, 3.0, 8, 8, .1, .25, china)
    for sign in (-1, 1):
        bar = panel(scene, "Close", width/2-24, top, 2.8, 13, 1.1, .1, .2, ink)
        bar.rotation_euler.z = sign * math.pi/4
    lamp = bpy.data.lights.new("Broad key", type="AREA")
    lamp.energy, lamp.size = 1450, 7
    key = bpy.data.objects.new("Key softbox", lamp)
    scene.collection.objects.link(key)
    key.location = (-2, 4, 10)
    key.rotation_euler = (-key.location).to_track_quat("-Z", "Y").to_euler()
    data = bpy.data.cameras.new("Orthographic product view")
    data.type = "ORTHO"
    data.ortho_scale = (width+96)/100
    camera = bpy.data.objects.new("Product camera", data)
    camera.location = (0, 0, 18)
    scene.collection.objects.link(camera)
    scene.camera = camera
    return scene


views = [build("investigation", "96C3C2"), build("settings", "9BB4C8"), build("five-whys", "A5C7CE"),
         build("powershell", "B5C9D6"), build("site-ha", "96C3C2"), build("sql-trace", "A5C7CE"),
         build("vmware", "B5C9D6"), build("support", "96C3C2"), build("clocks", "9BB4C8"),
         build("extended-events", "96C3C2"), build("identity", "A5C7CE"),
         build("performance", "9BB4C8"), build("performance-settings", "96C3C2")]
bpy.context.window.scene = views[0]
bpy.ops.wm.save_as_mainfile(filepath=str(STAGING / "SCCM-previews.blend"), compress=True)
for scene in views:
    bpy.context.window.scene = scene
    bpy.ops.render.render(write_still=True, scene=scene.name)
    rendered = Path(bpy.path.abspath(scene.render.filepath))
    public_path = HERE / (scene.name.split(" | ")[1] + ".png")
    export_public_png(rendered, public_path)
    print("Rendered", scene.name, public_path)
