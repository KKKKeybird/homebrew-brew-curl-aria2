# brew-curl-aria2

[English](README.md) · 简体中文

`brew-curl-aria2` 是一个第三方 Homebrew tap。它把符合条件的文件下载交给 aria2c，在服务器支持 Range 请求时，对单个文件使用多个 HTTP 连接。其他 curl 请求仍由 curl 处理。

项目不运行后台服务。对于把 `HOMEBREW_CURL_PATH` 当作建议的新版本 Homebrew，`enable` 会在 `setup_curl()` 加入可撤销的本插件专用补丁，并通过终端包装器协调更新后的重新注入。遇到无法识别的上游源码变化时，会提示并回退普通 curl。对于 6.0.14 之前的 Homebrew，`setup_curl()` 直接读取 `HOMEBREW_CURL_PATH`，不存在 `utils/curl.sh`；此时 `enable` 只写入环境文件，不需要补丁或 shell 包装器。两种布局都无法识别时，`enable` 会失败且不修改任何设置。

## 安装

```sh
brew tap kkkkeybird/brew-curl-aria2
brew install brew-curl-aria2
brew-curl-aria2 enable
brew-curl-aria2 test
brew-curl-aria2 status
```

Formula 会自动安装 aria2 依赖。单独安装不会改变 Homebrew 的下载行为；`enable` 会把包装脚本路径写入 Homebrew 用户环境文件。设置了 `XDG_CONFIG_HOME` 时，文件位于 `$XDG_CONFIG_HOME/homebrew/brew.env`，否则位于 `~/.homebrew/brew.env`。

启用后打开新终端，或重新加载 shell 启动文件，再照常运行 `brew upgrade --cask <名称>` 等命令。已缓存的文件不会重新下载。

对于需要补丁的 Homebrew 版本，`enable` 给 zsh 的 `.zshrc`（遵循 `ZDOTDIR`）、bash 的 `.bashrc` 和当前使用的 bash 登录配置添加带标记的加载块。`disable` 只移除本插件的加载块、环境配置及源码补丁，保留其他修改；当前 shell 已加载的函数会在禁用后直接透传。

终端包装器接管 `install`、`upgrade`、`update/up`、`update-reset`，用仓库级锁串行处理更新、修补和命令运行。需要更新时先撤销自己的补丁，更新后再应用。自动更新先比对已知脚本摘要。摘要变化时，用 shfmt 解析脚本，只比对实际依赖的三个函数与已审核的副本。排版或无关函数变动可以通过校验。相关逻辑变化或解析器不可用时，沿用 Homebrew 原生更新流程，命令结束后尝试恢复补丁，因此该次下载可能使用 curl。显式更新保留退出码；自动更新失败会明确提示，再沿用已有数据继续安装。

直接调用 `/opt/homebrew/bin/brew`、GUI、其他命令及命令名前有全局选项的调用，不保证自动修复，但补丁存在时仍可能使用 aria2。没有后台监听。手动修复命令为 `brew-curl-aria2 repair-homebrew`。

源码补丁从已安装的插件加载 curl 选择逻辑，修改该逻辑无需替换源码补丁。插件会自动迁移已知的旧版内联补丁。遇到手工编辑或标记损坏的补丁时，wrapper 会保留源码并让 Homebrew 继续运行。禁用时仍会清理插件配置，并提示源码里残留的补丁块。

`status` 分别报告启用意图、当前是否观察到 shell 包装器、检测到的兼容模式、补丁状态和 Homebrew 实际选择的 curl。选中插件不意味着每个请求都用 aria2；无法保留语义的请求仍透传 curl。

## 请求处理

带有可转换 curl 参数的 HTTP(S) 文件下载和续传会优先使用 aria2c。默认使用 8 个连接和 8 个分段。获取响应头、查询版本、提交请求体、未指定续传时覆盖已有文件，以及使用语义不同的 curl 参数时，原命令会交给 curl。显式代理或 Cookie、协议及 IP 地址族限制、指定数字偏移的续传请求都属于后一类。Homebrew 的自动续传参数 `--continue-at -` 会交给 aria2c。

