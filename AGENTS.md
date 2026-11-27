# Flutter 仓库开发约束

- 当前仓库根目录必须由 git rev-parse --show-toplevel 确认；版本号以当前 pubspec.yaml 为准。
- Flutter 版本、Dart 版本、Android SDK、Build Tools 和 NDK 以本轮实际命令输出为准。CI 结果只能证明它所对应的 commit。
- 正确的格式命令是 dart format --set-exit-if-changed .；flutter format 不是有效命令。
- 分析和测试使用独立日志文件，记录退出码、摘要和失败测试名。不要读取旧日志来推断新运行结果。
- flutter analyze 的 info、warning、error 必须分开统计；退出码和问题数量都要报告。
- 测试失败时使用 reporter=json 或单文件聚焦测试，解析 testStart、testDone 和 error 事件，把失败事件映射到测试名和源码位置。
- 不要因为测试数量增加、格式化或生成日志就把整个工作区当成真实源码改动；用 git diff --numstat、git diff --ignore-all-space 和文件来源逐项分类。
- 修改测试导入、异步锁、TV 焦点、网络配对或动态背景后，先运行对应测试文件，再运行全量测试。
- 真实 dart:io HTTP/socket 测试应放在不初始化 TestWidgetsFlutterBinding 的独立文件；widget 测试会拦截 HTTP，合成 400 不能作为服务器业务返回。
- 禁用电视控件时同步处理视觉、指针、焦点、遍历与方向键注册；测试应包含已聚焦后禁用、旧回调、重新启用，不只检查数值未变化。
- 动态重建后的 widget/FocusNode 断言必须重新从当前树获取对象；若测试旧引用，先确认节点仍挂载。测试对象已销毁与产品焦点失效要分开诊断。
- PATH 找不到 Flutter/Dart 时，先从 .dart_tool/package_config.json 的 flutterRoot 和已有构建配置查真实 SDK，再验证可执行文件；不要直接宣称机器没有工具链。
- 每轮门禁使用仓库外独立 evidence 子目录，保存源码指纹、完整命令、开始/结束时间和退出码。新改动使相关旧结果失效；禁止将 10704 结果记为 10705。
- 交付前必须核对：
  - git diff --check
  - 格式检查退出码
  - 分析退出码及 error 数量
  - 全量测试最终事件
  - APK 来源、ABI、签名和 SHA-256
  - 安装到目标模拟器后的实际页面和动态背景画面

不要把交接摘要中的省略文本、旧报告或计划当成以上任何一项的证据。
