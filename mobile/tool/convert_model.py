"""将官网 pollen-robotics.com/microduck 的 GLB + kinematics.json + classic 配色导出为 assets/robot.mesh（零位姿态）与 assets/robot_joints.json（关节表 + 展示姿态）。

运行：uv run --python 3.12 --with trimesh --with numpy --with networkx --with scipy --with fast-simplification python tool/convert_model.py
"""
import json
import math
import struct
from pathlib import Path

tool_dir = Path(__file__).resolve().parent
glb_bytes = (tool_dir / 'microduck.glb').read_bytes()
json_len = struct.unpack_from('<I', glb_bytes, 12)[0]
gltf = json.loads(glb_bytes[20 : 20 + json_len])
bin_base = 28 + json_len


def read_accessor(idx):
    acc = gltf['accessors'][idx]
    bv = gltf['bufferViews'][acc['bufferView']]
    comp_cnt = {'SCALAR': 1, 'VEC2': 2, 'VEC3': 3, 'VEC4': 4}[acc['type']]
    fmt = {5126: 'f', 5123: 'H', 5125: 'I'}[acc['componentType']]
    offset = bin_base + bv.get('byteOffset', 0) + acc.get('byteOffset', 0)
    return struct.unpack_from('<' + fmt * (acc['count'] * comp_cnt), glb_bytes, offset)


def simplify_mesh(verts, faces, target_faces):
    """二次误差（quadric）减面：保持曲面形状、零件轮廓和三角形绕序（法向朝外），
    渲染端才能放心做背面剔除。旧的顶点聚类减面会把曲面揉皱并在零件间留下裂缝，是“破面”的来源。"""
    import numpy as np
    import trimesh
    import fast_simplification

    mesh = trimesh.Trimesh(np.asarray(verts, dtype=np.float64), np.asarray(faces), process=True)
    if not mesh.is_winding_consistent:
        trimesh.repair.fix_winding(mesh)
    if mesh.is_watertight and mesh.volume < 0:
        mesh.invert()
    v, f = mesh.vertices, mesh.faces
    if len(f) > target_faces:
        v, f = fast_simplification.simplify(
            v.astype(np.float32), f.astype(np.int32),
            target_reduction=1.0 - target_faces / len(f), agg=6,
        )
    # 平滑法线：折角小于 35° 的相邻面共享顶点法线（曲面平滑过渡），超过的保持硬边（方块棱角不被抹圆）。
    # 官网模型看起来光滑，主要靠的就是顶点法线插值光照，而不是面数。
    smooth = trimesh.graph.smooth_shade(
        trimesh.Trimesh(np.asarray(v), np.asarray(f), process=False),
        angle=np.radians(35),
    )
    return (
        [list(map(float, p)) for p in smooth.vertices],
        [int(i) for i in np.asarray(smooth.faces).reshape(-1)],
        [list(map(float, n)) for n in smooth.vertex_normals],
    )


def q_mul(a, b):
    w1, x1, y1, z1 = a
    w2, x2, y2, z2 = b
    return [
        w1 * w2 - x1 * x2 - y1 * y2 - z1 * z2,
        w1 * x2 + x1 * w2 + y1 * z2 - z1 * y2,
        w1 * y2 - x1 * z2 + y1 * w2 + z1 * x2,
        w1 * z2 + x1 * y2 - y1 * x2 + z1 * w2,
    ]


def q_axis_angle(axis, angle):
    ax, ay, az = axis
    norm = math.sqrt(ax * ax + ay * ay + az * az) or 1.0
    ax, ay, az = ax / norm, ay / norm, az / norm
    s = math.sin(angle / 2.0)
    return [math.cos(angle / 2.0), ax * s, ay * s, az * s]


def q_rot(q, p):
    w, x, y, z = q
    vx, vy, vz = p
    tx = 2.0 * (y * vz - z * vy)
    ty = 2.0 * (z * vx - x * vz)
    tz = 2.0 * (x * vy - y * vx)
    return [
        vx + w * tx + y * tz - z * ty,
        vy + w * ty + z * tx - x * tz,
        vz + w * tz + x * ty - y * tx,
    ]


def trans(p, t, q):
    r = q_rot(q, p)
    return [r[0] + t[0], r[1] + t[1], r[2] + t[2]]


