# SPDX-License-Identifier: GPL-3.0-or-later
"""Blender-only, procedural geometry pass. Reads numeric transforms, never .blend files."""
import json
from math import cos, sin
from pathlib import Path

import bpy
from mathutils import Vector


def material(name, color, metallic=0, roughness=.35):
    value = bpy.data.materials.new(name)
    value.use_nodes = True
    shader = value.node_tree.nodes.get("Principled BSDF")
    shader.inputs["Base Color"].default_value = (*color, 1)
    shader.inputs["Metallic"].default_value = metallic
    shader.inputs["Roughness"].default_value = roughness
    value.diffuse_color = (*color, 1)
    return value


def finish(surface, bevel=0):
    obj = bpy.context.object
    obj.data.materials.append(surface)
    if bevel:
        edge = obj.modifiers.new("edge", "BEVEL")
        edge.width, edge.segments = bevel, 3
    return obj


def point_at(obj, target):
    direction = Vector(target)-obj.location
    obj.rotation_euler = direction.to_track_quat("-Z", "Y").to_euler()
    return direction.length


def setup(width):
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.world = bpy.data.worlds.new("dusk")
    scene.world.color = (.014, .029, .042)
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = 12
    scene.cycles.max_bounces = 3
    scene.cycles.use_denoising = False
    scene.render.resolution_x = width
    scene.render.resolution_y = width*16//9
    scene.render.resolution_percentage = 100
    scene.render.image_settings.file_format = "PNG"
    scene.render.fps = 30
    bpy.ops.object.camera_add()
    scene.camera = bpy.context.object
    lens = scene.camera.data
    lens.lens = 48
    lens.sensor_fit = "HORIZONTAL"
    lens.dof.use_dof = True
    lens.dof.aperture_fstop = 9

    for location, energy, size, tint in [((-3, -5, 6), 920, 5, (1, .81, .53)),
                                         ((4, 1, 7), 1050, 4, (.55, .81, 1)),
                                         ((0, 6, 4), 550, 4, (1, .67, .42))]:
        bpy.ops.object.light_add(type="AREA", location=location)
        light = bpy.context.object
        light.data.energy = energy
        light.data.size = size
        light.data.color = tint
        point_at(light, (0, 0, 0))
    # A seamless cyclorama, with a circular fillet between the table and back wall.
    arc = [(10+6*sin(i*.157), 6-6*cos(i*.157)) for i in range(11)]
    profile = [(-40, 0), *arc, (16, 50)]
    mesh = bpy.data.meshes.new("cyclorama")
    points = [(x, y, z) for y, z in profile for x in (-50, 50)]
    faces = [(i, i+1, i+3, i+2) for i in range(0, len(points)-2, 2)]
    mesh.from_pydata(points, [], faces)
    stage = bpy.data.objects.new("floor", mesh)
    bpy.context.collection.objects.link(stage)
    mesh.materials.append(material("ink", (.006, .023, .039), .06, .69))
    return scene


def instance(template):
    copy = template.copy()
    bpy.context.collection.objects.link(copy)
    return copy


def coin_rig(scene):
    gold = material("gold", (1, .48, .09), .81, .25)
    polish = material("polish", (1, .77, .31), .63, .21)
    etching = material("patina", (.31, .092, .011), .48, .43)
    bpy.ops.mesh.primitive_cylinder_add(vertices=64, radius=.485, depth=1)
    billet = finish(gold, .021)
    bpy.ops.mesh.primitive_torus_add(major_radius=.406, minor_radius=.015, major_segments=64, minor_segments=8)
    rim = finish(polish)
    bpy.ops.object.text_add()
    emblem = finish(polish)
    emblem.data.font = bpy.data.fonts.load("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf")
    emblem.data.align_x = "CENTER"
    emblem.data.align_y = "CENTER"
    emblem.data.body = "₽"
    emblem.data.size = .83
    emblem.data.extrude = .017
    emblem.data.bevel_depth = .005
    bpy.ops.mesh.primitive_torus_add(major_radius=.482, minor_radius=.015,
                                   major_segments=48, minor_segments=6)
    groove = finish(etching)
    dies = []
    for source in (billet, rim, emblem, groove):
        source.hide_render = True

    def pose(data):
        stacks = data["stacks"]
        while len(dies) < len(stacks):
            dies.append([instance(billet), instance(rim), instance(emblem)]+[instance(groove) for _ in range(8)])
        for i, die in enumerate(dies):
            for part in die:
                part.hide_render = i >= len(stacks)
            if i >= len(stacks):
                continue
            x, y, h = stacks[i]
            body, band, stamp = die[:3]
            body.location = x, y, h/2
            body.scale.z = h
            band.location = x, y, h
            stamp.location = x, y, h+.003
            slots = min(9, max(1, round(h/.105)))
            for j, ring in enumerate(die[3:], 1):
                ring.hide_render = j >= slots
                ring.location = x, y, h*j/slots
        n = data["progress"]
        distance = 1.74+min(13.4, n**1.48*.39)
        camera = scene.camera
        camera.location = (distance*.037, -distance*.872, distance*.58)
        camera.data.dof.focus_distance = point_at(camera, (0, 0, max(s[2] for s in stacks)*.47))
    return pose


