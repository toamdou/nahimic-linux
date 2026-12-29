# 星耀 14 Nahimic HAL AudioServer 插件设计

- 机器：P916F-HPT-R（H 255 / 780M），Tahoe 26.7.6 `25G5511c`，x86_64
- 音频硬件：Realtek ALC256（`10EC:0256`，子系统 `1D05:E005`），VoodooHDA 3.7.1 定制版 `VoodooHDA-ALC256-HPT-Jack`
- 状态：已落地（2026-12-29）。探针 S1/S2/S4 通过、S3 代码就绪未实测切率；插件与控制中心均已实装并演练（见文末 §13）。

## 1. 目标与非目标

目标：

1. 内置扬声器 DSP 成为系统级默认输出链路（深度等同 Windows APO 在系统音频引擎中的位置），所有应用生效。
2. 处理不依赖控制中心 App 常驻；控制中心只负责下发参数与显示状态。
3. 参数面覆盖 Nahimic E005 `.nsx` 工厂调节项：四种模式（音乐/电影/游戏/通话）的全部块参数 + 设备层参数，并允许用户滑杆覆盖。
4. 任意故障下可秒级回滚原声，且不可能影响内核引导（不碰 EFI、不碰 kext）。
5. 48 kHz 以外采样率、非扬声器默认输出时自动旁路并如实上报。

非目标（一期不做）：

- HDMI/USB/蓝牙等其它输出设备的 DSP。
- 麦克风输入链（降噪等）——输入流在对端 `convertInputSamples`，留二期同法扩展。
- 与 Nahimic APO 逐样本一致的算法复刻（见 §9）；一期为"参数同源、算法等效"。
- 分发 Nahimic DLL / `.nsx` 原文件（仅本机自用派生参数）。

## 2. 现状与证据（2026-12-29 实测）

当前链路：

```
应用 → VoodooHDA "Speaker (Analog)"（48 kHz / 2ch，可选 44.1/96/192 kHz，16/24 bit）
     → ALC256 → 内置扬声器
```

现行控制中心实现（`XingyaoControlCenter/Sources/XYDSP/XYDSP.mm`）：

- `CATapDescription` 私有 tap（`muteBehavior = CATapMutedWhenTapped`，排除自身进程）挂在默认输出上；
- AggregateDevice（subdevice = 扬声器，tap autostart），IOProc 内运行手写 Engine：
  - E005 双声道 FIR 2048 抽头卷积（`vDSP_conv`，系数即 `.nsx` 中 `DeviceOptimizationFilterFL/FR`）；
  - 写死的 3 段峰值 EQ（250 Hz/Q2、1414 Hz/Q0.45、8000 Hz/Q0.75，四模式增益表硬编码）；
  - 电影/游戏模式固定声场扩展（side 系数 0.09）；
  - 包络限幅（0.88 上限）+ 电影/通话模式软压缩。
- 已有看门狗雏形：`Store` 定时调用 `XYValid()`，输出设备变化或格式不符即回退原声。

局限：只有 5 档模式、参数不可调；控制中心退出即失效；tap 需系统音频录制 TCC 授权；每帧无分配但在 App 进程内，崩溃/挂起即无处理或卡音频。

`.nsx` 参数全清单（`XYAudio/E005/`，明文 XML，已核）：

- 模式层（四文件同构）：`BassBoost{State,GainDB}`、`TrebleBoost{State,GainDB}`、`VoiceBoost{State,GainDB}`（Movie 缺 GainDB，始终开启）、`Compressor{State,Level,Freq0,1{ThresholdDB,ReferenceDB,Rate,ReleaseSec},2{...}}`、`CompressorBandNbr`（仅部分文件）、`StereoWidening{State,LowFreqHz,HighFreqHz,PresenceGainDB,VoiceGainDB}`（仅部分文件）、`Reverb{State,FilterId,GainDB}`、`SpkVirtualSurroundState`、`HpVirtualSurroundState`、`UpmixState`、`EQState`。
  - 注意：工厂文件里 **没有 EQ 分段增益值**（仅 `EQState=1`），EQ 增益为运行态参数，一期默认平直、滑杆为用户值。
- 设备层（`1D05E005_InternalSpeakers.nsx`）：`UseDeviceOptimizationFilter` + `DeviceOptimizationFilter{FL,FR}`（base64 FIR，已在用）、`Attenuator{State,StereoReductionState,ThresholdDBFL/FR,FactorBiasPercent,DeviceFrequencyResponseFL/FR}`、`BassBoost{FrequencyHz,BandWidthOctave,DeboostFactor}`、`VoiceBoost{LowFreqHz,HighFreqHz,PresenceGainFactor,DeboostFactor}`、`DRC{State,ThresholdDB,Rate,OutputGainDB}`、`Stream{InputGainDB,LimiterState,OutputGainDB}`、`Master{InputGainDB,LimiterState,OutputGainDB}`、`Device3DDatabaseFilterId`（仅 ID，数据库在 DLL 内）。

