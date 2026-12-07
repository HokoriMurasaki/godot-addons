@tool
extends RefCounted
## M1/M2/M3: turn CSG brushes in the edited scene into static colliders.
##
## M1 - CSGBox3D (OPERATION_UNION) -> axis-aligned BoxShape3D.
## M2 - upright CSGCylinder3D -> CylinderShape3D; cones/sideways are skipped.
## M3 - Shell + Hollow rooms -> six axis-aligned slabs, with door/window
##      subtraction boxes splitting the vertical walls into blocks.
##
## Contract (docs/REF_collider_baker.md):
##   - generated bodies live in RoomColliders under the edited scene root
##   - every generated body carries persistent `auto_collider` + `nav_geometry`
##   - reruns delete only `auto_collider` children, so manual colliders survive
##   - world bounds come from the 8 corners of size/2 * global_transform;
##     CSG AABB APIs return 0 and get_meshes() crashes the engine
##   - climbable faces, stairs and decorative CSG stay manual

const GROUP_AUTO: StringName = &"auto_collider"
const GROUP_NAV: StringName = &"nav_geometry"
const CONTAINER_NAME: StringName = &"RoomColliders"
const SHAPE_NAME: StringName = &"Col"

## M3: turn a hollow shell into slabs instead of skipping it entirely.
const BAKE_SHELL_WALLS: bool = true
const SHELL_FILL_RATIO: float = 0.70
const AABB_TOLERANCE: float = 0.05
const MIN_SIZE: float = 0.001
const MIN_PIECE_SIZE: float = 0.02
const UPRIGHT_DOT_MIN: float = 0.99985 # cos(1 deg)
const MAX_AXIS_SCALE_DRIFT: float = 0.01

## Exclusion switches: brushes matching a name pattern (wildcards `*`/`?`,
## case-insensitive) or carrying one of these groups are never baked.
## Their colliders stay manual, so reruns will not recreate unwanted duplicates.
const DEFAULT_EXCLUDE_PATTERNS: PackedStringArray = [
	"Block_climb",
	"second floor",
	"BossRoom1_地下/Shell", # manual walls/floor/ceiling are kept in this scene
]
const DEFAULT_EXCLUDE_GROUPS: PackedStringArray = ["climbable"]


## Bake colliders for `root`'s subtree. Returns a statistics dictionary.
## `settings` may contain `exclude_patterns` and `exclude_groups` arrays;
## omitted keys fall back to the defaults above.
static func generate(root: Node, scene_root: Node, settings: Dictionary = {}) -> Dictionary:
	var exclude_patterns: PackedStringArray = settings.get("exclude_patterns", DEFAULT_EXCLUDE_PATTERNS)
	var exclude_groups: PackedStringArray = settings.get("exclude_groups", DEFAULT_EXCLUDE_GROUPS)
	var stats: Dictionary = {
		"generated": 0,
		"generated_boxes": 0,
		"generated_cylinders": 0,
		"wall_pieces": 0,
		"wall_shells": 0,
		"removed": 0,
		"scanned_brushes": 0,
		"skipped_subtract": 0,
		"skipped_shell": 0,
		"skipped_shape": 0,
		"skipped_operation": 0,
		"skipped_cylinder": 0,
		"skipped_excluded": 0,
		"disabled_csg": 0,
		"names": [],
		"warnings": [],
	}
	if root == null or scene_root == null:
		stats["warnings"].append("根节点或场景根为空")
		return stats

	var container: Node3D = ensure_container(scene_root)
	stats["removed"] = _clear_container(container)

	var union_boxes: Array[Dictionary] = []
	var union_cylinders: Array[Dictionary] = []
	var subtract_boxes: Array[Dictionary] = []
	var csg_nodes: Array[CSGShape3D] = []
	var scene_key: String = _scene_key(scene_root)
	_collect(root, union_boxes, union_cylinders, subtract_boxes, csg_nodes, stats, scene_key, exclude_patterns, exclude_groups)
	stats["scanned_brushes"] = union_boxes.size() + union_cylinders.size() + stats["skipped_subtract"]

	var used_names: Dictionary = {}
	for child: Node in container.get_children():
		used_names[child.name] = true

	for item: Dictionary in union_boxes:
		var box: AABB = item["aabb"]
		var hollow: AABB = _shell_hollow_box(box, subtract_boxes)
		if hollow.size != Vector3.ZERO:
			if BAKE_SHELL_WALLS:
				_bake_shell(item, box, hollow, subtract_boxes, container, scene_root, used_names, stats)
			else:
				stats["skipped_shell"] += 1
				stats["warnings"].append("跳过外壳 %s（内部有大型减材，墙体碰撞需手写）" % item["name"])
			continue
		var shape: BoxShape3D = BoxShape3D.new()
		shape.size = box.size.max(Vector3.ONE * MIN_SIZE)
		var center: Vector3 = container.global_transform.affine_inverse() * box.get_center()
		_spawn(String(item["name"]), shape, center, container, scene_root, used_names, stats)
		stats["generated_boxes"] += 1

	for item: Dictionary in union_cylinders:
		var cyl: Dictionary = _cylinder_shape(item, container, stats)
		if cyl.is_empty():
			continue
		_spawn(String(item["name"]), cyl["shape"], cyl["center_local"], container, scene_root, used_names, stats)
		stats["generated_cylinders"] += 1

	# Native CSG collision must be off, otherwise two collision sets overlap.
	for csg: CSGShape3D in csg_nodes:
		if csg.use_collision:
			csg.use_collision = false
			stats["disabled_csg"] += 1

	return stats


