# MD3Kit 审计（2026-12-14）

范围：`Sources/AdbToolkit/MD3Kit.swift`、`Sources/AdbToolkit/Theme.swift`，以及
ContentView / AdbPanels / CastingView / CastPanels / AdbView / LocalFiles / AboutView /
MirrorQuality / MirrorView / QRCodePairingView / HomeModels 的调用方式。

方法：逐行读代码，用 grep 统计调用点与硬编码，对照 Material 3 规范
（颜色角色、state layer、elevation、shape/type scale、组件尺寸）逐项比对。
本机是 Linux，没有 iOS SDK，**本轮 Swift 改动未编译**；结尾列出需要在有 xtool 的机器上复核的 API。

## 方向

- 保留 Material 3 视觉语言，把 MD3Kit 按 M3 规范做对，不迁移到 iOS 原生控件外观。
- 不引入第三方 Material iOS 库：`material-components-ios` 是 UIKit/Objective-C，
  且没有活跃维护的 SwiftUI 版本；自绘组件 + 系统基础控件已经够用。
- P0 无障碍修复（Dynamic Type、按压/禁用态、scrim、VoiceOver）继续保留。
- 本轮只改 `MD3Kit.swift` / `Theme.swift` 内部，调用点不动。

## 结论

- MD3Kit 不是一套完整的组件库，是 21 个手写控件。颜色 token 原来只有
  primary / secondaryContainer / error 三组，surface 层级只有 4 档，状态只有整块
  opacity + 缩放，没有 elevation。
- 经过 P0 和本轮修改，MD3Kit 内部已经按 M3 规范补齐 color roles、state layer、
  elevation、shape、组件高度和内边距；默认字号下外观变化主要集中在
  tonal 按钮、chip、switch、slider、搜索栏和导航栏。
- 仍有一批"像不像 MD3"的问题不在组件内部，而在调用点：固定字号、硬编码圆角/颜色、
  toast、自绘顶栏、32pt 触控目标、switch/slider 缺少 label。它们需要改调用点，列在最后一节。

## 改动前的数字

| 指标 | 数量 | 证据 |
| --- | --- | --- |
| App target 代码量 | 14,312 行 | `wc -l Sources/AdbToolkit/*.swift` |
| MD3Kit 外引用 MD3 组件/MDType | 约 350 处，11 个文件 | grep |
| `accessibility*` 修饰符 | 22 处 | 全 App grep，主要集中在 4 个文件 |
| `dynamicTypeSize` / `@ScaledMetric` / `sizeCategory` | 0 | grep |
| `accessibilityReduceMotion` | 0 | 本轮前全 App grep |
| `.shadow(` | 0 | 本轮前全 App grep |
| `.buttonStyle(.plain)` | 37 处（MD3Kit 内 4 处） | grep |
| 手写 `UIImpactFeedbackGenerator` | 18 处，8 个文件 | grep |
| `withAnimation` / `.animation` 时长 | 0.12 / 0.15 / 0.18 / 0.2 / 0.22 / 0.25 / 1.1 秒 | grep |

组件调用次数（MD3Kit 外）：

| 组件 | 次数 | 备注 |
| --- | ---: | --- |
| MDDivider | 46 | 列表分隔 |
| MDSection | 31 | 分组容器 |
| MDDialogAction | 30 | 对话框/菜单动作数据 |
| MDIconAction | 18 | 顶栏图标动作 |
| MDTextAction | 17 | 顶栏文字动作 |
| MDButton | 11 | filled / tonal / destructive |
| MDIconButton | 9 | 播放控制、刷新 |
| MDIndeterminateBar | 7 | 加载 |
| MDSearchField | 5 | 包名/文件/日志/进程/文本搜索 |
| MDRow | 5 | 设置行 |
| MDPageHeader | 5 | 分页标题 |
| MDChip | 5 | 过滤 |
| MDFilledField | 4 | 表单 |
| MDSwitch | 3 | 常亮/自动重连 |
| MDSlider | 2 | 进度/音量 |
| MDTopBar | 1 | 首页 |
| MDTabRow | 1 | ADB 分页 |
| MDNavigationBar | 0 | 死代码 |

