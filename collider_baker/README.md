# Collider Baker（碰撞烘焙器）

Godot 4.7.2 编辑器插件。把场景里的 CSG 刷子转换成静态碰撞体，让 CSG 几何成为唯一事实源，碰撞体成为可重复生成的派生产物。

设计背景与实测记录见 [`docs/REF_collider_baker.md`](../../docs/REF_collider_baker.md)。

## 它解决什么问题

- 房间几何（层高、门位、楼梯）改动后，手写碰撞体需要跟着改，容易漏、容易与场景保存冲突
- 本插件把这件事变成一次菜单点击：**重新生成**，手写碰撞体不动
- 生成结果是 `StaticBody3D` + `BoxShape3D` / `CylinderShape3D`，统一放进 `RoomColliders` 容器

## 安装

1. 插件目录已放在 `addons/collider_baker/`
2. 编辑器中打开 `项目 → 项目设置 → 插件`，启用 **Collider Baker**
3. 菜单出现 `项目 → 工具 → 碰撞生成…`

`project.godot` 中对应的启用项：

```
[editor_plugins]
enabled=PackedStringArray(..., "res://addons/collider_baker/plugin.cfg")
```

## 文件结构

| 文件 | 作用 |
|---|---|
| `plugin.cfg` | 插件注册信息 |
| `collider_baker.gd` | 编辑器入口：菜单、操作窗口、排除项与组的管理、配置读写 |
| `scripts/collider_baker_core.gd` | 核心算法：刷子遍历、世界 AABB、外壳拆解、碰撞体生成与清理 |
| `exclusions.cfg` | 排除名称与排除组的持久化配置（由窗口自动写入） |

## 使用方法

打开 `项目 → 工具 → 碰撞生成…`，窗口会自动读取当前编辑场景，不需要先在视口里选中节点。

### 顶部：场景

- 下拉列出已打开的场景，可切换；也可输入 `res://` 路径后点「打开路径」
- 切换场景时若有未保存改动，由 Godot 自己弹保存提示
- 「刷新」重新读取当前场景

### 左栏：排除节点

- 输入字符自动匹配场景中的 CSG 节点，下拉选中后点「添加」
- 没有匹配项时，输入内容会作为**名称 / 通配符**直接添加（支持 `*` `?`，也支持 `场景名/节点名`）
- 下方「已添加（仅当前场景）」只列出当前场景内实际被排除命中的节点，可多选并点「删除选中的已添加项」撤销

### 右栏：排除组

- 输入字符自动匹配**当前场景内节点已有的组**，下拉选中后点「添加」；无匹配时输入内容作为新组名创建
- Godot 内部组（`_` 开头，如 `_vp_unhandled_input…`）与生成组（`auto_collider`、`nav_geometry`）不会出现在候选里
- 组列表可多选删除；删除组时会把当前场景节点从该组移除
- 「把节点加入组」：上方搜索框过滤场景节点，选节点 + 选组后点「加入组」；没有组时提示「无可用组」
- 「组 → 成员」树：点组展开成员，选中成员后点「从组中移除选中成员」

### 底部：操作

- **生成碰撞**：对整场景生成；先清理旧的自动碰撞，再重建
- **清除自动碰撞**：只删 `auto_collider` 节点，手写碰撞体不动
- **关闭**
- 执行结果和警告同时显示在窗口内与编辑器控制台

窗口只把场景标记为未保存，**不主动写盘**；确认后自行 `Ctrl+S`。节点加组 / 移组属于场景数据，同样需要保存。

## 生成规则

| 源 | 结果 |
|---|---|
| `CSGBox3D`（`operation == 0`，普通并集） | 轴对齐 `BoxShape3D`，尺寸取世界 8 角点 AABB |
| 竖直 `CSGCylinder3D` | `CylinderShape3D`，半径 `radius × max(x/z 缩放)`，高 `height × y 缩放` |
| `Shell` + `Hollow` 空心外壳 | 拆成地面、天花板、四面墙；墙面按门/窗减材盒做 2D 矩形切割（多洞递归），小于 2 cm 的碎片丢弃 |

跳过并给出警告的情况：

