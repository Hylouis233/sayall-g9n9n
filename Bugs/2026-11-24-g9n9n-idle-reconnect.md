# G9N9N 闲置后断连与自动重连失效

## 现场证据

1. **固件约 2 小时无实体按键即休眠断连**：对 build 32 与 build 33 跨 1 个月共 46 次实际断连日志的统计显示，45/46 次（97.8%）发生在**最近一次非语音实体 HID 按键（或建连）后 7,152–7,174 秒（约 119.2–119.6 分钟）**。macOS `bluetoothd` 均记录为 HCI `0x08`（`reason 708` / `result 307` / `Connection timed out`），且断连前 8 秒系统 `LL_PING` 仍在正常往返；多次断连前 10–19 分钟仍有活跃 ATVV 语音会话及 `MIC_EXTEND`（`0x0E`）GATT 写操作，说明 BLE 链路层保活与 ATVV 语音/延寿写包均不会重置该固件的 2 小时休眠计时器。
2. **build 33 自动重连未生效的直接根因**：复查 2026-12-07 `bluetoothd` 与 `runtime.log`，build 33 全部 12 次断连均记录了 `G9N9N LINK phase=waiting reason=known_device_connect`，从未出现 `system_auto_reconnect`。在 `bluetoothd` 时间线中：
   - 断连瞬间系统已为 SayAll 开启自动重连（`App disconnected ... reconnecting: Y`、`Auto Reconnecting device ...`）；
   - **46 毫秒后**，App 主动发送了 `CBMsgIdCancelPeripheralConnection`，直接取消了系统的自动重连（`reconnecting: N`）；
   - 1.57 秒后 App 才重新发起新的 `CBMsgIdConnectPeripheral`。
3. **代码根因**：`G9N9NBluetoothBridge` 同时实现了旧 3 参数 `centralManager(_:didDisconnectPeripheral:error:)` 与 macOS 14+ 5 参数 `centralManager(_:didDisconnectPeripheral:timestamp:isReconnecting:error:)`。CoreBluetooth 初始化 `CBCentralManager` 时同时置位两套委托标志（`_delegateFlags = 0x30`），断连时实际派发了旧 3 参数回调，导致 `isReconnecting` 恒为 `false`，触发 `clearConnection(keepingSystemReconnect: false)` 并调用 `cancelPeripheralConnection`。
4. **其他重连缺口**：
   - `didFailToConnect`（现场 `bluetoothd` 曾出现瞬态 `reason 762` / HCI `0x3E`）传入 `retryKnownDevice: false`，丢失已知外设直连并回落到对休眠 G9N9N 无效的 ATVV 服务扫描（休眠唤醒不广播 ATVV UUID）；
   - `initialization_timeout`、`service/characteristic` 发现错误、`subscription_failed` 与 `transport_error` 只清空连接，未主动触发已知外设重连，需等待最多 15 秒轮询；
   - `discover()` 在系统蓝牙开关或唤醒后只查 `retrieveConnectedPeripherals`，未用 `retrievePeripherals(withIdentifiers:)` 重新挂起已知外设直连。

## 修复

1. **按系统版本拆分 `CBCentralManagerDelegate` 适配器**：
   - macOS 14 及以上使用独立的 `G9N9NAutoReconnectCentralDelegate`，**仅实现** 5 参数 `centralManager(_:didDisconnectPeripheral:timestamp:isReconnecting:error:)`，不暴露旧 3 参数选择器，确保 CoreBluetooth 正确投递 `isReconnecting: true` 并保留 `CBConnectPeripheralOptionEnableAutoReconnect`（不调用 `cancelPeripheralConnection`）。
   - macOS 13 构建（Intel）保留 `G9N9NLegacyCentralDelegate`，维持旧 3 参数兼容。
2. **补全已知外设恢复路径**：
   - `didFailToConnect` 以及初始化超时、服务/特征发现、通知订阅、写特征失败均走统一的 1.5 秒恢复调度，对已验证的 `lastReadyPeripheral` 重新发起 `waitingForKnownDevice` 直连，未知外设仍回落普通发现流程。
   - `discover()` 在未找到已连接 ATVV 外设时，优先通过 `retrievePeripherals(withIdentifiers:)` 为已验证的 `lastReadyPeripheral` 挂起待连接请求，再回落扫描。
   - 蓝牙状态离开 `.poweredOn` 时取消待执行的 `reconnectWork`，重新 `.poweredOn` 时立即恢复；系统唤醒重建 manager 时保留 `lastReadyPeripheral`，用户主动点击「重新连接」仍清空并重新发现。设备标识仅保留在进程内，不落盘、不写日志。

## 验证

- **自动化**：运行 `SAYALL_PRIVATE_PLATFORM_MODE=public swift test --disable-keychain --jobs 4`，新增 `G9N9NReconnectTests` 验证 macOS 14+ 委托仅响应 5 参数断连选择器、macOS 13 回退委托仅响应 3 参数选择器、已知/未知外设恢复决策矩阵及弱引用无循环持有；并以 Swift 运行时独立核对拆分委托后 `CBCentralManager._delegateFlags` 从 `0x30` 收敛为 `0x20`（modern）与 `0x10`（legacy）。
- **边界**：单元测试不能替代真实 macOS 蓝牙栈的 2 小时自然闲置断连验收。重新打包安装后，需在真机确认闲置断连出现 `G9N9N LINK phase=waiting reason=system_auto_reconnect` 且无紧随其后的 `CBMsgIdCancelPeripheralConnection`，并核对按键唤醒与首次语音恢复。实机标准见 [G9N9N 验收手册](../Testing/G9N9NRemote.md#遥控器闲置后重连)。