## 规范对照

### 1. 颜色角色

M3 的 surface 层级不靠阴影，靠 surface container 五档；次级颜色也必须带色调，
不能拿中性灰凑。本轮补齐的角色：

| 角色 | M3 值（亮/暗） | 本轮前 | 本轮后 |
| --- | --- | --- | --- |
| primary / onPrimary / primaryContainer / onPrimaryContainer | #0B57D0 / #A8C7FA 等 Google blue | 已有，基本正确 | 不变 |
| secondary / onSecondary | #00639B / #7FCFFF，on #FFFFFF / #003354 | 缺失 | 新增 |
| secondaryContainer / onSecondaryContainer | #C2E7FF / #004A77，on #001D35 / #C2E7FF | 有，但值是中性灰蓝 #DDE2EF / #161B26 | 改成 Google blue 的带色值 |
| tertiary / onTertiary | #146C2E / #6DD58C，on #FFFFFF / #00391B | 缺失 | 新增 |
| tertiaryContainer / onTertiaryContainer | #C4EED0 / #00522C，on #00210B / #C4EED0 | 缺失 | 新增 |
| surface / onSurface | #FEF7FF / #141218；#1D1B20 / #E6E1E5 | 已有 | 不变 |
| surfaceDim / surfaceBright | #DED8E1 / #141218；#FEF7FF / #3B383E | 缺失 | 新增 |
| surfaceContainerLowest | #FFFFFF / #0F0D13 | 缺失 | 新增 |
| surfaceContainerLow / Container / High | #F7F2FA、#F3EDF7、#ECE6F0 及暗色对应值 | 已有 | 不变 |
| surfaceContainerHighest | #E6E0E9 / #36343B | 缺失 | 新增；switch 关闭轨道、filled field、进度轨使用 |
| outline / outlineVariant | #79747E、#CAC4D0 及暗色对应值 | 只有 outline | 新增 variant；分隔线用 variant，chip 描边用 outline |
| error / onError / errorContainer / onErrorContainer | #B3261E 一组 | 已有 | 不变；destructive 按钮改用 errorContainer/onErrorContainer |
| inverseSurface / inverseOnSurface / inversePrimary | #313033、#F4EFF4、#A8C7FA 及暗色对应值 | 缺失 | 新增；snackbar 等反色场景备用 |
| surfaceTint / shadow | primary；#000000 | 缺失 | 新增 |
| scrim | 黑色 32% | 已有（P0 修正） | 不变 |

另外删掉了 `md3SurfaceLow`（和 `md3ContainerLow` 重复、无人引用）。
新增角色里，`surfaceContainerHighest`、`outlineVariant`、`secondaryContainer` 已接入组件；
`surfaceDim/Bright`、`containerLowest`、`secondary/tertiary`、inverse 组、`surfaceTint`
本轮只入 token，等调用点需要时再用。

`surfaceVariant` 是 M3 旧角色，新规范用 `surfaceContainerHighest` 承载同类用途，
本轮没有再加一个重复 token。

### 2. State layer

M3 的状态层是叠在容器上的 content color，透明度固定：

| 状态 | M3 透明度 | 本轮前 | 本轮后 |
| --- | --- | --- | --- |
| hover | 8% | 无 | token `MDState.hover`，未接线 |
| focus | 10% | 无 | token `MDState.focus`，未接线 |
| pressed | 10% | `PressScaleStyle` 整块 opacity 0.8 + scale 0.97 | `MDStateLayerStyle` 叠 10% |
| dragged | 16% | slider 只放大圆点 | slider 拖动时叠 40pt / 16% 状态层 |
| disabled 内容 | 38% | P0 已修 | `MDState.disabledContent` |
| disabled 容器 | 12% | P0 已修 | `MDState.disabledContainer` |

