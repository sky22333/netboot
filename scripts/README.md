# 外部脚本

仓库的外部脚本与配置统一放在本目录，便于单独下载与维护，不散落在仓库根目录。

| 文件 | 用途 | 用法 |
|---|---|---|
| netboot.sh | Linux 一键安装与服务管理，支持 apt、yum/dnf、Alpine apk，服务管理支持 systemd 与 OpenRC | `sh scripts/netboot.sh [install\|start\|stop\|update\|uninstall\|status]` |
| wininst.sh | Alpine 下一键把 Windows 装进本机硬盘，单文件零交互 | `sh scripts/wininst.sh [--disk /dev/nvme0n1] [--plan]` |
| alpine-answers.conf | Alpine 3.23 自动应答文件，装盘后仍需手动设置 root 密码与系统盘 | `setup-alpine -f https://raw.githubusercontent.com/sky22333/netboot/main/scripts/alpine-answers.conf` |
| embed.ipxe | 编译进自定义固件的 iPXE 内置启动脚本，由 `build-boot.yml` 在构建时复制到 iPXE 源码 | 修改后在 Actions 运行 `build-boot.yml` 重新出固件 |

脚本可直接从仓库 Raw 地址下载后单独执行，例如：

```sh
curl -fsSL -o netboot.sh https://raw.githubusercontent.com/sky22333/netboot/main/scripts/netboot.sh
chmod +x netboot.sh
./netboot.sh
```