# 官网 3D 查看器标准姿态 SITTING_POSE（模块 31225）
OFFICIAL_POSE = {
    'left_hip_yaw': 0.0,
    'left_hip_roll': 0.0,
    'left_hip_pitch': -0.5236,
    'left_knee': 1.0472,
    'left_ankle': 0.0,
    'neck_pitch': 1.02,
    'head_pitch': 0.9,
    'head_yaw': 0.0,
    'head_roll': 0.0,
    'right_hip_yaw': 0.0,
    'right_hip_roll': 0.0,
    'right_hip_pitch': 0.5236,
    'right_knee': -1.0472,
    'right_ankle': 0.0,
}

# 官网模块 66843 classic (Cream) 精确材质颜色表（Linear RGB 转换为 sRGB）
COLOR_CREAM = 0xF7E6CB      # headDome / bodyShell / sideShells / legShells
COLOR_FACE = 0x7E7A72       # facePlate (深暖灰面罩)
COLOR_TRIM_FEET = 0xF55814  # trim / beakLower / feet (活力橙红)
COLOR_BEAK_EYE = 0xF78D12   # beakUpper / tongue / eyeRing (亮橙色)
COLOR_SOLE = 0xF6C438       # soles (明黄色鞋底)
COLOR_MECH_GRAY = 0x7A7A82  # hips / mechGray (机械灰)
COLOR_MECH_DARK = 0x26262B  # mechDark (深炭黑电机/镜头座)
COLOR_LENS = 0x12141E       # lens (深黑高光镜头)

MESH_COLORS = {
    'top_head_shell.stl': COLOR_CREAM,
    'bottom_head_shell.stl': COLOR_TRIM_FEET,
    'face_part.stl': COLOR_FACE,
    'noenoeil.stl': COLOR_BEAK_EYE,
    'lens.stl': COLOR_LENS,
    'm12_lens_holder.stl': COLOR_MECH_DARK,
    'soft_mouth_top.stl': COLOR_BEAK_EYE,
    'jaw.stl': COLOR_TRIM_FEET,
    'jaw_soft.stl': COLOR_BEAK_EYE,
    'trunk_base.stl': COLOR_CREAM,
    'left_shell.stl': COLOR_CREAM,
    'right_shell.stl': COLOR_CREAM,
    'upper_leg_left.stl': COLOR_CREAM,
    'upper_leg_right.stl': COLOR_CREAM,
    'hip_l.stl': COLOR_MECH_GRAY,
    'foot_left.stl': COLOR_TRIM_FEET,
    'foot_right.stl': COLOR_TRIM_FEET,
    'ankle_left.stl': COLOR_TRIM_FEET,
    'ankle_right.stl': COLOR_TRIM_FEET,
    'sole_left.stl': COLOR_SOLE,
    'sole_right.stl': COLOR_SOLE,
    'xl330.stl': COLOR_MECH_DARK,
    'leg.stl': COLOR_MECH_GRAY,
    'seeed_bearing__configuration_default.stl': COLOR_MECH_DARK,
    'yaw2roll.stl': COLOR_MECH_DARK,
    'bearing_roll.stl': COLOR_MECH_DARK,
    'neck.stl': COLOR_MECH_GRAY,
    'np_f970.stl': COLOR_MECH_DARK,
    'pcb__raspberry_pi_zero_2_w.stl': COLOR_MECH_DARK,
    'elec_rpi_robot_hat_pcb.stl': COLOR_MECH_DARK,
    'banana_pcb_locker.stl': COLOR_MECH_DARK,
    'speaker.stl': COLOR_MECH_DARK,
    'upper_leg_rigidity_plate.stl': COLOR_MECH_GRAY,
    'yaw_roll_motion.stl': COLOR_MECH_GRAY,
    'neck_pitch.stl': COLOR_MECH_GRAY,
    'motor_support.stl': COLOR_MECH_GRAY,
    'power_support.stl': COLOR_MECH_GRAY,
    'seeed_bearing__configuration__22x16x4.stl': COLOR_MECH_GRAY,
}

# 外部核心视觉外壳保留高面数，完全包在内部不可见的电路板/内部轴承极简处理以防止画家算法穿模
HERO_SHELLS = {
    'top_head_shell.stl': 1200,
    'bottom_head_shell.stl': 1100,
    'face_part.stl': 900,
    'noenoeil.stl': 750,
    'lens.stl': 450,
    'm12_lens_holder.stl': 350,
    'soft_mouth_top.stl': 650,
    'jaw.stl': 650,
    'jaw_soft.stl': 400,
    'trunk_base.stl': 700,
    'left_shell.stl': 900,
    'right_shell.stl': 900,
    'upper_leg_left.stl': 700,
    'upper_leg_right.stl': 700,
    'foot_left.stl': 850,
    'foot_right.stl': 850,
    'sole_left.stl': 650,
    'sole_right.stl': 650,
    'ankle_left.stl': 450,
    'ankle_right.stl': 450,
    'hip_l.stl': 450,
    'leg.stl': 500,
}