- 减材刷子（`operation != 0`）—— 它们是挖洞语义，不是实体
- 横放圆柱（局部 +Y 与世界轴夹角 > 1°）、圆锥（`CylinderShape3D` 无法表达锥度）
- `CSGPolygon3D` 等异形刷子 —— 不生成近似碰撞，保留手写
- 外壳未封闭天花板时，天花板碰撞需手写
- 名字含 `climb` 的源会提示手动补 `climbable` 组（插件不推断可攀爬面）

世界范围通过**8 个角点 × global_transform**求 min/max；不调用 CSG 的 AABB API（返回 0），更不使用 `get_meshes()`（会崩引擎）。

## 排除规则

被排除的刷子不生成碰撞，也不会被关闭自带 `use_collision`；手写碰撞体永远不会被插件删除。

排除方式有两种，任一命中即跳过：

1. **名称模式**：支持 `*` `?` 通配符、大小写不敏感；`场景名/节点名` 形式可限定场景
2. **组**：需要给 **CSG 源节点本身**加组才生效（只给手写碰撞体加组无效）

配置保存在 `exclusions.cfg`：

```
[exclusions]
patterns=PackedStringArray("Block_climb", "second floor", "BossRoom1_地下/Shell")
groups=PackedStringArray("climbable")
```

默认值见 `scripts/collider_baker_core.gd` 顶部的 `DEFAULT_EXCLUDE_PATTERNS` / `DEFAULT_EXCLUDE_GROUPS`。

## 幂等性与持久化

- 每次生成会先清理 `RoomColliders` 下带 `auto_collider` 组的节点，再重建；数量不累积，也不产生 `_2` 后缀的重复体
- 生成体带两个**持久化**组标记：`auto_collider` 和 `nav_geometry`
  - Godot 4.7 的 `add_to_group()` 默认不写入场景文件，插件统一传 `persistent = true`
  - 否则保存重开后标记丢失，重跑会重复生成
- 源 CSG 的 `use_collision` 会被置为 `false`，避免两套碰撞叠加
- 命名冲突时自动加数字后缀（`C_<源名>_2` 等）

## 实测数据

在三个真实房间场景上验证（Godot 4.7.2 无头 + 编辑器实测）：

| 场景 | 生成块数 | 二次运行 |
|---|---:|---|
| `BossRoom1_地下` | 14 | 14 清 / 14 建 |
| `room1_实验室` | 33（含 4 圆柱） | 33 清 / 33 建 |
| `room2_数据中心` | 18 | 18 清 / 18 建 |

门洞与墙碰撞的最大重叠体积 < 1e-6（浮点噪声）；运行时地面与二层走道均可站立，导航面数分别为 74 / 63 / 29。

## 已知限制

- **手写与自动碰撞可能重叠**：M3 生成的墙块会覆盖旧的手写 `C_Wall*` / 地面碰撞。物理上无害，但导航面会重复统计；确认走位正常后手动删除旧手写体，插件不会替你删。
- **旋转盒按 AABB**：45° 旋转的长宽最大可放大约 √2 倍，可能堵住窄通道，需在斜墙场景实测。
- **只支持轴对齐外壳**：异形减材（`CSGPolygon3D`、斜坡、圆形）保持手写。
- **组排除需在源节点上**：CSG 源节点本身没有组时，组规则不生效，需要靠名称规则。
- **窗口不自动保存场景**，也不在编辑器内实时同步几何改动；改完几何后手动点一次生成。

## 外部 API

`scripts/collider_baker_core.gd` 可作为静态库直接调用：

```gdscript
const Baker = preload("res://addons/collider_baker/scripts/collider_baker_core.gd")

# settings 可省略；省略时用 DEFAULT_EXCLUDE_* 常量
var stats: Dictionary = Baker.generate(scene_root, scene_root, {
    "exclude_patterns": PackedStringArray(["Block_climb"]),
    "exclude_groups": PackedStringArray(["climbable"]),
})

var removed: int = Baker.clear_auto(scene_root)
```

`stats` 包含 `generated`、`generated_boxes`、`generated_cylinders`、`wall_pieces`、`wall_shells`、`removed`、`skipped_excluded`、`warnings` 等字段。