已接入状态层的组件：MDButton、MDIconAction、MDTextAction、MDSearchField 清除按钮、
MDChip、MDTabRow、MDSwitch、MDSlider、MDIconButton、对话框动作、底部菜单动作。
状态层颜色按 M3 取容器对应的 on 色：filled→onPrimary、tonal→onSecondaryContainer、
text→primary、destructive→onErrorContainer、菜单行→onSurface。

`PressScaleStyle` 保留给调用点和 MDNavigationBar，因为它的整块缩放不是 M3 状态层；
调用点里 33 处 `.buttonStyle(.plain)` 仍是下一阶段的事。

hover / focus 在触屏上不出现；iPad 指针和键盘用户仍看不到状态，列入下一阶段。

### 3. Elevation / shadow

M3 elevation 用 dp 和 tonal surface 一起表达，不是所有浮层都加阴影。

| Level | dp | M3 用途 | 本轮 |
| --- | ---: | --- | --- |
| 0 | 0 | 页面、卡片、导航栏 | 靠 surface container 色阶 |
| 1 | 1 | 模态底部 sheet | MDMenuCard 用 `MDElevation.level1` |
| 2 | 3 | 菜单、popup | 未使用（当前 md3Menu 是底部 sheet，不是 popup menu） |
| 3 | 6 | 对话框 | MDDialogCard 用 `MDElevation.level3` |
| 4 / 5 | 8 / 12 | FAB、导航抽屉 | 没有 FAB |

实现放在 `MDShadow` / `MDElevation`，`md3Elevation` 只给背景形状加阴影，避免文字也被投影。
深色模式下阴影仍然克制，层级主要靠 surface container 色阶。

### 4. Shape scale

M3 shape scale 是 4 / 8 / 12 / 16 / 28 / full：

| 档位 | 值 | 组件 |
| --- | ---: | --- |
| extraSmall | 4 | MDFilledField 顶部圆角 |
| small | 8 | MDChip |
| medium | 12 | MDSection 卡片 |
| large | 16 | 暂未使用 |
| extraLarge | 28 | MDDialogCard、MDMenuCard |
| full | — | MDButton、MDSearchField、MDSwitch、图标按钮（Capsule/Circle） |

组件内部不再散落 10/14/16/24。调用点仍有硬编码圆角，下一阶段统一到 `MDShape`。

### 5. Type scale

M3 的 type role 和本项目保留的 `MDType` 名字对不上，但为了不改调用点，本轮只改注释和
组件内的取用，没有重命名：

| M3 role | 字号 | MDType | 本轮用法 |
| --- | ---: | --- | --- |
| Display L/M/S | 57/45/36 | 未使用 | — |
| Headline L | 32 | 未使用 | — |
| Headline M | 28 | `display`（0 调用，名字偏大） | — |
| Headline S | 24 | 无 | 对话框标题暂时用 22 |
| Title L | 22 | `headline` | 顶栏、对话框标题 |
| Title M | 16 | `title` | 分页标题 |
| Body L | 16 | 无 | 列表行用 15 |
| Body M | 14 | `body`（15） | 正文、菜单行、搜索输入 |
| Label L | 14 | `bodyStrong`（15 medium） | 按钮、chip、tab |
| Label M | 12 | `label` | 导航栏、标签 |
| Label S | 11 | `labelSmall` | 分组标题、辅助说明 |
| — | 13 mono | `mono` | 日志、包名、IP |

因此组件默认字号和 M3 规范有 1–2pt 偏差，但都随 Dynamic Type 缩放。调用点仍有大量
`.font(.system(size:))`（P1-4），全 App 的 type scale 下一阶段再收。

### 6. 组件规格

