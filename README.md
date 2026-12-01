# DigitalEarth

DigitalEarth 是一个基于 CesiumJS 的数字地球仿真工作台，提供全球影像与地形、省界叠加、GeoNames 地名查询、地图标绘和卫星轨迹回放。

## 本机启动

支持 Windows PowerShell 5.1 和 PowerShell 7。需要 Node.js 22 或更新版本、npm、uv、Docker Desktop 的 Linux 引擎和支持 WebGL 的浏览器。

首次配置完成后，先打开 Docker Desktop，再从仓库根目录运行：

```powershell
.\infra\Start-DigitalEarth.ps1
```

看到 `DigitalEarth is ready` 后，打开 [http://127.0.0.1:5173/](http://127.0.0.1:5173/)。脚本会启动现有 GeoServer 和 GeoNames 服务，通过卫星启动脚本准备 PostgreSQL、MinIO 与轨迹 API，再启动 Vite。需要时会按前端锁文件同步依赖。

已有的健康前端和卫星 API 可直接复用。切换分支或工作树后，先结束旧版本的 Vite 和卫星 API，再运行启动命令。若脚本启动了新的本机进程，保留这一个终端即可。按 `Ctrl+C` 结束本次启动的 Vite 和卫星 API，Docker 容器可在 Docker Desktop 中管理。前端与卫星 API 的日志位于 `work/startup/`。

| 组件 | 默认本机入口 |
| --- | --- |
| 工作台 | `127.0.0.1:5173` |
| GeoNames 查询与地图标绘 API | `127.0.0.1:8080` |
| GeoServer 省界 WMS | `127.0.0.1:8081/geoserver/China/wms` |
| 卫星轨迹 API | `127.0.0.1:8093/api/v1/satellites` |

## 首次配置

### 全球影像与地形

参考 [`frontend/.env.example`](frontend/.env.example) 创建 `frontend/.env.local`，为 `VITE_CESIUM_ION_TOKEN` 填入可读取 Cesium ion 全球影像（资产 2）和全球地形（资产 1）的浏览器专用只读 Token。已有配置直接使用。影像和地形分别加载，地形不可用时回退到 WGS84 椭球面。

### 省界 GeoServer

一键脚本使用独立部署的 `geoserver-local` 容器。先在 `127.0.0.1:8081` 配置 GeoServer 并发布 `China:中国省级行政区` 图层。省界使用 `China:province_outline_dynamic` 样式，可以在图层属性中调整不透明度、线色和线宽，设置保存在当前浏览器。

首次发布可调样式时执行以下命令，凭据只用于向 GeoServer 发布样式：

```powershell
.\infra\geoserver\Publish-ProvinceStyle.ps1 -Credential (Get-Credential)
```

WMS 路径、图层名、样式和代理目标的配置项见 [`frontend/.env.example`](frontend/.env.example)。使用其他部署地址时可按对应服务文档分别启动。

### 地名数据与标绘库

已有可查询的 GeoNames 数据卷和标绘库时，可直接一键启动。新环境先准备本地密码文件和数据库：

```powershell
.\infra\Initialize-LocalDatabase.ps1
docker compose up -d --wait db
docker compose build gazetteer
```

按[地名数据库说明](docs/geonames-local-search.md)恢复或合并所需的地名数据，再设置只读查询账号与标绘库：

```powershell
docker compose run --rm --no-deps gazetteer setup-reader
docker compose run --rm --no-deps workspace-setup
```

标注和测量成果保存在 `digitalearth_workspace` 数据库，可按该库独立备份和恢复。

### 卫星轨迹

[卫星启动脚本](infra/Start-Satellites.ps1)同步 uv 锁定的环境，复用本地配置和持久卷，在需要时编译 SGP4 DLL，再启动卫星存储与 API。轨迹由 CelesTrak 发布的要素推算，时间轴与轨迹来源在卫星面板中查看。配置、端口、历史成果 API 与单独启动方式见[卫星轨迹说明](docs/satellites.md)。

## 开发与部署

在 `frontend` 中运行：

```powershell
npm.cmd test
npm.cmd run build
npm.cmd run preview
```

只开发前端时，可执行 `npm.cmd ci` 和 `npm.cmd run dev`。依赖变化后，先结束正在使用该依赖目录的 Vite 再同步依赖。生产输出在 `frontend/dist/`，完整分发构建目录和 `cesium/` 静态资源。静态部署需配置 `/api/v1/satellites`、`/api` 与 `/geoserver` 的同源代理，优先匹配卫星路由。

- [开发说明](docs/development.md)记录代码入口、Cesium 场景生命周期和 WGS84 坐标约定。
- [地名验证记录](docs/geonames-validation.md)记录数据来源、导入验证和检索结果。
- [CesiumJS 官方文档](https://cesium.com/learn/cesiumjs-learn/)和 [Vite 环境变量说明](https://vite.dev/guide/env-and-mode)提供框架配置参考。

运行界面保留 Cesium 与资源提供方的署名，许可与第三方说明随静态资源发布。
