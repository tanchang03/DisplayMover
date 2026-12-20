# DisplayMover

一个 macOS 菜单栏小工具：一键把当前窗口（或整块屏上的所有窗口）搬到另一块显示器；如果你的显示器切换输入源后 macOS 仍认为外接屏在线（HPD 没掉），它还能调用 [BetterDisplay](https://betterdisplay.pro/) 的命令行接口把外接屏“软断开 / 重连”，让窗口自动回到主屏。

纯 Swift / AppKit 实现，单文件源码，不依赖第三方库。

## 功能

- **把前台窗口搬到另一块屏**（快捷键 `⌥⌘M`）：按相对位置映射，窗口过大时缩到目标屏内
- **把鼠标下的窗口搬到另一块屏**：指针指哪搬哪
- **把某块屏上的所有窗口搬到另一块屏**：一键清空一块屏
- **断开外接屏 / 重新连接**（可选，需要 BetterDisplay）：调用 `betterdisplaycli set -name=… -connected=off/on`
- **断开所有非主屏**：`perform -disconnectAllButMain`
- 操作结果在菜单栏下方闪一条提示

## 系统要求

- macOS 13 或更新（在 macOS 27 上测试通过）
- Xcode 命令行工具（`swiftc`），仅编译时需要
- **辅助功能权限**：移动窗口必需
- [BetterDisplay](https://betterdisplay.pro/)：仅“断开/重连外接屏”需要（软断开是 Pro 功能，有 14 天试用）。没装时移动窗口功能不受影响

## 编译与安装

```bash
# 只编译打包到 ./build/DisplayMover.app
./build.sh

# 编译并安装到 /Applications
./build.sh --install
open /Applications/DisplayMover.app
```

也可以手动编译：

```bash
swiftc -O -o DisplayMover Sources/DisplayMover.swift
```

## 授权

首次运行会弹出辅助功能授权提示。到 **系统设置 → 隐私与安全性 → 辅助功能**，勾选 **DisplayMover** 即可。授权后菜单里的「⚠︎ 需要辅助功能权限」会自动消失。

## 使用

运行后菜单栏出现 `▢▢` 图标（`rectangle.on.rectangle`），点开即可使用。菜单内容：

| 菜单项 | 作用 |
|---|---|
| 把「前台应用」窗口搬到另一块屏 | 移动当前最前面的窗口，`⌥⌘M` |
| 把鼠标下的窗口搬到另一块屏 | 移动指针下的窗口 |
| 把「屏 A」上的所有窗口搬到「屏 B」 | 批量移动 |
| 断开外接屏「xxx」 / 重新连接「xxx」 | 需要 BetterDisplay |
| 断开所有非主屏 | 需要 BetterDisplay |
| 刷新 / 退出 | `⌘R` / `⌘Q` |

## 工作原理

- 用 `CGWindowListCopyWindowInfo` 读取窗口列表和位置，用 `NSScreen` / `CGDisplayBounds` 判断窗口属于哪块屏
- 用 Accessibility API（`AXUIElement`）设置窗口的 `AXSize` 和 `AXPosition` 完成移动
- 断开外接屏通过 `betterdisplaycli` 的 `connected` 参数实现（BetterDisplay 的软断开）

## 已知限制

- 全屏（Full Screen）窗口和最小化窗口无法通过辅助功能 API 移动，需先退出全屏 / 还原
- 单文件可执行没有 app bundle，无法弹系统通知，因此提示改为菜单栏下方的浮层；`build.sh` 会打成 `.app` 以支持稳定授权
- “断开外接屏”是否生效取决于显示器和连接方式；若显示器切源后仍保持 HPD，BetterDisplay 的软断开正好适用

## 许可证

[MIT](LICENSE)
