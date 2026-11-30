# 外部脚本

仓库的外部脚本与配置统一放在本目录，便于单独下载与维护，不散落在仓库根目录。

| 文件 | 用途 | 用法 |
|---|---|---|
| netboot.sh | Linux 一键安装与服务管理，支持 apt、yum/dnf、Alpine apk，服务管理支持 systemd 与 OpenRC | `sh scripts/netboot.sh [install\|start\|stop\|update\|uninstall\|status]` |
| wininst.sh | Alpine 下一键把 Windows 装进本机硬盘，单文件零交互 | `sh scripts/wininst.sh [--disk /dev/nvme0n1] [--plan]` |
| alpine-answers.conf | Alpine 3.23 自动应答文件，装盘后仍需手动设置 root 密码与系统盘 | `setup-alpine -f https://raw.githubusercontent.com/sky22333/netboot/main/scripts/alpine-answers.conf` |
| embed.ipxe | 编译进自定义固件的 iPXE 内置启动脚本，由 `build-boot.yml` 在构建时复制到 iPXE 源码 | 修改后在 Actions 运行 `build-boot.yml` 重新出固件 |
| embed-wininst.ipxe | 固件内置脚本变体：仅 x86_64，自动部署 Alpine 并执行 wininst.sh，菜单 3 秒无操作自动进入默认项 | 编译前改名为 `embed.ipxe` 替换使用 |
| wininst.apkovl.gz | Alpine 覆盖层，内含 `root/wininst.sh` 与开机执行它的 `local` 服务，脚本本体不再联网下载 | 由 `embed-wininst.ipxe` 的 `apkovl=` 指定，改 wininst.sh 后需重新打包 |

`wininst.apkovl.gz` 实际是 tar.gz，用 `.gz` 后缀是因为 Alpine 只判断最后一段后缀，且仓库 `.gitignore` 忽略 `*.tar.gz`。
