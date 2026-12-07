@tool
extends EditorPlugin
## Project > Tools > 碰撞生成… — current-scene collider / exclusion manager.

const Core = preload("res://addons/collider_baker/scripts/collider_baker_core.gd")

const MENU: String = "碰撞生成…"
const CONFIG_PATH: String = "res://addons/collider_baker/exclusions.cfg"
## Godot internal groups (e.g. _vp_unhandled_input…) and generated-collider groups
## are noise in the exclusion-group dropdown, not real brush categories.
const INTERNAL_GROUP_PREFIX: String = "_"
const GENERATED_GROUPS: PackedStringArray = ["auto_collider", "nav_geometry"]

var _dialog: AcceptDialog = null
var _scene_root: Node = null
var _suppress_scene_signal: bool = false

var _scene_select: OptionButton = null
var _scene_path_input: LineEdit = null
var _scene_label: Label = null
var _output: Label = null

var _node_filter: LineEdit = null
var _node_select: OptionButton = null
var _member_filter: LineEdit = null
var _member_node_select: OptionButton = null
var _added_list: ItemList = null

var _group_filter: LineEdit = null
var _group_candidate_select: OptionButton = null
var _group_select: OptionButton = null
var _group_list: ItemList = null
var _member_tree: Tree = null

var _patterns: PackedStringArray = PackedStringArray()
var _groups: PackedStringArray = PackedStringArray()


func _enter_tree() -> void:
	add_tool_menu_item(MENU, _open_dialog)


func _exit_tree() -> void:
	remove_tool_menu_item(MENU)
	if _dialog != null:
		_dialog.queue_free()
		_dialog = null


# --- dialog shell -----------------------------------------------------------

func _open_dialog() -> void:
	_load_config()
	if _dialog == null:
		_dialog = _build_dialog()
		EditorInterface.get_base_control().add_child(_dialog)
	_output.text = "设置保存到 exclusions.cfg；节点加组会写进场景，请自行保存。"
	_refresh_all()
	_dialog.popup_centered()
	call_deferred("_place_dialog")


func _place_dialog() -> void:
	if _dialog == null or not _dialog.visible:
		return
	_dialog.size = Vector2i(1200, 800)
	_dialog.move_to_center()


