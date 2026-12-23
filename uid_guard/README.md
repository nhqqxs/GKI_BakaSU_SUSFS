# uid_guard 模块

内核侧补丁是 `custom_patches/0014-5.10.0-5.10.999-uid-guard.patch`，它把
`drivers/misc/uid_guard_cfg.c` 放进内核树（`obj-m`），构建内核时一并产出
`uid_guard_cfg.ko`。

本目录就是「可刷入模块」的内容，`build.yml` 打包 artifact 时直接从这里取，
不再依赖外部仓库：

| 文件 | 作用 |
|---|---|
| `module.prop` | 模块信息（v1.1.2） |
| `customize.sh` | 安装脚本（权限、提示） |
| `service.sh` | 开机注入一次，60 秒后再兜底一次；WebUI 改动同样会立即重跑并排一次 60 秒兜底 |
| `webroot/` | KernelSU WebUI：勾选要隐藏的应用，改动实时生效 |
| `src/` | `uid_guard_cfg.ko` 源码（排错 / 独立编译用） |
| `build_module_zip.sh` | 本地打 zip：`sh build_module_zip.sh [ko 路径]` |

名单存在 KernelSU 的 `ksud module config --internal uid_guard` 的 `uids` 键里，
不再用 `pkgs.conf`：模块目录被 SELinux 标成 `system_file`，WebUI 跑在
`u:r:ksu:s0` 写不进去，所以只能存 KernelSU 自己的配置接口。

## 用法

1. 构建内核时勾 `build_uid_guard`，从 artifact 里取 `*_uid_guard` 直接刷入；
2. 打开模块界面勾选要被隐藏的应用；
3. 重启，或 `su -c sh /data/adb/modules/uid_guard/service.sh` 立即生效。

## 兜底与清理

- 开机注入（`insmod` → `rmmod`）结束后，service.sh 会用后台子进程在
  **60 秒后**再执行一次，覆盖开机阶段 PackageManager / ksud 就绪较晚、
  `packages.list` 写入较晚的情况；兜底进程只跑一次，不会无限循环。
- WebUI 每次勾选/取消勾选都会立即重跑；如果 60 秒内连续改动，只保留
  最后一次改动之后的兜底（旧的兜底进程会被杀掉重置）。
- 取消勾选全部应用时，由于 `uid_guard_set()` 不接受空数组，service.sh
  会注入哨兵 `uid=99999` 覆盖内核旧名单，实现关闭过滤；该 uid 不对应
  任何应用，不会影响正常 app。
- 并发执行用模块目录下的 `.run.lock` 串行化；异常退出留下的锁超过
  5 分钟会被自动清理。
- `last_boot.log`：每次开机重写（重启即清空），WebUI / 兜底运行在同一份
  日志里追加；不做大小轮转，也不再生成 `last_boot.log.old`。

名单为空时功能保持关闭（fail-open），不会退化成全量隐藏。
