# ------------------------------------------------------------------------------
# hermes-workspace 产物来源镜像
#
# 仅用于向最终镜像拷贝其构建产物 /app（Node.js 应用），运行时依赖的 Node.js
# 由最终镜像自带，无需从此 stage 拷贝 node 运行时。
# ------------------------------------------------------------------------------
FROM ghcr.io/outsourc-e/hermes-workspace:latest AS hermes-workspace

# 构建最终的 All-in-One 镜像
FROM nousresearch/hermes-agent:latest

# ------------------------------------------------------------------------------
# 基础环境变量
# ------------------------------------------------------------------------------
ENV LANG=C.UTF-8 \
    TZ=Asia/Shanghai \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONIOENCODING=utf-8 \
    PATH="/opt/hermes/.venv/bin:${PATH}"

# ------------------------------------------------------------------------------
# API Server / Dashboard 相关环境变量
#
# - API_SERVER_ENABLED: 开启 hermes-api-server（监听 8642 端口）。
# - HERMES_DASHBOARD: 置 1 开启 hermes-dashboard（监听 9119 端口）。
# - HERMES_DASHBOARD_HOST: hermes-dashboard 监听地址。
# - API_SERVER_KEY: API 访问密钥，不在镜像中预置，运行时通过
#   `docker run -e API_SERVER_KEY=xxx` 传入。
# ------------------------------------------------------------------------------
ENV API_SERVER_ENABLED=true \
    HERMES_DASHBOARD=1 \
    HERMES_DASHBOARD_HOST=127.0.0.1

# ------------------------------------------------------------------------------
# hermes-workspace 安装目录（构建期从 hermes-workspace 镜像拷贝产物到此）。
# 运行时业务环境变量（HERMES_API_URL / HERMES_DASHBOARD_URL / COOKIE_SECURE /
# HERMES_API_TOKEN / HERMES_WORKSPACE_DIR / HOST / PORT）在 s6 服务的 run
# 脚本中设置，因其依赖运行时传入的 API_SERVER_KEY。
# ------------------------------------------------------------------------------
ENV HERMES_WORKSPACE_APP_DIR=/opt/app

# ------------------------------------------------------------------------------
# Firecrawl Proxy 相关环境变量
# ------------------------------------------------------------------------------
ENV FIRECRAWL_PROXY_HOST=127.0.0.1 \
    FIRECRAWL_PROXY_PORT=3000 \
    FIRECRAWL_PROXY_DIR=/opt/firecrawl-proxy

# 切换为 root 用户以安装依赖
USER root

# ------------------------------------------------------------------------------
# 安装系统依赖
# ------------------------------------------------------------------------------
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        vim \
        patch \
        rsync \
        curl \
        wget \
        netbase \
        tzdata \
        ca-certificates \
        gnupg \
        openssh-client \
        git \
        xz-utils \
        tree \
        fd-find \
        jq \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* \
    && ln -sf "$(command -v fdfind)" /usr/local/bin/fd

# ------------------------------------------------------------------------------
# 设置时区
# ------------------------------------------------------------------------------
RUN ln -snf /usr/share/zoneinfo/"$TZ" /etc/localtime \
    && echo "$TZ" > /etc/timezone

# ------------------------------------------------------------------------------
# 将构建期 PATH 写入 /etc/profile.d，使 `bash -l` 也能继承该 PATH
# ------------------------------------------------------------------------------
RUN echo "export PATH=${PATH}:\$PATH" > /etc/profile.d/adding_path.sh \
    && chmod 644 /etc/profile.d/adding_path.sh

# ------------------------------------------------------------------------------
# 对 hermes-agent 源码打补丁
#
# 目前应用两个互不影响的补丁：
# - dingtalk.patch：只修改 plugins/platforms/dingtalk/adapter.py 的
#   _standalone_send，加入机器人 API 主动发送与 webhook 回退；不使用
#   dingtalk2.patch，避免引入 tests/website 等基础镜像中不存在的文件。
# - web-search-limit-20.patch：针对 hermes-agent bf0203a794（官方镜像源码
#   版本）生成，只修改 tools/web_tools.py，把 web_search 工具默认返回条数从
#   5 提升到 20，共 5 行：schema 描述中的默认条数、limit 参数描述、schema
#   default、web_search_tool 签名默认值、handler 兜底默认值。上游改动相关
#   代码后补丁会失效，需按新版本 commit 重新生成。
# - 补丁文件用一条 COPY 拷入；两个补丁各自单独 RUN 应用，某个补丁因上游源码
#   变化失效时，构建日志能直接定位到具体是哪一步失败。
# ------------------------------------------------------------------------------
COPY patch/dingtalk.patch patch/web-search-limit-20.patch /opt/hermes/patch/
RUN cd /opt/hermes && patch -p1 < patch/dingtalk.patch
RUN cd /opt/hermes && patch -p1 < patch/web-search-limit-20.patch