func _build_dialog() -> AcceptDialog:
	var win: AcceptDialog = AcceptDialog.new()
	win.title = "碰撞生成 / 清除"
	# Fixed first-open size. Content min-heights are kept low enough that Godot
	# will not grow the window past this (which is what pushed it off-screen).
	win.size = Vector2i(1200, 800)
	win.min_size = Vector2i(640, 420)
	win.unresizable = false
	win.get_ok_button().hide()

	var margin: MarginContainer = MarginContainer.new()
	margin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	margin.size_flags_vertical = Control.SIZE_EXPAND_FILL
	margin.add_theme_constant_override("margin_left", 18)
	margin.add_theme_constant_override("margin_top", 16)
	margin.add_theme_constant_override("margin_right", 18)
	margin.add_theme_constant_override("margin_bottom", 16)
	win.add_child(margin)

	var scroll: ScrollContainer = ScrollContainer.new()
	scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	margin.add_child(scroll)

	var root: VBoxContainer = VBoxContainer.new()
	root.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	root.add_theme_constant_override("separation", 10)
	scroll.add_child(root)

	_scene_label = Label.new()
	root.add_child(_scene_label)
	var scene_row: HBoxContainer = HBoxContainer.new()
	scene_row.add_theme_constant_override("separation", 8)
	_scene_select = OptionButton.new()
	_scene_select.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_scene_select.item_selected.connect(_on_scene_selected)
	_scene_path_input = LineEdit.new()
	_scene_path_input.placeholder_text = "res://scenes/rooms/xxx.tscn"
	_scene_path_input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var open_scene: Button = Button.new()
	open_scene.text = "打开路径"
	open_scene.pressed.connect(_on_open_scene_path)
	var refresh: Button = Button.new()
	refresh.text = "刷新"
	refresh.pressed.connect(_refresh_all)
	scene_row.add_child(_scene_select)
	scene_row.add_child(_scene_path_input)
	scene_row.add_child(open_scene)
	scene_row.add_child(refresh)
	root.add_child(scene_row)

	var columns: HBoxContainer = HBoxContainer.new()
	columns.size_flags_vertical = Control.SIZE_EXPAND_FILL
	columns.add_theme_constant_override("separation", 20)
	root.add_child(columns)

	# Left column: excluded node names.
	var left: VBoxContainer = VBoxContainer.new()
	left.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	left.add_theme_constant_override("separation", 8)
	columns.add_child(left)
	left.add_child(_heading("排除节点  ·  输入字符自动匹配场景节点，选不到则按名称/通配符添加"))
	_node_filter = LineEdit.new()
	_node_filter.placeholder_text = "输入字符过滤 CSG 节点，也可直接输入名称/通配符"
	_node_filter.text_changed.connect(_on_node_filter_changed)
	_node_filter.text_submitted.connect(func(_t: String) -> void: _on_add_exclusion())
	left.add_child(_node_filter)
	var node_row: HBoxContainer = HBoxContainer.new()
	node_row.add_theme_constant_override("separation", 8)
	_node_select = OptionButton.new()
	_node_select.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var add_node: Button = Button.new()
	add_node.text = "添加"
	add_node.pressed.connect(_on_add_exclusion)
	node_row.add_child(_node_select)
	node_row.add_child(add_node)
	left.add_child(node_row)
	left.add_child(_heading("已添加（仅当前场景）"))
	_added_list = ItemList.new()
	_added_list.select_mode = ItemList.SELECT_MULTI
	_added_list.custom_minimum_size = Vector2(0, 120)
	left.add_child(_added_list)
	left.add_child(_remove_row("删除选中的已添加项", _on_remove_added))

	# Right column: groups and their members.
	var right: VBoxContainer = VBoxContainer.new()
	right.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right.add_theme_constant_override("separation", 8)
	columns.add_child(right)
	right.add_child(_heading("排除组  ·  输入字符自动匹配当前场景内的组，选不到则按名称新建"))
	_group_filter = LineEdit.new()
	_group_filter.placeholder_text = "输入字符过滤场景内已有组，也可直接输入新组名"
	_group_filter.text_changed.connect(func(_t: String) -> void: _populate_group_candidates())
	_group_filter.text_submitted.connect(func(_t: String) -> void: _on_add_group())
	right.add_child(_group_filter)
	var candidate_row: HBoxContainer = HBoxContainer.new()
	candidate_row.add_theme_constant_override("separation", 8)
	_group_candidate_select = OptionButton.new()
	_group_candidate_select.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var add_group: Button = Button.new()
	add_group.text = "添加"
	add_group.pressed.connect(_on_add_group)
	candidate_row.add_child(_group_candidate_select)
	candidate_row.add_child(add_group)
	right.add_child(candidate_row)
	_group_list = ItemList.new()
	_group_list.select_mode = ItemList.SELECT_MULTI
	_group_list.custom_minimum_size = Vector2(0, 60)
	right.add_child(_group_list)
	right.add_child(_remove_row("删除选中的组", _on_remove_groups))
	right.add_child(_heading("把节点加入组  ·  输入字符自动匹配场景节点"))
	_member_filter = LineEdit.new()
	_member_filter.placeholder_text = "输入字符过滤场景节点"
	_member_filter.text_changed.connect(func(_t: String) -> void: _populate_member_options())
	right.add_child(_member_filter)
	var member_row: HBoxContainer = HBoxContainer.new()
	member_row.add_theme_constant_override("separation", 8)
	_member_node_select = OptionButton.new()
	_member_node_select.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_group_select = OptionButton.new()
	_group_select.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var add_member: Button = Button.new()
	add_member.text = "加入组"
	add_member.pressed.connect(_on_add_node_to_group)
	member_row.add_child(_member_node_select)
	member_row.add_child(_group_select)
	member_row.add_child(add_member)
	right.add_child(member_row)
	right.add_child(_heading("组 → 成员（点组展开，选中成员可移除）"))
	_member_tree = Tree.new()
	_member_tree.custom_minimum_size = Vector2(0, 100)
	right.add_child(_member_tree)
	right.add_child(_remove_row("从组中移除选中成员", _on_remove_member))

	_output = Label.new()
	_output.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_output.custom_minimum_size = Vector2(0, 64)
	root.add_child(_output)

	var actions: HBoxContainer = HBoxContainer.new()
	actions.add_theme_constant_override("separation", 8)
	var generate: Button = Button.new()
	generate.text = "生成碰撞"
	generate.pressed.connect(_on_generate)
	var clear: Button = Button.new()
	clear.text = "清除自动碰撞"
	clear.pressed.connect(_on_clear)
	var close: Button = Button.new()
	close.text = "关闭"
	close.pressed.connect(func() -> void: win.hide())
	actions.add_child(generate)
	actions.add_child(clear)
	actions.add_child(close)
	root.add_child(actions)
	return win


