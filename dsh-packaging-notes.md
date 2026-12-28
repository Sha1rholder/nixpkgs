# DeepSeek Harness Desktop从源码打包问题记录（NixOS / Linux发行版视角）

记录将`deepseek-harness-desktop`（`0.4.0-rc.1`）在NixOS上改为从源码构建过程中遇到的问题与上游改进建议，供向`deepseek-ai/deepseek-harness`提交Discussions参考。

## 1. 默认TypeScript编译器（`tsrs` / `typescript7`）在非FHS系统下无法执行

- **现象**：`scripts/build.ts`默认通过`scripts/typescript-compiler.ts`选择`tsrs`（本地）或`typescript7`（CI），其底层是动态链接的预编译ELF二进制，依赖`/lib64/ld-linux-x86-64.so.2`。在NixOS等非FHS环境下，`node`调用`execve`直接报`ENOENT`并`SIGABRT`崩溃。
- **当前处理**：构建时设置环境变量`DSH_TYPESCRIPT_COMPILER=typescript6`，改用纯JS的`typescript`（`tsc`）。
- **上游建议**：在构建文档中说明`DSH_TYPESCRIPT_COMPILER=typescript6`选项；或当原生编译器二进制无法启动（`ENOENT`）时给出明确提示/回退选项。

## 2. 使用系统Electron运行时的路径假设

- **现象**：Linux发行版通常复用系统Electron而非打包独立Electron副本，通过`ELECTRON_FORCE_IS_PACKAGED=1 electron <resources>/app`启动时会遇到两处路径假设：
  1. `apps/desktop/src/main.ts`和`apps/desktop/src/update-coordinator.ts`直接使用`process.resourcesPath`，在系统Electron下它指向Electron自身目录而非应用的`resources/`目录。
  2. `apps/desktop-host/src/cli.ts`仅判断`basename(parent) === 'app.asar'`，不支持未压缩的`resources/app`目录布局。
- **当前处理**：将`process.resourcesPath`替换为`join(app.getAppPath(), '..')`，并在`apps/desktop-host/src/cli.ts`中同时接受`app`目录名。
- **上游建议**：允许通过`join(app.getAppPath(), '..')`或环境变量（如`DSH_RESOURCES_DIR`）定位应用资源目录，并同时兼容`app.asar`与解包后的`app`目录。

## 3. Linux下`sharp`的Electron GLib冲突与离线/ARM64构建

- **现象**：`apps/desktop/scripts/prepare-dsh.ts`为绕过`electron/electron#46323`，在打包阶段联网下载`@janhapke/sharp-electron`替换`sharp`，但：
  1. 仅针对`linux-x64`处理，未覆盖`linux-arm64`。
  2. 在打包期发起网络请求，破坏离线/可复现源码构建。
- **当前处理**：在离线构建阶段直接针对系统`libvips`从源码重新编译`sharp`，动态链接系统`glib`/`libvips`，同时支持`x86_64-linux`与`aarch64-linux`并避免GLib符号冲突。
- **上游建议**：支持在Linux构建脚本中跳过`@janhapke/sharp-electron`联网下载，或允许使用系统`libvips`源码构建的`sharp`。

## 4. `primary-runtime`只读就地使用缺少运行时开关

- **现象**：`packages/skill/tool-workspace-dependencies/src/index.ts`本身已经支持省略`root`以就地使用只读的`primary-runtime`（不复制到`DSH_HOME`），但`packages/bundle/web-app/cordis.patch.yml`将`root: !!js dshHomePath('dsh-runtimes', 'dsh-primary-runtime')`写死，发行版打包必须打补丁移除该行，否则会将整个只读运行时复制到用户目录（且可能破坏Nix store的符号链接）。
- **当前处理**：通过补丁移除`cordis.patch.yml`中的`root`配置。
- **上游建议**：支持通过环境变量（例如`DSH_PRIMARY_RUNTIME_IN_PLACE=1`）禁用复制、直接就地使用只读`primary-runtime`。

## 5. `node-addon-require-builtin`与工具链构建的Node不兼容

- **现象**：`packages/boot/app-boot/src/profile-resolution/resolver.ts`无条件调用`node-addon-require-builtin`，其二进制特征扫描无法识别发行版工具链构建的Node（报`Unsupported/no-getter`）。
- **当前处理**：打补丁在`--expose-internals`已启用时优先直接使用`require('internal/...')`，回退到`node-addon-require-builtin`。
- **上游建议**：当进程已带`--expose-internals`参数时（Desktop Host本来就传了该参数），优先直接使用原生`require('internal/...')`，避免依赖二进制扫描。

## 6. 硬编码外部工具路径（`ripgrep` / `bash` / `xdg-user-dir`）

- **`ripgrep`**：`packages/util/ripgrep/src/index.ts`直接从`@vscode/ripgrep`取预编译二进制，建议支持环境变量（如`DSH_RG_PATH`）或回退到系统`PATH`中的`rg`。
- **`/bin/bash`**：`packages/terminal/terminal-bash/src/config.ts`默认硬编码`/bin/bash`（见#1913），在NixOS上不存在，建议优先检查`SHELL`或从`PATH`查找`bash`。
- **`xdg-user-dir DOCUMENTS`**：`packages/api/workspace-controller/src/default-directory.ts`在极简桌面未初始化`user-dirs.dirs`时会异常（见#16218）。

---

*（持续补充中：待当前源码构建、ELF审计与冒烟测试完成后补充后续发现）*