## Delete only nodes we generated. Manual colliders are never touched.
static func clear_auto(scene_root: Node) -> int:
	var container: Node3D = scene_root.get_node_or_null(String(CONTAINER_NAME)) as Node3D
	if container == null:
		return 0
	return _clear_container(container)


static func _clear_container(container: Node3D) -> int:
	var removed: int = 0
	for child: Node in container.get_children():
		if child.is_in_group(GROUP_AUTO):
			container.remove_child(child)
			child.queue_free()
			removed += 1
	return removed


static func ensure_container(scene_root: Node) -> Node3D:
	var existing: Node = scene_root.get_node_or_null(String(CONTAINER_NAME))
	if existing is Node3D:
		if not existing.is_in_group(GROUP_NAV):
			existing.add_to_group(GROUP_NAV, true)
		return existing as Node3D
	var container: Node3D = Node3D.new()
	container.name = String(CONTAINER_NAME)
	container.add_to_group(GROUP_NAV, true)
	scene_root.add_child(container)
	container.owner = scene_root
	return container


## World AABB from the 8 local corners — never trust CSG AABB APIs.
static func world_aabb(node: CSGBox3D) -> AABB:
	var half: Vector3 = node.size * 0.5
	var local: AABB = AABB(-half, node.size)
	var xform: Transform3D = node.global_transform
	var out: AABB = AABB(xform * local.position, Vector3.ZERO)
	for i: int in 8:
		out = out.expand(xform * local.get_endpoint(i))
	return out


static func _collect(
	node: Node,
	union_boxes: Array[Dictionary],
	union_cylinders: Array[Dictionary],
	subtract_boxes: Array[Dictionary],
	csg_nodes: Array[CSGShape3D],
	stats: Dictionary,
	scene_key: String,
	exclude_patterns: PackedStringArray,
	exclude_groups: PackedStringArray
) -> void:
	if node is CSGShape3D:
		var shape: CSGShape3D = node as CSGShape3D
		if _is_excluded(shape, scene_key, exclude_patterns, exclude_groups):
			stats["skipped_excluded"] += 1
		else:
			csg_nodes.append(shape)
			var op: int = shape.operation
			if shape is CSGBox3D:
				var box_node: CSGBox3D = shape as CSGBox3D
				if op == CSGShape3D.OPERATION_SUBTRACTION:
					subtract_boxes.append({"node": box_node, "name": box_node.name, "aabb": world_aabb(box_node)})
					stats["skipped_subtract"] += 1
				elif op == CSGShape3D.OPERATION_UNION:
					union_boxes.append({"node": box_node, "name": box_node.name, "aabb": world_aabb(box_node)})
				else:
					stats["skipped_operation"] += 1
			elif shape is CSGCylinder3D:
				var cyl_node: CSGCylinder3D = shape as CSGCylinder3D
				if op == CSGShape3D.OPERATION_SUBTRACTION:
					stats["skipped_subtract"] += 1
				elif op == CSGShape3D.OPERATION_UNION:
					union_cylinders.append({"node": cyl_node, "name": cyl_node.name})
				else:
					stats["skipped_operation"] += 1
			elif op == CSGShape3D.OPERATION_UNION:
				stats["skipped_shape"] += 1
	for child: Node in node.get_children():
		_collect(child, union_boxes, union_cylinders, subtract_boxes, csg_nodes, stats, scene_key, exclude_patterns, exclude_groups)