func _heading(text: String) -> Label:
	var label: Label = Label.new()
	label.text = text
	return label


func _remove_row(text: String, cb: Callable) -> HBoxContainer:
	var row: HBoxContainer = HBoxContainer.new()
	var button: Button = Button.new()
	button.text = text
	button.pressed.connect(cb)
	row.add_child(button)
	return row


# --- config -----------------------------------------------------------------

func _load_config() -> void:
	_patterns = Core.DEFAULT_EXCLUDE_PATTERNS.duplicate()
	_groups = Core.DEFAULT_EXCLUDE_GROUPS.duplicate()
	var cfg: ConfigFile = ConfigFile.new()
	if cfg.load(CONFIG_PATH) == OK:
		_patterns = _string_array(cfg.get_value("exclusions", "patterns", _patterns), _patterns)
		_groups = _string_array(cfg.get_value("exclusions", "groups", _groups), _groups)


func _save_config() -> void:
	var cfg: ConfigFile = ConfigFile.new()
	cfg.set_value("exclusions", "patterns", _patterns)
	cfg.set_value("exclusions", "groups", _groups)
	cfg.save(CONFIG_PATH)


func _string_array(value: Variant, fallback: PackedStringArray) -> PackedStringArray:
	if value is PackedStringArray:
		return value as PackedStringArray
	if value is Array:
		var out: PackedStringArray = PackedStringArray()
		for v: Variant in value:
			out.append(String(v))
		return out
	return fallback.duplicate()


func _settings() -> Dictionary:
	return {"exclude_patterns": _patterns, "exclude_groups": _groups}


# --- scene refresh ----------------------------------------------------------

func _refresh_all() -> void:
	_scene_root = EditorInterface.get_edited_scene_root()
	if _scene_root == null:
		_scene_label.text = "当前没有正在编辑的场景。请先在编辑器中打开一个场景。"
	else:
		_scene_label.text = "当前场景：%s" % _scene_root.scene_file_path
	_populate_scene_options()
	_populate_node_options()
	_populate_member_options()
	_populate_group_candidates()
	_populate_group_options()
	_reload_lists()
	_refresh_added_list()
	_rebuild_member_tree()


func _populate_scene_options() -> void:
	_suppress_scene_signal = true
	_scene_select.clear()
	var paths: Array = EditorInterface.get_open_scenes()
	var current: String = "" if _scene_root == null else _scene_root.scene_file_path
	for path: String in paths:
		_scene_select.add_item(path.get_file())
		_scene_select.set_item_metadata(_scene_select.item_count - 1, path)
	if not current.is_empty() and not paths.has(current):
		_scene_select.add_item(current.get_file())
		_scene_select.set_item_metadata(_scene_select.item_count - 1, current)
	for i: int in _scene_select.item_count:
		if _scene_select.get_item_metadata(i) == current:
			_scene_select.select(i)
			break
	_suppress_scene_signal = false


