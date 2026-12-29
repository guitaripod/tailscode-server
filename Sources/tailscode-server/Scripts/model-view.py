"""Makes what a chat shows of a 3D model: a picture, a USDZ, a GLB and what is in them.

Run inside Blender by tailscode-server (`ModelViews`):

    blender -b --factory-startup --disable-autoexec -P model-view.py -- SOURCE FOLDER [HOME]

SOURCE is the model, FOLDER an empty folder of the server's own, and HOME the folder the model was
made in when SOURCE is a kept copy, so textures named relative to it are still found. The model is
only ever read. FOLDER gets `still.jpg` or `still.png`, `model.usdz`, `model.glb` and, last of all,
`info.json`, whose being there says the rest is whole.
"""

import json
import math
import os
import re
import struct
import sys
import time

import bpy
import numpy
from mathutils import Matrix, Vector

STILL = (1600, 1200)
MOST_TRIANGLES = 800_000
MOST_FRAMES = 600
LARGEST_TEXTURE = 2048
BAKE_SECONDS = 12
BAKE_POLYGONS = 200_000
MOST_LAMPS = 6
MESHABLE = {"CURVE", "SURFACE", "META", "FONT"}
SOLID = {"MESH"} | MESHABLE
STARTED = time.monotonic()


def said(words):
    """One line in the server's log, with how far into the run it came."""
    print(f"model-view {time.monotonic() - STARTED:.2f}s {words}", flush=True)


def attempt(name, work, otherwise=None):
    """Runs a step the model can do without, and says so when it could not be done."""
    try:
        return work()
    except Exception as error:
        said(f"{name} failed: {error}")
        return otherwise


def ask(operator, **wanted):
    """Runs an operator with those of its options this Blender has: they come and go between
    versions, and one unknown word refuses the whole call."""
    known = operator.get_rna_type().properties
    return operator(**{name: value for name, value in wanted.items() if name in known})


def load(source, home):
    """Opens a .blend, or brings any other format into an empty scene."""
    ending = os.path.splitext(source)[1].lower()
    if ending == ".blend":
        bpy.ops.wm.open_mainfile(filepath=source, load_ui=False, use_scripts=False)
        if home:
            find_textures(home)
        return
    bpy.ops.wm.read_factory_settings(use_empty=True)
    readers = {
        ".glb": bpy.ops.import_scene.gltf,
        ".gltf": bpy.ops.import_scene.gltf,
        ".fbx": getattr(bpy.ops.wm, "fbx_import", bpy.ops.import_scene.fbx),
        ".obj": bpy.ops.wm.obj_import,
        ".stl": bpy.ops.wm.stl_import,
        ".ply": bpy.ops.wm.ply_import,
        ".usd": bpy.ops.wm.usd_import,
        ".usda": bpy.ops.wm.usd_import,
        ".usdc": bpy.ops.wm.usd_import,
        ".usdz": bpy.ops.wm.usd_import,
    }
    readers[ending](filepath=source)


def find_textures(home):
    """Points pictures named relative to the .blend at the folder the .blend was made in."""
    for image in bpy.data.images:
        if image.source == "FILE" and not image.packed_file and image.filepath.startswith("//"):
            image.filepath = os.path.normpath(os.path.join(home, image.filepath[2:]))


def shown():
    """The objects a render would show that have a surface."""
    layer = bpy.context.view_layer
    return [
        thing for thing in bpy.context.scene.objects
        if thing.type in SOLID and not thing.hide_render and thing.visible_get(view_layer=layer)
    ]