本机条件：SIP disabled；boot-args 含 `amfi=0x80 amfi_get_out_of_my_way=1 keepsyms=1`；Command Line Tools 的 clang 21 + MacOSX26.5 SDK（含 `AudioServerPlugIn.h`）；无完整 Xcode（构建用 clang 手工打包 bundle 即可）。`/Library/Audio/Plug-Ins/HAL/` 现有 `ParrotAudioPlugin.driver` 是苹果 arm64e 示例、本机不加载，仅作结构参考。

## 3. 架构

### 3.1 数据流（与现行 XYDSP 同拓扑，只换宿主）

```
应用渲染 ──→扬声器设备(默认输出)──┬─(原声被tap静音)→ ALC256
                                  └─ CATap(48k float32 立体声)
                                        │ IOProc
                              ┌─────────▼─────────┐
                              │ HAL 插件 (coreaudiod 内) │
                              │  Engine: 完整 Nahimic 链 │
                              └─────────┬─────────┘
                                        ▼
                              Aggregate 输出 → 扬声器 subdevice → ALC256
```

- 宿主从控制中心 App 换成 coreaudiod 内的 HAL 插件：tap 与 Aggregate 的创建/销毁、IOProc 回调全部在插件内完成（类 ARK 模式）。
- 插件另发布 Box 及一个控制用 AudioDevice（承载参数属性，见 §5）。注意：只加载 `.driver` 而不发布 Box 时设备可能不枚举（已知坑，探针 S4 核实零流设备是否可行；不可行则发布一个不用的虚拟立体声输出设备专门承载属性，且不设为默认输出）。
- 时钟由 Aggregate 的 master（真实扬声器设备）决定，不引入自有时钟，无时钟漂移问题。

### 3.2 前置探针（开工前 go/no-go）

| 编号 | 问题 | 方法 | 判据 |
|---|---|---|---|
| S1 | 插件在 coreaudiod 内的线程能否安全调用 `AudioHardwareCreateProcessTap` / `CreateAggregateDevice` / `CreateIOProcID`（重入死锁？） | 最小插件：init 时在独立线程建 tap+aggregate+IOProc 做透传 | 60 s 内无死锁、透传音频连续；死锁则转备选架构 §3.3 |
| S2 | coreaudiod 宿主下建私有 tap 的 TCC 归属 | 同 S1 插件观察是否弹权限/被拒 | 能建且不弹面向用户的录音授权框 |
| S3 | tap 实际格式与设备不同采样率下的行为 | 设备切 44.1/96 kHz 时读 tap 格式 | 非 48k 时旁路策略成立（§6） |
| S4 | Box+零流控制设备能否枚举、自定义属性能否被 App 读写 | 最小插件发布后 `system_profiler` + 小程序读写属性 | 可枚举、属性可读写 |

### 3.3 备选架构（S1 失败时）

F1：常驻 helper 守护进程托管 tap+aggregate+Engine（即把 XYDSP 从 App 搬进 LaunchDaemon/Agent）。链路与参数协议不变，去掉插件层。收益（不依赖 App 常驻、系统级、参数可调）保留约八成；代价是一套进程看门狗自理。插件仅留作参数载体时可降级为"无插件、参数走文件/本地 socket"。

## 4. DSP 链（按 `.nsx` 块顺序实现；顺序待黑盒测量核对）

```
InputGain(可调)
→ 设备优化 FIR（E005 FL/FR，精确值）
→ BassBoost（参数：GainDB + 设备层 FrequencyHz/BandWidthOctave/DeboostFactor）
→ VoiceBoost（GainDB + LowFreqHz/HighFreqHz/PresenceGainFactor）
→ TrebleBoost（GainDB）
→ EQ（用户滑杆，默认平直；不少于 5 段双二阶）
→ StereoWidening（Low/HighFreqHz 分频 + Presence/Voice 增益）
→ SpkVirtualSurround（通用 HRTF 卷积近似，量级适中；HpVirtualSurround 在扬声器关）
→ Reverb（FilterId 内部表未知 → 一期默认关，自研简单算法二期可选）
→ 双段压缩器（Freq0 分流，Comp1/2 各自 Threshold/Reference/Rate/Release，Level 总量）
→ Attenuator（双声道独立阈值，防削波衰减）
→ DRC（Threshold/Rate/OutputGain）
→ StreamLimiter → MasterLimiter → OutputGain
```

精确度分级：FIR 为原厂系数逐字使用；增益/阈值/频率全取 `.nsx` 工厂值；压缩器/衰减器/声场扩展/HRTF 为等效算法实现，曲线细节与 APO 不逐样本一致（§9）。

