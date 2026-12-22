# 本机实机调试后台

本机中控台默认以实机模式打开七步标定向导，提供 SSH、读数和标定操作。右上角「体验演示」在同一界面切换到模拟数据。Python 3.9+，支持 macOS、Windows、Linux；运行时依赖见 `requirements.txt`。首次安装需要联网下载 Python 依赖。

## 下载后启动

- macOS / Linux：在项目根目录执行 `bash start.command`。macOS 也可双击 `start.command`。
- Windows：安装 Python 并启用 Python Launcher 后，双击根目录 `start.cmd`。
- 浏览器打开启动器给出的 `http://127.0.0.1:8098/`，直接用自己的机器人地址登录。
- SSH 支持当前用户的密钥（密码留空）、SSH Agent 或密码。密码只留在本机后台的内存里，用于掉线重连、补发卸力和切换模式时的 sudo，断开或退出后清除，不写入浏览器或文件。
- 首次连接需核对并确认 SSH 主机公钥指纹。可在机器人终端执行 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 核对 Ed25519 公钥；若协商的是另一种主机公钥，核对对应 `.pub` 文件。主机密钥变化时会同时显示新旧指纹并停住，只有刚重刷系统卡或换过主板，核对后才更新。

手动启动：

```bash
python3 -m venv backend/.venv
backend/.venv/bin/python -m pip install -r backend/requirements.txt
backend/.venv/bin/python backend/server.py --no-browser
```

Windows 手动运行时，将解释器路径替换为 `backend\.venv\Scripts\python.exe`。

如果连接失败，先确认机器人主板已通电并完成启动，再核对它在路由器上显示的当前 IP。Windows 提示 `WinError 10013` 时，可在 PowerShell 中运行 `Test-NetConnection <机器人IP> -Port 22`。如果命令行 SSH 能登录而中控台仍失败，请检查防火墙或安全软件对 `backend\.venv\Scripts\python.exe` 的出站连接规则。

## 机器人端要求

机器人需有 Python 3、SSH 和支持下列 JSON-RPC 方法的飞特版 robotd，默认 Unix socket 为 `/run/robotd.sock`：

- `robot.busStatus`：读取真实总线反馈。
- `robot.busCommand`，`action=calibration-status`：读取已保存标定。
- `robot.busCommand` 的 `capture`、`verify-imu` 和 `move`，以及独立的 `robot.relax`：分别采集标定、记录 IMU 安装确认、单颗回中位和卸力。卸力后会反复读 `robot.busStatus`，看到扭矩关闭才显示已确认。

接口参照社区飞特版 robotd commissioning 协议编写。本后台不包含机器人固件，不自动安装或升级服务；不支持这些方法的固件会显示原始错误，不回退为模拟成功。需要切换 `commissioning`（标定模式）与 `motion`（运动模式）时，可通过 `/api/switch-mode` 调用机器人固定的 `/opt/robot/feetech-ft5-r5/service.sh disable|enable`（脚本先请求卸力，再重启 `robotd.service`）。动作策略正在运行时拒绝切到标定模式。sudo 密码仅在本次连接内存中传递，不写入磁盘、命令行或日志。

SSH 登录用户必须具有访问该 Unix socket 的权限。如果提示 Permission denied，请按机器人固件说明配置正确用户/权限；本工具不修改 sudoers，不在命令行传密码，不要求关闭 SSH 身份校验。

## 真实功能和边界

1. 连接先读取 robotd 总线状态，成功才显示已连接。运动模式读取固件的原生舵机快照，标定模式读取标定采样。左侧模型通过独立的 SSH 只读通道以约 10 Hz 接收反馈。反馈过期，或 robotd 反复返回同一份快照超过 500 ms 时，保留最后姿态，并提示等待新鲜反馈。标定配置独立回读。IMU 重力方向请在标定模式查看。
2. 单关节标定：支撑机身、进入 `commissioning` 并卸力后摆到已知角度。没标定过的关节要先点「测方向」，按模型上的箭头掰动 10° 以上，由编码器增减判断 +1 或 −1；固件给的占位方向不会被采用。已标定的关节沿用保存的方向和限位，也可在「高级参数」中调整方向、已知角度与限位，写入前会做单圈边界（0–4095）和 `HOME` 包含预检。
3. 批量标定：整组检查通过才开始写。中途出错或按下卸力就停在下一颗之前，并列出已写入、结果未知和未写入的 ID。
4. 备份与恢复：每次写入前自动把机器人现有标定存到本机，每台保留最近 50 份。恢复时用固件的 `capture` 写回零位、方向和限位，并逐颗核对；不改 IMU 安装确认。
5. 单颗回中位：只对已配置的 ID 操作，必须确认已拆下舵盘并脱离骨架，2 秒移至 2048。已标定的关节还要输入编号再确认一次。此操作会真实运动。装配偏移按该关节说明处理，2048 不是所有关节的标定零位。
6. IMU：展示真实原始反馈、允许保存已经人工核验的安装确认，不自动估算安装四元数。
7. “停止并卸力”固定在页面左下角（手机在底部），点一次就发出，弹窗里也有，快捷键 `Alt+X`。它不等待其他操作或卡住的反馈；掉线时会另建连接补发，最多约 25 秒。`robot.relax` 返回 `accepted` 只表示收到请求，回读到扭矩关闭才显示已确认，否则提示继续托住机身。除卸力外，超时和连接中断均不自动重发指令。
8. 当前后台不提供策略启用、行走、摄像头视频、ToF 服务或手柄配对。这些步骤在实机模式会明确标注不可用，可跳过。角度微调试用和自动试站同样尚未接入。
9. 本程序不接管灵影 USB 串口。装配前用 `tools/feetech/` 的官方 FD 软件和灵影 TTL Adapter(A) 给单颗舵机设置 ID，详见该目录说明。

关闭网页不会关闭本地后台；终端按 `Ctrl+C` 退出。退出和 SSH 断开不保证机器人卸力，退出前要明确卸力并核对结果。

## 本机接口保护

只监听 `127.0.0.1`；校验 Host、Origin 和随机会话令牌；API 只接受固定操作，不提供任意 shell 命令执行入口。本机向导只加载随包脚本和 Three.js 0.170.0（MIT）。进入「体验演示」会先断开实机连接。SSH 主机公钥记录和标定备份保存在当前用户的配置目录：macOS 为 `~/Library/Application Support/hello-microduck`，Windows 为 `%APPDATA%\hello-microduck`，Linux 为 `~/.config/hello-microduck`；可用环境变量 `HELLO_MICRODUCK_STATE` 改位置。

## 测试

```bash
python3 -m unittest discover -s backend/tests -v
node --test tests/*.cjs
node tests/browser-smoke.mjs   # 需要 Chrome 和 Node 22+
```

没有机器人也想看界面，可以运行 `python3 tests/fake_console.py`，它用内存里的模拟机器人启动同一个页面。

自动测试覆盖 HTTP 来源/会话保护、真实 IPC 转发格式、固件错误、卸力确认与掉线补发、批量标定中断、备份恢复、主机指纹核对，以及桌面和手机宽度的页面检查。推送后由 `Console tests` 工作流自动运行。它不能替代你的机器人实机验收；本次开发未向实机发送运动或标定写入指令。