| 组件 | M3 规范 | 本轮前 | 本轮后 | 剩余 |
| --- | --- | --- | --- | --- |
| Filled button | 40 高，左右 24，全圆角，label large，pressed 10% | 40 高，左右 16，20 圆角，缩放按压 | 40 高，左右 24，Capsule，状态层，禁用 38/12 | label 15 vs 14 |
| Tonal button | 同上，secondaryContainer / onSecondaryContainer | secondaryContainer 是中性色 | 改成带色 secondaryContainer，状态层 | 无 |
| Text button | 40 高，左右 12，primary | 40 高，左右 12，缩放按压 | 40 高，左右 12，状态层 | 无 |
| Outlined button | 40 高，左右 24，1dp outline 边框 | 未实现 | 未实现 | 有设计需求时再加 |
| FAB | 56×56，16 圆角，level 3，primaryContainer | 没有 FAB | 没有 FAB | 当前界面不需要 |
| Filter chip | 32 高，8 圆角，左右 16，18 图标，选中 secondaryContainer + 勾 | 32 高，左右 12，选中 primaryContainer，未选中灰底 | 32 高，左右 16，选中 secondaryContainer，未选中透明 + outline | 无 |
| Switch | 52×32，关闭 16 滑块 + outline，开启 24 滑块 + primary | 46×26，滑块 20，关闭轨道 outline 38% | 52×32，16/24 滑块，关闭 surfaceContainerHighest + outline，开启 primary | 没有 40pt pressed halo |
| Slider | 4 轨，20 手柄，未激活 secondaryContainer，激活 primary，40pt 状态层 | 4 轨，手柄 14/18，轨道 outline 24% | 4 轨，20 手柄，拖动 16% / 40pt 状态层，44 触控高度 | label 固定"进度" |
| Dialog | 28 圆角，surfaceContainerHigh，24 内边距，level 3，标题 24，动作 40/12 | 28 圆角，无阴影，动作 40/14 | 28 圆角 + level 3，动作 40/12 + 状态层 | 标题 22；无焦点陷阱/键盘避让/iPad 宽度 |
| Bottom sheet | 顶部 28 圆角，surfaceContainerLow，拖拽条，贴底，level 1 | 28 全圆角浮动卡片，无拖拽条 | 容器色 + level 1 | 仍是浮动卡片，不是贴底 sheet |
| Navigation bar | 80 高，64×32 indicator，secondaryContainer，图标 24，label 12，surfaceContainer | 56×28、primaryContainer、图标 19、label 11、带分隔线 | 按规范改 | 0 调用，仍是死代码 |
| Navigation rail | 80 宽，32 indicator，用于宽屏 | 未实现 | 未实现 | iPad 横屏布局缺口 |
| Search bar | 56 高，全圆角，surfaceContainerHigh，图标 24 | 48 高，24 圆角，图标 15 | 56 高，Capsule，图标 24 | 仍自绘，没有焦点/键盘/`.searchable` 集成 |
| Snackbar | inverseSurface / inverseOnSurface，4 圆角，48 高，可带 action | 两份各自维护的 toast | 未改 | 调用点需要统一 |
| Linear progress | 4 高，圆角，primary / surfaceContainerHighest | 轨道 outline 24% | 轨道 surfaceContainerHighest | 不确定态仍是单条；没有 determinate 圆形进度 |

## P0 · 本轮继续保留

| # | 位置 | 处理 |
| --- | --- | --- |
| P0-1 | `MDType` | 全部改用系统文字样式，Dynamic Type 生效；新增 `mono` |
| P0-2 | 文字容器 | 固定 `height` 改 `minHeight`，辅助字号不裁字 |
| P0-3 | 导航栏、搜索清除、TabRow、Switch | 补按压反馈（本轮其中三处升级为状态层） |
| P0-4 | `MDButton` | 读 `isEnabled`，按 M3 禁用态 38% / 12% |
| P0-5 | MD3Kit 内部 | 装饰图标隐藏、标题 heading、选中态播报、switch/slider value、modal 语义 |
| P0-6 | scrim | 统一 `md3Scrim`（黑 32%），去掉硬编码 45% |
| P0-7 | switch 关闭滑块 | 改用 outline，深色下不再像挖洞 |
| P0-8 | `PressScaleStyle` | 读 Reduce Motion，透明度 0.68 → 0.8 |