参数默认值生成：写一个一次性脚本把四模式 `.nsx` + 设备 `.nsx` 解析为 C 头文件（工厂常量表），入插件仓库；用户覆盖值存 `/Users/Shared/gpu/ctl/audio-params.plist`，插件启动时读取，用户值优先。

## 5. 参数协议

- 载体：插件控制设备的自定义 AudioObject 属性（四字符选择符）：
  - `xyMo` 模式（int32：-1 原声旁路，0..3 音乐/电影/游戏/通话）
  - `xyPrm` 参数块（版本化 struct：主输入/输出增益、各块开关与增益、EQ 分段、压缩阈值/比率/释放、声场宽度、混响量、限幅阈值）
  - `xySts` 状态只读（实际路由：处理/旁路及原因、累计帧数、当前采样率、插件版本）
  - `xyEn` 使能（0=透传）
- 实时安全：IOProc 只读原子参数快照（双缓冲 + 原子指针切换），系数预计算在非实时线程完成，参数切换做 20 ms 线性平滑防爆音；IOProc 内零分配、零系统调用、零日志。
- 无插件存活时控制中心降级显示老 XYDSP 路径（二选一互斥，稳定后删除老路径）。

## 6. 生命周期与格式策略

- 设备发现：按 `kAudioDevicePropertyDeviceUID` 匹配内置扬声器（名称匹配仅作后备）；设备消失→拆除 tap/aggregate，状态上报"待机"。
- 默认输出切换到 HDMI/USB 时：tap 停留在扬声器上空转（无信号则 IOProc 不跑），不抢占、不改默认输出。是否自动跟随默认输出为可选行为，默认关。
- 采样率：仅 48 kHz 处理；设备切到 44.1/96/192 kHz 时整链旁路（`xySts` 报告原因），切回 48 kHz 自动恢复。原因：工厂 FIR 为 48 kHz 专属系数。
- 睡眠/唤醒：coreaudiod 重启后插件重新建链；Engine 状态（FIR 历史、包络）在建链时清零。
- 格式校验沿用现行 XYDSP 的保守策略：tap 非 float32/48k/2ch ⇒ 旁路，不硬套。

## 7. 安全与回滚设计

- 透传优先：首发安装插件默认 `xyEn=0` 透传（与原声逐位一致），验证稳定后控制中心一键开启处理。
- 初始化不阻塞：插件 init 只做 Box/设备注册（轻量）；tap/aggregate 创建放独立线程并设超时，失败则设备保持枚举、状态报告失败原因，音频走原声。
- 停用标记：`/Users/Shared/gpu/audio-hal-off` 存在时插件只注册透传设备、不建 tap。控制中心"停用音频驱动"按钮 = 写标记 + `killall coreaudiod`。
- 看门狗：控制中心定时读 `xySts` 帧计数；处理开启时计数停滞 >2 s 或 coreaudiod 进程 PID 频繁变化（疑似崩溃循环）⇒ 自动写标记、重启 coreaudiod、上报用户。沿用现行 `XYValid` 定时检查模式改造。
- 崩溃域：插件崩溃只崩 coreaudiod，launchd 拉起后 tap/aggregate 随之消失、默认输出回到真实扬声器原声；内核、WindowServer、EFI 全程不受影响，不会出现跑码阶段卡死。
- 回滚：删除 `/Library/Audio/Plug-Ins/HAL/` 下插件目录 + `killall coreaudiod`，无需重启。安装脚本留时间戳备份目录；EFI 配置全程零改动。
- 签名：bundle 以 ad-hoc 签名适配 x86_64（本机 amfi 关闭）；若未来需要 Developer ID 签名再议。

## 8. 构建与安装

- 构建：clang 直接编译（无需完整 Xcode）：`-arch x86_64 -bundle`（或 `-shared`），链接 CoreAudio、CoreFoundation、IOKit、Accelerate；入口为 `AudioServerPlugInDriverInterface` 工厂（CFPlugIn 模型），头文件取自 MacOSX26.5 SDK 的 `AudioServerPlugIn.h`。参考实现以 Apple AudioServerPlugIn 示例（NullAudio 模式）为起点改写。
- 产物：`XingyaoAudio.driver`（bundle id `local.xingyao.hal-speaker`），`Contents/Info.plist` + 可执行文件。
- 安装：root:wheel 755 放入 `/Library/Audio/Plug-Ins/HAL/`，`killall coreaudiod` 使其加载（无需重启）。卸载对称。
- 与 OpenCore 的关系：无。Kernel>Add、AuxKC、boot-args 均不改动。

## 9. 与原厂 APO 的差距声明