## Public helpers for the editor dialog: scene key and exclusion test.
static func scene_key(scene_root: Node) -> String:
	return _scene_key(scene_root)


static func is_excluded(
	node: Node,
	scene_root: Node,
	exclude_patterns: PackedStringArray,
	exclude_groups: PackedStringArray
) -> bool:
	return _is_excluded(node, _scene_key(scene_root), exclude_patterns, exclude_groups)


static func _scene_key(scene_root: Node) -> String:
	var path: String = scene_root.scene_file_path
	if path.is_empty():
		return String(scene_root.name)
	return path.get_file().get_basename()


static func _is_excluded(
	node: Node,
	scene_key: String,
	exclude_patterns: PackedStringArray,
	exclude_groups: PackedStringArray
) -> bool:
	var source: String = String(node.name).to_lower()
	for pattern: String in exclude_patterns:
		var p: String = pattern.to_lower()
		if p.contains("/"):
			var parts: PackedStringArray = p.split("/", false, 1)
			if parts.size() == 2 and scene_key.to_lower().match(parts[0]) and source.match(parts[1]):
				return true
		elif source.match(p):
			return true
	for group: String in exclude_groups:
		if node.is_in_group(group):
			return true
	return false


## Returns the hollow box of a shell, or an empty AABB when this is a plain box.
static func _shell_hollow_box(box: AABB, subtract_boxes: Array[Dictionary]) -> AABB:
	var vol: float = box.size.x * box.size.y * box.size.z
	if vol <= MIN_SIZE:
		return AABB()
	for item: Dictionary in subtract_boxes:
		var sub: AABB = item["aabb"]
		var sub_vol: float = sub.size.x * sub.size.y * sub.size.z
		if sub_vol < vol * SHELL_FILL_RATIO:
			continue
		var lo: Vector3 = box.position
		var hi: Vector3 = box.position + box.size
		var slo: Vector3 = sub.position
		var shi: Vector3 = sub.position + sub.size
		if slo.x >= lo.x - AABB_TOLERANCE and slo.y >= lo.y - AABB_TOLERANCE and slo.z >= lo.z - AABB_TOLERANCE \
			and shi.x <= hi.x + AABB_TOLERANCE and shi.y <= hi.y + AABB_TOLERANCE and shi.z <= hi.z + AABB_TOLERANCE:
			return sub
	return AABB()


static func _cylinder_shape(item: Dictionary, container: Node3D, stats: Dictionary) -> Dictionary:
	var node: CSGCylinder3D = item["node"] as CSGCylinder3D
	var source_name: String = String(item["name"])
	if node.cone:
		stats["skipped_cylinder"] += 1
		stats["warnings"].append("跳过圆锥 %s（CylinderShape3D 不支持锥度，需手写）" % source_name)
		return {}
	var basis: Basis = node.global_transform.basis
	var axis: Vector3 = basis.y.normalized()
	if absf(axis.dot(Vector3.UP)) < UPRIGHT_DOT_MIN:
		stats["skipped_cylinder"] += 1
		stats["warnings"].append("跳过横放圆柱 %s（M2 只生成竖直圆柱）" % source_name)
		return {}
	var scale_x: float = basis.x.length()
	var scale_y: float = basis.y.length()
	var scale_z: float = basis.z.length()
	if absf(scale_x - scale_z) > MAX_AXIS_SCALE_DRIFT * maxf(scale_x, scale_z):
		stats["warnings"].append("%s 横截面缩放不均，按最大半径近似" % source_name)
	var radius: float = node.radius * maxf(scale_x, scale_z)
	var height: float = node.height * scale_y
	if radius < MIN_SIZE or height < MIN_SIZE:
		stats["skipped_cylinder"] += 1
		stats["warnings"].append("跳过退化圆柱 %s" % source_name)
		return {}
	var shape: CylinderShape3D = CylinderShape3D.new()
	shape.radius = radius
	shape.height = height
	var center: Vector3 = node.global_transform.origin
	return {
		"shape": shape,
		"center_local": container.global_transform.affine_inverse() * center,
	}


# --- M3: shell slabs and door/window splitting -----------------------------