P0 的风险仍在：`body` 默认 15pt（+1），部分调用点已有 `.opacity(0.38)` 会和禁用态叠加；
本轮 tonal 按钮、chip、switch、搜索栏的观感变化更明显，需要在真机上复核。

## 本轮实际改动（仅 MD3Kit.swift / Theme.swift）

| 文件 | 改动 |
| --- | --- |
| `Theme.swift:7-36` | 新增 `MDShape`、`MDState`、`MDShadow`、`MDElevation` |
| `Theme.swift:62-98` | 补齐 secondary/tertiary、surfaceDim/Bright、surfaceContainerLowest/Highest、outlineVariant、inverse 组、surfaceTint、shadow；修正 secondaryContainer；删除重复的 `md3SurfaceLow` |
| `Theme.swift:101-106` | `md3Elevation` 只给背景形状加阴影 |
| `MD3Kit.swift:6-17` | MDType 注释标明对应的 M3 role |
| `MD3Kit.swift:87-94` | MDDivider 改用 outlineVariant |
| `MD3Kit.swift:97-168` | MDButton：左右 24/12、图标 18、Capsule、状态层、destructive 用 errorContainer |
| `MD3Kit.swift:205-236` | 保留 PressScaleStyle；新增 `MDStateLayerStyle`（pressed 10%，读 Reduce Motion） |
| `MD3Kit.swift:239-277` | MDNavigationBar：80 高、64×32 indicator、secondaryContainer、图标 24、label 12、surfaceContainer |
| `MD3Kit.swift:305-358` | MDIconAction / MDTextAction：图标 24、40 高、状态层 |
| `MD3Kit.swift:361-392` | MDSearchField：56 高、Capsule、图标 24、状态层 |
| `MD3Kit.swift:395-429` | MDChip：左右 16、8 gap、18 勾、选中 secondaryContainer、未选中 outline |
| `MD3Kit.swift:432-473` | MDTabRow：48 高、3 指示线、左右 16、激活 primary、状态层、outlineVariant 分隔线 |
| `MD3Kit.swift:476-508` | MDSwitch：52×32、16/24 滑块、surfaceContainerHighest + outline、primary |
| `MD3Kit.swift:511-533` | MDIndeterminateBar：轨道改 surfaceContainerHighest |
| `MD3Kit.swift:536-602` | MDSlider：20 手柄、secondaryContainer 未激活轨、40pt / 16% 拖动状态层、44 高 |
| `MD3Kit.swift:605-650` | MDIconButton：图标 24、tonal 用 secondaryContainer、filled 用 primary/onPrimary |
| `MD3Kit.swift:655-700` | MDFilledField：surfaceContainerHighest、56 高、4 顶圆角、onSurfaceVariant 指示线 |
| `MD3Kit.swift:717-764` | MDDialogCard：level 3、动作 40/12 + 状态层 |
| `MD3Kit.swift:770-810` | MDMenuCard：行高 56、左右 16、状态层、level 1 |

没有改调用点。

## 下一阶段：需要动调用点的缺口