def witness_rig(scene):
    paper = [material("mint", color) for color in
             ((.06, .65, .34), (.17, .72, .46), (.08, .53, .28), (.34, .89, .45))]
    white = material("ivory", (.99, .93, .74))
    dark = material("black", (.008, .019, .025))
    bpy.ops.object.empty_add(location=(0, 0, 1.05))
    root = bpy.context.object
    mesh = bpy.data.meshes.new("folds")
    verts = [(0, 0, 0)]
    outline = [(-1., .57), (-.61, .47), (-.26, .71), (.14, .55), (.69, .66),
               (1., .54), (.88, -.07), (1., -.47), (.62, -.43), (.18, -.62),
               (-.22, -.45), (-.77, -.63), (-.99, -.37), (-.91, .08)]
    verts.extend((x, .113*(-1)**i, z) for i, (x, z) in enumerate(outline))
    mesh.from_pydata(verts, [], [(0, (i+1)%len(outline)+1, i+1) for i in range(len(outline))])
    face = bpy.data.objects.new("folded-note", mesh)
    bpy.context.collection.objects.link(face)
    face.parent = root
    for shade in paper:
        mesh.materials.append(shade)
    for i, patch in enumerate(mesh.polygons):
        patch.material_index = i%len(paper)
    face.modifiers.new("paper", "SOLIDIFY").thickness = .026
    face.modifiers.new("rounded", "BEVEL").width = .018

    def sphere(location, scale, surface):
        bpy.ops.mesh.primitive_uv_sphere_add(radius=1, segments=32, ring_count=16)
        obj = finish(surface)
        obj.parent = root
        obj.location = location
        obj.scale = scale
        bpy.ops.object.shade_smooth()
        return obj

    pupils, hands = [], []
    for sign in (-1, 1):
        sphere((sign*.26, -.12, .13), (.26, .146, .31), white)
        pupils.append(sphere((sign*.26, -.249, .12), (.13, .065, .18), dark))
        sphere((sign*.26+.032, -.312, .178), (.034, .023, .034), white)
        sphere((sign*.42, 0, -.677), (.056, .054, .284), dark)
        sphere((sign*.44, -.045, -.951), (.201, .146, .099), white)
        arm = sphere((sign*.985, 0, 0), (.357, .041, .043), paper[1])
        palm = sphere((sign*1.26, 0, 0), (.122, .089, .129), white)
        hands.append((arm, palm))
    mouth = sphere((0, -.166, -.266), (.14, .05, .035), dark)

    def pose(data):
        t = data["frame"]
        reaction = data["reaction"]
        gaze = data["gaze"]
        mouth.scale.z = .035+.095*reaction
        for sign, eye, (arm, palm) in zip((-1, 1), pupils, hands):
            eye.location.x = sign*.26+gaze*.055
            eye.location.z = .12+.049*reaction
            angle = .06*sin(t*.141)+1.2*reaction-.23
            arm.rotation_euler.y = -sign*angle
            arm.location = (sign*(.81+.30*cos(angle)), 0, .30*sin(angle))
            palm.location = (sign*(.81+.61*cos(angle)), 0, .61*sin(angle))
        camera = scene.camera
        camera.location = (sin(t*.033)*.96, -4.61, 1.54)
        camera.data.dof.focus_distance = point_at(camera, (0, 0, 1.08))
    return pose


def main():
    task = json.loads(Path("geometry.json").read_text())
    scene = setup(task["width"])
    pose = {"coins": coin_rig, "receipt": witness_rig}[task["prop"]](scene)
    for i, frame in enumerate(task["frames"]):
        scene.frame_set(frame["frame"])
        pose(frame)
        scene.render.filepath = str(Path.cwd() / f"{i:04d}.png")
        bpy.ops.render.render(write_still=True)


if __name__ == "__main__":
    main()