static func _bake_shell(
	item: Dictionary,
	outer: AABB,
	inner: AABB,
	subtract_boxes: Array[Dictionary],
	container: Node3D,
	scene_root: Node,
	used_names: Dictionary,
	stats: Dictionary
) -> void:
	stats["wall_shells"] += 1
	var shell_name: String = String(item["name"])
	var o0: Vector3 = outer.position
	var o1: Vector3 = outer.position + outer.size
	var i0: Vector3 = (inner.position).max(o0)
	var i1: Vector3 = (inner.position + inner.size).min(o1)

	# Horizontal slabs are not cut by doors in the current scene conventions.
	_add_slab("Floor", AABB(Vector3(i0.x, o0.y, i0.z), Vector3(i1.x - i0.x, i0.y - o0.y, i1.z - i0.z)), shell_name, container, scene_root, used_names, stats)
	_add_slab("Ceiling", AABB(Vector3(i0.x, i1.y, i0.z), Vector3(i1.x - i0.x, o1.y - i1.y, i1.z - i0.z)), shell_name, container, scene_root, used_names, stats)

	# Vertical walls: u is the horizontal axis along the wall, v is world Y.
	var walls: Array[Dictionary] = [
		{"tag": "WallXMin", "axis": 0, "rect": _rect(o0.x, i0.x, i0.z, i1.z, i0.y, i1.y)},
		{"tag": "WallXMax", "axis": 0, "rect": _rect(i1.x, o1.x, i0.z, i1.z, i0.y, i1.y)},
		{"tag": "WallZMin", "axis": 2, "rect": _rect(o0.z, i0.z, i0.x, i1.x, i0.y, i1.y)},
		{"tag": "WallZMax", "axis": 2, "rect": _rect(i1.z, o1.z, i0.x, i1.x, i0.y, i1.y)},
	]
	for wall: Dictionary in walls:
		var rect: Dictionary = wall["rect"]
		var axis: int = wall["axis"]
		var pieces: Array[Dictionary] = [rect]
		for cut_item: Dictionary in subtract_boxes:
			var cut: AABB = cut_item["aabb"]
			if _same_aabb(cut, inner):
				continue # the hollow itself, not a door/window
			var hole: Dictionary = _wall_hole(cut, rect, axis)
			if hole.is_empty():
				continue
			var next: Array[Dictionary] = []
			for piece: Dictionary in pieces:
				next.append_array(_subtract_rect(piece, hole))
			pieces = next
		for idx: int in pieces.size():
			var tag: String = "%s_%d" % [wall["tag"], idx + 1]
			_add_slab(tag, _rect_aabb(pieces[idx], axis), shell_name, container, scene_root, used_names, stats)


static func _rect(n0: float, n1: float, u0: float, u1: float, v0: float, v1: float) -> Dictionary:
	return {"n0": n0, "n1": n1, "u0": u0, "u1": u1, "v0": v0, "v1": v1}


static func _same_aabb(a: AABB, b: AABB) -> bool:
	var dp: Vector3 = (a.position - b.position).abs()
	var ds: Vector3 = (a.size - b.size).abs()
	return maxf(dp.x, maxf(dp.y, dp.z)) < AABB_TOLERANCE \
		and maxf(ds.x, maxf(ds.y, ds.z)) < AABB_TOLERANCE


static func _wall_hole(cut: AABB, wall: Dictionary, axis: int) -> Dictionary:
	var n0: float = wall["n0"]
	var n1: float = wall["n1"]
	var cut_lo: float = cut.position[axis]
	var cut_hi: float = cut.position[axis] + cut.size[axis]
	if cut_hi <= n0 + AABB_TOLERANCE or cut_lo >= n1 - AABB_TOLERANCE:
		return {}
	var u_axis: int = 2 if axis == 0 else 0
	var u0: float = maxf(cut.position[u_axis], wall["u0"])
	var u1: float = minf(cut.position[u_axis] + cut.size[u_axis], wall["u1"])
	var v0: float = maxf(cut.position.y, wall["v0"])
	var v1: float = minf(cut.position.y + cut.size.y, wall["v1"])
	if u1 - u0 < MIN_PIECE_SIZE or v1 - v0 < MIN_PIECE_SIZE:
		return {}
	return {"n0": n0, "n1": n1, "u0": u0, "u1": u1, "v0": v0, "v1": v1}