| # | 位置 | 缺口 | 建议 |
| --- | --- | --- | --- |
| P1-1 | `AdbPanels.swift:29,520,576`、`CastingView.swift:324,450` | switch 和 slider 的 label 固定为"开关"/"进度"，和左侧标题不关联；音量滑杆也读成"进度" | 给 `MDSwitch` / `MDSlider` 加 `label` 参数（默认值保持兼容），调用点传业务名称 |
| P1-2 | `ContentView.swift:515-540`、`CastingView.swift:49-71` | 两份 toast 各写一套，不是 M3 snackbar | 抽 `MDSnackbar`：inverseSurface 底、4 圆角、48 高、可选 action，贴底/贴导航栏 |
| P1-3 | `MD3Kit.swift:839-863` + 10 处 `md3Menu` | 底部菜单是浮动 28 全圆角卡片，不是贴底 modal sheet；没有拖拽条，安全区靠外层 | 保留 MD3 外观，改成顶部 28 圆角、贴底、拖拽条；用系统 `.sheet` + `presentationDetents` 承载可获得安全区/键盘，但视觉仍是 MD3 |
| P1-4 | 10 处 `md3Dialog` | 没有焦点陷阱、键盘避让、最大高度滚动；iPad 仍是手机居中卡片 | 保留 MD3 对话框卡片，补 `@FocusState`、键盘避让和最大高度；带输入框的对话框可改用 sheet 承载 |
| P1-5 | `ContentView.swift:52,136-164,428-511`、`AdbView.swift:1342-1402`、`AboutView.swift:114-126`、`QRCodePairingView.swift:63-78` | 自定义顶栏和 `safeAreaInset` 手拼标题，MD3 顶栏行为不统一 | 统一到 MD3 顶栏组件（标题、副标题、动作、滚动状态），不要换成 iOS 原生大标题 |
| P1-6 | 全 App 约 60 处 `.font(.system(size:))`；`ContentView.swift:635`；`LocalFiles.swift:98` 等 | 固定字号绕过 Dynamic Type；outline 被当正文色；选中行只有 5% primary | 换成 `MDType`；正文/日期用 onSurfaceVariant；选中行改 secondaryContainer 或 primaryContainer |
| P1-7 | 调用点 10/14/16/24 圆角、硬编码色值 | 组件 token 已经统一，调用点还在各写 | 换 `MDShape` 和 Theme token；只保留视频/二维码这类刻意硬编码 |
| P1-8 | `CastingView.swift:446,464`、`CastPanels.swift:73`、`AdbPanels.swift:618`、5 处 MDChip | 32pt 图标按钮和 32 高 chip 低于 iOS 44 / M3 48 触控目标 | 组件内加透明热区，或调用点改 44；视觉尺寸可以保持 32 |
| P1-9 | MDNavigationBar / iPad 宽屏 | 没有 navigation rail；底部导航 0 调用 | 真要做 iPad 分栏时补 rail，不要直接套 TabView 原生外观 |
| P1-10 | 全 App 0 处 focus/hover | iPad 指针/键盘看不到焦点 | 需要时在可交互组件上加 `onHover` 8% 和 focus 10% 状态层；系统 `focusEffect` 会带 iOS 外观，需评估 |
| P1-11 | 对话框/菜单/进度条 | 出现没有过渡；不确定进度条不读 Reduce Motion | 统一 motion token；dialog fade+scale、sheet 上滑；Reduce Motion 下改静态 |
| P1-12 | `MDButton` 视觉 40 高 | M3 按钮 40，但 iOS 触控建议 44 | 需要的话加透明 44 热区，不改变视觉高度 |
| P1-13 | 无 | 没有 outlined button、FAB、nav rail、snackbar、determinate 圆形进度 | 只在有实际界面需求时加，避免先写死代码 |

## 未验证项

本机没有 Swift 工具链/iOS SDK，以上 Swift 改动**没有编译**。需要在 macOS/xtool 上确认：

- 泛型 `ButtonStyle` `MDStateLayerStyle<S: Shape>` 与 `.overlay { shape.fill(...) }` 的类型推断；
- `@Environment(\.isEnabled)` 在 `ButtonStyle` 内能读到调用点外层 `.disabled(...)`；
- `@Environment(\.accessibilityReduceMotion)` 在 `ButtonStyle` 内正常；
- `Color.md3(...)` 新增的 static token 没有命名冲突；
- `MDFilledField` 里 `Spacer(minLength: 0)` + `frame(minHeight: 56)` 在动态字号下把指示线留在底部；
- switch 52×32 / 16-24 滑块、slider 20 手柄 + 40 状态层在深色、浅色、AX5 下没有裁切或错位；
- 按钮左右 padding 从 16 改 24 后，`AdbPanels` / `CastPanels` 的横向按钮行没有挤压或换行；
- `md3Elevation` 与 `RoundedRectangle`/`UnevenRoundedRectangle` 组合的阴影范围。
