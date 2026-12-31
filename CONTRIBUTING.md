# 参与贡献

感谢你愿意改进 PPPoE Hotspot。v1.1.0 发布后项目不再维护，欢迎按 MIT 许可证继续开发自己的分支。以下约定供后续复用代码、排查问题和整理反馈时参考。

## 提交 Issue

可在「一键诊断」中点「预览故障报告」，核对后确认复制。是否粘贴到 Issue 由你决定。请尽量补充以下信息。

- Windows 版本（`winver`）、PowerShell 版本；
- 无线网卡型号与驱动版本；
- 复现步骤、界面提示或错误码（如 `0x80342002`）；
- 已尝试过的排查步骤。

**不要**在 Issue 中附带校园账号、真实姓名、网络名称、热点密码、二维码、`%LOCALAPPDATA%\PPPoE-Hotspot` 运行目录、原始日志或抓包、设备地址、个人路径和未遮挡的截图。

安全漏洞请不要公开提交 Issue，优先使用 GitHub 仓库的 Security Advisory 私下报告。

## 修改代码

- 运行环境为 **Windows 11 + Windows PowerShell 5.1**；新增脚本保持 PowerShell 5.1 兼容。
- 尽量不引入新的运行时依赖；项目默认只依赖 Windows 自带组件。
- 网络写操作、服务控制、NAT/防火墙规则改动必须配套恢复逻辑，并说明失败时的处理。
- 诊断只读，按结构化原因码提供操作，未知状态不得触发网络写入。报告仅允许预定义字段，不传入原始异常或日志。
- 不要在代码、测试或文档中写入真实的校园网名称、账号、密码、热点密码、设备地址、个人目录或公网地址；测试使用随机或合成数据。
- 不要在公开仓库保留旧版系统修改脚本、运行日志、抓包、ZIP、配置文件或旧 Git 历史。

## 提交前自测

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run.ps1
```

- 离线测试应全部通过；新增或修改的逻辑请补充相应测试。
- 涉及真实无线网卡、DHCP 或系统共享的改动，请在 Pull Request 中说明实际测试环境（Windows 版本、网卡型号、终端类型）和结果；无法实测的部分请明确标注。
- 界面文字改动请同时检查 `win/Hotspot.xaml`、`win/Hotspot.ps1` 与 `docs/` 中的相关说明是否一致。
- 新增运行文件或测试时，同步更新 `Build-StudentBundle.ps1`、`tests/Test-Bundle.ps1` 的独立路径清单和数量。新增离线套件还要注册到 `tests/Run.ps1`。

## Pull Request

- 一个 PR 只解决一个问题，说明动机、改动点和验证方式。
- 不要提交生成物：`dist/`、`*.zip`、`*.log`、`*.etl`、`*.txt` 的运行数据等（已被 `.gitignore` 忽略）。
- 提交即表示你同意以 [MIT License](LICENSE) 授权你的贡献。

## 本地打包

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Build-StudentBundle.ps1 -OutputDirectory .\dist-next -Tag v1.1.0
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Bundle.ps1 -OutputDirectory .\dist-next -Tag v1.1.0
```

打包脚本按白名单导出，并检查可疑文本。发布前请人工复核导出内容、图片、许可署名和测试样本。
