# G9N9N 唤醒及松键后空录

## 现场证据

统计 `runtime.log` 中 build 29–33 共 2,523 次有效 G9N9N 语音会话与 71 次空录（`samples=0`）：

1. **所有空录均无任何音频通知到达**：71/71 次空录（含全部 83 次历史 `hold_release` 空录）在收到 `AUDIO_START`（`opcode=4`，`04 03 02 xx`）后均未收到任何 `AB5E0003` 音频通知，约 **1.32 秒**后远端直接发送 `AUDIO_STOP`（`opcode=0`，`00 02`），部分场景在 1–18 毫秒后连续重复 1–7 轮。
2. **两类触发场景**：
   - **唤醒/重连后空录**：如 2026-12-07 `CAPS phase=ready` 后 0.5–1.0 秒出现 `opcode=0`，随后连续 4 轮 `opcode=4 → 1.32 秒（0 字节）→ opcode=0`，直到第 5 轮按下后 345 毫秒才开始真实音频流；历史日志在 2026-11-08（3 轮）、2026-11-18、2026-11-19、2026-11-23（7 轮）亦稳定复现。
   - **松键后抖动空录**：一段真实语音以 `opcode=0` 结束后 1–30 毫秒（仍处于 120 毫秒尾音窗口内），固件紧接着发出空 `opcode=4 → 1.32 秒（0 字节）→ opcode=0`。
3. **用户可见后果**：
   - 旧实现收到 `opcode=4` 立即触发 `onStart` 与宿主 `Fn DOWN`，导致唤醒时目标输入法浮窗连续弹出并产生 `PUBLIC_EVENT phase=failed reason=no_samples` 空录；
   - 松键后抖动空录还会被宿主 `chromecastVoiceStopping` 误判为 `rapid_repress`，取消前一段真实语音的排空并多按住 `Fn` 1.32 秒以上。
4. **有效语音首包基准**：2,420 次真实 G9N9N 会话中，`opcode=4` 到首个 128 字节音频通知耗时中位数为 `333 ms`（P95 `347 ms`，P99 `363 ms`）；且宿主 `BridgeAppModel` 已在 `beginChromecastVoice()` 内保留 `0.5 s` 预卷缓冲（`chromecastAudioPrerollDelay`），从首个音频到达起缓存再顺序投递给虚拟麦克风。

## 根因与修复

- **根因**：Jieli G9N9N 固件不发送 `0x08`（`SEARCH`），而是直接发送 `0x04`（`STREAM_START`）；在唤醒初始化或松键抖动时，固件会自行发出无音频的 `0x04 → 1.32s → 0x00` 空周期。`G9N9NVoiceSession` 在收到直接 `0x04` 时立即触发 `onStart`，未区分空控制周期与真实音频流。
- **修复**：
  1. 在 `G9N9NVoiceSession` 中为直接 `0x04`（非 `0x08` 触发）增加 `awaitingAudio` 待首包状态：收到直接 `0x04` 时准备新 generation 并记录 `G9N9N VOICE phase=awaiting_audio`，但不立即触发 `onStart`；`0x0A` 同步包在该状态下继续暂存并应用于首帧解码。
  2. 收到首个有效音频通知时立即转为 `active`、触发 `onStart` 并按原流程解码投递全部 PCM（若 `onStart` 内同步取消则立即停止，不漏发样本）；宿主 `0.5 s` 预卷与尾音自然排空保持不变，不丢首字、不丢尾字、正常不 flush。
  3. 若在收到任何音频前就收到 `0x00`（或被新的 `0x04` 覆盖、或 5 秒 `audio_timeout`/断连取消），直接丢弃待首包状态并记录 `G9N9N VOICE phase=ignored reason=empty_stream|empty_stream_superseded|cancelled.*`，既不触发 `onStart` / `onStop`，也不会在真实语音尾音排空期间触发误判的 `rapid_repress`。
  4. `0x08`（`SEARCH`）路径保持立即启动与 `MIC_OPEN` 写入不变；`G9N9NBluetoothBridge.armIdleTimeout()` 同时覆盖 `active || awaitingAudio`，并在 `stopDeadline == nil` 时清理旧尾音计时器。

## 验证

- **自动化**：在 `G9N9NVoiceSessionTests` 新增 6 项回归测试，完整回放 2026-12-07 唤醒 4 连空周期后接真实录音、松键后 2ms 抖动空周期不触发二次 `onStart`、直接 `0x04` 后先收 `0x0A` 同步再收首包、`awaitingAudio` 期间不发 `MIC_EXTEND` 与超时取消恢复、同步拒绝 `onStart` 不投递样本以及无 `0x00` 连续 `0x04` 覆盖。全量公开测试通过。
- **边界**：单元回放证明协议状态机与宿主触发边界，不替代真实 G9N9N 唤醒首句、豆包输入法首字/尾字完整性及连续两句实机验收。实机验收步骤见 [G9N9N 验收手册](../Testing/G9N9NRemote.md#唤醒与松键后空录抑制)。