static func _subtract_rect(rect: Dictionary, hole: Dictionary) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	if hole["u1"] <= rect["u0"] + MIN_PIECE_SIZE or hole["u0"] >= rect["u1"] - MIN_PIECE_SIZE \
		or hole["v1"] <= rect["v0"] + MIN_PIECE_SIZE or hole["v0"] >= rect["v1"] - MIN_PIECE_SIZE:
		out.append(rect)
		return out
	if rect["u0"] < hole["u0"] - MIN_PIECE_SIZE:
		out.append(_rect(rect["n0"], rect["n1"], rect["u0"], hole["u0"], rect["v0"], rect["v1"]))
	if hole["u1"] < rect["u1"] - MIN_PIECE_SIZE:
		out.append(_rect(rect["n0"], rect["n1"], hole["u1"], rect["u1"], rect["v0"], rect["v1"]))
	if rect["v0"] < hole["v0"] - MIN_PIECE_SIZE:
		out.append(_rect(rect["n0"], rect["n1"], hole["u0"], hole["u1"], rect["v0"], hole["v0"]))
	if hole["v1"] < rect["v1"] - MIN_PIECE_SIZE:
		out.append(_rect(rect["n0"], rect["n1"], hole["u0"], hole["u1"], hole["v1"], rect["v1"]))
	return out


static func _rect_aabb(rect: Dictionary, axis: int) -> AABB:
	if axis == 0:
		return AABB(
			Vector3(rect["n0"], rect["v0"], rect["u0"]),
			Vector3(rect["n1"] - rect["n0"], rect["v1"] - rect["v0"], rect["u1"] - rect["u0"])
		)
	return AABB(
		Vector3(rect["u0"], rect["v0"], rect["n0"]),
		Vector3(rect["u1"] - rect["u0"], rect["v1"] - rect["v0"], rect["n1"] - rect["n0"])
	)


static func _add_slab(
	tag: String,
	box: AABB,
	shell_name: String,
	container: Node3D,
	scene_root: Node,
	used_names: Dictionary,
	stats: Dictionary
) -> void:
	if box.size.x < MIN_PIECE_SIZE or box.size.y < MIN_PIECE_SIZE or box.size.z < MIN_PIECE_SIZE:
		if tag == "Ceiling":
			stats["warnings"].append("外壳 %s 的 CSG 未封闭天花板，天花板碰撞需手写" % shell_name)
		return
	var shape: BoxShape3D = BoxShape3D.new()
	shape.size = box.size
	var center: Vector3 = container.global_transform.affine_inverse() * box.get_center()
	_spawn("%s_%s" % [shell_name, tag], shape, center, container, scene_root, used_names, stats)
	stats["wall_pieces"] += 1


# --- shared body creation ---------------------------------------------------

static func _spawn(
	source_name: String,
	shape: Shape3D,
	center_local: Vector3,
	container: Node3D,
	scene_root: Node,
	used_names: Dictionary,
	stats: Dictionary
) -> StaticBody3D:
	var body: StaticBody3D = _make_body(source_name, shape, center_local, used_names)
	_commit_body(body, container, scene_root)
	stats["generated"] += 1
	stats["names"].append(body.name)
	if source_name.to_lower().contains("climb"):
		stats["warnings"].append("%s 需要手动补 climbable 组（插件不推断可攀爬面）" % body.name)
	return body


static func _make_body(
	source_name: String,
	shape: Shape3D,
	center_local: Vector3,
	used_names: Dictionary
) -> StaticBody3D:
	var body: StaticBody3D = StaticBody3D.new()
	body.name = _unique_name(source_name, used_names)
	body.add_to_group(GROUP_AUTO, true)
	body.add_to_group(GROUP_NAV, true)
	body.transform = Transform3D(Basis.IDENTITY, center_local)
	var col: CollisionShape3D = CollisionShape3D.new()
	col.name = String(SHAPE_NAME)
	col.shape = shape
	body.add_child(col)
	return body


static func _commit_body(body: StaticBody3D, container: Node3D, scene_root: Node) -> void:
	container.add_child(body)
	body.owner = scene_root
	var col: CollisionShape3D = body.get_node_or_null(String(SHAPE_NAME)) as CollisionShape3D
	if col != null:
		col.owner = scene_root


static func _unique_name(source: String, used_names: Dictionary) -> String:
	var base: String = "C_" + source
	var candidate: String = base
	var i: int = 2
	while used_names.has(candidate):
		candidate = base + "_" + str(i)
		i += 1
	used_names[candidate] = true
	return candidate