aria2c 在独立的 `<输出目录>/.brew-curl-aria2/<输出文件名>` 目录中下载，完成后才把文件交给 Homebrew。它可以续传 curl 的连续部分文件，也可以恢复自己的分段进度。aria2c 失败时，脚本会用原始参数运行 curl，保留原来的连续部分文件。如果两者都失败，aria2 的分段进度会保留到下次尝试；下载成功后会清理。并发下载前先获取元信息，再通过一个字节的 Range 请求验证大小和实际的 `206 Content-Range` 响应。验证通过后，aria2 使用 HEAD 和 HTTP pipelining 为每段指定明确的起止偏移，完整接收该段响应，避免请求过长的尾段再提前断开。缺少大小信息或范围验证失败时使用 aria2 单连接；下载中遭遇范围拒绝时，先用单连接重新下载，失败后才回退 curl。探测会增加 HTTP 请求，源站忽略 Range 时，单次探测仍可能产生额外上游流量；此机制不能修复代理服务商自身的计费错误。旧版 `.aria2` 分段文件只会交给 aria2c 续传，不会交给 curl。Homebrew 对 formula 和 cask 下载文件的校验仍然生效。

如果服务器对单连接限速，多连接可能提升速度；链路已满载时可能没有收益。部分服务器不支持 Range 请求。aria2c 使用 HTTP/1.1，而 curl 可能协商 HTTP/2 或 HTTP/3。

从 0.2.1 或 0.2.2 升级且曾中断下载时，重试 Homebrew 前运行一次 `brew-curl-aria2 repair-cache`。它会把已识别的旧 `.incomplete.aria2-work` 目录移出 Homebrew 的缓存匹配范围，保留分段数据。新版目录结构不会再产生这种文件与目录冲突。

## 配置

CLI 默认使用英文。可运行 `HOMEBREW_BREW_CURL_ARIA2_LANG=zh brew-curl-aria2 status` 切换为中文，也可在 shell 启动文件里导出该变量。Homebrew、curl、aria2 和兼容性辅助程序保留各自的输出语言。



以下变量可写入 Homebrew 用户环境文件：

```sh
HOMEBREW_BREW_CURL_ARIA2_CONNECTIONS=8
HOMEBREW_BREW_CURL_ARIA2_SPLITS=8
HOMEBREW_BREW_CURL_ARIA2_CHUNK=1M
```

Homebrew 下载时会禁用 aria2c 的配置文件，也不读取 `~/.netrc`（curl 只有在 `-n` 时才会读取它）。凭据必须来自 curl 实际构造的请求。
Homebrew 下载时会禁用 aria2c 的配置文件。`$XDG_CONFIG_HOME/aria2/aria2.conf` 和 `~/.aria2/aria2.conf` 里的代理和 TLS 设置不会应用。如需让 Homebrew 使用代理，请在启动 Brew 的 shell 中导出以下小写变量，或将它们写入 Homebrew 的用户环境文件（`$XDG_CONFIG_HOME/homebrew/brew.env`，未设置 `XDG_CONFIG_HOME` 时为 `~/.homebrew/brew.env`）。

```sh
http_proxy=http://proxy.example:8080
https_proxy=http://proxy.example:8080
all_proxy=http://proxy.example:8080
no_proxy=localhost,127.0.0.1,.internal
```

排障时可设 `HOMEBREW_BREW_CURL_ARIA2_DEBUG=1`，把分流决策写入 stderr；或设置 `HOMEBREW_BREW_CURL_ARIA2_LOG=/path/to/log`，追加到日志文件。`HOMEBREW_BREW_CURL_ARIA2_PROGRESS=1` 会强制启用 aria2c 进度输出，设为 `0` 可关闭。回车刷新的状态会转为以换行结尾的记录，确保 Homebrew 在下载过程中实时显示；进度条请求会刷新同一行。默认显示下载大小、百分比、连接数、速度和剩余时间，即使 Homebrew 通过管道读取输出也会显示；`--silent` 和 `--no-progress-meter` 会隐藏进度。直接调用包装脚本时，也接受不带 `HOMEBREW_` 前缀的变量名。