def outline():
    """Points on the surface of everything a render would show, instances among them, in the world:
    enough of them to frame it by, which the corners of its box, out in the air, are not."""
    found = []
    graph = bpy.context.evaluated_depsgraph_get()
    for instance in graph.object_instances:
        thing = instance.object
        if thing.type not in SOLID or thing.original.hide_render or not instance.show_self:
            continue
        matrix = instance.matrix_world.copy()
        if thing.type != "MESH" or len(thing.data.vertices) == 0:
            if thing.type != "MESH":
                found.extend(matrix @ Vector(corner) for corner in thing.bound_box)
            continue
        places = numpy.empty(len(thing.data.vertices) * 3, dtype=numpy.float32)
        thing.data.vertices.foreach_get("co", places)
        places = places.reshape(-1, 3)
        kept = places[:: max(1, len(places) // 400)]
        ends = places[[find(places[:, axis]) for axis in range(3) for find in (numpy.argmin, numpy.argmax)]]
        found.extend(matrix @ Vector(place) for place in numpy.concatenate((kept, ends)).tolist())
        if len(found) > 200_000:
            break
    return found


def bounds(points):
    low = Vector(min(point[axis] for point in points) for axis in range(3))
    high = Vector(max(point[axis] for point in points) for axis in range(3))
    return low, high


def wide(camera_data, scene):
    """The tangents of half the angle a camera sees across and up, or half its size when flat."""
    frame = camera_data.view_frame(scene=scene)
    width = max(point.x for point in frame) - min(point.x for point in frame)
    height = max(point.y for point in frame) - min(point.y for point in frame)
    depth = 1 if camera_data.type == "ORTHO" else -frame[0].z
    return width / 2 / depth, height / 2 / depth


def sees(camera, scene, points):
    """Whether a camera has at least part of the model in front of it and in its frame."""
    across, up = wide(camera.data, scene)
    back = camera.matrix_world.inverted()
    flat = camera.data.type == "ORTHO"
    seen = [back @ point for point in points]
    seen = [point for point in seen if point.z < 0]
    if not seen:
        return False
    placed = [(point.x / (1 if flat else -point.z) / across, point.y / (1 if flat else -point.z) / up) for point in seen]
    return (
        min(x for x, _ in placed) < 0.9 and max(x for x, _ in placed) > -0.9
        and min(y for _, y in placed) < 0.9 and max(y for _, y in placed) > -0.9
    )


def keep_frame(camera, scene):
    """Gives a camera the still's shape without losing anything it framed in the scene's own."""
    across, up = wide(camera.data, scene)
    shape = STILL[0] / STILL[1]
    across = max(across, up * shape)
    camera.data.sensor_fit = "HORIZONTAL"
    if camera.data.type == "ORTHO":
        camera.data.ortho_scale = across * 2
    else:
        camera.data.type = "PERSP"
        camera.data.angle_x = 2 * math.atan(across)


def new_camera(scene, points):
    """A camera at the model's front corner, a little above it, with all of it in the frame."""
    low, high = bounds(points)
    middle = (low + high) / 2
    data = bpy.data.cameras.new("Tailscode view")
    data.sensor_fit = "HORIZONTAL"
    data.angle_x = math.radians(38)
    camera = bpy.data.objects.new("Tailscode view", data)
    scene.collection.objects.link(camera)
    away = Vector((0.62, -1.0, 0.5)).normalized()
    turn = away.to_track_quat("Z", "Y")
    across = math.tan(data.angle_x / 2) * 0.84
    up = across * STILL[1] / STILL[0]
    back = turn.inverted()
    far = 0
    for point in points:
        local = back @ (point - middle)
        far = max(far, abs(local.x) / across + local.z, abs(local.y) / up + local.z)
    far = max(far, 0.001)
    camera.matrix_world = Matrix.Translation(middle + away * far) @ turn.to_matrix().to_4x4()
    data.clip_start = far / 1000
    data.clip_end = far * 100
    scene.camera = camera
    return camera


def is_dark(scene):
    """Whether nothing in the scene gives light."""
    layer = bpy.context.view_layer
    if any(thing.type == "LIGHT" and not thing.hide_render and thing.visible_get(view_layer=layer) for thing in scene.objects):
        return False
    world = scene.world
    if world is None:
        return True
    if world.node_tree is None:
        return max(world.color) < 0.02
    for node in world.node_tree.nodes:
        if node.type == "BACKGROUND":
            if node.inputs[0].is_linked:
                return False
            if max(node.inputs[0].default_value[:3]) * node.inputs[1].default_value > 0.02:
                return False
    return True


def light_up(scene, camera, points):
    """A photographer's three lamps round the model and a soft room behind them. Only the key throws a
    shadow, as in the live view."""
    low, high = bounds(points)
    middle, reach = (low + high) / 2, max((high - low).length / 2, 0.001)
    turn = camera.matrix_world.to_quaternion()
    for name, place, power, size in (
        ("key", (-1.6, 1.8, 1.6), 130, 1.1), ("fill", (2.2, 0.3, 1.2), 14, 2.4), ("rim", (0.9, 1.7, -2.0), 150, 1.0),
    ):
        lamp = bpy.data.lights.new(f"Tailscode {name}", "AREA")
        lamp.energy = power * reach * reach
        lamp.size = size * reach
        lamp.use_shadow = name == "key"
        thing = bpy.data.objects.new(lamp.name, lamp)
        at = turn @ Vector(place) * reach * 1.5
        thing.matrix_world = Matrix.Translation(middle + at) @ at.to_track_quat("Z", "Y").to_matrix().to_4x4()
        scene.collection.objects.link(thing)
    world = bpy.data.worlds.new("Tailscode room")
    if world.node_tree is None:
        world.use_nodes = True
    scene.world = world
    for node in world.node_tree.nodes:
        if node.type == "BACKGROUND":
            node.inputs[0].default_value = (0.8, 0.86, 1.0, 1)
            node.inputs[1].default_value = 0.16


def render(folder, clear):
    """The picture of the model: Blender's real-time engine, or its path tracer on a machine whose
    graphics that engine cannot use."""
    scene = bpy.context.scene
    settings = scene.render
    settings.resolution_x, settings.resolution_y = STILL
    settings.resolution_percentage = 100
    settings.pixel_aspect_x = settings.pixel_aspect_y = 1
    settings.use_border = False
    settings.use_multiview = False
    settings.use_sequencer = False
    settings.film_transparent = clear
    settings.use_file_extension = True
    if hasattr(settings.image_settings, "media_type"):
        settings.image_settings.media_type = "IMAGE"
    settings.image_settings.file_format = "PNG" if clear else "JPEG"
    settings.image_settings.color_mode = "RGBA" if clear else "RGB"
    settings.image_settings.quality = 90
    path = os.path.join(folder, "still.png" if clear else "still.jpg")
    settings.filepath = path
    if hasattr(getattr(scene, "eevee", None), "light_threshold"):
        scene.eevee.light_threshold = 0.0001
    engines = bpy.types.RenderSettings.bl_rna.properties["engine"].enum_items.keys()
    for engine in ("BLENDER_EEVEE", "BLENDER_EEVEE_NEXT", "CYCLES"):
        if engine not in engines and engine != "CYCLES":
            continue
        settings.engine = engine
        if engine == "CYCLES":
            scene.cycles.device = "CPU"
            scene.cycles.samples = 48
            scene.cycles.use_denoising = True
            scene.cycles.time_limit = 10
        attempt(engine, lambda: bpy.ops.render.render(write_still=True))
        if os.path.exists(path) and os.path.getsize(path) > 0:
            said(f"rendered with {engine}")
            return os.path.basename(path)
    return None


def backdrop(path):
    """The colour behind the model in its still, which a live view stands it in front of: the middle
    one along the top edge, where a scene shows the most of its world."""
    picture = bpy.data.images.load(path)
    try:
        width, height = picture.size
        pixels = numpy.empty(width * height * 4, dtype=numpy.float32)
        picture.pixels.foreach_get(pixels)
        top = pixels.reshape(height, width, 4)[-max(1, height // 60):, :, :3].reshape(-1, 3)
        return [round(float(value), 4) for value in numpy.median(top, axis=0)]
    finally:
        bpy.data.images.remove(picture)


def strength(lamp):
    """The colour a lamp shines in, in what Blender counts its power in."""
    colour = Vector(lamp.color)
    if getattr(lamp, "use_temperature", False):
        colour = Vector(a * b for a, b in zip(colour, lamp.temperature_color))
    return colour * lamp.energy * 2 ** getattr(lamp, "exposure", 0)


def lamps(points, scale):
    """The lamps that light the scene, the strongest that throws a shadow first, each as what a renderer
    needs to know of any lamp: how much it gives straight ahead at a metre's distance, how wide it is,
    and which way it shines if that matters. The sun is a lamp a long way off."""
    low, high = bounds(points)
    middle, reach = (low + high) / 2, max((high - low).length / 2, 1e-6)
    found = []
    for instance in bpy.context.evaluated_depsgraph_get().object_instances:
        thing = instance.object
        if thing.type != "LIGHT" or thing.original.hide_render or not instance.show_self:
            continue
        lamp, matrix = thing.data, instance.matrix_world.copy()
        place, grown = matrix.translation, matrix.to_scale()
        facing = -(matrix.to_3x3() @ Vector((0, 0, 1))).normalized()
        light, cone, even = strength(lamp), None, True
        if lamp.type == "SUN":
            far = reach * 60
            place = middle - facing * far
            light, wide = light * far * far, 2 * far * math.tan(min(lamp.angle, 1) / 2)
        elif lamp.type == "AREA":
            tall = lamp.size_y if lamp.shape in {"RECTANGLE", "ELLIPSE"} else lamp.size
            area = abs(lamp.size * grown.x * tall * grown.y) * (math.pi / 4 if lamp.shape in {"DISK", "ELLIPSE"} else 1)
            light, wide, even = light / math.pi * (1 if getattr(lamp, "normalize", True) else area), math.sqrt(area), False
        else:
            ball = math.pi * lamp.shadow_soft_size ** 2
            light, wide = light / (4 * math.pi) * (1 if getattr(lamp, "normalize", True) else ball), math.sqrt(ball)
            if lamp.type == "SPOT":
                edge = math.cos(lamp.spot_size / 2)
                cone = [round(edge, 5), round(edge + (1 - edge) * max(lamp.spot_blend, 1e-3), 5)]
        way = middle - place
        ahead = max(way.normalized().dot(facing), 0.05) if not even else 1
        weight = max(light) * ahead / max(way.length_squared, (reach * 0.2) ** 2)
        one = {"at": flat(place, scale), "light": [round(value * scale * scale, 6) for value in light], "width": round(wide * scale, 6)}
        if not even or cone:
            one["facing"] = flat(facing, 1)
        if cone:
            one["cone"] = cone
        if lamp.use_shadow:
            one["shadow"] = True
        if weight > 0:
            found.append((weight, one))
    if not found:
        return []
    found.sort(key=lambda pair: -pair[0])
    first = next((pair for pair in found if pair[1].get("shadow")), found[0])
    rest = [pair for pair in found if pair is not first and pair[0] > found[0][0] * 0.004]
    return [one for _, one in [first] + rest[: MOST_LAMPS - 1]]


def room(world):
    """The light the scene's world gives from everywhere, as the one colour it comes to."""
    if world is None:
        return [0, 0, 0]
    if world.node_tree is None:
        return [round(value, 5) for value in world.color]
    total = numpy.zeros(3)
    for node in world.node_tree.nodes:
        if node.type != "BACKGROUND":
            continue
        colour = numpy.array(node.inputs[0].default_value[:3])
        if node.inputs[0].is_linked:
            picture = getattr(node.inputs[0].links[0].from_node, "image", None)
            colour = numpy.array((0.4, 0.5, 0.65))
            if picture is not None and picture.size[0] * picture.size[1] > 0:
                small = picture.copy()
                small.scale(256, 128)
                pixels = numpy.empty(256 * 128 * 4, dtype=numpy.float32)
                small.pixels.foreach_get(pixels)
                level = numpy.cos((numpy.arange(128) + 0.5) / 128 * math.pi - math.pi / 2)
                colour = numpy.average(pixels.reshape(128, 256, 4)[:, :, :3].mean(axis=1), axis=0, weights=level)
                bpy.data.images.remove(small)
        total = numpy.maximum(total, colour * node.inputs[1].default_value)
    return [round(float(value), 5) for value in total]


def film(scene):
    """How the scene turns light into colour: the one of the three films every client draws that is
    nearest to it."""
    name = scene.view_settings.view_transform.lower()
    return "filmic" if "filmic" in name else "standard" if name in {"standard", "raw"} else "agx"


def lighting(scene, points, scale):
    """What a live view lights the model with to look as it does in the still."""
    return {"lamps": lamps(points, scale), "room": room(scene.world), "film": film(scene), "exposure": round(scene.view_settings.exposure, 4)}


def flat(point, scale):
    """A place in Blender's world as USD and glTF have it: metres, with Y up."""
    return [round(point.x * scale, 6), round(point.z * scale, 6), round(-point.y * scale, 6)]


def view(camera, points, scale):
    """Where the still was taken from, so a live view can open on the very same picture."""
    low, high = bounds(points)
    middle = (low + high) / 2
    matrix = camera.matrix_world
    place, ahead = matrix.translation.copy(), (matrix.to_quaternion() @ Vector((0, 0, -1))).normalized()
    above = (matrix.to_quaternion() @ Vector((0, 1, 0))).normalized()
    reach = max((middle - place).dot(ahead), (high - low).length * 0.05, 0.0001)
    aim = place + ahead * reach
    angle = camera.data.angle_x if camera.data.type != "ORTHO" else math.radians(12)
    if camera.data.type == "ORTHO":
        place = aim - ahead * (camera.data.ortho_scale / 2 / math.tan(angle / 2))
    up = 2 * math.atan(math.tan(angle / 2) * STILL[1] / STILL[0])
    return {"from": flat(place, scale), "at": flat(aim, scale), "up": flat(above, 1), "angle": round(math.degrees(up), 4)}


def make_mesh(things):
    """Turns text, curves and the like into meshes, which is all a USDZ viewer draws."""
    turned = [thing for thing in things if thing.type in MESHABLE]
    if not turned:
        return
    bpy.ops.object.select_all(action="DESELECT")
    for thing in turned:
        thing.select_set(True)
    bpy.context.view_layer.objects.active = turned[0]
    bpy.ops.object.convert(target="MESH")


def triangles():
    graph = bpy.context.evaluated_depsgraph_get()
    total, each = 0, {}
    for instance in graph.object_instances:
        thing = instance.object
        if thing.type != "MESH" or thing.original.hide_render or not instance.show_self:
            continue
        mesh = thing.data
        count = len(mesh.loops) - 2 * len(mesh.polygons)
        total += count
        each[thing.original.name] = each.get(thing.original.name, 0) + count
    return total, each


def thin_out(things):
    """Brings a model of millions of triangles down to what a phone turns smoothly. Every object is
    worked out in one go and then settled, so neither exporter has to do it over."""
    total, each = triangles()
    if total <= MOST_TRIANGLES:
        return total, False
    share = MOST_TRIANGLES / total
    cut = [thing for thing in things if thing.type == "MESH" and each.get(thing.name, 0) >= 2000]
    for thing in cut:
        thing.modifiers.new("Tailscode", "DECIMATE").ratio = share
    graph = bpy.context.evaluated_depsgraph_get()
    settled = [
        (thing, bpy.data.meshes.new_from_object(thing.evaluated_get(graph), preserve_all_data_layers=True, depsgraph=graph))
        for thing in cut if not any(modifier.type == "ARMATURE" for modifier in thing.modifiers)
    ]
    for thing, mesh in settled:
        thing.modifiers.clear()
        thing.data = mesh
    said(f"thinned {total} triangles")
    return total, True


def surface(material):
    """The shader a material ends in."""
    if material.node_tree is None:
        return None
    ends = [node for node in material.node_tree.nodes if node.type == "OUTPUT_MATERIAL"]
    ends.sort(key=lambda node: not node.is_active_output)
    for end in ends:
        if end.inputs["Surface"].is_linked:
            return end.inputs["Surface"].links[0].from_node
    return None


def source(socket):
    """What feeds a socket, looking through the reroutes between."""
    while socket is not None and socket.is_linked:
        link = socket.links[0]
        if link.from_node.type != "REROUTE":
            return link.from_node
        socket = link.from_node.inputs[0]
    return None


CARRIED = {
    "Base Color": {"TEX_IMAGE"},
    "Metallic": {"TEX_IMAGE", "SEPARATE_COLOR"},
    "Roughness": {"TEX_IMAGE", "SEPARATE_COLOR"},
    "Normal": {"NORMAL_MAP"},
}


def lost(material):
    """The parts of a material no exporter carries, because Blender works them out as it renders."""
    end = surface(material)
    if end is None:
        return []
    if end.type != "BSDF_PRINCIPLED":
        return ["Base Color"]
    found = []
    for name, carried in CARRIED.items():
        feeding = source(end.inputs[name])
        if feeding is not None and feeding.type not in carried:
            found.append(name)
    if found:
        found += [name for name in CARRIED if name not in found and source(end.inputs[name]) is not None]
    return found


def colour_of(node, depth=0):
    """The socket that says what colour a shader is, looking into mixed ones."""
    if node is None or depth > 6:
        return None
    for name in ("Base Color", "Color"):
        if name in node.inputs:
            return node.inputs[name]
    for socket in node.inputs:
        if socket.type == "SHADER" and socket.is_linked:
            found = colour_of(source(socket), depth + 1)
            if found is not None:
                return found
    return None


GLASS = {"BSDF_GLASS", "BSDF_REFRACTION", "BSDF_TRANSPARENT"}


def see_through(things):
    """Makes glass clear in a way a viewer draws: neither format carries how light bends through a
    solid, and glass that is left as it is arrives as painted plaster. A still with nothing behind the
    model has it that way from the start, since there is nothing for the glass to bend."""
    for material in {slot.material for thing in things for slot in thing.material_slots if slot.material}:
        end = surface(material)
        if end is None:
            continue
        if end.type in GLASS:
            colour = tuple(end.inputs["Color"].default_value)
            rough = end.inputs["Roughness"].default_value if "Roughness" in end.inputs else 0
            clear = material.node_tree.nodes.new("ShaderNodeBsdfPrincipled")
            clear.inputs["Base Color"].default_value = colour
            clear.inputs["Roughness"].default_value = rough
            clear.inputs["Alpha"].default_value = 0.22
            for link in list(end.outputs[0].links):
                material.node_tree.links.new(clear.outputs[0], link.to_socket)
        elif end.type == "BSDF_PRINCIPLED" and "Transmission Weight" in end.inputs:
            through, alpha = end.inputs["Transmission Weight"], end.inputs["Alpha"]
            if through.is_linked or alpha.is_linked or through.default_value < 0.05:
                continue
            alpha.default_value *= 1 - 0.78 * through.default_value
            through.default_value = 0
        else:
            continue
        if hasattr(material, "surface_render_method"):
            material.surface_render_method = "BLENDED"


def unwrap(thing):
    """A UV map of the bake's own, so no two faces share a pixel."""
    mesh = thing.data
    layer = mesh.uv_layers.new(name="TailscodeBake")
    if layer is None:
        raise RuntimeError("no room for another UV map")
    mesh.uv_layers.active = layer
    bpy.ops.object.select_all(action="DESELECT")
    thing.select_set(True)
    bpy.context.view_layer.objects.active = thing
    bpy.ops.object.mode_set(mode="EDIT")
    bpy.ops.mesh.select_all(action="SELECT")
    bpy.ops.uv.smart_project(angle_limit=math.radians(66), island_margin=0.01)
    bpy.ops.object.mode_set(mode="OBJECT")


def bake_one(thing, slots, folder, size):
    """Paints what Blender works out for one object onto pictures any viewer can read."""
    unwrap(thing)
    pictures = {}
    wanted = sorted({name for _, names in slots for name in names})
    for name in wanted:
        picture = bpy.data.images.new(f"{thing.name} {name}", size, size, alpha=False, is_data=name != "Base Color")
        undo = []
        for index, slot in enumerate(thing.material_slots):
            material = slot.material
            if material is None or material.node_tree is None:
                continue
            tree = material.node_tree
            target = tree.nodes.new("ShaderNodeTexImage")
            target.image = picture
            tree.nodes.active = target
            undo.append((tree, target))
            if name != "Normal":
                shine(tree, surface(material), name, undo)
        bpy.ops.object.bake(type="NORMAL" if name == "Normal" else "EMIT", margin=4, use_clear=True)
        for tree, node in reversed(undo):
            if isinstance(node, tuple):
                tree.links.new(*node)
            else:
                tree.nodes.remove(node)
        path = os.path.join(folder, re.sub(r"[^A-Za-z0-9]+", "-", picture.name) + ".png")
        picture.filepath_raw, picture.file_format = path, "PNG"
        picture.save()
        pictures[name] = picture
    for index, names in slots:
        wear(thing.material_slots[index], pictures, names)
    if len(slots) == len(thing.material_slots) and not wants_its_maps(thing):
        for layer in [layer.name for layer in thing.data.uv_layers if layer.name != "TailscodeBake"]:
            thing.data.uv_layers.remove(thing.data.uv_layers[layer])


def wants_its_maps(thing):
    """Whether something besides the painted pictures still reads the UV maps an object came with.
    When nothing does, the bake's is left as the only one, which is the one every viewer reads."""
    if any(modifier.type == "NODES" or getattr(modifier, "uv_layer", "") for modifier in thing.modifiers):
        return True
    for slot in thing.material_slots:
        end = surface(slot.material)
        for name in ("Emission Color", "Alpha"):
            if end is not None and name in end.inputs and end.inputs[name].is_linked:
                return True
    return False


def shine(tree, end, name, undo):
    """Has a material give off the value of one of its inputs as light, which a bake reads exactly."""
    output = next(node for node in tree.nodes if node.type == "OUTPUT_MATERIAL" and node.inputs["Surface"].is_linked)
    before = output.inputs["Surface"].links[0].from_socket
    glow = tree.nodes.new("ShaderNodeEmission")
    socket = colour_of(end) if name == "Base Color" else (end.inputs.get(name) if end else None)
    if socket is not None and socket.is_linked:
        tree.links.new(socket.links[0].from_socket, glow.inputs["Color"])
    elif socket is not None:
        value = socket.default_value
        glow.inputs["Color"].default_value = (value, value, value, 1) if isinstance(value, float) else tuple(value)
    tree.links.new(glow.outputs[0], output.inputs["Surface"])
    undo.append((tree, glow))
    undo.append((tree, (before, output.inputs["Surface"])))


def wear(slot, pictures, names):
    """Gives one slot a copy of its material that reads the baked pictures."""
    material = slot.material.copy()
    slot.material = material
    tree = material.node_tree
    end = surface(material)
    if end is None or end.type != "BSDF_PRINCIPLED":
        output = next(node for node in tree.nodes if node.type == "OUTPUT_MATERIAL")
        end = tree.nodes.new("ShaderNodeBsdfPrincipled")
        tree.links.new(end.outputs[0], output.inputs["Surface"])
    place = tree.nodes.new("ShaderNodeUVMap")
    place.uv_map = "TailscodeBake"
    for name in names:
        read = tree.nodes.new("ShaderNodeTexImage")
        read.image = pictures[name]
        tree.links.new(place.outputs[0], read.inputs[0])
        if name == "Normal":
            bump = tree.nodes.new("ShaderNodeNormalMap")
            bump.uv_map = "TailscodeBake"
            tree.links.new(read.outputs[0], bump.inputs["Color"])
            tree.links.new(bump.outputs[0], end.inputs["Normal"])
        else:
            tree.links.new(read.outputs[0], end.inputs[name])


def bake(things, folder):
    """Paints the materials no exporter carries, for as long as there is time. Answers whether all
    of them made it."""
    waiting = []
    for thing in things:
        if thing.type != "MESH":
            continue
        slots = [
            (index, names) for index, slot in enumerate(thing.material_slots)
            if slot.material is not None and (names := lost(slot.material))
        ]
        if slots:
            waiting.append((thing, slots))
    if not waiting:
        return True
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = 1
    scene.cycles.use_denoising = False
    scene.render.bake.use_selected_to_active = False
    size = 1024 if len(waiting) <= 8 else 512
    whole, until = True, time.monotonic() + BAKE_SECONDS
    painted = 0
    for thing, slots in waiting:
        if time.monotonic() > until or len(thing.data.polygons) > BAKE_POLYGONS or thing.library is not None:
            whole = False
            continue
        if thing.data.users > 1:
            thing.data = thing.data.copy()
        done = attempt(f"baking {thing.name}", lambda: bake_one(thing, slots, folder, size) or True, False)
        whole = whole and done
        painted += 1 if done else 0
    said(f"painted {painted} of {len(waiting)} objects")
    return whole


def shrink_textures():
    """Cuts pictures down to what a screen can show of them."""
    for image in bpy.data.images:
        if image.source not in {"FILE", "GENERATED"} or max(image.size) <= LARGEST_TEXTURE:
            continue
        share = LARGEST_TEXTURE / max(image.size)
        attempt(f"shrinking {image.name}", lambda: image.scale(max(1, int(image.size[0] * share)), max(1, int(image.size[1] * share))))


def moves(scene):
    """Whether anything that can move in a viewer does: objects, bones and shape keys."""
    def has(thing):
        data = getattr(thing, "animation_data", None)
        return data is not None and (data.action is not None or len(data.nla_tracks) > 0)

    for thing in scene.objects:
        keys = getattr(thing.data, "shape_keys", None) if thing.data else None
        if has(thing) or (keys is not None and has(keys)):
            return scene.frame_end > scene.frame_start
    return False


def write_usdz(path, moving, scale):
    ask(
        bpy.ops.wm.usd_export, filepath=path, selected_objects_only=True, export_animation=moving, export_lights=False, export_cameras=False,
        convert_world_material=False, export_hair=False, export_volumes=False, export_curves=False, export_points=False,
        evaluation_mode="RENDER", convert_orientation=True, export_global_forward_selection="NEGATIVE_Z",
        export_global_up_selection="Y", convert_scene_units="CUSTOM", meters_per_unit=scale,
        generate_preview_surface=True, generate_materialx_network=False, root_prim_path="/root",
    )


def straighten(things):
    """glTF says where a thing is, how it is turned and how large, and nothing else: one turned inside
    a stretched parent leans in a way those three cannot tell. What they leave out goes into its mesh."""
    graph = bpy.context.evaluated_depsgraph_get()
    for thing in things:
        if thing.type != "MESH" or any(child.type in SOLID for child in thing.children):
            continue
        if any(modifier.type == "ARMATURE" for modifier in thing.modifiers) or thing.data.shape_keys:
            continue
        local = thing.parent.matrix_world.inverted_safe() @ thing.matrix_world if thing.parent else thing.matrix_world
        rest = Matrix.LocRotScale(*local.decompose()).inverted_safe() @ local
        if all(abs(rest[row][column] - (row == column)) < 1e-4 for row in range(4) for column in range(4)):
            continue
        if thing.modifiers:
            mesh = bpy.data.meshes.new_from_object(thing.evaluated_get(graph), preserve_all_data_layers=True, depsgraph=graph)
            thing.modifiers.clear()
            thing.data = mesh
        elif thing.data.users > 1:
            thing.data = thing.data.copy()
        thing.data.transform(rest)


def write_glb(path, moving, scale):
    ask(
        bpy.ops.export_scene.gltf, filepath=path, export_format="GLB", use_selection=True, export_yup=True, export_apply=True,
        export_animations=moving, export_animation_mode="SCENE", export_cameras=False, export_lights=False,
        export_image_format="AUTO", export_image_webp_fallback=True, export_extras=False,
    )
    if abs(scale - 1) > 1e-9:
        to_metres(path, scale)


def to_metres(path, scale):
    """Holds everything in a GLB in one object of the scene's scale: the exporter writes Blender's
    own numbers whatever unit the scene is in."""
    with open(path, "rb") as file:
        head, size = file.read(12), struct.unpack("<I", file.read(4))[0]
        file.read(4)
        model = json.loads(file.read(size))
        rest = file.read()
    scene = model["scenes"][model.get("scene", 0)]
    model["nodes"].append({"name": "Scene", "scale": [scale] * 3, "children": scene["nodes"]})
    scene["nodes"] = [len(model["nodes"]) - 1]
    words = json.dumps(model, ensure_ascii=False, separators=(",", ":")).encode()
    words += b" " * (-len(words) % 4)
    with open(path, "wb") as file:
        file.write(head[:8] + struct.pack("<I", 20 + len(words) + len(rest)))
        file.write(struct.pack("<II", len(words), 0x4E4F534A) + words + rest)


def names_in(path):
    """Blender's own name for each object, by the address a USD viewer knows it under: USD takes no
    spaces or accents, so `Teapot Lid` is `Teapot_Lid` there."""
    from pxr import Usd

    stage = Usd.Stage.Open(path)
    found = {}
    for prim in stage.Traverse():
        name = prim.GetAttribute("userProperties:blender:object_name")
        if name and name.HasAuthoredValue():
            found[str(prim.GetPath()).lstrip("/")] = name.Get()
    return found


def choose_what_shows(scene):
    """Selects what the picture shows, with the empties and bones that hold it, for the exporters."""
    layer = bpy.context.view_layer
    for thing in scene.objects:
        if thing.name in layer.objects:
            thing.select_set(not thing.hide_render and thing.type not in {"LIGHT", "CAMERA"})


def main():
    arguments = sys.argv[sys.argv.index("--") + 1:]
    path, folder = arguments[0], arguments[1]
    load(path, arguments[2] if len(arguments) > 2 else None)
    scene = bpy.context.scene
    points = outline()
    if not points:
        print("model-view-empty", flush=True)
        sys.exit(4)
    said("loaded")
    camera = scene.camera
    if camera is not None and camera.type == "CAMERA" and sees(camera, scene, points):
        keep_frame(camera, scene)
    else:
        camera = new_camera(scene, points)
    dark = is_dark(scene)
    if dark:
        light_up(scene, camera, points)
        attempt("clearing glass", lambda: see_through(shown()))
    scale = scene.unit_settings.scale_length or 1
    low, high = bounds(points)
    info = {"version": 1, "camera": view(camera, points, scale), "clear": dark}
    size = (high - low) * scale
    info["size"] = [round(size.x, 6), round(size.z, 6), round(size.y, 6)]
    info["middle"] = flat((low + high) / 2, scale)
    info["light"] = attempt("reading the lamps", lambda: lighting(scene, points, scale))
    info["still"] = render(folder, dark)
    if not dark and info["still"]:
        info["backdrop"] = attempt("reading the backdrop", lambda: backdrop(os.path.join(folder, info["still"])))
    attempt("turning curves into meshes", lambda: make_mesh(shown()))
    things = shown()
    info["triangles"], info["thinned"] = thin_out(things)
    attempt("clearing glass", lambda: see_through(things))
    info["whole"] = bake(things, folder)
    shrink_textures()
    moving = moves(scene)
    if moving and scene.frame_end - scene.frame_start > MOST_FRAMES:
        scene.frame_end = scene.frame_start + MOST_FRAMES
    choose_what_shows(scene)
    usdz, glb = os.path.join(folder, "model.usdz"), os.path.join(folder, "model.glb")
    info["usdz"] = attempt("writing USDZ", lambda: write_usdz(usdz, moving, scale) or os.path.getsize(usdz))
    said("wrote USDZ")
    attempt("straightening", lambda: straighten(things))
    info["glb"] = attempt("writing GLB", lambda: write_glb(glb, moving, scale) or os.path.getsize(glb))
    said("wrote GLB")
    info["moves"] = moving
    info["moment"] = round(max(0, scene.frame_current - scene.frame_start) / (scene.render.fps / scene.render.fps_base), 3) if moving else 0
    info["seconds"] = round((scene.frame_end - scene.frame_start) / (scene.render.fps / scene.render.fps_base), 3) if moving else 0
    info["names"] = attempt("reading names", lambda: names_in(usdz), {})
    info["parts"] = len({thing.name for thing in things})
    if not info["usdz"] and not info["glb"]:
        sys.exit(5)
    with open(os.path.join(folder, "info.part"), "w", encoding="utf-8") as file:
        json.dump(info, file, ensure_ascii=False)
    os.replace(os.path.join(folder, "info.part"), os.path.join(folder, "info.json"))
    said("done")
    sys.stdout.flush()
    os._exit(0)


main()