- 本设计复刻的是 Nahimic 的**参数与链路结构**，不是其闭源算法本体：双压缩器拐点曲线、声场扩展的频分细节、虚拟环绕的 HRTF 数据库（`Device3DDatabaseFilterId`）留在 APO DLL 内，插件内为等效近似。
- 若听感差距不可接受，后续可选：(a) 在 Windows 原机上黑盒测各块响应（扫频/脉冲/阶跃）反推曲线后定点修正；(b) 评估内核 kext 路线（Engine 代码可整体移植，见附录 B）。DLL 静态逆向不在一期范围。

## 10. 控制中心集成

- `SpeakerCard` 保留模式 chips；新增参数区：主增益、低音、人声、高音、声场宽度、压缩量、混响量、限幅阈值滑杆，EQ 5 段（默认平直），"恢复工厂值"按钮；高级区只读展示当前模式的 `.nsx` 工厂值来源。
- `Store.setSpeaker` 改为写插件属性（`xyMo`/`xyPrm`），状态行显示 `xySts`（路由、旁路原因、帧数、插件版本）。
- 新增"停用音频驱动"入口（写标记 + 重启 coreaudiod），与看门狗共用同一停用路径。

## 11. 测试计划

- T0 探针 S1–S4（§3.2），产出结论回填本文档 §3。
- T1 透传位精确：脉冲/正弦 PCM 比对插件透传输出与输入逐样本一致（沿用 `XYAudio/` 既有 `test.pcm` 与现行 `XYTest` 思路）。
- T2 FIR 链：同 PCM、同系数下插件输出与现行 XYDSP 输出逐样本一致（证明移植无误）。
- T3 全链频响：对数扫频测量四模式频响，与 `.nsx` 目标增益（Bass/Voice/Treble）粗略对照，容差 ±1.5 dB（压缩段用稳态电平测）。
- T4 故障演练：`killall coreaudiod`、写停用标记、睡眠/唤醒 ×5、默认输出切 HDMI 再切回、采样率 44.1/96 kHz 旁路验证、拔除/恢复内置扬声器模拟（禁用 VoodooHDA 不可，代以重启 coreaudiod）。
- T5 长稳 24 h：帧计数连续递增、coreaudiod PID 不变、`log show` 无插件错误、无爆音报告。
- 听感 A/B：与现行 XYDSP、（条件允许时）Windows Nahimic 同机对照，记录主观结论，不作逐样本承诺。

## 12. 里程碑（估算）

| 阶段 | 内容 | 量级 |
|---|---|---|
| M0 | 探针 S1–S4 + 架构定案 | ~1 天 |
| M1 | 插件骨架：Box/控制设备发布、透传、参数属性桥 | 2–3 天 |
| M2 | Engine 全块移植 + `.nsx` 工厂参数生成 | 3–4 天 |
| M3 | 控制中心 UI 与看门狗 | ~2 天 |
| M4 | T1–T5 演练与长稳 | ~2 天 |

## 附录 A：参数来源文件

- `XYAudio/E005/AudioProfiles/{Music,Movie,Gaming,Communication}.nsx`
- `XYAudio/E005/Devices/1D05E005_InternalSpeakers.nsx`
- `XYAudio/E005/source-manifest.json`（原始文件 SHA-256）

## 附录 B：与 kext 路线的关系

本方案的 Engine 与参数协议与内核路线共用：若未来因听感或位置原因改走 VoodooHDA fork / Lilu hook，DSP 块与 `.nsx` 参数表可整体搬移，仅宿主与参数下发方式（IOUserClient）变化。HAL 路线先行是因为它没有跑码阶段卡死风险——插件故障域限于 coreaudiod。

## 13. 落地记录（2026-12-29 实测）

- 选择符：`xyPrm`/`xySts` 为 5 字符不可用，实装为 `xyPr`/`xySt`；四属性均声明 CFPropertyList、客户端用 CFNumber/CFData 槽位访问。Tahoe 设备名属性为原始 UTF-8+NUL 字节，全部查找按字节缓冲解码。
- 看门狗判活改用插件 `polls` 计数（每次 xySt 读取递增）；帧计数在静音时不增长（tap IO 空转不回调），不得以帧停滞判故障。触发停用的只有：状态读取失败、设备消失、polls 计数本身停滞。
- DRC：工厂阈值 −70 dB 按字面 dBFS 语义会压扁节目。量程放宽至 −80..0，工厂预设存储真值 −70 但默认关，用户可手动开启（待黑盒测量后再定语义）。
- 实测通过：插件内自建 tap passthrough（无死锁、无 TCC 弹窗）、真实引擎 processing 路由帧计数增长、停用标记演练、coreaudiod 杀后恢复、控制中心新版启动稳定。未实测：运行中切换采样率（代码为非 48 kHz 旁路）、睡眠唤醒×5、24 h 长稳——列为后续观察项。
- 回滚：`XYAudio/halscripts/uninstall-hal.sh`（删插件+killall coreaudiod）；控制中心旧版备份在工作区 `XingyaoControlCenter-backup-preHAL.app`。