CLI 不会猜测 Homebrew 前缀：优先使用脚本自身所在的安装（`<prefix>/Cellar/` 下的 keg 路径），其次是用 `brew --prefix` 校验通过的 `HOMEBREW_PREFIX`，再次是 `PATH` 上的 `brew`，最后才是各平台默认路径。若以上都无法通过校验，它会提示设置 `HOMEBREW_PREFIX` 并停止，因此不会配置到你并未使用的 Homebrew。`brew-curl-aria2 prefix` 会打印解析结果。写入 `brew.env`、状态文件和 shell 包装器的路径一律使用 `<prefix>/opt/brew-curl-aria2` 链接，升级删除旧 keg 后仍然有效；若状态文件记录的是另一个 Homebrew，需要写入的命令会拒绝执行，而不会改写它。

如果已有其他 `HOMEBREW_CURL_PATH`，`enable` 不会覆盖；`disable` 只删除本项目写入的值。如果设置了 `HOMEBREW_FORCE_BREWED_CURL`，Homebrew 会优先使用 brewed curl。

## 验证与开发

```sh
brew-curl-aria2 status
brew-curl-aria2 test
bash test/shim.bash
python3 test/resume.py
python3 test/bounded_ranges.py
```

自检命令先检查 aria2c 分流与 curl 透传，再通过真实 Homebrew 获取全新 Resource，确认 aria2 调用，并与独立 curl 下载结果比对 SHA-256。仓库测试使用模拟可执行文件，在 macOS 和 Linux CI 中运行。

## 发布

维护者可在 GitHub Actions 中运行 **Release** 工作流，输入新的 `主版本.次版本.修订号`。流程会运行测试、生成可复现的源码包、更新命令版本和 Formula 的下载地址及 SHA-256、创建 tag，并发布 GitHub Release。普通 `main` 分支提交不会自动发版。

## 卸载

```sh
brew-curl-aria2 disable
brew uninstall brew-curl-aria2
brew untap kkkkeybird/brew-curl-aria2
```

卸载前先执行 `disable`，避免 `HOMEBREW_CURL_PATH` 指向已删除的文件。

## 许可证

MIT。本项目与 Homebrew、aria2 官方无关联。

## 原生并发进度

桥接直接集成在 `HOMEBREW_CURL_PATH` 指向的兼容脚本中，无需 shell 函数、启动文件配置、后台服务或 Homebrew 源码修改。正常执行 `brew upgrade`、`install`、`fetch`，软件包保持并发下载，Homebrew 原生界面显示已下载大小和进度条。

桥接读取 aria2 保存的已完成分段位图，只把从文件头开始、已经完成的连续数据追加到 Homebrew 的 `.incomplete` 文件。稀疏分段留在私有暂存目录，完整文件只在 aria2 成功后交付。这样既兼容 Homebrew 的进度读取，也保留 aria2 多连接下载及续传，失败时 curl 可安全续传有效部分。

进度表示已确认的连续前缀，可能落后于文件其他位置的下载。桥接禁用 aria2 磁盘缓存并优先按顺序选择分段，同时保留多连接；同步前缀会增加磁盘写入和临时空间。它使用 Homebrew 已选择的 Ruby，验证 aria2 v1 HTTP 状态格式；缺少运行环境或遇到未知格式时跳过进度同步，下载和最终校验照常进行。可设置 `HOMEBREW_BREW_CURL_ARIA2_NATIVE_PROGRESS=0` 关闭此功能。

Homebrew 原生并发界面不显示 aria2 的连接数、速度和预计剩余时间；串行下载仍可显示 aria2 的详细状态。验证：`ruby test/contiguous_progress.rb` 和 `python3 test/parallel_progress.py`。

对于只用一条 Bearer、GitHub token 或 Basic 请求头鉴权的 HTTPS 下载（包括 Homebrew 的 `--header @-`），curl 先获取重定向地址。如果该 HTTPS 地址无需原鉴权头且支持 Range，aria2 会分段下载。这覆盖 GHCR bottle 和符合条件的 release 附件。需要回退时，curl 会收到原始请求头。其他请求头文件、Cookie 和代理鉴权仍由 curl 处理。

包含哈希 CA/CRL 条目的证书目录由 curl 处理。Homebrew 注入的证书包父目录如果没有额外哈希信任条目，aria2 会使用原证书包。