# ------------------------------------------------------------------------------
# 拷贝 s6-overlay 服务配置
# ------------------------------------------------------------------------------
COPY docker/s6-rc.d/        /etc/s6-overlay/s6-rc.d/
COPY docker/cont-init.d/03-rtk-init  /etc/cont-init.d/03-rtk-init
COPY docker/cont-init.d/04-firecrawl-setup /etc/cont-init.d/04-firecrawl-setup
COPY docker/cont-init.d/05-workspace-setup /etc/cont-init.d/05-workspace-setup
RUN chmod 0755 /etc/cont-init.d/03-rtk-init /etc/cont-init.d/04-firecrawl-setup /etc/cont-init.d/05-workspace-setup

# ------------------------------------------------------------------------------
# 暴露基础镜像 PM 内置的 uv
#
# - 新版 hermes-agent 基础镜像把 uv 当作 PM 内部构建工具（Package.on_path=False），
#   只安装到 $HERMES_RUNTIME_DIR（/opt/hermes/tools）下的版本化目录，PATH 中
#   不再提供 uv，因此直接执行 `uv ...` 会 command not found。
# - 用 PM 公开 API pm.uv_launcher("uv") 解析实际路径，不硬编码版本号：基础
#   镜像升级 uv 后重建镜像会自动跟随；解析失败则构建立即失败，避免依赖被
#   静默装进错误的环境。
# - 软链到 /usr/local/bin，后续 RUN 以及容器内交互式执行 `uv` 均可直接使用。
#   注意：不额外下载/安装第二个 uv，避免与基础镜像 pm/lock.json 锁定的版本
#   产生双版本来源。
# ------------------------------------------------------------------------------
RUN UV_BIN="$(cd /opt/hermes && python3 -c 'import sys; from pm import uv_launcher; p = uv_launcher("uv"); print(p) if p else sys.exit("uv not found in PM store")')" \
    && test -n "$UV_BIN" \
    && test -x "$UV_BIN" \
    && ln -sf "$UV_BIN" /usr/local/bin/uv \
    && if [ -x "$(dirname "$UV_BIN")/uvx" ]; then ln -sf "$(dirname "$UV_BIN")/uvx" /usr/local/bin/uvx; fi \
    && uv --version

# ------------------------------------------------------------------------------
# 安装 Firecrawl optional dependency（版本从基础镜像的 pyproject.toml 解析）
#
# - hermes-agent 的 pyproject.toml 中 firecrawl 是 [project.optional-dependencies]
#   中的可选依赖，且未被 all extra 包含，故官方基础镜像的 sealed venv 中不含。
# - 不能用 `uv pip install ".[firecrawl]"`：`.` 指向 /opt/hermes（hermes-agent
#   本体），非 editable 安装会触发 PEP 517 build_wheel，撞上 setup.py 里的
#   构建防护（HERMES_NIX_BUILD != 1 时禁止打 wheel/sdist）而报错。
#   hermes 本体在基础镜像已用 editable 装好，此处只需补装 extra 对应的依赖包。
# - 不写死版本：构建期读取 /opt/hermes/pyproject.toml 的 firecrawl extra 规格，
#   upstream 更新版本时随基础镜像自动跟随。
# - 安装在 /opt/hermes 的共享 venv 中。
# - 必须在 clone firecrawl-proxy 之前完成，否则 firecrawl-proxy 运行时会因
#   缺少 firecrawl-py 报 ModuleNotFoundError。
# ------------------------------------------------------------------------------
RUN /opt/hermes/.venv/bin/python -c "import tomllib, pathlib; pathlib.Path('/tmp/firecrawl-reqs.txt').write_text('\n'.join(tomllib.loads(pathlib.Path('/opt/hermes/pyproject.toml').read_text())['project']['optional-dependencies']['firecrawl']) + '\n')" \
    && uv pip install --no-cache-dir --python /opt/hermes/.venv/bin/python -r /tmp/firecrawl-reqs.txt \
    && rm -f /tmp/firecrawl-reqs.txt

