# VPS 上的 Linux CI

适用于 Debian 13 amd64、systemd 257、cgroup v2。无需 GitHub Actions runner、Webhook 或入站端口。只轮询固定仓库的 `refs/heads/main`，信任边界是已合入的 main 和管理员安装的脚本。多个提交在两次轮询间合入时只检查最新头部。不会执行 PR、部署、打标签或调用发布和更新 API。

## 首次安装

需要 root 已能使用 HTTPS Git 凭据助手读取该私有仓库，`gh` 能向该仓库写入 commit status。用 `gh auth status` 在本机确认授权。不要将凭据复制到 unit、工作树或镜像中。控制器在 systemd 下使用 root 现有的 Git 和 gh 配置，不继承交互式 shell 的令牌。

在已审核的仓库根目录用 root 操作。先核对 `/etc/apt/sources.list` 仅包含可信的 Debian 13 签名源，预留约 600 MiB 磁盘。引导脚本使用独立 APT 索引和空的包状态，只下载并解包，无宿主软件升级或包维护脚本。已有 rootfs 时会拒绝覆盖。

```sh
cd ci/vps
systemd-run --wait --collect --pipe -p CPUQuota=40% -p MemoryMax=240M \
  -p MemorySwapMax=0 -p Nice=19 -p RuntimeMaxSec=10min \
  /bin/bash "$PWD/bootstrap.sh"
install -m644 check.py worker.py /opt/typeflow-ci/
install -m644 typeflow-ci*.service typeflow-ci.timer /etc/systemd/system/
systemd-analyze verify /etc/systemd/system/typeflow-ci*.service /etc/systemd/system/typeflow-ci.timer
systemctl daemon-reload
systemctl start typeflow-ci.service
cat /var/lib/typeflow-ci/latest/result
(cd /var/lib/typeflow-ci/latest && sha256sum -c SHA256SUMS)
systemctl enable --now typeflow-ci.timer
```

控制器从远端检查完整 SHA，变更后浅克隆到私有临时目录，再次核对分支头。若拉取期间分支移动，放弃本轮并在下次重新检查。只导出测试所需路径，拒绝链接，排除主机本地配置。控制器不加载仓库模块。更新 CI 逻辑需管理员审核并重新安装脚本和单元；更新隔离依赖需先停用 CI、移走旧 rootfs 并重建。不要在业务目录执行这些步骤。

在独立工作树根目录运行 `python3 -B -m unittest discover -s ci/vps -v` 可离线验证控制器的跳过、重测、失败处理、保留和状态重试逻辑。

## 运行和验证

- UTC 每十分钟检查一次，额外随机延迟最多 45 秒，关机错过的触发会在开机后补一次。systemd 单实例串行运行。无变更时跳过已完成的 SHA，包括失败记录。失败结果保留非零退出码。拉取等准备阶段异常没有完成记录，下次轮询重试。
- 控制器上限为 0.3 核、160 MiB、9 分钟。独立 worker 使用临时无特权 UID、只读根目录和源码、独立回环网络、96 MiB 临时空间、最多 48 个任务、0.5 核、224 MiB、禁用交换、5 分钟超时。两者均为低优先级。测试只用合成数据。
- 顺序运行主机 unittest、Rime 离线测试和桌面学习契约。契约生成的临时夹具会丢弃。成功还要求检测到主机用例、核对运行模块清单和示例配置、逐文件回读 ZIP 并验证 SHA256。ZIP 仅含 `server/` 下运行模块、学习归档工具和示例配置。新增运行模块需同步审核 `check.py` 的白名单。
- `/var/lib/typeflow-ci/runs/` 保留最近 5 次结果，`latest` 指向最近完成的一次，失败没有包。每次测试日志限制 8 MiB，控制器摘要由系统 journal 按主机策略轮转。结果和日志仅供管理员读取，避免公开原始日志。
- 对已完成的 SHA 回写独立的 `typeflow/vps-linux` 状态。回传失败时保留本地结果、控制器报错，下次轮询重试最近记录，成功后写入 `reported`。不会修改分支保护。已有自动更新器独立运行，CI 不拦截部署。
- 不覆盖 Windows EXE、TSF、macOS 和 iOS 构建，也不替代桌面客户端读取夹具的原生测试。源码包供核验或手动分发，不上传到 Release。

```sh
systemctl list-timers typeflow-ci.timer --all
systemctl status typeflow-ci.service typeflow-ci-worker.service --no-pager
journalctl -u typeflow-ci.service -u typeflow-ci-worker.service -n 40 --no-pager
cd /var/lib/typeflow-ci
cat latest/result latest/worker.log
(cd latest && sha256sum -c SHA256SUMS)

# 空闲时强制重测当前 main；若已有任务运行，先等其结束
touch retest
systemctl start typeflow-ci.service

# 停止后续调度。需要同时终止当前任务时再执行第二行
systemctl disable --now typeflow-ci.timer
systemctl stop typeflow-ci.service typeflow-ci-worker.service
```

两个 service 均为 oneshot，完成后显示 inactive 正常。根据 `latest/result`、日志和 timer 的下次触发时间核实实际结果。
