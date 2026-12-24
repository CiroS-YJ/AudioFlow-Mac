# REQ-002 只读换片探针

在仓库根目录编译，独立于 App 和构建号流程。

```sh
mkdir -p Candidates/REQ-002
swiftc -enable-bare-slash-regex Content.swift scripts/ContentProbe.swift -o Candidates/REQ-002/watch
swiftc -enable-bare-slash-regex -D SELF_TEST Content.swift scripts/ContentProbe.swift -o Candidates/REQ-002/test
Candidates/REQ-002/test
```

每次只选一个目标，默认 Safari 单次。将对应窗口置于该应用最前，在同一窗口、同一标签内做对照。每次采样后等一秒。

```sh
Candidates/REQ-002/watch 90 Safari
Candidates/REQ-002/watch 90 Chrome
Candidates/REQ-002/watch 90 IINA
```

先等基线，依次暂停、续播、拖动、静音并各停留数秒，预期相同。再换 YouTube watch 视频、B站 BV 或分 P（省略 p 视作 1），或在 IINA 原窗口换本地文件，预期标识变化。只读 AXDocument 和浏览器网页区域 AXURL。无权限、不可读、格式不支持或信号冲突为未知，保留上次有效值。输出为稳定的 SHA-256 前 96 位，可跨运行比对，已知候选可枚举匹配，勿公开日志。

只反映窗口中可见文档标识，不能判断是否在播放或发声，也不能识别后台标签、同网址内换源、同路径文件替换。切换标签也可能造成变化。多网页分屏不适用。IINA 依赖窗口暴露本地 file URL。关闭重开窗口需重新取基线。探针不申请权限，不设置音量或重置状态。
