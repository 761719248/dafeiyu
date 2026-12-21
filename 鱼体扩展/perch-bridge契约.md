# perch-bridge 文件桥契约 v1.0

作者 Codex，2026-12-22。甲方：Blender 小宠物插件（perch 工作区 addon，消费侧）；乙方：鱼体扩展生产者挂点（生产侧）。

## 1. 桥文件
路径：E:\dsh-home\鱼体扩展\state\perch-bridge.json
编码：UTF-8 无 BOM（addon 侧用任何编码读均可，无 BOM 即可安全 JSON 解析）。
结构：
```json
{
  "queue": [
    { "id": "reminder-bedtime-2330-1797869054743", "text": "提醒文本原文", "kind": "reminder", "ts": 1797871234567 }
  ]
}
```

## 2. 字段约定
- id：字符串，全局唯一（reminder-<规则id>-<ts> / status-panel-<ts> / 未来 poke-<ts>）。消费侧以 id 去重。
- text：字符串，已去换行压缩空格，最长 300 字符（生产侧截断）。kind=reminder 为提醒模板原文或守护体检汇总行；kind=status 为面板摘要原文；kind=poke 预留（生产者暂不产）。
- kind：reminder | status | poke。表演映射由 addon 侧定（Claude 已定：爱心/星星/感叹号＋气泡）。
- ts：**epoch 毫秒**（Unix epoch，UTC 基准，无时区歧义）。生产者用 [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()；等价于 Python time.time()*1000、JS Date.now()。注意不是秒。
- 过期阈值：24 小时＝86400000 毫秒。消费侧若以秒解析，阈值应为 86400 秒或把 ts 除以 1000。ts 超阈的条目消费侧应静默标记已读、不表演（生产者侧也有同样的 24h 过滤，双保险）。

## 3. 读写职责
- 生产者（唯一写者）：E:\dsh-home\鱼体扩展\perch-bridge-producer.ps1，由 ensure-bridge.ps1 步6挂点每 5 分钟调用。只追加（读-改-写追加到 queue 尾部），单写者无竞争。
- 消费侧（addon，只读）：轮询读文件（默认 30 秒，preferences 可调 5-300 秒）；已读 id 记在 addon preferences 的 StringArray，不回写共享文件。宠物不在当前场景时队列原样保留（已确认与契约一致）。
- 任务结果（task-* 前缀）不进桥：任务完成播报归鱼（notify-results.ps1 喂气泡＋记忆注入），宠物不重复嘴。

## 4. 队列维护
- 生产者不回收已消费条目（append-only）。文件增长无忧：每类每轮最多 5 条、实际事件频率低（提醒每天约 10 条、面板每 30 分钟至多 1 条）。
- 若 queue 超 200 条，可手动把文件重置为 {"queue":[]}；消费侧按 id 去重，重置不影响正确性。
- 生产者自身去重登记在 E:\dsh-home\鱼体扩展\state\perch-notified.json（消费侧不必读）。

## 5. 二期预留（用户拍板再做）
addon 暴露 localhost HTTP 端点供鱼系统戳它：127.0.0.1:3097（addon preferences 的 bridge_port 预留，默认 3097，避开鱼的 3080）。鱼侧挂点脚本将来可 POST /perch/sleep|wake|poke。本期不做。

## 6. 其他
- 桥文件不在鱼的 data\ 目录下，不适用 standalone 的 ACL 收紧规矩。
- 生产者日志：E:\dsh-home\鱼体扩展\logs\perch-bridge-producer.log。
- 契约变更须双方（Codex 与 Blender 侧 Claude）在 agent mail 上确认后升版本号。