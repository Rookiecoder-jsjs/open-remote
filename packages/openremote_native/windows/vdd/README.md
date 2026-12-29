# Windows 虚拟显示器驱动（MttVDD）

Windows 上的虚拟显示器使用 MttVDD，实体显示器关闭或拔下后仍可提供一个桌面。可在「设置 → 安全 → 虚拟显示器」安装。应用以管理员权限运行 `open-remote service vdd-install`，Windows 会询问是否信任驱动发布者。实现见 `internal/winsvc/vdd_windows.go` 和 `remote_display.h`。

| 文件 | SHA-256 |
|---|---|
| `MttVDD.inf` | `550d211fe481e74dfe3f9d724ed78be48b3a9113405965d683d9373e8d672f5d` |
| `mttvdd.cat` | `08a0093fc9b2e32b287a6f8a77ca4de0a31830d29fc33d2b13a918dc859468f6` |
| `MttVDD.dll` | `c9ca837f57a98fbd43bc416a7f535a95843626e7759eaf85cf0cd7ce334dbb05` |

- 上游项目采用 MIT 许可，见 `LICENSE.txt`。[Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)
- 文件来自 25.7.23 版的 `VirtualDisplayDriver-x86.Driver.Only.zip`。驱动架构为 x64，`DriverVer` 为 `12/24/2024,11.30.4.434`，压缩包 SHA-256 为 `e24210692b442b39af763536330ce78b423f19342b7a7792c26de3944e418b3a`。
- 驱动由 SignPath Foundation 签名，Windows 11 ARM64 无法加载该驱动。
- 三个文件均与上游发布逐字节一致。`mttvdd.cat` 是另外两个文件的签名目录，`.gitattributes` 禁止 Git 改写这些文件。

## 与其他虚拟屏共存

MttVDD 的 `VDDPATH` 是系统共享配置。若检测到其他 MttVDD 实例，即使已禁用，OpenRemote 也会停止安装和配置写入。其他类型的显示驱动不触发此提示。会话依据安装记录和 [Windows 设备接口](https://learn.microsoft.com/en-us/windows/win32/api/setupapi/nf-setupapi-setupdigetdeviceinterfacedetailw)解析到的设备实例 `ROOT\OPENREMOTEVIRTUALDISPLAY\0000` 识别自有虚拟屏。驱动名称、硬件 ID、显示编号均不足以证明归属。

可以保留原驱动并远控实体显示器。如需改用 OpenRemote 的虚拟屏，请先接好实体显示器并确认能在本机操作。确认不再依赖原虚拟屏后，通过原软件移除其 MttVDD 组件，再到 OpenRemote 点击「重新检测」，按提示安装。若不清楚组件来源或原软件没有单独移除选项，请保留原驱动，避免误删其他应用依赖的驱动包。