# 面数预算倍率：外壳保留更多面，减面后的曲面才不会出现折痕
FACE_BUDGET = 3.0

SKIP_HIDDEN_INTERNAL = {
    'pcb__raspberry_pi_zero_2_w.stl',
    'elec_rpi_robot_hat_pcb.stl',
    'speaker.stl',
    'motor_support.stl',
    'banana_pcb_locker.stl',
    'seeed_bearing__configuration__22x16x4.stl',
    'seeed_bearing__configuration_default.stl',
}

meshes = {}
for node in gltf['nodes']:
    name = (node.get('extras') or {}).get('meshFile') or node.get('name')
    if name in SKIP_HIDDEN_INTERNAL:
        continue
    prim = gltf['meshes'][node['mesh']]['primitives'][0]
    v = read_accessor(prim['attributes']['POSITION'])
    idx = read_accessor(prim['indices'])
    verts = list(zip(v[::3], v[1::3], v[2::3]))
    faces = list(zip(idx[::3], idx[1::3], idx[2::3]))
    target_f = int(HERO_SHELLS.get(name, 160) * FACE_BUDGET)
    meshes[name] = simplify_mesh(verts, faces, target_f)

kin = json.loads((tool_dir / 'web_kinematics.json').read_text())
world = {}
triangles = []
seen = set()

# 网格按零位姿态（全部关节角 = 0）导出，姿态改由 App 运行时按关节表做正运动学。
# 每个三角形颜色字段的高 8 位记录所属部件：低 7 位 = 部件序号 + 1，最高位 = XL330 舵机外壳。
# 旧版读法 `0xff000000 | u32` 会忽略高 8 位，因此格式向后兼容。
MOUTH_MESHES = {'jaw.stl', 'jaw_soft.stl'}
body_index = {}
joint_table = []

for body in kin['bodies']:
    t = list(body['pos'])
    q = list(body['quat'])
    joint = body.get('joint')
    parent = body.get('parent')
    if parent and parent in world:
        pt, pq = world[parent]
        t = trans(t, pt, pq)
        q = q_mul(pq, q)
    world[body['name']] = (t, q)
    body_index[body['name']] = len(joint_table)
    hinge = joint if joint and joint.get('type') == 'hinge' else None
    joint_table.append({
        'body': body['name'],
        'joint': hinge['name'] if hinge else None,
        'parent': body_index.get(parent, -1),
        'pivot': trans(hinge.get('pos', [0.0, 0.0, 0.0]), t, q) if hinge else list(t),
        'axis': q_rot(q, hinge['axis']) if hinge else [0.0, 0.0, 1.0],
        'range': hinge.get('range') if hinge else None,
    })

# 嘴部没有独立刚体，单独作为挂在头部末端刚体上的伪部件，方便高亮 34 号舵机
mouth_parent = body_index['jaw_soft']
mouth_index = len(joint_table)
joint_table.append({
    'body': 'mouth', 'joint': 'mouth', 'parent': mouth_parent,
    'pivot': joint_table[mouth_parent]['pivot'], 'axis': [0.0, 1.0, 0.0], 'range': None,
})

placed = []  # (部件序号, 网格名, 世界坐标顶点, 索引)
for body in kin['bodies']:
    t, q = world[body['name']]
    for geom in body.get('geoms', []):
        if geom.get('type', 'mesh') != 'mesh' or not geom.get('mesh'):
            continue
        m_name = geom['mesh']
        dedup_key = f"{body['name']}|{m_name}|{geom.get('pos')}|{geom.get('quat')}"
        if dedup_key in seen or m_name not in meshes:
            continue
        seen.add(dedup_key)
        v, idx, nv = meshes[m_name]
        gp = geom.get('pos', [0.0, 0.0, 0.0])
        gq = geom.get('quat', [1.0, 0.0, 0.0, 0.0])
        pts = [trans(trans(p, gp, gq), t, q) for p in v]
        part = mouth_index if m_name in MOUTH_MESHES else body_index[body['name']]
        normals = [q_rot(q, q_rot(gq, nrm)) for nrm in nv]
        placed.append((part, m_name, pts, idx, trans(gp, t, q), normals))


