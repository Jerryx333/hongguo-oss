# 渐进播放

`PlayerSession` 和首页预览先查 `MediaPreparer` 的明文缓存。命中时把本机文件 URL 交给 AVPlayer。缓存未命中时走以下链路。

1. `MediaRangeHTTP` 仅请求受信视频域的 HTTPS。它验证 HTTP 206、Content-Range、总长度和实际响应长度。连续传输空闲 15 秒后从最后完整块的末尾续传，先重试原线路，再尝试能验证完整内容一致的备用线路，分别退避 250ms 和 600ms。
2. `ProgressiveSource` 跳过 mdat 读取顶层 box 与 moov 索引。它以 256 KiB 存放校验过的加密块。读到缺块时等待，拖动到缺块时优先取该位置。它复用 `MP4Processor.streamPlan` 的样本验证和等长补丁，解密与请求范围相交的完整样本。
3. `ProgressivePlayback` 使用 Network.framework 监听 127.0.0.1 的随机端口。每个播放 URL 使用随机路径，仅支持 GET、HEAD 和单区间 Range。响应提供 Content-Length、Accept-Ranges 和相应的 Content-Range，未满足的区间返回 416。文件头和改写后的 moov 常驻内存，数据分段写出，每段至多 256 KiB。客户端断开会取消该次读取。
4. 完整分块落盘后，`MediaPreparer` 从同一个数据源写出明文 MP4。通过格式和可播放性验证后，原子提交视频及校验记录，复用已有容量上限和清理规则。
5. 播放器使用系统默认缓冲。用户在前台暂停时可继续下载当前集。进入后台时停掉预热和连续下载。画中画保留当前监听器，按需请求所缺分块。切集与退出会关闭原流和相关连接。

播放地址在到期前 60 秒即视为过期。播放器连续等待 15 秒且进度未动时，从当前进度尝试备用线路，随后重新获取地址，共至多恢复三次。设置页可查看和复制最近 50 条等待记录。

当前集起播并向前缓冲至少 5 秒，或已下载完整视频后，开启预加载时预取后两集。下一集用第二个静音 AVPlayer 做 preroll，切换时接管该播放器。上一集画面在新集可显示后淡出。

## 验证

- `bash scripts/test-progressive.sh` 离线生成真实 H.264 和 CENC 测试视频，验证首帧、跳播、解密对照、缓存、回环 HTTP 并发和取消，以及看门狗与地址过期。
- `bash scripts/test-progressive-live.sh --live --1x` 使用公开片源以系统播放器按 1× 播完整集，统计首帧后进入等待的次数，并要求为零。
- `bash scripts/test-progressive-live.sh --live --switches` 比较冷切换与预热后的切换时间。画中画和截图交接由 iPhone 真机验收。