func _on_scene_selected(_index: int) -> void:
	if _suppress_scene_signal:
		return
	var path: String = String(_scene_select.get_item_metadata(_index))
	if path.is_empty() or not ResourceLoader.exists(path):
		_output.text = "场景不存在：%s" % path
		return
	EditorInterface.open_scene_from_path(path)
	call_deferred("_refresh_all")


func _on_open_scene_path() -> void:
	var path: String = _scene_path_input.text.strip_edges()
	if path.is_empty() or not ResourceLoader.exists(path):
		_output.text = "场景路径无效：%s" % path
		return
	EditorInterface.open_scene_from_path(path)
	call_deferred("_refresh_all")


func _collect_nodes(root: Node, csg_only: bool) -> Array[Node3D]:
	var out: Array[Node3D] = []
	_collect_nodes_recursive(root, csg_only, out)
	return out


func _collect_nodes_recursive(node: Node, csg_only: bool, out: Array[Node3D]) -> void:
	if node is Node3D and (not csg_only or node is CSGShape3D):
		out.append(node as Node3D)
	for child: Node in node.get_children():
		_collect_nodes_recursive(child, csg_only, out)


func _populate_node_options() -> void:
	_node_select.clear()
	if _scene_root == null:
		return
	var filter: String = _node_filter.text.strip_edges().to_lower()
	for node: Node3D in _collect_nodes(_scene_root, true):
		if not filter.is_empty() and not String(node.name).to_lower().contains(filter):
			continue
		_node_select.add_item(node.name)
		_node_select.set_item_metadata(_node_select.item_count - 1, node.get_path())


func _populate_member_options() -> void:
	_member_node_select.clear()
	if _scene_root == null:
		return
	var filter: String = _member_filter.text.strip_edges().to_lower()
	for node: Node3D in _collect_nodes(_scene_root, false):
		if not filter.is_empty() and not String(node.name).to_lower().contains(filter):
			continue
		_member_node_select.add_item(node.name)
		_member_node_select.set_item_metadata(_member_node_select.item_count - 1, node.get_path())


func _on_node_filter_changed(_text: String) -> void:
	_populate_node_options()


func _populate_group_candidates() -> void:
	_group_candidate_select.clear()
	if _scene_root == null:
		return
	var filter: String = _group_filter.text.strip_edges().to_lower()
	var names: PackedStringArray = PackedStringArray()
	for node: Node3D in _collect_nodes(_scene_root, false):
		for group: Variant in node.get_groups():
			var name: String = String(group)
			if name.begins_with(INTERNAL_GROUP_PREFIX) or GENERATED_GROUPS.has(name):
				continue
			if not filter.is_empty() and not name.to_lower().contains(filter):
				continue
			if not names.has(name):
				names.append(name)
	names.sort()
	for name: String in names:
		_group_candidate_select.add_item(name)


func _populate_group_options() -> void:
	_group_select.clear()
	if _groups.is_empty():
		_group_select.add_item("无可用组")
		return
	for group: String in _groups:
		_group_select.add_item(group)


func _reload_lists() -> void:
	_group_list.clear()
	for g: String in _groups:
		_group_list.add_item(g)


func _refresh_added_list() -> void:
	_added_list.clear()
	if _scene_root == null:
		return
	for node: Node3D in _collect_nodes(_scene_root, true):
		if Core.is_excluded(node, _scene_root, _patterns, _groups):
			_added_list.add_item(node.name)
			_added_list.set_item_metadata(_added_list.item_count - 1, node.get_path())


