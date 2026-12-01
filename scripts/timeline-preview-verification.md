# 时间轴播放验证

使用独立 DerivedData 构建 Debug App。准备一个仅含 20 张原始 JPEG 的目录。复测同一批素材时保留文件名，脚本按文件名排序。在已登录并保持亮屏的 Mac 上运行，验证窗口会在两轮测试各自结束后关闭。

```sh
derived_data="$(mktemp -d /tmp/reelflow-preview-dd.XXXXXX)"
xcodebuild -project ReelFlow.xcodeproj -scheme ReelFlow -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$derived_data" \
  CODE_SIGNING_ALLOWED=NO build

python3 scripts/verify-timeline-preview.py \
  "$derived_data/Build/Products/Debug/ReelFlow.app" \
  /path/to/20-jpegs /tmp/reelflow-preview-evidence \
  --music /path/to/test-music.wav --shutter
```

最后两个选项可省略。加 `--only latency` 或 `--only playback` 可以单独重复相应阶段。每次用一个新的输出目录。脚本复制 Debug App 并签名为独立应用，以便保留正在运行的 ReelFlow 实例。

- 起播阶段用 20 个照片片段，每个片段先重建渲染会话，再在原位置用同一会话起播。镜头运动已开启，起点位于照片显示区间。计时从普通播放命令入口到媒体帧号真正推进且 Metal 回报非零 `presentedTime` 的第一刻。使用最近秩 P95，分别要求冷起播 ≤1000 ms 和暖起播 ≤200 ms。第一笔也是该进程的首次起播。冷样本重建应用内缓存，系统文件及 GPU 驱动缓存仍由 macOS 管理。
- 连续播放阶段反复用同一个媒体时钟选择帧。日志记录实际呈现的帧号、源时间、显示时间和相对计划时刻的延迟。脚本核对末帧和首末间的漂移，以及可选的音乐或快门声轨时钟偏差。
- 边界比对在对应 drawable 的 GPU 命令内复制像素，并在非零呈现回调后写 PNG。脚本以零容差解码参考 MP4 的相同帧号，检查淡出、背景空窗、淡入和最后一帧。比较前将两边裁到 16:9 并缩放至 768×432。逐通道误差允许预览缩放与 H.264 编码产生的差异。采集阶段会额外复制少数帧，因此起播阶段单独运行。
- Metal 的时间戳和像素读取对应提交给显示系统的 drawable，无法测量屏幕扫描、显示器响应或扬声器输出延迟。音频数值来自实际播放的 AVPlayer 时间基准，并转换到该帧的呈现时刻。定位异常时保留 `trace.log`、`app-stderr.log` 和导出日志。

在普通 Debug 工作区中，使用 `-timeline-preview-trace` 启动会把首次推进日志写到标准输出。可以用实际点击或空格复测，拖动时选择有镜头运动的画面，文本字段编辑期间空格应正常输入。正在播放时拖动时间轴会在松开后从新位置继续，到片尾时片尾画面应停留，下一次播放从头开始。