def axis_distance(point, pivot, axis):
    d = [point[k] - pivot[k] for k in range(3)]
    n = math.sqrt(sum(a * a for a in axis)) or 1.0
    along = sum(d[k] * axis[k] for k in range(3)) / n
    return math.sqrt(max(0.0, sum(c * c for c in d) - along * along))


# 舵机输出轴与它驱动的关节转轴同轴：外壳原点（输出轴处）离关节转轴直线最近的就是它。
# 舵机装在父刚体或自身刚体上；按距离从近到远全局配对，互不抢占。
servo_of = {}  # placed 序号 -> 关节部件序号
servo_slots = [i for i, row in enumerate(placed) if row[1] == 'xl330.stl']
pairs = []
for j, row in enumerate(joint_table):
    if not row['joint'] or j == mouth_index:
        continue
    for i in servo_slots:
        if placed[i][0] in (row['parent'], j):
            pairs.append((axis_distance(placed[i][4], row['pivot'], row['axis']), j, i))
assigned = set()
for _, j, i in sorted(pairs):
    if j not in assigned and i not in servo_of:
        servo_of[i] = j
        assigned.add(j)
# 嘴部舵机：头部末端刚体上剩下的那颗
for i in servo_slots:
    if placed[i][0] == mouth_parent and i not in servo_of:
        servo_of[i] = mouth_index
        break

tri_normals = []
for i, (part, m_name, pts, idx, _, normals) in enumerate(placed):
    # 高 8 位：低 4 位 = 所属部件序号，高 4 位 = 该外壳驱动的关节部件序号（0 表示不是关节舵机）
    tag = (part & 0x0F) | ((servo_of.get(i, 0) & 0x0F) << 4)
    color = MESH_COLORS.get(m_name, COLOR_MECH_GRAY) | (tag << 24)
    for k in range(0, len(idx), 3):
        ps = [pts[idx[k + j]] for j in range(3)]
        triangles.append((color, [c for p in ps for c in p]))
        tri_normals.append([c for j in range(3) for c in normals[idx[k + j]]])
print('servo housings matched:', sorted(joint_table[j]['joint'] for j in servo_of.values()))

# 对齐地面并计算边界居中（与官网 groundFullBody 保持一致）
all_x = [c for _, ps in triangles for c in ps[0::3]]
all_y = [c for _, ps in triangles for c in ps[1::3]]
all_z = [c for _, ps in triangles for c in ps[2::3]]
cx = (min(all_x) + max(all_x)) * 0.5
cy = (min(all_y) + max(all_y)) * 0.5
min_z = min(all_z)
max_z = max(all_z)
height_z = max_z - min_z
cz_shift = 0.135 - (min_z + height_z * 0.5)

normalized_tris = []
for color, ps in triangles:
    nps = []
    for i in range(0, 9, 3):
        nps.extend([ps[i] - cx, ps[i + 1] - cy, ps[i + 2] + cz_shift])
    normalized_tris.append((color, nps))

# 顶点法线：每个三角形 3 个顶点 × xyz，int8 量化（×127），与 robot.mesh 三角形一一对应
normals_path = tool_dir.parent / 'assets/robot.normals'
with normals_path.open('wb') as f:
    for ns in tri_normals:
        f.write(struct.pack('<9b', *[max(-127, min(127, round(c * 127))) for c in ns]))

out_path = tool_dir.parent / 'assets/robot.mesh'
with out_path.open('wb') as f:
    f.write(struct.pack('<I', len(normalized_tris)))
    for color, ps in normalized_tris:
        f.write(struct.pack('<I9f', color, *ps))

# 关节表：支点与转轴都是零位姿态下的世界坐标，并与网格做同样的居中平移
for row in joint_table:
    px, py, pz = row['pivot']
    row['pivot'] = [round(px - cx, 6), round(py - cy, 6), round(pz + cz_shift, 6)]
    row['axis'] = [round(a, 6) for a in row['axis']]
joints_path = tool_dir.parent / 'assets/robot_joints.json'
joints_path.write_text(json.dumps({
    'bodies': joint_table,
    'display_pose': OFFICIAL_POSE,
}, ensure_ascii=False, indent=1))

print(
    f"Exported {len(normalized_tris)} triangles ({out_path.stat().st_size} bytes), "
    f"span X={max(all_x)-min(all_x):.3f} Y={max(all_y)-min(all_y):.3f} Z={height_z:.3f}"
)