# ------------------------------------------------------------------------------
# 安装 DingTalk 平台 optional dependency（版本从基础镜像的 pyproject.toml 解析）
#
# - 不写死版本：构建期读取基础镜像内 hermes-agent 的 /opt/hermes/pyproject.toml，
#   取其 [project.optional-dependencies].dingtalk 的依赖规格交给 uv pip install。
#   upstream 更新 extra 版本时，重建镜像即自动跟随，无需改动本 Dockerfile。
# - dingtalk extra 未被 all / messaging extra 包含（2026-05-12 起改为运行时懒装），
#   故官方基础镜像的 sealed venv 中不含，容器内 lazy-install 又受网络与只读限制。
# - 与 firecrawl 同理，不能走 `uv pip install ".[dingtalk]"`（非 editable 会触发
#   PEP 517 build_wheel 撞上 setup.py 构建防护），只补装 extra 对应的依赖包到
#   /opt/hermes 共享 venv。
# - 经 requirements 文件中转，避免 shell 对 PEP 508 marker（含空格/分号）的分词破坏
#   （requires-python >= 3.11，tomllib 为标准库）。
# - 置于下方 Firecrawl Proxy 步骤之前，以复用其
#   chown -R hermes:hermes /opt/hermes/.venv（无需单独 chown）。
# ------------------------------------------------------------------------------
RUN /opt/hermes/.venv/bin/python -c "import tomllib, pathlib; pathlib.Path('/tmp/dingtalk-reqs.txt').write_text('\n'.join(tomllib.loads(pathlib.Path('/opt/hermes/pyproject.toml').read_text())['project']['optional-dependencies']['dingtalk']) + '\n')" \
    && uv pip install --no-cache-dir --python /opt/hermes/.venv/bin/python -r /tmp/dingtalk-reqs.txt \
    && rm -f /tmp/dingtalk-reqs.txt

# ------------------------------------------------------------------------------
# 克隆 Firecrawl Proxy 并安装依赖
#
# - git clone + uv pip install 安装 firecrawl-proxy，产物默认归 root；
#   运行时会切到 hermes 用户，因此构建期把源码树和共享 venv 改回 hermes 所有。
# - firecrawl-proxy 依赖已在 pyproject.toml 中声明，uv pip install -e .
#   会自动解析并安装到共享 venv。
# - 父镜像 stage2-hook 基于 venv owner 兜底执行的 chown -R 不会在
#   /opt/firecrawl-proxy 上触发，需在此显式执行。
# ------------------------------------------------------------------------------
RUN git clone --depth=1 https://github.com/lrita/firecrawl_proxy.git "$FIRECRAWL_PROXY_DIR" \
    && cd "$FIRECRAWL_PROXY_DIR" \
    && uv pip install --no-cache-dir --python /opt/hermes/.venv/bin/python -e . \
    && chown -R hermes:hermes "$FIRECRAWL_PROXY_DIR" /opt/hermes/.venv

# ------------------------------------------------------------------------------
# 校验补充依赖已装入 hermes-agent 的共享 venv
#
# 构建期 fail-fast：避免镜像构建成功、运行时才在 firecrawl-proxy 或
# DingTalk 适配器里报 ModuleNotFoundError。
# ------------------------------------------------------------------------------
RUN /opt/hermes/.venv/bin/python -c "import firecrawl, dingtalk_stream, alibabacloud_dingtalk, qrcode"

# ------------------------------------------------------------------------------
# 拷贝 hermes-workspace 产物
#
# - 从 hermes-workspace 镜像拷贝其构建产物 /app 到 /opt/app（含 dist、
#   node_modules、server-entry.js、skills 等）。
# - 当前 Docker 版本不支持 COPY --chown，故拷贝后单独执行 chown，使运行时
#   以 hermes 用户启动的 hermes-workspace 服务能正常读写。
# - 运行时 Node.js 由基础镜像自带，无需从来源镜像拷贝 node。
# ------------------------------------------------------------------------------
COPY --from=hermes-workspace /app "$HERMES_WORKSPACE_APP_DIR"

RUN chown -R hermes:hermes "$HERMES_WORKSPACE_APP_DIR"

