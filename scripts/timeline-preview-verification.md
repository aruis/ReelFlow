# 时间轴播放验证

在独立 DerivedData 中构建 Debug App。准备一个只含 20 张 JPEG 的目录，保留原顺序编号。脚本按文件名顺序使用原文件，并在日志中记录输入次序。验证窗口是普通 ReelFlow 工作区窗口。保持 Mac 解锁且亮屏，并让该窗口停留在当前空间前台，直至验证结束。默认约 90 秒，附加推拉诊断约需两分半钟。

```sh
derived_data="$(mktemp -d /tmp/reelflow-preview-dd.XXXXXX)"
xcodebuild -project ReelFlow.xcodeproj -scheme ReelFlow -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$derived_data" \
  CODE_SIGNING_ALLOWED=NO build

python3 scripts/verify-timeline-preview.py \
  "$derived_data/Build/Products/Debug/ReelFlow.app" \
  /path/to/20-numbered-jpegs /tmp/reelflow-preview-evidence --with-motion
```

默认用 1080p30、每张 2.5 秒、0.6 秒转场、0.18 秒背景空窗、框外铭牌、免费水印和空音轨。20 张的名义时长是 53.42 秒，30 fps 帧表向上取整为 1603 帧，对应 53.433 秒。可通过 `--template` 指定实际使用的 ReelFlow JSON 模板，通过 `--music` 和 `--shutter` 单独测试带声音的连续播放。脚本复制独立 Debug App，保留正在运行的 ReelFlow 实例。

- 起播默认从独立进程分别运行两轮，每轮 20 个位置，每个位置先创建新渲染会话，再沿用同一会话暖启动。启用转场时取淡出的中段，末张取淡入中段。计时从播放命令入口到媒体帧号推进且收到非零 Metal `presentedTime`。报告每轮成功、失败及未执行数。只有完整无失败的样本才计算最近秩 P95，冷起播要求 ≤1000 ms，暖起播要求 ≤200 ms。冷样本重建 ReelFlow 内部缓存，macOS 管理系统文件和驱动缓存。
- 脚本在测试前确认普通工作区确实处于台前、可见且在当前空间。持续窗口不可见会单列为环境阻塞。可见时的 drawable 缺失或无呈现回调是失败，保留在原始日志。生产播放在窗口不可见时暂停，保留最近的呈现位置，窗口回来后可继续播放。
- 连续播放使用实际导出设置计算每一个淡出、空窗和淡入区间。每一区间要求至少一张实际呈现并读取 GPU 像素的帧，另检查最后一帧。脚本分别报告静止画面、转场和推拉的最长呈现间隔，并列出最大连续跳帧、首末漂移、整段漏转场及逐帧像素误差。静止时保留同一画面是有效显示，重复提交同一像素未获回调的次数不作为卡顿判据。验证使用零容差解码参考 MP4 相同帧号。允许缩放及 H.264 编码误差。声音测试另记录播放时间基准与画面呈现时刻的偏差。
- Metal 的时间戳和像素读取对应提交给显示系统的 drawable。音频数值来自实际播放的 AVPlayer 时间基准，并转换到该帧的呈现时刻。屏幕扫描、显示器响应和扬声器输出延迟需要外部测量。

加 `--only latency`、`--only playback` 或 `--only motion` 可单独重跑。`--with-motion` 在原项目对照之外，启用推拉再完整播放一遍。对每张照片采集处于不同姿态的两张真实呈现帧，分别比较同帧号 MP4，并报告两张预览和参考姿态之间的像素变化。效果预设会为部分照片保留静止姿态。每次用新的输出目录，保留 `trace.log`、`app-stderr.log`、MP4 和导出日志。启动普通 Debug 工作区时可加 `-timeline-preview-trace`，用实际点击或空格复测。文本编辑时空格应继续输入。播放时拖动时间轴，松开后应从新位置续播。片尾停在最后一帧，下次播放从头开始。

## 普通窗口像素抽样

对同一项目使用 `--only playback --with-motion --window-samples`，可执行原项目和启用推拉的两次普通窗口验证。保持窗口在当前空间、处于台前，等脚本自动关闭窗口。抓样模式为验证窗口保留 1200×760 的内容区，让预览完整露出。ScreenCaptureKit 只截取验证进程自己的窗口，输出中仅保存预览裁片。

每张窗口截屏记录调用前后的媒体帧号，并在此小范围内寻找与参考 MP4 同像素内容的帧。每组淡出、背景空窗、淡入、推拉姿态及片尾均单独报告覆盖。片尾截图在播放结束并进入静帧状态后采集。可在各阶段目录找到 `window-samples/`、参考 MP4 和 `trace.log`。日志中的 `presentation-fallback` 指明 AppKit 接手的位置。

窗口截屏可验证同一普通窗口中实际合成的像素。媒体帧号范围来自应用读数，屏幕扫描时刻和精确的单帧呈现延迟仍不可用。窗口像素、Metal 呈现和起播计时保留各自的结果，任何一条严格验证失败都会保留失败退出状态。