func _rebuild_member_tree() -> void:
	_member_tree.clear()
	if _scene_root == null:
		return
	for group: String in _groups:
		var members: Array[Node3D] = []
		for node: Node3D in _collect_nodes(_scene_root, false):
			if node.is_in_group(group):
				members.append(node)
		var root_item: TreeItem = _member_tree.create_item()
		root_item.set_text(0, "%s (%d)" % [group, members.size()])
		for node: Node3D in members:
			var child: TreeItem = _member_tree.create_item(root_item)
			child.set_text(0, node.name)
			child.set_metadata(0, {"node": node.get_path(), "group": group})


# --- editing exclusions / groups -------------------------------------------

func _on_add_group() -> void:
	var typed: String = _group_filter.text.strip_edges()
	var value: String = typed
	var selected: int = _group_candidate_select.get_selected()
	if selected >= 0 and selected < _group_candidate_select.item_count:
		value = String(_group_candidate_select.get_item_text(selected))
	elif not typed.is_empty():
		for i: int in _group_candidate_select.item_count:
			if String(_group_candidate_select.get_item_text(i)).to_lower() == typed.to_lower():
				value = String(_group_candidate_select.get_item_text(i))
				break
	if value.is_empty():
		_output.text = "请输入组名，或先选择匹配的场景组。"
		return
	if not _groups.has(value):
		_groups.append(value)
	_group_filter.text = ""
	_save_config()
	_reload_lists()
	_populate_group_candidates()
	_populate_group_options()
	_refresh_added_list()
	_rebuild_member_tree()
	_output.text = "已添加排除组：%s" % value


func _on_add_exclusion() -> void:
	var typed: String = _node_filter.text.strip_edges()
	var value: String = typed
	var selected: int = _node_select.get_selected()
	if selected >= 0 and selected < _node_select.item_count:
		value = String(_node_select.get_item_text(selected))
	elif not typed.is_empty():
		for i: int in _node_select.item_count:
			if String(_node_select.get_item_text(i)).to_lower() == typed.to_lower():
				value = String(_node_select.get_item_text(i))
				break
	if value.is_empty():
		_output.text = "请输入名称，或先选择匹配的场景节点。"
		return
	if not _patterns.has(value):
		_patterns.append(value)
	_node_filter.text = ""
	_save_config()
	_reload_lists()
	_populate_node_options()
	_refresh_added_list()
	_output.text = "已添加排除：%s" % value


func _on_remove_added() -> void:
	if _scene_root == null:
		return
	var indices: Array = _added_list.get_selected_items()
	if indices.is_empty():
		_output.text = "请先选中要移除的已添加项。"
		return
	var scene_key: String = Core.scene_key(_scene_root)
	var changed: bool = false
	for i: int in indices:
		var node: Node = _scene_root.get_node_or_null(NodePath(_added_list.get_item_metadata(i)))
		if node == null:
			continue
		var source: String = String(node.name).to_lower()
		for p: String in _patterns.duplicate():
			var lower: String = p.to_lower()
			var matched: bool = false
			if lower.contains("/"):
				var parts: PackedStringArray = lower.split("/", false, 1)
				matched = parts.size() == 2 and scene_key.to_lower().match(parts[0]) and source.match(parts[1])
			else:
				matched = source.match(lower)
			if matched:
				_patterns.remove_at(_patterns.find(p))
				changed = true
		for g: String in _groups:
			if node.is_in_group(g):
				node.remove_from_group(g)
				changed = true
	if not changed:
		return
	EditorInterface.mark_scene_as_unsaved()
	_save_config()
	_reload_lists()
	_populate_group_candidates()
	_populate_group_options()
	_refresh_added_list()
	_rebuild_member_tree()
	_output.text = "已移除选中项的排除设置（组变更请保存场景）。"


func _on_remove_groups() -> void:
	var indices: Array = _group_list.get_selected_items()
	if indices.is_empty():
		return
	indices.sort()
	for i: int in range(indices.size() - 1, -1, -1):
		var group: String = _groups[indices[i]]
		_groups.remove_at(indices[i])
		if _scene_root != null:
			for node: Node3D in _collect_nodes(_scene_root, false):
				if node.is_in_group(group):
					node.remove_from_group(group)
	EditorInterface.mark_scene_as_unsaved()
	_save_config()
	_reload_lists()
	_populate_group_candidates()
	_populate_group_options()
	_refresh_added_list()
	_rebuild_member_tree()


func _on_add_node_to_group() -> void:
	if _groups.is_empty():
		_output.text = "无可用组，请先在右侧新建一个组。"
		return
	if _member_node_select.item_count == 0 or _member_node_select.get_selected() < 0:
		_output.text = "没有匹配的节点。"
		return
	if _group_select.get_selected() < 0:
		_output.text = "请先选择一个组。"
		return
	var path: NodePath = _member_node_select.get_item_metadata(_member_node_select.get_selected())
	var node: Node = _scene_root.get_node_or_null(path)
	if node == null:
		_output.text = "节点已不存在，请刷新。"
		return
	var group: String = String(_group_select.get_item_text(_group_select.get_selected()))
	if not _groups.has(group):
		_output.text = "组不存在，请刷新。"
		return
	if not node.is_in_group(group):
		node.add_to_group(group, true)
		EditorInterface.mark_scene_as_unsaved()
	_populate_group_candidates()
	_rebuild_member_tree()
	_refresh_added_list()
	_output.text = "已把 %s 加入组 %s" % [node.name, group]


func _on_remove_member() -> void:
	var selected: TreeItem = _member_tree.get_selected()
	if selected == null:
		return
	var meta: Variant = selected.get_metadata(0)
	if not (meta is Dictionary):
		return
	var info: Dictionary = meta as Dictionary
	var node: Node = _scene_root.get_node_or_null(NodePath(info["node"]))
	if node == null:
		return
	node.remove_from_group(String(info["group"]))
	EditorInterface.mark_scene_as_unsaved()
	_populate_group_candidates()
	_rebuild_member_tree()
	_refresh_added_list()
	_output.text = "已从组 %s 移除 %s" % [info["group"], node.name]


# --- actions ----------------------------------------------------------------

func _on_generate() -> void:
	if _scene_root == null:
		_output.text = "当前没有正在编辑的场景，生成取消。"
		return
	var stats: Dictionary = Core.generate(_scene_root, _scene_root, _settings())
	EditorInterface.mark_scene_as_unsaved()
	var summary: String = "[碰撞生成] %d 个刷子 → %d 块碰撞（盒 %d、圆柱 %d、外壳拆块 %d/%d；跳过减材 %d、圆柱 %d、排除 %d、其他形状 %d；清理旧碰撞 %d，关闭 CSG 自带碰撞 %d）" % [
		stats["scanned_brushes"], stats["generated"], stats["generated_boxes"], stats["generated_cylinders"],
		stats["wall_pieces"], stats["wall_shells"],
		stats["skipped_subtract"], stats["skipped_cylinder"], stats["skipped_excluded"], stats["skipped_shape"],
		stats["removed"], stats["disabled_csg"],
	]
	print(summary)
	var warnings: Array = stats["warnings"]
	for warning: String in warnings:
		push_warning("[碰撞生成] " + warning)
	_output.text = summary + ("\n警告：" + "；".join(warnings) if not warnings.is_empty() else "\n无警告。改完请保存场景。")


func _on_clear() -> void:
	if _scene_root == null:
		_output.text = "当前没有正在编辑的场景，清除取消。"
		return
	var removed: int = Core.clear_auto(_scene_root)
	if removed > 0:
		EditorInterface.mark_scene_as_unsaved()
	var message: String = "[碰撞生成] 已清除 %d 块自动碰撞（手写碰撞未动）" % removed
	print(message)
	_output.text = message
